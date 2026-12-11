import Foundation
import Testing
@testable import QuotaCore

// Fixtures fictives uniquement : aucun vrai jeton, aucune vraie adresse.
private let usageRoot = "/Users/test/.claude-usage"
private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let expected = "contact@example.com"
private let other = "other@example.com"
private let stranger = "stranger@example.org"
private let tracked = [expected, other]

// MARK: - Emplacement de session

@Test func sessionSlotGuardAcceptsOnlyDirectChildren() {
    let dir = SessionSlot.dir(slug: "contact-example-com", usageRoot: usageRoot)
    #expect(dir == "/Users/test/.claude-usage/contact-example-com")
    #expect(SessionSlot.isSessionSlot(dir, usageRoot: usageRoot))
    #expect(!SessionSlot.isSessionSlot(usageRoot, usageRoot: usageRoot))
    #expect(!SessionSlot.isSessionSlot(usageRoot + "/active", usageRoot: usageRoot))
    #expect(!SessionSlot.isSessionSlot(usageRoot + "/.hidden", usageRoot: usageRoot))
    #expect(!SessionSlot.isSessionSlot(dir + "/nested", usageRoot: usageRoot))
    #expect(!SessionSlot.isSessionSlot(dir + "/../../.claude", usageRoot: usageRoot))
    #expect(!SessionSlot.isSessionSlot("/Users/test/Library/Application Support/QuotaBar/slots/x", usageRoot: usageRoot))
}

@Test func sessionSlotEnvironmentMatchesSuperClaude() {
    let dir = SessionSlot.dir(slug: "contact-example-com", usageRoot: usageRoot)
    let base = ["HOME": "/Users/test", "ANTHROPIC_API_KEY": "x", "ANTHROPIC_BASE_URL": "y",
                "CLAUDE_CODE_OAUTH_TOKEN": "z", "CLAUDE_CONFIG_DIR": "/Users/test/.claude-other",
                "CLAUDE_SECURESTORAGE_CONFIG_DIR": "/Users/test/.claude-usage/other", "BROWSER": "firefox"]
    let env = SessionSlot.environment(base: base, dir: dir, path: "/usr/bin:/bin")
    #expect(env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] == dir)
    #expect(env["CLAUDE_CONFIG_DIR"] == nil)
    #expect(env["BROWSER"] == "/usr/bin/true")
    #expect(env["DISABLE_AUTOUPDATER"] == "1")
    #expect(env["PATH"] == "/usr/bin:/bin")
    #expect(env["HOME"] == "/Users/test")
    #expect(!env.keys.contains { $0.hasPrefix("ANTHROPIC_") })
    #expect(env["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
    // Même service trousseau que celui de la session.
    #expect(SessionSlot.service(forDir: dir) == KeychainNaming.service(forSecureStorageDir: dir))
}

@Test func privateSlotEnvironmentAlsoDisablesTheBrowser() {
    let env = PrivateSlot.environment(base: ["BROWSER": "firefox"], dir: "/tmp/slot", path: nil)
    #expect(env["BROWSER"] == SessionSlot.noOpBrowser)
}

// MARK: - Lien d'autorisation

/// Sortie de `claude auth login` telle qu'elle arrive par un tube : lien dans un hyperlien OSC 8,
/// couleurs ANSI, valeurs fictives.
private let rawLoginOutput =
    "Opening browser to sign in\u{2026}\n"
    + "\u{1B}[2mIf the browser didn't open, visit:\u{1B}[22m\n"
    + "\u{1B}]8;;https://claude.ai/oauth/authorize?code=true&client_id=abc&response_type=code"
    + "&redirect_uri=http%3A%2F%2Flocalhost%3A54545%2Fcallback&scope=user%3Aprofile&state=fake-state"
    + "&login_hint=contact%40example.com\u{07}"
    + "\u{1B}[36mhttps://claude.ai/oauth/authorize?code=true&client_id=abc&response_type=code"
    + "&redirect_uri=http%3A%2F%2Flocalhost%3A54545%2Fcallback&scope=user%3Aprofile&state=fake-state"
    + "&login_hint=contact%40example.com\u{1B}[39m"
    + "\u{1B}]8;;\u{07}\n"
    + "Paste code here if prompted > "

@Test func authorizeURLIsExtractedFromOSC8AndANSI() throws {
    let url = try #require(LoginURL.authorizeURL(in: rawLoginOutput))
    #expect(url.host == "claude.ai")
    #expect(url.path == "/oauth/authorize")
    #expect(!url.absoluteString.contains("\u{1B}"))
    #expect(!url.absoluteString.contains("\u{07}"))
    #expect(LoginURL.loginHint(url) == "contact@example.com")
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    #expect(query.first(where: { $0.name == "state" })?.value == "fake-state")
}

@Test func authorizeURLWithStringTerminatorAndClaudeCom() throws {
    let text = "visit:\n\u{1B}]8;;https://claude.com/cai/oauth/authorize?x=1&login_hint=a%40example.com\u{1B}\\link\u{1B}]8;;\u{1B}\\\n"
    // Le texte visible de l'hyperlien n'est pas une URL : celle des paramètres OSC 8 est retirée
    // avec la séquence, il n'en reste donc rien.
    #expect(LoginURL.authorizeURL(in: text) == nil)
    let visible = "(https://claude.com/cai/oauth/authorize?x=1&login_hint=a%40example.com)."
    let url = try #require(LoginURL.authorizeURL(in: visible))
    #expect(url.host == "claude.com")
    #expect(LoginURL.loginHint(url) == "a@example.com")
}

@Test func authorizeURLIgnoresOtherLinksAndPartialOutput() {
    #expect(LoginURL.authorizeURL(in: "Opening browser to sign in…\n") == nil)
    #expect(LoginURL.authorizeURL(in: "https://evil.example.com/oauth/authorize?x=1") == nil)
    #expect(LoginURL.authorizeURL(in: "http://claude.ai/oauth/authorize?x=1") == nil)
    #expect(LoginURL.authorizeURL(in: "https://claude.ai.example.com/oauth/authorize?x=1") == nil)
    #expect(LoginURL.authorizeURL(in: "https://claude.ai/settings") == nil)
    #expect(LoginURL.stripEscapes("\u{1B}[1;31mrouge\u{1B}[0m") == "rouge")
}

// MARK: - Fenêtre privée

private let link = URL(string: "https://claude.ai/oauth/authorize?login_hint=contact%40example.com")!

@Test func browserChoiceForEachInstalledSet() {
    let chrome = PrivateBrowser.launch(url: link, installed: ["com.google.Chrome", "org.mozilla.firefox", "com.apple.Safari"])
    #expect(chrome == BrowserLaunch(executable: "/usr/bin/open",
                                    arguments: ["-n", "-b", "com.google.Chrome", "--args", "--incognito", link.absoluteString],
                                    browserName: "Google Chrome", isPrivate: true))

    let firefox = PrivateBrowser.launch(url: link, installed: ["org.mozilla.firefox", "com.apple.Safari"])
    #expect(firefox.arguments == ["-n", "-b", "org.mozilla.firefox", "--args", "--private-window", link.absoluteString])
    #expect(firefox.isPrivate)

    let brave = PrivateBrowser.launch(url: link, installed: ["com.brave.Browser"])
    #expect(brave.arguments.contains("--incognito"))
    #expect(brave.browserName == "Brave")

    let edge = PrivateBrowser.launch(url: link, installed: ["com.microsoft.edgemac"])
    #expect(edge.arguments.contains("--inprivate"))

    let chromium = PrivateBrowser.launch(url: link, installed: ["org.chromium.Chromium"])
    #expect(chromium.browserName == "Chromium")

    // Le navigateur par défaut l'emporte s'il sait ouvrir une fenêtre privée.
    let preferred = PrivateBrowser.launch(url: link, installed: ["com.google.Chrome", "org.mozilla.firefox"],
                                          preferred: "org.mozilla.firefox")
    #expect(preferred.browserName == "Firefox")
    // Safari par défaut : un autre navigateur installé est préféré pour la fenêtre privée.
    let safariDefault = PrivateBrowser.launch(url: link, installed: ["com.apple.Safari", "com.brave.Browser"],
                                              preferred: "com.apple.Safari")
    #expect(safariDefault.browserName == "Brave")
}

@Test func browserFallbackIsTheDefaultBrowserWithANotice() {
    let safari = PrivateBrowser.launch(url: link, installed: ["com.apple.Safari"], preferred: "com.apple.Safari")
    #expect(safari == BrowserLaunch(executable: "/usr/bin/open", arguments: [link.absoluteString], browserName: nil, isPrivate: false))
    #expect(PrivateBrowser.launch(url: link, installed: []).isPrivate == false)
    let notice = PrivateBrowser.notice(safari, email: expected)
    #expect(notice.contains(expected))
    #expect(notice.contains("navigateur par défaut"))
    let privateNotice = PrivateBrowser.notice(PrivateBrowser.launch(url: link, installed: ["com.google.Chrome"]), email: expected)
    #expect(privateNotice.contains("Google Chrome"))
    #expect(privateNotice.contains(expected))
}

// MARK: - Diagnostic de l'emplacement

private func diagnose(expected exp: String? = expected, dirExists: Bool = true,
                      credentials: SessionCredentialState = .present(refreshTokenExpiresAt: nil),
                      found: String? = expected, slug: String = "contact-example-com") -> SessionSlotState {
    SessionSlotDiagnosis.diagnose(slug: slug, expectedEmail: exp, dirExists: dirExists, credentials: credentials,
                                  found: found.map { OAuthProfile(email: $0, uuid: nil) }, trackedEmails: tracked, now: now)
}

@Test func diagnosisCoversEveryState() {
    #expect(diagnose() == .ok)
    #expect(diagnose(found: "CONTACT@example.com ") == .ok)
    #expect(diagnose(found: other) == .wrongTrackedAccount(found: other))
    #expect(diagnose(found: stranger) == .untrackedAccount(found: stranger))
    #expect(diagnose(dirExists: false) == .missingDir)
    #expect(diagnose(dirExists: false, credentials: .absent, found: nil) == .missingDir)
    #expect(diagnose(credentials: .absent, found: nil) == .noCredentials)
    #expect(diagnose(credentials: .noRefreshToken, found: nil) == .noCredentials)
    #expect(diagnose(credentials: .present(refreshTokenExpiresAt: now.addingTimeInterval(-1)), found: nil) == .expired)
    #expect(diagnose(credentials: .present(refreshTokenExpiresAt: now), found: expected) == .expired)
    #expect(diagnose(credentials: .present(refreshTokenExpiresAt: now.addingTimeInterval(3600)), found: expected) == .ok)
    // Mauvais compte et connexion expirée : le mauvais compte est le plus parlant.
    #expect(diagnose(credentials: .present(refreshTokenExpiresAt: now.addingTimeInterval(-1)), found: other)
            == .wrongTrackedAccount(found: other))
    // Identité inconnue (jeton d'accès expiré, réseau) ou lecture en échec : rien n'est affirmé.
    #expect(diagnose(found: nil) == .unknown)
    #expect(diagnose(credentials: .unreadable, found: nil) == .unknown)
}

@Test func diagnosisWithoutTrackedAccountForTheSlug() {
    #expect(diagnose(expected: nil, found: stranger, slug: "stranger-example-org") == .untrackedAccount(found: stranger))
    #expect(diagnose(expected: nil, found: other, slug: "other-example-com") == .ok)
    #expect(diagnose(expected: nil, found: other, slug: "contact-example-com") == .wrongTrackedAccount(found: other))
}

@Test func credentialStateFromKeychainRead() {
    let live = OAuthCredentials(accessToken: "fake", expiresAt: nil, subscriptionType: nil, rateLimitTier: nil,
                                hasRefreshToken: true, refreshTokenExpiresAt: now)
    #expect(SessionCredentialState(.success(live)) == .present(refreshTokenExpiresAt: now))
    let dead = OAuthCredentials(accessToken: "fake", expiresAt: nil, subscriptionType: nil, rateLimitTier: nil, hasRefreshToken: false)
    #expect(SessionCredentialState(.success(dead)) == .noRefreshToken)
    #expect(SessionCredentialState(.failure(.credentialsNotFound)) == .absent)
    #expect(SessionCredentialState(.failure(.loginRequired)) == .noRefreshToken)
    #expect(SessionCredentialState(.failure(.keychainDenied)) == .unreadable)
}

@Test func issueMessagesAndActions() throws {
    let slug = "contact-example-com"
    #expect(SessionSlotDiagnosis.issue(slug: slug, state: .ok, expectedEmail: expected, active: true) == nil)
    #expect(SessionSlotDiagnosis.issue(slug: slug, state: .unknown, expectedEmail: expected, active: true) == nil)

    let wrong = try #require(SessionSlotDiagnosis.issue(slug: slug, state: .wrongTrackedAccount(found: other),
                                                         expectedEmail: expected, active: true))
    #expect(wrong.message == "L'emplacement actif « contact-example-com » contient other@example.com, pas contact@example.com.")
    #expect(wrong.repairTitle == "Réparer")
    #expect(wrong.followEmail == nil)

    let untracked = try #require(SessionSlotDiagnosis.issue(slug: slug, state: .untrackedAccount(found: stranger),
                                                             expectedEmail: expected, active: true))
    #expect(untracked.repairTitle == "Réparer")
    #expect(untracked.followEmail == stranger)
    #expect(untracked.message.contains("non suivi"))

    for state in [SessionSlotState.missingDir, .noCredentials, .expired] {
        let issue = try #require(SessionSlotDiagnosis.issue(slug: slug, state: state, expectedEmail: expected, active: true))
        #expect(issue.repairTitle == "Connecter")
        #expect(issue.message.contains(slug))
    }
    #expect(SessionSlotDiagnosis.issue(slug: slug, state: .expired, expectedEmail: expected, active: true)?.message
            == "La connexion de l'emplacement actif « contact-example-com » a expiré : reconnectez contact@example.com.")

    // Emplacement choisi à la bascule (pas encore actif).
    let picked = try #require(SessionSlotDiagnosis.issue(slug: slug, state: .wrongTrackedAccount(found: other),
                                                          expectedEmail: expected, active: false))
    #expect(picked.message.hasPrefix("L'emplacement « contact-example-com »"))

    // Sans compte suivi sous ce slug : pas de réparation possible (aucun e-mail à demander).
    let orphan = try #require(SessionSlotDiagnosis.issue(slug: "x", state: .untrackedAccount(found: stranger),
                                                          expectedEmail: nil, active: true))
    #expect(orphan.repairTitle == nil)
    #expect(orphan.followEmail == stranger)
}

// MARK: - Vérification après « Réparer »

@Test func repairVerdict() {
    let good = OAuthProfile(email: "Contact@Example.com", uuid: "u-1")
    let bad = OAuthProfile(email: other, uuid: "u-2")
    #expect(SessionRepair.decide(expected: expected, profile: good, outcome: .renewedOnly, loginExited: false) == .repaired(good))
    #expect(SessionRepair.decide(expected: expected, profile: good, outcome: .loggedIn, loginExited: true) == .repaired(good))
    // Un vrai login de l'autre compte : échec explicite.
    #expect(SessionRepair.decide(expected: expected, profile: bad, outcome: .loggedIn, loginExited: false) == .wrongAccount(actual: other))
    #expect(SessionRepair.decide(expected: expected, profile: bad, outcome: .renewedOnly, loginExited: true) == .wrongAccount(actual: other))
    #expect(SessionRepair.decide(expected: expected, profile: bad, outcome: .updated, loginExited: true) == .wrongAccount(actual: other))
    // Une session ouverte a seulement renouvelé l'ancien compte : le login continue.
    #expect(SessionRepair.decide(expected: expected, profile: bad, outcome: .renewedOnly, loginExited: false) == .keepWaiting)
    #expect(SessionRepair.decide(expected: expected, profile: bad, outcome: .updated, loginExited: false) == .keepWaiting)

    let message = SessionRepair.wrongAccountMessage(expected: expected, actual: other)
    #expect(message.contains("avec other@example.com au lieu de contact@example.com"))
    #expect(message.contains("fenêtre privée"))
    #expect(SessionRepair.successMessage(email: expected, slug: "contact-example-com").contains("relancez"))
}

// MARK: - Navigateur de `claude`

@Test func browserEnvironmentUsesTheCaptureScriptOrTheMuteBrowser() {
    let base = SessionSlot.environment(base: [:], dir: "/Users/test/.claude-usage/x", path: nil)
    let captured = LoginBrowser.environment(base, helper: "/tmp/helper.sh", file: "/tmp/link.txt")
    #expect(captured["BROWSER"] == "/tmp/helper.sh")
    #expect(captured[LoginBrowser.fileVariable] == "/tmp/link.txt")
    #expect(captured["CLAUDE_SECURESTORAGE_CONFIG_DIR"] == "/Users/test/.claude-usage/x")
    let mute = LoginBrowser.environment(captured, helper: nil, file: nil)
    #expect(mute["BROWSER"] == "/usr/bin/true")
    #expect(mute[LoginBrowser.fileVariable] == nil)
}

@Test func capturedURLAcceptsOnlyAClaudeAuthorizeLink() throws {
    let automatic = "https://claude.com/cai/oauth/authorize?code=true&client_id=abc&redirect_uri=http%3A%2F%2Flocalhost%3A49668%2Fcallback"
        + "&state=fake&login_hint=contact%40example.com\n"
    let url = try #require(LoginBrowser.capturedURL(automatic))
    #expect(url.host == "claude.com")
    #expect(LoginURL.loginHint(url) == "contact@example.com")
    #expect(LoginBrowser.capturedURL("") == nil)
    // Écriture en cours (pas encore de saut de ligne final).
    #expect(LoginBrowser.capturedURL(String(automatic.dropLast())) == nil)
    #expect(LoginBrowser.capturedURL("https://example.com/oauth/authorize\n") == nil)
    #expect(LoginBrowser.capturedURL("file:///etc/passwd\n") == nil)
}

@Test func captureScriptWritesItsFirstArgumentToThePrivateFile() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quotabar-capture-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let script = dir.appendingPathComponent("capture.sh")
    try LoginBrowser.captureScript.write(to: script, atomically: true, encoding: .utf8)
    let file = dir.appendingPathComponent("link.txt")
    let link = "https://claude.com/cai/oauth/authorize?state=fake&login_hint=contact%40example.com"

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [script.path, link]
    process.environment = [LoginBrowser.fileVariable: file.path]
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    let written = try String(contentsOf: file, encoding: .utf8)
    #expect(LoginBrowser.capturedURL(written)?.absoluteString == link)
    let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    #expect(permissions == 0o600)

    // Sans fichier désigné, le script ne fait rien et réussit.
    let silent = Process()
    silent.executableURL = URL(fileURLWithPath: "/bin/sh")
    silent.arguments = [script.path, link]
    silent.environment = [:]
    try silent.run()
    silent.waitUntilExit()
    #expect(silent.terminationStatus == 0)
}
