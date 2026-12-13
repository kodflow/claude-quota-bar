import Foundation

/// Comparaison d'e-mails : casse et espaces ignorés. Un compte suivi est associé à son élément
/// 1Password par cet e-mail.
public enum EmailIdentity {
    public static func normalize(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func same(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return false }
        let l = normalize(lhs)
        return !l.isEmpty && l == normalize(rhs)
    }

    /// Forme minimale d'une adresse : un `@` entre deux parties non vides, sans espace.
    public static func isPlausible(_ email: String) -> Bool {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".") && !trimmed.contains(" ")
    }
}
