#if os(macOS)
import Foundation
import QuotaCore
import Security

/// Rangement dans les éléments de trousseau PROPRES à l'app : jeton d'un an
/// (`io.github.kodflow.claude-quota-bar.token`, compte = e-mail) et jeton du compte de service
/// 1Password (`io.github.kodflow.claude-quota-bar.op-service-account`, compte `QuotaBar`). Ce sont les
/// seules écritures de l'app dans le trousseau : elle ne touche jamais une entrée de Claude Code.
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

    /// Range ou remplace le jeton. `gesture` : geste explicite, seul cas où l'invite système peut
    /// s'ouvrir ; un passage automatique (lancement, resynchronisation, 401) écrit en silence ou
    /// échoue.
    static func store(_ pasted: String, email: String, gesture: Bool) async throws {
        guard let token = YearToken.sanitize(pasted) else { throw StoreError.emptyToken }
        guard EmailIdentity.isPlausible(email) else { throw StoreError.invalidEmail }
        let value = Data(token.utf8)
        try await serialized { try replace(value, service: YearToken.keychainService, account: email, gesture: gesture) }
    }

    /// Range ou remplace le jeton du compte de service 1Password
    /// (`io.github.kodflow.claude-quota-bar.op-service-account`, compte `QuotaBar`), même ACL.
    /// Toujours sur geste explicite (jeton collé puis vérifié).
    static func storeServiceAccount(_ token: ServiceAccountToken) async throws {
        let value = Data(token.value.utf8)
        try await serialized {
            try replace(value, service: OnePassword.serviceAccountKeychainService,
                        account: OnePassword.serviceAccountKeychainAccount, gesture: true)
        }
    }

    /// File série hors du fil principal : `security` peut prendre jusqu'à 5 s, et un remplacement
    /// (lecture, suppression, ajout, restauration) ne doit jamais s'entrelacer avec un autre.
    private static let queue = DispatchQueue(label: "quotabar.keychain.store")

    private static func serialized(_ body: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try body()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Supprime puis ajoute l'élément de l'app ; si l'ajout échoue, l'ancienne valeur est remise.
    /// Tous les appels framework passent par `KeychainAccess`, gardés hors geste.
    private static func replace(_ value: Data, service: String, account: String, gesture: Bool) throws {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // L'ancien jeton est gardé en mémoire : si l'ajout échoue, il est remis, et le filet qui
        // marchait reste en place. Illisible : rien n'est supprimé.
        let previous = try currentValue(base, service: service, account: account, gesture: gesture)
        let deleted = KeychainAccess.delete(base, service: service, gesture: gesture)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else { throw StoreError.keychain(deleted) }

        let status = add(value, base: base, gesture: gesture)
        guard status == errSecSuccess else {
            if let previous { _ = add(previous, base: base, gesture: gesture) }
            throw StoreError.keychain(status)
        }
    }

    private static func add(_ value: Data, base: [String: Any], gesture: Bool) -> OSStatus {
        var attributes = base
        attributes[kSecValueData as String] = value
        let service = (base[kSecAttrService as String] as? String) ?? YearToken.keychainService
        attributes[kSecAttrLabel as String] = service
        if let access = makeAccess(label: service) { attributes[kSecAttrAccess as String] = access }
        return KeychainAccess.add(attributes, service: service, gesture: gesture)
    }

    /// Valeur actuelle de l'élément de l'app, nil s'il n'existe pas. Lue par `security` (dans
    /// l'ACL, sans invite) ; Security.framework seulement sur geste explicite. Jamais journalisée.
    private static func currentValue(_ base: [String: Any], service: String, account: String,
                                     gesture: Bool) throws -> Data? {
        let failure: KeychainFailure
        switch SecurityTool.read(service: service, account: account, gesture: gesture) {
        case .success(let data): return data
        case .failure(let value): failure = value
        }
        switch KeychainPolicy.afterToolFailure(failure.status, gesture: gesture) {
        case .notFound:
            return nil
        case .requireGesture:
            throw StoreError.keychain(errSecInteractionNotAllowed)
        case .frameworkWithPrompt:
            var query = base
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecReturnData as String] = true
            let (status, result) = KeychainAccess.copyMatching(query, service: service, operation: .data, gesture: true)
            switch status {
            case errSecSuccess: return result as? Data
            case errSecItemNotFound: return nil
            default: throw StoreError.keychain(status)
            }
        }
    }

    /// ACL : l'app elle-même et `/usr/bin/security`.
    private static func makeAccess(label: String) -> SecAccess? {
        var trusted: [SecTrustedApplication] = []
        var me: SecTrustedApplication?
        if SecTrustedApplicationCreateFromPath(nil, &me) == errSecSuccess, let me { trusted.append(me) }
        var tool: SecTrustedApplication?
        if SecTrustedApplicationCreateFromPath(SecurityTool.path, &tool) == errSecSuccess, let tool {
            trusted.append(tool)
        }
        var access: SecAccess?
        guard SecAccessCreate(label as CFString, trusted as CFArray, &access) == errSecSuccess else {
            return nil
        }
        return access
    }
}
#endif
