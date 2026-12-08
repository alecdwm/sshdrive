import Logging
import XCTest

@testable import Secrets

/// The token lifecycle and the answer table (docs/design/secrets.md), driven through the
/// same entry point the XPC service uses. No `ssh` is involved: `AskpassHarness` is the
/// seam `SSHProcess` gets too.
final class AskpassBrokerTests: XCTestCase {

    private let nas = SSHDestination(user: "alec", hostname: "nas.example", port: 2222)

    private func makeBroker(
        secrets: [String: String] = [:],
        resolution: SSHResolution? = nil,
        ancestry: ProcessAncestryChecking = StaticProcessAncestry([:]),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) -> (AskpassBroker, InMemorySecretsStore) {
        let store = InMemorySecretsStore(secrets)
        let broker = AskpassBroker(
            store: store,
            resolver: StaticSSHResolver(fallback: resolution),
            ancestry: ancestry,
            now: clock)
        return (broker, store)
    }

    // MARK: token lifecycle

    func testATokenTheAgentNeverMintedIsRefused() {
        let (broker, _) = makeBroker()
        let reply = broker.answer(
            token: "not-a-token", promptKind: "", prompt: "alec@nas.example's password: ")
        XCTAssertEqual(reply, .refuse(reason: "unknown token"))
    }

    func testEveryTokenIsDistinctAndLongEnough() {
        let (broker, _) = makeBroker()
        var tokens = Set<String>()
        for _ in 0..<64 {
            let token = broker.mint(locationID: "nas", purpose: .master)
            XCTAssertGreaterThanOrEqual(token.count, 40)
            XCTAssertTrue(tokens.insert(token).inserted)
        }
    }

    func testARetiredTokenIsRefused() {
        let (broker, _) = makeBroker(
            secrets: [SecretKey.password(nas).account: "hunter2"],
            resolution: SSHResolution(destination: nas))
        let token = broker.mint(
            locationID: "nas", purpose: .master, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(
            broker.answer(token: token, promptKind: "", prompt: "alec@nas.example's password: "),
            .answer("hunter2"))
        broker.retire(token: token)
        XCTAssertEqual(
            broker.answer(token: token, promptKind: "", prompt: "alec@nas.example's password: "),
            .refuse(reason: "retired token"))
    }

    func testATokenExpiresWithTheAuthenticationDeadline() {
        let clock = MutableClock()
        let (broker, _) = makeBroker(
            secrets: [SecretKey.password(nas).account: "hunter2"],
            resolution: SSHResolution(destination: nas),
            clock: clock.read)
        let token = broker.mint(
            locationID: "nas", purpose: .master, resolution: SSHResolution(destination: nas))
        clock.advance(59)
        XCTAssertEqual(
            broker.answer(token: token, promptKind: "", prompt: "alec@nas.example's password: "),
            .answer("hunter2"))
        clock.advance(2)  // past the 60 s deadline (docs/design/secrets.md)
        XCTAssertEqual(
            broker.answer(token: token, promptKind: "", prompt: "alec@nas.example's password: "),
            .refuse(reason: "expired token"))
        // And it stays refused, because the expiry retires it.
        clock.advance(-30)
        XCTAssertEqual(
            broker.answer(token: token, promptKind: "", prompt: "alec@nas.example's password: "),
            .refuse(reason: "retired token"))
    }

    func testACallerThatIsNotADescendantOfTheSSHIsRefused() {
        // 900 is the ssh; 901 is its askpass; 500 is somebody else's process.
        let ancestry = StaticProcessAncestry([901: 900, 500: 1])
        let (broker, _) = makeBroker(
            secrets: [SecretKey.password(nas).account: "hunter2"],
            resolution: SSHResolution(destination: nas),
            ancestry: ancestry)
        let token = broker.mint(
            locationID: "nas", purpose: .master, resolution: SSHResolution(destination: nas))
        broker.attach(pid: 900, to: token)

        XCTAssertEqual(
            broker.answer(
                token: token, promptKind: "", prompt: "alec@nas.example's password: ",
                callerPID: 901),
            .answer("hunter2"))
        XCTAssertEqual(
            broker.answer(
                token: token, promptKind: "", prompt: "alec@nas.example's password: ",
                callerPID: 500),
            .refuse(reason: "caller is not a descendant of the ssh the token was issued to"))
    }

    func testAProxyJumpHopsAskpassIsADescendantTwoLevelsDown() {
        // master 900 -> ProxyCommand ssh -W 950 -> its askpass 951 (docs/design/secrets.md).
        let ancestry = StaticProcessAncestry([951: 950, 950: 900])
        let (broker, _) = makeBroker(
            secrets: [SecretKey.password(nas).account: "hunter2"],
            resolution: SSHResolution(destination: nas),
            ancestry: ancestry)
        let token = broker.mint(
            locationID: "nas", purpose: .master, resolution: SSHResolution(destination: nas))
        broker.attach(pid: 900, to: token)
        XCTAssertEqual(
            broker.answer(
                token: token, promptKind: "", prompt: "alec@nas.example's password: ",
                callerPID: 951),
            .answer("hunter2"))
    }

    func testOneSpawnMayRaiseSeveralPromptsButNotEndlessly() {
        let (broker, _) = makeBroker(resolution: SSHResolution(destination: nas))
        broker.maximumInvocations = 3
        let harness = AskpassHarness(
            broker: broker, locationID: "nas", resolution: SSHResolution(destination: nas))
        // A passphrase and then a password on the same connection is ordinary.
        XCTAssertEqual(harness.prompt("Enter passphrase for key '/k': "), .empty)
        XCTAssertEqual(harness.prompt("alec@nas.example's password: "), .empty)
        XCTAssertEqual(harness.prompt("alec@nas.example's password: "), .empty)
        if case .refuse = harness.prompt("alec@nas.example's password: ") {} else {
            XCTFail("the invocation cap did not fire")
        }
    }

    // MARK: the answer table

    func testAStoredPassphraseIsAnswered() {
        let (broker, _) = makeBroker(
            secrets: ["passphrase:/Users/alec/.ssh/id_nas": "open sesame"])
        let harness = AskpassHarness(broker: broker, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(
            harness.prompt("Enter passphrase for key '/Users/alec/.ssh/id_nas': "),
            .answer("open sesame"))
        XCTAssertTrue(harness.misses.isEmpty)
    }

    func testAPassphraseWithNoStoredItemIsAnsweredEmptySoSSHMovesOn() {
        // ssh gives up on that key after its single attempt and moves on to the next
        // identity, and nothing is stopped (docs/design/secrets.md).
        let (broker, _) = makeBroker()
        let harness = AskpassHarness(broker: broker, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(
            harness.prompt("Enter passphrase for key '/Users/alec/.ssh/other': "), .empty)
        XCTAssertEqual(harness.misses.count, 1)
        XCTAssertEqual(harness.misses[0].key, .passphrase(path: "/Users/alec/.ssh/other"))
        XCTAssertFalse(harness.misses[0].refused)
    }

    func testAPasswordIsKeyedByTheResolvedDestinationNotByThePromptText() {
        // The prompt says the HostKeyAlias; the item is the resolved user@hostname:port.
        let (broker, _) = makeBroker(secrets: [SecretKey.password(nas).account: "hunter2"])
        let harness = AskpassHarness(broker: broker, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(harness.prompt("alec@nas-alias's password: "), .answer("hunter2"))
    }

    func testAKeyboardInteractivePasswordUsesTheSameItem() {
        let (broker, _) = makeBroker(secrets: [SecretKey.password(nas).account: "hunter2"])
        let harness = AskpassHarness(broker: broker, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(harness.prompt("(alec@nas.example) Password: "), .answer("hunter2"))
    }

    func testAPasswordWithNoStoredItemIsAnsweredEmpty() {
        let (broker, _) = makeBroker()
        let harness = AskpassHarness(broker: broker, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(harness.prompt("alec@nas.example's password: "), .empty)
        XCTAssertEqual(harness.misses.first?.key, .password(nas))
    }

    /// Whether the server saw a password from this spawn: every password or
    /// keyboard-interactive prompt counts, answered or not, because `ssh` sends an empty
    /// answer when the askpass has none. A passphrase never leaves the Mac and does not
    /// count. Still readable once the token is retired, which is when the master's exit
    /// is classified.
    func testAPasswordPromptIsRecordedWhateverTheAnswer() {
        let (broker, _) = makeBroker(
            secrets: [
                SecretKey.password(nas).account: "hunter2",
                "passphrase:/Users/alec/.ssh/id_nas": "open sesame",
            ])
        let keyOnly = AskpassHarness(broker: broker, resolution: SSHResolution(destination: nas))
        keyOnly.prompt("Enter passphrase for key '/Users/alec/.ssh/id_nas': ")
        XCTAssertFalse(broker.servedPasswordPrompt(token: keyOnly.token))

        let stored = AskpassHarness(broker: broker, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(stored.prompt("alec@nas.example's password: "), .answer("hunter2"))
        broker.retire(token: stored.token)
        XCTAssertTrue(broker.servedPasswordPrompt(token: stored.token))

        let (empty, _) = makeBroker()
        let unanswered = AskpassHarness(broker: empty, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(unanswered.prompt("(alec@nas.example) Password: "), .empty)
        XCTAssertTrue(empty.servedPasswordPrompt(token: unanswered.token))
        XCTAssertEqual(unanswered.info?.passwordPrompts, 1)
    }

    /// The stored item that answered the spawn's last password or keyboard-interactive
    /// prompt, which a refused master carries out and `sshdrive auth` never offers the
    /// server again (docs/design/secrets.md). A hop that asked before it accepted its own,
    /// so only the last prompt counts, and only when the keychain answered it.
    func testTheStoredPasswordThatAnsweredTheLastPromptIsRecorded() throws {
        let hop = SSHDestination(user: "hop", hostname: "bastion", port: 2210)
        let hopArgv = ["/usr/bin/ssh", "-W", "nas.example:2222", "-p", "2210", "hop@bastion"]
        let masterArgv = ["/usr/bin/ssh", "-N", "alec@nas.example"]
        let resolver = StaticSSHResolver(fallback: nil)
        resolver.set(SSHResolution(destination: hop), for: hopArgv)
        let store = InMemorySecretsStore([
            SecretKey.password(nas).account: "stale",
            SecretKey.password(hop).account: "hop-password",
            "passphrase:/Users/alec/.ssh/id_nas": "open sesame",
        ])
        let broker = AskpassBroker(
            store: store, resolver: resolver, ancestry: StaticProcessAncestry([:]))
        let destination = SecretKey.password(nas).account
        func spawn(_ purpose: AskpassPurpose = .master, masking: Set<String> = []) -> String {
            broker.mint(
                locationID: "nas", purpose: purpose, resolution: SSHResolution(destination: nas),
                argv: masterArgv, maskedAccounts: masking)
        }
        func ask(_ token: String, _ prompt: String, from argv: [String]) {
            _ = broker.answer(token: token, promptKind: "", prompt: prompt, parentArguments: argv)
        }

        // The hop accepted its stored password, and the destination's answered last.
        let chain = spawn()
        ask(chain, "hop@bastion's password: ", from: hopArgv)
        ask(chain, "alec@nas.example's password: ", from: masterArgv)
        broker.retire(token: chain)
        XCTAssertEqual(broker.lastPasswordAnsweredFromStore(token: chain), destination)

        // A passphrase never reaches the server.
        let key = spawn()
        ask(key, "Enter passphrase for key '/Users/alec/.ssh/id_nas': ", from: masterArgv)
        XCTAssertNil(broker.lastPasswordAnsweredFromStore(token: key))

        // A one-time code after the stored password is what the server saw last.
        let code = spawn()
        ask(code, "(alec@nas.example) Password: ", from: masterArgv)
        ask(code, "(alec@nas.example) Verification code: ", from: masterArgv)
        XCTAssertNil(broker.lastPasswordAnsweredFromStore(token: code))

        // A masked item's prompt goes to the terminal.
        broker.collectResponder = { _ in "typed" }
        let masked = spawn(.collect, masking: [destination])
        ask(masked, "alec@nas.example's password: ", from: masterArgv)
        XCTAssertNil(broker.lastPasswordAnsweredFromStore(token: masked))

        // The hop answered from the keychain and the destination found nothing stored, so
        // what the server refused was an empty answer.
        try store.removeSecret(for: .password(nas))
        let empty = spawn()
        ask(empty, "hop@bastion's password: ", from: hopArgv)
        ask(empty, "alec@nas.example's password: ", from: masterArgv)
        XCTAssertNil(broker.lastPasswordAnsweredFromStore(token: empty))
    }

    /// What `status` names when the key is then refused (docs/design/secrets.md): each
    /// account a master's prompts found nothing stored under, once, in the order asked,
    /// still readable after the token is retired. Each such prompt is logged with its
    /// kind and its key or account, and never with an answer.
    func testAMastersPromptThatFindsNothingStoredIsRecordedAndLogged() {
        let (broker, _) = makeBroker(secrets: [SecretKey.password(nas).account: "hunter2"])
        let harness = AskpassHarness(
            broker: broker, locationID: "talisapp", resolution: SSHResolution(destination: nas))
        let capture = LogCapture()
        capture.install()
        defer { capture.uninstall() }

        XCTAssertEqual(
            harness.prompt("Enter passphrase for key '/Users/alec/.ssh/id_lab': "), .empty)
        XCTAssertEqual(harness.prompt("alec@nas.example's password: "), .answer("hunter2"))
        XCTAssertEqual(
            harness.prompt("Enter passphrase for key '/Users/alec/.ssh/id_old': "), .empty)
        XCTAssertEqual(
            harness.prompt("Enter passphrase for key '/Users/alec/.ssh/id_lab': "), .empty)
        broker.retire(token: harness.token)

        XCTAssertEqual(
            broker.unstoredSecrets(token: harness.token),
            ["passphrase:/Users/alec/.ssh/id_lab", "passphrase:/Users/alec/.ssh/id_old"])
        #if !canImport(os)
            // On Darwin `Log.ssh` is os.Logger and a LogCapture never sees it.
            let notices = capture.messages(category: Log.Category.ssh, level: .notice)
                .filter { $0.contains("found nothing stored") }
            XCTAssertEqual(notices, [
                "talisapp: a passphrase prompt for /Users/alec/.ssh/id_lab found nothing stored; answered empty",
                "talisapp: a passphrase prompt for /Users/alec/.ssh/id_old found nothing stored; answered empty",
                "talisapp: a passphrase prompt for /Users/alec/.ssh/id_lab found nothing stored; answered empty",
            ])
            XCTAssertFalse(capture.messages().contains { $0.contains("hunter2") })
        #endif
    }

    func testAPasswordPromptThatFindsNothingStoredNamesTheAccount() {
        let (broker, _) = makeBroker()
        let harness = AskpassHarness(
            broker: broker, locationID: "nas", resolution: SSHResolution(destination: nas))
        let capture = LogCapture()
        capture.install()
        defer { capture.uninstall() }
        XCTAssertEqual(harness.prompt("(alec@nas.example) Password: "), .empty)
        XCTAssertEqual(broker.unstoredSecrets(token: harness.token), [SecretKey.password(nas).account])
        #if !canImport(os)
            XCTAssertEqual(
                capture.messages(category: Log.Category.ssh, level: .notice)
                    .filter { $0.contains("found nothing stored") },
                ["nas: a keyboard-interactive password prompt for alec@nas.example:2222 found nothing stored; answered empty"])
        #endif
    }

    /// A lookup the keychain refused says nothing about whether the item exists, so the
    /// prompt is answered empty and is not one `status` blames on a missing secret.
    func testALookupTheKeychainRefusedIsNotCountedAsNothingStored() {
        let broker = AskpassBroker(
            store: RefusingStore(), resolver: StaticSSHResolver(fallback: nil),
            ancestry: StaticProcessAncestry([:]), now: { Date() })
        let harness = AskpassHarness(broker: broker, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(
            harness.prompt("Enter passphrase for key '/Users/alec/.ssh/id_lab': "), .empty)
        XCTAssertEqual(harness.misses.count, 1)
        XCTAssertTrue(broker.unstoredSecrets(token: harness.token).isEmpty)
    }

    /// The collect connection's prompts go to the terminal, so an empty answer there is
    /// the user's and nothing is counted.
    func testACollectConnectionCountsNothingAsNothingStored() {
        let (broker, _) = makeBroker()
        broker.collectResponder = { _ in "" }
        let harness = AskpassHarness(
            broker: broker, purpose: .collect, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(harness.prompt("Enter passphrase for key '/k': "), .empty)
        XCTAssertTrue(broker.unstoredSecrets(token: harness.token).isEmpty)
    }

    /// Two locations that use one key share its item: nothing in the lookup is
    /// per-location, so a passphrase one location's collect connection stored answers
    /// the other location's master as well (docs/design/secrets.md).
    func testAPassphraseStoredForOneLocationAnswersEveryLocationThatUsesTheKey() throws {
        let (broker, store) = makeBroker()
        broker.collectResponder = { _ in "open sesame" }
        let collect = AskpassHarness(
            broker: broker, locationID: "talisapp", purpose: .collect,
            resolution: SSHResolution(destination: nas))
        XCTAssertEqual(
            collect.prompt("Enter passphrase for key '/Users/alec/.ssh/id_lab': "),
            .answer("open sesame"))
        XCTAssertEqual(try broker.commit(token: collect.token), [.passphrase(path: "/Users/alec/.ssh/id_lab")])
        XCTAssertEqual(try store.accounts(), ["passphrase:/Users/alec/.ssh/id_lab"])

        let lab = SSHDestination(user: "root", hostname: "labcfg.example", port: 22)
        let other = AskpassHarness(
            broker: broker, locationID: "labcfg", resolution: SSHResolution(destination: lab))
        XCTAssertEqual(
            other.prompt("Enter passphrase for key '/Users/alec/.ssh/id_lab': "),
            .answer("open sesame"))
        XCTAssertTrue(broker.unstoredSecrets(token: other.token).isEmpty)
    }

    private final class RefusingStore: SecretsStore, @unchecked Sendable {
        struct Refused: Error {}
        func secret(forKey key: String) throws -> String? { throw Refused() }
        func setSecret(_ value: String, forKey key: String) throws { throw Refused() }
        func removeSecret(forKey key: String) throws { throw Refused() }
        func accounts() throws -> [String] { throw Refused() }
    }

    func testTheHostKeyQuestionIsRefusedOutsideAdd() {
        let (broker, _) = makeBroker()
        let harness = AskpassHarness(broker: broker, resolution: SSHResolution(destination: nas))
        let reply = harness.prompt(AskpassPromptTests.hostKeyPrompt)
        guard case .refuse = reply else { return XCTFail("the host-key question was not refused") }
        XCTAssertEqual(harness.misses.count, 1)
        XCTAssertTrue(harness.misses[0].refused)
        XCTAssertNotNil(harness.info?.refusalReason)
    }

    func testTheHostKeyQuestionIsRelayedDuringCollect() {
        let (broker, _) = makeBroker()
        broker.collectResponder = { request in
            XCTAssertFalse(request.isSecret)  // read visible on the terminal (docs/design/secrets.md)
            return "yes"
        }
        let harness = AskpassHarness(
            broker: broker, purpose: .collect, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(harness.prompt(AskpassPromptTests.hostKeyPrompt), .answer("yes"))
    }

    func testAPINAndAOneTimeCodeAreRefused() {
        let (broker, _) = makeBroker()
        let harness = AskpassHarness(broker: broker, resolution: SSHResolution(destination: nas))
        guard case .refuse = harness.prompt("Enter PIN for ED25519-SK key /k: ") else {
            return XCTFail("a PIN prompt was not refused")
        }
        guard case .refuse = harness.prompt("(alec@nas.example) Verification code: ") else {
            return XCTFail("a one-time code was not refused")
        }
    }

    func testAUserPresenceNoticeIsAcknowledgedAndRecorded() {
        let (broker, _) = makeBroker()
        let harness = AskpassHarness(broker: broker, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(
            harness.prompt(AskpassPromptTests.userPresencePrompt, kind: "none"), .empty)
        XCTAssertEqual(
            harness.info?.touchRequiredKeys,
            ["ED25519-SK SHA256:sZBoBnxDlU39oYKVYqzjq1RLWQPpnryr1+EXhXWDt3w"])
    }

    // MARK: the collect flow

    func testCollectAsksTheCLIAndOnlyStoresWhatWasUsed() throws {
        let (broker, store) = makeBroker()
        var asked: [String] = []
        broker.collectResponder = { request in
            asked.append(request.key?.account ?? request.promptText)
            return request.isSecret ? "typed-secret" : "yes"
        }
        let harness = AskpassHarness(
            broker: broker, locationID: "nas", purpose: .collect,
            resolution: SSHResolution(destination: nas))
        XCTAssertEqual(
            harness.prompt("Enter passphrase for key '/Users/alec/.ssh/id_nas': "),
            .answer("typed-secret"))
        XCTAssertEqual(harness.prompt("alec@nas.example's password: "), .answer("typed-secret"))
        XCTAssertEqual(
            asked, ["passphrase:/Users/alec/.ssh/id_nas", SecretKey.password(nas).account])

        // Nothing is written until the connection has succeeded.
        XCTAssertTrue(try store.accounts().isEmpty)
        let written = try broker.commit(token: harness.token)
        XCTAssertEqual(written.count, 2)
        XCTAssertEqual(try store.secret(forKey: "passphrase:/Users/alec/.ssh/id_nas"), "typed-secret")
        XCTAssertEqual(try store.secret(for: .password(nas)), "typed-secret")
    }

    func testAnEmptyAnswerAtCollectIsARefusalOfThatPromptAndStoresNothing() throws {
        // "press Enter to skip this and try your key agent instead" (docs/design/secrets.md).
        let (broker, store) = makeBroker()
        broker.collectResponder = { _ in "" }
        let harness = AskpassHarness(
            broker: broker, purpose: .collect, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(harness.prompt("Enter passphrase for key '/k': "), .empty)
        XCTAssertEqual(try broker.commit(token: harness.token).count, 0)
        XCTAssertTrue(try store.accounts().isEmpty)
    }

    func testMaskingAStoredItemMakesThePromptReachTheTerminalAgain() {
        // The stale-password case: add repeats the collect connection with the stored
        // items for that host masked (docs/design/secrets.md).
        let (broker, _) = makeBroker(secrets: [SecretKey.password(nas).account: "stale"])
        broker.collectResponder = { _ in "fresh" }
        let token = broker.mint(
            locationID: "nas", purpose: .collect,
            resolution: SSHResolution(destination: nas),
            maskedAccounts: [SecretKey.password(nas).account])
        XCTAssertEqual(
            broker.answer(token: token, promptKind: "", prompt: "alec@nas.example's password: "),
            .answer("fresh"))
    }

    func testCommitStoresOnlyTheAnswersThatWereActuallyUsed() throws {
        let (broker, store) = makeBroker(secrets: ["passphrase:/k": "from-keychain"])
        let harness = AskpassHarness(
            broker: broker, purpose: .collect, resolution: SSHResolution(destination: nas))
        XCTAssertEqual(harness.prompt("Enter passphrase for key '/k': "), .answer("from-keychain"))
        // Re-writing an item that came out of the keychain is harmless and keeps the
        // "every answer that was actually used" rule simple.
        XCTAssertEqual(try broker.commit(token: harness.token), [.passphrase(path: "/k")])
        XCTAssertEqual(try store.secret(forKey: "passphrase:/k"), "from-keychain")
    }

    // MARK: hops

    func testAHopIsResolvedFromItsOwnArgvNotTheMastersDestination() {
        let hop = SSHDestination(user: "hop", hostname: "bastion", port: 2210)
        let resolver = StaticSSHResolver(fallback: nil)
        let hopArgv = ["/usr/bin/ssh", "-W", "inner:22", "-p", "2210", "hop@bastion"]
        resolver.set(SSHResolution(destination: hop), for: hopArgv)
        let store = InMemorySecretsStore([
            SecretKey.password(nas).account: "master-password",
            SecretKey.password(hop).account: "hop-password",
        ])
        let broker = AskpassBroker(
            store: store, resolver: resolver, ancestry: StaticProcessAncestry([:]))
        let masterArgv = ["/usr/bin/ssh", "-N", "alec@nas.example"]
        let token = broker.mint(
            locationID: "nas", purpose: .master,
            resolution: SSHResolution(destination: nas), argv: masterArgv)

        XCTAssertEqual(
            broker.answer(
                token: token, promptKind: "", prompt: "alec@nas.example's password: ",
                parentArguments: masterArgv),
            .answer("master-password"))
        XCTAssertEqual(
            broker.answer(
                token: token, promptKind: "", prompt: "hop@bastion's password: ",
                parentArguments: hopArgv),
            .answer("hop-password"))
    }

    // MARK: the %.100s truncation

    func testATruncatedIdentityPathIsMappedBackOntoTheResolvedIdentityFile() {
        let long = "/Users/alec/Library/Application Support/some/deeply/nested/directory/"
            + String(repeating: "x", count: 40) + "/id_ed25519"
        let truncated = String(long.prefix(100))
        XCTAssertNotEqual(truncated, long)
        let resolution = SSHResolution(destination: nas, identityFiles: [long])
        let (broker, _) = makeBroker(secrets: ["passphrase:\(long)": "open sesame"])
        let harness = AskpassHarness(broker: broker, resolution: resolution)
        XCTAssertEqual(
            harness.prompt("Enter passphrase for key '\(truncated)': "), .answer("open sesame"))
    }

    func testAnUntruncatedPathIsUsedAsIs() {
        XCTAssertEqual(
            AskpassBroker.identityPath(
                matching: "/k", in: SSHResolution(destination: nas, identityFiles: ["/k", "/k2"])),
            "/k")
    }
}

/// A clock the tests move by hand.
final class MutableClock: @unchecked Sendable {
    private var offset: TimeInterval = 0
    private let base = Date()
    private let lock = NSLock()

    func advance(_ seconds: TimeInterval) {
        lock.lock(); offset += seconds; lock.unlock()
    }

    var read: @Sendable () -> Date {
        { [self] in
            lock.lock(); defer { lock.unlock() }
            return base.addingTimeInterval(offset)
        }
    }
}
