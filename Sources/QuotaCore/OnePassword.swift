import Foundation

/// Import du jeton d'un an depuis 1Password (CLI `op`), par un COMPTE DE SERVICE.
///
/// `op` reçoit le jeton du compte de service (`ops_…`) dans `OP_SERVICE_ACCOUNT_TOKEN`, dans son
/// environnement seulement (jamais en argument, jamais journalisé), sans intégration de l'app
/// 1Password : ni biométrie ni expiration d'autorisation. Aucun chemin en dur : l'app découvre les
/// coffres visibles (`op vault list`), liste les éléments de chacun (`op item list --vault <id>`),
/// garde ceux qui portent le tag `quotabar` ou sont de catégorie API Credential, lit leur e-mail
/// (`op item get --format json`, champ repéré par son id : libellé `email`, puis `username`, puis type
/// e-mail ; la valeur du jeton n'est jamais extraite de cette sortie) et construit elle-même
/// `op://<coffre>/<élément>/credential` pour `op read`. Un élément sans tag n'est retenu que si son
/// `credential` est un jeton `sk-ant-oat…`.
///
/// Les comptes de service ont des quotas de requêtes : l'app n'appelle `op` qu'à l'ajout d'un compte,
/// au lancement, sur geste explicite, après un 401 du jeton d'un an et au plus toutes les 6 h, jamais
/// dans la boucle de lecture. Les sorties d'`op` ne sont lues qu'en mémoire.
public enum OnePassword {
    public static let tag = "quotabar"
    public static let emailField = "email"
    /// Id (indépendant de la langue) du champ « Nom d'utilisateur » d'un élément standard.
    public static let usernameFieldID = "username"
    public static let emailFieldType = "email"
    public static let credentialField = "credential"
    public static let apiCredentialCategory = "API_CREDENTIAL"
    /// Délai par appel, SIGTERM au-delà.
    public static let timeout: TimeInterval = 60
    /// Resynchronisation : au plus une fois toutes les 6 h, pour capter un jeton remplacé.
    public static let resyncInterval: TimeInterval = 6 * 3600
    /// Emplacements habituels d'`op`, essayés avant le PATH du shell de login.
    public static let candidatePaths = ["/opt/homebrew/bin/op", "/usr/local/bin/op"]
    /// Préfixe d'un jeton `claude setup-token`.
    public static let yearTokenPrefix = "sk-ant-oat"
    /// Préfixe d'un jeton de compte de service 1Password.
    public static let serviceTokenPrefix = "ops_"
    /// Élément de trousseau de l'app qui garde le jeton du compte de service.
    public static let serviceAccountKeychainService = "io.github.kodflow.claude-quota-bar.op-service-account"
    public static let serviceAccountKeychainAccount = "QuotaBar"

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

    /// Environnement d'`op` : le jeton du compte de service, et rien qui viserait un autre compte ou
    /// l'intégration de l'app 1Password (`OP_ACCOUNT`, `OP_SESSION_*`, Connect).
    public static func environment(base: [String: String], serviceToken: ServiceAccountToken,
                                   path: String?) -> [String: String] {
        var environment = base.filter { key, _ in
            !(key.hasPrefix("OP_SESSION_") || ["OP_ACCOUNT", "OP_CONNECT_HOST", "OP_CONNECT_TOKEN",
                                                "OP_SERVICE_ACCOUNT_TOKEN"].contains(key))
        }
        environment["OP_SERVICE_ACCOUNT_TOKEN"] = serviceToken.value
        environment["OP_BIOMETRIC_UNLOCK_ENABLED"] = "false"
        if let path { environment["PATH"] = path }
        return environment
    }

    public static let whoamiArguments = ["whoami", "--format", "json"]
    public static let vaultListArguments = ["vault", "list", "--format", "json"]

    public static func itemListArguments(vaultID: String) -> [String]? {
        guard isValidID(vaultID) else { return nil }
        return ["item", "list", "--vault", vaultID, "--format", "json"]
    }

    /// `op item get` de l'élément complet, pour reconnaître le champ e-mail par son id. La sortie contient
    /// aussi le jeton : elle ne sert qu'à `OnePasswordParser.email`, qui n'en extrait jamais la valeur.
    public static func emailArguments(_ item: OnePasswordItem) -> [String]? {
        guard isValidID(item.id), isValidID(item.vaultID) else { return nil }
        return ["item", "get", item.id, "--vault", item.vaultID, "--format", "json"]
    }

    /// `op read op://<coffre>/<élément>/credential`, construit à partir des identifiants d'`op`
    /// (jamais un titre) : un identifiant inattendu est refusé plutôt que glissé dans la référence.
    public static func readArguments(_ item: OnePasswordItem) -> [String]? {
        guard isValidID(item.id), isValidID(item.vaultID) else { return nil }
        return ["read", "op://\(item.vaultID)/\(item.id)/\(credentialField)"]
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

/// Coffre visible du compte de service.
public struct OnePasswordVault: Sendable, Equatable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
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

/// Jeton du compte de service (`ops_…`) gardé en mémoire : jamais rendu par `description`.
public struct ServiceAccountToken: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String

    public init?(_ raw: String) {
        guard let cleaned = YearToken.sanitize(raw), cleaned.hasPrefix(OnePassword.serviceTokenPrefix),
              cleaned.count > OnePassword.serviceTokenPrefix.count else { return nil }
        value = cleaned
    }

    public var description: String { "<jeton masqué>" }
    public var debugDescription: String { description }
}

/// Lecture des sorties JSON d'`op`.
public enum OnePasswordParser {
    /// `op whoami --format json` : vrai si c'est un compte de service.
    public static func isServiceAccount(_ data: Data) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return (object["user_type"] as? String)?.uppercased() == "SERVICE_ACCOUNT"
    }

    /// `op vault list --format json`. nil si la sortie n'est pas une liste JSON.
    public static func vaults(_ data: Data) -> [OnePasswordVault]? {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        return array.compactMap { element in
            guard let object = element as? [String: Any], let id = object["id"] as? String else { return nil }
            return OnePasswordVault(id: id, name: (object["name"] as? String) ?? id)
        }
    }

    /// `op item list --vault <id> --format json` : éléments au tag `quotabar`, ou de catégorie API
    /// Credential (retenus sous condition). nil si la sortie n'est pas une liste JSON.
    public static func items(_ data: Data) -> [OnePasswordItem]? {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        return array.compactMap { element in
            guard let object = element as? [String: Any], let id = object["id"] as? String,
                  let vault = object["vault"] as? [String: Any], let vaultID = vault["id"] as? String else { return nil }
            let tags = (object["tags"] as? [String] ?? []).map { $0.lowercased() }
            let tagged = tags.contains(OnePassword.tag)
            let category = (object["category"] as? String)?.uppercased()
            guard tagged || category == OnePassword.apiCredentialCategory else { return nil }
            let updated = (object["updated_at"] as? String).flatMap(RFC3339.parse)
            return OnePasswordItem(id: id, vaultID: vaultID, updatedAt: updated, tagged: tagged)
        }
    }

    /// E-mail de l'élément, tiré de `op item get --format json` (élément complet : `fields`) ; un objet
    /// ou une liste de champs est aussi accepté. Les champs sont reconnus par leur `id`, qui ne dépend
    /// pas de la langue de l'app 1Password : un élément créé en français garde `username` sous le
    /// libellé « Nom d'utilisateur ». Ordre : libellé `email` (sans casse), puis id `username`, puis type
    /// `EMAIL`, à condition que la valeur ressemble à un e-mail. Seules les valeurs de ces champs sont
    /// lues : celle du champ `credential` (le jeton) n'est jamais extraite, il passe par `op read`.
    public static func email(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let fields: [Any]
        if let object = json as? [String: Any] {
            fields = (object["fields"] as? [Any]) ?? [object]
        } else if let array = json as? [Any] {
            fields = array
        } else {
            return nil
        }
        let rules: [([String: Any]) -> Bool] = [
            { normalized($0["label"]) == OnePassword.emailField },
            { normalized($0["id"]) == OnePassword.usernameFieldID },
            { normalized($0["type"]) == OnePassword.emailFieldType },
        ]
        for rule in rules {
            for case let field as [String: Any] in fields where rule(field) {
                guard let value = field["value"] as? String else { continue }
                let email = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if EmailIdentity.isPlausible(email) { return email }
            }
        }
        return nil
    }

    private static func normalized(_ value: Any?) -> String? {
        (value as? String)?.trimmingCharacters(in: .whitespaces).lowercased()
    }
}

// MARK: - Exécution de commandes

/// Issue d'une commande : seule la sortie standard est gardée, en mémoire.
public enum CommandOutcome: Sendable, Equatable {
    case exited(status: Int32, stdout: Data)
    /// Délai dépassé : SIGTERM envoyé.
    case timedOut
    case launchFailed
    case cancelled
}

/// Port d'exécution : `ProcessCommandRunner` en production, un double dans les tests.
public protocol CommandRunner: Sendable {
    func run(executable: String, arguments: [String], environment: [String: String]?,
             timeout: TimeInterval) async -> CommandOutcome
}

/// Exécution par `Process`, hors du thread principal. Entrée sur `/dev/null`, erreur jetée, sortie
/// lue en mémoire. Au-delà du délai ou à l'annulation de la tâche : SIGTERM.
public struct ProcessCommandRunner: CommandRunner {
    /// Grâce après SIGTERM avant de cesser d'attendre.
    public var grace: TimeInterval

    public init(grace: TimeInterval = 5) {
        self.grace = grace
    }

    public func run(executable: String, arguments: [String], environment: [String: String]?,
                    timeout: TimeInterval) async -> CommandOutcome {
        let box = RunningProcess()
        let grace = grace
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CommandOutcome, Never>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: box.runBlocking(executable: executable, arguments: arguments,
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

    func runBlocking(executable: String, arguments: [String], environment: [String: String]?,
                     timeout: TimeInterval, grace: TimeInterval) -> CommandOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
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

        // Lecture continue : un tampon de tube plein bloquerait le processus.
        let output = OutputCollector()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            output.set(pipe.fileHandleForReading.readDataToEndOfFile())
            readDone.signal()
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
        return .exited(status: process.terminationStatus, stdout: output.get())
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

// MARK: - Recherche

/// Ce que 1Password a donné pour un e-mail.
public enum OnePasswordEntry: Sendable, Equatable {
    case found(YearTokenSecret)
    /// Aucun élément dont le champ `email` est cet e-mail.
    case notFound
    /// Un élément au tag `quotabar` correspond, mais son champ `credential` n'est pas un jeton
    /// `claude setup-token` ou n'a pas pu être lu.
    case invalid
}

/// Issue d'un passage `op`.
public enum OnePasswordLookup: Sendable, Equatable {
    public enum Unavailable: Error, Sendable, Equatable {
        /// `op` introuvable.
        case notInstalled
        /// Aucun jeton de compte de service rangé : `op` n'est pas appelé.
        case noServiceToken
        /// Le jeton ne correspond pas à un compte de service (`op whoami`).
        case notServiceAccount
        /// `op` a répondu en échec (jeton refusé, réseau, quota de requêtes…).
        case failed
        /// Aucune réponse dans le délai : SIGTERM envoyé.
        case timedOut
        case cancelled
    }

    case unavailable(Unavailable)
    /// Résultat par e-mail normalisé (`EmailIdentity.normalize`).
    case completed([String: OnePasswordEntry])

    public func entry(for email: String) -> OnePasswordEntry? {
        guard case .completed(let entries) = self else { return nil }
        return entries[EmailIdentity.normalize(email)]
    }

    public var isAvailable: Bool {
        if case .completed = self { return true }
        return false
    }
}

/// Balayage des coffres visibles : jeton valable par e-mail (élément le plus récent), e-mails dont
/// l'élément au tag `quotabar` n'a pas de jeton valable.
public struct OnePasswordScan: Sendable, Equatable {
    public var vaults: [OnePasswordVault]
    /// Jeton par e-mail normalisé.
    public var tokens: [String: YearTokenSecret]
    public var invalid: Set<String>

    public init(vaults: [OnePasswordVault] = [], tokens: [String: YearTokenSecret] = [:], invalid: Set<String> = []) {
        self.vaults = vaults
        self.tokens = tokens
        self.invalid = invalid
    }

    /// Résultat pour ces e-mails.
    public func lookup(emails: [String]) -> OnePasswordLookup {
        var entries: [String: OnePasswordEntry] = [:]
        for email in emails where EmailIdentity.isPlausible(email) {
            let key = EmailIdentity.normalize(email)
            if let secret = tokens[key] {
                entries[key] = .found(secret)
            } else {
                entries[key] = invalid.contains(key) ? .invalid : .notFound
            }
        }
        return .completed(entries)
    }
}

/// Passages `op` : balayage des coffres, recherche pour des comptes, vérification d'un jeton de
/// compte de service. Aucun appel quand il n'y a rien à chercher.
public struct OnePasswordImporter<Runner: CommandRunner>: Sendable {
    public typealias Unavailable = OnePasswordLookup.Unavailable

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

    /// Recherche pour ces e-mails : un balayage qui s'arrête dès que chacun a son jeton.
    public func lookup(emails: [String]) async -> OnePasswordLookup {
        let wanted = Set(emails.filter(EmailIdentity.isPlausible).map(EmailIdentity.normalize))
        guard !wanted.isEmpty else { return .completed([:]) }
        switch await scan(wanted: wanted) {
        case .success(let scan): return scan.lookup(emails: Array(wanted))
        case .failure(let reason): return .unavailable(reason)
        }
    }

    /// Vérification d'un jeton avant de le ranger : `op whoami` doit dire compte de service, puis
    /// balayage complet (coffres visibles, jetons trouvés).
    public func verifyServiceAccount() async -> Result<OnePasswordScan, Unavailable> {
        switch await run(OnePassword.whoamiArguments) {
        case .success(let data):
            guard OnePasswordParser.isServiceAccount(data) else { return .failure(.notServiceAccount) }
        case .failure(let reason):
            return .failure(reason)
        }
        return await scan(wanted: nil)
    }

    /// `op vault list`, `op item list --vault <id>` par coffre, puis, du plus récent au plus ancien,
    /// le champ `email` de chaque élément et `op read` pour un e-mail cherché sans jeton encore.
    /// `wanted` nil : tous les e-mails.
    public func scan(wanted: Set<String>?) async -> Result<OnePasswordScan, Unavailable> {
        var result = OnePasswordScan()
        switch await run(OnePassword.vaultListArguments) {
        case .success(let data):
            guard let vaults = OnePasswordParser.vaults(data) else { return .failure(.failed) }
            result.vaults = vaults
        case .failure(let reason):
            return .failure(reason)
        }

        var items: [OnePasswordItem] = []
        for vault in result.vaults {
            guard let arguments = OnePassword.itemListArguments(vaultID: vault.id) else { continue }
            switch await run(arguments) {
            case .success(let data):
                items += OnePasswordParser.items(data) ?? []
            case .failure(.failed):
                continue
            case .failure(let reason):
                return .failure(reason)
            }
        }

        // Plusieurs éléments pour le même e-mail : le plus récemment modifié l'emporte.
        let ordered = items.sorted { lhs, rhs in
            switch (lhs.updatedAt, rhs.updatedAt) {
            case let (l?, r?) where l != r: return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.id < rhs.id
            }
        }
        for item in ordered {
            if let wanted, wanted.isSubset(of: Set(result.tokens.keys)) { break }
            guard let emailArguments = OnePassword.emailArguments(item),
                  let readArguments = OnePassword.readArguments(item) else { continue }
            let email: String
            switch await run(emailArguments) {
            case .success(let data):
                guard let found = OnePasswordParser.email(data) else { continue }
                email = EmailIdentity.normalize(found)
            case .failure(.failed):
                continue
            case .failure(let reason):
                return .failure(reason)
            }
            if let wanted, !wanted.contains(email) { continue }
            guard result.tokens[email] == nil else { continue }
            switch await run(readArguments) {
            case .success(let data):
                if let secret = String(data: data, encoding: .utf8).flatMap(YearTokenSecret.init) {
                    result.tokens[email] = secret
                    result.invalid.remove(email)
                } else if item.tagged {
                    // Sans tag, un élément API Credential qui n'a pas de jeton d'un an est
                    // simplement ignoré.
                    result.invalid.insert(email)
                }
            case .failure(.failed):
                if item.tagged { result.invalid.insert(email) }
            case .failure(let reason):
                return .failure(reason)
            }
        }
        return .success(result)
    }

    private func run(_ arguments: [String]) async -> Result<Data, Unavailable> {
        if Task.isCancelled { return .failure(.cancelled) }
        switch await runner.run(executable: executable, arguments: arguments, environment: environment, timeout: timeout) {
        case .exited(0, let data): return .success(data)
        case .exited: return .failure(.failed)
        case .timedOut: return .failure(.timedOut)
        case .launchFailed: return .failure(.notInstalled)
        case .cancelled: return .failure(.cancelled)
        }
    }
}

// MARK: - Règles de déclenchement

/// Quand appeler `op` : jamais dans la boucle de lecture.
public enum OnePasswordTrigger: Sendable, Equatable {
    /// Nouveau compte : avant le login privé.
    case accountAdded
    /// Une fois au lancement, un seul passage pour tous les comptes.
    case startup
    /// « Importer depuis 1Password ».
    case manual
    /// Le jeton d'un an rangé a reçu un 401.
    case unauthorized
    /// Resynchronisation, au plus toutes les 6 h.
    case resync
    /// Nouveau jeton de compte de service vérifié et rangé.
    case rotation
}

/// Ajout d'un compte : jeton importé tout de suite, sinon login privé (une fois).
public enum AddAccountPlan: Sendable, Equatable {
    case importToken(YearTokenSecret)
    case privateLogin
}

public enum OnePasswordRules {
    /// Jeton trouvé : il est importé et les quotas s'affichent ; sinon (aucun élément, élément
    /// invalide, pas de compte de service, `op` absent ou en échec) le login privé part, sans
    /// message bloquant.
    public static func planForNewAccount(email: String, lookup: OnePasswordLookup) -> AddAccountPlan {
        if case .found(let secret)? = lookup.entry(for: email) { return .importToken(secret) }
        return .privateLogin
    }

    /// Un geste explicite (ajout, import) range toujours le jeton trouvé. Un passage automatique
    /// ne réécrit le trousseau que si le jeton a changé : jamais le même jeton (refusé ou non).
    public static func shouldReplace(current: String?, with secret: YearTokenSecret, trigger: OnePasswordTrigger) -> Bool {
        switch trigger {
        case .manual, .accountAdded: return true
        case .startup, .unauthorized, .resync, .rotation: return current.flatMap(YearToken.sanitize) != secret.value
        }
    }

    /// Resynchronisation due : jamais faite, ou la dernière date d'au moins 6 h.
    public static func resyncDue(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= OnePassword.resyncInterval
    }
}

/// Après un 401 du jeton d'un an : un seul passage `op` par compte, jusqu'à ce qu'une lecture
/// réussisse ou qu'un nouveau jeton soit rangé.
public struct UnauthorizedImportGuard: Sendable, Equatable {
    public private(set) var attempted: Set<UUID> = []

    public init() {}

    /// Vrai la première fois seulement ; le passage est alors compté comme fait.
    public mutating func shouldImport(_ id: UUID) -> Bool {
        attempted.insert(id).inserted
    }

    /// Lecture réussie ou nouveau jeton rangé : un prochain 401 pourra relancer un passage.
    public mutating func reset(_ id: UUID) {
        attempted.remove(id)
    }
}

/// Compte-rendu sans secret d'un jeton de compte de service vérifié.
public struct ServiceAccountReport: Sendable, Equatable {
    /// Noms des coffres visibles.
    public var vaults: [String]
    /// Nombre de jetons d'un an valables trouvés (un par e-mail).
    public var tokenCount: Int
    /// Comptes suivis qui ont un jeton dans 1Password.
    public var matched: [String]
    /// Comptes suivis sans jeton dans 1Password.
    public var withoutToken: [String]
    /// E-mails présents dans 1Password mais pas suivis : à proposer, jamais ajoutés seuls.
    public var untracked: [String]

    public static func make(scan: OnePasswordScan, trackedEmails: [String]) -> ServiceAccountReport {
        let tracked = trackedEmails.filter(EmailIdentity.isPlausible)
        let trackedKeys = Set(tracked.map(EmailIdentity.normalize))
        return ServiceAccountReport(
            vaults: scan.vaults.map(\.name).sorted(),
            tokenCount: scan.tokens.count,
            matched: tracked.filter { scan.tokens[EmailIdentity.normalize($0)] != nil }.sorted(),
            withoutToken: tracked.filter { scan.tokens[EmailIdentity.normalize($0)] == nil }.sorted(),
            untracked: scan.tokens.keys.filter { !trackedKeys.contains($0) }.sorted())
    }
}
