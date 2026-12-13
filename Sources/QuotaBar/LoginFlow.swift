#if os(macOS)
import AppKit
import Foundation
import QuotaCore
import SwiftUI

/// Emplacement de session à réparer : `claude auth login` y connecte l'e-mail du compte suivi.
struct SessionRepairTarget: Equatable {
    let slug: String
    let dir: String
    let email: String
}

/// « Connecter » / « Reconnecter » : `claude auth login --claudeai --email <e-mail>` lancé dans
/// l'emplacement PRIVÉ du compte (`CLAUDE_CONFIG_DIR` et `CLAUDE_SECURESTORAGE_CONFIG_DIR`), puis
/// attente de l'entrée trousseau de cet emplacement. Ensuite `GET /api/oauth/profile` doit
/// renvoyer l'e-mail du compte ; sinon `claude auth logout` dans l'emplacement privé, refus, et
/// rien n'est gardé.
///
/// « Réparer » : la même commande dans un emplacement de SESSION (`~/.claude-usage/<slug>`, par
/// `CLAUDE_SECURESTORAGE_CONFIG_DIR` seul, comme `super-claude`), sur geste explicite. C'est
/// `claude` qui écrit son emplacement ; l'app vérifie le profil et ne déconnecte jamais une
/// session.
///
/// Dans les deux cas `claude` reçoit un navigateur qui n'ouvre rien (`LoginBrowser`) : le lien
/// d'autorisation qu'il lui passe est rangé dans un fichier privé, puis ouvert par l'app dans une
/// fenêtre privée, où le compte déjà connecté dans le navigateur ne peut pas remplacer celui
/// demandé. Le lien affiché dans la sortie sert de repli. Un login passe par le même sérialiseur
/// global que les renouvellements.
@MainActor
final class LoginController: NSObject, ObservableObject, NSWindowDelegate {
    enum Purpose: Equatable {
        case privateSlot
        case sessionRepair(SessionRepairTarget)
    }

    enum Phase: Equatable {
        case naming
        /// Nouveau compte : recherche d'un jeton d'un an dans 1Password avant le login privé.
        case searchingVault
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
    @Published private(set) var purpose: Purpose = .privateSlot
    /// Lien d'autorisation ouvert, pour « Ouvrir à nouveau » et « Copier le lien ».
    @Published private(set) var authorizeURL: URL?
    @Published private(set) var browserNotice: String?
    /// Fin de sortie montrée quand le lien n'y est pas reconnu.
    @Published private(set) var outputHint: String?
    /// Vrai quand seul le lien affiché (flux manuel) a pu être ouvert : la page donne alors un
    /// code à coller, transmis à `claude` sur son entrée standard.
    @Published private(set) var manualFlow = false
    @Published var manualCode = ""
    /// Fichier où le script navigateur range le lien du flux automatique.
    private var captureFile: String?

    weak var model: AccountsModel?
    private var window: NSWindow?
    private var process: Process?
    private var waiter: Task<Void, Never>?
    private var output = OutputBuffer()
    /// Tentative en cours : une tentative annulée ou remplacée ne touche plus à rien.
    private var attempt = UUID()

    static let pollInterval: TimeInterval = 2
    static let maxWait: TimeInterval = 5 * 60

    var isBusy: Bool {
        switch phase {
        case .searchingVault, .queued, .starting, .waiting, .verifying: return true
        default: return false
        }
    }

    var title: String {
        if case .sessionRepair(let repair) = purpose { return "Réparer l'emplacement « \(repair.slug) »" }
        guard let target else { return "Ajouter un compte" }
        return "Connecter « \(target.label) »"
    }

    var repairTarget: SessionRepairTarget? {
        if case .sessionRepair(let repair) = purpose { return repair }
        return nil
    }

    // MARK: - Fenêtre

    func present(target: AccountConfig?, prefill: String? = nil) {
        guard !bringToFrontIfBusy() else { return }
        purpose = .privateSlot
        self.target = target
        email = target?.email ?? prefill ?? ""
        phase = .naming
        showWindow()
        // E-mail déjà connu : la connexion part tout de suite.
        if let known = target?.email, EmailIdentity.isPlausible(known) { start() }
    }

    /// « Réparer » / « Connecter » sur un emplacement de session : part tout de suite.
    func presentRepair(_ repair: SessionRepairTarget) {
        guard !bringToFrontIfBusy() else { return }
        purpose = .sessionRepair(repair)
        target = nil
        email = repair.email
        phase = .queued
        showWindow()
        start()
    }

    /// Un login tourne déjà : sa fenêtre revient devant, rien d'autre ne part.
    private func bringToFrontIfBusy() -> Bool {
        guard isBusy else { return false }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    private func showWindow() {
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
        resetBrowserState()
        if let repair = repairTarget {
            phase = .queued
            output = OutputBuffer()
            let me = UUID()
            attempt = me
            waiter = Task { [weak self] in
                guard let self else { return }
                await model.serializer.acquire()
                defer { model.serializer.release() }
                guard self.owns(me) else { return }
                await self.runRepair(repair, attempt: me)
            }
            return
        }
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
        let isNew = target == nil
        phase = isNew ? .searchingVault : .queued
        output = OutputBuffer()
        let me = UUID()
        attempt = me
        waiter = Task { [weak self] in
            guard let self else { return }
            // Nouveau compte : un jeton d'un an dans 1Password suffit à afficher les quotas tout de
            // suite ; sinon (aucun élément, pas de compte de service, `op` absent ou en échec) le login
            // privé part, une fois.
            if isNew {
                let lookup = await model.lookupOnePassword(emails: [trimmed])
                guard self.owns(me) else { return }
                var added = false
                if case .importToken(let secret) = OnePasswordRules.planForNewAccount(email: trimmed, lookup: lookup) {
                    added = await model.addAccount(account, onePasswordToken: secret)
                }
                // Annulé pendant l'écriture du jeton : plus rien ne touche la phase.
                guard self.owns(me) else { return }
                if added {
                    self.phase = .succeeded("Jeton 1Password importé pour \(trimmed) : 5 h et semaine, identité non vérifiée. "
                                            + "« Connecter » ajoute le détail par modèle.")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        if case .succeeded = self?.phase { self?.close() }
                    }
                    return
                }
                self.phase = .queued
            }
            await model.serializer.acquire()
            defer { model.serializer.release() }
            guard self.owns(me) else { return }
            await self.run(account: account, isNew: isNew, attempt: me)
        }
    }

    func retry() {
        if repairTarget != nil { start(); return }
        if target == nil || target?.email == nil { phase = .naming } else { start() }
    }

    func cancel() {
        // La tentative en cours perd la main : plus aucune de ses suites ne touche la phase ni le
        // modèle.
        attempt = UUID()
        waiter?.cancel()
        waiter = nil
        terminateProcess()
        if let repair = repairTarget {
            phase = .failed("Réparation annulée : QuotaBar n'a rien modifié dans l'emplacement « \(repair.slug) ».")
        } else {
            phase = target == nil ? .naming : .failed("Connexion annulée.")
        }
    }

    // MARK: - Lien d'autorisation

    private func resetBrowserState() {
        authorizeURL = nil
        browserNotice = nil
        outputHint = nil
        manualFlow = false
        manualCode = ""
        removeCaptureFile()
    }

    /// Lien d'autorisation à ouvrir dans une fenêtre privée : celui du flux automatique rangé
    /// par le script navigateur, sinon (`manual`) le lien affiché par `claude`.
    private func authorizeURLFound(_ url: URL, manual: Bool, attempt me: UUID) {
        guard attempt == me, authorizeURL == nil, isBusy else { return }
        authorizeURL = url
        manualFlow = manual
        outputHint = nil
        openAuthorizeURL()
    }

    /// Lien affiché par `claude` : repli si le script navigateur n'a rien rangé 3 s plus tard.
    private func printedURLFound(_ url: URL, attempt me: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.captureGrace) { [weak self] in
            self?.authorizeURLFound(url, manual: true, attempt: me)
        }
    }

    static let captureGrace: TimeInterval = 3

    /// Surveille le fichier du script navigateur jusqu'au lien, l'annulation ou le délai.
    private func watchCaptureFile(_ file: String, attempt me: UUID) {
        Task { [weak self] in
            let deadline = Date().addingTimeInterval(Self.maxWait)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, self.owns(me), self.authorizeURL == nil else { return }
                guard let data = FileManager.default.contents(atPath: file) else { continue }
                if let url = LoginBrowser.capturedURL(String(decoding: data, as: UTF8.self)) {
                    self.removeCaptureFile()
                    self.authorizeURLFound(url, manual: false, attempt: me)
                    return
                }
            }
        }
    }

    private func removeCaptureFile() {
        if let captureFile { try? FileManager.default.removeItem(atPath: captureFile) }
        captureFile = nil
    }

    /// Code du flux manuel, transmis à `claude` sur son entrée standard. Jamais journalisé.
    func sendManualCode() {
        let code = manualCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, let input = process?.standardInput as? Pipe else { return }
        input.fileHandleForWriting.write(Data((code + "\n").utf8))
        manualCode = ""
    }

    /// « Ouvrir à nouveau » : même fenêtre privée.
    func openAuthorizeURL() {
        guard let url = authorizeURL else { return }
        let opened = PrivateWindowOpener.open(url)
        browserNotice = PrivateBrowser.notice(opened, email: email.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func copyAuthorizeURL() {
        guard let url = authorizeURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    /// Vrai tant que la tentative `id` est celle en cours et n'a pas été annulée.
    private func owns(_ id: UUID) -> Bool {
        attempt == id && !Task.isCancelled
    }

    /// Ce qui distingue un login privé d'une réparation : dossier, environnement, lecture de
    /// l'entrée trousseau.
    private struct LoginSpec {
        let dir: String
        let email: String
        let environment: (_ path: String) -> [String: String]
        let read: () async -> Result<OAuthCredentials, AccountError>
        let modified: () async -> Date?
    }

    private func run(account: AccountConfig, isNew: Bool, attempt me: UUID) async {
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
        let keychain = model.keychain
        let spec = LoginSpec(
            dir: slotDir, email: email,
            environment: { PrivateSlot.environment(base: ProcessInfo.processInfo.environment, dir: slotDir, path: $0) },
            read: { await keychain.readPrivate(slotDir: slotDir) },
            modified: { await keychain.privateModificationDate(slotDir: slotDir) })
        await drive(spec, attempt: me) { [weak self] outcome, _ in
            guard let self else { return true }
            return await self.verify(account: account, email: email, slotDir: slotDir, isNew: isNew, outcome: outcome, attempt: me)
        }
    }

    /// Réparation d'un emplacement de session : même commande, `CLAUDE_SECURESTORAGE_CONFIG_DIR`
    /// seul. Le dossier est créé s'il manque (vide : c'est `claude` qui y range le login).
    private func runRepair(_ repair: SessionRepairTarget, attempt me: UUID) async {
        guard let model else { return }
        guard SessionSlot.isSessionSlot(repair.dir, usageRoot: model.usageRoot) else {
            fail("Emplacement de session invalide : \(repair.dir).")
            return
        }
        do {
            try FileManager.default.createDirectory(atPath: repair.dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            fail("Création de l'emplacement « \(repair.slug) » impossible : \(error.localizedDescription)")
            return
        }
        let keychain = model.keychain
        let service = SessionSlot.service(forDir: repair.dir)
        let spec = LoginSpec(
            dir: repair.dir, email: repair.email,
            environment: { SessionSlot.environment(base: ProcessInfo.processInfo.environment, dir: repair.dir, path: $0) },
            read: { await keychain.readService(service, allowUI: false) },
            modified: { await keychain.modificationDate(service: service) })
        await drive(spec, attempt: me) { [weak self] outcome, exited in
            guard let self else { return true }
            return await self.verifyRepair(repair, read: spec.read, outcome: outcome, loginExited: exited, attempt: me)
        }
    }

    /// Lance `claude auth login`, ouvre le lien en fenêtre privée, puis surveille l'entrée
    /// trousseau jusqu'au verdict de `verify` (vrai quand le flux est terminé), l'arrêt du
    /// processus, l'annulation ou le délai.
    private func drive(_ spec: LoginSpec, attempt me: UUID,
                       verify: @escaping (_ outcome: LoginOutcome, _ loginExited: Bool) async -> Bool) async {
        phase = .starting
        let lastSeen = await spec.modified()
        let baseline = Self.read(await spec.read())
        let startFacts: LoginBaseline
        switch baseline {
        case .facts(let facts): startFacts = .known(facts)
        case .absent: startFacts = .absent
        case .failed: startFacts = .unknown
        }
        let loginStarted = Date()
        guard owns(me) else { return }

        let shell: LoginShell
        do {
            shell = try await LoginShell.resolve()
        } catch {
            guard owns(me) else { return }
            fail("claude introuvable dans le PATH du shell de login : \(error.localizedDescription)")
            return
        }
        guard owns(me) else { return }

        let capture = BrowserCaptureFiles.prepare(appSupport: model?.appSupport)
        captureFile = capture?.file
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell.claudePath)
        process.arguments = PrivateSlot.loginArguments(email: spec.email)
        process.environment = LoginBrowser.environment(spec.environment(shell.path), helper: capture?.helper, file: capture?.file)
        process.currentDirectoryURL = URL(fileURLWithPath: spec.dir)
        // Entrée gardée ouverte : `claude` ne doit pas lire une fin de fichier et s'arrêter.
        process.standardInput = Pipe()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let buffer = output
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            buffer.append(data)
            if let url = buffer.takeAuthorizeURL() {
                Task { @MainActor [weak self] in self?.printedURLFound(url, attempt: me) }
            }
        }
        do {
            try process.run()
        } catch {
            fail("Lancement de claude impossible : \(error.localizedDescription)")
            return
        }
        self.process = process
        if let file = capture?.file { watchCaptureFile(file, attempt: me) }
        let started = Date()
        phase = .waiting(since: started)

        var watch = LoginWatch(baseline: startFacts, startedAt: loginStarted, lastSeen: lastSeen)
        while owns(me) {
            try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
            guard owns(me) else { return }
            var outcome = await changed(spec, watch: &watch)
            if outcome == .pending, !process.isRunning {
                // Dernière chance : l'entrée a pu être écrite juste avant la sortie.
                outcome = await changed(spec, watch: &watch)
            }
            guard owns(me) else { return }
            if outcome != .pending {
                let exited = !process.isRunning
                if await verify(outcome, exited) { return }
                guard owns(me) else { return }
                if exited {
                    let detail = buffer.tail(lines: 3)
                    fail("claude auth login s'est terminé sans login vérifiable." + (detail.isEmpty ? "" : "\n\(detail)"))
                    return
                }
                continue
            }
            if !process.isRunning {
                let detail = buffer.tail(lines: 3)
                fail("claude auth login s'est arrêté (code \(process.terminationStatus)) sans écrire de login utilisable."
                     + (detail.isEmpty ? "" : "\n\(detail)"))
                return
            }
            if authorizeURL == nil, Date().timeIntervalSince(started) > Self.urlGrace {
                // Lien non reconnu (sortie changée) : la fin de la sortie est montrée telle quelle.
                let hint = buffer.tail(lines: 4)
                outputHint = hint.isEmpty ? nil : hint
            }
            if Date().timeIntervalSince(started) > Self.maxWait {
                terminateProcess()
                fail("Aucune connexion après 5 min : délai dépassé."
                     + (repairTarget != nil ? " QuotaBar n'a rien modifié dans l'emplacement." : ""))
                return
            }
        }
    }

    /// Délai après lequel, sans lien reconnu, la sortie de `claude` est montrée.
    static let urlGrace: TimeInterval = 10

    /// Verdict d'un changement de l'entrée surveillée.
    private func changed(_ spec: LoginSpec, watch: inout LoginWatch) async -> LoginOutcome {
        let modified = await spec.modified()
        guard watch.isNew(modified) else { return .pending }
        let read = Self.read(await spec.read())
        return watch.record(modifiedAt: modified, read: read)
    }

    /// Profil de l'emplacement de session après le login : bon compte, autre compte (laissé tel
    /// quel, la décision revient à l'utilisateur), ou renouvellement d'une session ouverte (le
    /// login continue). Renvoie vrai quand le flux est terminé.
    private func verifyRepair(_ repair: SessionRepairTarget, read: () async -> Result<OAuthCredentials, AccountError>,
                              outcome: LoginOutcome, loginExited: Bool, attempt me: UUID) async -> Bool {
        guard let model else { return true }
        let previous = phase
        phase = .verifying
        let result = await read()
        guard owns(me) else { return true }
        guard case .success(let credentials) = result else {
            phase = previous
            return false
        }
        let fetched = await ProfileClient().fetch(token: credentials.accessToken)
        guard owns(me) else { return true }
        switch fetched {
        case .failure(let error):
            stopLoginProcess()
            model.sessionSlotChanged(slug: repair.slug)
            fail("Login écrit dans l'emplacement, mais vérification du profil impossible : \(AccountError(error).message). "
                 + "L'avertissement se mettra à jour au prochain contrôle.")
            return true
        case .success(let profile):
            switch SessionRepair.decide(expected: repair.email, profile: profile, outcome: outcome, loginExited: loginExited) {
            case .keepWaiting:
                phase = previous
                return false
            case .wrongAccount(let actual):
                stopLoginProcess()
                model.sessionSlotChanged(slug: repair.slug)
                fail(SessionRepair.wrongAccountMessage(expected: repair.email, actual: actual))
                return true
            case .repaired(let profile):
                stopLoginProcess()
                model.sessionSlotRepaired(slug: repair.slug, profile: profile)
                phase = .succeeded(SessionRepair.successMessage(email: profile.email, slug: repair.slug))
                return true
            }
        }
    }

    /// Profil de l'emplacement privé : l'e-mail doit être celui du compte. Seul un vrai login
    /// (`provesLogin`) est annoncé « connecté » ; un renouvellement au démarrage de `claude`
    /// n'est qu'une connexion déjà valide, et un refus sur un simple renouvellement laisse le
    /// login en cours continuer. Renvoie vrai quand le flux est terminé.
    private func verify(account: AccountConfig, email: String, slotDir: String, isNew: Bool,
                        outcome: LoginOutcome, attempt me: UUID) async -> Bool {
        guard let model else { return true }
        let previous = phase
        phase = .verifying
        let read = await model.keychain.readPrivate(slotDir: slotDir)
        guard owns(me) else { return true }
        guard case .success(let credentials) = read else {
            phase = previous
            return false
        }
        let fetched = await ProfileClient().fetch(token: credentials.accessToken)
        guard owns(me) else { return true }
        switch fetched {
        case .failure(let error):
            stopLoginProcess()
            // Nouveau compte : l'emplacement authentifié n'appartient à rien, il est refermé.
            // Compte existant : rien n'est retiré pour une erreur passagère.
            var note = ""
            if isNew {
                let cleared = await closeSlot(slotDir, isNew: true)
                guard owns(me) else { return true }
                note = cleared ? "" : " La déconnexion de l'emplacement privé sera refaite au prochain lancement."
            }
            fail("Vérification du profil impossible : \(AccountError(error).message). Réessayez." + note)
            return true
        case .success(let profile):
            switch IdentityCheck.verify(expected: email, profile: profile) {
            case .refused(let actual):
                if outcome == .renewedOnly {
                    // `claude` a seulement renouvelé l'ancien login : le login demandé est encore
                    // en cours dans le navigateur.
                    phase = previous
                    return false
                }
                stopLoginProcess()
                let cleared = await closeSlot(slotDir, isNew: isNew)
                guard owns(me) else { return true }
                model.identityRefused(account.id, actual: actual)
                fail(IdentityCheck.refusalMessage(expected: email, actual: actual, cleared: cleared))
                return true
            case .verified(let profile):
                stopLoginProcess()
                model.loginVerified(account, profile: profile, isNew: isNew)
                let text: String
                switch outcome {
                case .renewedOnly: text = "Connexion déjà valide (jeton renouvelé) : \(profile.email)."
                case .updated: text = "Identifiants mis à jour et vérifiés : \(profile.email)."
                default: text = "Connecté et vérifié : \(profile.email)."
                }
                phase = .succeeded(text)
                if outcome.provesLogin {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        if case .succeeded = self?.phase { self?.close() }
                    }
                }
                return true
            }
        }
    }

    /// `claude auth logout` dans l'emplacement privé (le sérialiseur est déjà pris par le login).
    /// Vrai seulement si `claude` a confirmé ; un nouveau compte voit alors son dossier retiré.
    private func closeSlot(_ slotDir: String, isNew: Bool) async -> Bool {
        guard let model else { return false }
        let result = await model.refresher.logout(slotDir: slotDir)
        if case .success(.abandoned(let pid)) = result { await DelegatedRefresher.waitForExit(pid) }
        guard case .success(.exited(0)) = result else { return false }
        if isNew { try? FileManager.default.removeItem(atPath: slotDir) }
        return true
    }

    /// `claude auth login` finit seul après le login ; sinon il est arrêté (SIGTERM) au bout de 5 s.
    private func stopLoginProcess() {
        let process = self.process
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if process?.isRunning == true { process?.terminate() }
        }
        (self.process?.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        self.process = nil
        removeCaptureFile()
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
        removeCaptureFile()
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

    /// Dernières lignes, séquences d'échappement retirées.
    func tail(lines: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        let text = LoginURL.stripEscapes(String(decoding: data, as: UTF8.self))
        return text.split(whereSeparator: \.isNewline).suffix(lines).joined(separator: "\n")
    }

    private var urlTaken = false

    /// Lien d'autorisation de la sortie, rendu une seule fois.
    func takeAuthorizeURL() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard !urlTaken, let url = LoginURL.authorizeURL(in: String(decoding: data, as: UTF8.self)) else { return nil }
        urlTaken = true
        return url
    }
}

/// Script navigateur de `claude` (`LoginBrowser.captureScript`) et fichier privé du lien.
enum BrowserCaptureFiles {
    /// Script dans `<appSupport>/QuotaBar/bin` (réécrit s'il diffère), fichier unique dans le
    /// dossier temporaire de l'utilisateur. nil en cas d'échec : `claude` reçoit alors le
    /// navigateur muet et le lien affiché sert de repli.
    static func prepare(appSupport: String?) -> (helper: String, file: String)? {
        guard let appSupport else { return nil }
        let fm = FileManager.default
        let bin = ((appSupport as NSString).appendingPathComponent("QuotaBar") as NSString).appendingPathComponent("bin")
        let helper = (bin as NSString).appendingPathComponent("authorize-browser.sh")
        do {
            try fm.createDirectory(atPath: bin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let current = fm.contents(atPath: helper).map { String(decoding: $0, as: UTF8.self) }
            if current != LoginBrowser.captureScript {
                try Data(LoginBrowser.captureScript.utf8).write(to: URL(fileURLWithPath: helper), options: .atomic)
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper)
        } catch {
            return nil
        }
        let file = (NSTemporaryDirectory() as NSString).appendingPathComponent("quotabar-authorize-\(UUID().uuidString).txt")
        return (helper, file)
    }
}

/// Ouvre le lien d'autorisation dans une fenêtre privée (`PrivateBrowser`), sinon dans le
/// navigateur par défaut.
enum PrivateWindowOpener {
    @MainActor
    static func open(_ url: URL) -> BrowserLaunch {
        let workspace = NSWorkspace.shared
        let installed = Set(PrivateBrowser.candidates.map(\.bundleID).filter {
            workspace.urlForApplication(withBundleIdentifier: $0) != nil
        })
        let preferred = URL(string: "https://example.com")
            .flatMap { workspace.urlForApplication(toOpen: $0) }
            .flatMap { Bundle(url: $0)?.bundleIdentifier }
        let launch = PrivateBrowser.launch(url: url, installed: installed, preferred: preferred)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch.executable)
        process.arguments = launch.arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return launch
        } catch {
            workspace.open(url)
            return BrowserLaunch(executable: launch.executable, arguments: [url.absoluteString], browserName: nil, isPrivate: false)
        }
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

    /// PATH du shell de login seul, sans exiger `claude` (recherche d'`op`). nil en cas d'échec.
    static func loginPath() async -> String? {
        await Task.detached { () -> String? in
            guard let lines = try? runLoginShell("printf '%s\\n' \"$PATH\""), let path = lines.last, path.contains("/") else {
                return nil
            }
            return path
        }.value
    }

    private static func resolveBlocking() throws -> LoginShell {
        let lines = try runLoginShell("command -v claude; printf '%s\\n' \"$PATH\"")
        guard lines.count >= 2, lines[0].hasPrefix("/") else { throw ResolveError.notFound }
        return LoginShell(claudePath: lines[0], path: lines[lines.count - 1])
    }

    /// `zsh -lc <script>`, sortie découpée en lignes ; 10 s au plus.
    private static func runLoginShell(_ script: String) throws -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", script]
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
        return text.split(whereSeparator: \.isNewline).map(String.init)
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
                Text(controller.target == nil
                     ? "Avec un compte de service 1Password configuré, un jeton d'un an rangé pour cet e-mail est "
                       + "importé s'il existe. Sinon, "
                       + "QuotaBar crée sa propre connexion Claude : une fenêtre privée du navigateur s'ouvre, "
                       + "connectez-vous avec cet e-mail, autorisez, et l'identité est vérifiée."
                     : "QuotaBar a sa propre connexion Claude pour ce compte, séparée de vos sessions de travail. "
                       + "Une fenêtre privée du navigateur s'ouvre : connectez-vous avec cet e-mail, autorisez, "
                       + "et l'identité est vérifiée.")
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
            case .searchingVault, .queued, .starting, .waiting, .verifying:
                if let repair = controller.repairTarget {
                    Text("claude connecte \(repair.email) dans l'emplacement de session « \(repair.slug) », celui qu'utilise "
                         + "super-claude. QuotaBar n'y écrit rien lui-même et vérifie le compte à la fin.")
                        .font(.system(size: 12)).foregroundStyle(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
                if let notice = controller.browserNotice {
                    Text(notice)
                        .font(.system(size: 12)).foregroundStyle(Palette.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if controller.manualFlow {
                    Text("Si la page affiche un code, collez-le ici :")
                        .font(.system(size: 12)).foregroundStyle(Palette.muted)
                    HStack {
                        SecureField("Code d'autorisation", text: $controller.manualCode)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { controller.sendManualCode() }
                        Button("Envoyer") { controller.sendManualCode() }
                            .disabled(controller.manualCode.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if let hint = controller.outputHint {
                    Text("Lien non reconnu dans la sortie de claude :\n\(hint)")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                HStack {
                    if controller.authorizeURL != nil {
                        Button("Ouvrir à nouveau") { controller.openAuthorizeURL() }
                            .help("Rouvre le lien d'autorisation dans une fenêtre privée.")
                        Button("Copier le lien") { controller.copyAuthorizeURL() }
                            .help("À coller dans une fenêtre privée si le navigateur n'en a pas ouvert.")
                    }
                    Spacer()
                    Button("Annuler") { controller.cancel() }
                        .keyboardShortcut(.cancelAction)
                }
            case .succeeded(let text):
                Label(text, systemImage: "checkmark.circle.fill")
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
        .frame(width: 440)
        .foregroundStyle(Palette.text)
        .background(Palette.background)
    }

    private var progressText: String {
        switch controller.phase {
        case .searchingVault: return "Recherche d'un jeton d'un an dans 1Password…"
        case .queued: return "En attente d'un renouvellement en cours…"
        case .verifying: return "Vérification de l'identité…"
        default: return "Connexion en cours dans le navigateur…"
        }
    }
}
#endif
