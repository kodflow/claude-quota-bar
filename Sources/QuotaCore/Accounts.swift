import Foundation

/// Nature du dossier de session d'un compte (bascule de `super-claude` seulement : l'app ne lit
/// jamais les identifiants qu'il contient).
public enum StorageRule: String, Sendable, Codable, Equatable, Hashable {
    /// Dossier `~/.claude-usage/<slug>` que `super-claude` vise par le fichier `active`.
    case secureStorageDir
    /// Dossier importé (`~/.claude`, `~/.claude-*`), utilisé comme `CLAUDE_CONFIG_DIR`.
    case configDir
}

/// Un compte suivi : un e-mail, un nom, un slug et le dossier de session. L'usage se lit avec le
/// jeton d'un an que 1Password associe à l'e-mail ; le dossier ne sert qu'à la bascule.
public struct AccountConfig: Sendable, Equatable, Codable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public var slug: String
    public var dir: String
    public var storage: StorageRule
    /// E-mail du compte Claude : il associe le compte à son élément 1Password.
    public var email: String?

    public init(id: UUID = UUID(), name: String, slug: String, dir: String, storage: StorageRule, email: String? = nil) {
        self.id = id
        self.name = name
        self.slug = slug
        self.dir = dir
        self.storage = storage
        self.email = email
    }

    /// Libellé affiché : l'e-mail, sinon le nom.
    public var label: String {
        if let email, !email.isEmpty { return email }
        return name
    }

    /// Vrai pour le dossier importé `~/.claude` : celui de `super-claude` sans compte actif choisi.
    public func isDefaultConfigDir(home: String) -> Bool {
        storage == .configDir && ConfigPath.normalize(dir, home: home) == ConfigPath.normalize("~/.claude", home: home)
    }

    /// Vrai si le compte peut devenir le compte actif via `~/.claude-usage/active`.
    public func isSwitchable(usageRoot: String) -> Bool {
        storage == .secureStorageDir && (dir as NSString).deletingLastPathComponent == usageRoot
    }

    /// Nom court pour la barre de menus : premier mot, 12 caractères au plus.
    public var shortName: String {
        let first = name.split(separator: " ").first.map(String.init) ?? name
        return first.count > 12 ? String(first.prefix(12)) : first
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, slug, dir, storage, email
        // Forme v1 (prototype) : { id, label, configDir }.
        case label, configDir
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let dir = try c.decodeIfPresent(String.self, forKey: .dir) ?? c.decodeIfPresent(String.self, forKey: .configDir) ?? ""
        self.dir = dir
        let name = try c.decodeIfPresent(String.self, forKey: .name)
            ?? c.decodeIfPresent(String.self, forKey: .label)
            ?? ConfigDirDiscovery.defaultLabel(for: dir)
        self.name = name
        slug = try c.decodeIfPresent(String.self, forKey: .slug) ?? Slug.make(name)
        storage = try c.decodeIfPresent(StorageRule.self, forKey: .storage) ?? .configDir
        // Migration (v2 → v3) : un nom qui est une adresse devient l'e-mail du compte.
        let stored = try c.decodeIfPresent(String.self, forKey: .email)
        if let stored, !stored.isEmpty {
            email = stored
        } else if EmailIdentity.isPlausible(name) {
            email = name.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            email = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(slug, forKey: .slug)
        try c.encode(dir, forKey: .dir)
        try c.encode(storage, forKey: .storage)
        try c.encodeIfPresent(email, forKey: .email)
    }
}

/// Slug d'un nom de compte : minuscules ASCII, chiffres et tirets.
public enum Slug {
    public static func make(_ name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
        var out = ""
        var lastDash = true
        for scalar in folded.unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastDash = false
            } else if !lastDash {
                out.append("-")
                lastDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.count > 40 {
            out = String(out.prefix(40))
            while out.hasSuffix("-") { out.removeLast() }
        }
        return out.isEmpty ? "compte" : out
    }

    /// Slug libre parmi `taken` : `pro`, puis `pro-2`, `pro-3`…
    public static func unique(_ name: String, taken: Set<String>) -> String {
        let base = make(name)
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }
}

/// Persistance de la liste des comptes (`accounts.json`), écriture atomique.
public struct AccountStore: Sendable {
    public static let currentVersion = 3
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    private struct File: Codable {
        var version: Int
        var accounts: [AccountConfig]
    }

    /// Liste vide quand le fichier n'existe pas encore. Lit aussi la forme v1 du prototype.
    public func load() throws -> [AccountConfig] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return try Self.decode(Data(contentsOf: fileURL)).accounts
    }

    /// Décode un fichier et dit s'il doit être réécrit au format courant.
    public static func decode(_ data: Data) throws -> (accounts: [AccountConfig], needsMigration: Bool) {
        let file = try JSONDecoder().decode(File.self, from: data)
        var taken = Set<String>()
        var accounts: [AccountConfig] = []
        for var account in file.accounts {
            if taken.contains(account.slug) { account.slug = Slug.unique(account.name, taken: taken) }
            taken.insert(account.slug)
            accounts.append(account)
        }
        return (accounts, file.version < currentVersion)
    }

    public func save(_ accounts: [AccountConfig]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(File(version: Self.currentVersion, accounts: accounts)).write(to: fileURL, options: .atomic)
    }
}

/// Le compte actif : `~/.claude-usage/active` contient son slug sur une ligne.
public struct ActiveAccountFile: Sendable {
    public let fileURL: URL

    public init(usageRoot: String) {
        fileURL = URL(fileURLWithPath: usageRoot).appendingPathComponent("active")
    }

    /// Slug lu (première ligne, espaces retirés), nil si le fichier est absent ou vide.
    public func read() -> String? {
        guard let data = try? Data(contentsOf: fileURL), let text = String(data: data, encoding: .utf8) else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? nil : line
    }

    /// Écrit le slug dans un fichier temporaire du même dossier puis le renomme : un lecteur
    /// voit l'ancien ou le nouveau contenu, jamais un fichier à moitié écrit.
    public func write(_ slug: String) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".active.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp")
        try Data((slug + "\n").utf8).write(to: temp)
        if rename(temp.path, fileURL.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: temp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    /// Retour au compte par défaut de `super-claude`.
    public func clear() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }
}

/// Choix du compte actif parmi les comptes suivis.
public enum ActiveAccountResolver {
    /// Le slug du fichier s'il désigne un compte suivi ; sans fichier, le compte importé
    /// `~/.claude` (entrée par défaut de `super-claude`).
    public static func resolve(accounts: [AccountConfig], activeSlug: String?, home: String) -> AccountConfig? {
        if let activeSlug, let match = accounts.first(where: { $0.slug == activeSlug }) {
            return match
        }
        if activeSlug != nil { return nil }
        return accounts.first { $0.isDefaultConfigDir(home: home) }
    }
}

/// Chemins de dossiers de configuration.
public enum ConfigPath {
    /// Chemin absolu normalisé : tilde développé, `.`/`..` résolus, sans barre finale, en NFC.
    public static func normalize(_ path: String, home: String) -> String {
        var expanded = path
        if expanded == "~" {
            expanded = home
        } else if expanded.hasPrefix("~/") {
            expanded = home + String(expanded.dropFirst(1))
        }
        var standardized = (expanded as NSString).standardizingPath
        while standardized.count > 1, standardized.hasSuffix("/") { standardized.removeLast() }
        return standardized.precomposedStringWithCanonicalMapping
    }
}

/// Découverte des dossiers de configuration candidats : `~/.claude` et `~/.claude-*`.
public enum ConfigDirDiscovery {
    public static func candidates(home: String, fileManager: FileManager = .default) -> [String] {
        let names = (try? fileManager.contentsOfDirectory(atPath: home)) ?? []
        return names
            .filter { $0 == ".claude" || $0.hasPrefix(".claude-") }
            .filter { $0 != ".claude-usage" }
            .map { (home as NSString).appendingPathComponent($0) }
            .filter { path in
                var isDir: ObjCBool = false
                return fileManager.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
            }
            .sorted()
    }

    /// Candidats pas encore importés : la comparaison se fait sur les chemins normalisés (comme la
    /// garde de l'import), le chemin d'origine est rendu pour l'affichage.
    public static func untracked(candidates: [String], trackedDirs: [String], home: String) -> [String] {
        let tracked = Set(trackedDirs.map { ConfigPath.normalize($0, home: home) })
        return candidates.filter { !tracked.contains(ConfigPath.normalize($0, home: home)) }
    }

    /// Libellé par défaut proposé pour un dossier : `~/.claude` → « claude », `~/.claude-pro` → « pro ».
    public static func defaultLabel(for path: String) -> String {
        let name = (path as NSString).lastPathComponent
        if name.hasPrefix(".claude-") { return String(name.dropFirst(".claude-".count)) }
        if name.hasPrefix(".") { return String(name.dropFirst()) }
        return name
    }
}
