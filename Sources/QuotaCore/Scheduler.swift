import Foundation

/// Backoff exponentiel maison pour les 429, dont le `Retry-After` est
/// souvent absent ou à 0 : `base × 2^(n-1)`, plafonné, et jamais sous un `Retry-After` exploitable.
public struct Backoff: Sendable, Equatable {
    public var base: TimeInterval
    public var cap: TimeInterval

    public init(base: TimeInterval = 60, cap: TimeInterval = 30 * 60) {
        self.base = base
        self.cap = cap
    }

    /// Délai avant la prochaine tentative après `consecutiveFailures` 429 d'affilée (≥ 1).
    public func delay(consecutiveFailures: Int, retryAfter: TimeInterval? = nil) -> TimeInterval {
        let n = max(1, consecutiveFailures)
        let exponent = min(n - 1, 30)
        let computed = min(cap, base * pow(2, Double(exponent)))
        guard let retryAfter, retryAfter > 0 else { return computed }
        return min(cap, max(computed, retryAfter))
    }
}

/// Planification : intervalle commun, comptes décalés dans l'intervalle pour lisser les appels.
public struct PollPlan: Sendable, Equatable {
    public var interval: TimeInterval
    public var backoff: Backoff

    public init(interval: TimeInterval = 5 * 60, backoff: Backoff = Backoff()) {
        self.interval = interval
        self.backoff = backoff
    }

    /// Décalage du compte `index` parmi `count` : réparti uniformément dans l'intervalle.
    public func staggerOffset(index: Int, count: Int) -> TimeInterval {
        guard count > 1, index > 0 else { return 0 }
        return interval * Double(index % count) / Double(count)
    }

    /// Délai jusqu'à la lecture suivante, d'après l'état qui vient d'être mis à jour.
    public func nextDelay(after state: AccountPollState) -> TimeInterval {
        if case .rateLimited(let retryAfter) = state.lastError {
            return backoff.delay(consecutiveFailures: state.consecutiveRateLimits, retryAfter: retryAfter)
        }
        return interval
    }
}

/// Erreur affichable d'une lecture de quota.
public enum AccountError: Error, Equatable, Sendable {
    /// Jeton d'un an refusé : une relecture 1Password du compte est lancée (une fois).
    case unauthorized
    case forbidden
    case rateLimited(retryAfter: TimeInterval?)
    case http(Int)
    case decoding
    case network(String)

    public init(_ fetch: UsageFetchError) {
        switch fetch {
        case .unauthorized: self = .unauthorized
        case .forbidden: self = .forbidden
        case .rateLimited(let retryAfter): self = .rateLimited(retryAfter: retryAfter)
        case .http(let status): self = .http(status)
        case .decoding: self = .decoding
        case .transport(let message): self = .network(message)
        }
    }

    /// Message court en français pour la carte du compte.
    public var message: String {
        switch self {
        case .unauthorized: return "Jeton 1Password refusé (401) : remplacez-le dans 1Password puis rechargez"
        case .forbidden: return "Jeton refusé (403)"
        case .rateLimited: return "Limité par l'API (429), nouvel essai plus tard"
        case .http(let status): return "Erreur HTTP \(status)"
        case .decoding: return "Réponse illisible"
        case .network(let detail): return "Réseau : \(detail)"
        }
    }
}

/// Origine d'un instantané. Seule source restante : le jeton d'un an lu dans 1Password
/// (en-têtes du `POST /v1/messages` minimal, 5 h et semaine).
public enum SnapshotSource: String, Sendable, Codable, Equatable {
    case yearToken
}

public enum SnapshotBinding {
    /// Vrai si l'instantané a été produit pour l'e-mail du compte.
    public static func isBound(snapshotEmail: String?, accountEmail: String?) -> Bool {
        EmailIdentity.same(snapshotEmail, accountEmail)
    }
}

/// État de suivi d'un compte : le dernier bon instantané reste affiché quand une lecture échoue.
public struct AccountPollState: Sendable, Equatable {
    public var lastGood: UsageSnapshot?
    public var lastGoodAt: Date?
    public var lastError: AccountError?
    public var lastAttemptAt: Date?
    public var consecutiveRateLimits: Int
    public var nextAttemptAt: Date?
    /// Forfait affiché en badge (connu en démo seulement : le jeton d'un an ne le donne pas).
    public var subscriptionType: String?
    public var rateLimitTier: String?
    /// E-mail pour lequel `lastGood` a été lu (nil : instantané non lié).
    public var snapshotEmail: String?
    public var snapshotSource: SnapshotSource?

    public init() {
        consecutiveRateLimits = 0
    }

    /// Succès sans liaison : l'ancienne liaison est effacée, l'instantané n'est jamais affiché.
    public mutating func recordSuccess(_ snapshot: UsageSnapshot, at now: Date) {
        lastGood = snapshot
        lastGoodAt = now
        lastAttemptAt = now
        lastError = nil
        consecutiveRateLimits = 0
        snapshotEmail = nil
        snapshotSource = nil
    }

    /// Succès lié à l'e-mail du compte dont le jeton a servi.
    public mutating func recordSuccess(_ snapshot: UsageSnapshot, at now: Date, boundTo email: String, source: SnapshotSource) {
        recordSuccess(snapshot, at: now)
        snapshotEmail = email
        snapshotSource = source
    }

    /// Instantané affichable pour ce compte : seulement s'il est lié à son e-mail.
    public func boundSnapshot(accountEmail: String?) -> UsageSnapshot? {
        guard SnapshotBinding.isBound(snapshotEmail: snapshotEmail, accountEmail: accountEmail) else { return nil }
        return lastGood
    }

    /// Oublie l'instantané (e-mail changé, jeton disparu).
    public mutating func dropSnapshot() {
        lastGood = nil
        lastGoodAt = nil
        snapshotEmail = nil
        snapshotSource = nil
    }

    /// Une erreur ne touche jamais au dernier bon instantané.
    public mutating func recordFailure(_ error: AccountError, at now: Date) {
        lastAttemptAt = now
        lastError = error
        if case .rateLimited = error {
            consecutiveRateLimits += 1
        } else {
            consecutiveRateLimits = 0
        }
    }

    /// Vrai si un backoff 429 est en cours : une actualisation manuelle doit attendre.
    public func isBackingOff(at now: Date) -> Bool {
        guard consecutiveRateLimits > 0, let next = nextAttemptAt else { return false }
        return next > now
    }
}

/// Textes relatifs en français : « vu il y a 3 min », « reset dans 2 h 05 ».
public enum RelativeText {
    public static func ago(from date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "à l'instant" }
        let minutes = seconds / 60
        if minutes < 60 { return "il y a \(minutes) min" }
        let hours = minutes / 60
        if hours < 48 { return "il y a \(hours) h" }
        return "il y a \(hours / 24) j"
    }

    public static func countdown(to date: Date, now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        return seconds <= 0 ? "maintenant" : duration(seconds)
    }

    /// Durée lisible : « 12 min », « 2 h 05 », « 3 j 4 h ». Arrondie à la minute supérieure.
    public static func duration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded(.up)))
        let minutes = max(1, (seconds + 59) / 60)
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        if hours < 24 { return rest == 0 ? "\(hours) h" : "\(hours) h \(rest < 10 ? "0" : "")\(rest)" }
        let days = hours / 24
        let restHours = hours % 24
        return restHours == 0 ? "\(days) j" : "\(days) j \(restHours) h"
    }
}
