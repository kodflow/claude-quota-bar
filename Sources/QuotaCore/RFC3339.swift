import Foundation

/// Analyse des dates RFC 3339 renvoyées par l'API (`2026-09-18T22:30:00.555838+00:00`, `...Z`).
///
/// La fraction de seconde peut compter jusqu'à 9 chiffres ; `ISO8601DateFormatter` ne l'accepte
/// pas partout (Linux, anciennes versions de macOS), d'où la découpe manuelle : la partie sans
/// fraction passe par le formateur, la fraction est rajoutée ensuite.
public enum RFC3339 {
    public static func parse(_ raw: String) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }

        var base = text
        var fraction: Double = 0
        if let dot = text.firstIndex(of: "."), let timeMark = text.firstIndex(where: { $0 == "T" || $0 == "t" }), dot > timeMark {
            var end = text.index(after: dot)
            while end < text.endIndex, text[end].isASCII, text[end].isNumber {
                end = text.index(after: end)
            }
            let digits = text[text.index(after: dot)..<end]
            guard !digits.isEmpty else { return nil }
            fraction = Double("0." + digits) ?? 0
            base = String(text[..<dot]) + String(text[end...])
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: base) else { return nil }
        return date.addingTimeInterval(fraction)
    }

    /// Formate une date en RFC 3339 UTC (utile aux tests et aux journaux).
    public static func format(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
