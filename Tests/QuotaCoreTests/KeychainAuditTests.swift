import Foundation
import Testing
@testable import QuotaCore

// Fixtures fictives uniquement : aucun vrai jeton, aucun vrai service de l'utilisateur.
private let fakeToken = OnePassword.yearTokenPrefix + "01-" + String(repeating: "x", count: 24)
private let otherToken = OnePassword.yearTokenPrefix + "01-" + String(repeating: "y", count: 24)

// MARK: - Invite permise ?

@Test func promptOnlyOnExplicitGesture() {
    #expect(KeychainPolicy.allowsPrompt(gesture: true))
    #expect(!KeychainPolicy.allowsPrompt(gesture: false))
}

@Test func toolFailureWithoutGestureNeverReachesTheFramework() {
    let failures: [KeychainStatus] = [.exit(36), .exit(51), .exit(1), .timedOut, .launchFailed, .emptyOutput]
    for status in failures {
        #expect(KeychainPolicy.afterToolFailure(status, gesture: false) == .requireGesture)
        #expect(KeychainPolicy.afterToolFailure(status, gesture: true) == .frameworkWithPrompt)
    }
}

@Test func toolNotFoundIsAbsenceWithOrWithoutGesture() {
    #expect(KeychainPolicy.afterToolFailure(.exit(44), gesture: false) == .notFound)
    #expect(KeychainPolicy.afterToolFailure(.exit(44), gesture: true) == .notFound)
}

@Test func statusClassification() {
    #expect(KeychainStatus.exit(44).isNotFound)
    #expect(KeychainStatus.osStatus(-25300).isNotFound)
    #expect(!KeychainStatus.osStatus(-25308).isNotFound)
    #expect(KeychainStatus.exit(0).isSuccess)
    #expect(KeychainStatus.osStatus(0).isSuccess)
    #expect(!KeychainStatus.timedOut.isSuccess)
    #expect(!KeychainStatus.timedOut.isNotFound)
}

// MARK: - Journal

@Test func logsEveryToolFailureAndEveryFrameworkDataOrWriteAccess() {
    #expect(KeychainPolicy.shouldLog(path: .tool, operation: .data, status: .exit(36)))
    #expect(KeychainPolicy.shouldLog(path: .tool, operation: .data, status: .timedOut))
    #expect(KeychainPolicy.shouldLog(path: .tool, operation: .data, status: .exit(44)))
    #expect(!KeychainPolicy.shouldLog(path: .tool, operation: .data, status: .exit(0)))
    for operation in [KeychainOperation.data, .delete, .add] {
        #expect(KeychainPolicy.shouldLog(path: .framework, operation: operation, status: .osStatus(0)))
        #expect(KeychainPolicy.shouldLog(path: .framework, operation: operation, status: .osStatus(-25308)))
    }
}

@Test func attributeReadsAreLoggedOnlyOnUnexpectedFailures() {
    #expect(!KeychainPolicy.shouldLog(path: .framework, operation: .attributes, status: .osStatus(0)))
    #expect(!KeychainPolicy.shouldLog(path: .framework, operation: .attributes, status: .osStatus(-25300)))
    #expect(KeychainPolicy.shouldLog(path: .framework, operation: .attributes, status: .osStatus(-25308)))
}

@Test func logLineCarriesServicePathStatusAndGestureOnly() {
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    let entry = KeychainLogEntry(at: at, service: "Claude Code-credentials-0123abcd", path: .tool,
                                 operation: .data, status: .exit(36), gesture: false)
    #expect(entry.line == "\(RFC3339.format(at)) service=\"Claude Code-credentials-0123abcd\" path=tool op=data"
        + " status=exit:36 gesture=no\n")
    let framework = KeychainLogEntry(at: at, service: "s", path: .framework, operation: .delete,
                                     status: .osStatus(-25308), gesture: true)
    #expect(framework.line.hasSuffix(" path=framework op=delete status=osstatus:-25308 gesture=yes\n"))
}

@Test func logLineStaysOnOneLineAndBounded() {
    let entry = KeychainLogEntry(at: Date(timeIntervalSince1970: 0), service: "a\"b\\c\nd\u{7}" + String(repeating: "z", count: 500),
                                 path: .tool, operation: .data, status: .timedOut, gesture: false)
    let line = entry.line
    #expect(line.filter { $0 == "\n" }.count == 1)
    #expect(line.contains("service=\"a\\\"b\\\\c\\nd?"))
    #expect(line.count < KeychainLogEntry.maxServiceLength + 200)
}

@Test func logRotatesPastTheLimit() {
    #expect(!KeychainLogRotation.shouldRotate(existingSize: 0, incoming: 100))
    #expect(!KeychainLogRotation.shouldRotate(existingSize: 1000, incoming: 100))
    #expect(!KeychainLogRotation.shouldRotate(existingSize: KeychainLogRotation.limit - 100, incoming: 100))
    #expect(KeychainLogRotation.shouldRotate(existingSize: KeychainLogRotation.limit - 99, incoming: 100))
    #expect(KeychainLogRotation.limit == 256 * 1024)
}

// MARK: - 1Password : un jeton illisible n'est pas un jeton absent

@Test func gestureTriggers() {
    #expect(OnePasswordTrigger.manual.isExplicitGesture)
    #expect(OnePasswordTrigger.accountAdded.isExplicitGesture)
    #expect(OnePasswordTrigger.rotation.isExplicitGesture)
    #expect(!OnePasswordTrigger.startup.isExplicitGesture)
    #expect(!OnePasswordTrigger.resync.isExplicitGesture)
    #expect(!OnePasswordTrigger.unauthorized.isExplicitGesture)
}

@Test func automaticPassNeverWritesOverAnUnreadableToken() {
    let secret = YearTokenSecret(fakeToken)!
    for trigger in [OnePasswordTrigger.startup, .resync, .unauthorized] {
        #expect(!OnePasswordRules.shouldStore(current: .unreadable, with: secret, trigger: trigger))
        #expect(OnePasswordRules.shouldStore(current: .absent, with: secret, trigger: trigger))
        #expect(!OnePasswordRules.shouldStore(current: .found(fakeToken), with: secret, trigger: trigger))
        #expect(OnePasswordRules.shouldStore(current: .found(otherToken), with: secret, trigger: trigger))
    }
    for trigger in [OnePasswordTrigger.manual, .accountAdded] {
        #expect(OnePasswordRules.shouldStore(current: .unreadable, with: secret, trigger: trigger))
        #expect(OnePasswordRules.shouldStore(current: .found(fakeToken), with: secret, trigger: trigger))
    }
}

@Test func keychainReadValue() {
    #expect(KeychainRead.found("x").value == "x")
    #expect(KeychainRead<String>.absent.value == nil)
    #expect(KeychainRead<String>.unreadable.value == nil)
}
