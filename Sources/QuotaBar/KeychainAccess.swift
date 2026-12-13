#if os(macOS)
import Foundation
import QuotaCore
import Security

/// SEUL point d'entrée de l'app vers Security.framework pour les éléments génériques : lectures
/// d'attributs, lectures de donnée, suppressions et ajouts passent tous ici.
///
/// Hors geste explicite, chaque appel porte `kSecUseAuthenticationUIFail` ET tourne avec
/// `SecKeychainSetUserInteractionAllowed(false)`. Cette bascule est globale au processus et non
/// réentrante : un verrou sérialise tous les appels, si bien qu'aucun appel silencieux ne peut
/// tourner pendant qu'un autre fil a remis l'interaction à vrai (et inversement). Le verrou est
/// tenu pendant une invite ouverte par un geste : les lectures de fond attendent sa fin.
enum KeychainAccess {
    private static let lock = NSLock()

    /// `SecItemCopyMatching`. `service` sert au journal seulement.
    static func copyMatching(_ query: [String: Any], service: String, operation: KeychainOperation,
                             gesture: Bool) -> (status: OSStatus, result: CFTypeRef?) {
        var result: CFTypeRef?
        let status = perform(prepare(query, gesture: gesture), gesture: gesture) { query in
            SecItemCopyMatching(query as CFDictionary, &result)
        }
        record(service: service, operation: operation, status: status, gesture: gesture)
        return (status, result)
    }

    static func delete(_ query: [String: Any], service: String, gesture: Bool) -> OSStatus {
        let status = perform(prepare(query, gesture: gesture), gesture: gesture) { query in
            SecItemDelete(query as CFDictionary)
        }
        record(service: service, operation: .delete, status: status, gesture: gesture)
        return status
    }

    static func add(_ attributes: [String: Any], service: String, gesture: Bool) -> OSStatus {
        // `kSecUseAuthenticationUI` n'est pas un attribut d'ajout : seule la bascule s'applique.
        let status = perform(attributes, gesture: gesture) { attributes in
            SecItemAdd(attributes as CFDictionary, nil)
        }
        record(service: service, operation: .add, status: status, gesture: gesture)
        return status
    }

    private static func prepare(_ query: [String: Any], gesture: Bool) -> [String: Any] {
        guard !KeychainPolicy.allowsPrompt(gesture: gesture) else { return query }
        var query = query
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        return query
    }

    private static func perform(_ query: [String: Any], gesture: Bool,
                                _ body: ([String: Any]) -> OSStatus) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        // Valeur fixée à chaque appel puis remise à vrai (défaut du système) : personne d'autre
        // dans l'app ne la touche, le verrou garantit qu'elle vaut ce que l'appel en cours a fixé.
        SecKeychainSetUserInteractionAllowed(KeychainPolicy.allowsPrompt(gesture: gesture))
        defer { SecKeychainSetUserInteractionAllowed(true) }
        return body(query)
    }

    private static func record(service: String, operation: KeychainOperation, status: OSStatus, gesture: Bool) {
        KeychainLog.record(service: service, path: .framework, operation: operation,
                           status: .osStatus(status), gesture: gesture)
    }
}

/// `/usr/bin/security`, qui figure dans l'ACL des entrées écrites par Claude Code et des éléments
/// de l'app : il les lit sans invite, et sans jamais nommer QuotaBar. Sa sortie contient le
/// jeton : elle n'est jamais journalisée ni affichée.
enum SecurityTool {
    static let path = "/usr/bin/security"
    static let timeout: TimeInterval = 5

    /// `security find-generic-password -a <compte> -s <service> -w`, 5 s au plus.
    static func read(service: String, account: String, gesture: Bool) -> Result<Data, KeychainFailure> {
        let run = execute(["find-generic-password", "-a", account, "-s", service, "-w"], captureOutput: true)
        let outcome: Result<Data, KeychainFailure>
        switch run {
        case .success(var data):
            // `-w` ajoute un saut de ligne final.
            while let last = data.last, last == 0x0A || last == 0x0D { data.removeLast() }
            outcome = data.isEmpty ? .failure(KeychainFailure(.emptyOutput)) : .success(data)
        case .failure(let failure):
            outcome = .failure(failure)
        }
        if case .failure(let failure) = outcome {
            KeychainLog.record(service: service, path: .tool, operation: .data, status: failure.status, gesture: gesture)
        }
        return outcome
    }

    private static func execute(_ arguments: [String], captureOutput: Bool) -> Result<Data, KeychainFailure> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = captureOutput ? stdout : FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            return .failure(KeychainFailure(.launchFailed))
        }
        // Lecture concurrente de la sortie : un tube plein bloquerait `security`.
        let output = OutputBox()
        let readDone = DispatchSemaphore(value: 0)
        if captureOutput {
            DispatchQueue(label: "quotabar.security.read").async {
                output.data = stdout.fileHandleForReading.readDataToEndOfFile()
                readDone.signal()
            }
        } else {
            readDone.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 1)
            _ = readDone.wait(timeout: .now() + 1)
            return .failure(KeychainFailure(.timedOut))
        }
        _ = readDone.wait(timeout: .now() + 1)
        let code = process.terminationStatus
        return code == 0 ? .success(output.data) : .failure(KeychainFailure(.exit(code)))
    }

    private final class OutputBox: @unchecked Sendable {
        var data = Data()
    }
}

/// Échec d'un accès au trousseau, sans valeur.
struct KeychainFailure: Error, Equatable {
    let status: KeychainStatus
    init(_ status: KeychainStatus) { self.status = status }
}

/// `~/Library/Logs/QuotaBar/keychain.log` : une ligne par échec de `security` et par accès
/// framework (voir `KeychainPolicy.shouldLog`). Toujours actif, sans secret, 256 Ko au plus
/// (puis `keychain.log.1`).
enum KeychainLog {
    private static let lock = NSLock()

    static var url: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Logs/QuotaBar", isDirectory: true)
            .appendingPathComponent("keychain.log")
    }

    static func record(service: String, path: KeychainPath, operation: KeychainOperation,
                       status: KeychainStatus, gesture: Bool) {
        guard KeychainPolicy.shouldLog(path: path, operation: operation, status: status) else { return }
        append(KeychainLogEntry(at: Date(), service: service, path: path, operation: operation,
                                status: status, gesture: gesture))
    }

    static func append(_ entry: KeychainLogEntry) {
        let data = Data(entry.line.utf8)
        let url = url
        let fm = FileManager.default
        lock.lock()
        defer { lock.unlock() }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        if KeychainLogRotation.shouldRotate(existingSize: size, incoming: data.count) {
            let previous = url.appendingPathExtension("1")
            try? fm.removeItem(at: previous)
            try? fm.moveItem(at: url, to: previous)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        }
    }
}
#endif
