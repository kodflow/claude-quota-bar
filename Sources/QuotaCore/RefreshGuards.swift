import Foundation

/// Gardes du renouvellement délégué dans l'emplacement privé.
///
/// Le refresh token ne sert qu'une fois : un `claude` tué en pleine rotation perd le login. Le
/// 09/12, un délai mesuré à l'horloge murale a expiré pendant une DarkWake (le temps de veille
/// comptait) et le processus a été tué de force. D'où : rien pendant la veille ni juste après le
/// réveil, un délai mesuré sur une horloge qui ne compte pas la veille, et jamais SIGKILL.

/// Horloge monotone en secondes. En production : `ProcessInfo.systemUptime`, qui ne compte pas le
/// temps de veille (même sémantique que `SuspendingClock`) : un processus gelé par la veille ne
/// consomme pas son délai.
public protocol MonotonicClock: Sendable {
    func now() -> TimeInterval
}

public struct SystemUptimeClock: MonotonicClock {
    public init() {}
    public func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
}

/// Veille et réveil : aucun renouvellement pendant la veille, ni dans les 60 s qui suivent
/// `didWake` (réseau et trousseau pas encore prêts, DarkWake brève).
public struct WakeGuard: Sendable, Equatable {
    public static let quietPeriod: TimeInterval = 60

    public private(set) var asleep = false
    /// Instant du dernier réveil, sur l'horloge monotone.
    public private(set) var wokeAt: TimeInterval?
    public var quietPeriod: TimeInterval

    public init(quietPeriod: TimeInterval = WakeGuard.quietPeriod) {
        self.quietPeriod = quietPeriod
    }

    public mutating func willSleep() {
        asleep = true
    }

    public mutating func didWake(at uptime: TimeInterval) {
        asleep = false
        wokeAt = uptime
    }

    public func allowsRefresh(at uptime: TimeInterval) -> Bool {
        guard !asleep else { return false }
        guard let wokeAt else { return true }
        return uptime - wokeAt >= quietPeriod
    }

    /// Secondes à attendre avant qu'un renouvellement soit permis (0 s'il l'est déjà, nil pendant
    /// la veille).
    public func remainingQuiet(at uptime: TimeInterval) -> TimeInterval? {
        guard !asleep else { return nil }
        guard let wokeAt else { return 0 }
        return max(0, quietPeriod - (uptime - wokeAt))
    }
}

/// Ce que fait le superviseur d'un `claude` à un instant donné.
public enum TimeoutAction: Sendable, Equatable {
    case keepWaiting
    /// Délai dépassé : SIGTERM au groupe, une seule fois.
    case sendTerminate
    /// SIGTERM envoyé et la grâce écoulée : l'app cesse d'attendre et laisse le processus finir
    /// seul (il reste récolté en arrière-plan). Jamais SIGKILL : tuer `claude` en pleine rotation
    /// ferait perdre le refresh token.
    case abandon
}

/// Délai monotone du renouvellement délégué. `elapsed` se mesure sur `MonotonicClock`.
public struct RefreshTimeoutPolicy: Sendable, Equatable {
    public var timeout: TimeInterval
    public var grace: TimeInterval

    public init(timeout: TimeInterval = 45, grace: TimeInterval = 30) {
        self.timeout = timeout
        self.grace = grace
    }

    /// `terminateSentAt` : instant (monotone, relatif au départ) du SIGTERM, nil s'il n'est pas parti.
    public func action(elapsed: TimeInterval, terminateSentAt: TimeInterval?) -> TimeoutAction {
        if let sent = terminateSentAt {
            return elapsed - sent >= grace ? .abandon : .keepWaiting
        }
        return elapsed >= timeout ? .sendTerminate : .keepWaiting
    }

    /// Seul signal que le superviseur envoie.
    public static let signalName = "SIGTERM"
}

/// Sérialiseur global : un seul renouvellement ou login à la fois, tous comptes confondus, dans
/// l'ordre d'arrivée. `acquire()` attend son tour ; `release()` le passe au suivant.
public final class AsyncSerializer: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if busy {
                waiters.append(continuation)
                lock.unlock()
            } else {
                busy = true
                lock.unlock()
                continuation.resume()
            }
        }
    }

    public func release() {
        lock.lock()
        if waiters.isEmpty {
            busy = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }

    public var isBusy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return busy
    }
}

/// Une ligne du journal des renouvellements : aucun secret, aucune adresse, seulement l'id du
/// compte, les échéances et l'issue. Sert à mesurer si `refreshTokenExpiresAt` avance à chaque
/// renouvellement.
public struct RefreshLogEntry: Sendable, Equatable {
    public var at: Date
    public var accountID: UUID
    public var outcome: String
    public var expiresBefore: Date?
    public var expiresAfter: Date?
    public var refreshExpiresBefore: Date?
    public var refreshExpiresAfter: Date?

    public init(at: Date, accountID: UUID, outcome: String, expiresBefore: Date?, expiresAfter: Date?,
                refreshExpiresBefore: Date?, refreshExpiresAfter: Date?) {
        self.at = at
        self.accountID = accountID
        self.outcome = outcome
        self.expiresBefore = expiresBefore
        self.expiresAfter = expiresAfter
        self.refreshExpiresBefore = refreshExpiresBefore
        self.refreshExpiresAfter = refreshExpiresAfter
    }

    public var line: String {
        func f(_ date: Date?) -> String { date.map(RFC3339.format) ?? "-" }
        return "\(RFC3339.format(at)) account=\(accountID.uuidString.lowercased()) outcome=\(outcome)"
            + " expiresAt=\(f(expiresBefore))->\(f(expiresAfter))"
            + " refreshTokenExpiresAt=\(f(refreshExpiresBefore))->\(f(refreshExpiresAfter))\n"
    }
}

/// Fin de la connexion privée (`refreshTokenExpiresAt`) : avertissement 7 jours avant.
public enum LoginExpiry: Sendable, Equatable {
    case unknown
    case ok(Date)
    case soon(Date)
    case expired(Date)

    public static let warningLead: TimeInterval = 7 * 24 * 3600

    public static func evaluate(_ refreshTokenExpiresAt: Date?, now: Date) -> LoginExpiry {
        guard let date = refreshTokenExpiresAt else { return .unknown }
        if date <= now { return .expired(date) }
        if date.timeIntervalSince(now) <= warningLead { return .soon(date) }
        return .ok(date)
    }

    public var needsAttention: Bool {
        switch self {
        case .soon, .expired: return true
        default: return false
        }
    }
}

/// État de la connexion privée d'un compte.
public enum ConnectionState: Sendable, Equatable {
    /// Aucun e-mail ou aucun login dans l'emplacement privé : bouton « Connecter ».
    case needsConnect
    case connected
    /// Jeton vide, refresh token absent, 401 persistant : bouton « Reconnecter ».
    case reconnectRequired
    /// Le profil de l'emplacement n'est pas celui du compte.
    case refused(actual: String)

    public var offersLogin: Bool { self != .connected }

    public var buttonTitle: String? {
        switch self {
        case .connected: return nil
        case .needsConnect: return "Connecter"
        case .reconnectRequired, .refused: return "Reconnecter"
        }
    }

    public var message: String? {
        switch self {
        case .connected: return nil
        case .needsConnect: return "Connexion privée à créer"
        case .reconnectRequired: return "Reconnexion requise"
        case .refused(let actual): return "Emplacement privé connecté à \(actual) : refusé"
        }
    }
}

/// Lecture de l'emplacement privé, sans le jeton.
public enum SlotRead: Sendable, Equatable {
    /// Aucune entrée : jamais connecté (ou déconnecté).
    case absent
    /// Entrée présente mais jeton vide ou refresh token absent.
    case empty
    case credentials(CredentialFacts)
    /// Lecture en échec (trousseau) : rien n'est conclu.
    case unreadable
}

public enum ConnectionRule {
    /// État d'après la lecture de l'emplacement et la dernière réponse de l'usage.
    /// `unauthorizedAfterRefresh` : 401 qui a persisté après un renouvellement (ou sans
    /// renouvellement possible).
    public static func state(email: String?, read: SlotRead, unauthorizedAfterRefresh: Bool = false,
                             previous: ConnectionState = .needsConnect) -> ConnectionState {
        guard let email, !email.isEmpty else { return .needsConnect }
        switch read {
        case .absent:
            return .needsConnect
        case .empty:
            return .reconnectRequired
        case .unreadable:
            return previous
        case .credentials(let facts):
            if !facts.hasRefreshToken || unauthorizedAfterRefresh { return .reconnectRequired }
            return .connected
        }
    }

    /// Le filet d'un an prend le relais quand la lecture privée n'a rien donné : connexion
    /// absente ou morte, ou réponse en échec (403, 5xx, réseau…). Un 429 garde le dernier
    /// instantané complet plutôt que de le remplacer par la version réduite.
    public static func usesFallback(_ state: ConnectionState, privateUsage: PrivateUsageOutcome) -> Bool {
        guard state == .connected else { return true }
        switch privateUsage {
        case .success, .rateLimited: return false
        case .failed, .notAttempted: return true
        }
    }
}

/// Issue de la lecture d'usage privée pendant un tour.
public enum PrivateUsageOutcome: Sendable, Equatable {
    case success
    case rateLimited
    case failed
    /// Aucune requête faite (pas de jeton utilisable).
    case notAttempted
}

/// Liaison d'un instantané à l'identité qui l'a produit : affiché, écrit dans `status.json` ou
/// utilisé pour une alerte seulement s'il a été produit par le compte vérifié.
public enum SnapshotSource: String, Sendable, Codable, Equatable {
    /// Usage complet lu avec le jeton de l'emplacement privé, profil vérifié.
    case privateSlot
    /// En-têtes du `POST /v1/messages` minimal, jeton d'un an : 5 h et semaine seulement.
    case yearToken
}

public enum SnapshotBinding {
    /// Vrai si l'instantané a été produit par l'identité vérifiée du compte.
    public static func isBound(snapshotEmail: String?, accountEmail: String?) -> Bool {
        EmailIdentity.same(snapshotEmail, accountEmail)
    }
}
