import Foundation
import XCTest
import SSHProcess
@testable import AgentCore

/// Which stops disconnect a location's domain, and the sentence Finder shows for each
/// (docs/design/offline.md).
final class DomainDisconnectionTests: XCTestCase {

    private func reason(
        _ classification: SSHExitClassification, lastError: String? = nil,
        unstoredSecrets: [String] = [], name: String = "nas", port: Int? = nil
    ) -> String? {
        DomainDisconnection.reason(
            classification: classification, lastError: lastError,
            unstoredSecrets: unstoredSecrets, locationName: name, host: "nas.local", port: port)
    }

    /// A refused password is the breaker's own sentence, with the location's name spelled
    /// the way it has to be typed.
    func testARefusedPasswordShowsTheBreakersSentence() {
        XCTAssertEqual(
            reason(.passwordRefused, lastError: "Permission denied (password).", name: "My NAS"),
            "the server refused the password; not retried until `sshdrive auth 'My NAS'`, "
                + "`sshdrive debug breaker 'My NAS' --connect`, a `set` or `sshdrive agent restart`")
    }

    /// A refusal after a prompt nothing was stored for says what to store, as `status` does.
    func testARefusalWithNothingStoredSaysWhatToStore() {
        XCTAssertEqual(
            reason(.passwordRefused, unstoredSecrets: ["password:alec@nas.local:22"]),
            "the password for alec@nas.local is not stored; run `sshdrive auth nas`")
    }

    /// A changed key carries the commands that remove the old entry and accept the new one.
    func testAChangedHostKeyShowsTheCommandsThatEndIt() {
        XCTAssertEqual(
            reason(.hostKeyFailed, lastError: HostKeyAdviceTests.changedKey("[nas.local]:2201")),
            "the server's host key changed. If the server really has a new key, run: "
                + "ssh-keygen -R '[nas.local]:2201', then sshdrive auth nas")
    }

    /// A key `known_hosts` does not hold is retried on the slow schedule, so its domain
    /// stays connected, and so does one whose text was not kept.
    func testAnUnknownHostKeyLeavesTheDomainConnected() {
        let unknown = "No ED25519 host key is known for nas.local and you have requested "
            + "strict checking.\r\nHost key verification failed.\r\n"
        XCTAssertNil(reason(.hostKeyFailed, lastError: unknown))
        XCTAssertNil(reason(.hostKeyFailed, lastError: nil))
    }

    /// A refused key and a key agent that is not ready are retried, a deadline stop is
    /// re-armed by a request that has to reach the extension (`MQ-038`), and everything else
    /// is an outage: none of them disconnects.
    func testEveryOtherStopLeavesTheDomainConnected() {
        for classification: SSHExitClassification in [
            .clean, .masterLost, .authenticationFailed, .authenticationDeadline,
            .keyAgentNotReady, .channelLimitReached, .transient,
        ] {
            XCTAssertNil(
                reason(
                    classification, lastError: HostKeyAdviceTests.changedKey("nas.local"),
                    unstoredSecrets: ["passphrase:/keys/id_a"]),
                "\(classification.rawValue) disconnected the domain")
        }
    }
}
