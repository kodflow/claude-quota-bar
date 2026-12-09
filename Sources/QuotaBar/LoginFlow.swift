#if os(macOS)
import AppKit
import Foundation
import QuotaCore
import SwiftUI

/// « Connecter » / « Reconnecter » : `claude auth login --claudeai --email <e-mail>` lancé dans
/// l'emplacement PRIVÉ du compte (`CLAUDE_CONFIG_DIR` et `CLAUDE_SECURESTORAGE_CONFIG_DIR`), puis
/// attente de l'entrée trousseau de cet emplacement. Le navigateur, déjà connecté, n'a plus qu'à
/// autoriser. Ensuite `GET /api/oauth/profile` doit renvoyer l'e-mail du compte ; sinon
/// `claude auth logout` dans l'emplacement privé, refus, et rien n'est gardé.
///
/// Les emplacements des sessions de travail ne sont jamais touchés. Un login passe par le même
/// sérialiseur global que les renouvellements.
@MainActor
final class LoginController: NSObject, ObservableObject, NSWindowDelegate {
    enum Phase: Equatable {
        case naming
        /// En attente du sérialiseur (un renouvellement tourne).
        case queued
        case starting
        case waiting(since: Date)
        case verifying
        case succeeded(String)
        case failed(String)
    }

    @Published var email = ""
    @Published private(set) var phase: Phase = .naming
    /// Compte à connecter ; nil pour un nouveau compte.
    @Published private(set) var target: AccountConfig?

    weak var model: AccountsModel?
    private var window: NSWindow?
    private var process: Process?
    private var waiter: Task<Void, Never>?
    private var output = OutputBuffer()

    static let pollInterval: TimeInterval = 2
    static let maxWait: TimeInterval = 5 * 60

    var isBusy: Bool {
        switch phase {
        case .queued, .starting, .waiting, .verifying: return true
        default: return false
        }
    }

    var title: String {
        guard let target else { return "Ajouter un compte" }
        return "Connecter « \(target.label) »"
    }

    // MARK: - Fenêtre

    func present(target: AccountConfig?) {
        if isBusy {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        self.target = target
        email = target?.email ?? ""
        phase = .naming
        if window == nil {
            let host = NSHostingView(rootView: LoginView(controller: self))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 240),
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
        window?.title = title
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // E-mail déjà connu : la connexion part tout de suite.
        if let known = target?.email, EmailIdentity.isPlausible(known) { start() }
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
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard EmailIdentity.isPlausible(trimmed) else {
            phase = .failed("Saisissez l'e-mail du compte Claude (ex. user@example.com).")
            return
        }
        if target == nil, model.accounts.contains(where: { EmailIdentity.same($0.email, trimmed) }) {
            phase = .failed("\(trimmed) est déjà suivi.")
            return
        }
        let account: AccountConfig
        if var target {
            target.email = trimmed
            account = target
        } else {
            account = model.newAccount(email: trimmed)
        }
        phase = .queued
        output = OutputBuffer()
        let isNew = target == nil
        waiter = Task { [weak self] in
            guard let self else { return }
            await model.serializer.acquire()
            defer { model.serializer.release() }
            if Task.isCancelled { return }
            await self.run(account: account, isNew: isNew)
        }
    }

    func retry() {
        if target == nil || target?.email == nil { phase = .naming } else { start() }
    }

    func cancel() {
        waiter?.cancel()
        waiter = nil
        terminateProcess()
        phase = target == nil ? .naming : .failed("Connexion annulée.")
    }

    private func run(account: AccountConfig, isNew: Bool) async {
        guard let model, let email = account.email else { return }
        let slotDir = account.privateSlotDir(appSupport: model.appSupport)
        guard PrivateSlot.isPrivate(slotDir, appSupport: model.appSupport) else {
            fail("Emplacement privé invalide.")
            return
        }
        do {
            try FileManager.default.createDirectory(atPath: slotDir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            fail("Création de l'emplacement privé impossible : \(error.localizedDescription)")
            return
        }
        let service = PrivateSlot.service(forDir: slotDir)
        phase = .starting
        let lastSeen = await model.keychain.modificationDate(service: service)
        let baseline = Self.read(await model.keychain.readPrivate(slotDir: slotDir))
        let startFacts: LoginBaseline
        switch baseline {
        case .facts(let facts): startFacts = .known(facts)
        case .absent: startFacts = .absent
        case .failed: startFacts = .unknown
        }
        let loginStarted = Date()
        if Task.isCancelled { return }

        let shell: LoginShell
        do {
            shell = try await LoginShell.resolve()
        } catch {
            if Task.isCancelled { return }
            fail("claude introuvable dans le PATH du shell de login : \(error.localizedDescription)")
            return
        }
        if Task.isCancelled { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell.claudePath)
        process.arguments = PrivateSlot.loginArguments(email: email)
        process.environment = PrivateSlot.environment(base: ProcessInfo.processInfo.environment, dir: slotDir, path: shell.path)
        process.currentDirectoryURL = URL(fileURLWithPath: slotDir)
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

        var watch = LoginWatch(baseline: startFacts, startedAt: loginStarted, lastSeen: lastSeen)
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
            if Task.isCancelled { return }
            if await changed(slotDir: slotDir, service: service, watch: &watch) {
                await verify(account: account, email: email, slotDir: slotDir, isNew: isNew)
                return
            }
            if !process.isRunning {
                // Dernière chance : l'entrée a pu être écrite juste avant la sortie.
                if await changed(slotDir: slotDir, service: service, watch: &watch) {
                    await verify(account: account, email: email, slotDir: slotDir, isNew: isNew)
                    return
                }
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

    /// Vrai quand l'entrée de l'emplacement privé porte un nouveau login utilisable.
    private func changed(slotDir: String, service: String, watch: inout LoginWatch) async -> Bool {
        guard let model else { return false }
        let modified = await model.keychain.modificationDate(service: service)
        if Task.isCancelled { return false }
        guard watch.isNew(modified) else { return false }
        let read = Self.read(await model.keychain.readPrivate(slotDir: slotDir))
        if Task.isCancelled { return false }
        return watch.record(modifiedAt: modified, read: read) != .pending
    }

    /// Profil de l'emplacement privé : l'e-mail doit être celui du compte. Sinon logout dans
    /// l'emplacement privé et refus.
    private func verify(account: AccountConfig, email: String, slotDir: String, isNew: Bool) async {
        guard let model else { return }
        phase = .verifying
        // `claude` finit seul après le login ; sinon il est arrêté (SIGTERM) au bout de 5 s.
        let process = self.process
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if process?.isRunning == true { process?.terminate() }
        }
        (self.process?.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        self.process = nil

        guard case .success(let credentials) = await model.keychain.readPrivate(slotDir: slotDir) else {
            fail("Login écrit mais illisible dans le trousseau.")
            return
        }
        switch await ProfileClient().fetch(token: credentials.accessToken) {
        case .failure(let error):
            fail("Vérification du profil impossible : \(AccountError(error).message). Réessayez.")
        case .success(let profile):
            switch IdentityCheck.verify(expected: email, profile: profile) {
            case .refused(let actual):
                _ = await model.refresher.logout(slotDir: slotDir)
                if isNew { try? FileManager.default.removeItem(atPath: slotDir) }
                model.identityRefused(account.id, actual: actual)
                fail(IdentityCheck.refusalMessage(expected: email, actual: actual))
            case .verified(let profile):
                model.loginVerified(account, profile: profile, isNew: isNew)
                phase = .succeeded(profile.email)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    if case .succeeded = self?.phase { self?.close() }
                }
            }
        }
    }

    private static func read(_ result: Result<OAuthCredentials, AccountError>) -> CredentialRead {
        switch result {
        case .success(let credentials): return .facts(CredentialFacts(credentials))
        case .failure(.credentialsNotFound): return .absent
        case .failure(.loginRequired): return .facts(CredentialFacts(hasRefreshToken: false, expiresAt: nil))
        case .failure: return .failed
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

/// Feuille « Connecter » : e-mail du compte, puis connexion dans l'emplacement privé.
struct LoginView: View {
    @ObservedObject var controller: LoginController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(controller.title)
                .font(.system(size: 15, weight: .semibold))
            switch controller.phase {
            case .naming:
                Text("QuotaBar a sa propre connexion Claude pour ce compte, séparée de vos sessions de travail. "
                     + "Le navigateur s'ouvre sur cet e-mail : autorisez, et l'identité est vérifiée.")
                    .font(.system(size: 12)).foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("E-mail du compte Claude (ex. user@example.com)", text: $controller.email)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { controller.start() }
                HStack {
                    Spacer()
                    Button("Annuler") { controller.close() }
                    Button("Connecter") { controller.start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!EmailIdentity.isPlausible(controller.email))
                }
            case .queued, .starting, .waiting, .verifying:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(progressText).font(.system(size: 13))
                }
                if case .waiting(let since) = controller.phase {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let left = max(0, LoginController.maxWait - context.date.timeIntervalSince(since))
                        Text("Attente de l'autorisation, encore \(RelativeText.duration(left)) au plus.")
                            .font(.system(size: 11)).foregroundStyle(Palette.muted)
                    }
                }
                HStack {
                    Spacer()
                    Button("Annuler") { controller.cancel() }
                        .keyboardShortcut(.cancelAction)
                }
            case .succeeded(let email):
                Label("Connecté et vérifié : \(email). Lecture des quotas…", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Palette.green)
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
        .frame(width: 440)
        .foregroundStyle(Palette.text)
        .background(Palette.background)
    }

    private var progressText: String {
        switch controller.phase {
        case .queued: return "En attente d'un renouvellement en cours…"
        case .verifying: return "Vérification de l'identité…"
        default: return "Connexion en cours dans le navigateur…"
        }
    }
}
#endif
