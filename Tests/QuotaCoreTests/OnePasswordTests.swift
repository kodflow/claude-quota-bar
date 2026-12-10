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

private let listJSON = """
[
  {"id":"aaaaaaaaaaaaaaaaaaaaaaaaaa","title":"t1","vault":{"id":"vvvvvvvvvvvvvvvvvvvvvvvvvv","name":"Perso"},
   "category":"API_CREDENTIAL","tags":["quotabar"],"updated_at":"2026-11-01T10:00:00Z"},
  {"id":"bbbbbbbbbbbbbbbbbbbbbbbbbb","title":"t2","vault":{"id":"vvvvvvvvvvvvvvvvvvvvvvvvvv","name":"Perso"},
   "category":"API_CREDENTIAL","tags":["quotabar"],"updated_at":"2026-12-01T10:00:00Z"},
  {"id":"cccccccccccccccccccccccccc","title":"t3","vault":{"id":"wwwwwwwwwwwwwwwwwwwwwwwwww","name":"Pro"},
   "category":"API_CREDENTIAL","tags":["quotabar"],"updated_at":"2026-10-01T10:00:00Z"}
]
"""

private func emailField(_ email: String) -> String {
    #"{"id":"x1","type":"STRING","label":"email","value":"\#(email)","reference":"op://v/i/email"}"#
}

/// 1Password fictif : aaaa = a@example.com, bbbb = a@example.com (plus récent), cccc = b@example.com.
private func standardRunner(read: @escaping @Sendable (String) -> CommandOutcome = { _ in ok(fakeToken + "\n") }) -> FakeRunner {
    FakeRunner { args in
        switch args.first {
        case "item" where args[1] == "list": return ok(listJSON)
        case "item" where args[1] == "get":
            switch args[2] {
            case "aaaaaaaaaaaaaaaaaaaaaaaaaa": return ok(emailField("a@example.com"))
            case "bbbbbbbbbbbbbbbbbbbbbbbbbb": return ok(emailField("A@Example.com"))
            default: return ok(emailField("b@example.com"))
            }
        case "read": return read(args[1])
        default: return .exited(status: 1, stdout: Data())
        }
    }
}

// MARK: - Arguments et analyse

@Test func onePasswordArgumentsNeverAskForTheWholeItem() {
    #expect(OnePassword.listArguments == ["item", "list", "--tags", "quotabar", "--format", "json"])
    let item = OnePasswordItem(id: "aaaaaaaaaaaaaaaaaaaaaaaaaa", vaultID: "vvvvvvvvvvvvvvvvvvvvvvvvvv")
    #expect(OnePassword.emailArguments(item) == ["item", "get", "aaaaaaaaaaaaaaaaaaaaaaaaaa", "--vault",
                                                 "vvvvvvvvvvvvvvvvvvvvvvvvvv", "--fields", "label=email", "--format", "json"])
    #expect(OnePassword.readArguments(item) == ["read", "op://vvvvvvvvvvvvvvvvvvvvvvvvvv/aaaaaaaaaaaaaaaaaaaaaaaaaa/credential"])
    // Un identifiant inattendu n'entre jamais dans une référence.
    let odd = OnePasswordItem(id: "abc/../x", vaultID: "vvvv")
    #expect(OnePassword.readArguments(odd) == nil)
    #expect(OnePassword.emailArguments(OnePasswordItem(id: "abc", vaultID: "")) == nil)
    #expect(!OnePassword.isValidID("é1"))
}

@Test func onePasswordListParsing() {
    let items = OnePasswordParser.items(Data(listJSON.utf8))
    #expect(items?.count == 3)
    #expect(items?.first?.vaultID == "vvvvvvvvvvvvvvvvvvvvvvvvvv")
    #expect(items?.first?.updatedAt == RFC3339.parse("2026-11-01T10:00:00Z"))
    #expect(OnePasswordParser.items(Data("[]".utf8)) == [])
    #expect(OnePasswordParser.items(Data("{}".utf8)) == nil)
    #expect(OnePasswordParser.items(Data("not json".utf8)) == nil)
    // Élément sans coffre : ignoré.
    #expect(OnePasswordParser.items(Data(#"[{"id":"a"}]"#.utf8)) == [])
}

@Test func onePasswordEmailParsingAcceptsEveryShape() {
    #expect(OnePasswordParser.email(Data(emailField("a@example.com").utf8)) == "a@example.com")
    #expect(OnePasswordParser.email(Data("[\(emailField("a@example.com"))]".utf8)) == "a@example.com")
    let whole = #"{"id":"i","fields":[{"id":"credential","label":"credential","value":"secret"},{"id":"q","label":"Email","value":" a@example.com "}]}"#
    #expect(OnePasswordParser.email(Data(whole.utf8)) == "a@example.com")
    // Pas de champ e-mail, valeur non plausible, JSON invalide.
    #expect(OnePasswordParser.email(Data(#"{"label":"username","value":"a@example.com"}"#.utf8)) == nil)
    #expect(OnePasswordParser.email(Data(#"{"label":"email","value":"pas une adresse"}"#.utf8)) == nil)
    #expect(OnePasswordParser.email(Data("oops".utf8)) == nil)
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

// MARK: - Passage op

@Test func lookupMatchesEmailCaseInsensitivelyAndPrefersNewestItem() async {
    let runner = standardRunner()
    let importer = OnePasswordImporter(runner: runner, executable: "/opt/homebrew/bin/op")
    let lookup = await importer.lookup(emails: ["a@example.com"])
    #expect(lookup.entry(for: "A@example.COM") == .found(YearTokenSecret(fakeToken)!))
    // Liste, puis bbbb (le plus récent) suffit : aucun get de plus, un seul read, sur bbbb.
    #expect(runner.calls.count == 3)
    #expect(runner.calls[1][2] == "bbbbbbbbbbbbbbbbbbbbbbbbbb")
    #expect(runner.calls[2] == ["read", "op://vvvvvvvvvvvvvvvvvvvvvvvvvv/bbbbbbbbbbbbbbbbbbbbbbbbbb/credential"])
}

@Test func lookupGroupsAccountsInOnePassage() async {
    let runner = standardRunner()
    let importer = OnePasswordImporter(runner: runner, executable: "op")
    let lookup = await importer.lookup(emails: ["a@example.com", "b@example.com", "c@example.com"])
    #expect(lookup.entry(for: "a@example.com") == .found(YearTokenSecret(fakeToken)!))
    #expect(lookup.entry(for: "b@example.com") == .found(YearTokenSecret(fakeToken)!))
    #expect(lookup.entry(for: "c@example.com") == .notFound)
    // Une seule liste pour tous les comptes.
    let lists = runner.calls.filter { $0.count > 1 && $0[1] == "list" }.count
    let reads = runner.calls.filter { $0.first == "read" }.count
    #expect(lists == 1)
    #expect(reads == 2)
}

@Test func lookupWithNothingToSearchNeverCallsOp() async {
    let runner = standardRunner()
    let lookup = await OnePasswordImporter(runner: runner, executable: "op").lookup(emails: ["", "pas une adresse"])
    #expect(lookup == .completed([:]))
    #expect(runner.calls.isEmpty)
}

@Test func lookupRejectsSomethingThatIsNotAYearToken() async {
    let runner = standardRunner(read: { _ in ok(fakeAPIKey) })
    let lookup = await OnePasswordImporter(runner: runner, executable: "op").lookup(emails: ["b@example.com"])
    #expect(lookup.entry(for: "b@example.com") == .invalid)
    let failing = standardRunner(read: { _ in .exited(status: 1, stdout: Data()) })
    let failed = await OnePasswordImporter(runner: failing, executable: "op").lookup(emails: ["b@example.com"])
    #expect(failed.entry(for: "b@example.com") == .invalid)
}

@Test func lookupUnavailableWhenOpFailsOrTimesOut() async {
    let refused = FakeRunner { _ in .exited(status: 1, stdout: Data("[ERROR] authorization timeout".utf8)) }
    #expect(await OnePasswordImporter(runner: refused, executable: "op").lookup(emails: ["a@example.com"]) == .unavailable(.failed))
    let slow = FakeRunner { _ in .timedOut }
    #expect(await OnePasswordImporter(runner: slow, executable: "op").lookup(emails: ["a@example.com"]) == .unavailable(.timedOut))
    let missing = FakeRunner { _ in .launchFailed }
    #expect(await OnePasswordImporter(runner: missing, executable: "op").lookup(emails: ["a@example.com"]) == .unavailable(.notInstalled))
    let garbage = FakeRunner { _ in ok("pas du json") }
    #expect(await OnePasswordImporter(runner: garbage, executable: "op").lookup(emails: ["a@example.com"]) == .unavailable(.failed))
    // Délai dépassé pendant la lecture du jeton : tout le passage est abandonné.
    let lateTimeout = standardRunner(read: { _ in .timedOut })
    #expect(await OnePasswordImporter(runner: lateTimeout, executable: "op").lookup(emails: ["a@example.com"]) == .unavailable(.timedOut))
}

@Test func lookupSkipsItemsWhoseEmailCannotBeRead() async {
    let runner = FakeRunner { args in
        if args[1] == "list" { return ok(listJSON) }
        if args.first == "read" { return ok(fakeToken) }
        // bbbb illisible, aaaa sans e-mail, cccc = b@example.com.
        switch args[2] {
        case "bbbbbbbbbbbbbbbbbbbbbbbbbb": return .exited(status: 1, stdout: Data())
        case "aaaaaaaaaaaaaaaaaaaaaaaaaa": return ok("[]")
        default: return ok(emailField("b@example.com"))
        }
    }
    let lookup = await OnePasswordImporter(runner: runner, executable: "op").lookup(emails: ["b@example.com"])
    #expect(lookup.entry(for: "b@example.com") == .found(YearTokenSecret(fakeToken)!))
}

// MARK: - Règles

@Test func newAccountImportsTokenOrFallsBackToPrivateLogin() {
    let secret = YearTokenSecret(fakeToken)!
    let found = OnePasswordLookup.completed(["a@example.com": .found(secret)])
    #expect(OnePasswordRules.planForNewAccount(email: "A@example.com", lookup: found) == .importToken(secret))
    #expect(OnePasswordRules.planForNewAccount(email: "b@example.com", lookup: found) == .privateLogin)
    #expect(OnePasswordRules.planForNewAccount(email: "a@example.com",
                                               lookup: .completed(["a@example.com": .invalid])) == .privateLogin)
    for reason in [OnePasswordLookup.Unavailable.notInstalled, .failed, .timedOut, .cancelled] {
        #expect(OnePasswordRules.planForNewAccount(email: "a@example.com", lookup: .unavailable(reason)) == .privateLogin)
    }
}

@Test func startupCandidatesSkipAccountsWithTokenOrKnownMissing() {
    let ids = (0..<5).map { _ in UUID() }
    let accounts: [(id: UUID, email: String?)] = [
        (ids[0], "a@example.com"), (ids[1], "B@example.com"), (ids[2], nil), (ids[3], "c@example.com"), (ids[4], "d@example.com"),
    ]
    let candidates = OnePasswordRules.startupCandidates(accounts, hasYearToken: ["b@example.com"], knownMissing: ["c@example.com"])
    #expect(candidates == [ids[0], ids[4]])
    #expect(OnePasswordRules.startupCandidates([], hasYearToken: [], knownMissing: []).isEmpty)
}

@Test func missingSetFollowsLookupResults() {
    let secret = YearTokenSecret(fakeToken)!
    let lookup = OnePasswordLookup.completed(["a@example.com": .found(secret), "b@example.com": .notFound, "c@example.com": .invalid])
    #expect(OnePasswordRules.updatedMissing(["a@example.com", "z@example.com"], lookup: lookup)
            == ["b@example.com", "c@example.com", "z@example.com"])
    // Passage indisponible : rien n'est conclu.
    #expect(OnePasswordRules.updatedMissing(["z@example.com"], lookup: .unavailable(.timedOut)) == ["z@example.com"])
}

@Test func unauthorizedNeverReimportsTheSameRefusedToken() {
    let secret = YearTokenSecret(fakeToken)!
    #expect(!OnePasswordRules.shouldReplace(current: fakeToken, with: secret, trigger: .unauthorized))
    #expect(OnePasswordRules.shouldReplace(current: otherToken, with: secret, trigger: .unauthorized))
    #expect(OnePasswordRules.shouldReplace(current: nil, with: secret, trigger: .unauthorized))
    #expect(OnePasswordRules.shouldReplace(current: fakeToken, with: secret, trigger: .manual))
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
