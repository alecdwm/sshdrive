import Foundation
import XCTest
import SSHProcess
@testable import AgentCore

/// The last-error sentence `status` prints in place of `Permission denied (publickey)`
/// when the refusal followed a prompt the askpass answered empty because nothing was
/// stored (docs/design/secrets.md).
final class UnstoredSecretAdviceTests: XCTestCase {

    private let home = NSHomeDirectory()

    func testAMissingPassphraseNamesTheKeyAndTheCommandThatStoresIt() {
        XCTAssertEqual(
            UnstoredSecretAdvice.sentence(
                classification: .authenticationFailed,
                unstoredSecrets: ["passphrase:\(home)/.ssh/id_lab"], locationName: "talisapp"),
            "the passphrase for ~/.ssh/id_lab is not stored; run `sshdrive auth talisapp`")
    }

    /// Each one once, in the order `ssh` asked for them.
    func testSeveralAreNamedOnceEachInTheOrderAsked() {
        XCTAssertEqual(
            UnstoredSecretAdvice.sentence(
                classification: .passwordRefused,
                unstoredSecrets: [
                    "passphrase:/keys/id_a", "password:alec@nas.example:22",
                    "passphrase:/keys/id_a",
                ],
                locationName: "nas"),
            "the passphrase for /keys/id_a and the password for alec@nas.example are not stored; run `sshdrive auth nas`"
        )
        XCTAssertEqual(
            UnstoredSecretAdvice.sentence(
                classification: .authenticationFailed,
                unstoredSecrets: ["passphrase:/keys/id_a", "passphrase:/keys/id_b", "passphrase:/keys/id_c"],
                locationName: "nas"),
            "the passphrase for /keys/id_a, the passphrase for /keys/id_b and the passphrase for /keys/id_c are not stored; run `sshdrive auth nas`"
        )
    }

    /// The command is meant to be pasted, so a name the shell would split or read as an
    /// option is quoted.
    func testTheNameIsSpelledTheWayItHasToBeTyped() {
        XCTAssertEqual(
            UnstoredSecretAdvice.sentence(
                classification: .authenticationFailed,
                unstoredSecrets: ["password:alec@nas.example:22"], locationName: "My NAS"),
            "the password for alec@nas.example is not stored; run `sshdrive auth 'My NAS'`")
        XCTAssertEqual(UnstoredSecretAdvice.argument("lab.cfg_2"), "lab.cfg_2")
        XCTAssertEqual(UnstoredSecretAdvice.argument("-nas"), "'-nas'")
        XCTAssertEqual(UnstoredSecretAdvice.argument("it's"), "'it'\\''s'")
    }

    /// Only a refusal is blamed on a missing secret. A connection that failed some other
    /// way after the prompt, or a list with no account in it, keeps `ssh`'s own words.
    func testOnlyARefusalWithAnAccountInItGetsTheSentence() {
        let accounts = ["passphrase:/keys/id_a"]
        for classification: SSHExitClassification in [
            .transient, .masterLost, .hostKeyFailed, .authenticationDeadline, .keyAgentNotReady,
            .channelLimitReached, .clean,
        ] {
            XCTAssertNil(
                UnstoredSecretAdvice.sentence(
                    classification: classification, unstoredSecrets: accounts,
                    locationName: "nas"),
                "\(classification)")
        }
        XCTAssertNil(
            UnstoredSecretAdvice.sentence(
                classification: .authenticationFailed, unstoredSecrets: [], locationName: "nas"))
        XCTAssertNil(
            UnstoredSecretAdvice.sentence(
                classification: .authenticationFailed, unstoredSecrets: ["not-an-account"],
                locationName: "nas"))
    }
}
