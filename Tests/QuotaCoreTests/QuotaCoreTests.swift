import Foundation
import Testing
@testable import QuotaCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Test func versionIsSet() {
    #expect(!QuotaCore.version.isEmpty)
}

// MARK: - Fixtures (reprises de status-line/internal/adapter/usage/response_internal_test.go)

/// Forfait sans hebdo global : seaux historiques à null, hebdo seulement dans limits[], scopé modèle.
let noWeeklyPlan = """
{
  "five_hour": {"utilization": 15.0, "resets_at": "2026-09-18T22:30:00.555838+00:00"},
  "seven_day": null,
  "seven_day_opus": null,
  "nimbus_quill": {"utilization": 0.0, "resets_at": null},
  "extra_usage": {"is_enabled": false, "monthly_limit": 100, "used_credits": 0.0,
                  "utilization": 0.0, "currency": "USD", "decimal_places": 2},
  "limits": [
    {"kind": "session", "group": "session", "percent": 15, "severity": "normal",
     "resets_at": "2026-09-18T22:30:00.555838+00:00", "scope": null, "is_active": true},
    {"kind": "weekly_scoped", "group": "weekly", "percent": 13, "severity": "normal",
     "resets_at": "2026-09-19T15:59:59.556013+00:00",
     "scope": {"model": {"id": null, "display_name": "Fable"}}, "is_active": false}
  ]
}
"""

/// Forfait avec hebdo global, dans limits[] et dans les seaux historiques.
let weeklyPlan = """
{
  "five_hour": {"utilization": 42.0, "resets_at": "2026-09-18T22:30:00Z"},
  "seven_day": {"utilization": 61.0, "resets_at": "2026-09-21T15:59:59Z"},
  "extra_usage": {"is_enabled": true, "monthly_limit": 5000, "used_credits": 1250.0,
                  "utilization": 25.0, "currency": "USD", "decimal_places": 2},
  "limits": [
    {"kind": "session", "group": "session", "percent": 42,
     "resets_at": "2026-09-18T22:30:00Z", "is_active": true},
    {"kind": "weekly", "group": "weekly", "percent": 61,
     "resets_at": "2026-09-21T15:59:59Z", "scope": null, "is_active": true}
  ]
}
"""

/// Ancienne forme, sans limits[].
let legacyOnly = """
{
  "five_hour": {"utilization": 30.0, "resets_at": "2026-09-18T22:30:00Z"},
  "seven_day": {"utilization": 55.0, "resets_at": "2026-09-21T15:59:59Z"},
  "seven_day_opus": {"utilization": 12.5, "resets_at": "2026-09-21T15:59:59Z"},
  "seven_day_sonnet": null
}
"""

func decode(_ raw: String) throws -> UsageSnapshot {
    try UsageDecoder.decode(Data(raw.utf8))
}

// MARK: - Décodeur

@Test func noWeeklyPlanKeepsSessionAndScopedOnly() throws {
    let snapshot = try decode(noWeeklyPlan)
    #expect(snapshot.session?.percent == 15)
    // Un forfait sans hebdo global n'en expose aucun, pas un hebdo à 0 %.
    #expect(snapshot.weekly == nil)
    #expect(snapshot.scoped.count == 1)
    #expect(snapshot.scoped.first?.label == "fable")
    #expect(snapshot.scoped.first?.percent == 13)
    #expect(snapshot.scoped.first?.isActive == false)
    // Crédits désactivés : rien à afficher.
    #expect(snapshot.extra == nil)
}

@Test func weeklyPlanExposesBoth() throws {
    let snapshot = try decode(weeklyPlan)
    #expect(snapshot.session?.percent == 42)
    #expect(snapshot.weekly?.percent == 61)
    #expect(snapshot.scoped.isEmpty)
    #expect(snapshot.extra?.usedMinor == 1250)
    #expect(snapshot.extra?.limitMinor == 5000)
    #expect(snapshot.worstPercent == 61)
}

@Test func legacyOnlyFallsBackToBuckets() throws {
    let snapshot = try decode(legacyOnly)
    #expect(snapshot.session?.percent == 30)
    #expect(snapshot.weekly?.percent == 55)
    #expect(snapshot.scoped.map(\.label) == ["opus"])
    #expect(snapshot.scoped.first?.percent == 12.5)
}

@Test func emptyPayloadYieldsNoQuota() throws {
    let snapshot = try decode("{}")
    #expect(snapshot.isEmpty)
    #expect(snapshot.worstPercent == nil)
    #expect(snapshot.extra == nil)
}

@Test func absentIsNotZero() throws {
    // seven_day null, pas de limits hebdo : l'hebdo doit être absent, jamais 0 %.
    let snapshot = try decode(#"{"five_hour": {"utilization": 7, "resets_at": null}, "seven_day": null}"#)
    #expect(snapshot.weekly == nil)
    #expect(snapshot.session?.percent == 7)
    #expect(snapshot.session?.resetsAt == nil)
    #expect(!snapshot.windows.contains { $0.kind == .weekly })
}

@Test func unknownKeysAndWrongTypesAreTolerated() throws {
    let raw = """
    {"brand_new": {"x": [1, 2]}, "five_hour": "oops",
     "limits": [{"kind": "session", "group": "session", "percent": "NaN"},
                {"kind": "weekly", "group": "weekly", "percent": 9, "resets_at": 12},
                "not-an-object"]}
    """
    let snapshot = try decode(raw)
    #expect(snapshot.session == nil)
    #expect(snapshot.weekly?.percent == 9)
    #expect(snapshot.weekly?.resetsAt == nil)
}

@Test func nonObjectPayloadThrows() {
    #expect(throws: UsageDecodingError.notAJSONObject) { try decode("[1,2]") }
    #expect(throws: UsageDecodingError.notAJSONObject) { try decode("not json") }
}

@Test func scopeLabelFallbacks() {
    #expect(UsageDecoder.scopeLabel(["model": ["id": "id", "display_name": "Opus"]]) == "opus")
    #expect(UsageDecoder.scopeLabel(["model": ["id": "claude-Fable-5"]]) == "claude-fable-5")
    #expect(UsageDecoder.scopeLabel(nil) == "model")
    #expect(UsageDecoder.scopeLabel([String: Any]()) == "model")
}

// MARK: - RFC 3339

@Test func rfc3339WithMicroseconds() throws {
    let date = try #require(RFC3339.parse("2026-09-18T22:30:00.555838+00:00"))
    let whole = try #require(RFC3339.parse("2026-09-18T22:30:00Z"))
    #expect(abs(date.timeIntervalSince(whole) - 0.555838) < 0.000_01)
}

@Test func rfc3339Offsets() throws {
    let paris = try #require(RFC3339.parse("2026-09-19T00:30:00+02:00"))
    let utc = try #require(RFC3339.parse("2026-09-18T22:30:00Z"))
    #expect(paris == utc)
    #expect(RFC3339.parse("2026-09-18T22:30:00.123456789Z") != nil)
    #expect(RFC3339.parse("garbage") == nil)
    #expect(RFC3339.parse("") == nil)
}

// MARK: - Nom d'entrée trousseau

@Test func keychainServiceHashForDefaultClaudeDir() {
    let service = KeychainNaming.service(forConfigDir: "/Users/alice/.claude", home: "/Users/alice")
    #expect(service == "Claude Code-credentials-5ac5e874")
}

@Test func keychainServiceNormalizesPath() {
    let home = "/Users/alice"
    let expected = "Claude Code-credentials-5ac5e874"
    #expect(KeychainNaming.service(forConfigDir: "~/.claude", home: home) == expected)
    #expect(KeychainNaming.service(forConfigDir: "/Users/alice/.claude/", home: home) == expected)
    #expect(KeychainNaming.service(forConfigDir: "/Users/alice/x/../.claude", home: home) == expected)
}

@Test func keychainServiceNFC() {
    // « é » décomposé (e + U+0301) et composé doivent donner le même nom.
    let decomposed = "/Users/e\u{0301}lise/.claude"
    let composed = "/Users/\u{00E9}lise/.claude"
    #expect(KeychainNaming.service(forConfigDir: decomposed, home: "/") == KeychainNaming.service(forConfigDir: composed, home: "/"))
}

@Test func defaultDirHasBothCandidates() {
    let home = "/Users/alice"
    #expect(KeychainNaming.candidateServices(forConfigDir: "/Users/alice/.claude", home: home)
        == ["Claude Code-credentials-5ac5e874", "Claude Code-credentials"])
    #expect(KeychainNaming.candidateServices(forConfigDir: "/Users/alice/.claude-perso", home: home).count == 1)
}

@Test func sha256KnownVectors() {
    #expect(SHA256.hex([]) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    #expect(SHA256.hex(Array("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    let long = Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)
    #expect(SHA256.hex(long) == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
}

// MARK: - Identifiants

@Test func credentialsDecoding() throws {
    let raw = #"{"claudeAiOauth": {"accessToken": "sekret-xyz", "refreshToken": "r", "expiresAt": 1790000000000, "subscriptionType": "max", "rateLimitTier": "default_claude_max_20x", "scopes": ["user:profile"]}, "mcpOAuth": {}}"#
    let creds = try OAuthCredentialsDecoder.decode(Data(raw.utf8))
    #expect(creds.subscriptionType == "max")
    #expect(creds.hasRefreshToken)
    #expect(creds.expiresAt == Date(timeIntervalSince1970: 1_790_000_000))
    #expect(!creds.description.contains("sekret") && !String(reflecting: creds).contains("sekret"))
}

@Test func credentialsErrors() {
    #expect(throws: CredentialsDecodingError.missingOAuthBlock) { try OAuthCredentialsDecoder.decode(Data("{}".utf8)) }
    #expect(throws: CredentialsDecodingError.overflowNotSupported) { try OAuthCredentialsDecoder.decode(Data(#"{"keychainOverflow": "x"}"#.utf8)) }
    #expect(throws: CredentialsDecodingError.missingAccessToken) { try OAuthCredentialsDecoder.decode(Data(#"{"claudeAiOauth": {"accessToken": ""}}"#.utf8)) }
    let dead = try? OAuthCredentialsDecoder.decode(Data(#"{"claudeAiOauth": {"accessToken": "a", "refreshToken": ""}}"#.utf8))
    #expect(dead?.hasRefreshToken == false)
}

// MARK: - Backoff et planification

@Test func backoffDoublesAndCaps() {
    let backoff = Backoff(base: 60, cap: 30 * 60)
    #expect(backoff.delay(consecutiveFailures: 1) == 60)
    #expect(backoff.delay(consecutiveFailures: 2) == 120)
    #expect(backoff.delay(consecutiveFailures: 3) == 240)
    #expect(backoff.delay(consecutiveFailures: 6) == 1800)
    #expect(backoff.delay(consecutiveFailures: 50) == 1800)
}

@Test func backoffHonoursUsableRetryAfterOnly() {
    let backoff = Backoff(base: 60, cap: 30 * 60)
    #expect(backoff.delay(consecutiveFailures: 1, retryAfter: 0) == 60)
    #expect(backoff.delay(consecutiveFailures: 1, retryAfter: nil) == 60)
    #expect(backoff.delay(consecutiveFailures: 1, retryAfter: 300) == 300)
    #expect(backoff.delay(consecutiveFailures: 1, retryAfter: 99_999) == 1800)
}

@Test func planStaggersAccounts() {
    let plan = PollPlan(interval: 300)
    #expect(plan.staggerOffset(index: 0, count: 3) == 0)
    #expect(plan.staggerOffset(index: 1, count: 3) == 100)
    #expect(plan.staggerOffset(index: 2, count: 3) == 200)
    #expect(plan.staggerOffset(index: 0, count: 1) == 0)
}

@Test func failuresKeepLastGoodSnapshot() {
    let plan = PollPlan(interval: 300)
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    var state = AccountPollState()
    let snapshot = UsageSnapshot(session: QuotaWindow(kind: .session, label: "session", percent: 20, resetsAt: nil))
    state.recordSuccess(snapshot, at: t0)
    #expect(plan.nextDelay(after: state) == 300)

    state.recordFailure(.rateLimited(retryAfter: nil), at: t0.addingTimeInterval(300))
    #expect(plan.nextDelay(after: state) == 60)
    state.recordFailure(.rateLimited(retryAfter: 0), at: t0.addingTimeInterval(360))
    #expect(plan.nextDelay(after: state) == 120)
    state.recordFailure(.network("offline"), at: t0.addingTimeInterval(480))
    #expect(state.consecutiveRateLimits == 0)
    #expect(plan.nextDelay(after: state) == 300)

    // Le dernier bon état et son horodatage survivent aux échecs.
    #expect(state.lastGood == snapshot)
    #expect(state.lastGoodAt == t0)
    #expect(RelativeText.ago(from: state.lastGoodAt!, now: t0.addingTimeInterval(480)) == "il y a 8 min")

    state.recordSuccess(snapshot, at: t0.addingTimeInterval(600))
    #expect(state.lastError == nil)
}

@Test func relativeTexts() {
    let now = Date(timeIntervalSince1970: 2_000_000)
    #expect(RelativeText.ago(from: now.addingTimeInterval(-10), now: now) == "à l'instant")
    #expect(RelativeText.ago(from: now.addingTimeInterval(-3 * 3600), now: now) == "il y a 3 h")
    #expect(RelativeText.countdown(to: now.addingTimeInterval(125 * 60), now: now) == "2 h 05")
    #expect(RelativeText.countdown(to: now.addingTimeInterval(45 * 60), now: now) == "45 min")
    #expect(RelativeText.countdown(to: now.addingTimeInterval(3 * 86400 + 4 * 3600), now: now) == "3 j 4 h")
    #expect(RelativeText.countdown(to: now.addingTimeInterval(-5), now: now) == "maintenant")
}

// MARK: - Client d'usage

struct FakeTransport: HTTPTransport {
    let status: Int
    let body: String
    let headers: [String: String]

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        return (Data(body.utf8), response)
    }
}

@Test func clientMapsStatuses() async {
    let ok = await UsageClient(transport: FakeTransport(status: 200, body: weeklyPlan, headers: [:])).fetch(token: "test-token")
    #expect((try? ok.get())?.weekly?.percent == 61)

    let limited = await UsageClient(transport: FakeTransport(status: 429, body: "", headers: ["Retry-After": "0"])).fetch(token: "test-token")
    #expect(limited == .failure(.rateLimited(retryAfter: nil)))

    let limitedWithHeader = await UsageClient(transport: FakeTransport(status: 429, body: "", headers: ["Retry-After": "120"])).fetch(token: "test-token")
    #expect(limitedWithHeader == .failure(.rateLimited(retryAfter: 120)))

    let expired = await UsageClient(transport: FakeTransport(status: 401, body: "", headers: [:])).fetch(token: "test-token")
    #expect(expired == .failure(.unauthorized))

    let noScope = await UsageClient(transport: FakeTransport(status: 403, body: "", headers: [:])).fetch(token: "test-token")
    #expect(noScope == .failure(.forbidden))
}

// MARK: - Comptes

@Test func accountStoreRoundTrip() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quotabar-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = AccountStore(fileURL: dir.appendingPathComponent("accounts.json"))
    #expect(try store.load().isEmpty)
    let accounts = [
        AccountConfig(name: "Pro 200", slug: "pro-200", dir: "/Users/x/.claude", storage: .configDir),
        AccountConfig(name: "Perso 20", slug: "perso-20", dir: "/Users/x/.claude-usage/perso-20", storage: .secureStorageDir),
    ]
    try store.save(accounts)
    #expect(try store.load() == accounts)
}

@Test func discoveryLabels() {
    #expect(ConfigDirDiscovery.defaultLabel(for: "/Users/x/.claude") == "claude")
    #expect(ConfigDirDiscovery.defaultLabel(for: "/Users/x/.claude-perso") == "perso")
}

@Test func discoveryFindsClaudeDirs() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    for name in [".claude", ".claude-pro", ".claude-usage", "other"] {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    _ = FileManager.default.createFile(atPath: home.appendingPathComponent(".claude.json").path, contents: Data())
    let found = ConfigDirDiscovery.candidates(home: home.path).map { ($0 as NSString).lastPathComponent }
    #expect(found == [".claude", ".claude-pro"])
}

// MARK: - Comptes v2, slug, services trousseau

@Test func slugFolding() {
    #expect(Slug.make("Pro 200") == "pro-200")
    #expect(Slug.make("  Équipe  Démo !! ") == "equipe-demo")
    #expect(Slug.make("Kodflow/CI_bot") == "kodflow-ci-bot")
    #expect(Slug.make("***") == "compte")
    #expect(Slug.make(String(repeating: "a", count: 60)).count == 40)
    #expect(Slug.unique("Pro", taken: ["pro", "pro-2"]) == "pro-3")
    #expect(Slug.unique("Perso", taken: ["pro"]) == "perso")
}

@Test func secureStorageServiceHashesRawPath() {
    // sha256("/Users/alice/.claude")[:8] = 5ac5e874, la règle est la même que pour CLAUDE_CONFIG_DIR.
    #expect(KeychainNaming.service(forSecureStorageDir: "/Users/alice/.claude") == "Claude Code-credentials-5ac5e874")
    // Valeur vide : pas de suffixe, comme dans Claude Code.
    #expect(KeychainNaming.service(forSecureStorageDir: "") == "Claude Code-credentials")
    // Pas de normalisation de chemin : la barre finale change le hachage.
    #expect(KeychainNaming.service(forSecureStorageDir: "/Users/alice/.claude/") != "Claude Code-credentials-5ac5e874")
    // NFC appliqué.
    #expect(KeychainNaming.service(forSecureStorageDir: "/tmp/e\u{0301}") == KeychainNaming.service(forSecureStorageDir: "/tmp/\u{00e9}"))
}

@Test func accountServicesFollowStorageRule() {
    let home = "/Users/alice"
    let managed = AccountConfig(name: "Perso", slug: "perso", dir: "/Users/alice/.claude-usage/perso", storage: .secureStorageDir)
    #expect(managed.keychainServices(home: home) == [KeychainNaming.service(forSecureStorageDir: "/Users/alice/.claude-usage/perso")])
    #expect(managed.environmentKey == "CLAUDE_SECURESTORAGE_CONFIG_DIR")
    #expect(managed.isSwitchable(usageRoot: "/Users/alice/.claude-usage"))
    let imported = AccountConfig(name: "Principal", slug: "principal", dir: "/Users/alice/.claude", storage: .configDir)
    #expect(imported.keychainServices(home: home) == ["Claude Code-credentials-5ac5e874", "Claude Code-credentials"])
    #expect(imported.environmentKey == "CLAUDE_CONFIG_DIR")
    #expect(!imported.isSwitchable(usageRoot: "/Users/alice/.claude-usage"))
    #expect(KeychainNaming.defaultActiveService(home: home) == "Claude Code-credentials-5ac5e874")
}

@Test func accountStoreMigratesV1() throws {
    let v1 = """
    {"version": 1, "accounts": [
      {"id": "8CC62BE1-ABE1-4EE5-A53F-44D083C3CE83", "label": "Principal (~/.claude)", "configDir": "/Users/x/.claude"},
      {"id": "9CC62BE1-ABE1-4EE5-A53F-44D083C3CE83", "label": "Principal", "configDir": "/Users/x/.claude-b"}
    ]}
    """
    let (accounts, needsMigration) = try AccountStore.decode(Data(v1.utf8))
    #expect(needsMigration)
    #expect(accounts.count == 2)
    #expect(accounts[0].name == "Principal (~/.claude)")
    #expect(accounts[0].slug == "principal-claude")
    #expect(accounts[0].dir == "/Users/x/.claude")
    #expect(accounts[0].storage == .configDir)
    #expect(accounts[1].slug == "principal")
    #expect(accounts[0].id.uuidString == "8CC62BE1-ABE1-4EE5-A53F-44D083C3CE83")

    let dup = """
    {"version": 3, "accounts": [
      {"name": "A", "slug": "a", "dir": "/a", "storage": "secureStorageDir"},
      {"name": "A", "slug": "a", "dir": "/b", "storage": "secureStorageDir"}
    ]}
    """
    let (deduped, migrate2) = try AccountStore.decode(Data(dup.utf8))
    #expect(!migrate2)
    #expect(deduped.map(\.slug) == ["a", "a-2"])
}

@Test func activeFileAtomicWriteAndResolve() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    let file = ActiveAccountFile(usageRoot: root)
    #expect(file.read() == nil)
    try file.write("perso")
    #expect(file.read() == "perso")
    try file.write("pro")
    #expect(try String(contentsOf: file.fileURL, encoding: .utf8) == "pro\n")
    // Aucun fichier temporaire laissé derrière.
    #expect(try FileManager.default.contentsOfDirectory(atPath: root) == ["active"])

    let home = "/Users/alice"
    let principal = AccountConfig(name: "Principal", slug: "principal", dir: "/Users/alice/.claude", storage: .configDir)
    let pro = AccountConfig(name: "Pro", slug: "pro", dir: "/Users/alice/.claude-usage/pro", storage: .secureStorageDir)
    #expect(ActiveAccountResolver.resolve(accounts: [pro, principal], activeSlug: nil, home: home) == principal)
    #expect(ActiveAccountResolver.resolve(accounts: [pro, principal], activeSlug: "pro", home: home) == pro)
    #expect(ActiveAccountResolver.resolve(accounts: [pro, principal], activeSlug: "inconnu", home: home) == nil)
    // Identité connectée dans l'emplacement actif : elle prime, sans casse ; inconnue ou absente : slug.
    var gmail = principal
    gmail.email = "Someone@Example.com"
    #expect(ActiveAccountResolver.resolve(accounts: [pro, gmail], activeSlug: "pro", activeIdentityEmail: "someone@example.com", home: home) == gmail)
    #expect(ActiveAccountResolver.resolve(accounts: [pro, gmail], activeSlug: "pro", activeIdentityEmail: "autre@example.com", home: home) == pro)
    #expect(ActiveAccountResolver.resolve(accounts: [pro, gmail], activeSlug: "pro", activeIdentityEmail: nil, home: home) == pro)
    try file.clear()
    #expect(file.read() == nil)
}

// MARK: - Rythme

@Test func paceElapsedAndTone() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    // Session de 5 h, reset dans 3 h : 40 % du temps écoulé.
    let reset = now.addingTimeInterval(3 * 3600)
    let pace = Pace(percent: 55, resetsAt: reset, duration: 5 * 3600, now: now)
    #expect(abs(pace.elapsedPercent - 40) < 1e-9)
    #expect(abs(pace.delta - 15) < 1e-9)
    #expect(pace.tone == .orange)
    #expect(pace.start == now.addingTimeInterval(-2 * 3600))
    #expect(Pace(percent: 40, resetsAt: reset, duration: 5 * 3600, now: now).tone == .green)
    #expect(Pace(percent: 50, resetsAt: reset, duration: 5 * 3600, now: now).tone == .yellow)
    #expect(Pace(percent: 65, resetsAt: reset, duration: 5 * 3600, now: now).tone == .orange)
    #expect(Pace(percent: 66, resetsAt: reset, duration: 5 * 3600, now: now).tone == .red)
    // Bornes : reset passé → 100 % écoulé ; reset au-delà de la durée → 0 %.
    #expect(Pace(percent: 10, resetsAt: now.addingTimeInterval(-60), duration: 3600, now: now).elapsedFraction == 1)
    #expect(Pace(percent: 10, resetsAt: now.addingTimeInterval(7200), duration: 3600, now: now).elapsedFraction == 0)
}

@Test func paceWindowDurations() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(Pace.duration(of: .session) == 5 * 3600)
    #expect(Pace.duration(of: .weekly) == 7 * 86400)
    #expect(Pace.duration(of: .scoped) == 7 * 86400)
    // Hebdo, reset dans 3,5 j : 50 % écoulé.
    let weekly = QuotaWindow(kind: .weekly, label: "weekly", percent: 30, resetsAt: now.addingTimeInterval(3.5 * 86400))
    #expect(abs(Pace(window: weekly, now: now)!.elapsedPercent - 50) < 1e-9)
    #expect(Pace(window: QuotaWindow(kind: .session, label: "session", percent: 30, resetsAt: nil), now: now) == nil)
}

@Test func paceProjection() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let reset = now.addingTimeInterval(3 * 3600) // 2 h écoulées sur 5 h
    #expect(Pace(percent: 30, resetsAt: reset, duration: 5 * 3600, now: now).projection == .onPace)
    #expect(Pace(percent: 40, resetsAt: reset, duration: 5 * 3600, now: now).projectionText == "dans le rythme")
    // 50 % en 2 h → 25 %/h → les 50 % restants en 2 h.
    let ahead = Pace(percent: 50, resetsAt: reset, duration: 5 * 3600, now: now)
    #expect(ahead.projection == .exhaustsIn(2 * 3600))
    #expect(ahead.projectionText == "épuisé dans 2 h à ce rythme")
    // 96 % en 2 h → 4 % restants en 5 min.
    #expect(Pace(percent: 96, resetsAt: reset, duration: 5 * 3600, now: now).projectionText == "épuisé dans 5 min à ce rythme")
    #expect(Pace(percent: 100, resetsAt: reset, duration: 5 * 3600, now: now).projection == .exhausted)
    // Fenêtre à peine commencée : pas de division par zéro.
    if case .exhaustsIn(let s) = Pace(percent: 5, resetsAt: now.addingTimeInterval(5 * 3600), duration: 5 * 3600, now: now).projection {
        #expect(s.isFinite && s > 0)
    } else {
        Issue.record("projection attendue")
    }
}

@Test func accountUrgencyPicksWorstWindow() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let snapshot = UsageSnapshot(
        session: QuotaWindow(kind: .session, label: "session", percent: 72, resetsAt: now.addingTimeInterval(2.25 * 3600)), // 55 % écoulé, +17
        weekly: QuotaWindow(kind: .weekly, label: "weekly", percent: 61, resetsAt: now.addingTimeInterval(4.2 * 86400)) // 40 % écoulé, +21
    )
    let urgency = AccountUrgency(snapshot: snapshot, now: now)!
    #expect(urgency.percent == 61)
    #expect(urgency.tone == .orange)
    #expect(urgency.window?.kind == .weekly)
    #expect(abs(urgency.score - 21) < 1e-6)
    #expect(AccountUrgency(snapshot: UsageSnapshot(), now: now) == nil)
}

@Test func relativeDuration() {
    #expect(RelativeText.duration(30) == "1 min")
    #expect(RelativeText.duration(12 * 60) == "12 min")
    #expect(RelativeText.duration(26 * 3600) == "1 j 2 h")
}

@Test func windowTonesOnePerExposedWindow() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(WindowTones.of(nil, now: now) == [nil, nil])
    #expect(WindowTones.of(UsageSnapshot(), now: now) == [nil, nil])
    var snapshot = UsageSnapshot(
        session: QuotaWindow(kind: .session, label: "session", percent: 72, resetsAt: now.addingTimeInterval(2.25 * 3600)), // +17
        weekly: QuotaWindow(kind: .weekly, label: "weekly", percent: 10, resetsAt: now.addingTimeInterval(4.2 * 86400)) // −30
    )
    #expect(WindowTones.of(snapshot, now: now) == [.orange, .green])
    snapshot.scoped = [QuotaWindow(kind: .scoped, label: "fable", percent: 95, resetsAt: nil)]
    #expect(WindowTones.of(snapshot, now: now) == [.orange, .green, .red])
    let sessionOnly = UsageSnapshot(session: QuotaWindow(kind: .session, label: "session", percent: 5, resetsAt: nil))
    #expect(WindowTones.of(sessionOnly, now: now) == [.green])
}

@Test func stableOrderKeepsRanks() {
    #expect(StableOrder.merge(frozen: [3, 1, 2], current: [1, 2, 3]) == [3, 1, 2])
    #expect(StableOrder.merge(frozen: [3, 1, 2], current: [2, 3]) == [3, 2])
    #expect(StableOrder.merge(frozen: [3, 1], current: [4, 1, 3, 5]) == [3, 1, 4, 5])
    #expect(StableOrder.merge(frozen: [Int](), current: [2, 1]) == [2, 1])
}

/// Puces de la barre de menus ↔ barres du popover : même ordre (session, semaine, semaines par
/// modèle) et même couleur, calculée par WindowTones comme les barres. Cas relevé :
/// session 8 %, semaine 6 % à +2 pts, Fable 0 % → vert, jaune, vert.
@Test func menuBarDotsMatchActiveAccountBars() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let active = UsageSnapshot(
        session: QuotaWindow(kind: .session, label: "session", percent: 8, resetsAt: now.addingTimeInterval(4 * 3600)), // 20 % écoulé
        weekly: QuotaWindow(kind: .weekly, label: "weekly", percent: 6, resetsAt: now.addingTimeInterval(0.96 * 7 * 86400)), // 4 % écoulé, +2
        scoped: [QuotaWindow(kind: .scoped, label: "fable", percent: 0, resetsAt: now.addingTimeInterval(0.96 * 7 * 86400))]
    )
    let tones = MenuBarSelection.tones(active, now: now)
    #expect(tones == [.green, .yellow, .green])
    // Puces = exactement la liste ordonnée des barres de la carte active (BarList.bars).
    let bars = BarList.bars(active)
    #expect(bars.map(\.title) == ["Session 5 h", "Semaine", "Semaine Fable"])
    #expect(tones == bars.map { $0.tone(now: now) })

    // Avec plusieurs fenêtres par modèle, sans session : une puce par barre, même ordre, et
    // ni barre ni puce de session.
    let many = UsageSnapshot(
        weekly: QuotaWindow(kind: .weekly, label: "weekly", percent: 100, resetsAt: now.addingTimeInterval(86400)),
        scoped: [QuotaWindow(kind: .scoped, label: "fable", percent: 82, resetsAt: now.addingTimeInterval(86400)),
                 QuotaWindow(kind: .scoped, label: "opus", percent: 5, resetsAt: nil)]
    )
    #expect(MenuBarSelection.tones(many, now: now) == BarList.bars(many).map { $0.tone(now: now) })
    #expect(BarList.bars(many).map(\.title) == ["Semaine", "Semaine Fable", "Semaine Opus"])
    #expect(MenuBarSelection.tones(nil, now: now) == [nil, nil])

    // Les puces suivent le compte actif, jamais le plus chargé (cause du bug : vert, rouge,
    // orange venaient d'un autre compte à 100 % sur la semaine).
    let a = AccountConfig(name: "Actif", slug: "actif", dir: "/a", storage: .secureStorageDir)
    let b = AccountConfig(name: "Épuisé", slug: "epuise", dir: "/b", storage: .secureStorageDir)
    #expect(MenuBarSelection.account(accounts: [b, a], active: a) == a)
    #expect(MenuBarSelection.account(accounts: [b, a], active: nil) == nil)
    #expect(MenuBarSelection.account(accounts: [a], active: nil) == a)
}

// MARK: - Session 5 h : affichée seulement si l'API la renvoie

/// Compte A : pas de `five_hour`, aucune session dans limits[], semaine à 100 %.
let noSessionWeeklyFull = """
{
  "five_hour": null,
  "seven_day": {"utilization": 100.0, "resets_at": "2026-12-03T19:00:00Z"},
  "limits": [
    {"kind": "weekly", "group": "weekly", "percent": 100,
     "resets_at": "2026-12-03T19:00:00Z", "scope": null, "is_active": true},
    {"kind": "weekly_scoped", "group": "weekly", "percent": 84,
     "resets_at": "2026-12-03T19:00:00Z",
     "scope": {"model": {"id": null, "display_name": "Fable"}}, "is_active": false}
  ]
}
"""

/// Compte B : session réelle à 1 % mais `is_active: false`, comme Fable.
let sessionInactiveFlag = """
{
  "five_hour": {"utilization": 1.0, "resets_at": "2026-12-03T11:50:00Z"},
  "seven_day": {"utilization": 7.0, "resets_at": "2026-12-09T17:00:00Z"},
  "limits": [
    {"kind": "session", "group": "session", "percent": 1,
     "resets_at": "2026-12-03T11:50:00Z", "scope": null, "is_active": false},
    {"kind": "weekly", "group": "weekly", "percent": 7,
     "resets_at": "2026-12-09T17:00:00Z", "scope": null, "is_active": true},
    {"kind": "weekly_scoped", "group": "weekly", "percent": 0,
     "resets_at": "2026-12-09T17:00:00Z",
     "scope": {"model": {"id": null, "display_name": "Fable"}}, "is_active": false}
  ]
}
"""

@Test func accountWithoutSessionShowsNoSessionBarNorDot() throws {
    let snapshot = try decode(noSessionWeeklyFull)
    let now = RFC3339.parse("2026-12-03T01:40:00Z")!
    #expect(snapshot.session == nil)
    // Aucune barre de session : seulement les fenêtres renvoyées.
    let bars = BarList.bars(snapshot)
    #expect(bars.map(\.title) == ["Semaine", "Semaine Fable"])
    #expect(bars.allSatisfy { $0.window.kind != .session })
    // Aucune pastille de session : une pastille colorée par barre, aucune grise.
    let tones = MenuBarSelection.tones(snapshot, now: now)
    #expect(tones.count == 2)
    #expect(tones.allSatisfy { $0 != nil })
    #expect(tones[0] == .red) // 100 % : épuisée, rouge quel que soit le rythme
    #expect(tones == bars.map { $0.tone(now: now) })
    // Exclue du pire rythme.
    #expect(AccountUrgency(snapshot: snapshot, now: now)?.window?.kind == .weekly)

    // Cas relevé : hebdo 41 %, Fable 0 %, pas de session → deux barres, deux pastilles.
    let relevé = UsageSnapshot(
        weekly: QuotaWindow(kind: .weekly, label: "weekly", percent: 41, resetsAt: now.addingTimeInterval(4 * 86400)),
        scoped: [QuotaWindow(kind: .scoped, label: "fable", percent: 0, resetsAt: now.addingTimeInterval(4 * 86400))]
    )
    #expect(BarList.bars(relevé).map(\.title) == ["Semaine", "Semaine Fable"])
    #expect(MenuBarSelection.tones(relevé, now: now).count == 2)
    #expect(MenuBarSelection.tones(relevé, now: now).allSatisfy { $0 != nil })
}

@Test func presentSessionAtZeroWithoutResetStaysVisible() throws {
    // Session renvoyée à 0 % sans `resets_at` : présente, donc affichée.
    let json = """
    {
      "five_hour": null,
      "limits": [
        {"kind": "session", "group": "session", "percent": 0, "resets_at": null, "scope": null, "is_active": false},
        {"kind": "weekly", "group": "weekly", "percent": 12,
         "resets_at": "2026-12-09T17:00:00Z", "scope": null, "is_active": true}
      ]
    }
    """
    let snapshot = try decode(json)
    let now = RFC3339.parse("2026-12-03T09:00:00Z")!
    #expect(snapshot.session?.percent == 0)
    #expect(snapshot.session?.resetsAt == nil)
    let bars = BarList.bars(snapshot)
    #expect(bars.map(\.title) == ["Session 5 h", "Semaine"])
    #expect(MenuBarSelection.tones(snapshot, now: now) == [.green, bars[1].tone(now: now)])
}

@Test func inactiveFlagDoesNotHideRealSession() throws {
    let snapshot = try decode(sessionInactiveFlag)
    let now = RFC3339.parse("2026-12-03T09:00:00Z")!
    #expect(snapshot.session?.percent == 1)
    #expect(snapshot.session?.isActive == false)
    let bars = BarList.bars(snapshot)
    #expect(bars.map(\.title) == ["Session 5 h", "Semaine", "Semaine Fable"])
    // La session compte comme une vraie fenêtre : puce colorée, pas grise.
    #expect(MenuBarSelection.tones(snapshot, now: now).allSatisfy { $0 != nil })
    #expect(MenuBarSelection.tones(snapshot, now: now)[0] == .green)
}

// MARK: - Écart au rythme et fenêtre épuisée (compte A)

@Test func deltaLabelComesFromPaceDelta() {
    // Fenêtre de 7 jours qui se réinitialise dans 7 h : 95,8 % du temps écoulé.
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let fable = QuotaWindow(kind: .scoped, label: "fable", percent: 84, resetsAt: now.addingTimeInterval(7 * 3600))
    let pace = Pace(window: fable, now: now)!
    #expect(abs(pace.elapsedPercent - 95.83) < 0.01)
    #expect(pace.deltaLabel == "−12 pts")
    #expect(pace.tone == .green)
    #expect(pace.projectionText == "dans le rythme")
    let weekly = QuotaWindow(kind: .weekly, label: "weekly", percent: 99, resetsAt: now.addingTimeInterval(7 * 3600))
    #expect(Pace(window: weekly, now: now)!.deltaLabel == "+3 pts")
    #expect(Pace(window: weekly, now: now)!.tone == .yellow)
    let one = QuotaWindow(kind: .weekly, label: "weekly", percent: 95, resetsAt: now.addingTimeInterval(7 * 3600))
    #expect(Pace(window: one, now: now)!.deltaLabel == "−1 pt")
}

@Test func exhaustedWindowIsRedAndWorst() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    // Semaine à 100 % presque terminée : écart de +4 seulement, mais épuisée → rouge.
    let weekly = QuotaWindow(kind: .weekly, label: "weekly", percent: 100, resetsAt: now.addingTimeInterval(7 * 3600))
    #expect(WindowTones.tone(of: weekly, now: now) == .red)
    // Une autre fenêtre plus en avance sur son rythme ne passe pas devant.
    let session = QuotaWindow(kind: .session, label: "session", percent: 90, resetsAt: now.addingTimeInterval(4.5 * 3600))
    let snapshot = UsageSnapshot(session: session, weekly: weekly)
    let urgency = AccountUrgency(snapshot: snapshot, now: now)
    #expect(urgency?.window?.kind == .weekly)
    #expect(urgency?.tone == .red)
    #expect(MenuBarSelection.tones(snapshot, now: now)[1] == .red)
    // Sans reset connu aussi.
    let noReset = QuotaWindow(kind: .weekly, label: "weekly", percent: 100, resetsAt: nil)
    #expect(WindowTones.tone(of: noReset, now: now) == .red)
}

// MARK: - Liste défilante : aucune ligne coupée

/// Lignes de hauteurs données, espacées de 6 pt comme la liste.
private func stack(_ heights: [Double]) -> (rows: [ClosedRange<Double>], content: Double) {
    var y = 0.0
    var rows: [ClosedRange<Double>] = []
    for h in heights {
        rows.append(y...(y + h))
        y += h + 6
    }
    return (rows, y - 6 + 2)
}

@Test func rowSnapUnderCeilingNeverScrolls() {
    // 2 lignes dont une ouverte de 200 pt : 254 pt de contenu sous un plafond de 300.
    let (rows, content) = stack([46, 202])
    let layout = RowSnap.layout(rows: rows, contentHeight: content, maxViewport: 300, focus: 1, currentOffset: 0)
    #expect(layout == RowSnap.Layout(viewport: content, offset: 0))
}

@Test func rowSnapAlignsOnRowBoundaries() {
    // Cas limite : ligne du bas ouverte, la zone ne peut pas montrer les deux lignes entières :
    // la ligne réduite sort entièrement de la vue au lieu d'être coupée.
    let (rows, content) = stack([46, 202])
    let open = RowSnap.layout(rows: rows, contentHeight: content, maxViewport: 220, focus: 1, currentOffset: 0)
    #expect(open == RowSnap.Layout(viewport: 204, offset: 52))

    // 10 lignes réduites, plafond 220 : 4 lignes entières (204 pt), décalage sur un haut de ligne.
    let (ten, tenContent) = stack(Array(repeating: 46, count: 10))
    let manual = RowSnap.layout(rows: ten, contentHeight: tenContent, maxViewport: 220, focus: nil, currentOffset: 130)
    #expect(manual.viewport == 204)
    #expect(ten.contains { $0.lowerBound == manual.offset })
    #expect(manual.offset == 104)
    // Tout en bas : la zone finit sur la dernière ligne, la première visible est entière.
    let end = RowSnap.layout(rows: ten, contentHeight: tenContent, maxViewport: 220, focus: nil, currentOffset: 400)
    #expect(end.offset == ten[6].lowerBound)
    #expect(end.offset + end.viewport == ten[9].upperBound + 2)

    // Ligne du bas ouverte parmi 10 : elle est entière, et la ligne au-dessus aussi ou pas du tout.
    var heights = Array(repeating: 46.0, count: 10)
    heights[9] = 202
    let (mixed, mixedContent) = stack(heights)
    let focused = RowSnap.layout(rows: mixed, contentHeight: mixedContent, maxViewport: 220, focus: 9, currentOffset: 0)
    #expect(focused.offset == mixed[9].lowerBound)
    #expect(focused.offset + focused.viewport >= mixed[9].upperBound)
}

// MARK: - Renouvellement délégué (T5)

@Test func refreshTriggerFollowsExpiryRefreshTokenAnd401() {
    let policy = RefreshPolicy()
    let now = Date(timeIntervalSince1970: 3_000_000)
    // Loin de l'échéance : rien.
    #expect(policy.trigger(expiresAt: now.addingTimeInterval(3600), hasRefreshToken: true, now: now) == nil)
    // Exactement 5 min : pas encore ; juste en dessous : oui.
    #expect(policy.trigger(expiresAt: now.addingTimeInterval(300), hasRefreshToken: true, now: now) == nil)
    #expect(policy.trigger(expiresAt: now.addingTimeInterval(299), hasRefreshToken: true, now: now) == .expiringSoon)
    #expect(policy.trigger(expiresAt: now, hasRefreshToken: true, now: now) == .expired)
    #expect(policy.trigger(expiresAt: now.addingTimeInterval(-60), hasRefreshToken: true, now: now) == .expired)
    // 401 avec un jeton apparemment valide.
    #expect(policy.trigger(expiresAt: now.addingTimeInterval(3600), hasRefreshToken: true, got401: true, now: now) == .unauthorized)
    #expect(policy.trigger(expiresAt: nil, hasRefreshToken: true, got401: true, now: now) == .unauthorized)
    // Sans échéance connue ni 401 : rien.
    #expect(policy.trigger(expiresAt: nil, hasRefreshToken: true, now: now) == nil)
    // Refresh token vide : jamais de renouvellement, le login est mort.
    #expect(policy.trigger(expiresAt: now.addingTimeInterval(-60), hasRefreshToken: false, now: now) == nil)
    #expect(policy.trigger(expiresAt: now, hasRefreshToken: false, got401: true, now: now) == nil)
}

@Test func refreshSuccessIsAnAdvancingExpiry() {
    let t = Date(timeIntervalSince1970: 3_000_000)
    #expect(RefreshPolicy.didAdvance(before: t, after: t.addingTimeInterval(1)))
    #expect(!RefreshPolicy.didAdvance(before: t, after: t))
    #expect(!RefreshPolicy.didAdvance(before: t, after: t.addingTimeInterval(-1)))
    #expect(!RefreshPolicy.didAdvance(before: t, after: nil))
    #expect(RefreshPolicy.didAdvance(before: nil, after: t))
}

@Test func refreshBackoffIsOneFiveFifteenMinutes() {
    let policy = RefreshPolicy()
    #expect(policy.backoff(consecutiveFailures: 0) == 60)
    #expect(policy.backoff(consecutiveFailures: 1) == 60)
    #expect(policy.backoff(consecutiveFailures: 2) == 300)
    #expect(policy.backoff(consecutiveFailures: 3) == 900)
    #expect(policy.backoff(consecutiveFailures: 10) == 900)
}

@Test func refreshStateLocksBacksOffAndTurnsDefinitive() {
    let policy = RefreshPolicy()
    let t0 = Date(timeIntervalSince1970: 3_000_000)
    var state = RefreshState()
    #expect(state.canAttempt(at: t0))

    // Verrou : un seul renouvellement à la fois.
    let begun1 = state.begin(at: t0)
    #expect(begun1)
    #expect(state.inProgress)
    let again = state.begin(at: t0)
    #expect(!again)

    state.recordFailure(at: t0, policy: policy)
    #expect(!state.inProgress)
    #expect(!state.canAttempt(at: t0.addingTimeInterval(59)))
    #expect(state.canAttempt(at: t0.addingTimeInterval(60)))
    #expect(!state.isDefinitive(policy: policy))

    let begun2 = state.begin(at: t0.addingTimeInterval(60))
    #expect(begun2)
    state.recordFailure(at: t0.addingTimeInterval(60), policy: policy)
    #expect(state.nextAllowedAt == t0.addingTimeInterval(360))
    #expect(!state.isDefinitive(policy: policy))

    let begun3 = state.begin(at: t0.addingTimeInterval(360))
    #expect(begun3)
    state.recordFailure(at: t0.addingTimeInterval(360), policy: policy)
    #expect(state.nextAllowedAt == t0.addingTimeInterval(1260))
    #expect(state.isDefinitive(policy: policy))

    // Un succès efface tout.
    let begun4 = state.begin(at: t0.addingTimeInterval(1260))
    #expect(begun4)
    state.recordSuccess(at: t0.addingTimeInterval(1261))
    #expect(state.consecutiveFailures == 0)
    #expect(state.nextAllowedAt == nil)
    #expect(!state.isDefinitive(policy: policy))

    // 401 juste après un renouvellement réussi : définitif d'emblée.
    state.recordRejectedAfterSuccess(at: t0.addingTimeInterval(1262), policy: policy)
    #expect(state.isDefinitive(policy: policy))
}

@Test func reconnectOnlyForADeadLogin() {
    #expect(ReconnectRule.shouldOffer(.loginRequired))
    #expect(ReconnectRule.shouldOffer(.credentialsNotFound))
    #expect(ReconnectRule.shouldOffer(.refreshFailed))
    // Jeton expiré ou refusé : il se renouvelle seul.
    #expect(!ReconnectRule.shouldOffer(.tokenExpired))
    #expect(!ReconnectRule.shouldOffer(.unauthorized))
    #expect(!ReconnectRule.shouldOffer(.rateLimited(retryAfter: nil)))
    #expect(!ReconnectRule.shouldOffer(.keychainInteractionRequired))
    #expect(!ReconnectRule.shouldOffer(.network("offline")))
    #expect(!ReconnectRule.shouldOffer(nil))
    // Le message d'expiration n'envoie plus l'utilisateur lancer claude.
    #expect(!AccountError.tokenExpired.message.contains("lancer claude"))
}

@Test func loginOutcomeTellsRenewalFromLogin() {
    let start = Date(timeIntervalSince1970: 3_000_000)
    let valid = CredentialFacts(hasRefreshToken: true, expiresAt: start.addingTimeInterval(1800))
    let expired = CredentialFacts(hasRefreshToken: true, expiresAt: start.addingTimeInterval(-60))
    let dead = CredentialFacts(hasRefreshToken: false, expiresAt: start.addingTimeInterval(-60))
    let fresh = CredentialFacts(hasRefreshToken: true, expiresAt: start.addingTimeInterval(8 * 3600))

    // Nouveau compte ou login mort : une entrée avec refresh token est un login.
    #expect(LoginOutcome.classify(before: .absent, after: fresh, startedAt: start) == .loggedIn)
    #expect(LoginOutcome.classify(before: .known(dead), after: fresh, startedAt: start) == .loggedIn)
    // Toujours sans refresh token : on attend.
    #expect(LoginOutcome.classify(before: .known(dead), after: dead, startedAt: start) == .pending)
    #expect(LoginOutcome.classify(before: .absent, after: nil, startedAt: start) == .pending)
    // Jeton encore valide au lancement, renouvelé par claude : pas une reconnexion.
    #expect(LoginOutcome.classify(before: .known(valid), after: fresh, startedAt: start) == .renewedOnly)
    // Entrée réécrite sans avancer l'échéance : rien de nouveau.
    #expect(LoginOutcome.classify(before: .known(valid), after: valid, startedAt: start) == .pending)
    // Jeton expiré après un renouvellement délégué en échec : l'ancien refresh token est mort.
    #expect(LoginOutcome.classify(before: .known(expired), after: fresh, startedAt: start) == .loggedIn)
}

@Test func delegatedRefreshEnvironmentStripsTokensAndTargetsTheAccount() {
    let base = [
        "PATH": "/usr/bin",
        "HOME": "/Users/alice",
        "ANTHROPIC_API_KEY": "x",
        "ANTHROPIC_BASE_URL": "x",
        "CLAUDE_CODE_OAUTH_TOKEN": "x",
        "CLAUDE_SECURESTORAGE_CONFIG_DIR": "/Users/alice/.claude-usage/autre",
    ]
    let managed = AccountConfig(name: "Pro", slug: "pro", dir: "/Users/alice/.claude-usage/pro", storage: .secureStorageDir)
    let env = DelegatedRefreshCommand.environment(base: base, account: managed, path: "/opt/homebrew/bin:/usr/bin")
    #expect(env["ANTHROPIC_API_KEY"] == nil)
    #expect(env["ANTHROPIC_BASE_URL"] == nil)
    #expect(env["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
    #expect(env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] == "/Users/alice/.claude-usage/pro")
    #expect(env["DISABLE_AUTOUPDATER"] == "1")
    #expect(env["PATH"] == "/opt/homebrew/bin:/usr/bin")
    #expect(env["HOME"] == "/Users/alice")

    let imported = AccountConfig(name: "Perso", slug: "perso", dir: "/Users/alice/.claude-perso", storage: .configDir)
    let env2 = DelegatedRefreshCommand.environment(base: base, account: imported, path: nil)
    #expect(env2["CLAUDE_CONFIG_DIR"] == "/Users/alice/.claude-perso")
    #expect(env2["CLAUDE_SECURESTORAGE_CONFIG_DIR"] == nil)
    #expect(env2["PATH"] == "/usr/bin")

    #expect(DelegatedRefreshCommand.arguments == [
        "-p", "/usage", "--no-session-persistence", "--strict-mcp-config",
        "--settings", #"{"disableAllHooks":true,"remoteControlAtStartup":false}"#,
    ])
}

@Test func pollDelayWakesBeforeExpiryAndRespectsRefreshBackoff() {
    let plan = PollPlan(interval: 300)
    let policy = RefreshPolicy()
    let now = Date(timeIntervalSince1970: 3_000_000)
    var state = AccountPollState()
    state.recordSuccess(UsageSnapshot(), at: now)
    state.tokenHasRefresh = true
    state.credentialsReadable = true

    // Échéance lointaine : intervalle normal.
    state.tokenExpiresAt = now.addingTimeInterval(3600)
    #expect(plan.nextDelay(after: state, now: now, refresh: policy) == 300)
    // Échéance dans 6 min : relecture à expiresAt - 4 min, soit dans 2 min.
    state.tokenExpiresAt = now.addingTimeInterval(360)
    #expect(plan.nextDelay(after: state, now: now, refresh: policy) == 120)
    // Déjà dans la fenêtre : plancher de 5 s, pas de boucle serrée.
    state.tokenExpiresAt = now.addingTimeInterval(60)
    #expect(plan.nextDelay(after: state, now: now, refresh: policy) == 5)
    // Backoff de renouvellement en cours : on attend sa fin.
    state.refresh.nextAllowedAt = now.addingTimeInterval(90)
    #expect(plan.nextDelay(after: state, now: now, refresh: policy) == 90)
    // Sans refresh token : intervalle normal, aucun renouvellement à planifier.
    state.tokenHasRefresh = false
    #expect(plan.nextDelay(after: state, now: now, refresh: policy) == 300)
    // Un backoff 429 garde la main.
    state.tokenHasRefresh = true
    state.recordFailure(.rateLimited(retryAfter: nil), at: now)
    #expect(plan.nextDelay(after: state, now: now, refresh: policy) == 60)
}

@Test func unreadableLoginBaselineIsNeverTakenForAMissingRefreshToken() {
    let start = Date(timeIntervalSince1970: 3_000_000)
    let fresh = CredentialFacts(hasRefreshToken: true, expiresAt: start.addingTimeInterval(8 * 3600))
    // Lecture de départ en échec : ni « connecté » ni « renouvelé », seulement « mis à jour ».
    #expect(LoginOutcome.classify(before: .unknown, after: fresh, startedAt: start) == .updated)
    #expect(LoginOutcome.classify(before: .unknown, after: nil, startedAt: start) == .pending)
    // Entrée absente confirmée : vrai login.
    #expect(LoginOutcome.classify(before: .absent, after: fresh, startedAt: start) == .loggedIn)
}

@Test func loginWatchKeepsAChangeWhoseReadFailed() {
    let start = Date(timeIntervalSince1970: 3_000_000)
    let baselineDate = start.addingTimeInterval(-3600)
    let written = start.addingTimeInterval(30)
    let fresh = CredentialFacts(hasRefreshToken: true, expiresAt: start.addingTimeInterval(8 * 3600))
    var watch = LoginWatch(baseline: .known(CredentialFacts(hasRefreshToken: false, expiresAt: nil)),
                           startedAt: start, lastSeen: baselineDate)
    // Entrée inchangée : rien à relire.
    #expect(!watch.isNew(baselineDate))
    #expect(watch.record(modifiedAt: baselineDate, read: .facts(fresh)) == .pending)
    // Nouvelle écriture mais relecture en échec : la date n'est pas consommée.
    #expect(watch.isNew(written))
    #expect(watch.record(modifiedAt: written, read: .failed) == .pending)
    #expect(watch.lastSeen == baselineDate)
    #expect(watch.isNew(written))
    // Relue au tour suivant (ou au contrôle de fin de processus) : le login est reconnu.
    #expect(watch.record(modifiedAt: written, read: .facts(fresh)) == .loggedIn)
    #expect(watch.lastSeen == written)
    #expect(!watch.isNew(written))
    // Une entrée confirmée absente consomme la date sans conclure.
    var empty = LoginWatch(baseline: .absent, startedAt: start, lastSeen: nil)
    #expect(empty.record(modifiedAt: written, read: .absent) == .pending)
    #expect(!empty.isNew(written))
}

@Test func failedKeychainReadKeepsTheNormalErrorDelay() {
    let plan = PollPlan(interval: 300)
    let policy = RefreshPolicy()
    let now = Date(timeIntervalSince1970: 3_000_000)
    var state = AccountPollState()
    state.tokenHasRefresh = true
    state.tokenExpiresAt = now.addingTimeInterval(60)
    state.credentialsReadable = true
    #expect(plan.nextDelay(after: state, now: now, refresh: policy) == 5)
    // Lecture en échec : faits en cache, pas de boucle à 5 s.
    state.credentialsReadable = false
    state.recordFailure(.keychainInteractionRequired, at: now)
    #expect(plan.nextDelay(after: state, now: now, refresh: policy) == 300)
}

@Test func pendingRenewalRetryAfter401IsScheduledAtNextAllowedAt() {
    let plan = PollPlan(interval: 300)
    let policy = RefreshPolicy()
    let now = Date(timeIntervalSince1970: 3_000_000)
    var state = AccountPollState()
    state.tokenHasRefresh = true
    state.credentialsReadable = true
    state.tokenExpiresAt = now.addingTimeInterval(3600)
    // 401, renouvellement en échec : nouvel essai dans 1 min, pas au réveil d'avant expiration.
    let begun = state.refresh.begin(at: now)
    #expect(begun)
    state.refresh.recordFailure(at: now, policy: policy)
    state.recordFailure(.unauthorized, at: now)
    #expect(plan.nextDelay(after: state, now: now, refresh: policy) == 60)
    // Le 429 garde la priorité.
    state.recordFailure(.rateLimited(retryAfter: nil), at: now)
    #expect(plan.nextDelay(after: state, now: now, refresh: policy) == 60 * 1)
    state.recordFailure(.rateLimited(retryAfter: 600), at: now)
    #expect(plan.nextDelay(after: state, now: now, refresh: policy) == 600)
}

// MARK: - Suites de relecture (lecture autorisée, fin du login)

@Test func authorizedReadRequestedDuringAPollIsQueuedNotDropped() {
    let a = UUID()
    let b = UUID()
    var gate = PollGate()
    let g1 = gate.enter(a, allowUI: false)
    #expect(g1)
    // Lecture automatique concurrente : écartée, rien en attente.
    let g2 = gate.enter(a, allowUI: false)
    #expect(!g2)
    #expect(gate.queuedAuthorized.isEmpty)
    // « Autoriser l'accès » pendant la lecture : retenu.
    let g3 = gate.enter(a, allowUI: true)
    #expect(!g3)
    #expect(gate.queuedAuthorized == [a])
    // Un autre compte n'est pas bloqué.
    let g4 = gate.enter(b, allowUI: false)
    #expect(g4)
    // Fin de la lecture : la lecture autorisée part aussitôt, la place reste prise.
    let g5 = gate.leave(a)
    #expect(g5)
    #expect(gate.running.contains(a))
    let g6 = gate.enter(a, allowUI: false)
    #expect(!g6)
    // Fin de la lecture autorisée : place libérée.
    let g7 = gate.leave(a)
    #expect(!g7)
    #expect(!gate.running.contains(a))
    let g8 = gate.enter(a, allowUI: false)
    #expect(g8)
    // Compte retiré : plus rien en attente.
    let g9 = gate.enter(a, allowUI: true)
    #expect(!g9)
    gate.forget(a)
    #expect(gate.queuedAuthorized.isEmpty)
    #expect(!gate.running.contains(a))
}

@Test func newAccountIsRegisteredEvenWhenLoginOnlyRenewed() {
    for outcome in [LoginOutcome.loggedIn, .updated, .renewedOnly] {
        #expect(LoginCompletion.registersAccount(outcome: outcome, isNew: true))
        #expect(!LoginCompletion.registersAccount(outcome: outcome, isNew: false))
    }
    #expect(!LoginCompletion.registersAccount(outcome: .pending, isNew: true))

    // Compte retiré puis réajouté sous le même nom : le dossier réutilisé garde un jeton
    // valide, la première écriture est un simple renouvellement, et le compte est enregistré.
    let start = Date(timeIntervalSince1970: 3_000_000)
    let reused = CredentialFacts(hasRefreshToken: true, expiresAt: start.addingTimeInterval(1800))
    let renewed = CredentialFacts(hasRefreshToken: true, expiresAt: start.addingTimeInterval(8 * 3600))
    var watch = LoginWatch(baseline: .known(reused), startedAt: start, lastSeen: start.addingTimeInterval(-60))
    let outcome = watch.record(modifiedAt: start.addingTimeInterval(5), read: .facts(renewed))
    #expect(outcome == .renewedOnly)
    #expect(LoginCompletion.registersAccount(outcome: outcome, isNew: true))
}

// MARK: - Réglages (T6)

@Test func refreshIntervalOnlyAcceptsFixedChoices() {
    #expect(RefreshInterval.allowedMinutes == [1, 2, 5, 10, 15])
    #expect(RefreshInterval.resolve(stored: nil) == 5)
    #expect(RefreshInterval.resolve(stored: 0) == 5)
    #expect(RefreshInterval.resolve(stored: 7) == 5)
    for minutes in RefreshInterval.allowedMinutes {
        #expect(RefreshInterval.resolve(stored: minutes) == minutes)
        #expect(RefreshInterval.seconds(minutes: minutes) == TimeInterval(minutes * 60))
    }
    #expect(RefreshInterval.label(minutes: 10) == "10 min")
}

@Test func chosenIntervalChangesOnlyTheBaseDelay() {
    var state = AccountPollState()
    let now = Date(timeIntervalSince1970: 4_000_000)
    state.recordSuccess(UsageSnapshot(), at: now)
    for minutes in RefreshInterval.allowedMinutes {
        let plan = PollPlan(interval: RefreshInterval.seconds(minutes: minutes))
        #expect(plan.nextDelay(after: state) == TimeInterval(minutes * 60))
    }
    // Le backoff 429 garde sa logique, quel que soit l'intervalle de base.
    state.recordFailure(.rateLimited(retryAfter: nil), at: now)
    let slow = PollPlan(interval: 15 * 60)
    let fast = PollPlan(interval: 60)
    #expect(slow.nextDelay(after: state) == 60)
    #expect(fast.nextDelay(after: state) == 60)
    state.recordFailure(.rateLimited(retryAfter: nil), at: now)
    #expect(fast.nextDelay(after: state) == 120)
}

private func alertSnapshot(session: Double?, weekly: Double? = nil, reset: Date? = nil) -> UsageSnapshot {
    UsageSnapshot(
        session: session.map { QuotaWindow(kind: .session, label: "session", percent: $0, resetsAt: reset) },
        weekly: weekly.map { QuotaWindow(kind: .weekly, label: "weekly", percent: $0, resetsAt: reset) })
}

@Test func alertFiresOnceAt80ThenOnceAt95() {
    let reset = Date(timeIntervalSince1970: 5_000_000)
    var seen = Set<AlertKey>()
    func step(_ percent: Double) -> [Int] {
        let result = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: percent, reset: reset), notified: seen)
        seen = result.notified
        return result.alerts.map(\.threshold)
    }
    #expect(step(50).isEmpty)
    #expect(step(79.9).isEmpty)
    #expect(step(80) == [80])
    #expect(step(85).isEmpty)
    #expect(step(94).isEmpty)
    #expect(step(95) == [95])
    #expect(step(99).isEmpty)
    #expect(step(120).isEmpty)
}

@Test func jumpingPastBothThresholdsSendsOneAlert() {
    let reset = Date(timeIntervalSince1970: 5_000_000)
    let first = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 96, reset: reset), notified: [])
    #expect(first.alerts.map(\.threshold) == [95])
    // Le 80 % est tenu pour vu : il ne part pas après coup.
    let second = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 97, reset: reset), notified: first.notified)
    #expect(second.alerts.isEmpty)
}

@Test func alertRearmsWhenTheWindowResets() {
    let reset1 = Date(timeIntervalSince1970: 5_000_000)
    let reset2 = reset1.addingTimeInterval(5 * 3600)
    let a = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 85, reset: reset1), notified: [])
    #expect(a.alerts.count == 1)
    // Nouveau reset, consommation retombée puis remontée : une nouvelle alerte part.
    let low = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 10, reset: reset2), notified: a.notified)
    #expect(low.alerts.isEmpty)
    #expect(low.notified.filter { $0.reset == Int((reset1.timeIntervalSince1970 / 60).rounded()) }.isEmpty)
    let b = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 82, reset: reset2), notified: low.notified)
    #expect(b.alerts.map(\.threshold) == [80])
}

@Test func alertIgnoresResetJitterWithinTheSameMinute() {
    let reset = Date(timeIntervalSince1970: 5_000_000)
    let a = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 85, reset: reset), notified: [])
    let b = UsageAlerts.evaluate(accountID: "a", accountName: "Pro",
                                 snapshot: alertSnapshot(session: 86, reset: reset.addingTimeInterval(0.4)), notified: a.notified)
    #expect(b.alerts.isEmpty)
}

@Test func alertsAreIndependentPerAccountAndWindow() {
    let reset = Date(timeIntervalSince1970: 5_000_000)
    let a = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 90, weekly: 81, reset: reset), notified: [])
    #expect(Set(a.alerts.map(\.windowLabel)) == ["session", "weekly"])
    let other = UsageAlerts.evaluate(accountID: "b", accountName: "Perso", snapshot: alertSnapshot(session: 90, reset: reset), notified: a.notified)
    #expect(other.alerts.count == 1)
    #expect(other.alerts.first?.accountName == "Perso")
}

@Test func alertWithoutResetFiresOnlyOncePerThreshold() {
    let a = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 85), notified: [])
    #expect(a.alerts.count == 1)
    let b = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 88), notified: a.notified)
    #expect(b.alerts.isEmpty)
}

@Test func alertKeysSurviveAJSONRoundTripAndTextIsFrench() throws {
    let reset = Date(timeIntervalSince1970: 5_000_000)
    let result = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 83.4, reset: reset), notified: [])
    let decoded = try JSONDecoder().decode(Set<AlertKey>.self, from: JSONEncoder().encode(result.notified))
    #expect(decoded == result.notified)
    let alert = try #require(result.alerts.first)
    #expect(alert.title == "Pro : session à 80 %")
    #expect(alert.body(now: reset.addingTimeInterval(-3600)) == "La fenêtre « session » a atteint 83 % du quota. Reset dans 1 h.")
}

@Test func alertKeepsLastKnownResetWhenItIsMissingOnce() {
    let reset = Date(timeIntervalSince1970: 5_000_000)
    let a = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 85, reset: reset), notified: [])
    let missing = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 86), notified: a.notified)
    #expect(missing.alerts.isEmpty)
    let back = UsageAlerts.evaluate(accountID: "a", accountName: "Pro", snapshot: alertSnapshot(session: 87, reset: reset), notified: missing.notified)
    #expect(back.alerts.isEmpty)
}
