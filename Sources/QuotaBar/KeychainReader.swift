#if os(macOS)
import Foundation
import QuotaCore
import Security

/// Lecture SEULE des identifiants que Claude Code range pour un compte.
///
/// Claude Code écrit son entrée avec `/usr/bin/security` : l'outil figure donc dans l'ACL de
/// l'entrée, et la relire avec `security find-generic-password -w` ne déclenche aucune invite,
/// même après une reconstruction de l'app ou une réécriture de l'entrée par Claude Code.
/// La sortie de `security` contient le jeton : elle n'est jamais journalisée ni affichée.
/// Repli : `<dir>/.credentials.json`, puis, sur geste explicite seulement, Security.framework
/// avec l'invite système. L'app n'écrit jamais dans le trousseau.
actor KeychainReader {
    private let home: String
    private let user: String

    static let securityTool = "/usr/bin/security"
    static let toolTimeout: TimeInterval = 5

    init(home: String = NSHomeDirectory(), user: String = NSUserName()) {
        self.home = home
        self.user = user
    }

    /// Date de modification de l'entrée la plus récente du compte, nil si aucune.
    /// Les attributs se lisent sans invite : seule la donnée est protégée par l'ACL.
    func entryModificationDate(for account: AccountConfig) -> Date? {
        newestService(services: account.keychainServices(home: home))?.date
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
            switch readWithTool(service: service) {
            case .success(let data):
                return decode(data)
            case .failure(.credentialsNotFound):
                break
            case .failure:
                // `security` en échec (délai, code inattendu) : repli Security.framework,
                // silencieux sauf geste explicite.
                switch readWithFramework(service: service, allowUI: allowUI) {
                case .success(let data): return decode(data)
                case .failure(.credentialsNotFound): break
                case .failure(let error): return .failure(error)
                }
            }
        }
        if let data = try? Data(contentsOf: credentialsFile(account.dir)) {
            return decode(data)
        }
        return .failure(.credentialsNotFound)
    }

    // MARK: - /usr/bin/security

    /// `security find-generic-password -a <user> -s <service> -w`, 5 s au plus.
    private func readWithTool(service: String) -> Result<Data, AccountError> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.securityTool)
        process.arguments = ["find-generic-password", "-a", user, "-s", service, "-w"]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            return .failure(.credentialsInvalid("security introuvable"))
        }
        // Lecture concurrente de la sortie : un tube plein bloquerait `security`.
        var output = Data()
        let reader = DispatchQueue(label: "quotabar.security.read")
        let readDone = DispatchSemaphore(value: 0)
        reader.async {
            output = stdout.fileHandleForReading.readDataToEndOfFile()
            readDone.signal()
        }
        if done.wait(timeout: .now() + Self.toolTimeout) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 1)
            _ = readDone.wait(timeout: .now() + 1)
            return .failure(.credentialsInvalid("security : délai dépassé"))
        }
        _ = readDone.wait(timeout: .now() + 1)

        switch process.terminationStatus {
        case 0:
            // `-w` ajoute un saut de ligne final.
            var data = output
            while let last = data.last, last == 0x0A || last == 0x0D { data.removeLast() }
            return data.isEmpty ? .failure(.credentialsInvalid("entrée vide")) : .success(data)
        case 44:
            // errSecItemNotFound, renvoyé par `security` comme code de sortie 44.
            return .failure(.credentialsNotFound)
        default:
            return .failure(.credentialsInvalid("security : code \(process.terminationStatus)"))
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
            return .failure(.credentialsInvalid(error.description))
        } catch {
            return .failure(.credentialsInvalid("format inconnu"))
        }
    }

    /// Parmi les services candidats, celui dont l'entrée a été modifiée le plus récemment.
    private func newestService(services: [String]) -> (service: String, date: Date)? {
        var best: (service: String, date: Date)?
        for service in services {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: user,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecReturnAttributes as String: true,
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let attributes = result as? [String: Any] else { continue }
            let date = (attributes[kSecAttrModificationDate as String] as? Date) ?? .distantPast
            if best == nil || date > best!.date { best = (service, date) }
        }
        return best
    }

    /// Repli quand `security` échoue : Security.framework, sans invite sauf geste explicite.
    private func readWithFramework(service: String, allowUI: Bool) -> Result<Data, AccountError> {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: user,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        if !allowUI {
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        }

        var result: CFTypeRef?
        let status = withInteraction(allowed: allowUI) {
            SecItemCopyMatching(query as CFDictionary, &result)
        }
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { return .failure(.credentialsInvalid("entrée vide")) }
            return .success(data)
        case errSecItemNotFound:
            return .failure(.credentialsNotFound)
        case errSecInteractionNotAllowed, errSecInteractionRequired:
            return .failure(.keychainInteractionRequired)
        case errSecAuthFailed where !allowUI:
            return .failure(.keychainInteractionRequired)
        case errSecAuthFailed, errSecUserCanceled, errSecNoAccessForItem:
            return .failure(.keychainDenied)
        default:
            let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            return .failure(.credentialsInvalid("trousseau : \(message)"))
        }
    }

    /// `kSecUseAuthenticationUI` ne couvre pas forcément l'invite d'ACL du trousseau fichier :
    /// la bascule historique, dépréciée, est ajoutée par sécurité.
    private func withInteraction(allowed: Bool, _ body: () -> OSStatus) -> OSStatus {
        guard !allowed else { return body() }
        var previous: DarwinBoolean = true
        SecKeychainGetUserInteractionAllowed(&previous)
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return body()
    }
}
#endif
