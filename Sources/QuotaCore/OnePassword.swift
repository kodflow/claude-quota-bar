import Foundation

/// Import du jeton d'un an depuis 1Password (CLI `op`).
///
/// Convention de l'élément : catégorie API Credential, tag `quotabar`, champ texte `email` = e-mail
/// du compte, jeton `claude setup-token` dans le champ `credential`. La recherche passe par
/// `op item list --tags quotabar`, puis `op item get <id> --fields label=email` (seul le champ
/// e-mail sort d'`op`, jamais le jeton), et le jeton est lu par `op read op://<coffre>/<élément>/credential`.
///
/// Chaque appel d'`op` peut demander une autorisation (biométrie) à l'app 1Password. L'app ne
/// l'appelle qu'à l'ajout d'un compte, une fois au démarrage, sur geste explicite et après un 401
/// du jeton d'un an, jamais dans la boucle de lecture. Les sorties d'`op` ne sont lues qu'en
/// mémoire, jamais journalisées ni écrites.
public enum OnePassword {
    public static let tag = "quotabar"
    public static let emailField = "email"
    public static let credentialField = "credential"
    /// Délai par appel : le temps d'approuver la demande d'autorisation de 1Password.
    public static let timeout: TimeInterval = 60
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

    public static var listArguments: [String] {
        ["item", "list", "--tags", tag, "--format", "json"]
    }

    /// `op item get` réduit au seul champ `email` : la sortie ne contient jamais le jeton.
    public static func emailArguments(_ item: OnePasswordItem) -> [String]? {
        guard isValidID(item.id), isValidID(item.vaultID) else { return nil }
        return ["item", "get", item.id, "--vault", item.vaultID, "--fields", "label=\(emailField)", "--format", "json"]
    }

    /// `op read op://<coffre>/<élément>/credential`. Les identifiants sont ceux d'`op` (jamais un
    /// titre) : un identifiant inattendu est refusé plutôt que glissé dans la référence.
    public static func readArguments(_ item: OnePasswordItem) -> [String]? {
        guard isValidID(item.id), isValidID(item.vaultID) else { return nil }
        return ["read", "op://\(item.vaultID)/\(item.id)/\(credentialField)"]
    }

    /// Identifiant `op` : lettres et chiffres ASCII seulement, 64 caractères au plus.
    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.unicodeScalars.allSatisfy { ($0.isASCII) && CharacterSet.alphanumerics.contains($0) }
    }

    /// Vrai pour un jeton `claude setup-token` (et rien d'autre, ni clé d'API ni texte libre).
    public static func isYearToken(_ value: String) -> Bool {
        value.hasPrefix(yearTokenPrefix) && value.count > yearTokenPrefix.count
    }
}

/// Élément 1Password repéré par `op item list` : identifiants seulement, jamais de secret.
public struct OnePasswordItem: Sendable, Equatable {
    public var id: String
    public var vaultID: String
    public var updatedAt: Date?

    public init(id: String, vaultID: String, updatedAt: Date? = nil) {
        self.id = id
        self.vaultID = vaultID
        self.updatedAt = updatedAt
    }
}

/// Valeur secrète gardée en mémoire : jamais rendue par `description`, donc jamais imprimée par
/// mégarde dans un journal ou un message.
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
    /// `op item list --format json` : identifiant, coffre et date de mise à jour. nil si la sortie
    /// n'est pas une liste JSON.
    public static func items(_ data: Data) -> [OnePasswordItem]? {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        return array.compactMap { element in
            guard let object = element as? [String: Any], let id = object["id"] as? String,
                  let vault = object["vault"] as? [String: Any], let vaultID = vault["id"] as? String else { return nil }
            let updated = (object["updated_at"] as? String).flatMap(RFC3339.parse)
            return OnePasswordItem(id: id, vaultID: vaultID, updatedAt: updated)
        }
    }

    /// E-mail de l'élément : `op item get --fields label=email --format json` renvoie le champ seul
    /// (objet), ou une liste de champs ; l'élément complet (`fields`) est aussi accepté. Le libellé
    /// est comparé sans casse ; seule la valeur du champ `email` est retenue.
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
        for case let field as [String: Any] in fields {
            guard let label = field["label"] as? String,
                  label.trimmingCharacters(in: .whitespaces).lowercased() == OnePassword.emailField,
                  let value = field["value"] as? String else { continue }
            let email = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if EmailIdentity.isPlausible(email) { return email }
        }
        return nil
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
    /// Aucun élément `quotabar` dont le champ `email` est cet e-mail.
    case notFound
    /// Un élément correspond, mais son champ `credential` n'est pas un jeton `claude setup-token`
    /// ou n'a pas pu être lu.
    case invalid
}

/// Issue d'un passage `op`.
public enum OnePasswordLookup: Sendable, Equatable {
    public enum Unavailable: Error, Sendable, Equatable {
        /// `op` introuvable.
        case notInstalled
        /// `op` a répondu en échec (non connecté, autorisation refusée…).
        case failed
        /// Aucune réponse dans le délai (autorisation non approuvée) : SIGTERM envoyé.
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

/// Un passage `op` pour plusieurs comptes : une liste, une lecture du champ `email` par élément
/// jusqu'à ce que chaque e-mail ait son élément (le plus récent d'abord), un `op read` par e-mail
/// trouvé. Aucun appel quand il n'y a rien à chercher.
public struct OnePasswordImporter<Runner: CommandRunner>: Sendable {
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

    public func lookup(emails: [String]) async -> OnePasswordLookup {
        let wanted = Set(emails.filter(EmailIdentity.isPlausible).map(EmailIdentity.normalize))
        guard !wanted.isEmpty else { return .completed([:]) }

        let items: [OnePasswordItem]
        switch await run(OnePassword.listArguments) {
        case .success(let data):
            guard let parsed = OnePasswordParser.items(data) else { return .unavailable(.failed) }
            items = parsed
        case .failure(let reason):
            return .unavailable(reason)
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
        var matched: [String: OnePasswordItem] = [:]
        for item in ordered where matched.count < wanted.count {
            guard let arguments = OnePassword.emailArguments(item) else { continue }
            switch await run(arguments) {
            case .success(let data):
                guard let email = OnePasswordParser.email(data).map(EmailIdentity.normalize),
                      wanted.contains(email), matched[email] == nil else { continue }
                matched[email] = item
            case .failure(.failed):
                continue
            case .failure(let reason):
                return .unavailable(reason)
            }
        }

        var entries: [String: OnePasswordEntry] = [:]
        for email in wanted.sorted() {
            guard let item = matched[email] else {
                entries[email] = .notFound
                continue
            }
            guard let arguments = OnePassword.readArguments(item) else {
                entries[email] = .invalid
                continue
            }
            switch await run(arguments) {
            case .success(let data):
                let secret = String(data: data, encoding: .utf8).flatMap(YearTokenSecret.init)
                entries[email] = secret.map(OnePasswordEntry.found) ?? .invalid
            case .failure(.failed):
                entries[email] = .invalid
            case .failure(let reason):
                return .unavailable(reason)
            }
        }
        return .completed(entries)
    }

    private func run(_ arguments: [String]) async -> Result<Data, OnePasswordLookup.Unavailable> {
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
    /// Une fois au lancement, pour les comptes sans jeton d'un an rangé.
    case startup
    /// « Importer depuis 1Password ».
    case manual
    /// Le jeton d'un an rangé a reçu un 401.
    case unauthorized
}

/// Ajout d'un compte : jeton importé tout de suite, sinon login privé (une fois).
public enum AddAccountPlan: Sendable, Equatable {
    case importToken(YearTokenSecret)
    case privateLogin
}

public enum OnePasswordRules {
    /// Jeton trouvé : il est importé et les quotas s'affichent ; sinon (aucun élément, élément
    /// invalide, `op` absent ou en échec) le login privé part, sans message bloquant.
    public static func planForNewAccount(email: String, lookup: OnePasswordLookup) -> AddAccountPlan {
        if case .found(let secret)? = lookup.entry(for: email) { return .importToken(secret) }
        return .privateLogin
    }

    /// Comptes à chercher au lancement : un e-mail plausible, aucun jeton d'un an rangé, et pas déjà
    /// cherché sans succès lors d'un lancement précédent (`knownMissing`, e-mails normalisés).
    /// Une liste vide : aucun appel à `op`.
    public static func startupCandidates(_ accounts: [(id: UUID, email: String?)], hasYearToken: Set<String>,
                                         knownMissing: Set<String>) -> [UUID] {
        accounts.compactMap { account in
            guard let email = account.email, EmailIdentity.isPlausible(email) else { return nil }
            let key = EmailIdentity.normalize(email)
            return hasYearToken.contains(key) || knownMissing.contains(key) ? nil : account.id
        }
    }

    /// Mise à jour des e-mails cherchés sans succès : un e-mail sans élément (ou à l'élément
    /// invalide) y entre, un e-mail trouvé en sort. Un passage indisponible ne change rien (il sera
    /// retenté au prochain lancement).
    public static func updatedMissing(_ current: Set<String>, lookup: OnePasswordLookup) -> Set<String> {
        guard case .completed(let entries) = lookup else { return current }
        var next = current
        for (email, entry) in entries {
            switch entry {
            case .found: next.remove(email)
            case .notFound, .invalid: next.insert(email)
            }
        }
        return next
    }

    /// Après un 401, un jeton identique à celui qui vient d'être refusé n'est pas réimporté.
    public static func shouldReplace(current: String?, with secret: YearTokenSecret, trigger: OnePasswordTrigger) -> Bool {
        guard trigger == .unauthorized else { return true }
        return current.flatMap(YearToken.sanitize) != secret.value
    }
}

/// Après un 401 du jeton d'un an : un seul passage `op` par compte, jusqu'à ce qu'une lecture
/// réussisse ou qu'un nouveau jeton soit rangé. Le jeton refusé reste sinon refusé toutes les
/// 15 min sans redemander d'autorisation à 1Password.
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
