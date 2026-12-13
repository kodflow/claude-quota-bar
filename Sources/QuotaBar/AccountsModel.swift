#if os(macOS)
import AppKit
import Foundation
import QuotaCore
import SwiftUI

/// État observable de l'app : comptes suivis, état de chaque compte, compte actif, boucles.
///
/// L'usage de chaque compte se lit avec la connexion PRIVÉE de l'app (`PrivateSlot`), vérifiée
/// par e-mail ; le jeton d'un an sert de filet. Les jetons privés sont renouvelés par `claude`
/// lui-même (`DelegatedRefresher`), un à la fois, jamais pendant la veille. L'app n'écrit jamais
/// dans un emplacement de session de Claude Code.
@MainActor
final class AccountsModel: ObservableObject {
    @Published private(set) var accounts: [AccountConfig] = []
    @Published private(set) var states: [UUID: AccountPollState] = [:]
    @Published private(set) var detected: [String] = []
    @Published private(set) var activeSlug: String?
    @Published var lastStoreError: String?
    @Published var switchError: String?
    /// Problème de l'emplacement de session nommé par `~/.claude-usage/active` : autre compte,
    /// compte non suivi, dossier absent, aucune connexion ou connexion expirée (P4).
    @Published private(set) var activeSlotIssue: SessionSlotIssue?
    /// Résultat du dernier rangement de jeton d'un an.
    @Published var yearTokenMessage: String?
    /// Ligne ouverte en carte détaillée (survol), une seule à la fois.
    @Published private(set) var expandedID: UUID?
    /// Horloge de l'étiquette de barre de menus, avancée toutes les 30 s.
    @Published private(set) var clock = Date()

    private(set) var plan: PollPlan
    let refreshPolicy = RefreshPolicy()
    let appSupport = DelegatedRefresher.appSupportPath
    let refresher = DelegatedRefresher(timeout: RefreshTimeoutPolicy(), probeDir: DelegatedRefresher.defaultProbeDir,
                                       appSupport: DelegatedRefresher.appSupportPath)
    /// Un seul renouvellement ou login à la fois, tous comptes confondus.
    let serializer = AsyncSerializer()
    private(set) var wake = WakeGuard()
    private let uptime = SystemUptimeClock()
    private var wakeObservers: [NSObjectProtocol] = []
    private var profileCache = ProfileCache()
    private var fallbackThrottle = FallbackThrottle()
    private let profileClient = ProfileClient()
    private let probeClient = InferenceProbeClient()
    /// Lectures en cours : verrou par compte, renouvellement compris, et lectures autorisées
    /// mises en attente plutôt que perdues.
    private var gate = PollGate()
    let home: String
    let usageRoot: String
    let isDemo: Bool
    let login: LoginController
    private let store: AccountStore
    private let activeFile: ActiveAccountFile
    let keychain: KeychainReader
    private let client = UsageClient()
    private var loops: [UUID: Task<Void, Never>] = [:]

    // Réglages (T6).
    private let defaults: UserDefaults
    @Published private(set) var refreshMinutes: Int
    @Published private(set) var notificationsEnabled: Bool
    @Published var settingsOpen = false
    @Published var notificationError: String?
    let loginItem = LoginItemController()
    private let notifier = AlertNotifier()
    /// Alertes déjà vues (compte, fenêtre, reset, seuil), gardées entre deux lancements pour ne
    /// pas renotifier au démarrage une fenêtre déjà au-dessus d'un seuil.
    private var notified: Set<AlertKey>
    private var activeWatch: Task<Void, Never>?

    // 1Password, par un compte de service. `op` n'est appelé qu'à l'ajout d'un compte, au
    // lancement, sur geste explicite, après un 401 du jeton d'un an et au plus toutes les 6 h ;
    // jamais dans la boucle de lecture (quotas de requêtes du compte de service).
    /// Un seul passage `op` à la fois.
    private let onePasswordSerializer = AsyncSerializer()
    private var unauthorizedImports = UnauthorizedImportGuard()
    /// E-mails (normalisés) dont le jeton d'un an vient de 1Password, affichés « identité non vérifiée ».
    @Published private(set) var onePasswordEmails: Set<String>
    /// Passage `op` en cours.
    @Published private(set) var onePasswordBusy = false
    /// Un jeton de compte de service est rangé (attributs seulement, sans lire le jeton).
    @Published private(set) var hasServiceAccount = false
    /// Résultat du dernier import 1Password (geste explicite).
    @Published var onePasswordMessage: String?
    /// Résultat de la dernière vérification d'un jeton de compte de service.
    @Published var serviceAccountMessage: String?
    /// Compte-rendu sans secret de la dernière vérification réussie.
    @Published private(set) var serviceAccountReport: ServiceAccountReport?
    /// Jetons trouvés pour des e-mails non suivis, en mémoire seulement, pour « Ajouter ce compte ».
    private var discoveredTokens: [String: YearTokenSecret] = [:]
    private var lastOnePasswordSync: Date?
    private var onePasswordWatch: Task<Void, Never>?

    // Survol des lignes : délais d'entrée et de sortie, ordre figé tant que le pointeur est dedans.
    static let hoverEnterDelay: TimeInterval = 0.12
    static let hoverExitDelay: TimeInterval = 0.20
    static let expandDuration: TimeInterval = 0.22
    static let expandAnimation = Animation.easeInOut(duration: expandDuration)
    /// Plafond du panneau : hauteur visible de l'écran de l'item, moins 12 pt (StatusPanel.swift).
    @Published var maxPanelHeight: CGFloat = 600
    /// Pendant un défilement, les lignes passent sous le pointeur : survol coupé, repris après
    /// 150 ms sans mouvement. Aucune ouverture ni aucun repli (donc aucune animation de hauteur).
    static let scrollSettleDelay: TimeInterval = 0.30
    private(set) var isScrolling = false
    private var scrollSettle: DispatchWorkItem?
    private var hoverTask: Task<Void, Never>?
    /// Ligne dont l'ouverture est en attente (délai d'entrée en cours).
    private var pendingExpand: UUID?
    private var frozenOrder: [UUID] = []
    private var orderFrozen = false
    /// `QUOTABAR_FORCE_HOVER=<slug>` : ligne ouverte d'office, le vrai survol ne la referme pas.
    private var hoverPinned = false

    init(store: AccountStore = AccountStore(fileURL: AccountsModel.defaultStoreURL), home: String = NSHomeDirectory(),
         defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        let minutes = RefreshInterval.resolve(stored: defaults.object(forKey: SettingsKey.refreshMinutes) as? Int)
        refreshMinutes = minutes
        plan = PollPlan(interval: RefreshInterval.seconds(minutes: minutes))
        notificationsEnabled = defaults.bool(forKey: SettingsKey.notifyEnabled)
        notified = (defaults.data(forKey: SettingsKey.notifiedKeys))
            .flatMap { try? JSONDecoder().decode(Set<AlertKey>.self, from: $0) } ?? []
        onePasswordEmails = Set(defaults.stringArray(forKey: SettingsKey.onePasswordEmails) ?? [])
        self.home = home
        usageRoot = (home as NSString).appendingPathComponent(".claude-usage")
        activeFile = ActiveAccountFile(usageRoot: usageRoot)
        keychain = KeychainReader(home: home)
        let env = ProcessInfo.processInfo.environment
        isDemo = env["QUOTABAR_DEMO"] == "1" || env["QUOTABAR_DEMO_ACCOUNTS"] != nil
        login = LoginController()
        login.model = self
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                self?.clock = Date()
            }
        }

        if isDemo {
            loadDemo()
            return
        }
        do {
            if FileManager.default.fileExists(atPath: store.fileURL.path) {
                let (loaded, needsMigration) = try AccountStore.decode(Data(contentsOf: store.fileURL))
                accounts = loaded
                if needsMigration { persist() }
            }
        } catch {
            lastStoreError = "accounts.json illisible : \(error.localizedDescription)"
        }
        activeSlug = activeFile.read()
        if notificationsEnabled { notifier.install() }
        if let slug = env["QUOTABAR_FORCE_HOVER"], !slug.isEmpty { pinHover(slug: slug) }
        observeSleep()
        sweepOrphanSlots()
        restartAll()
        watchActiveFile()
        Task { await refreshDetected() }
        watchOnePassword()
    }

    /// Veille et réveil : aucun renouvellement pendant la veille ni dans les 60 s après le
    /// réveil ; une relecture de tous les comptes part juste après ce délai.
    private func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        wakeObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.wake.willSleep() }
        })
        wakeObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.wake.didWake(at: self.uptime.now())
                let delay = self.wake.quietPeriod + 1
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.restartAll() }
            }
        })
    }

    static var defaultStoreURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("QuotaBar", isDirectory: true).appendingPathComponent("accounts.json")
    }

    // MARK: - Compte actif

    /// Le compte actif : le compte dont l'e-mail est connecté dans l'emplacement actif, sinon le slug de `~/.claude-usage/active`, sinon l'entrée par défaut de `super-claude`.
    var activeAccount: AccountConfig? {
        ActiveAccountResolver.resolve(
            accounts: accounts, activeSlug: activeSlug,
            activeIdentityEmail: ActiveAccountResolver.identityEmail(usageRoot: usageRoot, slug: activeSlug), home: home)
    }

    /// Les autres comptes, du plus urgent au moins urgent ; ceux sans données à la fin.
    func others(now: Date) -> [AccountConfig] {
        let activeID = activeAccount?.id
        return accounts
            .filter { $0.id != activeID }
            .sorted { lhs, rhs in
                let l = urgency(lhs.id, now: now)?.score ?? -.infinity
                let r = urgency(rhs.id, now: now)?.score ?? -.infinity
                return l == r ? lhs.name < rhs.name : l > r
            }
    }

    /// Lignes sous la carte active : triées par urgence, mais dans un ordre figé tant que le
    /// pointeur est dans le popover (aucun retri pendant un survol ou une lecture).
    func rows(now: Date) -> [AccountConfig] {
        let current = others(now: now)
        guard orderFrozen else { return current }
        let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        frozenOrder = StableOrder.merge(frozen: frozenOrder, current: current.map(\.id))
        return frozenOrder.compactMap { byID[$0] }
    }

    // MARK: - Survol

    /// Le pointeur entre dans le popover (fige l'ordre) ou en sort (replie la ligne ouverte).
    func pointerInPopover(_ inside: Bool) {
        if inside {
            if !orderFrozen {
                frozenOrder = others(now: Date()).map(\.id)
                orderFrozen = true
            }
        } else {
            orderFrozen = false
            guard !hoverPinned else { return }
            schedule(after: Self.hoverExitDelay) { $0.setExpanded(nil) }
        }
    }

    /// Entrée sur une ligne : ouverte après 120 ms. Venant d'une autre ligne ouverte, son repli
    /// en attente est annulé et la bascule se fait en une seule animation.
    func hoverEnter(_ id: UUID, simulated: Bool = false) {
        guard simulated || !hoverPinned else { return }
        guard simulated || !isScrolling else { return }
        if expandedID == id {
            hoverTask?.cancel()
            pendingExpand = nil
            return
        }
        schedule(after: Self.hoverEnterDelay) { $0.setExpanded(id) }
        pendingExpand = id
    }

    /// Sortie d'une ligne : repliée après 200 ms, sauf si une autre ligne prend le relais.
    func hoverExit(_ id: UUID, simulated: Bool = false) {
        guard simulated || !hoverPinned else { return }
        guard simulated || !isScrolling else { return }
        if expandedID == id {
            // L'entrée sur la ligne suivante peut arriver avant cette sortie : elle l'emporte.
            if let pending = pendingExpand, pending != id { return }
            schedule(after: Self.hoverExitDelay) { $0.setExpanded(nil) }
        } else if pendingExpand == id {
            hoverTask?.cancel()
            pendingExpand = nil
        }
    }

    /// La liste défile : toute ouverture ou tout repli en attente est abandonné, la ligne ouverte
    /// reste ouverte, et le survol reprend 150 ms après le dernier mouvement.
    /// Nombre de défilements manuels : un ajustement automatique prévu avant n'a plus lieu.
    private(set) var manualScrollCount = 0

    /// Défilement manuel : le défilement est à l'utilisateur. La ligne ouverte se replie dès le
    /// premier mouvement (vers le bas, le décalage ne bouge pas), et aucune ligne ne s'ouvre ni ne
    /// se replie pendant le défilement et 300 ms après.
    func scrollActivity() {
        manualScrollCount += 1
        if !isScrolling {
            isScrolling = true
            hoverTask?.cancel()
            pendingExpand = nil
            if expandedID != nil, !hoverPinned { setExpanded(nil) }
        }
        scrollSettle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.isScrolling = false }
        scrollSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scrollSettleDelay, execute: work)
    }

    /// Fermeture du popover : tout replier, ordre libéré.
    func resetHover() {
        orderFrozen = false
        guard !hoverPinned else { return }
        hoverTask?.cancel()
        pendingExpand = nil
        expandedID = nil
    }

    func pinHover(slug: String) {
        guard let account = accounts.first(where: { $0.slug == slug }) else { return }
        hoverPinned = true
        expandedID = account.id
    }

    private func schedule(after delay: TimeInterval, _ action: @escaping @MainActor (AccountsModel) -> Void) {
        hoverTask?.cancel()
        pendingExpand = nil
        hoverTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.pendingExpand = nil
            action(self)
        }
    }

    private func setExpanded(_ id: UUID?) {
        guard expandedID != id else { return }
        withAnimation(Self.expandAnimation) { expandedID = id }
    }

    func urgency(_ id: UUID, now: Date) -> AccountUrgency? {
        snapshot(for: id).flatMap { AccountUrgency(snapshot: $0, now: now) }
    }

    /// Instantané affichable : seulement s'il est lié à l'e-mail du compte (P5).
    func snapshot(for id: UUID) -> UsageSnapshot? {
        guard let account = accounts.first(where: { $0.id == id }) else { return nil }
        return states[id]?.boundSnapshot(accountEmail: account.email)
    }

    /// Compte dont la barre de menus montre les puces : toujours le compte actif.
    var menuBarAccount: AccountConfig? {
        MenuBarSelection.account(accounts: accounts, active: activeAccount)
    }

    /// Vrai pour le compte importé `~/.claude` qui lit l'entrée par défaut de `super-claude` :
    /// y basculer revient à retirer le fichier `active`.
    func isDefaultAccount(_ account: AccountConfig) -> Bool {
        account.storage == .configDir && account.keychainServices(home: home).contains(KeychainNaming.defaultActiveService(home: home))
    }

    func canSwitch(to account: AccountConfig) -> Bool {
        account.isSwitchable(usageRoot: usageRoot) || isDefaultAccount(account)
    }

    /// Écrit le slug de manière atomique (ou retire le fichier pour le compte par défaut).
    func switchTo(_ account: AccountConfig) {
        guard !isDemo else {
            activeSlug = account.slug
            return
        }
        do {
            if account.isSwitchable(usageRoot: usageRoot) {
                try activeFile.write(account.slug)
            } else if isDefaultAccount(account) {
                try activeFile.clear()
            } else {
                switchError = "« \(account.name) » est importé hors de ~/.claude-usage : bascule impossible."
                return
            }
            switchError = nil
        } catch {
            switchError = "Bascule impossible : \(error.localizedDescription)"
        }
        activeSlug = activeFile.read()
        expandedID = nil
        // L'avertissement visait l'ancien emplacement : effacé, puis recalculé pour le nouveau.
        activeSlotIssue = nil
        Task { await checkSessionIdentities() }
    }

    /// Relit le fichier `active` toutes les 5 s : `super-claude` ou une autre instance peut l'écrire.
    /// L'identité réelle des emplacements de session est contrôlée au lancement, à chaque
    /// changement de slug, puis toutes les minutes (seule une entrée modifiée est réinterrogée).
    private func watchActiveFile() {
        activeWatch = Task { [weak self] in
            await self?.checkSessionIdentities()
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                let current = self.activeFile.read()
                ticks += 1
                if current != self.activeSlug {
                    self.activeSlug = current
                    self.activeSlotIssue = nil
                    await self.checkSessionIdentities()
                } else if ticks % 12 == 0 {
                    await self.checkSessionIdentities()
                }
            }
        }
    }

    /// P4 : pour chaque dossier `~/.claude-usage/<slug>`, l'uuid et l'e-mail du compte présent
    /// dans son emplacement de session, lus par `GET /api/oauth/profile` (lecture seule, Bearer),
    /// avec un cache `{service, date de modification}`. Écrit `identity.json` (non secret) dans le
    /// dossier et diagnostique l'emplacement actif en premier (une bascule l'affiche tout de
    /// suite). Un jeton expiré n'est jamais renouvelé ici.
    func checkSessionIdentities() async {
        guard !isDemo else { return }
        let fm = FileManager.default
        let slugs = ((try? fm.contentsOfDirectory(atPath: usageRoot)) ?? []).filter { name in
            var isDir: ObjCBool = false
            let path = (usageRoot as NSString).appendingPathComponent(name)
            return !name.hasPrefix(".") && name != "active" && fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
        let active = activeSlug
        if let active {
            let issue = await diagnoseSessionSlot(slug: active, active: true)
            // Un contrôle commencé avant une bascule ne publie rien pour l'ancien emplacement.
            if activeSlug == active, issue != activeSlotIssue { activeSlotIssue = issue }
        } else if activeSlotIssue != nil {
            activeSlotIssue = nil
        }
        for slug in slugs.sorted() where slug != active {
            let dir = managedDir(slug: slug)
            let service = SessionSlot.service(forDir: dir)
            guard let modified = await keychain.modificationDate(service: service) else { continue }
            _ = await sessionProfile(dir: dir, service: service, modified: modified, credentials: nil)
        }
    }

    /// Diagnostic d'un emplacement de session : dossier, identifiants, compte présent.
    func diagnoseSessionSlot(slug: String, active: Bool) async -> SessionSlotIssue? {
        let dir = managedDir(slug: slug)
        var isDir: ObjCBool = false
        let dirExists = FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) && isDir.boolValue
        let service = SessionSlot.service(forDir: dir)
        let modified = await keychain.modificationDate(service: service)
        let read: Result<OAuthCredentials, AccountError> = modified == nil
            ? .failure(.credentialsNotFound) : await keychain.readService(service, allowUI: false)
        let credentials = SessionCredentialState(read)
        var found: OAuthProfile?
        if let modified, case .success(let creds) = read {
            found = await sessionProfile(dir: dir, service: service, modified: modified, credentials: creds)
        }
        let expected = accounts.first(where: { $0.slug == slug })?.email
        let state = SessionSlotDiagnosis.diagnose(slug: slug, expectedEmail: expected, dirExists: dirExists,
                                                  credentials: credentials, found: found,
                                                  trackedEmails: accounts.compactMap(\.email), now: Date())
        return SessionSlotDiagnosis.issue(slug: slug, state: state, expectedEmail: expected, active: active)
    }

    /// Profil du compte présent dans un emplacement de session : cache, sinon
    /// `GET /api/oauth/profile` avec un jeton encore valide (écrit alors `identity.json`), sinon
    /// `identity.json` s'il a été écrit après la dernière modification de l'entrée.
    private func sessionProfile(dir: String, service: String, modified: Date, credentials: OAuthCredentials?) async -> OAuthProfile? {
        let key = ProfileCache.Key(service: service, modifiedAt: modified)
        if let cached = profileCache.profile(for: key) { return cached }
        var creds = credentials
        if creds == nil, case .success(let read) = await keychain.readService(service, allowUI: false) { creds = read }
        if let creds, !creds.isExpired(at: Date()), case .success(let fetched) = await profileClient.fetch(token: creds.accessToken) {
            profileCache.store(fetched, for: key)
            try? IdentityRecord(email: fetched.email, uuid: fetched.uuid, checkedAt: Date()).write(toDir: dir)
            return fetched
        }
        let path = (dir as NSString).appendingPathComponent(IdentityRecord.fileName)
        if let data = FileManager.default.contents(atPath: path), let record = try? IdentityRecord.decode(data),
           record.checkedAt >= modified {
            return OAuthProfile(email: record.email, uuid: record.uuid)
        }
        return nil
    }

    /// « Réparer » a abouti : `claude` a connecté le bon compte dans l'emplacement de session.
    func sessionSlotRepaired(slug: String, profile: OAuthProfile) {
        let dir = managedDir(slug: slug)
        profileCache.invalidate(service: SessionSlot.service(forDir: dir))
        try? IdentityRecord(email: profile.email, uuid: profile.uuid, checkedAt: Date()).write(toDir: dir)
        if activeSlotIssue?.slug == slug { activeSlotIssue = nil }
        Task { await checkSessionIdentities() }
    }

    /// L'emplacement a changé sans être réparé (autre compte connecté) : nouveau diagnostic.
    func sessionSlotChanged(slug: String) {
        profileCache.invalidate(service: SessionSlot.service(forDir: managedDir(slug: slug)))
        Task { await checkSessionIdentities() }
    }

    func reloadActive() {
        guard !isDemo else { return }
        let current = activeFile.read()
        guard current != activeSlug else { return }
        activeSlug = current
        activeSlotIssue = nil
        Task { await checkSessionIdentities() }
    }

    // MARK: - Réglages

    /// Choix de l'intervalle de base : appliqué tout de suite aux boucles, sans relancer l'app.
    func setRefreshMinutes(_ minutes: Int) {
        let resolved = RefreshInterval.resolve(stored: minutes)
        guard resolved != refreshMinutes else { return }
        refreshMinutes = resolved
        // En démo, les réglages restent en mémoire : rien n'est écrit pour le prochain lancement.
        if !isDemo { defaults.set(resolved, forKey: SettingsKey.refreshMinutes) }
        plan.interval = RefreshInterval.seconds(minutes: resolved)
        guard !isDemo else { return }
        // Chaque boucle garde son échéance en cours, ramenée au nouvel intervalle si celui-ci est
        // plus court ; un backoff 429 n'est jamais raccourci.
        let now = Date()
        for (index, account) in accounts.enumerated() {
            let state = states[account.id]
            let remaining = max(0, state?.nextAttemptAt?.timeIntervalSince(now) ?? plan.interval)
            let delay = (state?.isBackingOff(at: now) ?? false) ? remaining : min(remaining, plan.interval)
            startLoop(for: account, index: index, firstDelay: delay)
        }
    }

    /// Interrupteur de notification : la permission n'est demandée qu'à l'activation.
    func setNotificationsEnabled(_ on: Bool) {
        notificationError = nil
        guard on else {
            notificationsEnabled = false
            if !isDemo { defaults.set(false, forKey: SettingsKey.notifyEnabled) }
            return
        }
        guard AlertNotifier.isAvailable else {
            notificationError = "Notifications indisponibles hors de QuotaBar.app."
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let granted = await notifier.requestPermission()
            notificationsEnabled = granted
            if !isDemo { defaults.set(granted, forKey: SettingsKey.notifyEnabled) }
            if !granted {
                notificationError = "Notifications refusées : autorisez QuotaBar dans Réglages Système > Notifications."
            }
        }
    }

    /// Évalue toujours (pour tenir à jour les alertes vues), n'émet que si l'option est active.
    /// Seule une lecture réussie compte : une erreur laisse l'ancien instantané, déjà évalué.
    /// Seul un instantané de l'emplacement privé, lié à l'e-mail vérifié, déclenche une alerte.
    private func evaluateAlerts(account: AccountConfig, state: AccountPollState) {
        guard !isDemo, state.lastError == nil, state.snapshotSource == .privateSlot,
              let snapshot = state.boundSnapshot(accountEmail: account.email) else { return }
        let result = UsageAlerts.evaluate(accountID: account.id.uuidString, accountName: account.label,
                                          snapshot: snapshot, notified: notified)
        if result.notified != notified {
            notified = result.notified
            if let data = try? JSONEncoder().encode(notified) { defaults.set(data, forKey: SettingsKey.notifiedKeys) }
        }
        guard notificationsEnabled else { return }
        let now = Date()
        for alert in result.alerts { notifier.deliver(alert, now: now) }
    }

    // MARK: - Lecture

    /// Relance toutes les boucles ; `Actualiser` respecte un backoff 429 en cours.
    func restartAll() {
        guard !isDemo else { return }
        loops.values.forEach { $0.cancel() }
        loops.removeAll()
        let now = Date()
        for (index, account) in accounts.enumerated() {
            let backingOff = states[account.id]?.isBackingOff(at: now) ?? false
            let firstDelay = backingOff
                ? (states[account.id]?.nextAttemptAt?.timeIntervalSince(now) ?? plan.interval)
                : Double(index) * 2
            startLoop(for: account, index: index, firstDelay: firstDelay)
        }
    }

    private func startLoop(for account: AccountConfig, index: Int, firstDelay: TimeInterval) {
        let id = account.id
        loops[id]?.cancel()
        loops[id] = Task { [weak self] in
            var delay = firstDelay
            var cycle = 0
            while !Task.isCancelled {
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                guard !Task.isCancelled, let self else { return }
                await self.poll(id, allowUI: false)
                guard let state = self.states[id] else { return }
                delay = self.plan.nextDelay(after: state, now: Date(), refresh: self.refreshPolicy)
                // Décalage au premier tour seulement, et jamais au détriment d'un renouvellement.
                if cycle == 0, delay >= self.plan.interval {
                    delay += self.plan.staggerOffset(index: index, count: max(1, self.accounts.count))
                }
                cycle += 1
                self.states[id]?.nextAttemptAt = Date().addingTimeInterval(delay)
            }
        }
    }

    /// Lecture d'un compte. Le jeton proche de l'expiration (ou refusé en 401) est d'abord
    /// renouvelé par `claude` lui-même (`DelegatedRefresher`), puis l'usage est relu. Une seule
    /// lecture à la fois par compte : c'est aussi le verrou du renouvellement.
    private func poll(_ id: UUID, allowUI: Bool) async {
        guard accounts.contains(where: { $0.id == id }), gate.enter(id, allowUI: allowUI) else { return }
        var authorized = allowUI
        var replays = 0
        repeat {
            let stale = await pollOnce(id, allowUI: authorized)
            // Une lecture autorisée demandée pendant celle-ci est rejouée tout de suite ; une
            // lecture rendue caduque par un changement d'e-mail aussi (une fois).
            authorized = gate.leave(id)
            if !authorized, stale, replays == 0, accounts.contains(where: { $0.id == id }),
               gate.enter(id, allowUI: false) {
                replays += 1
                continue
            }
            if !authorized { break }
        } while true
    }

    /// Lecture d'un compte par son emplacement PRIVÉ. Le jeton proche de l'expiration (ou refusé
    /// en 401) est d'abord renouvelé par `claude` dans cet emplacement, sous les gardes ; l'usage
    /// n'est retenu que lié au profil vérifié. Quand la lecture privée ne donne rien, le jeton
    /// d'un an sert de filet. Jamais de lecture d'un emplacement de session pour l'usage.
    /// Renvoie vrai si le résultat a été jeté parce que l'e-mail du compte a changé entre-temps.
    @discardableResult
    private func pollOnce(_ id: UUID, allowUI: Bool) async -> Bool {
        guard let account = accounts.first(where: { $0.id == id }) else { return false }
        var state = states[id] ?? AccountPollState()
        guard let email = account.email, !email.isEmpty else {
            state.connection = .needsConnect
            return !commit(account, state, email: nil)
        }
        let slotDir = account.privateSlotDir(appSupport: appSupport)
        let service = PrivateSlot.service(forDir: slotDir)
        var read: SlotRead
        var unauthorized = false
        var refused: String?
        var usage = PrivateUsageOutcome.notAttempted

        switch await keychain.readPrivate(slotDir: slotDir, allowUI: allowUI) {
        case .failure(.credentialsNotFound):
            read = .absent
        case .failure(.loginRequired):
            read = .empty
        case .failure(let error):
            read = .unreadable
            state.recordFailure(error, at: Date())
        case .success(var creds):
            remember(creds, in: &state)
            guard creds.hasRefreshToken else {
                read = .empty
                break
            }
            read = .credentials(CredentialFacts(creds))
            var refreshed = false
            if refreshPolicy.trigger(expiresAt: creds.expiresAt, hasRefreshToken: true, now: Date()) != nil,
               let renewed = await delegatedRefresh(account, slotDir: slotDir, before: creds, state: &state) {
                creds = renewed
                refreshed = true
            }
            if creds.isExpired(at: Date()) {
                if state.refresh.isDefinitive(policy: refreshPolicy) {
                    unauthorized = true
                } else {
                    state.recordFailure(.tokenExpired, at: Date())
                }
                break
            }
            var result = await client.fetch(token: creds.accessToken)
            if case .failure(.unauthorized) = result, !refreshed,
               let renewed = await delegatedRefresh(account, slotDir: slotDir, before: creds, state: &state) {
                creds = renewed
                result = await client.fetch(token: creds.accessToken)
            }
            switch result {
            case .success(let snapshot):
                // Le profil est lu avec le jeton même qui a servi à l'usage.
                switch await verifiedProfile(service: service, token: creds.accessToken) {
                case .success(let profile):
                    switch IdentityCheck.verify(expected: email, profile: profile) {
                    case .verified(let profile):
                        usage = .success
                        state.refresh.rejectedAfterSuccess = false
                        state.verifiedEmail = profile.email
                        state.recordSuccess(snapshot, at: Date(), boundTo: profile.email, source: .privateSlot)
                    case .refused(let actual):
                        usage = .failed
                        refused = actual
                        state.verifiedEmail = nil
                        if state.snapshotSource == .privateSlot { state.dropSnapshot() }
                    }
                case .failure(let error):
                    // Sans identité vérifiée, l'instantané n'est pas retenu.
                    usage = .failed
                    state.recordFailure(AccountError(error), at: Date())
                }
            case .failure(.unauthorized):
                usage = .failed
                unauthorized = true
                state.recordFailure(.unauthorized, at: Date())
            case .failure(.rateLimited(let retryAfter)):
                usage = .rateLimited
                state.recordFailure(.rateLimited(retryAfter: retryAfter), at: Date())
            case .failure(let error):
                usage = .failed
                state.recordFailure(AccountError(error), at: Date())
            }
        }

        if let refused {
            state.connection = .refused(actual: refused)
        } else {
            state.connection = ConnectionRule.state(email: email, read: read, unauthorizedAfterRefresh: unauthorized,
                                                    previous: state.connection)
        }
        if ConnectionRule.usesFallback(state.connection, privateUsage: usage) {
            await yearTokenFallback(account, email: email, state: &state, allowUI: allowUI)
        }
        return !commit(account, state, email: email)
    }

    /// Retient l'état d'un tour, seulement si le compte existe encore avec le même e-mail : une
    /// lecture commencée avant un changement d'e-mail ne restaure ni l'ancien état ni ses alertes.
    @discardableResult
    private func commit(_ account: AccountConfig, _ state: AccountPollState, email: String?) -> Bool {
        guard let current = accounts.first(where: { $0.id == account.id }) else { return true }
        guard current.email == email else { return false }
        states[account.id] = state
        writeStatusFile()
        evaluateAlerts(account: current, state: state)
        return true
    }

    /// Profil de l'emplacement privé, en cache par empreinte du jeton qui a servi à la requête.
    private func verifiedProfile(service: String, token: String) async -> Result<OAuthProfile, UsageFetchError> {
        let key = ProfileCache.Key(service: service, token: token)
        if let cached = profileCache.profile(for: key) { return .success(cached) }
        let result = await profileClient.fetch(token: token)
        if case .success(let profile) = result { profileCache.store(profile, for: key) }
        return result
    }

    /// Filet d'un an : 5 h et semaine lus dans les en-têtes d'un `POST /v1/messages` minimal, au
    /// plus une fois toutes les 15 min par compte. L'instantané garde sa source (`yearToken`) :
    /// détail par modèle indisponible, ni alerte ni `status.json`.
    /// `allowUI` : « Autoriser l'accès », seul cas où la lecture peut ouvrir l'invite système.
    private func yearTokenFallback(_ account: AccountConfig, email: String, state: inout AccountPollState,
                                   allowUI: Bool) async {
        guard await keychain.hasYearToken(email: email) else { return }
        let now = Date()
        guard fallbackThrottle.canProbe(account.id, now: now) else { return }
        let token: String
        switch await keychain.readYearToken(email: email, allowUI: allowUI) {
        case .found(let value):
            token = value
        case .absent:
            return
        case .unreadable:
            // Jeton rangé mais illisible sans invite : « Autoriser l'accès », pas « aucun jeton ».
            state.recordFailure(.keychainInteractionRequired, at: now)
            return
        }
        fallbackThrottle.record(account.id, at: now)
        switch await probeClient.fetch(token: token) {
        case .success(let snapshot):
            unauthorizedImports.reset(account.id)
            state.recordSuccess(snapshot, at: now, boundTo: email, source: .yearToken)
        case .failure(let error):
            state.recordFailure(AccountError(error), at: now)
            // Jeton d'un an refusé : 1Password en a peut-être un plus récent. Un seul passage `op`
            // jusqu'à la prochaine lecture réussie ou au prochain jeton rangé.
            if case .unauthorized = error, unauthorizedImports.shouldImport(account.id) {
                let id = account.id
                Task { [weak self] in
                    guard let self else { return }
                    let lookup = await self.lookupOnePassword(emails: [email])
                    _ = await self.applyOnePassword(lookup, ids: [id], trigger: .unauthorized)
                }
            }
        }
    }

    /// Retient les échéances et la présence du refresh token, jamais leurs valeurs.
    private func remember(_ creds: OAuthCredentials, in state: inout AccountPollState) {
        state.subscriptionType = creds.subscriptionType
        state.rateLimitTier = creds.rateLimitTier
        state.tokenExpiresAt = creds.expiresAt
        state.tokenHasRefresh = creds.hasRefreshToken
        state.loginExpiresAt = creds.refreshTokenExpiresAt
        state.credentialsReadable = true
    }

    /// Vrai si le compte existe encore avec cet e-mail.
    private func stillTracked(_ id: UUID, email: String?) -> Bool {
        accounts.first(where: { $0.id == id }).map { $0.email == email } ?? false
    }

    /// Renouvellement délégué dans l'emplacement privé : `claude -p "/usage"`, puis relecture.
    /// Gardes : rien pendant la veille ni dans les 60 s après le réveil (vérifié encore au moment
    /// du lancement), un seul `claude` à la fois (sérialiseur global, gardé jusqu'à la fin réelle
    /// du processus), délai monotone sans SIGKILL, journal sans secret. Renvoie les identifiants
    /// relus si `expiresAt` a avancé, nil sinon.
    private func delegatedRefresh(_ account: AccountConfig, slotDir: String, before: OAuthCredentials,
                                  state: inout AccountPollState) async -> OAuthCredentials? {
        guard stillTracked(account.id, email: account.email), wake.allowsRefresh(at: uptime.now()),
              state.refresh.begin(at: Date()) else { return nil }
        if states[account.id] == nil { states[account.id] = state }
        states[account.id]?.refresh.inProgress = true
        await serializer.acquire()
        // Pendant l'attente : compte retiré ou changé, veille, ou login qui a remplacé l'entrée.
        guard stillTracked(account.id, email: account.email), !Task.isCancelled else {
            serializer.release()
            states[account.id]?.refresh.inProgress = false
            state.refresh.inProgress = false
            return nil
        }
        var current = before
        if case .success(let fresh) = await keychain.readPrivate(slotDir: slotDir) { current = fresh }
        let alreadyNew = RefreshPolicy.didAdvance(before: before.expiresAt, after: current.expiresAt)
        var exit = DelegatedRefresher.Exit.skipped
        var launchFailure: String?
        if !alreadyNew {
            let id = account.id
            let email = account.email
            let gate: @Sendable () async -> Bool = { [weak self] in
                await MainActor.run {
                    guard let self else { return false }
                    return self.wake.allowsRefresh(at: self.uptime.now()) && self.stillTracked(id, email: email)
                }
            }
            switch await refresher.refresh(slotDir: slotDir, shouldLaunch: gate) {
            case .success(let value): exit = value
            case .failure(let failure): launchFailure = "\(failure)"
            }
        }
        if case .abandoned(let pid) = exit {
            // Le processus vit encore : le sérialiseur reste pris jusqu'à sa fin réelle.
            let serializer = serializer
            Task.detached {
                await DelegatedRefresher.waitForExit(pid)
                serializer.release()
            }
        } else {
            serializer.release()
        }
        let after = await keychain.readPrivate(slotDir: slotDir)
        let renewed: OAuthCredentials? = if case .success(let value) = after { value } else { nil }
        let advanced = RefreshPolicy.didAdvance(before: before.expiresAt, after: renewed?.expiresAt)
        RefreshLog.append(RefreshLogEntry(at: Date(), accountID: account.id,
                                          outcome: "\(launchFailure.map { "failed(\($0))" } ?? exit.label) advanced=\(advanced)",
                                          expiresBefore: before.expiresAt, expiresAfter: renewed?.expiresAt,
                                          refreshExpiresBefore: before.refreshTokenExpiresAt,
                                          refreshExpiresAfter: renewed?.refreshTokenExpiresAt))
        guard accounts.contains(where: { $0.id == account.id }) else { return nil }
        states[account.id]?.refresh.inProgress = false
        if advanced, let renewed {
            state.refresh.recordSuccess(at: Date())
            remember(renewed, in: &state)
            return renewed
        }
        if exit == .skipped && launchFailure == nil {
            // Rien n'a été lancé (veille, garde) : pas un échec.
            state.refresh.inProgress = false
            return nil
        }
        state.refresh.recordFailure(at: Date(), policy: refreshPolicy)
        return nil
    }

    /// Relit un compte tout de suite et relance sa boucle.
    func pollNow(_ id: UUID, allowUI: Bool = false) {
        Task {
            await poll(id, allowUI: allowUI)
            if let index = accounts.firstIndex(where: { $0.id == id }) {
                let delay = states[id].map { plan.nextDelay(after: $0, now: Date(), refresh: refreshPolicy) } ?? plan.interval
                states[id]?.nextAttemptAt = Date().addingTimeInterval(delay)
                startLoop(for: accounts[index], index: index, firstDelay: delay)
            }
        }
    }

    /// Repli : `security` a échoué, l'utilisateur accepte l'invite système du trousseau.
    func authorizeKeychain(for id: UUID) {
        pollNow(id, allowUI: true)
    }

    /// Diagnostic : `status.json` à côté de `accounts.json`, jamais de jeton. Un instantané n'y est
    /// écrit que s'il vient de l'emplacement privé et qu'il est lié à l'e-mail vérifié
    /// (`verifiedEmail`) ; le nom est alors cet e-mail vérifié.
    private func writeStatusFile() {
        struct Entry: Encodable {
            let name: String
            let email: String?
            let verifiedEmail: String?
            let slug: String
            let dir: String
            let storage: String
            let active: Bool
            let connection: String
            let plan: String?
            let source: String?
            let snapshot: UsageSnapshot?
            let seenAt: Date?
            let loginExpiresAt: Date?
            let error: String?
        }
        let activeID = activeAccount?.id
        let entries = accounts.map { account -> Entry in
            let state = states[account.id]
            let bound = state?.snapshotSource == .privateSlot
                && SnapshotBinding.isBound(snapshotEmail: state?.snapshotEmail, accountEmail: account.email)
            let verified = bound ? state?.snapshotEmail : nil
            return Entry(name: verified ?? account.label, email: account.email, verifiedEmail: verified,
                         slug: account.slug, dir: account.dir, storage: account.storage.rawValue,
                         active: account.id == activeID, connection: Self.connectionCode(state?.connection ?? .needsConnect),
                         plan: state?.subscriptionType, source: bound ? SnapshotSource.privateSlot.rawValue : nil,
                         snapshot: bound ? state?.lastGood : nil, seenAt: bound ? state?.lastGoodAt : nil,
                         loginExpiresAt: state?.loginExpiresAt, error: state?.lastError?.message)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let url = store.fileURL.deletingLastPathComponent().appendingPathComponent("status.json")
        try? encoder.encode(entries).write(to: url, options: .atomic)
        PopoverSnapshot.renderIfRequested(model: self)
    }

    private static func connectionCode(_ state: ConnectionState) -> String {
        switch state {
        case .connected: return "connected"
        case .needsConnect: return "needsConnect"
        case .reconnectRequired: return "reconnectRequired"
        case .refused: return "refused"
        }
    }

    // MARK: - Gestion des comptes

    /// Dossier d'un nouveau compte créé par l'app.
    func managedDir(slug: String) -> String {
        (usageRoot as NSString).appendingPathComponent(slug)
    }

    func uniqueSlug(for name: String) -> String {
        var taken = Set(accounts.map(\.slug))
        taken.insert("active")
        return Slug.unique(name, taken: taken)
    }

    /// Compte à créer pour un e-mail : son dossier de session est `~/.claude-usage/<slug de
    /// l'e-mail>` (bascule de `super-claude`), son usage passe par son emplacement privé.
    func newAccount(email: String) -> AccountConfig {
        let slug = uniqueSlug(for: email)
        return AccountConfig(name: email, slug: slug, dir: managedDir(slug: slug), storage: .secureStorageDir, email: email)
    }

    /// Login privé vérifié : le compte est enregistré (s'il est nouveau) ou mis à jour, puis lu.
    func loginVerified(_ account: AccountConfig, profile: OAuthProfile, isNew: Bool) {
        var account = account
        account.email = profile.email
        account.name = profile.email
        if let index = accounts.firstIndex(where: { $0.id == account.id }) {
            if !EmailIdentity.same(accounts[index].email, profile.email) { states[account.id]?.dropSnapshot() }
            accounts[index] = account
        } else if isNew {
            accounts.append(account)
        }
        var state = states[account.id] ?? AccountPollState()
        state.connection = .connected
        state.verifiedEmail = profile.email
        state.refresh = RefreshState()
        states[account.id] = state
        persist()
        pollNow(account.id)
    }

    /// Le navigateur a connecté un autre compte : rien n'est gardé.
    func identityRefused(_ id: UUID, actual: String) {
        guard var state = states[id] else { return }
        state.connection = .refused(actual: actual)
        states[id] = state
        writeStatusFile()
    }

    /// Range (ou remplace) le jeton d'un an d'un compte dans l'élément de l'app.
    func storeYearToken(_ pasted: String, for id: UUID) {
        // Démo : aucune écriture ni aucun appel réseau.
        guard !isDemo else {
            yearTokenMessage = "Indisponible en démo."
            return
        }
        guard let account = accounts.first(where: { $0.id == id }), let email = account.email else {
            yearTokenMessage = "Choisissez un compte qui a un e-mail."
            return
        }
        Task { [weak self] in
            do {
                try await YearTokenStore.store(pasted, email: email, gesture: true)
                guard let self else { return }
                self.yearTokenMessage = "Jeton d'un an rangé pour \(email)."
                self.markYearToken(email: email, origin: .pasted)
                self.unauthorizedImports.reset(id)
                self.fallbackThrottle.reset(id)
                self.pollNow(id)
            } catch {
                self?.yearTokenMessage = "Rangement impossible : \(error.localizedDescription)"
            }
        }
    }

    // MARK: - 1Password

    /// Vrai si le jeton d'un an de ce compte vient de 1Password (identité non vérifiée).
    func yearTokenFromOnePassword(_ account: AccountConfig) -> Bool {
        account.email.map { onePasswordEmails.contains(EmailIdentity.normalize($0)) } ?? false
    }

    /// `op` avec le jeton du compte de service dans son environnement (jamais en argument) :
    /// emplacements habituels, sinon PATH du shell de login. nil si `op` est introuvable.
    nonisolated private static func makeImporter(token: ServiceAccountToken) async -> OnePasswordImporter<ProcessCommandRunner>? {
        let isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
        var path: String?
        var executable = OnePassword.locate(loginPath: nil, isExecutable: isExecutable)
        if executable == nil, let loginPath = await LoginShell.loginPath() {
            executable = OnePassword.locate(loginPath: loginPath, isExecutable: isExecutable)
            path = loginPath
        }
        guard let executable else { return nil }
        let environment = OnePassword.environment(base: ProcessInfo.processInfo.environment, serviceToken: token, path: path)
        return OnePasswordImporter(runner: ProcessCommandRunner(), executable: executable, environment: environment)
    }

    /// Un passage `op` pour ces e-mails, un seul à la fois, hors du thread principal (60 s par
    /// appel, SIGTERM au-delà ; l'annulation de la tâche arrête `op`). Sans jeton de compte de
    /// service rangé, aucun appel. Démo : aucun appel.
    func lookupOnePassword(emails: [String]) async -> OnePasswordLookup {
        guard !isDemo else { return .unavailable(.notInstalled) }
        guard let token = await keychain.readServiceAccountToken() else { return .unavailable(.noServiceToken) }
        await onePasswordSerializer.acquire()
        onePasswordBusy = true
        let lookup: OnePasswordLookup
        if let importer = await Self.makeImporter(token: token) {
            lookup = await importer.lookup(emails: emails)
        } else {
            lookup = .unavailable(.notInstalled)
        }
        onePasswordBusy = false
        onePasswordSerializer.release()
        return lookup
    }

    /// Range les jetons trouvés dans l'élément de trousseau de l'app (compte = e-mail) et relit
    /// les comptes concernés. Un passage automatique ne réécrit jamais un jeton identique.
    private func applyOnePassword(_ lookup: OnePasswordLookup, ids: [UUID],
                                  trigger: OnePasswordTrigger) async -> (imported: [String], missing: [String]) {
        var imported: [String] = []
        var missing: [String] = []
        for id in ids {
            guard let email = accounts.first(where: { $0.id == id })?.email, let entry = lookup.entry(for: email) else { continue }
            switch entry {
            case .found(let secret):
                let current = await keychain.readYearToken(email: email, allowUI: false)
                // Jeton rangé illisible : un passage automatique n'écrit rien (aucune invite).
                guard OnePasswordRules.shouldStore(current: current, with: secret, trigger: trigger),
                      stillTracked(id, email: email) else { continue }
                do {
                    try await YearTokenStore.store(secret.value, email: email, gesture: trigger.isExplicitGesture)
                } catch {
                    continue
                }
                markYearToken(email: email, origin: .vault)
                unauthorizedImports.reset(id)
                fallbackThrottle.reset(id)
                imported.append(email)
                pollNow(id)
            case .notFound, .invalid:
                missing.append(email)
            }
        }
        return (imported, missing)
    }

    /// Passage pour tous les comptes qui ont un e-mail : au lancement, puis au plus toutes les 6 h
    /// pour capter un jeton remplacé dans 1Password. Silencieux, aucun appel sans compte de service.
    private func syncFromOnePassword(trigger: OnePasswordTrigger) async {
        guard !isDemo, lastStoreError == nil else { return }
        hasServiceAccount = await keychain.hasServiceAccountToken()
        guard hasServiceAccount else { return }
        let targets = accounts.filter { $0.email.map(EmailIdentity.isPlausible) ?? false }
        guard !targets.isEmpty else { return }
        lastOnePasswordSync = Date()
        let lookup = await lookupOnePassword(emails: targets.compactMap(\.email))
        _ = await applyOnePassword(lookup, ids: targets.map(\.id), trigger: trigger)
    }

    /// Lancement, puis resynchronisation quand elle est due (vérifiée toutes les 30 min, jamais
    /// dans la boucle de lecture).
    private func watchOnePassword() {
        onePasswordWatch = Task { [weak self] in
            await self?.syncFromOnePassword(trigger: .startup)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30 * 60 * 1_000_000_000)
                guard let self else { return }
                if OnePasswordRules.resyncDue(last: self.lastOnePasswordSync, now: Date()) {
                    await self.syncFromOnePassword(trigger: .resync)
                }
            }
        }
    }

    /// « Importer depuis 1Password » : geste explicite, remplace le jeton d'un an rangé. Le
    /// résultat s'affiche dans les réglages.
    func importFromOnePassword(_ ids: [UUID]) {
        guard !isDemo else {
            onePasswordMessage = "Indisponible en démo."
            return
        }
        let targets = ids.filter { id in accounts.first(where: { $0.id == id })?.email.map(EmailIdentity.isPlausible) ?? false }
        guard !targets.isEmpty else {
            onePasswordMessage = "Choisissez un compte qui a un e-mail."
            return
        }
        settingsOpen = true
        onePasswordMessage = "Recherche dans 1Password…"
        Task { [weak self] in
            guard let self else { return }
            let emails = targets.compactMap { id in self.accounts.first(where: { $0.id == id })?.email }
            self.lastOnePasswordSync = Date()
            let lookup = await self.lookupOnePassword(emails: emails)
            let result = await self.applyOnePassword(lookup, ids: targets, trigger: .manual)
            self.onePasswordMessage = Self.onePasswordSummary(lookup, imported: result.imported, missing: result.missing)
        }
    }

    static func unavailableText(_ reason: OnePasswordLookup.Unavailable) -> String {
        switch reason {
        case .notInstalled: return "op introuvable (/opt/homebrew/bin, /usr/local/bin ou PATH du shell)."
        case .noServiceToken: return "aucun jeton de compte de service rangé."
        case .notServiceAccount: return "ce jeton n'est pas celui d'un compte de service."
        case .failed: return "op a échoué (jeton refusé, réseau ou quota de requêtes du compte de service)."
        case .timedOut: return "pas de réponse en \(Int(OnePassword.timeout)) s."
        case .cancelled: return "annulé."
        }
    }

    static func onePasswordSummary(_ lookup: OnePasswordLookup, imported: [String], missing: [String]) -> String {
        switch lookup {
        case .unavailable(let reason):
            return "Import 1Password impossible, " + unavailableText(reason)
        case .completed:
            var parts: [String] = []
            if !imported.isEmpty { parts.append("jeton importé pour \(imported.joined(separator: ", ")) (identité non vérifiée)") }
            if !missing.isEmpty { parts.append("aucun jeton valable pour \(missing.joined(separator: ", "))") }
            return "Import 1Password terminé, " + (parts.isEmpty ? "jetons déjà à jour." : parts.joined(separator: " ; ") + ".")
        }
    }

    /// Jeton de compte de service collé : TESTÉ avant d'être rangé (`op whoami` = compte de
    /// service, coffres, recherche des jetons). Réussite : rangé dans l'élément de l'app (remplace
    /// l'existant), compte-rendu sans secret, puis import pour tous les comptes avec les jetons déjà
    /// lus (aucun appel de plus). Échec : rien n'est remplacé.
    func installServiceAccount(_ pasted: String) {
        guard !isDemo else {
            serviceAccountMessage = "Indisponible en démo."
            return
        }
        guard let token = ServiceAccountToken(pasted) else {
            serviceAccountMessage = "Jeton invalide : il commence par « \(OnePassword.serviceTokenPrefix) »."
            return
        }
        serviceAccountMessage = "Vérification du jeton auprès de 1Password…"
        serviceAccountReport = nil
        Task { [weak self] in
            guard let self else { return }
            await self.onePasswordSerializer.acquire()
            self.onePasswordBusy = true
            let result: Result<OnePasswordScan, OnePasswordLookup.Unavailable>
            if let importer = await Self.makeImporter(token: token) {
                result = await importer.verifyServiceAccount()
            } else {
                result = .failure(.notInstalled)
            }
            self.onePasswordBusy = false
            self.onePasswordSerializer.release()
            switch result {
            case .failure(let reason):
                self.serviceAccountMessage = "Échec : " + Self.unavailableText(reason) + " Rien n'a été remplacé."
            case .success(let scan):
                do {
                    try await YearTokenStore.storeServiceAccount(token)
                } catch {
                    self.serviceAccountMessage = "Jeton valable, mais rangement impossible : \(error.localizedDescription)"
                    return
                }
                self.hasServiceAccount = true
                let tracked = self.accounts.compactMap(\.email)
                let report = ServiceAccountReport.make(scan: scan, trackedEmails: tracked)
                self.serviceAccountReport = report
                self.discoveredTokens = scan.tokens.filter { report.untracked.contains($0.key) }
                self.serviceAccountMessage = "Jeton de compte de service vérifié et rangé."
                self.lastOnePasswordSync = Date()
                let ids = self.accounts.filter { $0.email != nil }.map(\.id)
                _ = await self.applyOnePassword(scan.lookup(emails: tracked), ids: ids, trigger: .rotation)
            }
        }
    }

    /// « Ajouter ce compte » depuis le compte-rendu : jamais d'ajout silencieux.
    func addDiscoveredAccount(_ email: String) {
        let key = EmailIdentity.normalize(email)
        guard let secret = discoveredTokens[key], EmailIdentity.isPlausible(email) else { return }
        let account = newAccount(email: email)
        Task { [weak self] in
            guard let self, await self.addAccount(account, onePasswordToken: secret) else { return }
            self.discoveredTokens[key] = nil
            self.serviceAccountReport?.untracked.removeAll { $0 == key }
            self.serviceAccountReport?.matched.append(email)
        }
    }

    /// Nouveau compte dont le jeton d'un an a été trouvé dans 1Password. Jeton rangé, compte
    /// enregistré et lu tout de suite (5 h et semaine). La connexion privée reste à créer pour le
    /// détail par modèle et l'identité vérifiée. Faux si le compte est déjà suivi ou si le
    /// rangement échoue : le login privé prend alors le relais.
    func addAccount(_ account: AccountConfig, onePasswordToken secret: YearTokenSecret) async -> Bool {
        guard !isDemo, let email = account.email,
              !accounts.contains(where: { $0.id == account.id || EmailIdentity.same($0.email, email) }) else { return false }
        do {
            try await YearTokenStore.store(secret.value, email: email, gesture: true)
        } catch {
            return false
        }
        // Pendant l'écriture, hors du fil principal : l'ajout a pu être annulé, ou le compte (ou
        // son slug) pris par un autre ajout.
        guard !Task.isCancelled,
              !accounts.contains(where: { $0.id == account.id || EmailIdentity.same($0.email, email) }) else { return false }
        var account = account
        if account.dir == managedDir(slug: account.slug),
           accounts.contains(where: { $0.slug == account.slug || $0.dir == account.dir }) {
            let fresh = newAccount(email: email)
            account.slug = fresh.slug
            account.dir = fresh.dir
        }
        guard !accounts.contains(where: { $0.slug == account.slug || $0.dir == account.dir }) else { return false }
        markYearToken(email: email, origin: .vault)
        accounts.append(account)
        var state = AccountPollState()
        state.connection = .needsConnect
        states[account.id] = state
        persist()
        fallbackThrottle.reset(account.id)
        unauthorizedImports.reset(account.id)
        pollNow(account.id)
        return true
    }

    enum YearTokenOrigin { case pasted, vault }

    /// Retient l'origine du jeton d'un an rangé pour cet e-mail (aucun secret).
    private func markYearToken(email: String, origin: YearTokenOrigin) {
        let key = EmailIdentity.normalize(email)
        var next = onePasswordEmails
        if origin == .vault { next.insert(key) } else { next.remove(key) }
        guard next != onePasswordEmails else { return }
        onePasswordEmails = next
        defaults.set(next.sorted(), forKey: SettingsKey.onePasswordEmails)
    }

    /// Change l'e-mail d'un compte : l'ancienne connexion privée ne vaut plus, reconnexion requise.
    func setEmail(_ id: UUID, to email: String) {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard EmailIdentity.isPlausible(trimmed), let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        guard !EmailIdentity.same(accounts[index].email, trimmed) else { return }
        accounts[index].email = trimmed
        accounts[index].name = trimmed
        states[id]?.dropSnapshot()
        states[id]?.verifiedEmail = nil
        persist()
        pollNow(id)
    }

    /// Importe un dossier existant (`~/.claude`, `~/.claude-*`) utilisé comme `CLAUDE_CONFIG_DIR`.
    func importConfigDir(_ configDir: String, name: String) {
        let normalized = KeychainNaming.normalize(configDir, home: home)
        guard !accounts.contains(where: { $0.storage == .configDir && KeychainNaming.normalize($0.dir, home: home) == normalized }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? ConfigDirDiscovery.defaultLabel(for: normalized) : trimmed
        let account = AccountConfig(name: finalName, slug: uniqueSlug(for: finalName), dir: normalized, storage: .configDir,
                                    email: EmailIdentity.isPlausible(finalName) ? finalName : nil)
        accounts.append(account)
        persist()
        pollNow(account.id)
        Task { await refreshDetected() }
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        // Le slug ne change pas : il nomme le dossier et le fichier `active`.
        accounts[index].name = trimmed
        persist()
    }

    func remove(_ id: UUID) {
        // La connexion privée du compte est fermée par `claude` lui-même, puis son dossier retiré.
        if let account = accounts.first(where: { $0.id == id }), !isDemo {
            let slotDir = account.privateSlotDir(appSupport: appSupport)
            let refresher = refresher
            let serializer = serializer
            let appSupport = appSupport
            Task { [weak self] in
                let cleared = await Self.closePrivateSlot(slotDir, appSupport: appSupport, refresher: refresher, serializer: serializer)
                if !cleared {
                    self?.lastStoreError = "Déconnexion privée de \(account.label) en attente : nouvel essai au prochain lancement."
                }
            }
        }
        gate.forget(id)
        loops[id]?.cancel()
        loops[id] = nil
        accounts.removeAll { $0.id == id }
        states[id] = nil
        if expandedID == id { expandedID = nil }
        persist()
        Task { await refreshDetected() }
    }

    /// `claude auth logout` dans un emplacement privé, puis retrait du dossier. Le dossier n'est
    /// retiré que si `claude` a confirmé la déconnexion : sinon il reste, et c'est lui qui garde la
    /// trace du nettoyage à refaire (`sweepOrphanSlots`). Vrai si l'emplacement est vidé.
    nonisolated static func closePrivateSlot(_ slotDir: String, appSupport: String, refresher: DelegatedRefresher,
                                             serializer: AsyncSerializer) async -> Bool {
        guard PrivateSlot.isPrivate(slotDir, appSupport: appSupport) else { return false }
        guard FileManager.default.fileExists(atPath: slotDir) else { return true }
        await serializer.acquire()
        let result = await refresher.logout(slotDir: slotDir)
        if case .success(.abandoned(let pid)) = result { await DelegatedRefresher.waitForExit(pid) }
        serializer.release()
        guard case .success(.exited(0)) = result else { return false }
        try? FileManager.default.removeItem(atPath: slotDir)
        return true
    }

    /// Au lancement : les emplacements privés sans compte (déconnexion restée en attente) sont
    /// refermés.
    private func sweepOrphanSlots() {
        // accounts.json illisible : tout paraîtrait orphelin. Ne rien toucher.
        guard !isDemo, lastStoreError == nil else { return }
        let root = PrivateSlot.root(appSupport: appSupport)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        let orphans = PrivateSlot.orphans(slotNames: names, accountIDs: accounts.map(\.id))
        guard !orphans.isEmpty else { return }
        let refresher = refresher
        let serializer = serializer
        let appSupport = appSupport
        Task { [weak self] in
            var pending = 0
            for name in orphans {
                let dir = (root as NSString).appendingPathComponent(name)
                if !(await Self.closePrivateSlot(dir, appSupport: appSupport, refresher: refresher, serializer: serializer)) {
                    pending += 1
                }
            }
            if pending > 0 {
                self?.lastStoreError = "\(pending) déconnexion(s) privée(s) en attente : claude est-il installé ?"
            }
        }
    }

    func refreshDetected() async {
        guard !isDemo else { return }
        let tracked = Set(accounts.filter { $0.storage == .configDir }.map { KeychainNaming.normalize($0.dir, home: home) })
        var found: [String] = []
        for dir in ConfigDirDiscovery.candidates(home: home) where !tracked.contains(dir) {
            if await keychain.hasCredentials(configDir: dir) { found.append(dir) }
        }
        detected = found
    }

    private func persist() {
        guard !isDemo else { return }
        do {
            try store.save(accounts)
            lastStoreError = nil
        } catch {
            lastStoreError = "Échec d'écriture de accounts.json : \(error.localizedDescription)"
        }
    }

    // MARK: - Dialogues

    func presentAddAccount() {
        login.present(target: nil)
    }

    /// « Suivre ce compte » : ajout du compte trouvé dans un emplacement de session, par le
    /// chemin habituel (1Password, sinon login privé vérifié).
    func presentFollow(email: String) {
        guard !accounts.contains(where: { EmailIdentity.same($0.email, email) }) else { return }
        login.present(target: nil, prefill: email)
    }

    /// « Réparer » / « Connecter » : `claude auth login` dans l'emplacement de SESSION, pour
    /// l'e-mail du compte suivi sous ce slug. Seul `claude` écrit l'emplacement.
    func presentRepair(_ issue: SessionSlotIssue) {
        guard !isDemo, let email = issue.expectedEmail else { return }
        login.presentRepair(SessionRepairTarget(slug: issue.slug, dir: managedDir(slug: issue.slug), email: email))
    }

    /// « Connecter » / « Reconnecter » : login dans l'emplacement privé du compte.
    func presentConnect(_ id: UUID) {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        login.present(target: account)
    }

    func connectionState(_ id: UUID) -> ConnectionState {
        states[id]?.connection ?? .needsConnect
    }

    func presentImport() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Importer un dossier CLAUDE_CONFIG_DIR existant"
        panel.prompt = "Importer"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: home)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        presentImportDetected(url.path)
    }

    func presentImportDetected(_ dir: String) {
        NSApp.activate(ignoringOtherApps: true)
        guard let name = Self.askText(title: "Nom du compte", message: dir, initial: ConfigDirDiscovery.defaultLabel(for: dir), placeholder: "ex. Pro 200, Perso 20") else { return }
        importConfigDir(dir, name: name)
    }

    func presentEditEmail(_ id: UUID) {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        NSApp.activate(ignoringOtherApps: true)
        guard let email = Self.askText(title: "E-mail du compte", message: "La connexion privée sera à refaire.",
                                       initial: account.email ?? "", placeholder: "user@example.com") else { return }
        setEmail(id, to: email)
    }

    func presentRemove(_ id: UUID) {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Retirer « \(account.label) » ?"
        alert.informativeText = "Le compte n'est plus suivi et sa connexion privée est fermée. Rien n'est touché dans \(account.dir) ni dans les sessions Claude Code."
        alert.addButton(withTitle: "Retirer")
        alert.addButton(withTitle: "Annuler")
        if alert.runModal() == .alertFirstButtonReturn { remove(id) }
    }

    private static func askText(title: String, message: String, initial: String, placeholder: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        field.placeholderString = placeholder
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Annuler")
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    // MARK: - Démo

    /// `QUOTABAR_DEMO=1` : comptes fictifs en mémoire, aucun appel, aucune écriture. Sert aux
    /// captures du popover (survol compris) sans toucher aux vrais comptes.
    private func loadDemo() {
        let now = Date()
        func window(_ kind: QuotaKind, _ label: String, _ percent: Double, elapsed: Double) -> QuotaWindow {
            let duration = Pace.duration(of: kind)
            return QuotaWindow(kind: kind, label: label, percent: percent, resetsAt: now.addingTimeInterval((1 - elapsed / 100) * duration))
        }
        // Session optionnelle : certains comptes n'ont pas de quota 5 h (ici « Perso 20 »).
        let all: [(String, String, (Double, Double)?, (Double, Double), (Double, Double)?)] = [
            ("Pro 200", "max", (72, 55), (61, 40), (34, 40)),
            ("Perso 20", "pro", nil, (41, 40), (0, 40)),
            ("Kodflow CI", "max", (91, 62), (48, 45), (20, 45)),
            ("Démo", "pro", (12, 20), (70, 52), nil),
            ("Labs", "max", (65, 30), (82, 71), nil),
            ("Client A", "max", (44, 40), (35, 30), nil),
            ("Client B avec un nom très long", "pro", (5, 10), (15, 71), nil),
            ("Recherche", "pro", (50, 50), (40, 45), nil),
            ("Backup", "max", (8, 15), (10, 20), nil),
            ("Stagiaire", "pro", (99, 80), (95, 88), nil),
        ]
        // QUOTABAR_DEMO_ACCOUNTS=n : les n premiers (1 à 10) ; 5 par défaut.
        let count = Int(ProcessInfo.processInfo.environment["QUOTABAR_DEMO_ACCOUNTS"] ?? "") ?? 5
        let raw = Array(all.prefix(min(max(count, 1), all.count)))
        for (index, entry) in raw.enumerated() {
            let slug = Slug.make(entry.0)
            let email = "\(slug)@example.com"
            let account = AccountConfig(name: email, slug: slug, dir: managedDir(slug: slug), storage: .secureStorageDir, email: email)
            accounts.append(account)
            var state = AccountPollState()
            state.subscriptionType = entry.1
            state.rateLimitTier = entry.1 == "max" ? "default_claude_max_20x" : nil
            var snapshot = UsageSnapshot(session: entry.2.map { window(.session, "session", $0.0, elapsed: $0.1) },
                                         weekly: window(.weekly, "weekly", entry.3.0, elapsed: entry.3.1))
            if let scoped = entry.4 { snapshot.scoped = [window(.scoped, "fable", scoped.0, elapsed: scoped.1)] }
            state.recordSuccess(snapshot, at: now.addingTimeInterval(-60), boundTo: email, source: .privateSlot)
            state.connection = .connected
            state.verifiedEmail = email
            if index == 3 { state.recordFailure(.rateLimited(retryAfter: nil), at: now) }
            states[account.id] = state
        }
        activeSlug = accounts.first?.slug
        if let slug = ProcessInfo.processInfo.environment["QUOTABAR_FORCE_HOVER"], !slug.isEmpty {
            pinHover(slug: slug)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { PopoverSnapshot.renderIfRequested(model: self) }
    }
}
#endif
