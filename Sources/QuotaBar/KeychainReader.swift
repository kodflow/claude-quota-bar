#if os(macOS)
import Foundation
import QuotaCore
import Security

/// Lecture SEULE des identifiants que Claude Code range pour un compte : l'emplacement privé de
/// l'app (usage), l'emplacement de session nommé par `active` (profil seulement, P4), et le jeton
/// d'un an rangé dans l'élément propre à l'app.
///
/// Claude Code écrit son entrée avec `/usr/bin/security` : l'outil figure donc dans l'ACL de
/// l'entrée, et la relire avec `security find-generic-password -w` ne déclenche aucune invite,
/// même après une reconstruction de l'app ou une réécriture de l'entrée par Claude Code.
/// La sortie de `security` contient le jeton : elle n'est jamais journalisée ni affichée.
/// Repli : `<dir>/.credentials.json`, puis, sur geste explicite seulement, Security.framework
/// avec l'invite système. Hors geste, aucun appel au framework pour la donnée. Tous les accès
/// framework passent par `KeychainAccess`, et les échecs vont au journal `keychain.log`.
actor KeychainReader {
    private let home: String
    private let user: String

    init(home: String = NSHomeDirectory(), user: String = NSUserName()) {
        self.home = home
        self.user = user
    }

    /// Date de modification de l'entrée la plus récente du compte, nil si aucune. Les attributs
    /// passent aussi par `KeychainAccess`, en silence : un trousseau verrouillé ne doit pas
    /// ouvrir d'invite de déverrouillage au nom de l'app.
    func entryModificationDate(for account: AccountConfig) -> Date? {
        newestService(services: account.keychainServices(home: home))?.date
    }

    /// Date de modification d'une entrée précise, nil si elle n'existe pas.
    func modificationDate(service: String) -> Date? {
        newestService(services: [service])?.date
    }

    /// Identifiants de l'emplacement privé d'un compte (jamais d'un emplacement de session). Si
    /// le trousseau refuse l'écriture, Claude Code range le login dans
    /// `<CLAUDE_CONFIG_DIR>/.credentials.json` : ce fichier de l'emplacement privé sert de repli.
    func readPrivate(slotDir: String, allowUI: Bool = false) -> Result<OAuthCredentials, AccountError> {
        let keychain = readService(PrivateSlot.service(forDir: slotDir), allowUI: allowUI)
        if case .failure(.credentialsNotFound) = keychain,
           let data = try? Data(contentsOf: privateCredentialsFile(slotDir)) {
            return decode(data)
        }
        return keychain
    }

    /// Date de la dernière écriture d'un login dans l'emplacement privé : entrée trousseau ou
    /// fichier de repli, la plus récente.
    func privateModificationDate(slotDir: String) -> Date? {
        let keychain = modificationDate(service: PrivateSlot.service(forDir: slotDir))
        let attributes = try? FileManager.default.attributesOfItem(atPath: privateCredentialsFile(slotDir).path)
        let file = attributes?[.modificationDate] as? Date
        switch (keychain, file) {
        case let (k?, f?): return max(k, f)
        default: return keychain ?? file
        }
    }

    private func privateCredentialsFile(_ slotDir: String) -> URL {
        URL(fileURLWithPath: slotDir).appendingPathComponent(".credentials.json")
    }

    /// Lecture d'une entrée précise : `security`, puis, sur geste seulement, Security.framework.
    func readService(_ service: String, allowUI: Bool) -> Result<OAuthCredentials, AccountError> {
        guard newestService(services: [service]) != nil else { return .failure(.credentialsNotFound) }
        switch readData(service: service, account: user, gesture: allowUI) {
        case .found(let data): return decode(data)
        case .absent: return .failure(.credentialsNotFound)
        case .failed(let error): return .failure(error)
        }
    }

    /// Jeton d'un an du compte (élément de l'app, compte = e-mail). `.unreadable` si la lecture a
    /// échoué : jamais confondu avec l'absence. `allowUI` : geste explicite (« Autoriser
    /// l'accès »), seul cas où le repli framework peut ouvrir l'invite ; sinon jamais d'invite.
    /// La valeur n'est jamais journalisée.
    func readYearToken(email: String, allowUI: Bool) -> KeychainRead<String> {
        switch readData(service: YearToken.keychainService, account: email, gesture: allowUI) {
        case .found(let data):
            // Lu, mais sans forme de jeton : comme absent, un import peut le remplacer.
            guard let token = String(data: data, encoding: .utf8).flatMap(YearToken.sanitize) else { return .absent }
            return .found(token)
        case .absent: return .absent
        case .failed: return .unreadable
        }
    }

    /// Jeton du compte de service 1Password (élément de l'app), nil s'il n'y en a pas, s'il est
    /// illisible sans invite ou s'il n'a pas la forme `ops_…`. Lu par `security` seulement. La
    /// valeur n'est jamais journalisée.
    func readServiceAccountToken() -> ServiceAccountToken? {
        let service = OnePassword.serviceAccountKeychainService
        let account = OnePassword.serviceAccountKeychainAccount
        guard newestService(services: [service], account: account) != nil,
              case .found(let data) = readData(service: service, account: account, gesture: false) else { return nil }
        return String(data: data, encoding: .utf8).flatMap(ServiceAccountToken.init)
    }

    /// Vrai si un jeton de compte de service est rangé (attributs seulement, sans invite).
    func hasServiceAccountToken() -> Bool {
        newestService(services: [OnePassword.serviceAccountKeychainService],
                      account: OnePassword.serviceAccountKeychainAccount) != nil
    }

    /// Vrai si un jeton d'un an est rangé pour cet e-mail (attributs seulement, sans invite).
    func hasYearToken(email: String) -> Bool {
        newestService(services: [YearToken.keychainService], account: email) != nil
    }

    /// Vrai si une entrée trousseau existe pour ce dossier importé, ou un `.credentials.json`.
    func hasCredentials(configDir: String) -> Bool {
        if newestService(services: KeychainNaming.candidateServices(forConfigDir: configDir, home: home)) != nil { return true }
        return FileManager.default.fileExists(atPath: credentialsFile(configDir).path)
    }

    /// `allowUI` : geste explicite de l'utilisateur, seul cas où l'invite système peut s'ouvrir,
    /// et seulement si `security` a échoué.
    func read(account: AccountConfig, allowUI: Bool) -> Result<OAuthCredentials, AccountError> {
        if let service = newestService(services: account.keychainServices(home: home))?.service {
            switch readData(service: service, account: user, gesture: allowUI) {
            case .found(let data): return decode(data)
            case .absent: break
            case .failed(let error): return .failure(error)
            }
        }
        if let data = try? Data(contentsOf: credentialsFile(account.dir)) {
            return decode(data)
        }
        return .failure(.credentialsNotFound)
    }

    // MARK: - Donnée

    private enum DataRead {
        case found(Data)
        case absent
        case failed(AccountError)
    }

    /// SEULE lecture de donnée : `security` d'abord ; s'il échoue, Security.framework sur geste
    /// explicite seulement. Hors geste, le framework n'est jamais appelé : l'échec remonte en
    /// `keychainInteractionRequired` (« Autoriser l'accès »).
    private func readData(service: String, account: String, gesture: Bool) -> DataRead {
        let failure: KeychainFailure
        switch SecurityTool.read(service: service, account: account, gesture: gesture) {
        case .success(let data): return .found(data)
        case .failure(let value): failure = value
        }
        switch KeychainPolicy.afterToolFailure(failure.status, gesture: gesture) {
        case .notFound:
            return .absent
        case .requireGesture:
            return .failed(.keychainInteractionRequired)
        case .frameworkWithPrompt:
            switch readWithFramework(service: service, account: account) {
            case .success(let data): return .found(data)
            case .failure(.credentialsNotFound): return .absent
            case .failure(let error): return .failed(error)
            }
        }
    }

    // MARK: - Interne

    private func credentialsFile(_ configDir: String) -> URL {
        URL(fileURLWithPath: KeychainNaming.normalize(configDir, home: home)).appendingPathComponent(".credentials.json")
    }

    private func decode(_ data: Data) -> Result<OAuthCredentials, AccountError> {
        do {
            return .success(try OAuthCredentialsDecoder.decode(data))
        } catch let error as CredentialsDecodingError {
            // Jeton vide : login mort, « reconnexion requise » avec le bouton.
            return .failure(error.accountError)
        } catch {
            return .failure(.credentialsInvalid("format inconnu"))
        }
    }

    /// Parmi les services candidats, celui dont l'entrée a été modifiée le plus récemment.
    private func newestService(services: [String], account: String? = nil) -> (service: String, date: Date)? {
        var best: (service: String, date: Date)?
        for service in services {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account ?? user,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecReturnAttributes as String: true,
            ]
            let (status, result) = KeychainAccess.copyMatching(query, service: service, operation: .attributes,
                                                                gesture: false)
            guard status == errSecSuccess, let attributes = result as? [String: Any] else { continue }
            let date = (attributes[kSecAttrModificationDate as String] as? Date) ?? .distantPast
            if best == nil || date > best!.date { best = (service, date) }
        }
        return best
    }

    /// Repli sur geste explicite seulement : Security.framework, invite système permise.
    private func readWithFramework(service: String, account: String) -> Result<Data, AccountError> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        let (status, result) = KeychainAccess.copyMatching(query, service: service, operation: .data, gesture: true)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { return .failure(.credentialsInvalid("entrée vide")) }
            return .success(data)
        case errSecItemNotFound:
            return .failure(.credentialsNotFound)
        case errSecInteractionNotAllowed, errSecInteractionRequired:
            return .failure(.keychainInteractionRequired)
        case errSecAuthFailed, errSecUserCanceled, errSecNoAccessForItem:
            return .failure(.keychainDenied)
        default:
            let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            return .failure(.credentialsInvalid("trousseau : \(message)"))
        }
    }
}
#endif
