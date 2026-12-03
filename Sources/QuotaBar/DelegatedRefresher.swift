#if os(macOS)
import Darwin
import Foundation
import QuotaCore

/// Lance `claude -p "/usage"` sur un compte pour que Claude Code renouvelle lui-même son jeton.
///
/// L'app n'appelle jamais l'endpoint OAuth et n'écrit jamais dans le trousseau : le refresh
/// tourne avec rotation, et un refresh fait hors de Claude Code ferait perdre le login.
/// `/usage` est local, sans inférence : aucun quota consommé. Entrée, sortie et erreur vont à
/// `/dev/null` : rien de ce que `claude` affiche n'est lu ni journalisé.
struct DelegatedRefresher: Sendable {
    enum Failure: Error, Equatable {
        case claudeNotFound(String)
        case spawn(Int32)
    }

    /// Fin du processus : sortie normale ou délai dépassé (groupe tué).
    enum Exit: Equatable {
        case exited(Int32)
        case timedOut
    }

    let policy: RefreshPolicy
    /// Dossier vide propre à l'app, cwd du processus.
    let probeDir: URL

    static var defaultProbeDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("QuotaBar", isDirectory: true).appendingPathComponent("probe", isDirectory: true)
    }

    /// Lance la commande et attend sa fin, `policy.timeout` au plus. Le succès se juge ensuite
    /// sur `expiresAt` relu dans le trousseau, pas sur le code de sortie.
    func run(account: AccountConfig) async -> Result<Exit, Failure> {
        let shell: LoginShell
        do {
            shell = try await LoginShell.resolve()
        } catch {
            return .failure(.claudeNotFound(error.localizedDescription))
        }
        try? FileManager.default.createDirectory(at: probeDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let environment = DelegatedRefreshCommand.environment(base: ProcessInfo.processInfo.environment,
                                                              account: account, path: shell.path)
        let claude = shell.claudePath
        let cwd = probeDir.path
        let timeout = policy.timeout
        return await Task.detached {
            Self.spawnAndWait(executable: claude, arguments: DelegatedRefreshCommand.arguments,
                              environment: environment, cwd: cwd, timeout: timeout)
        }.value
    }

    /// `posix_spawn` dans un nouveau groupe de processus, pour pouvoir tuer `claude` et tout
    /// ce qu'il a lancé (macOS n'a pas `timeout`). E/S sur `/dev/null`.
    private static func spawnAndWait(executable: String, arguments: [String], environment: [String: String],
                                     cwd: String, timeout: TimeInterval) -> Result<Exit, Failure> {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addchdir_np(&actions, cwd)

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        guard status == 0 else { return .failure(.spawn(status)) }

        let deadline = Date().addingTimeInterval(timeout)
        var waitStatus: Int32 = 0
        while Date() < deadline {
            let done = waitpid(pid, &waitStatus, WNOHANG)
            if done == pid { return .success(.exited(exitCode(waitStatus))) }
            if done == -1 && errno != EINTR { return .success(.exited(-1)) }
            usleep(250_000)
        }
        // Délai dépassé : tout le groupe, d'abord poliment, puis de force.
        kill(-pid, SIGTERM)
        for _ in 0..<8 {
            if waitpid(pid, &waitStatus, WNOHANG) == pid {
                kill(-pid, SIGKILL)
                return .success(.timedOut)
            }
            usleep(250_000)
        }
        kill(-pid, SIGKILL)
        _ = waitpid(pid, &waitStatus, 0)
        return .success(.timedOut)
    }

    private static func exitCode(_ status: Int32) -> Int32 {
        // Équivalents de WIFEXITED / WEXITSTATUS, macros absentes en Swift.
        (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
    }
}
#endif
