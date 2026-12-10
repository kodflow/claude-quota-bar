import Foundation
import Testing
@testable import QuotaCore

// Fixtures fictives uniquement : aucun vrai jeton, aucune vraie adresse, aucun appel à `op`.
private let fakeToken = OnePassword.yearTokenPrefix + "01-" + String(repeating: "x", count: 24)
/// Forme de clé d'API (pas un jeton d'un an), fictive.
private let fakeAPIKey = ["sk", "ant", "api03", "fictive"].joined(separator: "-")
private let otherToken = OnePassword.yearTokenPrefix + "01-" + String(repeating: "y", count: 24)

/// Double du port d'exécution : répond selon les arguments, journalise les appels.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [[String]] = []
    let respond: @Sendable ([String]) -> CommandOutcome

    init(_ respond: @escaping @Sendable ([String]) -> CommandOutcome) {
        self.respond = respond
    }

    var calls: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }

    func run(executable: String, arguments: [String], environment: [String: String]?,
             timeout: TimeInterval) async -> CommandOutcome {
        record(arguments)
        return respond(arguments)
    }

    private func record(_ arguments: [String]) {
        lock.lock()
        log.append(arguments)
        lock.unlock()
    }
}

private func ok(_ text: String) -> CommandOutcome { .exited(status: 0, stdout: Data(text.utf8)) }

private let vaultsJSON = """
[{"id":"vvvvvvvvvvvvvvvvvvvvvvvvvv","name":"QuotaBar"},{"id":"wwwwwwwwwwwwwwwwwwwwwwwwww","name":"Autre"}]
"""

private let vaultVJSON = """
[
  {"id":"aaaaaaaaaaaaaaaaaaaaaaaaaa","title":"t1","vault":{"id":"vvvvvvvvvvvvvvvvvvvvvvvvvv","name":"QuotaBar"},
   "category":"API_CREDENTIAL","tags":["quotabar"],"updated_at":"2026-11-01T10:00:00Z"},
  {"id":"bbbbbbbbbbbbbbbbbbbbbbbbbb","title":"t2","vault":{"id":"vvvvvvvvvvvvvvvvvvvvvvvvvv","name":"QuotaBar"},
   "category":"API_CREDENTIAL","tags":["QuotaBar"],"updated_at":"2026-12-01T10:00:00Z"},
  {"id":"dddddddddddddddddddddddddd","title":"t4","vault":{"id":"vvvvvvvvvvvvvvvvvvvvvvvvvv","name":"QuotaBar"},
   "category":"API_CREDENTIAL","updated_at":"2026-09-01T10:00:00Z"},
  {"id":"eeeeeeeeeeeeeeeeeeeeeeeeee","title":"t5","vault":{"id":"vvvvvvvvvvvvvvvvvvvvvvvvvv","name":"QuotaBar"},
   "category":"LOGIN","updated_at":"2026-12-05T10:00:00Z"},
  {"id":"ffffffffffffffffffffffffff","title":"t6","vault":{"id":"vvvvvvvvvvvvvvvvvvvvvvvvvv","name":"QuotaBar"},
   "category":"API_CREDENTIAL","updated_at":"2026-08-01T10:00:00Z"}
]
"""

private let vaultWJSON = """
[{"id":"cccccccccccccccccccccccccc","title":"t3","vault":{"id":"wwwwwwwwwwwwwwwwwwwwwwwwww","name":"Autre"},
  "category":"API_CREDENTIAL","tags":["quotabar"],"updated_at":"2026-10-01T10:00:00Z"}]
"""

private func emailField(_ email: String) -> String {
    #"{"id":"x1","type":"STRING","label":"email","value":"\#(email)","reference":"op://v/i/email"}"#
}

/// 1Password fictif. Coffre QuotaBar : aaaa = a@ (tag), bbbb = a@ (tag, plus récent), dddd = d@
/// (API Credential sans tag, jeton d'un an), eeee = connexion (ignorée), ffff = f@ (API Credential
/// sans tag, clé d'API : ignorée). Coffre Autre : cccc = b@ (tag).
private func standardRunner(whoami: String = #"{"user_type":"SERVICE_ACCOUNT"}"#,
                            read: @escaping @Sendable (String) -> CommandOutcome = { ref in
                                ok((ref.contains("ffffffffff") ? fakeAPIKey : fakeToken) + "\n")
                            }) -> FakeRunner {
    FakeRunner { args in
        switch (args.first, args.count > 1 ? args[1] : "") {
        case ("whoami", _): return ok(whoami)
        case ("vault", "list"): return ok(vaultsJSON)
        case ("item", "list"): return ok(args[3].hasPrefix("vvvv") ? vaultVJSON : vaultWJSON)
        case ("item", "get"):
            switch args[2] {
            case "aaaaaaaaaaaaaaaaaaaaaaaaaa": return ok(emailField("a@example.com"))
            case "bbbbbbbbbbbbbbbbbbbbbbbbbb": return ok(emailField("A@Example.com"))
            case "dddddddddddddddddddddddddd": return ok(emailField("d@example.com"))
            case "ffffffffffffffffffffffffff": return ok(emailField("f@example.com"))
            default: return ok(emailField("b@example.com"))
            }
        case ("read", _): return read(args[1])
        default: return .exited(status: 1, stdout: Data())
        }
    }
}

private func importer(_ runner: FakeRunner) -> OnePasswordImporter<FakeRunner> {
    OnePasswordImporter(runner: runner, executable: "/opt/homebrew/bin/op")
}

// MARK: - Arguments, environnement et analyse

@Test func onePasswordArguments() {
    #expect(OnePassword.vaultListArguments == ["vault", "list", "--format", "json"])
    #expect(OnePassword.whoamiArguments == ["whoami", "--format", "json"])
    #expect(OnePassword.itemListArguments(vaultID: "vvvv") == ["item", "list", "--vault", "vvvv", "--format", "json"])
    #expect(OnePassword.itemListArguments(vaultID: "a b") == nil)
    let item = OnePasswordItem(id: "aaaaaaaaaaaaaaaaaaaaaaaaaa", vaultID: "vvvvvvvvvvvvvvvvvvvvvvvvvv")
    #expect(OnePassword.emailArguments(item) == ["item", "get", "aaaaaaaaaaaaaaaaaaaaaaaaaa", "--vault",
                                                 "vvvvvvvvvvvvvvvvvvvvvvvvvv", "--format", "json"])
    #expect(OnePassword.readArguments(item) == ["read", "op://vvvvvvvvvvvvvvvvvvvvvvvvvv/aaaaaaaaaaaaaaaaaaaaaaaaaa/credential"])
    // Un identifiant inattendu n'entre jamais dans une référence.
    #expect(OnePassword.readArguments(OnePasswordItem(id: "abc/../x", vaultID: "vvvv")) == nil)
    #expect(OnePassword.emailArguments(OnePasswordItem(id: "abc", vaultID: "")) == nil)
    #expect(!OnePassword.isValidID("é1"))
}

@Test func opEnvironmentCarriesOnlyTheServiceAccount() {
    let token = ServiceAccountToken(OnePassword.serviceTokenPrefix + "fictif")!
    let base = ["HOME": "/Users/test", "OP_ACCOUNT": "x", "OP_SESSION_abc": "x", "OP_CONNECT_HOST": "x",
                "OP_CONNECT_TOKEN": "x", "OP_SERVICE_ACCOUNT_TOKEN": "x", "PATH": "/usr/bin"]
    let env = OnePassword.environment(base: base, serviceToken: token, path: "/opt/homebrew/bin:/usr/bin")
    #expect(env["OP_SERVICE_ACCOUNT_TOKEN"] == token.value)
    #expect(env["OP_ACCOUNT"] == nil)
    #expect(env["OP_SESSION_abc"] == nil)
    #expect(env["OP_CONNECT_HOST"] == nil && env["OP_CONNECT_TOKEN"] == nil)
    #expect(env["OP_BIOMETRIC_UNLOCK_ENABLED"] == "false")
    #expect(env["PATH"] == "/opt/homebrew/bin:/usr/bin")
    #expect(env["HOME"] == "/Users/test")
    // Le jeton n'est jamais passé en argument.
    let allArguments = [OnePassword.whoamiArguments, OnePassword.vaultListArguments].joined()
    #expect(!allArguments.contains { $0.hasPrefix(OnePassword.serviceTokenPrefix) })
}

@Test func serviceAccountTokenIsValidatedAndNeverPrinted() {
    let token = ServiceAccountToken("  \(OnePassword.serviceTokenPrefix)abc\n")
    #expect(token?.value == OnePassword.serviceTokenPrefix + "abc")
    let printed = token.map { "\($0)" }
    #expect(printed == "<jeton masqué>")
    #expect(ServiceAccountToken(OnePassword.serviceTokenPrefix) == nil)
    #expect(ServiceAccountToken(fakeToken) == nil)
    #expect(ServiceAccountToken("") == nil)
}

@Test func onePasswordParsing() {
    #expect(OnePasswordParser.vaults(Data(vaultsJSON.utf8))?.map(\.name) == ["QuotaBar", "Autre"])
    #expect(OnePasswordParser.vaults(Data("{}".utf8)) == nil)
    let items = OnePasswordParser.items(Data(vaultVJSON.utf8))
    // La connexion (LOGIN sans tag) est écartée ; tag comparé sans casse.
    #expect(items?.map(\.id.first) == ["a", "b", "d", "f"])
    #expect(items?.map(\.tagged) == [true, true, false, false])
    #expect(items?.first?.updatedAt == RFC3339.parse("2026-11-01T10:00:00Z"))
    #expect(OnePasswordParser.items(Data("[]".utf8)) == [])
    #expect(OnePasswordParser.items(Data("not json".utf8)) == nil)
    #expect(OnePasswordParser.items(Data(#"[{"id":"a","tags":["quotabar"]}]"#.utf8)) == [])
    #expect(OnePasswordParser.isServiceAccount(Data(#"{"user_type":"SERVICE_ACCOUNT","url":"x"}"#.utf8)))
    #expect(!OnePasswordParser.isServiceAccount(Data(#"{"user_type":"HUMAN"}"#.utf8)))
    #expect(!OnePasswordParser.isServiceAccount(Data("oops".utf8)))
}

@Test func onePasswordEmailParsingAcceptsEveryShape() {
    #expect(OnePasswordParser.email(Data(emailField("a@example.com").utf8)) == "a@example.com")
    #expect(OnePasswordParser.email(Data("[\(emailField("a@example.com"))]".utf8)) == "a@example.com")
    let whole = #"{"id":"i","fields":[{"id":"credential","label":"credential","value":"x"},{"id":"q","label":"Email","value":" a@example.com "}]}"#
    #expect(OnePasswordParser.email(Data(whole.utf8)) == "a@example.com")
    #expect(OnePasswordParser.email(Data(#"{"label":"username","value":"a@example.com"}"#.utf8)) == nil)
    #expect(OnePasswordParser.email(Data(#"{"label":"email","value":"pas une adresse"}"#.utf8)) == nil)
    #expect(OnePasswordParser.email(Data("oops".utf8)) == nil)
}

/// Élément complet tel que `op item get --format json` le rend ; le jeton est fictif.
private func fullItem(fields: String) -> Data {
    Data(#"{"id":"i","title":"t","category":"API_CREDENTIAL","fields":[\#(fields)]}"#.utf8)
}

@Test func emailIsFoundInAnEnglishItem() {
    let data = fullItem(fields: #"""
    {"id":"username","type":"STRING","label":"username","value":"autre@example.com"},
    {"id":"credential","type":"CONCEALED","label":"credential","value":"\#(fakeToken)"},
    {"id":"x1","type":"STRING","label":"email","value":"a@example.com"}
    """#)
    // Le libellé `email` l'emporte sur l'id `username`.
    #expect(OnePasswordParser.email(data) == "a@example.com")
}

@Test func emailIsFoundInAnItemCreatedInFrench() {
    let data = fullItem(fields: #"""
    {"id":"username","type":"STRING","label":"Nom d'utilisateur","value":"a@example.com"},
    {"id":"credential","type":"CONCEALED","label":"identifiant","value":"\#(fakeToken)"}
    """#)
    #expect(OnePasswordParser.email(data) == "a@example.com")
    // Repli sur le type EMAIL quand ni le libellé ni l'id ne conviennent.
    let typed = fullItem(fields: #"{"id":"zz","type":"EMAIL","label":"Courriel","value":"b@example.com"}"#)
    #expect(OnePasswordParser.email(typed) == "b@example.com")
}

@Test func itemWithoutEmailIsIgnored() {
    let none = fullItem(fields: #"""
    {"id":"credential","type":"CONCEALED","label":"credential","value":"\#(fakeToken)"},
    {"id":"notesPlain","type":"STRING","label":"notes","value":"a@example.com"}
    """#)
    #expect(OnePasswordParser.email(none) == nil)
    // Un « Nom d'utilisateur » qui n'est pas un e-mail ne passe pas.
    let login = fullItem(fields: #"{"id":"username","type":"STRING","label":"Nom d'utilisateur","value":"florent"}"#)
    #expect(OnePasswordParser.email(login) == nil)
    // Le jeton n'est jamais pris pour un e-mail.
    let tokenOnly = fullItem(fields: #"{"id":"credential","label":"email","type":"CONCEALED","value":"\#(fakeToken)"}"#)
    #expect(OnePasswordParser.email(tokenOnly) == nil)
}

@Test func frenchItemIsDiscoveredEndToEnd() async {
    let french = fullItem(fields: #"""
    {"id":"username","type":"STRING","label":"Nom d'utilisateur","value":"fr@example.com"},
    {"id":"credential","type":"CONCEALED","label":"identifiant","value":"\#(fakeToken)"}
    """#)
    let item = #"[{"id":"gggggggggggggggggggggggggg","title":"t","vault":{"id":"vvvvvvvvvvvvvvvvvvvvvvvvvv","name":"QuotaBar"},"category":"API_CREDENTIAL","updated_at":"2026-12-01T10:00:00Z"}]"#
    let runner = FakeRunner { args in
        switch (args.first, args.count > 1 ? args[1] : "") {
        case ("whoami", _): return ok(#"{"user_type":"SERVICE_ACCOUNT"}"#)
        case ("vault", "list"): return ok(#"[{"id":"vvvvvvvvvvvvvvvvvvvvvvvvvv","name":"QuotaBar"}]"#)
        case ("item", "list"): return ok(item)
        case ("item", "get"): return .exited(status: 0, stdout: french)
        case ("read", _): return ok(fakeToken + "\n")
        default: return .exited(status: 1, stdout: Data())
        }
    }
    let lookup = await importer(runner).lookup(emails: ["fr@example.com"])
    #expect(lookup.entry(for: "fr@example.com") == .found(YearTokenSecret(fakeToken)!))
    #expect(runner.calls.contains(["read", "op://vvvvvvvvvvvvvvvvvvvvvvvvvv/gggggggggggggggggggggggggg/credential"]))
}

@Test func yearTokenSecretIsValidatedAndNeverPrinted() {
    let secret = YearTokenSecret(" \(fakeToken)\n")
    #expect(secret?.value == fakeToken)
    let printed = secret.map { "\($0)" }
    let reflected = secret.map { String(reflecting: $0) }
    let entry = "\(OnePasswordEntry.found(secret!))"
    #expect(printed == "<jeton masqué>")
    #expect(reflected == "<jeton masqué>")
    #expect(!entry.contains(OnePassword.yearTokenPrefix))
    #expect(YearTokenSecret(fakeAPIKey) == nil)
    #expect(YearTokenSecret(OnePassword.yearTokenPrefix) == nil)
    #expect(YearTokenSecret("") == nil)
}

@Test func locateOpPrefersUsualPathsThenLoginPath() {
    #expect(OnePassword.locate(loginPath: "/x/bin:/y/bin", isExecutable: { $0 == "/opt/homebrew/bin/op" }) == "/opt/homebrew/bin/op")
    #expect(OnePassword.locate(loginPath: "/x/bin:/y/bin", isExecutable: { $0 == "/usr/local/bin/op" }) == "/usr/local/bin/op")
    #expect(OnePassword.locate(loginPath: "/x/bin:relative:/y/bin", isExecutable: { $0 == "/y/bin/op" }) == "/y/bin/op")
    #expect(OnePassword.locate(loginPath: "relative", isExecutable: { $0 == "relative/op" }) == nil)
    #expect(OnePassword.locate(loginPath: nil, isExecutable: { _ in false }) == nil)
}

// MARK: - Passages op

@Test func lookupDiscoversVaultsAndPrefersNewestItem() async {
    let runner = standardRunner()
    let lookup = await importer(runner).lookup(emails: ["a@example.com"])
    #expect(lookup.entry(for: "A@example.COM") == .found(YearTokenSecret(fakeToken)!))
    // Coffres, une liste par coffre, puis bbbb (le plus récent) suffit : un seul read, sur bbbb.
    let reads = runner.calls.filter { $0.first == "read" }
    #expect(runner.calls.first == OnePassword.vaultListArguments)
    #expect(runner.calls.filter { $0.count > 1 && $0[1] == "list" && $0[0] == "item" }.count == 2)
    #expect(reads == [["read", "op://vvvvvvvvvvvvvvvvvvvvvvvvvv/bbbbbbbbbbbbbbbbbbbbbbbbbb/credential"]])
    #expect(!runner.calls.contains { $0.contains("--tags") })
}

@Test func lookupFindsUntaggedApiCredentialWithYearToken() async {
    let runner = standardRunner()
    let lookup = await importer(runner).lookup(emails: ["d@example.com", "f@example.com", "b@example.com", "z@example.com"])
    #expect(lookup.entry(for: "d@example.com") == .found(YearTokenSecret(fakeToken)!))
    #expect(lookup.entry(for: "b@example.com") == .found(YearTokenSecret(fakeToken)!))
    // Sans tag et sans jeton d'un an : ignoré, pas « invalide ».
    #expect(lookup.entry(for: "f@example.com") == .notFound)
    #expect(lookup.entry(for: "z@example.com") == .notFound)
}

@Test func lookupWithNothingToSearchNeverCallsOp() async {
    let runner = standardRunner()
    let lookup = await importer(runner).lookup(emails: ["", "pas une adresse"])
    #expect(lookup == .completed([:]))
    #expect(runner.calls.isEmpty)
}

@Test func taggedItemWithoutYearTokenIsInvalid() async {
    let runner = standardRunner(read: { _ in ok(fakeAPIKey) })
    let lookup = await importer(runner).lookup(emails: ["b@example.com"])
    #expect(lookup.entry(for: "b@example.com") == .invalid)
    let failing = standardRunner(read: { _ in .exited(status: 1, stdout: Data()) })
    #expect(await importer(failing).lookup(emails: ["b@example.com"]).entry(for: "b@example.com") == .invalid)
}

@Test func newestInvalidItemFallsBackToOlderValidOne() async {
    // bbbb (le plus récent) n'a pas de jeton valable : aaaa, plus ancien, prend le relais.
    let runner = standardRunner(read: { ref in ok(ref.contains("bbbbbbbbbb") ? fakeAPIKey : fakeToken) })
    let lookup = await importer(runner).lookup(emails: ["a@example.com"])
    #expect(lookup.entry(for: "a@example.com") == .found(YearTokenSecret(fakeToken)!))
}

@Test func lookupUnavailableWhenOpFailsOrTimesOut() async {
    let refused = FakeRunner { _ in .exited(status: 1, stdout: Data()) }
    #expect(await importer(refused).lookup(emails: ["a@example.com"]) == .unavailable(.failed))
    let slow = FakeRunner { _ in .timedOut }
    #expect(await importer(slow).lookup(emails: ["a@example.com"]) == .unavailable(.timedOut))
    let missing = FakeRunner { _ in .launchFailed }
    #expect(await importer(missing).lookup(emails: ["a@example.com"]) == .unavailable(.notInstalled))
    let garbage = FakeRunner { _ in ok("pas du json") }
    #expect(await importer(garbage).lookup(emails: ["a@example.com"]) == .unavailable(.failed))
    let lateTimeout = standardRunner(read: { _ in .timedOut })
    #expect(await importer(lateTimeout).lookup(emails: ["a@example.com"]) == .unavailable(.timedOut))
}

@Test func verifyServiceAccountScansEverything() async {
    let runner = standardRunner()
    let result = await importer(runner).verifyServiceAccount()
    guard case .success(let scan) = result else {
        Issue.record("vérification en échec")
        return
    }
    #expect(runner.calls.first == OnePassword.whoamiArguments)
    #expect(scan.vaults.map(\.name) == ["QuotaBar", "Autre"])
    #expect(Set(scan.tokens.keys) == ["a@example.com", "b@example.com", "d@example.com"])
    #expect(scan.invalid.isEmpty)
    let report = ServiceAccountReport.make(scan: scan, trackedEmails: ["A@example.com", "c@example.com"])
    #expect(report.vaults == ["Autre", "QuotaBar"])
    #expect(report.tokenCount == 3)
    #expect(report.matched == ["A@example.com"])
    #expect(report.withoutToken == ["c@example.com"])
    #expect(report.untracked == ["b@example.com", "d@example.com"])
}

@Test func verifyRefusesAPersonalAccount() async {
    let runner = standardRunner(whoami: #"{"user_type":"HUMAN"}"#)
    #expect(await importer(runner).verifyServiceAccount() == .failure(.notServiceAccount))
    // Rien n'est lu après le refus.
    #expect(runner.calls == [OnePassword.whoamiArguments])
    let rejected = FakeRunner { _ in .exited(status: 1, stdout: Data()) }
    #expect(await importer(rejected).verifyServiceAccount() == .failure(.failed))
}

// MARK: - Règles

@Test func newAccountImportsTokenOrFallsBackToPrivateLogin() {
    let secret = YearTokenSecret(fakeToken)!
    let found = OnePasswordLookup.completed(["a@example.com": .found(secret)])
    #expect(OnePasswordRules.planForNewAccount(email: "A@example.com", lookup: found) == .importToken(secret))
    #expect(OnePasswordRules.planForNewAccount(email: "b@example.com", lookup: found) == .privateLogin)
    #expect(OnePasswordRules.planForNewAccount(email: "a@example.com",
                                               lookup: .completed(["a@example.com": .invalid])) == .privateLogin)
    for reason in [OnePasswordLookup.Unavailable.notInstalled, .noServiceToken, .notServiceAccount, .failed, .timedOut, .cancelled] {
        #expect(OnePasswordRules.planForNewAccount(email: "a@example.com", lookup: .unavailable(reason)) == .privateLogin)
    }
}

@Test func automaticPassesNeverRewriteTheSameToken() {
    let secret = YearTokenSecret(fakeToken)!
    for trigger in [OnePasswordTrigger.unauthorized, .startup, .resync, .rotation] {
        #expect(!OnePasswordRules.shouldReplace(current: fakeToken, with: secret, trigger: trigger))
        #expect(OnePasswordRules.shouldReplace(current: otherToken, with: secret, trigger: trigger))
        #expect(OnePasswordRules.shouldReplace(current: nil, with: secret, trigger: trigger))
    }
    #expect(OnePasswordRules.shouldReplace(current: fakeToken, with: secret, trigger: .manual))
    #expect(OnePasswordRules.shouldReplace(current: fakeToken, with: secret, trigger: .accountAdded))
}

@Test func resyncAtMostEverySixHours() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(OnePasswordRules.resyncDue(last: nil, now: now))
    #expect(!OnePasswordRules.resyncDue(last: now.addingTimeInterval(-5 * 3600), now: now))
    #expect(OnePasswordRules.resyncDue(last: now.addingTimeInterval(-6 * 3600), now: now))
}

@Test func scanLookupMapsFoundInvalidAndMissing() {
    let secret = YearTokenSecret(fakeToken)!
    let scan = OnePasswordScan(tokens: ["a@example.com": secret], invalid: ["b@example.com"])
    let lookup = scan.lookup(emails: ["A@example.com", "b@example.com", "c@example.com", "nope"])
    #expect(lookup == .completed(["a@example.com": .found(secret), "b@example.com": .invalid, "c@example.com": .notFound]))
}

@Test func unauthorizedGuardAllowsOnePassagePerEpisode() {
    var guardState = UnauthorizedImportGuard()
    let id = UUID()
    let first = guardState.shouldImport(id)
    let second = guardState.shouldImport(id)
    let other = guardState.shouldImport(UUID())
    guardState.reset(id)
    let afterReset = guardState.shouldImport(id)
    #expect(first)
    #expect(!second)
    #expect(other)
    #expect(afterReset)
}

// MARK: - Exécution réelle (sans op : /bin/sh)

@Test func processRunnerReadsStdoutInMemory() async {
    let outcome = await ProcessCommandRunner().run(executable: "/bin/sh", arguments: ["-c", "printf hello; echo err >&2; exit 3"],
                                                   environment: nil, timeout: 10)
    #expect(outcome == .exited(status: 3, stdout: Data("hello".utf8)))
}

@Test func processRunnerTerminatesAfterTimeout() async {
    let started = Date()
    let outcome = await ProcessCommandRunner(grace: 2).run(executable: "/bin/sh", arguments: ["-c", "sleep 30"],
                                                           environment: nil, timeout: 0.5)
    #expect(outcome == .timedOut)
    #expect(Date().timeIntervalSince(started) < 10)
}

@Test func processRunnerReportsMissingExecutable() async {
    let outcome = await ProcessCommandRunner().run(executable: "/nonexistent/op", arguments: [], environment: nil, timeout: 5)
    #expect(outcome == .launchFailed)
}

@Test func processRunnerStopsOnCancellation() async {
    let started = Date()
    let task = Task {
        await ProcessCommandRunner(grace: 2).run(executable: "/bin/sh", arguments: ["-c", "sleep 30"], environment: nil, timeout: 30)
    }
    try? await Task.sleep(nanoseconds: 300_000_000)
    task.cancel()
    let outcome = await task.value
    #expect(outcome == .cancelled)
    #expect(Date().timeIntervalSince(started) < 10)
}
