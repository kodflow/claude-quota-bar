import Foundation

/// Renouvellement délégué des jetons : l'app ne parle jamais à l'endpoint OAuth et n'écrit
/// jamais dans le trousseau. Le refresh tourne avec rotation (l'ancien refresh token est
/// invalidé) : fait hors de Claude Code, il ferait perdre le login. L'app lance donc `claude`
/// (commande locale `/usage`, sans inférence, sans quota consommé), qui renouvelle lui-même
/// sous ses propres verrous, puis relit l'entrée trousseau.

/// Raison d'un renouvellement.
public enum RefreshTrigger: Sendable, Equatable {
    /// `expiresAt` à moins de `RefreshPolicy.leadTime`.
    case expiringSoon
    /// `expiresAt` dépassé.
    case expired
    /// L'endpoint d'usage a répondu 401 avec un jeton qui semblait valide.
    case unauthorized
}

/// Seuils du renouvellement délégué.
public struct RefreshPolicy: Sendable, Equatable {
    /// Renouveler quand il reste moins que ce délai avant `expiresAt`.
    public var leadTime: TimeInterval
    /// Relecture planifiée à `expiresAt - scheduleLead` : le refresh part avant l'expiration.
    public var scheduleLead: TimeInterval
    /// Attente après le 1er, le 2e, puis chaque échec suivant.
    public var backoffSteps: [TimeInterval]
    /// Échecs d'affilée à partir desquels le login est jugé mort (« Reconnecter » s'affiche).
    public var definitiveAfter: Int
    /// Durée maximale (horloge monotone) d'un `claude -p "/usage"` avant que l'app envoie SIGTERM
    /// à son groupe de processus ; jamais SIGKILL (voir `RefreshTimeoutPolicy`).
    public var timeout: TimeInterval
    /// Plancher de toute relecture planifiée, contre une boucle serrée.
    public var minimumDelay: TimeInterval

    public init(leadTime: TimeInterval = 5 * 60, scheduleLead: TimeInterval = 4 * 60,
                backoffSteps: [TimeInterval] = [60, 5 * 60, 15 * 60], definitiveAfter: Int = 3,
                timeout: TimeInterval = 45, minimumDelay: TimeInterval = 5) {
        self.leadTime = leadTime
        self.scheduleLead = scheduleLead
        self.backoffSteps = backoffSteps
        self.definitiveAfter = definitiveAfter
        self.timeout = timeout
        self.minimumDelay = minimumDelay
    }

    /// Faut-il renouveler ? Jamais sans refresh token : le login est mort, seul `/login` aide.
    public func trigger(expiresAt: Date?, hasRefreshToken: Bool, got401: Bool = false, now: Date) -> RefreshTrigger? {
        guard hasRefreshToken else { return nil }
        if got401 { return .unauthorized }
        guard let expiresAt else { return nil }
        if expiresAt <= now { return .expired }
        if expiresAt.timeIntervalSince(now) < leadTime { return .expiringSoon }
        return nil
    }

    /// Attente après `consecutiveFailures` échecs d'affilée (≥ 1) : 1 min, 5 min, puis 15 min.
    public func backoff(consecutiveFailures: Int) -> TimeInterval {
        guard !backoffSteps.isEmpty else { return 0 }
        let index = min(max(1, consecutiveFailures), backoffSteps.count) - 1
        return backoffSteps[index]
    }

    /// Succès d'un renouvellement : `expiresAt` a avancé. Le code de sortie de `claude` ne compte pas.
    public static func didAdvance(before: Date?, after: Date?) -> Bool {
        guard let after else { return false }
        guard let before else { return true }
        return after > before
    }
}

/// Suivi des renouvellements d'un compte : un verrou, un backoff, un verdict définitif.
public struct RefreshState: Sendable, Equatable {
    public var consecutiveFailures: Int
    /// Avant cette date, aucun nouveau renouvellement (backoff).
    public var nextAllowedAt: Date?
    public var lastAttemptAt: Date?
    public var lastSuccessAt: Date?
    /// Vrai pendant qu'un `claude -p "/usage"` tourne pour ce compte.
    public var inProgress: Bool
    /// Un 401 a persisté juste après un renouvellement réussi : le jeton neuf est refusé.
    public var rejectedAfterSuccess: Bool

    public init() {
        consecutiveFailures = 0
        inProgress = false
        rejectedAfterSuccess = false
    }

    /// Un seul renouvellement à la fois, et pas pendant un backoff.
    public func canAttempt(at now: Date) -> Bool {
        guard !inProgress else { return false }
        guard let nextAllowedAt else { return true }
        return nextAllowedAt <= now
    }

    /// Prend le verrou ; faux si un renouvellement tourne déjà ou si le backoff court.
    public mutating func begin(at now: Date) -> Bool {
        guard canAttempt(at: now) else { return false }
        inProgress = true
        lastAttemptAt = now
        return true
    }

    public mutating func recordSuccess(at now: Date) {
        inProgress = false
        consecutiveFailures = 0
        nextAllowedAt = nil
        lastSuccessAt = now
        rejectedAfterSuccess = false
    }

    public mutating func recordFailure(at now: Date, policy: RefreshPolicy) {
        inProgress = false
        consecutiveFailures += 1
        nextAllowedAt = now.addingTimeInterval(policy.backoff(consecutiveFailures: consecutiveFailures))
    }

    /// 401 juste après un renouvellement réussi : verdict définitif, la reconnexion est requise.
    public mutating func recordRejectedAfterSuccess(at now: Date, policy: RefreshPolicy) {
        recordFailure(at: now, policy: policy)
        rejectedAfterSuccess = true
    }

    /// Le login est jugé mort : assez d'échecs d'affilée, ou un jeton neuf refusé.
    public func isDefinitive(policy: RefreshPolicy) -> Bool {
        rejectedAfterSuccess || consecutiveFailures >= policy.definitiveAfter
    }
}

/// Cas où « Reconnecter » s'affiche : seulement un login vraiment mort.
public enum ReconnectRule {
    public static func shouldOffer(_ error: AccountError?) -> Bool {
        switch error {
        case .loginRequired, .credentialsNotFound, .refreshFailed: return true
        default: return false
        }
    }
}

/// Faits non secrets retenus d'une entrée d'identifiants, pour juger un login.
public struct CredentialFacts: Sendable, Equatable {
    public var hasRefreshToken: Bool
    public var expiresAt: Date?
    public var refreshTokenExpiresAt: Date?

    public init(hasRefreshToken: Bool, expiresAt: Date?, refreshTokenExpiresAt: Date? = nil) {
        self.hasRefreshToken = hasRefreshToken
        self.expiresAt = expiresAt
        self.refreshTokenExpiresAt = refreshTokenExpiresAt
    }

    public init(_ credentials: OAuthCredentials) {
        self.init(hasRefreshToken: credentials.hasRefreshToken, expiresAt: credentials.expiresAt,
                  refreshTokenExpiresAt: credentials.refreshTokenExpiresAt)
    }
}

/// Entrée d'identifiants au lancement du login.
public enum LoginBaseline: Sendable, Equatable {
    /// Aucune entrée (nouveau compte, ou entrée absente confirmée).
    case absent
    case known(CredentialFacts)
    /// Lecture en échec : on ne sait pas si le compte avait un refresh token.
    case unknown
}

/// Résultat d'une relecture des identifiants pendant le login.
public enum CredentialRead: Sendable, Equatable {
    case facts(CredentialFacts)
    /// Entrée absente, confirmé (pas une erreur de lecture).
    case absent
    /// Lecture en échec : à refaire, rien n'est conclu.
    case failed
}

/// Verdict du flux « Reconnecter » quand l'entrée trousseau change.
public enum LoginOutcome: Sendable, Equatable {
    /// Rien d'exploitable encore (pas de refresh token, `expiresAt` inchangé) : attendre.
    case pending
    /// Vrai login : le compte n'avait pas de refresh token (ou pas d'entrée) et en a un.
    case loggedIn
    /// `claude` a seulement renouvelé un jeton encore valide au lancement : pas de reconnexion.
    case renewedOnly
    /// L'entrée de départ était illisible : identifiants mis à jour, sans pouvoir dire si
    /// c'est un login ou un simple renouvellement.
    case updated

    /// Seul un vrai login peut être annoncé « connecté » : un renouvellement au démarrage de
    /// `claude` ou une entrée de départ illisible ne le prouvent pas.
    public var provesLogin: Bool { self == .loggedIn }

    /// `before` : l'entrée au lancement du login ; `after` : l'entrée relue après changement.
    /// Un refresh token présent et un jeton encore valide au départ : un changement est un
    /// renouvellement fait au démarrage de `claude`, pas un login. Jeton expiré avec refresh
    /// token : le flux n'est ouvert qu'après un renouvellement délégué définitivement en échec,
    /// donc l'ancien refresh token est mort et une nouvelle entrée vaut login.
    public static func classify(before: LoginBaseline, after: CredentialFacts?, startedAt: Date) -> LoginOutcome {
        guard let after, after.hasRefreshToken else { return .pending }
        switch before {
        case .absent:
            return .loggedIn
        case .unknown:
            return .updated
        case .known(let before):
            guard before.hasRefreshToken else { return .loggedIn }
            guard RefreshPolicy.didAdvance(before: before.expiresAt, after: after.expiresAt) else { return .pending }
            if let expiresAt = before.expiresAt, expiresAt > startedAt { return .renewedOnly }
            return .loggedIn
        }
    }
}

/// Surveillance de l'entrée trousseau pendant le login. Une date de modification n'est
/// consommée que si la relecture a abouti : une lecture en échec sera refaite au tour suivant
/// (et au contrôle de fin de processus), sans perdre le changement.
public struct LoginWatch: Sendable {
    public let baseline: LoginBaseline
    public let startedAt: Date
    public private(set) var lastSeen: Date?

    public init(baseline: LoginBaseline, startedAt: Date, lastSeen: Date?) {
        self.baseline = baseline
        self.startedAt = startedAt
        self.lastSeen = lastSeen
    }

    /// Vrai si la date de modification est nouvelle : les identifiants sont alors à relire.
    public func isNew(_ modifiedAt: Date?) -> Bool {
        guard let modifiedAt else { return false }
        return lastSeen == nil || modifiedAt > lastSeen!
    }

    /// Verdict d'une relecture faite pour la date `modifiedAt`. Une lecture en échec ne
    /// consomme pas la date : le changement reste à relire.
    public mutating func record(modifiedAt: Date?, read: CredentialRead) -> LoginOutcome {
        guard let modifiedAt, isNew(modifiedAt) else { return .pending }
        switch read {
        case .failed:
            return .pending
        case .absent:
            lastSeen = modifiedAt
            return .pending
        case .facts(let facts):
            lastSeen = modifiedAt
            return LoginOutcome.classify(before: baseline, after: facts, startedAt: startedAt)
        }
    }
}

/// Commande du renouvellement délégué, retenue par le spike T0 :
/// `env -u CLAUDE_CODE_OAUTH_TOKEN -u 'ANTHROPIC_*' <VAR>=<dir> DISABLE_AUTOUPDATER=1
///  claude -p "/usage" --no-session-persistence --strict-mcp-config
///  --settings '{"disableAllHooks":true,"remoteControlAtStartup":false}' </dev/null`
public enum DelegatedRefreshCommand {
    public static let settings = #"{"disableAllHooks":true,"remoteControlAtStartup":false}"#

    public static let arguments = [
        "-p", "/usage",
        "--no-session-persistence",
        "--strict-mcp-config",
        "--settings", settings,
    ]

    /// Environnement du processus : `env -u` n'accepte pas de joker, les variables
    /// `ANTHROPIC_*` et `CLAUDE_CODE_OAUTH_TOKEN` sont donc retirées ici. Même logique que le
    /// flux de login : un dossier importé retire aussi `CLAUDE_SECURESTORAGE_CONFIG_DIR`.
    public static func environment(base: [String: String], account: AccountConfig, path: String?) -> [String: String] {
        var environment = base.filter { key, _ in
            !key.hasPrefix("ANTHROPIC_") && key != "CLAUDE_CODE_OAUTH_TOKEN"
        }
        if account.storage == .configDir { environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = nil }
        environment[account.environmentKey] = account.dir
        environment["DISABLE_AUTOUPDATER"] = "1"
        if let path { environment["PATH"] = path }
        return environment
    }
}

extension PollPlan {
    /// Délai jusqu'à la relecture suivante. Un 429 garde la priorité ; une lecture du trousseau
    /// en échec garde le délai normal (pas d'accélération sur des faits en cache). Sinon le
    /// réveil le plus proche parmi : l'intervalle, `expiresAt - scheduleLead` (jamais avant la
    /// fin d'un backoff de renouvellement), et un nouvel essai de renouvellement en attente
    /// (après un 401, par exemple) à `nextAllowedAt`.
    public func nextDelay(after state: AccountPollState, now: Date, refresh policy: RefreshPolicy) -> TimeInterval {
        let base = nextDelay(after: state)
        if case .rateLimited = state.lastError { return base }
        guard state.credentialsReadable, state.tokenHasRefresh else { return base }
        var delay = base
        let retry = state.refresh.nextAllowedAt.map { $0.timeIntervalSince(now) }
        if let expiresAt = state.tokenExpiresAt {
            var wake = expiresAt.addingTimeInterval(-policy.scheduleLead).timeIntervalSince(now)
            if let retry { wake = max(wake, retry) }
            delay = min(delay, max(policy.minimumDelay, wake))
        }
        if let retry, retry > 0, state.refresh.consecutiveFailures > 0 {
            delay = min(delay, max(policy.minimumDelay, retry))
        }
        return delay
    }
}
