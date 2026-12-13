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

// MARK: - Chemins de dossiers

@Test func configPathNormalizes() {
    let home = "/Users/alice"
    let expected = "/Users/alice/.claude"
    #expect(ConfigPath.normalize("~/.claude", home: home) == expected)
    #expect(ConfigPath.normalize("/Users/alice/.claude/", home: home) == expected)
    #expect(ConfigPath.normalize("/Users/alice/x/../.claude", home: home) == expected)
    // « é » décomposé (e + U+0301) et composé donnent le même chemin.
    #expect(ConfigPath.normalize("/Users/e\u{0301}lise", home: "/") == ConfigPath.normalize("/Users/\u{00E9}lise", home: "/"))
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

// MARK: - Comptes v2, slug, compte par défaut

@Test func slugFolding() {
    #expect(Slug.make("Pro 200") == "pro-200")
    #expect(Slug.make("  Équipe  Démo !! ") == "equipe-demo")
    #expect(Slug.make("Kodflow/CI_bot") == "kodflow-ci-bot")
    #expect(Slug.make("***") == "compte")
    #expect(Slug.make(String(repeating: "a", count: 60)).count == 40)
    #expect(Slug.unique("Pro", taken: ["pro", "pro-2"]) == "pro-3")
    #expect(Slug.unique("Perso", taken: ["pro"]) == "perso")
}

@Test func detectedDirsAreComparedNormalized() {
    let home = "/Users/alice"
    let candidates = ["/Users/alice/.claude", "/Users/alice/.claude-pro", "/Users/alice/x/../.claude-perso"]
    let untracked = ConfigDirDiscovery.untracked(candidates: candidates,
                                                 trackedDirs: ["~/.claude/", "/Users/alice/.claude-perso"], home: home)
    // Le chemin d'origine est rendu tel quel pour l'affichage.
    #expect(untracked == ["/Users/alice/.claude-pro"])
}

@Test func defaultAccountIsTheImportedClaudeDir() {
    let home = "/Users/alice"
    let managed = AccountConfig(name: "Perso", slug: "perso", dir: "/Users/alice/.claude-usage/perso", storage: .secureStorageDir)
    #expect(managed.isSwitchable(usageRoot: "/Users/alice/.claude-usage"))
    #expect(!managed.isDefaultConfigDir(home: home))
    let imported = AccountConfig(name: "Principal", slug: "principal", dir: "/Users/alice/.claude/", storage: .configDir)
    #expect(!imported.isSwitchable(usageRoot: "/Users/alice/.claude-usage"))
    #expect(imported.isDefaultConfigDir(home: home))
    let other = AccountConfig(name: "Autre", slug: "autre", dir: "/Users/alice/.claude-perso", storage: .configDir)
    #expect(!other.isDefaultConfigDir(home: home))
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
