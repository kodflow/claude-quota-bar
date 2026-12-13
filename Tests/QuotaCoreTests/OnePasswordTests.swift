import Foundation
import Testing
@testable import QuotaCore

// Fixtures fictives uniquement : aucun vrai jeton, aucune vraie adresse, aucun appel à `op`, aucun
// accès au trousseau. `op` est remplacé par un double injecté.
private let fakeToken = OnePassword.yearTokenPrefix + "01-" + String(repeating: "x", count: 24)
private let otherToken = OnePassword.yearTokenPrefix + "01-" + String(repeating: "y", count: 24)
/// Forme de clé d'API (pas un jeton d'un an), fictive.
private let fakeAPIKey = ["sk", "ant", "api03", "fictive"].joined(separator: "-")

/// Double du port d'exécution : répond selon les arguments, journalise appels et entrées.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [(arguments: [String], input: Data?, environment: [String: String]?)] = []
    let respond: @Sendable ([String], Data?) -> CommandOutcome

    init(_ respond: @escaping @Sendable ([String], Data?) -> CommandOutcome) {
        self.respond = respond
    }

    var calls: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return log.map(\.arguments)
    }

    var inputs: [Data?] {
        lock.lock()
        defer { lock.unlock() }
        return log.map(\.input)
    }

    var environments: [[String: String]?] {
        lock.lock()
        defer { lock.unlock() }
        return log.map(\.environment)
    }

    func run(executable: String, arguments: [String], input: Data?, environment: [String: String]?,
             timeout: TimeInterval) async -> CommandOutcome {
        record(arguments, input, environment)
        return respond(arguments, input)
    }

    private func record(_ arguments: [String], _ input: Data?, _ environment: [String: String]?) {
        lock.lock()
        log.append((arguments, input, environment))
        lock.unlock()
    }
}

private func ok(_ text: String) -> CommandOutcome { .exited(status: 0, stdout: Data(text.utf8), stderr: Data()) }
private func fail(_ stderr: String) -> CommandOutcome { .exited(status: 1, stdout: Data(), stderr: Data(stderr.utf8)) }

private let vaultV = #"{"id":"vvvvvvvvvvvvvvvvvvvvvvvvvv","name":"Coffre"}"#

/// Sortie de `op item list` : aaaa = a@ (tag), bbbb = a@ (tag, plus récent), cccc = b@ (tag),
/// dddd = d@ (API Credential sans tag, jeton d'un an), eeee = connexion (ignorée), ffff = f@ (API
/// Credential sans tag, clé d'API : ignorée).
private let listJSON = """
[
  {"id":"aaaa","vault":\(vaultV),"category":"API_CREDENTIAL","tags":["quotabar"],"updated_at":"2026-11-01T10:00:00Z"},
  {"id":"bbbb","vault":\(vaultV),"category":"API_CREDENTIAL","tags":["QuotaBar"],"updated_at":"2026-12-01T10:00:00Z"},
  {"id":"cccc","vault":\(vaultV),"category":"PASSWORD","tags":["quotabar"],"updated_at":"2026-10-01T10:00:00Z"},
  {"id":"dddd","vault":\(vaultV),"category":"API_CREDENTIAL","updated_at":"2026-09-01T10:00:00Z"},
  {"id":"eeee","vault":\(vaultV),"category":"LOGIN","updated_at":"2026-12-05T10:00:00Z"},
  {"id":"ffff","vault":\(vaultV),"category":"API_CREDENTIAL","updated_at":"2026-08-01T10:00:00Z"}
]
"""

/// Élément complet, tel que `op item get --reveal --format json` le rend (jeton fictif).
private func fullItem(id: String, category: String = "API_CREDENTIAL", tags: [String] = [], updated: String,
                      fields: String) -> String {
    let tagList = tags.map { "\"\($0)\"" }.joined(separator: ",")
    return #"{"id":"\#(id)","vault":\#(vaultV),"category":"\#(category)","tags":[\#(tagList)],"updated_at":"\#(updated)","fields":[\#(fields)]}"#
}

private func emailField(_ email: String) -> String {
    #"{"id":"x1","type":"STRING","label":"email","value":"\#(email)"}"#
}

private func credentialField(_ value: String) -> String {
    #"{"id":"credential","type":"CONCEALED","label":"credential","value":"\#(value)"}"#
}

private let fullItems: [String: String] = [
    "aaaa": fullItem(id: "aaaa", tags: ["quotabar"], updated: "2026-11-01T10:00:00Z",
                     fields: emailField("a@example.com") + "," + credentialField(otherToken)),
    "bbbb": fullItem(id: "bbbb", tags: ["QuotaBar"], updated: "2026-12-01T10:00:00Z",
                     fields: emailField("A@Example.com") + "," + credentialField(fakeToken)),
    "cccc": fullItem(id: "cccc", category: "PASSWORD", tags: ["quotabar"], updated: "2026-10-01T10:00:00Z",
                     fields: emailField("b@example.com") + #",{"id":"credential","label":"credential","value":"pas un jeton"}"#),
    "dddd": fullItem(id: "dddd", updated: "2026-09-01T10:00:00Z",
                     fields: emailField("d@example.com") + "," + credentialField(fakeToken)),
    "ffff": fullItem(id: "ffff", updated: "2026-08-01T10:00:00Z",
                     fields: emailField("f@example.com") + "," + credentialField(fakeAPIKey)),
]

/// `op item get -` : les éléments demandés sur l'entrée standard, à la suite (forme multi-objets).
private func getOutput(_ input: Data?) -> CommandOutcome {
    let ids = ((input.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[String: String]]) ?? []).compactMap { $0["id"] }
    return ok(ids.compactMap { fullItems[$0] }.joined(separator: "\n"))
}

private func standardRunner() -> FakeRunner {
    FakeRunner { args, input in
        switch (args.first, args.count > 1 ? args[1] : "") {
        case ("item", "list"): return ok(listJSON)
        case ("item", "get"): return getOutput(input)
        default: return fail("unknown command")
        }
    }
}

private func reader(_ runner: FakeRunner) -> OnePasswordReader<FakeRunner> {
    OnePasswordReader(runner: runner, executable: "/opt/homebrew/bin/op", environment: ["PATH": "/usr/bin"])
}

private func inputIDs(_ data: Data?) -> [String] {
    ((data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[String: String]]) ?? []).compactMap { $0["id"] }
}

// MARK: - Arguments et environnement

@Test func opArgumentsAreGroupedAndCarryNoSecret() {
    #expect(OnePassword.itemListArguments == ["item", "list", "--format", "json"])
    #expect(OnePassword.itemGetArguments == ["item", "get", "-", "--reveal", "--format", "json"])
    let input = OnePassword.itemGetInput([OnePasswordItem(id: "aaaa", vaultID: "v"), OnePasswordItem(id: "x;rm", vaultID: "v")])
    #expect(inputIDs(input) == ["aaaa"])
    #expect(OnePassword.isValidID("bbbbCCCC1234"))
    #expect(!OnePassword.isValidID(""))
    #expect(!OnePassword.isValidID("a/b"))
    #expect(!OnePassword.isValidID(String(repeating: "a", count: 65)))
}

@Test func opEnvironmentUsesTheAppIntegrationOnly() {
    let base = ["HOME": "/Users/x", "OP_SERVICE_ACCOUNT_TOKEN": "ops_fictif", "OP_CONNECT_HOST": "h", "OP_CONNECT_TOKEN": "t",
                "OP_SESSION_abc": "s", "OP_SESSION": "manuel", "OP_BIOMETRIC_UNLOCK_ENABLED": "false", "OP_ACCOUNT": "my.1password.com"]
    let environment = OnePassword.environment(base: base, path: "/a:/b")
    #expect(environment["OP_SERVICE_ACCOUNT_TOKEN"] == nil)
    #expect(environment["OP_CONNECT_HOST"] == nil && environment["OP_CONNECT_TOKEN"] == nil)
    #expect(environment["OP_SESSION_abc"] == nil)
    #expect(environment["OP_SESSION"] == nil)
    #expect(environment["OP_BIOMETRIC_UNLOCK_ENABLED"] == nil)
    #expect(environment["OP_ACCOUNT"] == "my.1password.com")
    #expect(environment["HOME"] == "/Users/x")
    #expect(environment["PATH"] == "/a:/b")
    #expect(OnePassword.environment(base: ["PATH": "/x"], path: nil)["PATH"] == "/x")
}

@Test func locateOpPrefersUsualPathsThenLoginPath() {
    #expect(OnePassword.locate(loginPath: "/x/bin:/y/bin", isExecutable: { $0 == "/opt/homebrew/bin/op" }) == "/opt/homebrew/bin/op")
    #expect(OnePassword.locate(loginPath: "/x/bin:/y/bin", isExecutable: { $0 == "/usr/local/bin/op" }) == "/usr/local/bin/op")
    #expect(OnePassword.locate(loginPath: "/x/bin:relative:/y/bin", isExecutable: { $0 == "/y/bin/op" }) == "/y/bin/op")
    #expect(OnePassword.locate(loginPath: "relative", isExecutable: { $0 == "relative/op" }) == nil)
    #expect(OnePassword.locate(loginPath: nil, isExecutable: { _ in false }) == nil)
}

@Test func yearTokenSecretIsValidatedAndNeverPrinted() {
    let secret = YearTokenSecret(" \(fakeToken)\n")
    #expect(secret?.value == fakeToken)
    #expect(secret.map { "\($0)" } == "<jeton masqué>")
    #expect(secret.map { String(reflecting: $0) } == "<jeton masqué>")
    #expect(!"\(OnePasswordEntry.found(secret!))".contains(OnePassword.yearTokenPrefix))
    let scan = OnePasswordScan(tokens: ["a@example.com": secret!])
    #expect(!String(describing: scan).contains(OnePassword.yearTokenPrefix))
    #expect(YearTokenSecret(fakeAPIKey) == nil)
    #expect(YearTokenSecret(OnePassword.yearTokenPrefix) == nil)
    #expect(YearTokenSecret("") == nil)
}

// MARK: - Analyse des sorties

@Test func listKeepsTaggedAndApiCredentialItemsOnly() throws {
    let items = try #require(OnePasswordParser.items(Data(listJSON.utf8)))
    #expect(items.map(\.id) == ["aaaa", "bbbb", "cccc", "dddd", "ffff"])
    #expect(items.first { $0.id == "bbbb" }?.tagged == true)
    #expect(items.first { $0.id == "dddd" }?.tagged == false)
    #expect(items.first?.vaultID == "vvvvvvvvvvvvvvvvvvvvvvvvvv")
    #expect(OnePasswordParser.items(Data("oops".utf8)) == nil)
}

@Test func objectsAcceptOneObjectAListOrASequence() {
    #expect(OnePasswordParser.objects(Data(#"{"id":"a"}"#.utf8)).count == 1)
    #expect(OnePasswordParser.objects(Data(#"[{"id":"a"},{"id":"b"}]"#.utf8)).count == 2)
    // Suite d'objets, accolades et guillemets échappés dans les chaînes compris.
    let sequence = "{\"id\":\"a\",\"v\":\"} {\\\"\"}\n{\"id\":\"b\",\"n\":{\"x\":1}}\n"
    #expect(OnePasswordParser.objects(Data(sequence.utf8)).compactMap { $0["id"] as? String } == ["a", "b"])
    #expect(OnePasswordParser.objects(Data("oops".utf8)).isEmpty)
}

private func object(_ json: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
}

@Test func emailIsFoundByFieldIdInAnyLanguage() {
    // Le libellé `email` l'emporte sur l'id `username`.
    let english = object(fullItem(id: "i", updated: "", fields: #"""
    {"id":"username","label":"username","value":"autre@example.com"},\#(credentialField(fakeToken)),\#(emailField("a@example.com"))
    """#))
    #expect(OnePasswordParser.email(english) == "a@example.com")
    let french = object(fullItem(id: "i", updated: "", fields: #"""
    {"id":"username","label":"Nom d'utilisateur","value":"fr@example.com"},{"id":"credential","label":"identifiant","value":"\#(fakeToken)"}
    """#))
    #expect(OnePasswordParser.email(french) == "fr@example.com")
    // Le jeton est lu par l'id `credential`, même sous un libellé traduit.
    #expect(OnePasswordParser.credential(french)?.value == fakeToken)
    let typed = object(fullItem(id: "i", updated: "", fields: #"{"id":"zz","type":"EMAIL","label":"Courriel","value":"b@example.com"}"#))
    #expect(OnePasswordParser.email(typed) == "b@example.com")
}

@Test func itemWithoutEmailOrTokenIsIgnored() {
    let none = object(fullItem(id: "i", updated: "", fields: credentialField(fakeToken) + #",{"id":"notesPlain","label":"notes","value":"a@example.com"}"#))
    #expect(OnePasswordParser.email(none) == nil)
    let login = object(fullItem(id: "i", updated: "", fields: #"{"id":"username","label":"Nom d'utilisateur","value":"utilisateur"}"#))
    #expect(OnePasswordParser.email(login) == nil)
    // Le jeton n'est jamais pris pour un e-mail.
    let tokenOnly = object(fullItem(id: "i", updated: "", fields: #"{"id":"credential","label":"email","type":"CONCEALED","value":"\#(fakeToken)"}"#))
    #expect(OnePasswordParser.email(tokenOnly) == nil)
    let apiKey = object(fullItem(id: "i", updated: "", fields: credentialField(fakeAPIKey)))
    #expect(OnePasswordParser.credential(apiKey) == nil)
}

@Test func scanPrefersNewestItemAndMarksInvalidTaggedItems() {
    let objects = fullItems.values.map(object)
    let scan = OnePasswordScan.make(objects: objects)
    // a@ : bbbb (le plus récent) l'emporte sur aaaa.
    #expect(scan.entry(for: "a@example.com") == .found(YearTokenSecret(fakeToken)!))
    #expect(scan.items["a@example.com"]?.id == "bbbb")
    // b@ : élément au tag sans jeton valable.
    #expect(scan.entry(for: "b@example.com") == .invalid)
    // d@ : API Credential sans tag, avec un jeton d'un an.
    #expect(scan.entry(for: "D@example.com") == .found(YearTokenSecret(fakeToken)!))
    // f@ : API Credential sans tag avec une clé d'API : ignoré.
    #expect(scan.entry(for: "f@example.com") == .notFound)
    #expect(scan.entry(for: "z@example.com") == .notFound)
}

@Test func newestInvalidItemFallsBackToOlderValidOne() {
    let newest = fullItem(id: "n1", tags: ["quotabar"], updated: "2026-12-10T10:00:00Z",
                          fields: emailField("a@example.com") + #",{"id":"credential","value":""}"#)
    let older = fullItem(id: "o1", tags: ["quotabar"], updated: "2026-01-10T10:00:00Z",
                         fields: emailField("a@example.com") + "," + credentialField(otherToken))
    let scan = OnePasswordScan.make(objects: [object(newest), object(older)])
    #expect(scan.entry(for: "a@example.com") == .found(YearTokenSecret(otherToken)!))
    #expect(scan.items["a@example.com"]?.id == "o1")
}

// MARK: - Appels op regroupés

@Test func readAllMakesExactlyTwoCalls() async throws {
    let runner = standardRunner()
    let scan = try await reader(runner).readAll().get()
    // Une liste, puis UN item get pour tous les éléments retenus (jamais d'op read par élément).
    #expect(runner.calls == [OnePassword.itemListArguments, OnePassword.itemGetArguments])
    #expect(inputIDs(runner.inputs[1]) == ["aaaa", "bbbb", "cccc", "dddd", "ffff"])
    #expect(runner.inputs[0] == nil)
    #expect(runner.environments.allSatisfy { $0?["OP_SERVICE_ACCOUNT_TOKEN"] == nil })
    #expect(scan.tokens.keys.sorted() == ["a@example.com", "d@example.com"])
}

@Test func readOfKnownItemsIsASingleCall() async throws {
    let runner = standardRunner()
    let scan = try await reader(runner).read(items: [OnePasswordItem(id: "dddd", vaultID: "v", tagged: false)]).get()
    #expect(runner.calls == [OnePassword.itemGetArguments])
    #expect(inputIDs(runner.inputs[0]) == ["dddd"])
    #expect(scan.entry(for: "d@example.com") == .found(YearTokenSecret(fakeToken)!))
}

@Test func nothingToReadMeansNoCall() async throws {
    let runner = standardRunner()
    let scan = try await reader(runner).read(items: []).get()
    #expect(runner.calls.isEmpty)
    #expect(scan == OnePasswordScan())
    let empty = FakeRunner { args, _ in args[1] == "list" ? ok("[]") : fail("x") }
    _ = await reader(empty).readAll()
    #expect(empty.calls == [OnePassword.itemListArguments])
}

@Test func failuresAreClassifiedForThePanel() async {
    func outcome(_ result: CommandOutcome) async -> OnePasswordUnavailable? {
        let runner = FakeRunner { _, _ in result }
        if case .failure(let reason) = await reader(runner).readAll() { return reason }
        return nil
    }
    #expect(await outcome(fail("[ERROR] authorization prompt dismissed, please try again")) == .denied)
    #expect(await outcome(fail("[ERROR] 1Password CLI couldn't connect to the 1Password desktop app")) == .integrationOff)
    #expect(await outcome(fail("[ERROR] no account found for filter")) == .integrationOff)
    #expect(await outcome(fail("[ERROR] network unreachable")) == .failed)
    #expect(await outcome(.timedOut) == .timedOut)
    #expect(await outcome(.launchFailed) == .notInstalled)
    #expect(await outcome(.cancelled) == .cancelled)
    #expect(await outcome(ok("pas du json")) == .failed)
    for reason in [OnePasswordUnavailable.notInstalled, .integrationOff, .denied, .failed, .timedOut, .cancelled] {
        #expect(!reason.message.isEmpty)
    }
}

// MARK: - Jetons en mémoire

private let tokenA = YearTokenSecret(fakeToken)!
private let tokenB = YearTokenSecret(otherToken)!

@Test func vaultStatusFollowsTheFirstRead() {
    var vault = TokenVault()
    #expect(vault.status(for: nil, reading: false) == .noEmail)
    #expect(vault.status(for: "a@example.com", reading: true) == .reading)
    vault.recordFailure(.integrationOff)
    #expect(vault.status(for: "a@example.com", reading: false) == .unavailable(.integrationOff))
    vault.applyAll(OnePasswordScan(tokens: ["a@example.com": tokenA], invalid: ["b@example.com"]))
    #expect(vault.failure == nil)
    #expect(vault.status(for: "A@example.com", reading: false) == .present)
    #expect(vault.status(for: "b@example.com", reading: false) == .invalid)
    #expect(vault.status(for: "c@example.com", reading: false) == .missing)
    #expect(AccountTokenStatus.missing.message == "Sans jeton (1Password)")
    #expect(AccountTokenStatus.present.message == nil)
    // Un échec ultérieur garde les jetons déjà lus.
    vault.recordFailure(.denied)
    #expect(vault.token(for: "a@example.com") == tokenA)
    #expect(vault.status(for: "c@example.com", reading: false) == .missing)
}

@Test func reloadOfOneAccountLeavesTheOthersAlone() {
    var vault = TokenVault()
    let itemA = OnePasswordItem(id: "aaaa", vaultID: "v")
    vault.applyAll(OnePasswordScan(tokens: ["a@example.com": tokenA, "b@example.com": tokenA],
                                   items: ["a@example.com": itemA, "b@example.com": OnePasswordItem(id: "bbbb", vaultID: "v")]))
    vault.apply(OnePasswordScan(tokens: ["a@example.com": tokenB, "b@example.com": tokenB], items: ["a@example.com": itemA]),
                emails: ["A@example.com"])
    #expect(vault.token(for: "a@example.com") == tokenB)
    #expect(vault.token(for: "b@example.com") == tokenA)
    // Jeton disparu de 1Password, le compte passe « sans jeton ».
    vault.apply(OnePasswordScan(), emails: ["b@example.com"])
    #expect(vault.status(for: "b@example.com", reading: false) == .missing)
}

@Test func reloadPlanReadsKnownItemsOnly() {
    var vault = TokenVault()
    #expect(vault.plan(for: .account("a@example.com")) == .readAll)
    let itemA = OnePasswordItem(id: "aaaa", vaultID: "v")
    vault.applyAll(OnePasswordScan(tokens: ["a@example.com": tokenA], items: ["a@example.com": itemA]))
    #expect(vault.plan(for: .account("A@example.com")) == .readItems([itemA]))
    #expect(vault.plan(for: .emails(["a@example.com", "z@example.com"])) == .readAll)
    #expect(vault.plan(for: .all) == .readAll)
    #expect(TokenVault.needsFullRead(after: OnePasswordScan(), emails: ["a@example.com"]))
    #expect(!TokenVault.needsFullRead(after: OnePasswordScan(tokens: ["a@example.com": tokenA]), emails: ["a@example.com"]))
    // Élément connu devenu invalide : un autre élément peut encore avoir un jeton valable.
    #expect(TokenVault.needsFullRead(after: OnePasswordScan(invalid: ["a@example.com"]), emails: ["a@example.com"]))
}

@Test func untrackedEmailsAreOfferedNeverAdded() {
    var vault = TokenVault()
    vault.applyAll(OnePasswordScan(tokens: ["a@example.com": tokenA, "n@example.com": tokenA]))
    #expect(vault.untracked(trackedEmails: ["A@Example.com"]) == ["n@example.com"])
}

// MARK: - Regroupement des relectures

@Test func reloadsAreCoalescedIntoOneFollowUp() {
    var queue = ReloadQueue()
    func request(_ scope: ReloadScope) -> ReloadScope? { queue.request(scope) }
    func finish() -> ReloadScope? { queue.finish() }
    #expect(request(.all) == .all)
    #expect(queue.isBusy)
    // Couverte par la lecture complète en cours : aucune lecture de plus.
    #expect(request(.account("a@example.com")) == nil)
    #expect(queue.pending == nil)
    #expect(finish() == nil)
    #expect(!queue.isBusy)

    #expect(request(.account("a@example.com")) == .emails(["a@example.com"]))
    #expect(request(.account("a@example.com")) == nil)
    #expect(request(.account("b@example.com")) == nil)
    #expect(request(.account("c@example.com")) == nil)
    // Les demandes arrivées pendant la lecture partent ensemble, en une seule lecture.
    #expect(finish() == .emails(["b@example.com", "c@example.com"]))
    #expect(request(.all) == nil)
    #expect(finish() == .all)
    #expect(finish() == nil)
}

@Test func reloadScopeTellsWhichAccountsItCovers() {
    #expect(ReloadScope.all.includes("x@example.com"))
    #expect(ReloadScope.account("a@example.com").includes(" A@Example.com"))
    #expect(!ReloadScope.account("a@example.com").includes("b@example.com"))
    #expect(!ReloadScope.all.includes(nil))
}

@Test func unreadableItemGetOutputIsAFailureNotAnEmptyScan() async {
    #expect(OnePasswordParser.readableObjects(Data("  \n".utf8))?.isEmpty == true)
    #expect(OnePasswordParser.readableObjects(Data("[]".utf8))?.isEmpty == true)
    #expect(OnePasswordParser.readableObjects(Data("oops".utf8)) == nil)
    #expect(OnePasswordParser.readableObjects(Data("[1,2]".utf8)) == nil)
    #expect(OnePasswordParser.readableObjects(Data(#"{"id":"a"} garbage {"#.utf8)) == nil)
    #expect(OnePasswordParser.readableObjects(Data("{\"id\":\"a\"}\n{\"id\":\"b\"}".utf8))?.count == 2)
    let garbled = FakeRunner { args, _ in args[1] == "list" ? ok(listJSON) : ok("<html>oops</html>") }
    #expect(await reader(garbled).readAll() == .failure(.failed))
    // Une sortie vide reste un succès : des jetons retirés de 1Password doivent disparaître.
    let empty = FakeRunner { args, _ in args[1] == "list" ? ok(listJSON) : ok("") }
    #expect(await reader(empty).readAll() == .success(OnePasswordScan()))
}

@Test func reloadScopeMergeAndCover() {
    #expect(ReloadScope.emails(["a"]).merged(with: .all) == .all)
    #expect(ReloadScope.emails(["a"]).merged(with: .emails(["b"])) == .emails(["a", "b"]))
    #expect(ReloadScope.all.covers(.emails(["a"])))
    #expect(!ReloadScope.emails(["a"]).covers(.all))
    #expect(ReloadScope.emails(["a", "b"]).covers(.emails(["a"])))
    #expect(ReloadScope.account(" A@Example.com ") == .emails(["a@example.com"]))
}

@Test func unauthorizedTriggersOneReloadPerEpisode() {
    var guardState = UnauthorizedReloadGuard()
    let id = UUID()
    let first = guardState.shouldReload(id)
    let second = guardState.shouldReload(id)
    guardState.reset(id)
    let afterReset = guardState.shouldReload(id)
    #expect(first && !second && afterReset)
}

@Test func onePasswordLogCarriesNoSecret() {
    let entry = OnePasswordLogEntry(at: Date(timeIntervalSince1970: 1_800_000_000), trigger: .startup,
                                    command: "item-list+item-get", items: 3, outcome: OnePasswordLogEntry.outcome(nil))
    #expect(entry.line.hasSuffix(" trigger=startup op=item-list+item-get items=3 outcome=ok\n"))
    #expect(OnePasswordLogEntry.outcome(.denied) == "denied")
    #expect(LogRotation.shouldRotate(existingSize: LogRotation.maximumSize, incoming: 1))
    #expect(!LogRotation.shouldRotate(existingSize: 0, incoming: LogRotation.maximumSize + 1))
}

// MARK: - Exécution réelle (shell, jamais op)

@Test func processRunnerReadsBothOutputsInMemory() async {
    let outcome = await ProcessCommandRunner().run(executable: "/bin/sh", arguments: ["-c", "printf hello; printf err >&2; exit 3"],
                                                   input: nil, environment: nil, timeout: 10)
    #expect(outcome == .exited(status: 3, stdout: Data("hello".utf8), stderr: Data("err".utf8)))
}

@Test func processRunnerFeedsStandardInput() async {
    let outcome = await ProcessCommandRunner().run(executable: "/bin/cat", arguments: [], input: Data(#"[{"id":"a"}]"#.utf8),
                                                   environment: nil, timeout: 10)
    #expect(outcome == .exited(status: 0, stdout: Data(#"[{"id":"a"}]"#.utf8), stderr: Data()))
}

@Test func processRunnerSurvivesAChildThatClosedItsInput() async {
    // 4 Mo : l'écriture continue après la fin du fils, qui n'a jamais lu son entrée. Sans
    // protection contre SIGPIPE, ce test tuerait le processus de test.
    let big = Data(repeating: 0x41, count: 4 * 1024 * 1024)
    let outcome = await ProcessCommandRunner().run(executable: "/bin/sh", arguments: ["-c", "exec 0<&-; exit 0"], input: big,
                                                   environment: nil, timeout: 10)
    #expect(outcome == .exited(status: 0, stdout: Data(), stderr: Data()))
}

@Test func processRunnerTerminatesAfterTimeout() async {
    let started = Date()
    let outcome = await ProcessCommandRunner(grace: 2).run(executable: "/bin/sh", arguments: ["-c", "sleep 30"],
                                                           input: nil, environment: nil, timeout: 0.5)
    #expect(outcome == .timedOut)
    #expect(Date().timeIntervalSince(started) < 10)
}

@Test func processRunnerReportsMissingExecutable() async {
    let outcome = await ProcessCommandRunner().run(executable: "/nonexistent/op", arguments: [], input: nil,
                                                   environment: nil, timeout: 5)
    #expect(outcome == .launchFailed)
}

@Test func processRunnerStopsOnCancellation() async {
    let started = Date()
    let task = Task {
        await ProcessCommandRunner(grace: 2).run(executable: "/bin/sh", arguments: ["-c", "sleep 30"], input: nil,
                                                 environment: nil, timeout: 30)
    }
    try? await Task.sleep(nanoseconds: 300_000_000)
    task.cancel()
    let outcome = await task.value
    #expect(outcome == .cancelled)
    #expect(Date().timeIntervalSince(started) < 10)
}
