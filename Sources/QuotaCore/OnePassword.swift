import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Jetons d'un an lus dans 1Password par la CLI `op`, SEULE source de secrets de l'app.
///
/// `op` s'authentifie par l'intégration de l'app 1Password (déverrouillage par Touch ID) : aucun
/// compte de service, aucun jeton dans l'environnement. Les appels sont regroupés pour qu'une
/// seule autorisation suffise :
/// - lecture complète : `op item list --format json` (tous les coffres), puis UN `op item get -
///   --reveal --format json` qui reçoit sur son entrée standard la liste des éléments retenus ;
/// - relecture d'un compte : `op item get` de son seul élément déjà connu, sans liste.
///
/// Un élément est retenu s'il porte le tag `quotabar` ou s'il est de catégorie API Credential.
/// Son e-mail est lu par l'id du champ (libellé `email`, puis id `username`, puis type e-mail),
/// son jeton dans le champ `credential`. Les sorties d'`op` ne sont lues qu'en mémoire, jamais
/// écrites ni journalisées ; l'erreur standard ne sert qu'à classer un échec.
public enum OnePassword {
    public static let tag = "quotabar"
    public static let emailField = "email"
    /// Id (indépendant de la langue) du champ « Nom d'utilisateur » d'un élément standard.
    public static let usernameFieldID = "username"
    public static let emailFieldType = "email"
    public static let credentialField = "credential"
    public static let apiCredentialCategory = "API_CREDENTIAL"
    /// Délai par appel, SIGTERM au-delà : il couvre l'attente du Touch ID.
    public static let timeout: TimeInterval = 120
    /// Emplacements habituels d'`op`, essayés avant le PATH du shell de login.
    public static let candidatePaths = ["/opt/homebrew/bin/op", "/usr/local/bin/op"]
    /// Préfixe d'un jeton `claude setup-token`.
    public static let yearTokenPrefix = "sk-ant-oat"

    /// Chemin d'`op` : emplacements habituels, puis chaque dossier du PATH du shell de login.
    public static func locate(loginPath: String?, isExecutable: (String) -> Bool) -> String? {
        var seen = Set<String>()
        var candidates = candidatePaths
        for dir in (loginPath ?? "").split(separator: ":") where dir.hasPrefix("/") {
            candidates.append((String(dir) as NSString).appendingPathComponent("op"))
        }
        for path in candidates where seen.insert(path).inserted {
            if isExecutable(path) { return path }
        }
        return nil
    }

    /// Variables retirées de l'environnement d'`op` : rien ne doit le détourner de l'intégration
    /// de l'app 1Password (compte de service, Connect, session manuelle, biométrie désactivée).
    public static let strippedVariables: Set<String> = [
        "OP_SERVICE_ACCOUNT_TOKEN", "OP_CONNECT_HOST", "OP_CONNECT_TOKEN", "OP_BIOMETRIC_UNLOCK_ENABLED",
    ]

    /// Environnement d'`op` : celui de l'app, sans les variables ci-dessus, ni `OP_SESSION` ni
    /// `OP_SESSION_*` (jetons de connexion manuelle).
    /// `OP_ACCOUNT` est gardé : il choisit le compte 1Password quand il y en a plusieurs.
    public static func environment(base: [String: String], path: String?) -> [String: String] {
        var environment = base.filter { key, _ in !key.hasPrefix("OP_SESSION") && !strippedVariables.contains(key) }
        if let path { environment["PATH"] = path }
        return environment
    }

    public static let itemListArguments = ["item", "list", "--format", "json"]
    /// Les éléments à lire arrivent sur l'entrée standard (`-`) : un seul appel pour tous.
    public static let itemGetArguments = ["item", "get", "-", "--reveal", "--format", "json"]

    /// Entrée de `op item get -` : liste JSON `[{"id": …}]` des éléments à lire. Un identifiant
    /// inattendu est écarté plutôt que transmis.
    public static func itemGetInput(_ items: [OnePasswordItem]) -> Data {
        let objects = items.filter { isValidID($0.id) }.map { ["id": $0.id] }
        return (try? JSONSerialization.data(withJSONObject: objects, options: [.sortedKeys])) ?? Data("[]".utf8)
    }

    /// Identifiant `op` : lettres et chiffres ASCII seulement, 64 caractères au plus.
    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
    }

    /// Vrai pour un jeton `claude setup-token` (et rien d'autre, ni clé d'API ni texte libre).
    public static func isYearToken(_ value: String) -> Bool {
        value.hasPrefix(yearTokenPrefix) && value.count > yearTokenPrefix.count
    }
}

/// Nettoyage d'un jeton lu : espaces et sauts de ligne retirés ; nil s'il reste vide.
public enum YearToken {
    public static func sanitize(_ raw: String) -> String? {
        let cleaned = String(raw.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        return cleaned.isEmpty ? nil : cleaned
    }
}

/// Élément 1Password repéré par `op item list` : identifiants seulement, jamais de secret.
public struct OnePasswordItem: Sendable, Equatable {
    public var id: String
    public var vaultID: String
    public var updatedAt: Date?
    /// Porte le tag `quotabar` : retenu sans condition sur sa catégorie.
    public var tagged: Bool

    public init(id: String, vaultID: String, updatedAt: Date? = nil, tagged: Bool = true) {
        self.id = id
        self.vaultID = vaultID
        self.updatedAt = updatedAt
        self.tagged = tagged
    }

    /// Du plus récemment modifié au plus ancien ; à date égale ou absente, par id.
    public static func newestFirst(_ lhs: OnePasswordItem, _ rhs: OnePasswordItem) -> Bool {
        switch (lhs.updatedAt, rhs.updatedAt) {
        case let (l?, r?) where l != r: return l > r
        case (_?, nil): return true
        case (nil, _?): return false
        default: return lhs.id < rhs.id
        }
    }
}

/// Jeton d'un an gardé en mémoire : jamais rendu par `description`.
public struct YearTokenSecret: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String

    public init?(_ raw: String) {
        guard let cleaned = YearToken.sanitize(raw), OnePassword.isYearToken(cleaned) else { return nil }
        value = cleaned
    }

    public var description: String { "<jeton masqué>" }
    public var debugDescription: String { description }
}

/// Lecture des sorties JSON d'`op`.
public enum OnePasswordParser {
    /// Valeurs JSON d'une sortie : un objet, une liste, ou plusieurs objets à la suite (forme de
    /// `op item get -` quand il lit plusieurs éléments).
    public static func objects(_ data: Data) -> [[String: Any]] {
        if let json = try? JSONSerialization.jsonObject(with: data) {
            if let object = json as? [String: Any] { return [object] }
            if let array = json as? [Any] { return array.compactMap { $0 as? [String: Any] } }
            return []
        }
        return topLevelChunks(data).chunks.compactMap { chunk in
            (try? JSONSerialization.jsonObject(with: chunk)) as? [String: Any]
        }
    }

    /// Comme `objects`, mais nil pour une sortie non vide dont rien n'a pu être lu : une sortie
    /// illisible ne doit jamais passer pour « aucun élément ».
    public static func readableObjects(_ data: Data) -> [[String: Any]]? {
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return [] }
        if let json = try? JSONSerialization.jsonObject(with: data) {
            if let object = json as? [String: Any] { return [object] }
            if let array = json as? [Any] {
                let objects = array.compactMap { $0 as? [String: Any] }
                return objects.count == array.count ? objects : nil
            }
            return nil
        }
        let (chunks, stray) = topLevelChunks(data)
        guard !stray else { return nil }
        let objects = chunks.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        return !objects.isEmpty && objects.count == chunks.count ? objects : nil
    }

    /// Découpe une suite d'objets JSON `{…}{…}` en morceaux, chaînes et échappements compris.
    /// `stray` : du texte hors de tout objet, ou un objet jamais refermé.
    static func topLevelChunks(_ data: Data) -> (chunks: [Data], stray: Bool) {
        let bytes = [UInt8](data)
        var chunks: [Data] = []
        var depth = 0
        var start: Int?
        var inString = false
        var escaped = false
        var stray = false
        let blanks: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        for (index, byte) in bytes.enumerated() {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                if depth == 0 { stray = true }
                inString = true
            case UInt8(ascii: "{"):
                if depth == 0 { start = index }
                depth += 1
            case UInt8(ascii: "}"):
                guard depth > 0 else {
                    stray = true
                    continue
                }
                depth -= 1
                if depth == 0, let begin = start {
                    chunks.append(Data(bytes[begin...index]))
                    start = nil
                }
            default:
                if depth == 0, !blanks.contains(byte) { stray = true }
            }
        }
        return (chunks, stray || depth != 0)
    }

    /// Élément décrit par un objet d'`op item list` ou d'`op item get` : retenu s'il porte le
    /// tag `quotabar` ou s'il est de catégorie API Credential ; nil sinon.
    public static func item(_ object: [String: Any]) -> OnePasswordItem? {
        guard let id = object["id"] as? String else { return nil }
        let vaultID = (object["vault"] as? [String: Any])?["id"] as? String ?? ""
        let tags = (object["tags"] as? [String] ?? []).map { $0.lowercased() }
        let tagged = tags.contains(OnePassword.tag)
        let category = (object["category"] as? String)?.uppercased()
        guard tagged || category == OnePassword.apiCredentialCategory else { return nil }
        let updated = (object["updated_at"] as? String).flatMap(RFC3339.parse)
        return OnePasswordItem(id: id, vaultID: vaultID, updatedAt: updated, tagged: tagged)
    }

    /// `op item list --format json` : éléments retenus. nil si la sortie n'est pas une liste JSON.
    public static func items(_ data: Data) -> [OnePasswordItem]? {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        return array.compactMap { ($0 as? [String: Any]).flatMap(item) }
    }

    private static func fields(_ object: [String: Any]) -> [[String: Any]] {
        ((object["fields"] as? [Any]) ?? [object]).compactMap { $0 as? [String: Any] }
    }

    /// E-mail d'un élément complet (`fields`). Les champs sont reconnus par leur `id`, qui ne
    /// dépend pas de la langue de l'app 1Password ; un élément créé en français garde `username`
    /// sous le libellé « Nom d'utilisateur ». Ordre : libellé `email` (sans casse), puis id
    /// `username`, puis type `EMAIL`, à condition que la valeur ressemble à un e-mail.
    public static func email(_ object: [String: Any]) -> String? {
        let rules: [([String: Any]) -> Bool] = [
            { normalized($0["label"]) == OnePassword.emailField },
            { normalized($0["id"]) == OnePassword.usernameFieldID },
            { normalized($0["type"]) == OnePassword.emailFieldType },
        ]
        let all = fields(object)
        for rule in rules {
            for field in all where rule(field) {
                guard let value = field["value"] as? String else { continue }
                let email = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if EmailIdentity.isPlausible(email) { return email }
            }
        }
        return nil
    }

    /// Jeton d'un an du champ `credential` (id, sinon libellé), nil s'il manque ou n'en est pas un.
    public static func credential(_ object: [String: Any]) -> YearTokenSecret? {
        let all = fields(object)
        let field = all.first { normalized($0["id"]) == OnePassword.credentialField }
            ?? all.first { normalized($0["label"]) == OnePassword.credentialField }
        return (field?["value"] as? String).flatMap(YearTokenSecret.init)
    }

    private static func normalized(_ value: Any?) -> String? {
        (value as? String)?.trimmingCharacters(in: .whitespaces).lowercased()
    }
}

// MARK: - Exécution de commandes

/// Issue d'une commande : sorties gardées en mémoire seulement.
public enum CommandOutcome: Sendable, Equatable {
    case exited(status: Int32, stdout: Data, stderr: Data)
    /// Délai dépassé : SIGTERM envoyé.
    case timedOut
    case launchFailed
    case cancelled
}

/// Port d'exécution : `ProcessCommandRunner` en production, un double dans les tests.
public protocol CommandRunner: Sendable {
    func run(executable: String, arguments: [String], input: Data?, environment: [String: String]?,
             timeout: TimeInterval) async -> CommandOutcome
}

/// Exécution par `Process`, hors du thread principal. Entrée : `input` (puis fermée) ou
/// `/dev/null` ; sorties lues en mémoire. Au-delà du délai ou à l'annulation de la tâche : SIGTERM.
public struct ProcessCommandRunner: CommandRunner {
    /// Grâce après SIGTERM avant de cesser d'attendre.
    public var grace: TimeInterval

    public init(grace: TimeInterval = 5) {
        self.grace = grace
    }

    public func run(executable: String, arguments: [String], input: Data?, environment: [String: String]?,
                    timeout: TimeInterval) async -> CommandOutcome {
        let box = RunningProcess()
        let grace = grace
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CommandOutcome, Never>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: box.runBlocking(executable: executable, arguments: arguments, input: input,
                                                                   environment: environment, timeout: timeout, grace: grace))
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}

/// Processus en cours, partagé avec le gestionnaire d'annulation.
private final class RunningProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        let process = self.process
        lock.unlock()
        if let process, process.isRunning { process.terminate() }
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// SIGPIPE neutralisé pour une écriture dans un tube : par descripteur sous macOS, pour le
    /// processus ailleurs (Linux n'a pas d'option par descripteur pour un tube).
    static func suppressBrokenPipeSignal(_ descriptor: Int32) {
        #if canImport(Darwin)
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        #else
        _ = signal(SIGPIPE, SIG_IGN)
        #endif
    }

    func runBlocking(executable: String, arguments: [String], input: Data?, environment: [String: String]?,
                     timeout: TimeInterval, grace: TimeInterval) -> CommandOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let stdin = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        lock.lock()
        if cancelled {
            lock.unlock()
            return .cancelled
        }
        do {
            try process.run()
        } catch {
            lock.unlock()
            return .launchFailed
        }
        self.process = process
        lock.unlock()

        // Lecture continue des deux sorties, écriture de l'entrée à part : un tampon de tube
        // plein bloquerait le processus.
        let output = OutputCollector()
        let errors = OutputCollector()
        let readDone = DispatchGroup()
        for (pipe, collector) in [(stdout, output), (stderr, errors)] {
            readDone.enter()
            DispatchQueue.global(qos: .utility).async {
                collector.set(pipe.fileHandleForReading.readDataToEndOfFile())
                readDone.leave()
            }
        }
        if let input {
            let handle = stdin.fileHandleForWriting
            // Un processus qui a déjà fermé son entrée ferait recevoir SIGPIPE à l'app, qui en
            // mourrait : l'écriture doit échouer en EPIPE et l'issue de la commande remonter.
            Self.suppressBrokenPipeSignal(handle.fileDescriptor)
            DispatchQueue.global(qos: .utility).async {
                try? handle.write(contentsOf: input)
                try? handle.close()
            }
        }

        // Attente par tranches : une annulation n'attend pas la fin du délai.
        let deadline = Date().addingTimeInterval(timeout)
        var finished = false
        while !finished, !isCancelled, Date() < deadline {
            finished = exited.wait(timeout: .now() + min(0.1, max(0, deadline.timeIntervalSinceNow))) == .success
        }
        if !finished || isCancelled {
            if process.isRunning { process.terminate() }
            if !finished { _ = exited.wait(timeout: .now() + grace) }
            return isCancelled ? .cancelled : .timedOut
        }
        guard readDone.wait(timeout: .now() + grace) == .success else { return .timedOut }
        return .exited(status: process.terminationStatus, stdout: output.get(), stderr: errors.get())
    }
}

private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.lock()
        data = value
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

// MARK: - Échecs

/// Pourquoi 1Password n'a rien donné : affiché tel quel dans le panneau, avec « Réessayer ».
public enum OnePasswordUnavailable: Error, Sendable, Equatable {
    /// `op` introuvable.
    case notInstalled
    /// Intégration de l'app 1Password désactivée, app absente ou aucun compte connecté.
    case integrationOff
    /// Autorisation refusée ou fenêtre de déverrouillage fermée.
    case denied
    /// `op` a répondu en échec pour une autre raison (réseau, sortie illisible…).
    case failed
    /// Aucune réponse dans le délai : SIGTERM envoyé.
    case timedOut
    case cancelled

    /// Classe un échec d'`op` d'après son erreur standard, qui n'est jamais gardée ni affichée.
    public static func classify(stderr: Data) -> OnePasswordUnavailable {
        let text = String(decoding: stderr, as: UTF8.self).lowercased()
        let denied = ["dismissed", "denied", "cancelled", "canceled", "not authorized"]
        if denied.contains(where: text.contains) { return .denied }
        let off = ["app integration", "desktop app", "not currently signed in", "no account", "not signed in",
                   "sign in", "signin", "connect to 1password"]
        if off.contains(where: text.contains) { return .integrationOff }
        return .failed
    }

    /// Phrase du panneau.
    public var message: String {
        switch self {
        case .notInstalled:
            return "op introuvable : installez la CLI 1Password (/opt/homebrew/bin, /usr/local/bin ou PATH du shell)."
        case .integrationOff:
            return "1Password n'autorise pas op : activez « Intégrer avec la CLI 1Password » dans 1Password > Réglages > Développeur."
        case .denied: return "Autorisation 1Password refusée ou fermée."
        case .failed: return "op a échoué (réseau ou réponse illisible)."
        case .timedOut: return "1Password n'a pas répondu en \(Int(OnePassword.timeout)) s."
        case .cancelled: return "Lecture 1Password annulée."
        }
    }
}

// MARK: - Lecture

/// Ce que 1Password a donné pour un e-mail.
public enum OnePasswordEntry: Sendable, Equatable {
    case found(YearTokenSecret)
    /// Aucun élément dont l'e-mail est celui-ci.
    case notFound
    /// Un élément au tag `quotabar` correspond, mais son `credential` n'est pas un jeton
    /// `claude setup-token`.
    case invalid
}

/// Résultat d'une lecture : jeton par e-mail normalisé (élément le plus récent), e-mails dont
/// l'élément au tag `quotabar` n'a pas de jeton valable, et l'élément retenu pour chaque e-mail
/// (identifiants seulement), pour relire un compte sans tout relister.
public struct OnePasswordScan: Sendable, Equatable {
    public var tokens: [String: YearTokenSecret]
    public var invalid: Set<String>
    public var items: [String: OnePasswordItem]

    public init(tokens: [String: YearTokenSecret] = [:], invalid: Set<String> = [],
                items: [String: OnePasswordItem] = [:]) {
        self.tokens = tokens
        self.invalid = invalid
        self.items = items
    }

    public func entry(for email: String) -> OnePasswordEntry {
        let key = EmailIdentity.normalize(email)
        if let secret = tokens[key] { return .found(secret) }
        return invalid.contains(key) ? .invalid : .notFound
    }

    /// Construit le résultat à partir des objets complets d'`op item get` : du plus récent au plus
    /// ancien, le premier jeton valable par e-mail l'emporte.
    public static func make(objects: [[String: Any]]) -> OnePasswordScan {
        var entries: [(item: OnePasswordItem, object: [String: Any])] = []
        for object in objects {
            if let item = OnePasswordParser.item(object) { entries.append((item, object)) }
        }
        entries.sort { OnePasswordItem.newestFirst($0.item, $1.item) }
        var scan = OnePasswordScan()
        for (item, object) in entries {
            guard let found = OnePasswordParser.email(object) else { continue }
            let email = EmailIdentity.normalize(found)
            guard scan.tokens[email] == nil else { continue }
            if let secret = OnePasswordParser.credential(object) {
                scan.tokens[email] = secret
                scan.invalid.remove(email)
                scan.items[email] = item
            } else if item.tagged {
                // Sans tag, un élément API Credential sans jeton d'un an est simplement ignoré.
                scan.invalid.insert(email)
                if scan.items[email] == nil { scan.items[email] = item }
            }
        }
        return scan
    }
}

/// Appels `op` regroupés. Aucun appel quand il n'y a rien à lire.
public struct OnePasswordReader<Runner: CommandRunner>: Sendable {
    public let runner: Runner
    public let executable: String
    public let environment: [String: String]?
    public let timeout: TimeInterval

    public init(runner: Runner, executable: String, environment: [String: String]? = nil,
                timeout: TimeInterval = OnePassword.timeout) {
        self.runner = runner
        self.executable = executable
        self.environment = environment
        self.timeout = timeout
    }

    /// Lecture complète : `op item list`, puis un seul `op item get -` pour les éléments retenus.
    /// Deux appels au plus.
    public func readAll() async -> Result<OnePasswordScan, OnePasswordUnavailable> {
        let listed: [OnePasswordItem]
        switch await run(OnePassword.itemListArguments, input: nil) {
        case .success(let data):
            guard let items = OnePasswordParser.items(data) else { return .failure(.failed) }
            listed = items
        case .failure(let reason):
            return .failure(reason)
        }
        return await read(items: listed)
    }

    /// Lecture de ces éléments seulement, en un appel (relecture d'un compte).
    public func read(items: [OnePasswordItem]) async -> Result<OnePasswordScan, OnePasswordUnavailable> {
        let wanted = items.filter { OnePassword.isValidID($0.id) }
        guard !wanted.isEmpty else { return .success(OnePasswordScan()) }
        switch await run(OnePassword.itemGetArguments, input: OnePassword.itemGetInput(wanted)) {
        case .success(let data):
            // Sortie illisible : échec, jamais un résultat vide qui effacerait les jetons en mémoire.
            guard let objects = OnePasswordParser.readableObjects(data) else { return .failure(.failed) }
            return .success(OnePasswordScan.make(objects: objects))
        case .failure(let reason): return .failure(reason)
        }
    }

    private func run(_ arguments: [String], input: Data?) async -> Result<Data, OnePasswordUnavailable> {
        if Task.isCancelled { return .failure(.cancelled) }
        switch await runner.run(executable: executable, arguments: arguments, input: input,
                                environment: environment, timeout: timeout) {
        case .exited(0, let data, _): return .success(data)
        case .exited(_, _, let stderr): return .failure(OnePasswordUnavailable.classify(stderr: stderr))
        case .timedOut: return .failure(.timedOut)
        case .launchFailed: return .failure(.notInstalled)
        case .cancelled: return .failure(.cancelled)
        }
    }
}
