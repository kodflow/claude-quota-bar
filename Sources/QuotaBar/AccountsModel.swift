#if os(macOS)
import AppKit
import Foundation
import QuotaCore
import SwiftUI

/// État observable de l'app : comptes suivis, état de chaque compte, compte actif, boucles.
///
/// Les secrets viennent de 1Password SEULEMENT : le jeton d'un an de chaque compte est lu par
/// `op` (intégration de l'app 1Password, Touch ID) et gardé en mémoire (`TokenVault`). L'app ne
/// lit ni n'écrit jamais le trousseau, et n'écrit jamais un jeton sur disque.
///
/// Appels `op` : une lecture groupée au lancement, puis aucune tant que l'app tourne, sauf pour
/// relire un compte après un 401 ou sur un geste explicite (« Recharger depuis 1Password »,
/// « Réessayer », ajout d'un compte). Les demandes simultanées sont regroupées (`ReloadQueue`).
@MainActor
final class AccountsModel: ObservableObject {
    @Published private(set) var accounts: [AccountConfig] = []
    @Published private(set) var states: [UUID: AccountPollState] = [:]
    @Published private(set) var detected: [String] = []
    @Published private(set) var activeSlug: String?
    @Published var lastStoreError: String?
    @Published var switchError: String?
    /// Ligne ouverte en carte détaillée (survol), une seule à la fois.
    @Published private(set) var expandedID: UUID?
    /// Horloge de l'étiquette de barre de menus, avancée toutes les 30 s.
    @Published private(set) var clock = Date()

    private(set) var plan: PollPlan
    private var wakeObservers: [NSObjectProtocol] = []
    private var fallbackThrottle = FallbackThrottle()
    private let probeClient = InferenceProbeClient()
    /// Lectures de quota en cours : une seule à la fois par compte.
    private var inFlight: Set<UUID> = []
    /// Lecture immédiate demandée pendant une lecture en cours (nouveau jeton) : elle part dès
    /// que la place se libère, au lieu d'attendre le délai ordinaire.
    private var pendingImmediate: Set<UUID> = []
    let home: String
    let usageRoot: String
    let isDemo: Bool
    private let store: AccountStore
    private let activeFile: ActiveAccountFile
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

    // 1Password.
    /// Jetons d'un an, en mémoire seulement.
    @Published private(set) var vault = TokenVault()
    /// Lecture `op` en cours.
    @Published private(set) var onePasswordBusy = false
    private var reloadQueue = ReloadQueue()
    /// Déclencheur de la prochaine lecture regroupée (journal seulement).
    private var pendingTrigger: OnePasswordLogEntry.Trigger = .gesture
    private var unauthorizedGuard = UnauthorizedReloadGuard()
    /// `op` et PATH trouvés au premier passage : le shell de login n'est interrogé qu'une fois.
    private var opLocation: (executable: String, path: String?)?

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
        let env = ProcessInfo.processInfo.environment
        isDemo = env["QUOTABAR_DEMO"] == "1" || env["QUOTABAR_DEMO_ACCOUNTS"] != nil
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
        refreshDetected()
        // Lecture groupée au lancement : un seul passage `op`, donc un seul Touch ID. Sans compte
        // à lire, aucun appel : l'ajout d'un compte la déclenchera.
        if lastStoreError == nil, accounts.contains(where: { $0.email.map(EmailIdentity.isPlausible) ?? false }) {
            requestReload(.all, trigger: .startup)
        }
    }

    /// Réveil : une relecture de tous les comptes part quelques secondes après (réseau rétabli).
    private func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        wakeObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.restartAll() }
            }
        })
    }

    static var defaultStoreURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("QuotaBar", isDirectory: true).appendingPathComponent("accounts.json")
    }

    // MARK: - Compte actif

    /// Le compte actif : le slug de `~/.claude-usage/active`, sinon le compte importé `~/.claude`.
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

    /// Instantané affichable : seulement s'il est lié à l'e-mail du compte.
    func snapshot(for id: UUID) -> UsageSnapshot? {
        guard let account = accounts.first(where: { $0.id == id }) else { return nil }
        return states[id]?.boundSnapshot(accountEmail: account.email)
    }

    /// Compte dont la barre de menus montre les puces : toujours le compte actif.
    var menuBarAccount: AccountConfig? {
        MenuBarSelection.account(accounts: accounts, active: activeAccount)
    }

    /// Vrai pour le compte importé `~/.claude` : y basculer revient à retirer le fichier `active`.
    func isDefaultAccount(_ account: AccountConfig) -> Bool {
        account.isDefaultConfigDir(home: home)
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
    private func watchActiveFile() {
        activeWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                self.reloadActive()
            }
        }
    }

    func reloadActive() {
        guard !isDemo else { return }
        let current = activeFile.read()
        guard current != activeSlug else { return }
        activeSlug = current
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
    /// Seul un instantané lié à l'e-mail du compte déclenche une alerte.
    private func evaluateAlerts(account: AccountConfig, state: AccountPollState) {
        guard !isDemo, state.lastError == nil,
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
                await self.poll(id)
                // Boucle remplacée pendant la lecture : son échéance ne doit pas écraser celle
                // de la nouvelle boucle.
                guard !Task.isCancelled, self.accounts.contains(where: { $0.id == id }) else { return }
                let state = self.states[id] ?? AccountPollState()
                delay = self.plan.nextDelay(after: state)
                // Décalage au premier tour seulement.
                if cycle == 0, delay >= self.plan.interval {
                    delay += self.plan.staggerOffset(index: index, count: max(1, self.accounts.count))
                }
                cycle += 1
                self.states[id, default: AccountPollState()].nextAttemptAt = Date().addingTimeInterval(delay)
            }
        }
    }

    /// Lecture d'un compte avec le jeton d'un an gardé en mémoire : 5 h et semaine lus dans les
    /// en-têtes d'un `POST /v1/messages` minimal, au plus une fois toutes les 15 min. Sans jeton,
    /// rien n'est lu (l'état « sans jeton (1Password) » s'affiche). Un 401 relit ce seul compte
    /// dans 1Password, une fois jusqu'à la prochaine lecture réussie.
    /// `immediate` : lecture demandée par `pollNow` ; si une lecture est déjà en cours, elle est
    /// gardée en attente et rejouée dès la fin de celle-ci.
    private func poll(_ id: UUID, immediate: Bool = false) async {
        guard let account = accounts.first(where: { $0.id == id }), let email = account.email,
              let token = vault.token(for: email) else { return }
        guard !inFlight.contains(id) else {
            if immediate { pendingImmediate.insert(id) }
            return
        }
        let now = Date()
        guard fallbackThrottle.canProbe(id, now: now) else { return }
        fallbackThrottle.record(id, at: now)
        inFlight.insert(id)
        defer {
            inFlight.remove(id)
            if pendingImmediate.remove(id) != nil { pollNow(id) }
        }
        var state = states[id] ?? AccountPollState()
        let result = await probeClient.fetch(token: token.value)
        // Pendant la requête : compte retiré, e-mail changé ou jeton remplacé. Le résultat ne
        // vaut plus rien, ni instantané ni relecture 401.
        guard let current = accounts.first(where: { $0.id == id }), EmailIdentity.same(current.email, email),
              vault.token(for: email) == token else { return }
        switch result {
        case .success(let snapshot):
            unauthorizedGuard.reset(id)
            state.recordSuccess(snapshot, at: Date(), boundTo: email, source: .yearToken)
        case .failure(let error):
            state.recordFailure(AccountError(error), at: Date())
            if case .unauthorized = error, unauthorizedGuard.shouldReload(id) {
                requestReload(.account(email), trigger: .unauthorized)
            }
        }
        commit(account, state, email: email)
    }

    /// Retient l'état d'un tour, seulement si le compte existe encore avec le même e-mail : une
    /// lecture commencée avant un changement d'e-mail ne restaure ni l'ancien état ni ses alertes.
    private func commit(_ account: AccountConfig, _ state: AccountPollState, email: String?) {
        guard let current = accounts.first(where: { $0.id == account.id }), current.email == email else { return }
        // Le prochain réveil de la boucle reste celui qu'elle a fixé.
        var state = state
        state.nextAttemptAt = states[account.id]?.nextAttemptAt
        states[account.id] = state
        writeStatusFile()
        evaluateAlerts(account: current, state: state)
    }

    /// Relit un compte tout de suite (hors cadence de 15 min) et relance sa boucle.
    func pollNow(_ id: UUID) {
        fallbackThrottle.reset(id)
        Task {
            await poll(id, immediate: true)
            if let index = accounts.firstIndex(where: { $0.id == id }) {
                let delay = states[id].map { plan.nextDelay(after: $0) } ?? plan.interval
                states[id, default: AccountPollState()].nextAttemptAt = Date().addingTimeInterval(delay)
                startLoop(for: accounts[index], index: index, firstDelay: delay)
            }
        }
    }

    /// Diagnostic : `status.json` à côté de `accounts.json`. Jamais de jeton : l'état du jeton y
    /// figure par un code (`present`, `missing`…), l'instantané seulement s'il est lié à l'e-mail.
    private func writeStatusFile() {
        struct Entry: Encodable {
            let name: String
            let email: String?
            let slug: String
            let dir: String
            let storage: String
            let active: Bool
            let token: String
            let source: String?
            let snapshot: UsageSnapshot?
            let seenAt: Date?
            let error: String?
        }
        let activeID = activeAccount?.id
        let entries = accounts.map { account -> Entry in
            let state = states[account.id]
            let bound = SnapshotBinding.isBound(snapshotEmail: state?.snapshotEmail, accountEmail: account.email)
            return Entry(name: account.label, email: account.email, slug: account.slug, dir: account.dir,
                         storage: account.storage.rawValue, active: account.id == activeID,
                         token: Self.tokenCode(tokenStatus(account)),
                         source: bound ? state?.snapshotSource?.rawValue : nil,
                         snapshot: bound ? state?.lastGood : nil, seenAt: bound ? state?.lastGoodAt : nil,
                         error: state?.lastError?.message)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let url = store.fileURL.deletingLastPathComponent().appendingPathComponent("status.json")
        try? encoder.encode(entries).write(to: url, options: .atomic)
        PopoverSnapshot.renderIfRequested(model: self)
    }

    private static func tokenCode(_ status: AccountTokenStatus) -> String {
        switch status {
        case .noEmail: return "noEmail"
        case .reading: return "reading"
        case .present: return "present"
        case .missing: return "missing"
        case .invalid: return "invalid"
        case .unavailable(let reason): return "unavailable:" + OnePasswordLogEntry.outcome(reason)
        }
    }

    // MARK: - 1Password

    /// État du jeton d'un compte pour l'interface.
    func tokenStatus(_ account: AccountConfig) -> AccountTokenStatus {
        if isDemo { return account.email == nil ? .noEmail : .present }
        return vault.status(for: account.email, reading: onePasswordBusy)
    }

    /// E-mails trouvés dans 1Password sans être suivis : « Ajouter ce compte ».
    var untrackedOnePasswordEmails: [String] {
        isDemo ? [] : vault.untracked(trackedEmails: accounts.compactMap(\.email))
    }

    /// « Recharger depuis 1Password » pour un compte : geste explicite, relit son seul élément.
    func reloadFromOnePassword(_ id: UUID) {
        guard let email = accounts.first(where: { $0.id == id })?.email, EmailIdentity.isPlausible(email) else { return }
        unauthorizedGuard.reset(id)
        requestReload(.account(email), trigger: .gesture)
    }

    /// « Réessayer » / « Recharger depuis 1Password (tous les comptes) » : lecture complète.
    func reloadAllFromOnePassword() {
        accounts.forEach { unauthorizedGuard.reset($0.id) }
        requestReload(.all, trigger: .gesture)
    }

    /// Demande une lecture 1Password. Une lecture en cours qui la couvre suffit ; sinon elle est
    /// regroupée avec les autres demandes dans UNE lecture suivante.
    private func requestReload(_ scope: ReloadScope, trigger: OnePasswordLogEntry.Trigger) {
        guard !isDemo else { return }
        guard let start = reloadQueue.request(scope) else {
            if reloadQueue.pending != nil { pendingTrigger = trigger }
            return
        }
        onePasswordBusy = true
        Task { [weak self] in
            guard let self else { return }
            var next: ReloadScope? = start
            var currentTrigger = trigger
            while let scope = next {
                await self.performReload(scope, trigger: currentTrigger)
                next = self.reloadQueue.finish()
                currentTrigger = self.pendingTrigger
            }
            self.onePasswordBusy = false
            self.writeStatusFile()
        }
    }

    /// Une lecture : un appel (`op item get` des éléments déjà connus) ou deux (`op item list`
    /// puis `op item get`). Un élément connu qui ne donne plus l'e-mail cherché fait passer à la
    /// lecture complète, dans la même autorisation 1Password.
    private func performReload(_ scope: ReloadScope, trigger: OnePasswordLogEntry.Trigger) async {
        guard let reader = await makeReader() else {
            vault.recordFailure(.notInstalled)
            OnePasswordLog.append(OnePasswordLogEntry(at: Date(), trigger: trigger, command: "locate", items: 0,
                                                      outcome: OnePasswordLogEntry.outcome(.notInstalled)))
            return
        }
        let before = vault
        var result: Result<OnePasswordScan, OnePasswordUnavailable>
        var fullRead: Bool
        switch vault.plan(for: scope) {
        case .readAll:
            result = await reader.readAll()
            fullRead = true
        case .readItems(let items):
            result = await reader.read(items: items)
            fullRead = false
            if case .success(let scan) = result, case .emails(let emails) = scope,
               TokenVault.needsFullRead(after: scan, emails: emails) {
                log(result, trigger: trigger, command: "item-get")
                result = await reader.readAll()
                fullRead = true
            }
        }
        log(result, trigger: trigger, command: fullRead ? "item-list+item-get" : "item-get")
        switch result {
        case .success(let scan):
            if case .emails(let emails) = scope, vault.loaded {
                vault.apply(scan, emails: emails)
            } else {
                vault.applyAll(scan)
            }
            // Lecture réussie : l'épisode 401 des comptes relus est clos, jeton changé ou non. Un
            // prochain 401 pourra relire un jeton remplacé entre-temps dans 1Password.
            for account in accounts where scope.includes(account.email) {
                unauthorizedGuard.reset(account.id)
            }
        case .failure(let reason):
            vault.recordFailure(reason)
        }
        reconcile(before: before)
    }

    private func log(_ result: Result<OnePasswordScan, OnePasswordUnavailable>, trigger: OnePasswordLogEntry.Trigger,
                     command: String) {
        let items: Int
        let failure: OnePasswordUnavailable?
        switch result {
        case .success(let scan):
            items = scan.tokens.count
            failure = nil
        case .failure(let reason):
            items = 0
            failure = reason
        }
        OnePasswordLog.append(OnePasswordLogEntry(at: Date(), trigger: trigger, command: command, items: items,
                                                  outcome: OnePasswordLogEntry.outcome(failure)))
    }

    /// Après une lecture : un compte dont le jeton a changé est relu tout de suite ; un compte qui
    /// n'a plus de jeton perd son instantané.
    private func reconcile(before: TokenVault) {
        for account in accounts {
            guard let email = account.email else { continue }
            let old = before.token(for: email)
            let new = vault.token(for: email)
            guard old != new else { continue }
            if new == nil {
                states[account.id]?.dropSnapshot()
            } else {
                pollNow(account.id)
            }
        }
    }

    /// `op` sans aucun secret dans son environnement : il passe par l'intégration de l'app
    /// 1Password. Emplacements habituels, sinon PATH du shell de login. nil si `op` est introuvable.
    private func makeReader() async -> OnePasswordReader<ProcessCommandRunner>? {
        // `op` déplacé ou désinstallé pendant que l'app tourne : nouvelle recherche.
        if let cached = opLocation, !FileManager.default.isExecutableFile(atPath: cached.executable) {
            opLocation = nil
        }
        if opLocation == nil {
            let isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
            if let executable = OnePassword.locate(loginPath: nil, isExecutable: isExecutable) {
                opLocation = (executable, nil)
            } else if let loginPath = await LoginShell.loginPath(),
                      let executable = OnePassword.locate(loginPath: loginPath, isExecutable: isExecutable) {
                opLocation = (executable, loginPath)
            }
        }
        guard let location = opLocation else { return nil }
        let environment = OnePassword.environment(base: ProcessInfo.processInfo.environment, path: location.path)
        return OnePasswordReader(runner: ProcessCommandRunner(), executable: location.executable, environment: environment)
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
    /// l'e-mail>` (bascule de `super-claude`).
    func newAccount(email: String) -> AccountConfig {
        let slug = uniqueSlug(for: email)
        return AccountConfig(name: email, slug: slug, dir: managedDir(slug: slug), storage: .secureStorageDir, email: email)
    }

    /// Ajoute un compte par son e-mail. Jeton déjà en mémoire : lu tout de suite, sans `op`.
    /// Sinon (geste explicite) ce seul compte est cherché dans 1Password.
    func addAccount(email: String) {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isDemo, EmailIdentity.isPlausible(trimmed),
              !accounts.contains(where: { EmailIdentity.same($0.email, trimmed) }) else { return }
        let account = newAccount(email: trimmed)
        accounts.append(account)
        states[account.id] = AccountPollState()
        persist()
        startLoop(for: account, index: accounts.count - 1, firstDelay: plan.interval)
        if vault.token(for: trimmed) != nil {
            pollNow(account.id)
        } else {
            requestReload(.account(trimmed), trigger: .gesture)
        }
    }

    /// Change l'e-mail d'un compte : l'instantané de l'ancien e-mail ne vaut plus.
    func setEmail(_ id: UUID, to email: String) {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard EmailIdentity.isPlausible(trimmed), let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        guard !EmailIdentity.same(accounts[index].email, trimmed) else { return }
        accounts[index].email = trimmed
        accounts[index].name = trimmed
        states[id]?.dropSnapshot()
        states[id]?.lastError = nil
        unauthorizedGuard.reset(id)
        persist()
        if vault.token(for: trimmed) != nil {
            pollNow(id)
        } else {
            requestReload(.account(trimmed), trigger: .gesture)
        }
    }

    /// Importe un dossier existant (`~/.claude`, `~/.claude-*`) utilisé comme `CLAUDE_CONFIG_DIR`,
    /// pour la bascule seulement : ses identifiants ne sont jamais lus.
    func importConfigDir(_ configDir: String, name: String) {
        let normalized = ConfigPath.normalize(configDir, home: home)
        guard !accounts.contains(where: { $0.storage == .configDir && ConfigPath.normalize($0.dir, home: home) == normalized }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? ConfigDirDiscovery.defaultLabel(for: normalized) : trimmed
        let account = AccountConfig(name: finalName, slug: uniqueSlug(for: finalName), dir: normalized, storage: .configDir,
                                    email: EmailIdentity.isPlausible(finalName) ? finalName : nil)
        accounts.append(account)
        states[account.id] = AccountPollState()
        persist()
        startLoop(for: account, index: accounts.count - 1, firstDelay: plan.interval)
        if let email = account.email {
            if vault.token(for: email) != nil { pollNow(account.id) } else { requestReload(.account(email), trigger: .gesture) }
        }
        refreshDetected()
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        // Le slug ne change pas : il nomme le dossier et le fichier `active`.
        accounts[index].name = trimmed
        persist()
    }

    func remove(_ id: UUID) {
        loops[id]?.cancel()
        loops[id] = nil
        accounts.removeAll { $0.id == id }
        states[id] = nil
        unauthorizedGuard.reset(id)
        if expandedID == id { expandedID = nil }
        persist()
        writeStatusFile()
        refreshDetected()
    }

    /// Dossiers `~/.claude*` présents et pas encore importés (aucun identifiant n'est lu).
    func refreshDetected() {
        guard !isDemo else { return }
        detected = ConfigDirDiscovery.untracked(candidates: ConfigDirDiscovery.candidates(home: home),
                                                trackedDirs: accounts.filter { $0.storage == .configDir }.map(\.dir),
                                                home: home)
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
        NSApp.activate(ignoringOtherApps: true)
        guard let email = Self.askText(title: "Ajouter un compte",
                                       message: "E-mail du compte Claude. Son jeton d'un an est lu dans 1Password "
                                           + "(élément au tag quotabar ou API Credential, champ email = cet e-mail).",
                                       initial: "", placeholder: "user@example.com") else { return }
        addAccount(email: email)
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
        guard let name = Self.askText(title: "E-mail ou nom du compte", message: dir,
                                      initial: ConfigDirDiscovery.defaultLabel(for: dir),
                                      placeholder: "user@example.com") else { return }
        importConfigDir(dir, name: name)
    }

    func presentEditEmail(_ id: UUID) {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        NSApp.activate(ignoringOtherApps: true)
        guard let email = Self.askText(title: "E-mail du compte", message: "Le jeton est cherché dans 1Password pour cet e-mail.",
                                       initial: account.email ?? "", placeholder: "user@example.com") else { return }
        setEmail(id, to: email)
    }

    func presentRemove(_ id: UUID) {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Retirer « \(account.label) » ?"
        alert.informativeText = "Le compte n'est plus suivi. Rien n'est touché dans \(account.dir), dans 1Password ni dans les sessions Claude Code."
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
        let all: [(String, String, (Double, Double)?, (Double, Double))] = [
            ("Pro 200", "max", (72, 55), (61, 40)),
            ("Perso 20", "pro", nil, (41, 40)),
            ("Kodflow CI", "max", (91, 62), (48, 45)),
            ("Démo", "pro", (12, 20), (70, 52)),
            ("Labs", "max", (65, 30), (82, 71)),
            ("Client A", "max", (44, 40), (35, 30)),
            ("Client B avec un nom très long", "pro", (5, 10), (15, 71)),
            ("Recherche", "pro", (50, 50), (40, 45)),
            ("Backup", "max", (8, 15), (10, 20)),
            ("Stagiaire", "pro", (99, 80), (95, 88)),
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
            let snapshot = UsageSnapshot(session: entry.2.map { window(.session, "session", $0.0, elapsed: $0.1) },
                                         weekly: window(.weekly, "weekly", entry.3.0, elapsed: entry.3.1))
            state.recordSuccess(snapshot, at: now.addingTimeInterval(-60), boundTo: email, source: .yearToken)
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

/// `~/Library/Logs/QuotaBar/onepassword.log` : une ligne par lecture 1Password (déclencheur,
/// commande, nombre de jetons trouvés, issue). Aucun secret, aucune adresse. 256 Ko au plus,
/// puis `onepassword.log.1`.
enum OnePasswordLog {
    private static let lock = NSLock()

    static var url: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Logs/QuotaBar", isDirectory: true)
            .appendingPathComponent("onepassword.log")
    }

    static func append(_ entry: OnePasswordLogEntry) {
        let data = Data(entry.line.utf8)
        let url = url
        let fm = FileManager.default
        lock.lock()
        defer { lock.unlock() }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        if LogRotation.shouldRotate(existingSize: size, incoming: data.count) {
            let previous = url.appendingPathExtension("1")
            try? fm.removeItem(at: previous)
            try? fm.moveItem(at: url, to: previous)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        }
    }
}
#endif
