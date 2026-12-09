#if os(macOS)
import Darwin
import Foundation
import QuotaCore

/// Lance `claude` dans l'emplacement PRIVÉ d'un compte : renouvellement délégué
/// (`claude -p "/usage"`) ou `claude auth logout` après un refus d'identité.
///
/// L'app n'appelle jamais l'endpoint OAuth et n'écrit jamais dans le trousseau de Claude Code :
/// `claude` renouvelle lui-même sous ses propres verrous. Le délai se mesure sur une horloge
/// monotone qui ne compte pas la veille ; à son terme, SIGTERM au groupe, jamais SIGKILL (un
/// `claude` tué en pleine rotation perdrait le refresh token). Entrée, sortie et erreur vont à
/// `/dev/null` : rien de ce que `claude` affiche n'est lu ni journalisé.
struct DelegatedRefresher: Sendable {
    enum Failure: Error, Equatable {
        case claudeNotFound(String)
        case spawn(Int32)
        /// Le dossier n'est pas un emplacement privé de l'app : refusé, rien n'est lancé.
        case notPrivate
    }

    /// Fin du processus.
    enum Exit: Equatable {
        case exited(Int32)
        /// SIGTERM envoyé, le processus est sorti pendant la grâce.
        case timedOut
        /// SIGTERM envoyé, grâce écoulée : l'app cesse d'attendre au premier plan, mais le
        /// processus vit encore. L'appelant garde le sérialiseur jusqu'à `waitForExit(pid)`.
        case abandoned(pid_t)
        /// Rien n'a été lancé : la garde (veille, compte retiré) a refusé au moment du lancement.
        case skipped

        var label: String {
            switch self {
            case .exited(let code): return "exited(\(code))"
            case .timedOut: return "timedOut"
            case .abandoned: return "abandoned"
            case .skipped: return "skipped"
            }
        }
    }

    /// Attend la fin d'un processus abandonné (sans signal de plus) et le récolte.
    static func waitForExit(_ pid: pid_t) async {
        await Task.detached {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        }.value
    }

    let timeout: RefreshTimeoutPolicy
    /// Dossier vide propre à l'app, cwd du processus.
    let probeDir: URL
    let appSupport: String

    static var appSupportPath: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.path
    }

    static var defaultProbeDir: URL {
        URL(fileURLWithPath: appSupportPath).appendingPathComponent("QuotaBar", isDirectory: true)
            .appendingPathComponent("probe", isDirectory: true)
    }

    /// `claude -p "/usage"` dans l'emplacement privé. `shouldLaunch` est réévalué juste avant le
    /// lancement, après la résolution du shell (qui peut durer pendant une veille).
    func refresh(slotDir: String, shouldLaunch: @escaping @Sendable () async -> Bool) async -> Result<Exit, Failure> {
        await run(slotDir: slotDir, arguments: PrivateSlot.refreshArguments, shouldLaunch: shouldLaunch)
    }

    /// `claude auth logout` dans l'emplacement privé.
    func logout(slotDir: String) async -> Result<Exit, Failure> {
        await run(slotDir: slotDir, arguments: PrivateSlot.logoutArguments, shouldLaunch: { true })
    }

    private func run(slotDir: String, arguments: [String],
                     shouldLaunch: @escaping @Sendable () async -> Bool) async -> Result<Exit, Failure> {
        guard PrivateSlot.isPrivate(slotDir, appSupport: appSupport) else { return .failure(.notPrivate) }
        let shell: LoginShell
        do {
            shell = try await LoginShell.resolve()
        } catch {
            return .failure(.claudeNotFound(error.localizedDescription))
        }
        guard await shouldLaunch() else { return .success(.skipped) }
        try? FileManager.default.createDirectory(at: probeDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? FileManager.default.createDirectory(atPath: slotDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let environment = PrivateSlot.environment(base: ProcessInfo.processInfo.environment, dir: slotDir, path: shell.path)
        let claude = shell.claudePath
        let cwd = probeDir.path
        let policy = timeout
        return await Task.detached {
            Self.spawnAndWait(executable: claude, arguments: arguments, environment: environment, cwd: cwd,
                              policy: policy, clock: SystemUptimeClock())
        }.value
    }

    /// `posix_spawn` dans un nouveau groupe de processus. Délai monotone, SIGTERM seulement.
    private static func spawnAndWait(executable: String, arguments: [String], environment: [String: String],
                                     cwd: String, policy: RefreshTimeoutPolicy, clock: MonotonicClock) -> Result<Exit, Failure> {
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

        let start = clock.now()
        var terminateSentAt: TimeInterval?
        var waitStatus: Int32 = 0
        while true {
            let done = waitpid(pid, &waitStatus, WNOHANG)
            if done == pid { return .success(terminateSentAt == nil ? .exited(exitCode(waitStatus)) : .timedOut) }
            if done == -1 && errno != EINTR { return .success(.exited(-1)) }
            switch policy.action(elapsed: clock.now() - start, terminateSentAt: terminateSentAt) {
            case .keepWaiting:
                usleep(250_000)
            case .sendTerminate:
                kill(-pid, SIGTERM)
                terminateSentAt = clock.now() - start
            case .abandon:
                // Jamais SIGKILL : le processus finit seul ; l'appelant attend sa fin
                // (`waitForExit`) avant de rendre le sérialiseur.
                return .success(.abandoned(pid))
            }
        }
    }

    private static func exitCode(_ status: Int32) -> Int32 {
        // Équivalents de WIFEXITED / WEXITSTATUS, macros absentes en Swift.
        (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
    }
}

/// Journal des renouvellements, sans secret : `QuotaBar/refresh.log`. Mesure de
/// `refreshTokenExpiresAt` avant et après chaque renouvellement.
enum RefreshLog {
    static var url: URL {
        URL(fileURLWithPath: DelegatedRefresher.appSupportPath).appendingPathComponent("QuotaBar", isDirectory: true)
            .appendingPathComponent("refresh.log")
    }

    static func append(_ entry: RefreshLogEntry) {
        let url = url
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(entry.line.utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}
#endif
