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
    /// Durée maximale d'un `claude -p "/usage"` avant que l'app tue son groupe de processus.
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

    public init(hasRefreshToken: Bool, expiresAt: Date?) {
        self.hasRefreshToken = hasRefreshToken
        self.expiresAt = expiresAt
    }

    public init(_ credentials: OAuthCredentials) {
        self.init(hasRefreshToken: credentials.hasRefreshToken, expiresAt: credentials.expiresAt)
    }
}

/// Verdict du flux « Reconnecter » quand l'entrée trousseau change.
public enum LoginOutcome: Sendable, Equatable {
    /// Rien d'exploitable encore (pas de refresh token, `expiresAt` inchangé) : attendre.
    case pending
    /// Vrai login : le compte n'avait pas de refresh token (ou pas d'entrée) et en a un.
    case loggedIn
    /// `claude` a seulement renouvelé un jeton encore valide au lancement : pas de reconnexion.
    case renewedOnly

    /// `before` : l'entrée au lancement du login ; `after` : l'entrée relue après changement.
    /// Un refresh token présent et un jeton encore valide au départ : un changement est un
    /// renouvellement fait au démarrage de `claude`, pas un login. Jeton expiré avec refresh
    /// token : le flux n'est ouvert qu'après un renouvellement délégué définitivement en échec,
    /// donc l'ancien refresh token est mort et une nouvelle entrée vaut login.
    public static func classify(before: CredentialFacts?, after: CredentialFacts?, startedAt: Date) -> LoginOutcome {
        guard let after, after.hasRefreshToken else { return .pending }
        guard let before, before.hasRefreshToken else { return .loggedIn }
        guard RefreshPolicy.didAdvance(before: before.expiresAt, after: after.expiresAt) else { return .pending }
        if let expiresAt = before.expiresAt, expiresAt > startedAt { return .renewedOnly }
        return .loggedIn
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
    /// Délai jusqu'à la relecture suivante, avancé pour que le renouvellement parte vers
    /// `expiresAt - scheduleLead`, jamais avant la fin d'un backoff de renouvellement.
    public func nextDelay(after state: AccountPollState, now: Date, refresh policy: RefreshPolicy) -> TimeInterval {
        let base = nextDelay(after: state)
        if case .rateLimited = state.lastError { return base }
        guard state.tokenHasRefresh, let expiresAt = state.tokenExpiresAt else { return base }
        var wake = expiresAt.addingTimeInterval(-policy.scheduleLead).timeIntervalSince(now)
        if let next = state.refresh.nextAllowedAt {
            wake = max(wake, next.timeIntervalSince(now))
        }
        return min(base, max(policy.minimumDelay, wake))
    }
}
