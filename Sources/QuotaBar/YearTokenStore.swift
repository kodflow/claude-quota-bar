#if os(macOS)
import Foundation
import QuotaCore
import Security

/// Rangement du jeton d'un an dans l'élément de trousseau PROPRE à l'app
/// (`io.github.kodflow.claude-quota-bar.token`, compte = e-mail). C'est la seule écriture de l'app
/// dans le trousseau : elle ne touche jamais une entrée de Claude Code.
///
/// Remplacer = supprimer l'élément de l'app pour cet e-mail, puis l'ajouter. L'ACL de l'élément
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
        let deleted = SecItemDelete(base as CFDictionary)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else { throw StoreError.keychain(deleted) }

        var attributes = base
        attributes[kSecValueData as String] = Data(token.utf8)
        attributes[kSecAttrLabel as String] = YearToken.keychainService
        if let access = makeAccess() { attributes[kSecAttrAccess as String] = access }
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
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
