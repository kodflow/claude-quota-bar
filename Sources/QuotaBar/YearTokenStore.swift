#if os(macOS)
import Foundation
import QuotaCore
import Security

/// Rangement du jeton d'un an dans l'élément de trousseau PROPRE à l'app
/// (`io.github.kodflow.claude-quota-bar.token`, compte = e-mail). C'est la seule écriture de l'app
/// dans le trousseau : elle ne touche jamais une entrée de Claude Code.
///
/// Remplacer = supprimer l'élément de l'app pour cet e-mail, puis l'ajouter ; si l'ajout échoue,
/// l'ancien jeton est remis. L'ACL de l'élément
/// autorise l'app et `/usr/bin/security`, par lequel il est relu sans invite (comme un élément
/// créé à la main avec `security add-generic-password`).
enum YearTokenStore {
    enum StoreError: LocalizedError {
        case emptyToken
        case invalidEmail
        case keychain(OSStatus)

        var errorDescription: String? {
            switch self {
            case .emptyToken: return "jeton vide"
            case .invalidEmail: return "e-mail du compte inconnu"
            case .keychain(let status):
                return (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            }
        }
    }

    /// Range ou remplace le jeton. Geste explicite : l'invite système peut s'ouvrir.
    static func store(_ pasted: String, email: String) throws {
        guard let token = YearToken.sanitize(pasted) else { throw StoreError.emptyToken }
        guard EmailIdentity.isPlausible(email) else { throw StoreError.invalidEmail }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: YearToken.keychainService,
            kSecAttrAccount as String: email,
        ]
        // L'ancien jeton est gardé en mémoire : si l'ajout échoue, il est remis, et le filet qui
        // marchait reste en place.
        let previous = currentValue(base)
        let deleted = SecItemDelete(base as CFDictionary)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else { throw StoreError.keychain(deleted) }

        let status = add(Data(token.utf8), base: base)
        guard status == errSecSuccess else {
            if let previous { _ = add(previous, base: base) }
            throw StoreError.keychain(status)
        }
    }

    private static func add(_ value: Data, base: [String: Any]) -> OSStatus {
        var attributes = base
        attributes[kSecValueData as String] = value
        attributes[kSecAttrLabel as String] = YearToken.keychainService
        if let access = makeAccess() { attributes[kSecAttrAccess as String] = access }
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    /// Valeur actuelle de l'élément de l'app, nil s'il n'existe pas. Jamais journalisée.
    private static func currentValue(_ base: [String: Any]) -> Data? {
        var query = base
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    /// ACL : l'app elle-même et `/usr/bin/security`.
    private static func makeAccess() -> SecAccess? {
        var trusted: [SecTrustedApplication] = []
        var me: SecTrustedApplication?
        if SecTrustedApplicationCreateFromPath(nil, &me) == errSecSuccess, let me { trusted.append(me) }
        var tool: SecTrustedApplication?
        if SecTrustedApplicationCreateFromPath(KeychainReader.securityTool, &tool) == errSecSuccess, let tool {
            trusted.append(tool)
        }
        var access: SecAccess?
        guard SecAccessCreate(YearToken.keychainService as CFString, trusted as CFArray, &access) == errSecSuccess else {
            return nil
        }
        return access
    }
}
#endif
