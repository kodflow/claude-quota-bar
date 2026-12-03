import Foundation

/// Nom de l'entrée trousseau où Claude Code range les identifiants d'un compte.
///
/// Vérifié dans le binaire de Claude Code 2.1.334 : le dossier qui sert au nom est
/// `CLAUDE_SECURESTORAGE_CONFIG_DIR` quand la variable est définie, sinon `CLAUDE_CONFIG_DIR`.
/// Sans aucune des deux, le service est `Claude Code-credentials` ; sinon
/// `Claude Code-credentials-` suivi des 8 premiers hex de sha256(chemin en NFC).
/// `CLAUDE_SECURESTORAGE_CONFIG_DIR` est haché tel quel (NFC seulement) : l'app doit passer à
/// `claude` exactement la chaîne qu'elle hache, d'où un chemin toujours normalisé en amont.
public enum KeychainNaming {
    public static let baseService = "Claude Code-credentials"

    /// Chemin absolu normalisé : tilde développé, `.`/`..` résolus, sans barre finale, en NFC.
    public static func normalize(_ path: String, home: String) -> String {
        var expanded = path
        if expanded == "~" {
            expanded = home
        } else if expanded.hasPrefix("~/") {
            expanded = home + String(expanded.dropFirst(1))
        }
        var standardized = (expanded as NSString).standardizingPath
        while standardized.count > 1, standardized.hasSuffix("/") { standardized.removeLast() }
        return standardized.precomposedStringWithCanonicalMapping
    }

    static func suffixed(_ hashedPath: String) -> String {
        baseService + "-" + String(SHA256.hex(Array(hashedPath.precomposedStringWithCanonicalMapping.utf8)).prefix(8))
    }

    /// Service d'un dossier passé dans `CLAUDE_SECURESTORAGE_CONFIG_DIR`. Une valeur vide donne
    /// le service sans suffixe, comme dans Claude Code.
    public static func service(forSecureStorageDir value: String) -> String {
        value.isEmpty ? baseService : suffixed(value)
    }

    /// Service d'un dossier passé explicitement dans `CLAUDE_CONFIG_DIR`.
    public static func service(forConfigDir path: String, home: String) -> String {
        suffixed(normalize(path, home: home))
    }

    /// Services candidats pour un dossier importé. `~/.claude` peut avoir les deux entrées : celle
    /// sans variable et celle avec `CLAUDE_CONFIG_DIR=~/.claude`. L'appelant garde la plus récente.
    public static func candidateServices(forConfigDir path: String, home: String) -> [String] {
        let hashed = service(forConfigDir: path, home: home)
        if normalize(path, home: home) == normalize("~/.claude", home: home) {
            return [hashed, baseService]
        }
        return [hashed]
    }

    /// Service qu'utilise `super-claude` sans compte actif choisi : `CLAUDE_CONFIG_DIR=~/.claude`.
    public static func defaultActiveService(home: String) -> String {
        service(forConfigDir: "~/.claude", home: home)
    }
}
