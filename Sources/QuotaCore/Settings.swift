import Foundation

/// Intervalle de lecture de base choisi par l'utilisateur : des valeurs fixes, jamais un champ libre.
/// Seul l'intervalle de base change ; le backoff 429 de `PollPlan.nextDelay(after:)` garde sa
/// logique, et `FallbackThrottle` espace toujours deux requêtes d'un compte d'au moins 15 min.
public enum RefreshInterval {
    /// Choix proposés, en minutes.
    public static let allowedMinutes = [1, 2, 5, 10, 15]
    public static let defaultMinutes = 5

    /// Valeur stockée → valeur utilisable : une valeur absente ou hors liste redonne le défaut.
    public static func resolve(stored: Int?) -> Int {
        guard let stored, allowedMinutes.contains(stored) else { return defaultMinutes }
        return stored
    }

    public static func seconds(minutes: Int) -> TimeInterval {
        TimeInterval(resolve(stored: minutes) * 60)
    }

    /// Libellé court du choix : « 5 min ».
    public static func label(minutes: Int) -> String { "\(minutes) min" }
}
