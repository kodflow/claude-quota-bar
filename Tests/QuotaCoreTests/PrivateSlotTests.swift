import Foundation
import Testing
@testable import QuotaCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Fixtures fictives uniquement : aucun vrai jeton, aucune vraie adresse.
private let appSupport = "/Users/test/Library/Application Support"
private let accountID = UUID(uuidString: "0F3C2B8A-1D2E-4F50-9A6B-7C8D9E0F1A2B")!

// MARK: - P1 : emplacement privé

@Test func privateSlotPathIsUnderAppSupport() {
    let dir = PrivateSlot.dir(for: accountID, appSupport: appSupport)
    #expect(dir == "/Users/test/Library/Application Support/QuotaBar/slots/0f3c2b8a-1d2e-4f50-9a6b-7c8d9e0f1a2b")
    #expect(PrivateSlot.isPrivate(dir, appSupport: appSupport))
    // Un emplacement de session n'est jamais un emplacement privé.
    #expect(!PrivateSlot.isPrivate("/Users/test/.claude-usage/team-example-com", appSupport: appSupport))
    #expect(!PrivateSlot.isPrivate(PrivateSlot.root(appSupport: appSupport), appSupport: appSupport))
    #expect(!PrivateSlot.isPrivate(dir + "/nested", appSupport: appSupport))
    #expect(!PrivateSlot.isPrivate(dir + "/../../probe", appSupport: appSupport))
}

@Test func privateSlotServiceNameHashesTheDirLikeClaudeCode() {
    let dir = PrivateSlot.dir(for: accountID, appSupport: appSupport)
    let expected = "Claude Code-credentials-" + String(SHA256.hex(Array(dir.utf8)).prefix(8))
    #expect(PrivateSlot.service(forDir: dir) == expected)
    #expect(PrivateSlot.service(forDir: dir) == KeychainNaming.service(forSecureStorageDir: dir))
    // Distinct d'un emplacement de session.
    #expect(PrivateSlot.service(forDir: dir) != KeychainNaming.service(forSecureStorageDir: "/Users/test/.claude-usage/x"))
}

@Test func privateSlotEnvironmentPointsBothVariablesAtTheSlot() {
    let dir = PrivateSlot.dir(for: accountID, appSupport: appSupport)
    let base = ["HOME": "/Users/test", "ANTHROPIC_API_KEY": "x", "ANTHROPIC_BASE_URL": "y",
                "CLAUDE_CODE_OAUTH_TOKEN": "z", "CLAUDE_SECURESTORAGE_CONFIG_DIR": "/Users/test/.claude-usage/other",
                "CLAUDE_CONFIG_DIR": "/Users/test/.claude"]
    let env = PrivateSlot.environment(base: base, dir: dir, path: "/usr/bin:/bin")
    #expect(env["CLAUDE_CONFIG_DIR"] == dir)
    #expect(env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] == dir)
    #expect(env["DISABLE_AUTOUPDATER"] == "1")
    #expect(env["PATH"] == "/usr/bin:/bin")
    #expect(env["HOME"] == "/Users/test")
    #expect(!env.keys.contains { $0.hasPrefix("ANTHROPIC_") })
    #expect(env["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
}

@Test func privateSlotCommands() {
    #expect(PrivateSlot.loginArguments(email: "user@example.com") == ["auth", "login", "--claudeai", "--email", "user@example.com"])
    #expect(PrivateSlot.logoutArguments == ["auth", "logout"])
    #expect(PrivateSlot.refreshArguments.first == "-p")
}

// MARK: - P1 : vérification d'identité

@Test func emailMismatchIsRefused() {
    let other = OAuthProfile(email: "other@example.com", uuid: "u-2")
    #expect(IdentityCheck.verify(expected: "user@example.com", profile: other) == .refused(actual: "other@example.com"))
    let message = IdentityCheck.refusalMessage(expected: "user@example.com", actual: "other@example.com", cleared: true)
    #expect(message.hasPrefix("Refusé"))
    #expect(message.contains("other@example.com"))
    #expect(message.contains("a été vidé"))
    // Déconnexion non confirmée : le message ne prétend pas que l'emplacement est vide.
    let pending = IdentityCheck.refusalMessage(expected: "user@example.com", actual: "other@example.com", cleared: false)
    #expect(pending.hasPrefix("Refusé"))
    #expect(!pending.contains("a été vidé"))
    #expect(pending.contains("pas été confirmée"))
}

@Test func emailMatchIgnoresCaseAndSpaces() {
    let profile = OAuthProfile(email: "User@Example.com", uuid: "u-1")
    #expect(IdentityCheck.verify(expected: " user@example.com ", profile: profile) == .verified(profile))
    #expect(!EmailIdentity.same(nil, "user@example.com"))
    #expect(!EmailIdentity.same("", ""))
    #expect(EmailIdentity.isPlausible("user@example.com"))
    #expect(!EmailIdentity.isPlausible("Pro 200"))
    #expect(!EmailIdentity.isPlausible("user@"))
}

@Test func profileDecoderReadsAccountEmailAndUUID() {
    let body = #"{"account":{"uuid":"u-1","email":"user@example.com","full_name":"Test"},"organization":{"uuid":"o-1"}}"#
    #expect(ProfileDecoder.decode(Data(body.utf8)) == OAuthProfile(email: "user@example.com", uuid: "u-1"))
    let alt = #"{"account":{"email_address":"user@example.com"}}"#
    #expect(ProfileDecoder.decode(Data(alt.utf8))?.email == "user@example.com")
    #expect(ProfileDecoder.decode(Data(#"{"account":{}}"#.utf8)) == nil)
    #expect(ProfileDecoder.decode(Data("[]".utf8)) == nil)
}

@Test func profileClientMapsStatuses() async {
    let body = #"{"account":{"uuid":"u-1","email":"user@example.com"}}"#
    let ok = await ProfileClient(transport: FakeTransport(status: 200, body: body, headers: [:])).fetch(token: "test-token")
    #expect((try? ok.get())?.email == "user@example.com")
    let forbidden = await ProfileClient(transport: FakeTransport(status: 403, body: "", headers: [:])).fetch(token: "test-token")
    #expect(forbidden == .failure(.forbidden))
    let unauthorized = await ProfileClient(transport: FakeTransport(status: 401, body: "", headers: [:])).fetch(token: "test-token")
    #expect(unauthorized == .failure(.unauthorized))
}

// MARK: - P2 : gardes du renouvellement

@Test func wakeGuardBlocksDuringSleepAndSixtySecondsAfterWake() {
    var guardState = WakeGuard()
    #expect(guardState.allowsRefresh(at: 10))
    guardState.willSleep()
    #expect(!guardState.allowsRefresh(at: 20))
    #expect(guardState.remainingQuiet(at: 20) == nil)
    guardState.didWake(at: 100)
    #expect(!guardState.allowsRefresh(at: 100))
    #expect(!guardState.allowsRefresh(at: 159.9))
    #expect(guardState.remainingQuiet(at: 130) == 30)
    #expect(guardState.allowsRefresh(at: 160))
    #expect(guardState.remainingQuiet(at: 200) == 0)
}

/// Horloge monotone simulée : seul le temps « éveillé » avance.
final class FakeMonotonicClock: MonotonicClock, @unchecked Sendable {
    var value: TimeInterval = 0
    func now() -> TimeInterval { value }
}

@Test func monotonicTimeoutSendsTermThenAbandonsNeverKills() {
    let policy = RefreshTimeoutPolicy(timeout: 45, grace: 30)
    #expect(policy.action(elapsed: 0, terminateSentAt: nil) == .keepWaiting)
    #expect(policy.action(elapsed: 44.9, terminateSentAt: nil) == .keepWaiting)
    #expect(policy.action(elapsed: 45, terminateSentAt: nil) == .sendTerminate)
    #expect(policy.action(elapsed: 60, terminateSentAt: 45) == .keepWaiting)
    #expect(policy.action(elapsed: 75, terminateSentAt: 45) == .abandon)
    #expect(RefreshTimeoutPolicy.signalName == "SIGTERM")
}

@Test func monotonicTimeoutIgnoresWallClockJumps() {
    // Une veille de 8 h fait sauter l'horloge murale, pas l'horloge monotone : le délai n'est pas
    // consommé, aucun signal ne part.
    let clock = FakeMonotonicClock()
    let policy = RefreshTimeoutPolicy(timeout: 45, grace: 30)
    let start = clock.now()
    let wallStart = Date(timeIntervalSince1970: 0)
    clock.value += 10
    let wallNow = wallStart.addingTimeInterval(8 * 3600 + 10)
    #expect(wallNow.timeIntervalSince(wallStart) > policy.timeout)
    #expect(policy.action(elapsed: clock.now() - start, terminateSentAt: nil) == .keepWaiting)
    #expect(SystemUptimeClock().now() >= 0)
}

actor OverlapProbe {
    private var running = 0
    private(set) var maxRunning = 0
    private(set) var order: [Int] = []

    func enter(_ n: Int) {
        running += 1
        maxRunning = max(maxRunning, running)
        order.append(n)
    }

    func leave() { running -= 1 }
}

@Test func serializerRunsOneOperationAtATime() async {
    let serializer = AsyncSerializer()
    let probe = OverlapProbe()
    await withTaskGroup(of: Void.self) { group in
        for n in 0..<6 {
            group.addTask {
                await serializer.acquire()
                await probe.enter(n)
                try? await Task.sleep(nanoseconds: 5_000_000)
                await probe.leave()
                serializer.release()
            }
        }
    }
    #expect(await probe.maxRunning == 1)
    #expect(await probe.order.count == 6)
    #expect(!serializer.isBusy)
}

@Test func refreshLogLineHasNoSecretAndBothExpiries() {
    let entry = RefreshLogEntry(at: Date(timeIntervalSince1970: 1_800_000_000), accountID: accountID, outcome: "exited(0) advanced=true",
                                expiresBefore: Date(timeIntervalSince1970: 1_800_000_100), expiresAfter: Date(timeIntervalSince1970: 1_800_028_800),
                                refreshExpiresBefore: Date(timeIntervalSince1970: 1_802_000_000), refreshExpiresAfter: nil)
    let line = entry.line
    #expect(line.hasSuffix("\n"))
    #expect(line.contains("account=0f3c2b8a-1d2e-4f50-9a6b-7c8d9e0f1a2b"))
    #expect(line.contains("refreshTokenExpiresAt="))
    #expect(line.contains("->-"))
    #expect(!line.contains("@"))
    #expect(!line.lowercased().contains("token="))
}

@Test func credentialsDecodeRefreshTokenExpiry() throws {
    let json = #"{"claudeAiOauth":{"accessToken":"test-token","refreshToken":"test-refresh","expiresAt":1800000000000,"refreshTokenExpiresAt":1802419200000}}"#
    let creds = try OAuthCredentialsDecoder.decode(Data(json.utf8))
    #expect(creds.refreshTokenExpiresAt == Date(timeIntervalSince1970: 1_802_419_200))
    #expect(CredentialFacts(creds).refreshTokenExpiresAt == creds.refreshTokenExpiresAt)
    #expect(!creds.description.contains("test-token"))
}

// MARK: - P3 : filet d'un an

@Test func ratelimitHeadersDecodeFiveHourAndWeekly() {
    let headers = [
        "Anthropic-Ratelimit-Unified-5h-Utilization": "0.02",
        "anthropic-ratelimit-unified-5h-reset": "1800018000",
        "anthropic-ratelimit-unified-7d-utilization": " 0.415 ",
        "anthropic-ratelimit-unified-7d-reset": "1800500000",
        "anthropic-ratelimit-unified-status": "allowed",
        "anthropic-ratelimit-unified-representative-claim": "five_hour",
    ]
    let snapshot = RateLimitHeaderDecoder.decode(headers: headers)
    #expect(snapshot?.session?.percent == 2)
    #expect(snapshot?.session?.resetsAt == Date(timeIntervalSince1970: 1_800_018_000))
    #expect(snapshot?.session?.kind == .session)
    #expect(snapshot?.weekly?.percent == 41.5)
    #expect(snapshot?.weekly?.resetsAt == Date(timeIntervalSince1970: 1_800_500_000))
    // Aucun détail par modèle avec ce jeton.
    #expect(snapshot?.scoped.isEmpty == true)
}

@Test func ratelimitHeadersMissingOrInvalid() {
    #expect(RateLimitHeaderDecoder.decode(headers: [:]) == nil)
    #expect(RateLimitHeaderDecoder.decode(headers: ["anthropic-ratelimit-unified-5h-utilization": "n/a"]) == nil)
    let weeklyOnly = RateLimitHeaderDecoder.decode(headers: ["anthropic-ratelimit-unified-7d-utilization": "1"])
    #expect(weeklyOnly?.session == nil)
    #expect(weeklyOnly?.weekly?.percent == 100)
    #expect(weeklyOnly?.weekly?.resetsAt == nil)
    // Valeur finie mais qui déborde une fois mise à l'échelle : rejetée, pas de piège en Int.
    #expect(RateLimitHeaderDecoder.decode(headers: ["anthropic-ratelimit-unified-5h-utilization": "1e308"]) == nil)
    #expect(RateLimitHeaderDecoder.decode(headers: ["anthropic-ratelimit-unified-5h-utilization": "-0.5"]) == nil)
    #expect(RateLimitHeaderDecoder.decode(headers: ["anthropic-ratelimit-unified-5h-utilization": "1.5"])?.session?.percent == 150)
}

struct ProbeTransport: HTTPTransport {
    let status: Int
    let headers: [String: String]

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        return (Data("{}".utf8), response)
    }
}

@Test func inferenceProbeIsMinimal() throws {
    let body = try JSONSerialization.jsonObject(with: InferenceProbeClient.body()) as? [String: Any]
    #expect(body?["model"] as? String == "claude-haiku-5-5")
    #expect(body?["max_tokens"] as? Int == 0)
    #expect(body?["system"] as? String == "You are Claude Code, Anthropic's official CLI for Claude.")
    let messages = body?["messages"] as? [[String: Any]]
    #expect(messages?.count == 1)
    #expect(messages?.first?["content"] as? String == "ok")
}

@Test func inferenceProbeReadsHeadersOn200And429() async {
    let headers = ["anthropic-ratelimit-unified-5h-utilization": "0.5", "anthropic-ratelimit-unified-7d-utilization": "0.25"]
    let ok = await InferenceProbeClient(transport: ProbeTransport(status: 200, headers: headers)).fetch(token: "test-token")
    #expect((try? ok.get())?.session?.percent == 50)
    let limited = await InferenceProbeClient(transport: ProbeTransport(status: 429, headers: headers)).fetch(token: "test-token")
    #expect((try? limited.get())?.weekly?.percent == 25)
    let bare = await InferenceProbeClient(transport: ProbeTransport(status: 429, headers: [:])).fetch(token: "test-token")
    #expect(bare == .failure(.rateLimited(retryAfter: nil)))
    let denied = await InferenceProbeClient(transport: ProbeTransport(status: 401, headers: [:])).fetch(token: "test-token")
    #expect(denied == .failure(.unauthorized))
}

@Test func fallbackProbesAtMostEveryFifteenMinutes() {
    var throttle = FallbackThrottle()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(throttle.canProbe(accountID, now: now))
    throttle.record(accountID, at: now)
    #expect(!throttle.canProbe(accountID, now: now.addingTimeInterval(14 * 60)))
    #expect(throttle.canProbe(accountID, now: now.addingTimeInterval(15 * 60)))
    #expect(throttle.canProbe(UUID(), now: now))
    // Un jeton rangé pour B ne remet pas à zéro la cadence de A.
    let other = UUID()
    throttle.record(other, at: now)
    throttle.reset(other)
    #expect(throttle.canProbe(other, now: now.addingTimeInterval(60)))
    #expect(!throttle.canProbe(accountID, now: now.addingTimeInterval(60)))
}

@Test func yearTokenSanitize() {
    #expect(YearToken.sanitize("  abc \n def\n") == "abcdef")
    #expect(YearToken.sanitize(" \n ") == nil)
    #expect(YearToken.keychainService == "io.github.kodflow.claude-quota-bar.token")
}

// MARK: - P4 : compte actif réel

@Test func profileCacheIsKeyedByServiceAndModificationDate() {
    var cache = ProfileCache()
    let first = ProfileCache.Key(service: "svc", modifiedAt: Date(timeIntervalSince1970: 1))
    let profile = OAuthProfile(email: "user@example.com", uuid: "u-1")
    #expect(cache.profile(for: first) == nil)
    cache.store(profile, for: first)
    #expect(cache.profile(for: first) == profile)
    #expect(cache.profile(for: ProfileCache.Key(service: "svc", modifiedAt: Date(timeIntervalSince1970: 2))) == nil)
    #expect(cache.profile(for: ProfileCache.Key(service: "other", modifiedAt: Date(timeIntervalSince1970: 1))) == nil)
    cache.invalidate(service: "svc")
    #expect(cache.profile(for: first) == nil)
}

@Test func privateProfileCacheIsKeyedToTheBearer() {
    var cache = ProfileCache()
    let b = OAuthProfile(email: "other@example.com", uuid: "u-2")
    cache.store(b, for: ProfileCache.Key(service: "svc", token: "token-b"))
    // Le jeton a changé (nouveau login) : le profil de B n'est jamais servi pour A.
    #expect(cache.profile(for: ProfileCache.Key(service: "svc", token: "token-a")) == nil)
    #expect(cache.profile(for: ProfileCache.Key(service: "svc", token: "token-b")) == b)
    let print = ProfileCache.fingerprint(token: "token-b")
    #expect(print.count == 16)
    #expect(!print.contains("token"))
}

@Test func orphanSlotsAreThoseWithoutAnAccount() {
    let kept = accountID
    let names = [kept.uuidString.lowercased(), "9a1b2c3d-0000-4000-8000-000000000001", "probe", ".DS_Store"]
    #expect(PrivateSlot.orphans(slotNames: names, accountIDs: [kept]) == ["9a1b2c3d-0000-4000-8000-000000000001"])
    #expect(PrivateSlot.orphans(slotNames: [], accountIDs: [kept]).isEmpty)
}

@Test func onlyARealLoginIsAnnouncedAsConnected() {
    #expect(LoginOutcome.loggedIn.provesLogin)
    #expect(!LoginOutcome.renewedOnly.provesLogin)
    #expect(!LoginOutcome.updated.provesLogin)
    #expect(!LoginOutcome.pending.provesLogin)
}

@Test func activeMismatchIsSpelledOut() {
    let found = OAuthProfile(email: "other@example.com", uuid: "u-2")
    #expect(ActiveIdentity.mismatch(slug: "other-example-com", expectedEmail: nil, found: found) == nil)
    #expect(ActiveIdentity.mismatch(slug: "team-example-com", expectedEmail: nil, found: found)
        == "L'emplacement actif « team-example-com » contient other@example.com.")
    #expect(ActiveIdentity.mismatch(slug: "team-example-com", expectedEmail: "team@example.com", found: found)
        == "L'emplacement actif « team-example-com » contient other@example.com, pas team@example.com.")
    #expect(ActiveIdentity.mismatch(slug: "x", expectedEmail: "Other@Example.com", found: found) == nil)
}

@Test func identityRecordRoundTripsWithoutSecrets() throws {
    let record = IdentityRecord(email: "user@example.com", uuid: "u-1", checkedAt: Date(timeIntervalSince1970: 1_800_000_000))
    let data = try record.encoded()
    #expect(try IdentityRecord.decode(data) == record)
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"email\""))
    #expect(!text.contains("token"))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qb-identity-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try record.write(toDir: dir.path)
    #expect(try IdentityRecord.decode(Data(contentsOf: dir.appendingPathComponent("identity.json"))) == record)
    // Dossier absent : rien n'est créé.
    try record.write(toDir: dir.appendingPathComponent("absent").path)
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("absent").path))
}

// MARK: - P5 : identité et états

@Test func emptyTokenMeansReconnectRequired() throws {
    let json = #"{"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":1800000000000}}"#
    #expect(throws: CredentialsDecodingError.missingAccessToken) { try OAuthCredentialsDecoder.decode(Data(json.utf8)) }
    #expect(CredentialsDecodingError.missingAccessToken.accountError == .loginRequired)
    #expect(ReconnectRule.shouldOffer(CredentialsDecodingError.missingAccessToken.accountError))
    let state = ConnectionRule.state(email: "user@example.com", read: .empty)
    #expect(state == .reconnectRequired)
    #expect(state.buttonTitle == "Reconnecter")
    #expect(state.message == "Reconnexion requise")
    #expect(ConnectionRule.usesFallback(state, privateUsage: .notAttempted))
}

@Test func unauthorizedOrNoRefreshTokenMeansReconnectRequired() {
    let alive = CredentialFacts(hasRefreshToken: true, expiresAt: Date(timeIntervalSince1970: 1_800_000_000))
    #expect(ConnectionRule.state(email: "user@example.com", read: .credentials(alive)) == .connected)
    #expect(ConnectionRule.state(email: "user@example.com", read: .credentials(alive), unauthorizedAfterRefresh: true) == .reconnectRequired)
    let dead = CredentialFacts(hasRefreshToken: false, expiresAt: nil)
    #expect(ConnectionRule.state(email: "user@example.com", read: .credentials(dead)) == .reconnectRequired)
    #expect(ConnectionRule.state(email: "user@example.com", read: .unreadable, previous: .connected) == .connected)
    #expect(!ConnectionRule.usesFallback(.connected, privateUsage: .success))
}

@Test func fallbackFollowsThePrivateUsageResult() {
    // Connecté mais l'usage privé échoue (403, 5xx) : le filet prend le relais.
    #expect(ConnectionRule.usesFallback(.connected, privateUsage: .failed))
    #expect(ConnectionRule.usesFallback(.connected, privateUsage: .notAttempted))
    // 429 : le dernier instantané complet reste, pas de requête de plus.
    #expect(!ConnectionRule.usesFallback(.connected, privateUsage: .rateLimited))
    #expect(ConnectionRule.usesFallback(.needsConnect, privateUsage: .success))
    #expect(ConnectionRule.usesFallback(.refused(actual: "other@example.com"), privateUsage: .success))
}

@Test func missingSlotOrEmailMeansConnect() {
    #expect(ConnectionRule.state(email: "user@example.com", read: .absent) == .needsConnect)
    #expect(ConnectionRule.state(email: nil, read: .absent) == .needsConnect)
    #expect(ConnectionState.needsConnect.buttonTitle == "Connecter")
    #expect(ConnectionState.refused(actual: "other@example.com").buttonTitle == "Reconnecter")
    #expect(ConnectionState.connected.buttonTitle == nil)
}

@Test func snapshotIsShownOnlyWhenBoundToVerifiedEmail() {
    var state = AccountPollState()
    let snapshot = UsageSnapshot(weekly: QuotaWindow(kind: .weekly, label: "weekly", percent: 10, resetsAt: nil))
    state.recordSuccess(snapshot, at: Date(), boundTo: "user@example.com", source: .privateSlot)
    #expect(state.boundSnapshot(accountEmail: "USER@example.com") == snapshot)
    #expect(state.boundSnapshot(accountEmail: "other@example.com") == nil)
    #expect(state.boundSnapshot(accountEmail: nil) == nil)
    state.dropSnapshot()
    #expect(state.lastGood == nil)
    #expect(state.snapshotSource == nil)
    // Un instantané non lié (ancienne API) n'est jamais affiché.
    var legacy = AccountPollState()
    legacy.recordSuccess(snapshot, at: Date())
    #expect(legacy.boundSnapshot(accountEmail: "user@example.com") == nil)
    // Un succès non lié après un succès lié efface l'ancienne liaison.
    var rebound = AccountPollState()
    rebound.recordSuccess(snapshot, at: Date(), boundTo: "user@example.com", source: .privateSlot)
    let other = UsageSnapshot(weekly: QuotaWindow(kind: .weekly, label: "weekly", percent: 90, resetsAt: nil))
    rebound.recordSuccess(other, at: Date())
    #expect(rebound.snapshotEmail == nil)
    #expect(rebound.snapshotSource == nil)
    #expect(rebound.boundSnapshot(accountEmail: "user@example.com") == nil)
}

@Test func loginExpiryWarnsSevenDaysBefore() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(LoginExpiry.evaluate(nil, now: now) == .unknown)
    let far = now.addingTimeInterval(8 * 86400)
    #expect(LoginExpiry.evaluate(far, now: now) == .ok(far))
    let soon = now.addingTimeInterval(6 * 86400)
    #expect(LoginExpiry.evaluate(soon, now: now) == .soon(soon))
    #expect(LoginExpiry.evaluate(soon, now: now).needsAttention)
    let past = now.addingTimeInterval(-1)
    #expect(LoginExpiry.evaluate(past, now: now) == .expired(past))
}

// MARK: - P6 : migration

@Test func migrationKeepsEmailAndStartsInConnect() throws {
    let v2 = """
    {"version": 2, "accounts": [
      {"id": "0F3C2B8A-1D2E-4F50-9A6B-7C8D9E0F1A2B", "name": "user@example.com", "slug": "user-example-com",
       "dir": "/Users/test/.claude-usage/user-example-com", "storage": "secureStorageDir"},
      {"id": "1F3C2B8A-1D2E-4F50-9A6B-7C8D9E0F1A2B", "name": "Pro 200", "slug": "pro-200",
       "dir": "/Users/test/.claude-pro", "storage": "configDir"}
    ]}
    """
    let (accounts, needsMigration) = try AccountStore.decode(Data(v2.utf8))
    #expect(needsMigration)
    #expect(accounts[0].email == "user@example.com")
    #expect(accounts[0].label == "user@example.com")
    #expect(accounts[1].email == nil)
    #expect(accounts[1].label == "Pro 200")
    // Aucun emplacement privé encore : « Connecter ».
    #expect(ConnectionRule.state(email: accounts[0].email, read: .absent) == .needsConnect)
    #expect(accounts[0].privateSlotDir(appSupport: appSupport).hasSuffix("/QuotaBar/slots/0f3c2b8a-1d2e-4f50-9a6b-7c8d9e0f1a2b"))

    let data = try JSONEncoder().encode(accounts[0])
    let decoded = try JSONDecoder().decode(AccountConfig.self, from: data)
    #expect(decoded == accounts[0])
    #expect(String(decoding: data, as: UTF8.self).contains("\"email\""))
}

@Test func ratelimitHeadersWithoutOpenFiveHourWindowGiveZeroSession() {
    let snapshot = RateLimitHeaderDecoder.decode(headers: [
        "anthropic-ratelimit-unified-7d-utilization": "0.3",
        "anthropic-ratelimit-unified-7d-reset": "1800500000",
        "anthropic-ratelimit-unified-status": "allowed",
    ])
    #expect(snapshot?.session?.percent == 0)
    #expect(snapshot?.session?.resetsAt == nil)
    #expect(snapshot?.weekly?.percent == 30)
}
