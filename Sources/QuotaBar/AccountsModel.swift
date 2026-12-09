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
    /// Écart entre le slug de `~/.claude-usage/active` et le compte réellement présent (P4).
    @Published private(set) var activeMismatch: String?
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
        restartAll()
        watchActiveFile()
        Task { await refreshDetected() }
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

    /// Le compte actif : slug de `~/.claude-usage/active`, sinon l'entrée par défaut de `super-claude`.
    var activeAccount: AccountConfig? {
        ActiveAccountResolver.resolve(accounts: accounts, activeSlug: activeSlug, home: home)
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
    /// dossier et signale un écart pour l'emplacement actif. Un jeton expiré n'est jamais
    /// renouvelé ici : l'emplacement est simplement ignoré jusqu'à ce qu'une session le renouvelle.
    func checkSessionIdentities() async {
        guard !isDemo else { return }
        let fm = FileManager.default
        let slugs = ((try? fm.contentsOfDirectory(atPath: usageRoot)) ?? []).filter { name in
            var isDir: ObjCBool = false
            let path = (usageRoot as NSString).appendingPathComponent(name)
            return !name.hasPrefix(".") && fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
        let active = activeSlug
        var mismatch: String?
        for slug in slugs.sorted() {
            let dir = managedDir(slug: slug)
            let service = KeychainNaming.service(forSecureStorageDir: dir)
            guard let modified = await keychain.modificationDate(service: service) else { continue }
            let key = ProfileCache.Key(service: service, modifiedAt: modified)
            var profile = profileCache.profile(for: key)
            if profile == nil, case .success(let creds) = await keychain.readService(service, allowUI: false),
               !creds.isExpired(at: Date()), case .success(let fetched) = await profileClient.fetch(token: creds.accessToken) {
                profileCache.store(fetched, for: key)
                profile = fetched
                try? IdentityRecord(email: fetched.email, uuid: fetched.uuid, checkedAt: Date()).write(toDir: dir)
            }
            if slug == active, let profile {
                let expected = accounts.first(where: { $0.slug == slug })?.email
                mismatch = ActiveIdentity.mismatch(slug: slug, expectedEmail: expected, found: profile)
            }
        }
        if mismatch != activeMismatch { activeMismatch = mismatch }
    }

    func reloadActive() {
        guard !isDemo else { return }
        activeSlug = activeFile.read()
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
        repeat {
            await pollOnce(id, allowUI: authorized)
            // Une lecture autorisée demandée pendant celle-ci est rejouée tout de suite.
            authorized = gate.leave(id)
        } while authorized
    }

    /// Lecture d'un compte par son emplacement PRIVÉ. Le jeton proche de l'expiration (ou refusé
    /// en 401) est d'abord renouvelé par `claude` dans cet emplacement, sous les gardes ; l'usage
    /// n'est retenu que lié au profil vérifié. Sans connexion privée utilisable, le jeton d'un an
    /// sert de filet. Jamais de lecture d'un emplacement de session pour l'usage.
    private func pollOnce(_ id: UUID, allowUI: Bool) async {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        var state = states[id] ?? AccountPollState()
        guard let email = account.email, !email.isEmpty else {
            state.connection = .needsConnect
            commit(account, state)
            return
        }
        let slotDir = account.privateSlotDir(appSupport: appSupport)
        let service = PrivateSlot.service(forDir: slotDir)
        var read: SlotRead
        var unauthorized = false
        var refused: String?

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
                switch await verifiedProfile(service: service, token: creds.accessToken) {
                case .success(let profile):
                    switch IdentityCheck.verify(expected: email, profile: profile) {
                    case .verified(let profile):
                        state.refresh.rejectedAfterSuccess = false
                        state.verifiedEmail = profile.email
                        state.recordSuccess(snapshot, at: Date(), boundTo: profile.email, source: .privateSlot)
                    case .refused(let actual):
                        refused = actual
                        state.verifiedEmail = nil
                        if state.snapshotSource == .privateSlot { state.dropSnapshot() }
                    }
                case .failure(let error):
                    // Sans identité vérifiée, l'instantané n'est pas retenu.
                    state.recordFailure(AccountError(error), at: Date())
                }
            case .failure(.unauthorized):
                unauthorized = true
                state.recordFailure(.unauthorized, at: Date())
            case .failure(let error):
                state.recordFailure(AccountError(error), at: Date())
            }
        }

        if let refused {
            state.connection = .refused(actual: refused)
        } else {
            state.connection = ConnectionRule.state(email: email, read: read, unauthorizedAfterRefresh: unauthorized,
                                                    previous: state.connection)
        }
        if ConnectionRule.usesFallback(state.connection) {
            await yearTokenFallback(account, email: email, state: &state)
        }
        commit(account, state)
    }

    private func commit(_ account: AccountConfig, _ state: AccountPollState) {
        guard accounts.contains(where: { $0.id == account.id }) else { return }
        states[account.id] = state
        writeStatusFile()
        evaluateAlerts(account: account, state: state)
    }

    /// Profil de l'emplacement privé, en cache tant que son entrée trousseau ne change pas.
    private func verifiedProfile(service: String, token: String) async -> Result<OAuthProfile, UsageFetchError> {
        let modified = await keychain.modificationDate(service: service)
        let key = modified.map { ProfileCache.Key(service: service, modifiedAt: $0) }
        if let key, let cached = profileCache.profile(for: key) { return .success(cached) }
        let result = await profileClient.fetch(token: token)
        if case .success(let profile) = result, let key { profileCache.store(profile, for: key) }
        return result
    }

    /// Filet d'un an : 5 h et semaine lus dans les en-têtes d'un `POST /v1/messages` minimal, au
    /// plus une fois toutes les 15 min par compte. L'instantané garde sa source (`yearToken`) :
    /// détail par modèle indisponible, ni alerte ni `status.json`.
    private func yearTokenFallback(_ account: AccountConfig, email: String, state: inout AccountPollState) async {
        guard await keychain.hasYearToken(email: email) else { return }
        let now = Date()
        guard fallbackThrottle.canProbe(account.id, now: now) else { return }
        guard let token = await keychain.readYearToken(email: email) else { return }
        fallbackThrottle.record(account.id, at: now)
        switch await probeClient.fetch(token: token) {
        case .success(let snapshot):
            state.recordSuccess(snapshot, at: now, boundTo: email, source: .yearToken)
        case .failure(let error):
            state.recordFailure(AccountError(error), at: now)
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

    /// Renouvellement délégué dans l'emplacement privé : `claude -p "/usage"`, puis relecture.
    /// Gardes : rien pendant la veille ni dans les 60 s après le réveil, un seul `claude` à la fois
    /// (sérialiseur global), délai monotone sans SIGKILL, journal sans secret. Renvoie les
    /// identifiants relus si `expiresAt` a avancé, nil sinon.
    private func delegatedRefresh(_ account: AccountConfig, slotDir: String, before: OAuthCredentials,
                                  state: inout AccountPollState) async -> OAuthCredentials? {
        guard accounts.contains(where: { $0.id == account.id }), wake.allowsRefresh(at: uptime.now()),
              state.refresh.begin(at: Date()) else { return nil }
        if states[account.id] == nil { states[account.id] = state }
        states[account.id]?.refresh.inProgress = true
        await serializer.acquire()
        // Pendant l'attente, la machine a pu s'endormir, ou un login a pu remplacer l'entrée.
        var current = before
        if case .success(let fresh) = await keychain.readPrivate(slotDir: slotDir) { current = fresh }
        let alreadyNew = RefreshPolicy.didAdvance(before: before.expiresAt, after: current.expiresAt)
        var exit = "skipped"
        if !alreadyNew, wake.allowsRefresh(at: uptime.now()) {
            switch await refresher.refresh(slotDir: slotDir) {
            case .success(.exited(let code)): exit = "exited(\(code))"
            case .success(.timedOut): exit = "timedOut"
            case .failure(let failure): exit = "failed(\(failure))"
            }
        }
        serializer.release()
        let after = await keychain.readPrivate(slotDir: slotDir)
        let renewed: OAuthCredentials? = if case .success(let value) = after { value } else { nil }
        let advanced = RefreshPolicy.didAdvance(before: before.expiresAt, after: renewed?.expiresAt)
        RefreshLog.append(RefreshLogEntry(at: Date(), accountID: account.id, outcome: "\(exit) advanced=\(advanced)",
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
        if exit == "skipped" && !alreadyNew {
            // Veille survenue pendant l'attente : pas un échec, rien n'a été lancé.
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
        guard let account = accounts.first(where: { $0.id == id }), let email = account.email else {
            yearTokenMessage = "Choisissez un compte qui a un e-mail."
            return
        }
        do {
            try YearTokenStore.store(pasted, email: email)
            yearTokenMessage = "Jeton d'un an rangé pour \(email)."
            fallbackThrottle = FallbackThrottle()
            pollNow(id)
        } catch {
            yearTokenMessage = "Rangement impossible : \(error.localizedDescription)"
        }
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
            Task.detached {
                guard PrivateSlot.isPrivate(slotDir, appSupport: appSupport),
                      FileManager.default.fileExists(atPath: slotDir) else { return }
                await serializer.acquire()
                _ = await refresher.logout(slotDir: slotDir)
                serializer.release()
                try? FileManager.default.removeItem(atPath: slotDir)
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
