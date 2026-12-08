import XCTest

@testable import Secrets

/// The items an `ssh -G` resolution can be answered from, which `sshdrive remove` decides
/// on (docs/design/secrets.md, docs/design/cli.md). The rule is only as good as its
/// agreement with the broker, so each case asks the broker itself which item a prompt
/// from that resolution is keyed under.
final class ReachableSecretsTests: XCTestCase {

    private let nas = SSHDestination(user: "alec", hostname: "NAS.Example", port: 2222)

    /// The item the broker files a prompt under for an `ssh` with this resolution: the
    /// key of the miss it records when the keychain has nothing.
    private func keyTheBrokerUses(prompt: String, resolution: SSHResolution) -> SecretKey? {
        let broker = AskpassBroker(
            store: InMemorySecretsStore(), resolver: StaticSSHResolver(fallback: resolution),
            ancestry: StaticProcessAncestry([:]))
        let harness = AskpassHarness(broker: broker, resolution: resolution)
        harness.prompt(prompt)
        return harness.misses.first?.key
    }

    func testTheDestinationsPasswordAndEachIdentityFilesPassphrase() {
        let resolution = SSHResolution(
            destination: nas, identityFiles: ["/Users/alec/.ssh/id_nas", "/Users/alec/.ssh/id_lab"])
        let reachable = ReachableSecrets(resolution)

        XCTAssertEqual(
            reachable.keys,
            [
                .password(nas), .passphrase(path: "/Users/alec/.ssh/id_nas"),
                .passphrase(path: "/Users/alec/.ssh/id_lab"),
            ])
        XCTAssertEqual(
            keyTheBrokerUses(prompt: "alec@nas.example's password: ", resolution: resolution),
            .password(nas))
        for file in resolution.identityFiles {
            XCTAssertEqual(
                keyTheBrokerUses(
                    prompt: "Enter passphrase for key '\(file)': ", resolution: resolution),
                .passphrase(path: file))
        }
        XCTAssertEqual(reachable.keys.first { $0.account.hasPrefix("password:") }?.account,
                       "password:alec@nas.example:2222", "lower-cased, as ssh prints it")
        XCTAssertFalse(
            reachable.includes(.password(SSHDestination(user: "bob", hostname: "nas.example", port: 2222))),
            "another account on the same host is another item")
        XCTAssertFalse(
            reachable.includes(.password(SSHDestination(user: "alec", hostname: "nas.example", port: 22))),
            "and so is another port")
    }

    /// SQ-048: the prompt prints the path through `%.100s`, and the broker maps it back
    /// onto the identity list only when one file begins that way. Both outcomes are what
    /// the rule has to predict.
    func testALongPathIsKeyedTheWayTheBrokerMapsItsTruncatedPrompt() {
        let directory = "/Users/alec/Library/Group Containers/" + String(repeating: "x", count: 70)
        let unique = SSHResolution(
            destination: nas, identityFiles: ["\(directory)/id_long", "/Users/alec/.ssh/id_nas"])
        let shared = SSHResolution(
            destination: nas, identityFiles: ["\(directory)/id_one", "\(directory)/id_two"])
        XCTAssertGreaterThan("\(directory)/id_one".utf8.count, 100)

        for resolution in [unique, shared] {
            let reachable = ReachableSecrets(resolution)
            for file in resolution.identityFiles {
                let prompted = "Enter passphrase for key '\(ReachableSecrets.promptText(file))': "
                let key = keyTheBrokerUses(prompt: prompted, resolution: resolution)
                XCTAssertNotNil(key)
                if let key { XCTAssertTrue(reachable.keys.contains(key), "\(key)") }
            }
        }
        XCTAssertTrue(
            ReachableSecrets(unique).keys.contains(.passphrase(path: "\(directory)/id_long")),
            "one file begins that way, so the full path")
        XCTAssertTrue(
            ReachableSecrets(shared).keys.contains(
                .passphrase(path: ReachableSecrets.promptText("\(directory)/id_one"))),
            "two do, so the prompt's own words")
    }

    /// `ssh -G` prints an identity file before `ssh` expands its tokens, and the prompt
    /// names the expanded path, so no key can be spelled from it; a passphrase item counts
    /// when the file could expand to its path, and nothing else does.
    func testAnIdentityFileWithTokensReachesThePathsItCouldExpandTo() {
        let resolution = SSHResolution(
            destination: nas, identityFiles: ["/Users/alec/.ssh/%r@%h", "/keys/${KEYSET}/id"])
        let reachable = ReachableSecrets(resolution)

        XCTAssertEqual(reachable.keys, [.password(nas)], "no passphrase key is spelled out")
        XCTAssertEqual(
            reachable.unexpandedIdentityFiles, ["/Users/alec/.ssh/%r@%h", "/keys/${KEYSET}/id"])
        let expanded = SecretKey.passphrase(path: "/Users/alec/.ssh/alec@nas.example")
        XCTAssertEqual(
            keyTheBrokerUses(
                prompt: "Enter passphrase for key '/Users/alec/.ssh/alec@nas.example': ",
                resolution: resolution),
            expanded, "the broker keys the expanded path, which the resolution never spells")
        XCTAssertTrue(reachable.includes(expanded))
        XCTAssertTrue(reachable.includes(.passphrase(path: "/keys/work/id")))
        XCTAssertFalse(reachable.includes(.passphrase(path: "/Users/alec/.ssh/id_nas")),
                       "no `@`, so not `%r@%h`")
        XCTAssertFalse(reachable.includes(.passphrase(path: "/keys/work/id_other")))
        XCTAssertFalse(reachable.includes(.passphrase(path: "/elsewhere/alec@nas")))
    }

    func testTheTokenGrammar() {
        func could(_ pattern: String, _ path: String) -> Bool {
            ReachableSecrets.identityFile(pattern, couldExpandTo: path)
        }
        XCTAssertTrue(could("/k/100%%/id", "/k/100%/id"), "%% is a percent sign")
        XCTAssertFalse(could("/k/100%%/id", "/k/100x/id"))
        XCTAssertTrue(could("/k/%h", "/k/nas"))
        XCTAssertTrue(could("/k/%h", "/k/"), "a token may expand to nothing")
        XCTAssertTrue(could("/k/%d/x", "/k/Users/alec/x"), "and to text with a slash in it")
        XCTAssertTrue(could("/k/%h-%p.key", "/k/nas-22.key"))
        XCTAssertFalse(could("/k/%h-%p.key", "/k/nas.key"))
        XCTAssertTrue(could("/k/${HOME}x", "/k/x"))
        XCTAssertTrue(could("/k/${UNCLOSED", "/k/${UNCLOSED"), "an unclosed ${ is literal")
        XCTAssertTrue(could("/k/trailing%", "/k/trailing%"), "and so is a trailing %")
        // A path of 100 bytes may be the prompt's truncation of a longer one.
        let cut = String(repeating: "a", count: 96) + "/k/n"
        XCTAssertEqual(cut.utf8.count, 100)
        XCTAssertTrue(could(String(repeating: "a", count: 96) + "/k/%h/id", cut))
        XCTAssertFalse(could(String(repeating: "b", count: 96) + "/k/%h/id", cut))
    }

    func testUnionKeepsBothHalves() {
        var reachable = ReachableSecrets(SSHResolution(destination: nas))
        let hop = SSHDestination(user: "alec", hostname: "bastion", port: 22)
        reachable.formUnion(
            ReachableSecrets(SSHResolution(destination: hop, identityFiles: ["/k/%h"])))
        XCTAssertTrue(reachable.includes(.password(nas)))
        XCTAssertTrue(reachable.includes(.password(hop)))
        XCTAssertTrue(reachable.includes(.passphrase(path: "/k/bastion")))
        XCTAssertEqual(reachable.unexpandedIdentityFiles, ["/k/%h"])
    }
}
