import Foundation

/// Nature d'une fenêtre de quota.
public enum QuotaKind: String, Sendable, Codable, Equatable {
    /// Fenêtre glissante de 5 h.
    case session
    /// Fenêtre hebdomadaire de tout le forfait.
    case weekly
    /// Fenêtre hebdomadaire limitée à une famille de modèles.
    case scoped
}

/// Une fenêtre de quota telle que l'API la renvoie. N'existe que si l'API l'a fournie :
/// un quota absent reste absent, jamais 0 %.
public struct QuotaWindow: Sendable, Equatable, Codable {
    public var kind: QuotaKind
    /// Libellé court en minuscules : « session », « weekly », ou le modèle (« opus », « fable »).
    public var label: String
    /// Pourcentage consommé, tel que renvoyé (peut dépasser 100).
    public var percent: Double
    /// Instant du prochain reset, absent si l'API ne l'a pas donné.
    public var resetsAt: Date?
    /// `is_active` de l'API ; vrai quand l'API ne le précise pas.
    public var isActive: Bool

    public init(kind: QuotaKind, label: String, percent: Double, resetsAt: Date?, isActive: Bool = true) {
        self.kind = kind
        self.label = label
        self.percent = percent
        self.resetsAt = resetsAt
        self.isActive = isActive
    }
}

/// Solde de crédits mensuels (extra usage), quand l'API l'expose et qu'il est activé.
public struct ExtraUsage: Sendable, Equatable, Codable {
    public var percent: Double
    public var usedMinor: Double
    public var limitMinor: Double
    public var currency: String
    public var decimals: Int

    public init(percent: Double, usedMinor: Double, limitMinor: Double, currency: String, decimals: Int) {
        self.percent = percent
        self.usedMinor = usedMinor
        self.limitMinor = limitMinor
        self.currency = currency
        self.decimals = decimals
    }
}

/// Instantané des quotas d'un compte à un instant donné.
public struct UsageSnapshot: Sendable, Equatable, Codable {
    public var session: QuotaWindow?
    public var weekly: QuotaWindow?
    public var scoped: [QuotaWindow]
    public var extra: ExtraUsage?

    public init(session: QuotaWindow? = nil, weekly: QuotaWindow? = nil, scoped: [QuotaWindow] = [], extra: ExtraUsage? = nil) {
        self.session = session
        self.weekly = weekly
        self.scoped = scoped
        self.extra = extra
    }

    /// Toutes les fenêtres présentes, session d'abord.
    public var windows: [QuotaWindow] {
        [session, weekly].compactMap { $0 } + scoped
    }

    /// Vrai quand l'API n'a renvoyé aucune fenêtre exploitable.
    public var isEmpty: Bool { windows.isEmpty }

    /// Le pourcentage le plus élevé parmi les fenêtres présentes, nil si aucune.
    public var worstPercent: Double? {
        windows.map(\.percent).max()
    }
}
