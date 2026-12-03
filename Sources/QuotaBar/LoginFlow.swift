#if os(macOS)
import AppKit
import Foundation
import QuotaCore
import SwiftUI

/// Ajout d'un compte et reconnexion : `claude auth login --claudeai` lancé avec la variable du
/// compte, puis attente de l'entrée trousseau. Le navigateur par défaut s'ouvre ; l'app ne garde
/// jamais le jeton. Un changement d'entrée ne vaut login que d'après `LoginOutcome` : `claude`
/// renouvelle un jeton encore valide à son démarrage, ce qui n'est pas une reconnexion.
@MainActor
final class LoginController: NSObject, ObservableObject, NSWindowDelegate {
    enum Phase: Equatable {
        case naming
        case starting
        case waiting(since: Date)
        case succeeded
        /// `claude` a seulement renouvelé un jeton encore valide : pas besoin de reconnexion.
        case renewed
        case failed(String)
    }

    @Published var name = ""
    @Published private(set) var phase: Phase = .naming
    /// Compte à reconnecter ; nil pour un nouveau compte.
    @Published private(set) var target: AccountConfig?
    @Published private(set) var dirShown = ""

    weak var model: AccountsModel?
    private var window: NSWindow?
    private var process: Process?
    private var waiter: Task<Void, Never>?
    private var createdDir: String?
    private var output = OutputBuffer()

    static let pollInterval: TimeInterval = 2
    static let maxWait: TimeInterval = 5 * 60

    var isBusy: Bool {
        switch phase {
        case .starting, .waiting: return true
        default: return false
        }
    }

    // MARK: - Fenêtre

    func present(target: AccountConfig?) {
        if isBusy {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        self.target = target
        name = target?.name ?? ""
        dirShown = target?.dir ?? ""
        phase = .naming
        if window == nil {
            let host = NSHostingView(rootView: LoginView(controller: self))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 230),
                                  styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.delegate = self
            window.level = .floating
            window.appearance = NSAppearance(named: .darkAqua)
            window.center()
            self.window = window
        }
        window?.title = target == nil ? "Ajouter un compte" : "Reconnecter « \(target!.name) »"
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if target != nil { start() }
    }

    func windowWillClose(_ notification: Notification) {
        if isBusy { cancel() }
    }

    func close() {
        window?.close()
    }

    // MARK: - Flux

    func start() {
        guard let model else { return }
        let account: AccountConfig
        if let target {
            account = target
        } else {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                phase = .failed("Donnez un nom au compte.")
                return
            }
            let slug = model.uniqueSlug(for: trimmed)
            account = AccountConfig(name: trimmed, slug: slug, dir: model.managedDir(slug: slug), storage: .secureStorageDir)
            do {
                var isDir: ObjCBool = false
                if !FileManager.default.fileExists(atPath: account.dir, isDirectory: &isDir) {
                    try FileManager.default.createDirectory(atPath: account.dir, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                    createdDir = account.dir
                }
            } catch {
                phase = .failed("Création de \(account.dir) impossible : \(error.localizedDescription)")
                return
            }
        }
        dirShown = account.dir
        phase = .starting
        output = OutputBuffer()

        waiter = Task { [weak self] in
            guard let self else { return }
            await self.run(account: account, isNew: self.target == nil)
        }
    }

    func retry() {
        if target == nil { phase = .naming } else { start() }
    }

    func cancel() {
        waiter?.cancel()
        waiter = nil
        terminateProcess()
        // Un dossier créé pour rien est retiré s'il est resté vide.
        if let dir = createdDir, let contents = try? FileManager.default.contentsOfDirectory(atPath: dir), contents.isEmpty {
            try? FileManager.default.removeItem(atPath: dir)
        }
        createdDir = nil
        phase = target == nil ? .naming : .failed("Connexion annulée.")
    }

    private func run(account: AccountConfig, isNew: Bool) async {
        guard let model else { return }
        let baseline = await model.keychain.entryModificationDate(for: account)
        let before = Self.facts(await model.keychain.read(account: account, allowUI: false))
        let loginStarted = Date()

        let shell: LoginShell
        do {
            shell = try await LoginShell.resolve()
        } catch {
            fail("claude introuvable dans le PATH du shell de login : \(error.localizedDescription)")
            return
        }

        var arguments = ["-u", "CLAUDE_CODE_OAUTH_TOKEN"]
        if account.storage == .configDir { arguments += ["-u", "CLAUDE_SECURESTORAGE_CONFIG_DIR"] }
        arguments += ["\(account.environmentKey)=\(account.dir)", shell.claudePath, "auth", "login", "--claudeai"]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = shell.path
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: account.dir)
        // Entrée gardée ouverte : `claude` ne doit pas lire une fin de fichier et s'arrêter.
        process.standardInput = Pipe()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let buffer = output
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { buffer.append(data) }
        }
        do {
            try process.run()
        } catch {
            fail("Lancement de claude impossible : \(error.localizedDescription)")
            return
        }
        self.process = process
        let started = Date()
        phase = .waiting(since: started)

        var lastSeen = baseline
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
            if Task.isCancelled { return }
            if await judgeChange(account: account, isNew: isNew, before: before, since: &lastSeen, startedAt: loginStarted) { return }
            if !process.isRunning {
                // Dernière chance : l'entrée a pu être écrite juste avant la sortie.
                if await judgeChange(account: account, isNew: isNew, before: before, since: &lastSeen, startedAt: loginStarted) { return }
                let detail = buffer.tail(lines: 3)
                fail("claude auth login s'est arrêté (code \(process.terminationStatus)) sans écrire de login utilisable."
                     + (detail.isEmpty ? "" : "\n\(detail)"))
                return
            }
            if Date().timeIntervalSince(started) > Self.maxWait {
                terminateProcess()
                fail("Aucune connexion après 5 min : délai dépassé.")
                return
            }
        }
    }

    /// Juge un changement de l'entrée trousseau ; vrai si le flux est terminé.
    private func judgeChange(account: AccountConfig, isNew: Bool, before: CredentialFacts?,
                             since lastSeen: inout Date?, startedAt: Date) async -> Bool {
        guard let model, let date = await model.keychain.entryModificationDate(for: account),
              lastSeen == nil || date > lastSeen! else { return false }
        lastSeen = date
        let after = Self.facts(await model.keychain.read(account: account, allowUI: false))
        switch LoginOutcome.classify(before: before, after: after, startedAt: startedAt) {
        case .pending:
            return false
        case .loggedIn:
            succeed(account: account, isNew: isNew)
            return true
        case .renewedOnly:
            renewed(account: account)
            return true
        }
    }

    private static func facts(_ result: Result<OAuthCredentials, AccountError>) -> CredentialFacts? {
        if case .success(let credentials) = result { return CredentialFacts(credentials) }
        return nil
    }

    /// Le jeton était encore valide et `claude` l'a seulement renouvelé : on le dit, sans
    /// prétendre à une reconnexion, et le navigateur ouvert pour rien est abandonné.
    private func renewed(account: AccountConfig) {
        terminateProcess()
        model?.pollNow(account.id)
        phase = .renewed
    }

    private func succeed(account: AccountConfig, isNew: Bool) {
        createdDir = nil
        if isNew {
            model?.registerManaged(name: account.name, slug: account.slug)
        } else {
            model?.pollNow(account.id)
        }
        phase = .succeeded
        // `claude` finit seul après le login ; sinon il est arrêté au bout de 5 s.
        let process = self.process
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if process?.isRunning == true { process?.terminate() }
        }
        self.process = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            if self?.phase == .succeeded { self?.close() }
        }
    }

    private func fail(_ message: String) {
        terminateProcess()
        phase = .failed(message)
    }

    private func terminateProcess() {
        if let process, process.isRunning { process.terminate() }
        (process?.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        process = nil
    }
}

/// Fin de la sortie de `claude auth login`, bornée, montrée seulement en cas d'échec.
/// Jamais journalisée.
final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        if data.count > 8192 { data = data.suffix(8192) }
    }

    func tail(lines: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        let text = String(decoding: data, as: UTF8.self)
        return text.split(whereSeparator: \.isNewline).suffix(lines).joined(separator: "\n")
    }
}

/// Chemin de `claude` et PATH du shell de login : une app lancée par le Finder n'a pas le PATH
/// de l'utilisateur.
struct LoginShell: Sendable {
    let claudePath: String
    let path: String

    enum ResolveError: LocalizedError {
        case notFound
        case timeout
        var errorDescription: String? {
            switch self {
            case .notFound: return "commande absente"
            case .timeout: return "le shell de login n'a pas répondu en 10 s"
            }
        }
    }

    static func resolve() async throws -> LoginShell {
        try await Task.detached { try resolveBlocking() }.value
    }

    private static func resolveBlocking() throws -> LoginShell {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "command -v claude; printf '%s\\n' \"$PATH\""]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        if done.wait(timeout: .now() + 10) == .timedOut {
            process.terminate()
            throw ResolveError.timeout
        }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count >= 2, lines[0].hasPrefix("/") else { throw ResolveError.notFound }
        return LoginShell(claudePath: lines[0], path: lines[lines.count - 1])
    }
}

/// Feuille d'ajout / de reconnexion.
struct LoginView: View {
    @ObservedObject var controller: LoginController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(controller.target == nil ? "Ajouter un compte" : "Reconnecter « \(controller.target!.name) »")
                .font(.system(size: 15, weight: .semibold))
            switch controller.phase {
            case .naming:
                Text("Le compte aura son propre dossier d'identifiants dans ~/.claude-usage ; réglages, plugins et historique restent dans ~/.claude.")
                    .font(.system(size: 12)).foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("Nom du compte (ex. Pro 200, Perso 20)", text: $controller.name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { controller.start() }
                HStack {
                    Spacer()
                    Button("Annuler") { controller.close() }
                    Button("Créer et se connecter") { controller.start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(controller.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            case .starting, .waiting:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Connexion en cours dans le navigateur…").font(.system(size: 13))
                }
                Text(controller.dirShown.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
                if case .waiting(let since) = controller.phase {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let left = max(0, LoginController.maxWait - context.date.timeIntervalSince(since))
                        Text("Attente de l'entrée trousseau, encore \(RelativeText.duration(left)) au plus.")
                            .font(.system(size: 11)).foregroundStyle(Palette.muted)
                    }
                }
                HStack {
                    Spacer()
                    Button("Annuler") { controller.cancel() }
                        .keyboardShortcut(.cancelAction)
                }
            case .succeeded:
                Label("Connecté. Lecture des quotas…", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Palette.green)
            case .renewed:
                Label("Jeton renouvelé, pas besoin de reconnexion.", systemImage: "arrow.clockwise.circle.fill")
                    .foregroundStyle(Palette.green)
                HStack {
                    Spacer()
                    Button("Fermer") { controller.close() }
                        .keyboardShortcut(.defaultAction)
                }
            case .failed(let message):
                Text(message)
                    .font(.system(size: 12)).foregroundStyle(Palette.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                HStack {
                    Spacer()
                    Button("Fermer") { controller.close() }
                    Button("Réessayer") { controller.retry() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .padding(.top, 8)
        .frame(width: 420)
        .foregroundStyle(Palette.text)
        .background(Palette.background)
    }
}
#endif
