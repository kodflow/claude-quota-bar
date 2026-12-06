import Foundation

/// Clé de dédoublonnage : une alerte par compte, fenêtre, reset et seuil.
public struct AlertKey: Hashable, Codable, Sendable {
    public var account: String
    /// `<nature>:<libellé>` de la fenêtre.
    public var window: String
    /// Reset de la fenêtre arrondi à la minute (absent si l'API ne l'a pas donné).
    public var reset: Int?
    public var threshold: Int

    public init(account: String, window: String, reset: Int?, threshold: Int) {
        self.account = account
        self.window = window
        self.reset = reset
        self.threshold = threshold
    }
}

/// Une notification à émettre.
public struct UsageAlert: Equatable, Sendable {
    public var accountID: String
    public var accountName: String
    public var windowLabel: String
    public var threshold: Int
    public var percent: Double
    public var resetsAt: Date?

    public var title: String { "\(accountName) : \(windowLabel) à \(threshold) %" }

    public func body(now: Date) -> String {
        var text = "La fenêtre « \(windowLabel) » a atteint \(Int(percent.rounded())) % du quota."
        if let resetsAt, resetsAt > now {
            text += " Reset dans \(RelativeText.countdown(to: resetsAt, now: now))."
        }
        return text
    }
}

/// Calcul pur de « faut-il notifier » : aucun réseau, aucune horloge, aucun état global.
public enum UsageAlerts {
    /// Seuils en pourcentage, croissants.
    public static let thresholds = [80, 95]

    /// Évalue un instantané. Renvoie les alertes à émettre et l'ensemble des clés déjà vues, à
    /// conserver pour l'appel suivant.
    ///
    /// - Un seuil n'alerte qu'une fois par fenêtre et par reset, pas à chaque lecture.
    /// - Si plusieurs seuils sont franchis d'un coup (70 % → 96 %), une seule alerte part, pour
    ///   le plus haut, et les seuils inférieurs sont considérés comme vus.
    /// - Un reset différent (fenêtre renouvelée) réarme la fenêtre ; les clés de l'ancien reset
    ///   sont oubliées pour que l'ensemble ne grossisse pas.
    /// - Un `resetsAt` absent d'une lecture garde le dernier reset connu ; une fenêtre qui n'en a
    ///   jamais donné n'est réarmée par rien : une seule alerte par seuil.
    public static func evaluate(
        accountID: String,
        accountName: String,
        snapshot: UsageSnapshot,
        notified: Set<AlertKey>
    ) -> (alerts: [UsageAlert], notified: Set<AlertKey>) {
        var seen = notified
        var alerts: [UsageAlert] = []
        for window in snapshot.windows {
            let id = "\(window.kind.rawValue):\(window.label)"
            var reset = window.resetsAt.map { Int(($0.timeIntervalSince1970 / 60).rounded()) }
            // Un `resetsAt` absent d'une lecture n'est pas un reset : on garde le dernier connu.
            if reset == nil, let known = seen.first(where: { $0.account == accountID && $0.window == id }) {
                reset = known.reset
            }
            seen = seen.filter { !($0.account == accountID && $0.window == id && $0.reset != reset) }
            let crossed = thresholds.filter { window.percent >= Double($0) }
            let keys = crossed.map { AlertKey(account: accountID, window: id, reset: reset, threshold: $0) }
            let fresh = keys.filter { !seen.contains($0) }
            seen.formUnion(keys)
            if let top = fresh.map(\.threshold).max() {
                alerts.append(UsageAlert(accountID: accountID, accountName: accountName, windowLabel: window.label,
                                         threshold: top, percent: window.percent, resetsAt: window.resetsAt))
            }
        }
        return (alerts, seen)
    }
}
