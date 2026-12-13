import Foundation

/// Jetons d'un an lus dans 1Password, gardés EN MÉMOIRE seulement : jamais écrits sur disque, ni
/// dans `status.json`, ni dans un journal. L'app les lit une fois au lancement, puis ne relit un
/// compte que sur un 401 ou sur un geste explicite (« Recharger depuis 1Password »).
public struct TokenVault: Sendable, Equatable {
    public private(set) var tokens: [String: YearTokenSecret] = [:]
    public private(set) var invalid: Set<String> = []
    /// Élément retenu par e-mail (identifiants seulement) : la relecture d'un compte lit ce seul
    /// élément, sans relister les coffres.
    public private(set) var items: [String: OnePasswordItem] = [:]
    /// Vrai après une première lecture complète réussie.
    public private(set) var loaded = false
    /// Dernier échec, effacé par une lecture réussie.
    public private(set) var failure: OnePasswordUnavailable?

    public init() {}

    public func token(for email: String?) -> YearTokenSecret? {
        email.flatMap { tokens[EmailIdentity.normalize($0)] }
    }

    /// Lecture complète réussie : tout est remplacé.
    public mutating func applyAll(_ scan: OnePasswordScan) {
        tokens = scan.tokens
        invalid = scan.invalid
        items = scan.items
        loaded = true
        failure = nil
    }

    /// Relecture de ces e-mails : eux seuls changent, les autres comptes gardent leur jeton.
    public mutating func apply(_ scan: OnePasswordScan, emails: Set<String>) {
        for email in emails.map(EmailIdentity.normalize) {
            tokens[email] = scan.tokens[email]
            items[email] = scan.items[email]
            if scan.invalid.contains(email) { invalid.insert(email) } else { invalid.remove(email) }
        }
        failure = nil
    }

    /// Échec : les jetons déjà en mémoire restent, l'échec s'affiche avec « Réessayer ».
    public mutating func recordFailure(_ reason: OnePasswordUnavailable) {
        failure = reason
    }

    /// Comment relire ces e-mails : leurs seuls éléments s'ils sont tous connus (un appel), sinon
    /// une lecture complète.
    public func plan(for scope: ReloadScope) -> ReloadPlan {
        guard loaded, case .emails(let emails) = scope, !emails.isEmpty else { return .readAll }
        var wanted: [OnePasswordItem] = []
        for email in emails.sorted() {
            guard let item = items[EmailIdentity.normalize(email)] else { return .readAll }
            if !wanted.contains(item) { wanted.append(item) }
        }
        return .readItems(wanted)
    }

    /// Relecture par élément : un e-mail pour lequel l'élément connu ne donne plus de jeton
    /// valable (élément supprimé, e-mail changé, jeton effacé) demande une lecture complète, qui
    /// peut trouver un autre élément valable pour cet e-mail.
    public static func needsFullRead(after scan: OnePasswordScan, emails: Set<String>) -> Bool {
        emails.contains { scan.tokens[EmailIdentity.normalize($0)] == nil }
    }

    /// E-mails qui ont un jeton dans 1Password sans être suivis : à proposer, jamais ajoutés seuls.
    public func untracked(trackedEmails: [String]) -> [String] {
        let tracked = Set(trackedEmails.map(EmailIdentity.normalize))
        return tokens.keys.filter { !tracked.contains($0) }.sorted()
    }

    /// État affiché pour un compte. `reading` : une lecture 1Password est en cours.
    public func status(for email: String?, reading: Bool) -> AccountTokenStatus {
        guard let email, EmailIdentity.isPlausible(email) else { return .noEmail }
        let key = EmailIdentity.normalize(email)
        if tokens[key] != nil { return .present }
        if !loaded {
            if reading { return .reading }
            return failure.map(AccountTokenStatus.unavailable) ?? .reading
        }
        return invalid.contains(key) ? .invalid : .missing
    }
}

/// Jeton d'un compte, vu de l'interface.
public enum AccountTokenStatus: Sendable, Equatable {
    /// Le compte n'a pas d'e-mail : rien à chercher.
    case noEmail
    /// Lecture 1Password en cours (ou pas encore faite).
    case reading
    case present
    /// Aucun élément 1Password pour cet e-mail.
    case missing
    /// Un élément au tag `quotabar` existe, sans jeton `claude setup-token` valable.
    case invalid
    /// 1Password n'a encore rien donné : `op` absent, intégration désactivée, refus…
    case unavailable(OnePasswordUnavailable)

    /// Phrase courte de la carte du compte, nil quand le jeton est là.
    public var message: String? {
        switch self {
        case .present: return nil
        case .noEmail: return "Sans e-mail : aucun jeton à chercher"
        case .reading: return "Lecture 1Password…"
        case .missing: return "Sans jeton (1Password)"
        case .invalid: return "Élément 1Password sans jeton claude setup-token valable"
        case .unavailable: return "1Password indisponible"
        }
    }
}

/// Ce qu'une relecture doit couvrir.
public enum ReloadScope: Sendable, Equatable {
    case all
    case emails(Set<String>)

    /// Vrai si la relecture couvre cet e-mail : une lecture réussie clôt alors l'épisode 401 du
    /// compte, même si le jeton n'a pas changé.
    public func includes(_ email: String?) -> Bool {
        guard let email else { return false }
        switch self {
        case .all: return true
        case .emails(let emails): return emails.contains(EmailIdentity.normalize(email))
        }
    }

    public static func account(_ email: String) -> ReloadScope { .emails([EmailIdentity.normalize(email)]) }

    /// Union de deux demandes : `all` l'emporte.
    public func merged(with other: ReloadScope) -> ReloadScope {
        switch (self, other) {
        case (.all, _), (_, .all): return .all
        case let (.emails(a), .emails(b)): return .emails(a.union(b))
        }
    }

    /// Vrai si cette relecture couvre déjà `other`.
    public func covers(_ other: ReloadScope) -> Bool {
        switch (self, other) {
        case (.all, _): return true
        case (.emails, .all): return false
        case let (.emails(a), .emails(b)): return b.isSubset(of: a)
        }
    }
}

/// Appels `op` d'une relecture.
public enum ReloadPlan: Sendable, Equatable {
    /// `op item list` puis un `op item get -` : deux appels.
    case readAll
    /// Un seul `op item get -` pour ces éléments.
    case readItems([OnePasswordItem])
}

/// Une seule lecture 1Password à la fois ; les demandes qui arrivent pendant ce temps sont
/// regroupées en UNE lecture suivante, et une demande déjà couverte par la lecture en cours n'en
/// provoque aucune. Moins d'appels `op`, donc moins d'autorisations Touch ID.
public struct ReloadQueue: Sendable, Equatable {
    public private(set) var running: ReloadScope?
    public private(set) var pending: ReloadScope?

    public init() {}

    public var isBusy: Bool { running != nil }

    /// Relecture à lancer tout de suite, nil si elle est couverte ou mise en attente.
    public mutating func request(_ scope: ReloadScope) -> ReloadScope? {
        guard let running else {
            self.running = scope
            return scope
        }
        if running.covers(scope) { return nil }
        pending = pending.map { $0.merged(with: scope) } ?? scope
        return nil
    }

    /// Fin de la relecture en cours : la suivante (regroupée), nil s'il n'y en a pas.
    public mutating func finish() -> ReloadScope? {
        running = pending
        pending = nil
        return running
    }
}

/// Après un 401 du jeton d'un an : une seule relecture 1Password par compte, jusqu'à ce qu'une
/// lecture réussisse ou qu'un geste relise le compte.
public struct UnauthorizedReloadGuard: Sendable, Equatable {
    public private(set) var attempted: Set<UUID> = []

    public init() {}

    /// Vrai la première fois seulement ; la relecture est alors comptée comme faite.
    public mutating func shouldReload(_ id: UUID) -> Bool {
        attempted.insert(id).inserted
    }

    public mutating func reset(_ id: UUID) {
        attempted.remove(id)
    }
}

// MARK: - Journal

/// Une ligne de `onepassword.log` : date, déclencheur, commande, nombre d'éléments, issue. Aucun
/// secret, aucune adresse, aucun identifiant d'élément.
public struct OnePasswordLogEntry: Sendable, Equatable {
    public enum Trigger: String, Sendable {
        case startup
        case gesture
        case unauthorized
    }

    public var at: Date
    public var trigger: Trigger
    /// `item-list` ou `item-get`.
    public var command: String
    public var items: Int
    /// `ok` ou la raison de l'échec.
    public var outcome: String

    public init(at: Date, trigger: Trigger, command: String, items: Int, outcome: String) {
        self.at = at
        self.trigger = trigger
        self.command = command
        self.items = items
        self.outcome = outcome
    }

    public var line: String {
        "\(RFC3339.format(at)) trigger=\(trigger.rawValue) op=\(command) items=\(items) outcome=\(outcome)\n"
    }

    public static func outcome(_ reason: OnePasswordUnavailable?) -> String {
        guard let reason else { return "ok" }
        switch reason {
        case .notInstalled: return "notInstalled"
        case .integrationOff: return "integrationOff"
        case .denied: return "denied"
        case .failed: return "failed"
        case .timedOut: return "timedOut"
        case .cancelled: return "cancelled"
        }
    }
}

/// Rotation d'un journal : au-delà de 256 Ko, le fichier passe en `.1`.
public enum LogRotation {
    public static let maximumSize = 256 * 1024

    public static func shouldRotate(existingSize: Int, incoming: Int) -> Bool {
        existingSize > 0 && existingSize + incoming > maximumSize
    }
}
