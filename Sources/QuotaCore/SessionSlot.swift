import Foundation

/// Emplacement de SESSION d'un compte : `~/.claude-usage/<slug>`, passé par `super-claude` à Claude
/// Code dans `CLAUDE_SECURESTORAGE_CONFIG_DIR` (sans `CLAUDE_CONFIG_DIR` : réglages et historique
/// restent dans `~/.claude`).
///
/// L'app ne l'écrit jamais elle-même. « Réparer » lance seulement, sur geste explicite,
/// `claude auth login` dans cet emplacement, exactement comme un `/login` fait dans une session :
/// c'est `claude` qui écrit son propre emplacement.
public enum SessionSlot {
    /// Navigateur passé à `claude` par défaut : il n'ouvre rien. L'app ouvre elle-même le lien
    /// d'autorisation dans une fenêtre privée (`PrivateBrowser`), pour que le compte déjà connecté
    /// dans le navigateur ne remplace pas celui demandé.
    public static var noOpBrowser: String { LoginBrowser.noOp }

    /// `<usageRoot>/<slug>`.
    public static func dir(slug: String, usageRoot: String) -> String {
        (usageRoot as NSString).appendingPathComponent(slug)
    }

    /// Vrai si `dir` est un emplacement de session direct de `usageRoot` (ni `active`, ni dossier
    /// caché, ni sous-dossier) : garde-fou avant de lancer `claude` sur un emplacement de session.
    public static func isSessionSlot(_ dir: String, usageRoot: String) -> Bool {
        let root = KeychainNaming.normalize(usageRoot, home: usageRoot)
        let normalized = KeychainNaming.normalize(dir, home: usageRoot)
        guard normalized.hasPrefix(root + "/") else { return false }
        let name = normalized.dropFirst(root.count + 1)
        return !name.isEmpty && !name.contains("/") && !name.hasPrefix(".") && name != "active"
    }

    /// Service trousseau de l'emplacement (même règle que Claude Code).
    public static func service(forDir dir: String) -> String {
        KeychainNaming.service(forSecureStorageDir: dir)
    }

    /// Environnement de `claude auth login` dans un emplacement de session, comme `super-claude` :
    /// `CLAUDE_SECURESTORAGE_CONFIG_DIR` seul (aucun `CLAUDE_CONFIG_DIR`), sans variable
    /// `ANTHROPIC_*` ni `CLAUDE_CODE_OAUTH_TOKEN`, sans mise à jour automatique, et un navigateur
    /// qui n'ouvre rien.
    public static func environment(base: [String: String], dir: String, path: String?) -> [String: String] {
        var environment = base.filter { key, _ in
            !key.hasPrefix("ANTHROPIC_") && key != "CLAUDE_CODE_OAUTH_TOKEN"
        }
        environment["CLAUDE_CONFIG_DIR"] = nil
        environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = dir
        environment["DISABLE_AUTOUPDATER"] = "1"
        environment["BROWSER"] = noOpBrowser
        if let path { environment["PATH"] = path }
        return environment
    }
}

// MARK: - Navigateur de `claude`

/// Navigateur donné à `claude auth login` par `BROWSER`.
///
/// Vérifié sur Claude Code 2.1.345 : `claude` lance `$BROWSER <lien>` avec le lien du flux
/// automatique (retour sur `http://localhost:<port>/callback`, le login se termine seul), puis
/// affiche un lien court du flux manuel (« Paste code here if prompted »), qui demande de coller
/// un code. L'app remplace donc le navigateur par un petit script qui range le lien automatique
/// dans un fichier privé ; l'app l'ouvre ensuite dans une fenêtre privée. Le lien affiché ne sert
/// que de repli.
public enum LoginBrowser {
    public static let noOp = "/usr/bin/true"
    /// Variable qui donne au script le fichier où ranger le lien.
    public static let fileVariable = "QUOTABAR_AUTHORIZE_FILE"

    /// Script donné à `claude` comme navigateur : écrit son premier argument (le lien) dans le
    /// fichier, lisible par l'utilisateur seul. N'ouvre rien.
    public static let captureScript = """
        #!/bin/sh
        # QuotaBar : navigateur de `claude auth login`. Range le lien d'autorisation pour que
        # QuotaBar l'ouvre dans une fenêtre privée ; n'ouvre rien lui-même.
        umask 077
        [ -n "$\(fileVariable)" ] || exit 0
        printf '%s\\n' "$1" > "$\(fileVariable)"

        """

    /// Environnement avec le script de capture (ou le navigateur muet sans script).
    public static func environment(_ base: [String: String], helper: String?, file: String?) -> [String: String] {
        var environment = base
        if let helper, let file {
            environment["BROWSER"] = helper
            environment[fileVariable] = file
        } else {
            environment["BROWSER"] = noOp
            environment[fileVariable] = nil
        }
        return environment
    }

    /// Lien rangé par le script, nil s'il n'est pas (encore) là ou s'il n'est pas un lien
    /// d'autorisation Claude. Le script finit par un saut de ligne : sans lui, l'écriture n'est
    /// pas terminée.
    public static func capturedURL(_ contents: String) -> URL? {
        guard contents.hasSuffix("\n") else { return nil }
        let line = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.contains("\n"), let url = URL(string: line), LoginURL.isAuthorizeURL(url) else { return nil }
        return url
    }
}

// MARK: - Lien d'autorisation

/// Lien `https://claude.ai/oauth/authorize?…` affiché par `claude auth login`. La sortie le donne
/// dans un hyperlien OSC 8 et parfois en couleurs ANSI : les séquences d'échappement sont retirées
/// avant la recherche.
public enum LoginURL {
    /// Retire les séquences CSI (`ESC [ … lettre`), OSC (`ESC ] … BEL` ou `ESC ] … ESC \`) et les
    /// échappements à un caractère ; les BEL isolés aussi.
    public static func stripEscapes(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if c == "\u{1B}" {
                guard i + 1 < scalars.count else { break }
                let next = scalars[i + 1]
                if next == "[" {
                    i += 2
                    while i < scalars.count, !(0x40...0x7E).contains(scalars[i].value) { i += 1 }
                    i += 1
                } else if next == "]" {
                    i += 2
                    while i < scalars.count {
                        if scalars[i] == "\u{07}" { i += 1; break }
                        if scalars[i] == "\u{1B}", i + 1 < scalars.count, scalars[i + 1] == "\\" { i += 2; break }
                        i += 1
                    }
                } else {
                    i += 2
                }
                continue
            }
            if c == "\u{07}" || c == "\u{9B}" { i += 1; continue }
            out.append(c)
            i += 1
        }
        return String(out)
    }

    /// Premier lien d'autorisation Claude de la sortie, nil s'il n'y en a pas encore. Seuls les
    /// liens `https` de claude.ai ou claude.com dont le chemin contient `oauth/authorize` sont
    /// retenus : l'app n'ouvre jamais autre chose.
    public static func authorizeURL(in output: String) -> URL? {
        let clean = stripEscapes(output)
        for token in clean.split(whereSeparator: { $0.isWhitespace }) {
            guard let start = token.range(of: "https://") else { continue }
            var candidate = String(token[start.lowerBound...])
            while let last = candidate.last, ".,;)>\"'".contains(last) { candidate.removeLast() }
            if let url = URL(string: candidate), isAuthorizeURL(url) { return url }
        }
        return nil
    }

    public static func isAuthorizeURL(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        let hosts = ["claude.ai", "claude.com"]
        guard hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return false }
        return url.path.contains("oauth/authorize")
    }

    /// `login_hint` du lien (e-mail demandé), décodé.
    public static func loginHint(_ url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "login_hint" })?.value
    }
}

// MARK: - Fenêtre privée

/// Commande qui ouvre le lien d'autorisation.
public struct BrowserLaunch: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    /// Nom du navigateur visé, nil pour le navigateur par défaut.
    public var browserName: String?
    /// Vrai pour une fenêtre privée : le compte déjà connecté dans le navigateur n'y est pas.
    public var isPrivate: Bool

    public init(executable: String, arguments: [String], browserName: String?, isPrivate: Bool) {
        self.executable = executable
        self.arguments = arguments
        self.browserName = browserName
        self.isPrivate = isPrivate
    }
}

/// Choix du navigateur pour une fenêtre privée. claude.ai connecte le compte du navigateur :
/// une fenêtre normale ferait autoriser le compte déjà connecté, pas celui demandé.
public enum PrivateBrowser {
    public struct Candidate: Sendable, Equatable {
        public var bundleID: String
        public var name: String
        public var privateFlag: String
    }

    /// Navigateurs dont la fenêtre privée s'ouvre par un argument, dans l'ordre de préférence.
    /// Safari n'en a pas (AppleScript peu fiable) : il passe par le repli.
    public static let candidates: [Candidate] = [
        Candidate(bundleID: "com.google.Chrome", name: "Google Chrome", privateFlag: "--incognito"),
        Candidate(bundleID: "org.mozilla.firefox", name: "Firefox", privateFlag: "--private-window"),
        Candidate(bundleID: "com.brave.Browser", name: "Brave", privateFlag: "--incognito"),
        Candidate(bundleID: "com.microsoft.edgemac", name: "Microsoft Edge", privateFlag: "--inprivate"),
        Candidate(bundleID: "org.chromium.Chromium", name: "Chromium", privateFlag: "--incognito"),
    ]

    public static let openTool = "/usr/bin/open"

    /// `installed` : identifiants de paquet installés ; `preferred` : navigateur par défaut. Le
    /// navigateur par défaut est pris s'il sait ouvrir une fenêtre privée, sinon le premier
    /// candidat installé, sinon le navigateur par défaut en fenêtre normale.
    public static func launch(url: URL, installed: Set<String>, preferred: String? = nil) -> BrowserLaunch {
        let usable = candidates.filter { installed.contains($0.bundleID) }
        let chosen = usable.first(where: { $0.bundleID == preferred }) ?? usable.first
        guard let chosen else {
            return BrowserLaunch(executable: openTool, arguments: [url.absoluteString], browserName: nil, isPrivate: false)
        }
        return BrowserLaunch(executable: openTool,
                             arguments: ["-n", "-b", chosen.bundleID, "--args", chosen.privateFlag, url.absoluteString],
                             browserName: chosen.name, isPrivate: true)
    }

    /// Consigne affichée sous le lien.
    public static func notice(_ launch: BrowserLaunch, email: String) -> String {
        if launch.isPrivate, let name = launch.browserName {
            return "Fenêtre privée ouverte dans \(name) : connectez-vous avec \(email), puis autorisez."
        }
        return "Aucun navigateur à fenêtre privée trouvé (Chrome, Firefox, Brave, Edge) : le lien s'ouvre dans le "
            + "navigateur par défaut. Connectez-vous avec \(email) ; si un autre compte est connecté sur claude.ai, "
            + "déconnectez-le d'abord ou copiez le lien dans une fenêtre privée."
    }
}

// MARK: - Diagnostic de l'emplacement

/// Identifiants lus dans un emplacement de session (faits non secrets).
public enum SessionCredentialState: Sendable, Equatable {
    /// Aucune entrée : jamais connecté, ou déconnecté.
    case absent
    /// Entrée sans refresh token ou jeton vide : login mort.
    case noRefreshToken
    case present(refreshTokenExpiresAt: Date?)
    /// Lecture en échec : rien n'est conclu.
    case unreadable

    public init(_ result: Result<OAuthCredentials, AccountError>) {
        switch result {
        case .success(let credentials):
            self = credentials.hasRefreshToken ? .present(refreshTokenExpiresAt: credentials.refreshTokenExpiresAt) : .noRefreshToken
        case .failure(.credentialsNotFound): self = .absent
        case .failure(.loginRequired): self = .noRefreshToken
        case .failure: self = .unreadable
        }
    }
}

/// État d'un emplacement de session au regard du compte qu'il devrait contenir.
public enum SessionSlotState: Sendable, Equatable {
    case ok
    /// Identité inconnue (jeton expiré, réseau, lecture en échec) : rien à signaler.
    case unknown
    case missingDir
    case noCredentials
    /// Connexion terminée : `refreshTokenExpiresAt` est passé.
    case expired
    /// L'emplacement contient un autre compte suivi.
    case wrongTrackedAccount(found: String)
    /// L'emplacement contient un compte que l'app ne suit pas.
    case untrackedAccount(found: String)
}

/// Problème signalé pour un emplacement, avec les gestes proposés.
public struct SessionSlotIssue: Sendable, Equatable {
    public var slug: String
    public var state: SessionSlotState
    /// E-mail du compte suivi sous ce slug, s'il y en a un.
    public var expectedEmail: String?
    public var message: String
    /// Libellé du bouton qui relance le login dans l'emplacement (« Réparer » ou « Connecter ») ;
    /// nil sans e-mail attendu.
    public var repairTitle: String?
    /// E-mail à suivre (« Suivre ce compte »), pour un compte non suivi.
    public var followEmail: String?

    public init(slug: String, state: SessionSlotState, expectedEmail: String?, message: String,
                repairTitle: String?, followEmail: String?) {
        self.slug = slug
        self.state = state
        self.expectedEmail = expectedEmail
        self.message = message
        self.repairTitle = repairTitle
        self.followEmail = followEmail
    }
}

public enum SessionSlotDiagnosis {
    /// `expectedEmail` : e-mail du compte suivi sous ce slug ; `found` : profil du compte présent
    /// (nil s'il n'a pas pu être lu) ; `trackedEmails` : e-mails de tous les comptes suivis.
    public static func diagnose(slug: String, expectedEmail: String?, dirExists: Bool,
                                credentials: SessionCredentialState, found: OAuthProfile?,
                                trackedEmails: [String], now: Date) -> SessionSlotState {
        guard dirExists else { return .missingDir }
        switch credentials {
        case .absent, .noRefreshToken: return .noCredentials
        case .unreadable: return .unknown
        case .present(let refreshExpiry):
            if let found {
                let tracked = trackedEmails.contains { EmailIdentity.same($0, found.email) }
                if let expectedEmail, !expectedEmail.isEmpty {
                    if !EmailIdentity.same(expectedEmail, found.email) {
                        return tracked ? .wrongTrackedAccount(found: found.email) : .untrackedAccount(found: found.email)
                    }
                } else if !tracked {
                    return .untrackedAccount(found: found.email)
                } else if Slug.make(found.email) != slug {
                    return .wrongTrackedAccount(found: found.email)
                }
            }
            if let refreshExpiry, refreshExpiry <= now { return .expired }
            return found == nil ? .unknown : .ok
        }
    }

    /// Problème à afficher, nil quand tout va bien ou que rien n'est sûr. `active` : emplacement
    /// nommé par `~/.claude-usage/active` (sinon, emplacement d'un compte choisi à la bascule).
    public static func issue(slug: String, state: SessionSlotState, expectedEmail: String?, active: Bool) -> SessionSlotIssue? {
        let place = active ? "L'emplacement actif « \(slug) »" : "L'emplacement « \(slug) »"
        let expected = expectedEmail.flatMap { $0.isEmpty ? nil : $0 }
        let message: String
        var repair = "Connecter"
        var follow: String?
        switch state {
        case .ok, .unknown:
            return nil
        case .missingDir:
            message = "\(place) n'existe pas encore" + (expected.map { " : connectez \($0) pour le créer." } ?? ".")
        case .noCredentials:
            message = "\(place) n'a aucune connexion Claude (jamais connecté ou déconnecté)."
        case .expired:
            message = "La connexion de \(active ? "l'emplacement actif" : "l'emplacement") « \(slug) » a expiré"
                + (expected.map { " : reconnectez \($0)." } ?? ".")
        case .wrongTrackedAccount(let found):
            repair = "Réparer"
            message = "\(place) contient \(found)" + (expected.map { ", pas \($0)." } ?? ".")
        case .untrackedAccount(let found):
            repair = "Réparer"
            follow = found
            message = "\(place) contient \(found), compte non suivi" + (expected.map { ", pas \($0)." } ?? ".")
        }
        return SessionSlotIssue(slug: slug, state: state, expectedEmail: expected, message: message,
                                repairTitle: expected == nil ? nil : repair, followEmail: follow)
    }
}

// MARK: - Vérification après « Réparer »

public enum SessionRepairVerdict: Sendable, Equatable {
    case repaired(OAuthProfile)
    /// Un vrai login a connecté un autre compte : l'emplacement est laissé tel quel, la décision
    /// revient à l'utilisateur.
    case wrongAccount(actual: String)
    /// Changement non concluant (renouvellement par une session ouverte sur l'emplacement) :
    /// le login continue.
    case keepWaiting
}

public enum SessionRepair {
    /// `outcome` : verdict du changement de l'entrée ; `loginExited` : `claude auth login` est
    /// terminé, donc le changement vient de lui. Un autre compte n'est conclu que sur un vrai
    /// login : une session ouverte sur l'emplacement peut renouveler l'ancien compte pendant
    /// l'attente.
    public static func decide(expected: String, profile: OAuthProfile, outcome: LoginOutcome, loginExited: Bool) -> SessionRepairVerdict {
        if EmailIdentity.same(expected, profile.email) { return .repaired(profile) }
        if outcome == .loggedIn || loginExited { return .wrongAccount(actual: profile.email) }
        return .keepWaiting
    }

    public static func wrongAccountMessage(expected: String, actual: String) -> String {
        "Vous vous êtes connecté avec \(actual) au lieu de \(expected) : déconnectez \(actual) dans la fenêtre privée "
            + "et recommencez. L'emplacement de session contient maintenant \(actual) ; QuotaBar n'y touche pas."
    }

    public static func successMessage(email: String, slug: String) -> String {
        "Emplacement « \(slug) » réparé : \(email). Les sessions Claude Code déjà ouvertes gardent l'ancien compte : relancez-les."
    }
}
