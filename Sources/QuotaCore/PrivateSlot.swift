import Foundation

/// Emplacement privé d'un compte : la connexion Claude propre à l'app, séparée des sessions de
/// travail.
///
/// Chaque compte a son dossier `~/Library/Application Support/QuotaBar/slots/<id>`. L'app le passe
/// à `claude` dans `CLAUDE_CONFIG_DIR` et dans `CLAUDE_SECURESTORAGE_CONFIG_DIR` : Claude Code y
/// range sa configuration et nomme l'entrée trousseau d'après ce dossier
/// (`Claude Code-credentials-<sha256(dossier)[:8]>`). Seul `claude` écrit cette entrée ; l'app la
/// lit. Un incident de l'app (renouvellement interrompu, mauvais compte) ne touche donc plus
/// jamais les emplacements des sessions de travail (`~/.claude-usage/<slug>`, `~/.claude`).
public enum PrivateSlot {
    /// Sous-dossier de `QuotaBar/` qui contient les emplacements privés.
    public static let folderName = "slots"

    /// `<appSupport>/QuotaBar/slots`, normalisé.
    public static func root(appSupport: String) -> String {
        let quotaBar = (appSupport as NSString).appendingPathComponent("QuotaBar")
        return KeychainNaming.normalize((quotaBar as NSString).appendingPathComponent(folderName), home: appSupport)
    }

    /// Dossier de l'emplacement privé d'un compte. Le chemin est normalisé (NFC, sans barre
    /// finale) : c'est exactement la chaîne passée à `claude` et hachée pour le nom de service.
    public static func dir(for id: UUID, appSupport: String) -> String {
        (root(appSupport: appSupport) as NSString).appendingPathComponent(id.uuidString.lowercased())
    }

    /// Service trousseau où `claude` range les identifiants de l'emplacement.
    public static func service(forDir dir: String) -> String {
        KeychainNaming.service(forSecureStorageDir: dir)
    }

    /// Vrai si `dir` est bien un emplacement privé de l'app : garde-fou avant de lancer `claude`
    /// avec un dossier, pour ne jamais viser un emplacement de session par erreur.
    public static func isPrivate(_ dir: String, appSupport: String) -> Bool {
        let root = root(appSupport: appSupport)
        let normalized = KeychainNaming.normalize(dir, home: appSupport)
        guard normalized.hasPrefix(root + "/") else { return false }
        let rest = normalized.dropFirst(root.count + 1)
        return !rest.isEmpty && !rest.contains("/")
    }

    /// Environnement de `claude` dans l'emplacement privé : les deux variables visent le dossier,
    /// sans aucune variable `ANTHROPIC_*` ni `CLAUDE_CODE_OAUTH_TOKEN` (un jeton hérité ferait
    /// parler `claude` au nom d'un autre compte), sans mise à jour automatique, et avec un
    /// navigateur qui n'ouvre rien : l'app ouvre le lien dans une fenêtre privée.
    public static func environment(base: [String: String], dir: String, path: String?) -> [String: String] {
        var environment = base.filter { key, _ in
            !key.hasPrefix("ANTHROPIC_") && key != "CLAUDE_CODE_OAUTH_TOKEN"
        }
        environment["CLAUDE_CONFIG_DIR"] = dir
        environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = dir
        environment["DISABLE_AUTOUPDATER"] = "1"
        environment["BROWSER"] = SessionSlot.noOpBrowser
        if let path { environment["PATH"] = path }
        return environment
    }

    /// Dossiers de `slots/` qui n'appartiennent plus à aucun compte : déconnexion privée restée
    /// en attente (`claude` absent, échec), à refaire au lancement. Seuls les noms d'uuid comptent.
    public static func orphans(slotNames: [String], accountIDs: [UUID]) -> [String] {
        let owned = Set(accountIDs.map { $0.uuidString.lowercased() })
        return slotNames
            .filter { UUID(uuidString: $0) != nil && $0 == $0.lowercased() && !owned.contains($0) }
            .sorted()
    }

    /// `claude auth login --claudeai --email <e-mail>` : le lien s'ouvre dans une fenêtre privée,
    /// où l'on se connecte avec cet e-mail avant d'autoriser.
    public static func loginArguments(email: String) -> [String] {
        ["auth", "login", "--claudeai", "--email", email]
    }

    /// `claude auth logout` : vide l'emplacement privé quand l'identité est refusée.
    public static let logoutArguments = ["auth", "logout"]

    /// Renouvellement délégué : même commande locale que `DelegatedRefreshCommand`.
    public static var refreshArguments: [String] { DelegatedRefreshCommand.arguments }
}

/// Fichier `identity.json` (non secret) d'un emplacement : à qui appartient-il, vérifié quand.
public struct IdentityRecord: Sendable, Equatable, Codable {
    public var email: String
    public var uuid: String?
    public var checkedAt: Date

    public init(email: String, uuid: String?, checkedAt: Date) {
        self.email = email
        self.uuid = uuid
        self.checkedAt = checkedAt
    }

    public static let fileName = "identity.json"

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> IdentityRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(IdentityRecord.self, from: data)
    }

    /// Écrit `<dir>/identity.json` de façon atomique. N'écrit rien si le dossier n'existe pas.
    public func write(toDir dir: String) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent(Self.fileName)
        try encoded().write(to: url, options: .atomic)
    }
}
