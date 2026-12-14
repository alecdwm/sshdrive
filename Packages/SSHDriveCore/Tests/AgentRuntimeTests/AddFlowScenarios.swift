import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Index
import Logging
import SFTP
import SSHProcess
import Secrets
import ServerModel
import Testing
import XPCProtocols

/// Suite Q - `add`, askpass and the collect connection
/// (docs/design/testing.md), harness **SV**.
///
/// Every scenario here drives the shipping `sshdrive add` end to end: the real command
/// handler in `AgentRuntime`, the real `AddFlow`, the real `CollectConnection`, the real
/// `AskpassBroker` and the real `SSHMaster`, against `ServerModel.FakeSSH` installed as
/// `SSHProcess.sshBinaryPath` and `ServerModel.FakeSFTPServer` on the other side of a real
/// SFTP v3 wire. The only doubles are the ones this suite already names: the terminal
/// (`ScriptedTerminal`), the askpass program (`AskpassBridge`, which is the shipping
/// broker behind a file mailbox instead of an XPC connection) and the replica.
///
/// What that buys is what can otherwise only be proven on the VM against seven
/// testbed servers: key
/// auth, a relayed and stored password, a second location on the same host that does not
/// prompt, one- and two-hop `ProxyJump` chains with a different password per hop,
/// keyboard-interactive, a fresh host key answered no then yes, and a wrong password. All
/// eight run here with no Mac, no VM, no network and no testbed.
extension AgentScenarios {

    /// `.serialized` is stated here as well as inherited from `AgentScenarios`, because
    /// what this suite installs is **process-wide** and a second test running beside it
    /// would silently take it: `SSHProcess.sshBinaryPath`, which decides which stub
    /// *every* `ssh` in the process is.
    @Suite(.serialized) struct AddFlowScenarios {

        // MARK: - The bed

        /// One agent, one `ssh`, one server, one terminal.
        ///
        /// Two of these are process-wide and must be put back: `SSHProcess.sshBinaryPath`
        /// (the stub) and the askpass mailbox's poller thread. `tearDown()` is what a
        /// scenario `defer`s.
        final class Bed: @unchecked Sendable {
            let stub: FakeSSH
            let server: FakeSFTPServer
            let bridge: AskpassBridge
            let store: InMemorySecretsStore
            let secrets: AgentSecrets
            let harness: AgentHarness
            /// The wires the launcher hands out, a fresh one per connect attempt
            /// (`Wires.take`), all from the same server.
            ///
            /// Not one shared wire: a location has its own master and its own SFTP
            /// channels on it (docs/design/ssh.md), so two locations on one host are two clients
            /// against one server, and a harness that pooled them would be modelling a
            /// connection nothing ever makes.
            let wires: Wires

            /// The bed's pre-connected wires, and which one the next connect attempt takes.
            ///
            /// A class of its own so that the launcher's factory holds the wires and not
            /// the bed: the bed holds the harness and the harness the launcher, so a
            /// factory holding the bed would keep the bed, its harness and its agent alive
            /// for the rest of the run.
            final class Wires: @unchecked Sendable {
                let all: [RealSFTPTransport]
                private let lock = NSLock()
                private var next = 0

                init(_ all: [RealSFTPTransport]) { self.all = all }

                /// A **fresh** wire for every connect attempt, which is what a connect
                /// attempt is (docs/design/ssh.md): a location that reconnects opens a new
                /// master and new channels on it, and never re-uses the channels of the
                /// connection that went. Handing the same wire back per *location* would
                /// model the opposite: a wire that had died once would go straight back to
                /// the reconnect, and the location would come up and go offline again at
                /// once with `badMessage`, a harness artefact that looks exactly like a
                /// server fault.
                ///
                /// The pool is pre-connected because `TransportLauncher.connect` hands the
                /// factory back synchronously; the last one is re-used if a scenario ever
                /// out-runs it, which none does.
                func take() -> RealSFTPTransport {
                    lock.withLock {
                        defer { next += 1 }
                        return all[min(next, all.count - 1)]
                    }
                }
            }

            init(
                profile: ServerProfile,
                hostKeyKnown: Bool = true,
                agentOnlyKey: Bool = false,
                extraPrompt: String? = nil,
                extraPromptHint: String = "",
                remoteRoot: String? = nil,
                host: FakeRemoteHost? = nil,
                clock: VirtualAgentClock = VirtualAgentClock(),
                seed: (FakeSFTPServer) -> Void = { _ in }
            ) async throws {
                stub = try FakeSSH(
                    profile: profile, hostKeyKnown: hostKeyKnown,
                    agentOnlyKey: agentOnlyKey, extraPrompt: extraPrompt,
                    extraPromptHint: extraPromptHint)
                // Every `SSHInvocation` built after this names the stub - the master's, the
                // `ssh -G` resolutions, and every `ProxyJump` hop the chain builder embeds.
                stub.install()

                server = FakeSFTPServer(profile: profile)
                seed(server)
                // The post-auth mount is a real SFTP wire: `RealSFTPTransport` and the
                // whole of `SFTPClient` run unmodified over `FakeSFTPServer`.
                var transports: [RealSFTPTransport] = []
                for _ in 0 ..< 12 {
                    transports.append(
                        try await RealSFTPTransport.connect(
                            stream: server.makeStream(), root: remoteRoot ?? server.root))
                }
                wires = Wires(transports)

                bridge = try AskpassBridge(sshBinaryPath: stub.executablePath)
                let store = InMemorySecretsStore()
                self.store = store
                // The broker resolves the destination of the `ssh` that is *asking* with
                // `ssh -G` (docs/design/secrets.md); it must be the same `ssh` that is connecting, or
                // a `ProxyJump` hop would be resolved by a binary with no idea of it.
                secrets = AgentSecrets(
                    store: store, askpassPath: bridge.executablePath,
                    resolver: SSHGResolver(sshPath: stub.executablePath))
                bridge.start(broker: secrets.broker)

                // With a `host`, the location's own connections are made to it, through the
                // agent's real channel probe and server probe, on `clock`; the collect
                // connection is still the stub's.
                harness = try AgentHarness(clock: clock, secrets: secrets) {
                    $0.secrets = store
                    if let host { $0.launcher = FakeHostLauncher(host: host, clock: clock) }
                }
                let wires = self.wires
                harness.launcher.transportFactory = { _ in wires.take() }
            }

            /// Synchronous, and run under `defer`.
            ///
            /// Three of the things a bed installs are process-wide and must be put back
            /// *before* the scenario returns: `SSHProcess.sshBinaryPath`, the stub's own
            /// directory and the askpass mailbox's poller. Leaving that to a detached
            /// `Task` deletes the stub out from under the **next** scenario, and `defer`
            /// cannot await - so the process-wide half is done here and now, and only the
            /// per-bed half (this agent's own timers, this bed's own wire) is handed to a
            /// task. `defer` is LIFO, so a scenario holding two beds unwinds them in the
            /// order they installed themselves.
            ///
            /// **The order is the whole point, and it was a real flake.** Handing the
            /// shutdown to a detached `Task` let the previous scenario's `DomainManager`
            /// outlive its own bed: its locations went on reconnecting on the breaker's
            /// schedule, and by then `SSHProcess.sshBinaryPath` named the **next**
            /// scenario's stub, so a master built for one profile dialled another's `ssh`,
            /// failed to authenticate, and spent that bed's wires and its prompt log on
            /// the way out. It surfaced as `serverUnreachable` in two or three of the
            /// nine, a different two or three every run, and never when a scenario was run
            /// on its own. So the agent is stopped **before** the process-wide restore,
            /// on a bounded wait, because `defer` cannot await and a teardown may not hang
            /// a suite.
            func tearDown() {
                let manager = harness.manager
                let wires = self.wires.all
                let finished = DispatchSemaphore(value: 0)
                Task.detached(priority: .userInitiated) {
                    await manager.shutdownAll()
                    for wire in wires { await wire.shutdown() }
                    finished.signal()
                }
                _ = finished.wait(timeout: .now() + 10)
                bridge.shutdown()
                stub.uninstall()
            }

            /// `sshdrive add`, with a terminal attached. `verbose` is `sshdrive add -v`:
            /// without it the agent relays warnings and prompts and none of the narration.
            @discardableResult
            func add(
                _ destination: String, _ terminal: ScriptedTerminal,
                nickname: String? = nil, remotePath: String? = nil,
                jump: String? = nil, sshOptions: [String] = [], verbose: Bool = false
            ) async throws -> [String: Any] {
                var arguments = ["destination": destination]
                if let nickname { arguments["nickname"] = nickname }
                if let remotePath { arguments["remotePath"] = remotePath }
                if let jump { arguments["jump"] = jump }
                if verbose { arguments["verbose"] = "true" }
                if !sshOptions.isEmpty {
                    arguments["sshOptions"] = sshOptions.joined(separator: "\u{1}")
                }
                return try await harness.control("add", arguments, relay: terminal)
            }

            var locations: [Location] {
                get async throws { try await harness.manager.configuration().locations }
            }

            /// Nothing of this location exists: no `config.json` entry, no domain, no
            /// domain directory. "`add` must fail cleanly … without leaving a half-added
            /// location" (docs/design/secrets.md, docs/design/cli.md).
            func expectNothingHalfAdded(
                _ scenario: String, sourceLocation: SourceLocation = #_sourceLocation
            ) async throws {
                let locations = try await self.locations
                #expect(
                    locations.isEmpty, "\(scenario): config.json has no location",
                    sourceLocation: sourceLocation)
                let domains = try await harness.replica.domains()
                #expect(
                    domains.isEmpty, "\(scenario): no domain",
                    sourceLocation: sourceLocation)
                let domainRoot = harness.container.appendingPathComponent("domains")
                let left = (try? FileManager.default.contentsOfDirectory(atPath: domainRoot.path))
                    ?? []
                #expect(
                    left.isEmpty, "\(scenario): no domain directory left behind",
                    sourceLocation: sourceLocation)
            }

            /// The master command lines the stub was actually run with, in order. `-G`
            /// resolutions, `-O` control commands and `-W` hops are not masters.
            var masterInvocations: [[String]] {
                stub.invocations.filter {
                    $0.contains("-N") && !$0.contains("-G") && !$0.contains("-W")
                }
            }
        }

        /// A password-authenticating `deb`, on the port the testbed publishes it on.
        static func passwordProfile(_ password: String = "testbed-password") -> ServerProfile {
            ServerProfile.debian.with(auth: .password(password))
        }

        // MARK: - The bed itself

        /// A bed that has been torn down is released, and its harness with it. The
        /// launcher's factory holds the bed's wires and not the bed, which holds the
        /// launcher through its harness.
        @Test func aTornDownBedIsReleased() async throws {
            weak var released: Bed?
            weak var releasedHarness: AgentHarness?
            do {
                let bed = try await Bed(profile: .debian)
                released = bed
                releasedHarness = bed.harness
                bed.tearDown()
            }
            #expect(released == nil, "the bed outlived its scenario")
            #expect(releasedHarness == nil, "the harness outlived its bed")
        }

        // MARK: - Q1

        /// **Q1** - key auth, and not one prompt.
        ///
        /// The plainest `add` there is, and the one the whole askpass path has to stay out
        /// of the way of: a server that accepts a key (`SQ-061`'s family - a key, or
        /// Tailscale's `none` method, is the same "no prompt at all" from `ssh`'s side)
        /// needs no askpass invocation, stores no secret, and creates and mounts the
        /// location. If anything here prompts, the promise (docs/design/secrets.md) that "a location that
        /// passes `add` works from the agent" is being bought with a secret the user typed
        /// and nobody needed.
        @Test func q1KeyAuthPromptsForNothingAndMounts() async throws {
            let bed = try await Bed(profile: .debian) { server in
                server.put("notes.txt", contents: Data("hello".utf8))
                server.putDirectory("Work")
            }
            defer { bed.tearDown() }
            let terminal = ScriptedTerminal()

            let report = try await bed.add("alec@nas:2201", terminal, nickname: "nas")

            #expect(bed.bridge.records.isEmpty, "Q1: askpass was never invoked")
            #expect(terminal.prompts.isEmpty, "Q1: nothing was put to the terminal")
            #expect(try bed.store.keys().isEmpty, "Q1: no secret is stored")
            #expect(bed.stub.askpassPrompts.isEmpty, "Q1: ssh raised no prompt of any kind")

            let locations = try await bed.locations
            #expect(locations.count == 1)
            #expect(locations.first?.displayName == "nas")
            #expect(locations.first?.agentDependent == false, "Q1: the first pass carried it")
            #expect(locations.first?.secrets.isEmpty == true)
            #expect(report["entries"] as? Int == 2, "Q1: the mount listed the real wire")

            let domains = try await bed.harness.replica.domains()
            #expect(domains.count == 1, "Q1: the domain was added")
            #expect(domains.first?.identifier == locations.first?.id)
        }
    }
}

// MARK: - Q2 .. Q9

extension AgentScenarios.AddFlowScenarios {

    /// **Q2** (`SQ-060`, `SQ-047`) - a password relayed, stored, and never asked for twice.
    ///
    /// Three separate rules, and they only mean anything together:
    ///
    /// - the prompt is `<user>@<host>'s password: ` **with its trailing space**
    ///   (`SQ-060`), and it reaches the terminal because the keychain had no answer;
    /// - what is stored is keyed `password:<user>@<hostname>:<port>` off the `ssh -G`
    ///   resolution of the asking `ssh` - never the alias the user typed, and never
    ///   anything parsed out of the prompt text, which here deliberately names a
    ///   `HostKeyAlias` instead (docs/design/secrets.md);
    /// - a **second location on the same host prompts for nothing**, because that item is
    ///   what the broker finds. That is the whole point of keying by destination rather
    ///   than by location, and it is what makes it work against real password-authenticating hosts.
    ///
    /// The bite-proof is the last two together: the two keys a wrong implementation would
    /// have written are asserted absent, and the second `add` proves the key that *was*
    /// written is the one the broker looks up.
    @Test func q2APasswordIsRelayedStoredOnTheResolvedHostAndAskedForOnce() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { server in
            server.put("notes.txt", contents: Data("hello".utf8))
        }
        defer { bed.tearDown() }
        // The alias the user types, the hostname `ssh -G` resolves it to, and the name the
        // prompt says - three different strings, exactly as a `HostKeyAlias` in the user's
        // config produces.
        try bed.stub.setResolvedHostname("nas.example.internal", forAlias: "nas")

        let first = ScriptedTerminal([.init(match: "password", answer: "testbed-password")])
        _ = try await bed.add(
            "alec@nas:2201", first, nickname: "nas",
            sshOptions: ["HostKeyAlias=nas-alias"])

        // SQ-060: the captured OpenSSH 10.2 string, trailing space included.
        #expect(first.prompts.count == 1)
        let shown = try #require(first.prompts.first)
        #expect(shown.kind == "password")
        #expect(shown.prompt == OpenSSHPrompts.password(user: "alec", host: "nas-alias"))
        #expect(shown.secret, "a password is read hidden")
        #expect(first.unscripted.isEmpty)

        // The keying rule (docs/design/secrets.md), off the `ssh -G` resolution.
        let expected = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas.example.internal", port: 2201))
        #expect(try bed.store.accounts() == [expected.account])
        #expect(try bed.store.secret(for: expected) == "testbed-password")
        let stored = try await bed.locations.first?.secrets
        #expect(stored == [expected.account], "the location records the item it wrote")

        // The bite-proof. Both of these are keys a previous implementation could plausibly
        // have written, and both are wrong: `nas` is the alias the user typed, and
        // `nas-alias` is what the prompt text says. Neither is in the store.
        #expect(
            try bed.store.secret(
                for: .password(SSHDestination(user: "alec", hostname: "nas", port: 2201))) == nil,
            "Q2: keying on the alias would file it under `nas`")
        let fromPromptText = AskpassPromptClassifier.classify(
            prompt: shown.prompt, promptKind: "")
        guard case let .password(promptUser, promptHost) = fromPromptText else {
            Issue.record("Q2: the prompt classifies as a password prompt")
            return
        }
        #expect(promptHost == "nas-alias", "the prompt text names the HostKeyAlias")
        #expect(
            try bed.store.secret(
                for: .password(
                    SSHDestination(user: promptUser, hostname: promptHost, port: 2201))) == nil,
            "Q2: parsing the host out of the prompt text would file it under the alias")

        // And the rule those two exist for: a second location on the same host asks for
        // nothing at all.
        let second = ScriptedTerminal()
        _ = try await bed.add("alec@nas:2201", second, nickname: "nas-docs",
                              sshOptions: ["HostKeyAlias=nas-alias"])
        #expect(second.prompts.isEmpty, "Q2: the second location prompts for nothing")
        #expect(second.unscripted.isEmpty)
        #expect(bed.stub.askpassPrompts.count == 2, "ssh still asked; the agent answered")
        #expect(try bed.store.accounts() == [expected.account], "and stored nothing new")
        #expect(try await bed.locations.count == 2)
    }

    /// **Q3** (`SQ-063`, `SQ-060`) - a `ProxyJump` chain is keyed **per hop**.
    ///
    /// "Keying passwords by `<user>@<hostname>:<port>` rather than by location is what
    /// makes `ProxyJump` work with password auth on both hops: each hop's prompt names its
    /// own host and gets its own item" (docs/design/secrets.md). The agent never sees a hop start:
    /// the hops inherit the master's token through the environment and are told apart by
    /// the argv the askpass sends, which is resolved with its own `ssh -G`.
    ///
    /// The **port** is what makes this a real test rather than a coincidence. `ssh` puts
    /// no port in any prompt, so a hop's `password:…:2301` can only have come from the
    /// `-p` on that hop's own command line (docs/design/secrets.md, docs/design/ssh.md). Both hops carry a
    /// deliberately different password, exactly as `bastion-a` and `bastion-b` each need
    /// their own item.
    @Test func q3EachProxyJumpHopIsKeyedFromItsOwnArgv() async throws {
        let bed = try await Bed(profile: Self.passwordProfile("destination-password")) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        try bed.stub.setPassword("hop-a-password", forHost: "bastion-a")
        try bed.stub.setPassword("hop-b-password", forHost: "bastion-b")

        // One hop first.
        let single = ScriptedTerminal([
            .init(match: "alec@bastion-a's password: ", answer: "hop-a-password"),
            .init(match: "alec@nas's password: ", answer: "destination-password"),
        ])
        _ = try await bed.add(
            "alec@nas:2201", single, nickname: "one-hop", jump: "alec@bastion-a:2301")
        #expect(single.unscripted.isEmpty, "Q3: every prompt was one we expected")
        #expect(
            single.prompts.map(\.prompt) == [
                OpenSSHPrompts.password(user: "alec", host: "bastion-a"),
                OpenSSHPrompts.password(user: "alec", host: "nas"),
            ],
            "Q3: the hop is asked first, then the destination")

        let hopA = SecretKey.password(
            SSHDestination(user: "alec", hostname: "bastion-a", port: 2301))
        let destination = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201))
        #expect(try bed.store.secret(for: hopA) == "hop-a-password")
        #expect(try bed.store.secret(for: destination) == "destination-password")

        // Now two, with a third password. The destination's item is already stored, so
        // only the new hop prompts - which is the per-hop keying saying so out loud.
        let chain = ScriptedTerminal([
            .init(match: "alec@bastion-b's password: ", answer: "hop-b-password"),
        ])
        _ = try await bed.add(
            "alec@nas:2201", chain, nickname: "two-hop",
            jump: "alec@bastion-a:2301,alec@bastion-b:2302")
        #expect(chain.unscripted.isEmpty)
        #expect(
            chain.prompts.map(\.prompt)
                == [OpenSSHPrompts.password(user: "alec", host: "bastion-b")],
            "Q3: hop a and the destination were answered from their own stored items")

        let hopB = SecretKey.password(
            SSHDestination(user: "alec", hostname: "bastion-b", port: 2302))
        #expect(try bed.store.secret(for: hopB) == "hop-b-password")
        #expect(
            Set(try bed.store.accounts())
                == [hopA.account, hopB.account, destination.account],
            "Q3: three hosts, three items, and no item keyed on the location")

        // SQ-063: told apart by the argv, never by the prompt text. Each hop's request
        // carried its own command line, `-p` included, and that is where the port in the
        // key came from - the prompt text has no port in it at all.
        let hopRequests = bed.bridge.records.filter {
            $0.parentArguments.contains("-W")
        }
        #expect(hopRequests.count == 3, "Q3: one hop prompt in the first add, two in the second")
        for request in hopRequests {
            let host = try #require(request.parentArguments.last)
            let port = request.parentArguments.firstIndex(of: "-p")
                .map { request.parentArguments[$0 + 1] }
            #expect(
                port == (host == "bastion-a" ? "2301" : "2302"),
                "Q3: the hop's own `-p` is on the hop's own argv")
            #expect(!request.promptText.contains(port ?? "?"),
                    "Q3: and nowhere in the prompt text")
            #expect(
                request.parentArguments.contains("UseKeychain=no"),
                "Q3: a hop authenticates, so it reads nothing out of Apple's keychain either")
        }
    }

    /// **Q4** (`SQ-062`, `SQ-060`) - keyboard-interactive, under the same key.
    ///
    /// `ssh` presents a keyboard-interactive password as `(<user>@<host>) Password: `, and
    /// nothing is parsed out of it: the item is keyed by the destination of the asking
    /// `ssh`, so a `deb-kbdint` account and a plain-password account on the same host
    /// share one item. A classifier that treated the two prompt shapes as two kinds of
    /// secret would store a second copy under a key nothing else ever looks up.
    @Test func q4KeyboardInteractiveSharesThePlainPasswordKey() async throws {
        let bed = try await Bed(
            profile: ServerProfile.debianKbdInt.with(
                auth: .keyboardInteractive("testbed-password"), port: 2204)
        ) { $0.put("notes.txt") }
        defer { bed.tearDown() }

        let terminal = ScriptedTerminal([.init(match: "Password: ", answer: "testbed-password")])
        _ = try await bed.add("kbd@kbdint:2204", terminal, nickname: "kbdint")

        #expect(
            terminal.prompts.map(\.prompt)
                == [OpenSSHPrompts.keyboardInteractive(user: "kbd", host: "kbdint")],
            "SQ-062: `(<user>@<host>) Password: `")
        #expect(terminal.prompts.first?.kind == "password",
                "the CLI shows it as a password, not as a challenge")

        let key = SecretKey.password(
            SSHDestination(user: "kbd", hostname: "kbdint", port: 2204))
        #expect(try bed.store.accounts() == [key.account],
                "SQ-062: the same `password:` key a plain password would have used")
        #expect(try bed.store.secret(for: key) == "testbed-password")

        // And the shape really was the keyboard-interactive one, not a plain password
        // prompt that happens to read the same.
        let record = try #require(bed.bridge.records.first)
        #expect(
            AskpassPromptClassifier.classify(prompt: record.promptText, promptKind: record.hint)
                == .keyboardInteractivePassword(
                    promptUser: "kbd", promptHost: "kbdint", question: "Password: "))
    }

    /// **Q5** (`SQ-047`, `SQ-049`, `SQ-060`) - the host key answered no, then yes.
    ///
    /// The question arrives with `SSH_ASKPASS_PROMPT` **unset**, indistinguishable by hint
    /// from a password prompt, so its own text is what classifies it. Answered anything but
    /// `yes` the location is not created *at all*: no `config.json` entry, no domain, no
    /// domain directory. Answered `yes`, `ssh` writes it to the user's own `known_hosts`
    /// and `add` carries on.
    ///
    /// The bite-proof guards against classifying by the hint alone: read only by its hint
    /// (which arrives unset, indistinguishable from a password prompt's own unset hint), this
    /// prompt is a secret, and the broker answers a secret prompt for this destination with
    /// the stored password. So the two calls are made side by side - the same broker, the
    /// same token, the same empty hint - and only the text tells them apart.
    @Test func q5TheHostKeyQuestionIsClassifiedByItsTextAndRefusingItAddsNothing() async throws {
        let declined = try await Bed(profile: Self.passwordProfile(), hostKeyKnown: false) {
            $0.put("notes.txt")
        }
        defer { declined.tearDown() }
        // A password for this very destination is already in the keychain, which is what
        // makes the misclassification dangerous rather than merely wrong.
        let key = SecretKey.password(SSHDestination(user: "alec", hostname: "nas", port: 2201))
        try declined.store.setSecret("testbed-password", for: key)

        let no = ScriptedTerminal([.init(match: "continue connecting", answer: "no")])
        await #expect(throws: (any Error).self) {
            _ = try await declined.add("alec@nas:2201", no, nickname: "nas")
        }

        let question = try #require(no.prompts.first)
        #expect(question.kind == "hostkey")
        #expect(!question.secret, "docs/design/secrets.md: read visible, against the fingerprint shown")
        #expect(
            question.prompt.hasSuffix(
                "Are you sure you want to continue connecting (yes/no/[fingerprint])? "),
            "SQ-060: the exact wording, trailing space included")
        #expect(question.prompt.hasPrefix("The authenticity of host 'nas' can't be established."))

        let record = try #require(declined.bridge.records.first)
        #expect(record.hint == "", "SQ-047: SSH_ASKPASS_PROMPT is unset for it")
        #expect(
            AskpassPromptClassifier.classify(prompt: record.promptText, promptKind: record.hint)
                == .confirmation(question: record.promptText, isHostKey: true),
            "the text is what classifies it, never the hint")
        // The stored password was never handed to the question.
        #expect(record.reply == .answer("no"))
        for other in declined.bridge.records {
            #expect(other.reply != .answer("testbed-password"),
                    "Q5: a stored password is never answered to the host-key question")
        }
        try await declined.expectNothingHalfAdded("Q5")

        // The bite-proof, run against the live broker: the *same* token, the *same* empty
        // hint, and the only difference is the text.
        let broker = declined.secrets.broker
        let harness = AskpassHarness(
            broker: broker, purpose: .collect,
            resolution: SSHResolution(destination: SSHDestination(
                user: "alec", hostname: "nas", port: 2201)))
        #expect(
            harness.prompt(OpenSSHPrompts.password(user: "alec", host: "nas"), kind: "")
                == .answer("testbed-password"),
            "a secret prompt with no hint is answered from the keychain - as it must be")
        let asHostKey = harness.prompt(OpenSSHPrompts.hostKey(host: "nas"), kind: "")
        #expect(
            asHostKey != .answer("testbed-password"),
            "Q5: classifying on the hint would answer that password to `Are you sure …`")
        guard case .refuse = asHostKey else {
            Issue.record("Q5: outside a relayed `add` the question is refused")
            return
        }
        broker.forget(token: harness.token)

        // And answered `yes`, the same server adds cleanly.
        let accepted = try await Bed(profile: Self.passwordProfile(), hostKeyKnown: false) {
            $0.put("notes.txt")
        }
        defer { accepted.tearDown() }
        let yes = ScriptedTerminal([
            .init(match: "continue connecting", answer: "yes"),
            .init(match: "password", answer: "testbed-password"),
        ])
        _ = try await accepted.add("alec@nas:2201", yes, nickname: "nas")
        #expect(yes.unscripted.isEmpty)
        #expect(try await accepted.locations.count == 1, "Q5: `yes` adds the location")
        #expect(try await accepted.harness.replica.domains().count == 1)
    }

    /// **Q6** (`SQ-052`, `SQ-053`) - a wrong password stores nothing, and adds nothing.
    ///
    /// "When the connection succeeds, every answer that was actually used is written to
    /// the keychain; **a wrong password is never stored**" (docs/design/secrets.md). The commit is on
    /// the success path and nowhere else, so an attempt that ends in `Permission denied`
    /// leaves the keychain exactly as it found it - and `add` leaves no half-added
    /// location either, because the location is created only after authentication.
    ///
    /// `SQ-052`: what `ssh` prints is the same bare sentence for a wrong password, a
    /// missing key agent, a dead one and a locked one, so the outcome cannot be read off
    /// the wording; it is read off the exit.
    @Test func q6AWrongPasswordStoresNothingAndAddsNothing() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }

        // Twice, because a failed first pass earns the key-agent pass of docs/design/secrets.md and
        // that one asks again.
        let terminal = ScriptedTerminal([
            .init(match: "password", answer: "not-the-password", uses: 2)
        ])
        var message = ""
        do {
            _ = try await bed.add("alec@nas:2201", terminal, nickname: "nas")
            Issue.record("Q6: a wrong password must not add a location")
        } catch {
            message = error.localizedDescription
        }

        #expect(message.contains("Could not authenticate"))
        #expect(message.contains("Permission denied"), "SQ-052: ssh's own sentence is shown")
        #expect(try bed.store.accounts().isEmpty, "Q6: the secrets store is empty")
        #expect(try bed.store.keys().isEmpty)
        try await bed.expectNothingHalfAdded("Q6")
        #expect(terminal.prompts.count == 2, "the two passes each asked once")
    }

    /// **Q7** - a bad remote path rolls back.
    ///
    /// This is the one failure that happens *after* authentication, so it is the only one
    /// with something to roll back: the location is in `config.json`, its domain
    /// directory exists, and its domain has been asked for. "`add` must fail cleanly …
    /// without leaving a half-added location" - so the runtime is dropped, the domain
    /// removed, the entry deleted and the directory taken with it.
    ///
    /// The wire carries status classes and no errno (`SQ-028`), so the one useful thing
    /// `add` can say about a `NO_SUCH_FILE` here is **which path**: at this point
    /// authentication has already succeeded, and a missing root is a typo and nothing else.
    @Test func q7ABadRemotePathRollsBackAndNamesThePath() async throws {
        let bed = try await Bed(profile: .debian, remoteRoot: "/srv/typo") {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        let terminal = ScriptedTerminal()

        var message = ""
        do {
            _ = try await bed.add(
                "alec@nas:2201", terminal, nickname: "nas", remotePath: "/srv/typo",
                verbose: true)
            Issue.record("Q7: a root the server does not have must not add a location")
        } catch {
            message = error.localizedDescription
        }

        #expect(message.contains("/srv/typo"), "Q7: the message names the path")
        #expect(message.contains("Nothing was added."))
        // Authentication had already succeeded when this failed, which is what makes it a
        // rollback rather than a refusal.
        #expect(
            terminal.notes.contains("Connecting for real, from the stored answers."),
            "Q7: the collect connection authenticated first")
        try await bed.expectNothingHalfAdded("Q7")
    }

    /// **Q8** (`SQ-047`, `SQ-048`, `SQ-060`, `SQ-062`) - the token's life, and the whole
    /// classification table.
    ///
    /// The token (docs/design/secrets.md) is minted per `ssh`, put in that process's environment, attached
    /// to its pid, used for as long as that process lives, committed on success and then
    /// retired and forgotten - "an askpass invocation with no token, a retired one, or one
    /// whose caller is not a descendant of the `ssh` it was issued to gets no answer". All
    /// four of those are asserted against the broker the `add` actually ran on.
    ///
    /// The classification table (docs/design/secrets.md) covers every row, including the host-key
    /// question with **no** hint (`SQ-047`) - and the two rows no testbed service can
    /// raise, a PIN and a user-presence touch, which are run end to end against a stub that
    /// raises them and refuse the location rather than creating one that fails every
    /// reconnect.
    @Test func q8TheTokenIsMintedUsedCommittedAndRetiredAndEveryPromptClassifies() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }

        let terminal = ScriptedTerminal([.init(match: "password", answer: "testbed-password")])
        _ = try await bed.add("alec@nas:2201", terminal, nickname: "nas")

        let record = try #require(bed.bridge.records.first)
        let session = try #require(record.session)
        #expect(!record.token.isEmpty, "one token, minted for this spawn")
        #expect(session.purpose == .collect, "and marked *collect*, so prompts are relayed")
        let sshPID = try #require(session.sshPID)
        #expect(sshPID > 0, "attached to the pid of the ssh it was issued to")
        #expect(record.callerPID > 0)
        #expect(
            record.callerWasADescendant,
            """
            and the askpass that used it really was a descendant of that ssh - asked             while both were alive, which is the only time it can be asked
            """)

        // Committed on success, then forgotten: the token cannot be replayed.
        let key = SecretKey.password(SSHDestination(user: "alec", hostname: "nas", port: 2201))
        #expect(try bed.store.secret(for: key) == "testbed-password")
        let broker = bed.secrets.broker
        #expect(broker.info(token: record.token) == nil, "the session is gone")
        #expect(
            broker.answer(
                token: record.token, promptKind: "",
                prompt: OpenSSHPrompts.password(user: "alec", host: "nas"))
                == .refuse(reason: "unknown token"),
            "Q8: a forgotten token gets no answer, stored item or not")

        // A live token whose caller is not a descendant of its `ssh` is refused too.
        let stranger = broker.mint(
            locationID: "q8", purpose: .collect,
            resolution: SSHResolution(destination: SSHDestination(
                user: "alec", hostname: "nas", port: 2201)),
            argv: ["/usr/bin/ssh", "nas"])
        broker.attach(pid: 1, to: stranger)
        let reply = broker.answer(
            token: stranger, promptKind: "",
            prompt: OpenSSHPrompts.password(user: "alec", host: "nas"),
            callerPID: ProcessInfo.processInfo.processIdentifier)
        guard case let .refuse(reason) = reply, reason.contains("descendant") else {
            Issue.record("Q8: a caller outside the ssh's process tree gets no answer")
            return
        }
        broker.forget(token: stranger)

        // The classification table (docs/design/secrets.md), row by row.
        let hostKey = OpenSSHPrompts.hostKey(host: "nas")
        #expect(
            AskpassPromptClassifier.classify(
                prompt: OpenSSHPrompts.passphrase(keyPath: "/home/alec/.ssh/id_ed25519"),
                promptKind: "")
                == .passphrase(keyPathPrefix: "/home/alec/.ssh/id_ed25519"))
        #expect(
            AskpassPromptClassifier.classify(
                prompt: OpenSSHPrompts.password(user: "alec", host: "nas"), promptKind: "")
                == .password(promptUser: "alec", promptHost: "nas"))
        #expect(
            AskpassPromptClassifier.classify(
                prompt: OpenSSHPrompts.keyboardInteractive(user: "alec", host: "nas"),
                promptKind: "")
                == .keyboardInteractivePassword(
                    promptUser: "alec", promptHost: "nas", question: "Password: "))
        #expect(
            AskpassPromptClassifier.classify(prompt: hostKey, promptKind: "")
                == .confirmation(question: hostKey, isHostKey: true),
            "SQ-047: no hint, and the text decides")
        #expect(
            AskpassPromptClassifier.classify(prompt: hostKey, promptKind: "confirm")
                == .confirmation(question: hostKey, isHostKey: true),
            "and the hint only corroborates")
        #expect(
            AskpassPromptClassifier.classify(
                prompt: "Confirm user presence for key ED25519-SK SHA256:abc", promptKind: "none")
                == .userPresence(keyDescription: "ED25519-SK SHA256:abc"))
        #expect(
            AskpassPromptClassifier.classify(prompt: "Enter PIN for ED25519-SK key: ", promptKind: "")
                == .pin(text: "Enter PIN for ED25519-SK key: "))
        #expect(
            AskpassPromptClassifier.classify(
                prompt: "(alec@nas) Enter your one-time code: ", promptKind: "")
                == .keyboardInteractiveChallenge(question: "Enter your one-time code: "))
        #expect(
            AskpassPromptClassifier.classify(prompt: "Something new: ", promptKind: "")
                == .unrecognised(text: "Something new: "))
        // SQ-048: the passphrase prompt truncates at 100 bytes, so its text alone can
        // never be the key; the prefix is mapped onto the asking ssh's identityfile list.
        let long = "/home/alec/.ssh/" + String(repeating: "d", count: 120) + "/id_ed25519"
        let truncated = OpenSSHPrompts.passphrase(keyPath: long)
        #expect(
            AskpassPromptClassifier.classify(prompt: truncated, promptKind: "")
                == .passphrase(keyPathPrefix: String(long.prefix(100))),
            "SQ-048: what arrives is a prefix, not the path")

        // A PIN is never relayed and refuses the location: it needs a human on every
        // connection, and one that mounted once would fail into `.notAuthenticated` on the
        // first unattended reconnect.
        let pinned = try await Bed(
            profile: Self.passwordProfile(),
            extraPrompt: "Enter PIN for ED25519-SK key SHA256:abc: ")
        defer { pinned.tearDown() }
        let pinTerminal = ScriptedTerminal([
            .init(match: "PIN", answer: "1234"), .init(match: "password", answer: "testbed-password"),
        ])
        var message = ""
        do {
            _ = try await pinned.add("alec@nas:2201", pinTerminal, nickname: "nas")
            Issue.record("Q8: a PIN prompt must refuse the location")
        } catch {
            message = error.localizedDescription
        }
        #expect(
            pinTerminal.prompts.isEmpty,
            "Q8: a PIN is never relayed - answering it once buys nothing")
        #expect(message.contains("would need a human on every connection"))
        #expect(try pinned.store.accounts().isEmpty)
        try await pinned.expectNothingHalfAdded("Q8 (PIN)")

        // And a user-presence notice refuses the location even though the connection
        // itself authenticated: `add` cannot detect a touch that comes from a key agent's
        // own UI, but it can detect this one, and refusing up front is kinder.
        let touched = try await Bed(
            profile: .debian, extraPrompt: "Confirm user presence for key ED25519-SK SHA256:abc",
            extraPromptHint: "none")
        defer { touched.tearDown() }
        let touchTerminal = ScriptedTerminal()
        var touchMessage = ""
        do {
            _ = try await touched.add("alec@nas:2201", touchTerminal, nickname: "nas")
            Issue.record("Q8: a touch-required key must refuse the location")
        } catch {
            touchMessage = error.localizedDescription
        }
        #expect(touchMessage.contains("asked for a touch"))
        #expect(touchMessage.contains("ED25519-SK SHA256:abc"), "the refusal names the key")
        try await touched.expectNothingHalfAdded("Q8 (touch)")
    }

    /// **Q9** (`SQ-064`) and **K10**'s agent-side half - the two-pass collect connection.
    ///
    /// "The collect connection is made twice at most. The first attempt runs with
    /// `-o IdentityAgent=none`, so `ssh` can use only key files, passphrases … and
    /// passwords, and every passphrase it needs is seen and stored… If that attempt fails
    /// to authenticate, the second runs with the agent socket" (docs/design/secrets.md). The order is
    /// asserted against the argv `FakeSSH` recorded, because that is the only place it is
    /// visible: a location that passed on the second attempt is `agentDependent` and keeps
    /// the config's `IdentityAgent` for ever.
    ///
    /// `SQ-064` is the row that makes the interesting branch reachable: a server that
    /// accepts **both** a key and a password. Without it the first pass would simply fail,
    /// and the user would never be offered the choice; with it the first pass reaches a
    /// password prompt, the CLI says so, and an empty answer is a refusal of that prompt
    /// (`SQ-053`) which fails the attempt over rather than quietly authenticating by
    /// password.
    ///
    /// **K10**: the collect connection runs to 300 s because somebody is at the keyboard;
    /// the master `add` brings up afterwards carries the ordinary 60 s, because that is the
    /// connection that has to work unattended.
    @Test func q9TheCollectConnectionRunsIdentityAgentNoneFirstAndAtThreeHundredSeconds()
        async throws
    {
        let bed = try await Bed(
            profile: ServerProfile.debian.with(auth: .keyOrPassword("testbed-password")),
            agentOnlyKey: true
        ) { $0.put("notes.txt") }
        defer { bed.tearDown() }

        // An empty answer is the deliberate refusal of docs/design/secrets.md: "press Enter to skip
        // this and try your key agent instead".
        let terminal = ScriptedTerminal([.init(match: "password", answer: "")])
        let report = try await bed.add("alec@nas:2201", terminal, nickname: "nas")

        #expect(report["agentDependent"] as? Bool == true,
                "Q9: only the key-agent pass authenticated")
        #expect(try await bed.locations.first?.agentDependent == true)
        #expect(try bed.store.accounts().isEmpty,
                "SQ-053: an empty answer is a refusal; nothing is stored")
        #expect(
            terminal.prompts.first?.detail.contains(
                "press Enter to skip this and try your key agent instead") == true,
            "Q9: the CLI says why, or the user types a password and gets a password location")
        #expect(
            terminal.notes.contains {
                $0.contains("trying your key agent")
            },
            "Q9: and `add` narrates the fail-over as it happens")

        // The order, off the argv the stub actually ran.
        let masters = bed.masterInvocations
        #expect(masters.count == 2, "Q9: two collect connections, and no more")
        #expect(
            masters[0].contains("IdentityAgent=none"),
            "Q9: pass 1 forbids the key agent, so every passphrase is seen and stored")
        #expect(
            !masters[1].contains("IdentityAgent=none"),
            "Q9: pass 2 is the only one that may consult it")
        #expect(
            masters.allSatisfy { $0.contains("StrictHostKeyChecking=ask") },
            "docs/design/secrets.md: the collect connection runs `ask` so the question can be relayed")
        #expect(
            masters.allSatisfy { $0.contains("UseKeychain=no") },
            "docs/design/ssh.md: every passphrase reaches the askpass, never Apple's keychain")

        // K10: 300 s while a human is typing, and 60 s for the master that follows.
        let session = try #require(bed.bridge.records.first?.session)
        #expect(
            session.expiresAt.timeIntervalSince(session.mintedAt) == 300,
            "K10: the collect connection's token lives 300 s")
        #expect(bed.secrets.broker.collectDeadline == 300)
        #expect(bed.secrets.broker.authenticationDeadline == 60)
        let created = try #require(try await bed.locations.first)
        let configuration = try SSHProcess.masterConfiguration(
            for: created, environment: ProcessInfo.processInfo.environment)
        #expect(
            configuration.authenticationDeadline == 60,
            "K10: the master `add` brings up afterwards is the unattended one, at 60 s")
        #expect(configuration.agentDependent, "and it is the location that waits for the agent")
    }
}

// MARK: - Q10 .. Q15: `sshdrive auth`

extension AgentScenarios.AddFlowScenarios {

    /// Whether the replica was asked to add or remove a domain in `calls`.
    static func touchesADomain(_ calls: some Sequence<FakeReplica.Call>) -> Bool {
        calls.contains { call in
            switch call {
            case .addDomain, .removeDomain: return true
            default: return false
            }
        }
    }

    /// **Q10** - a prompt the keychain had no answer for is named, and `sshdrive auth`
    /// stores the answer and reconnects without touching the domain.
    ///
    /// When a master's askpass finds nothing stored it answers empty, and `ssh` says only
    /// `Permission denied`, which reads as a server refusing something it never saw. The
    /// broker records the account, the real master carries it out with its exit, and
    /// `status` names the item and the command that stores it (docs/design/secrets.md).
    /// `auth` is the collect connection `add` makes: the prompt reaches the terminal, the
    /// answer is stored once the connection authenticates, the stop is cleared and the
    /// location connects at once - a refused password has no schedule to wait for - and
    /// no domain is added or removed, so nothing in Finder is re-created.
    @Test func q10AuthStoresWhatAPromptFoundMissingAndReconnectsInPlace() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        let first = ScriptedTerminal([.init(match: "password", answer: "testbed-password")])
        _ = try await bed.add("alec@nas:2201", first, nickname: "nas")
        let account = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        let location = try #require(try await bed.locations.first)
        #expect(location.secrets == [account])

        // The item goes. The agent's next master asks for it, finds nothing, answers
        // empty, and is refused.
        try bed.store.removeSecret(forKey: account)
        var configuration = try SSHProcess.masterConfiguration(
            for: location, environment: ProcessInfo.processInfo.environment)
        configuration.askpassPath = bed.bridge.executablePath
        configuration.askpass = bed.secrets.broker
        let master = SSHMaster(configuration: configuration)
        var refusal: SSHProcessError?
        do {
            try await master.connect()
            Issue.record("Q10: a master with nothing stored must not authenticate")
        } catch let error as SSHProcessError {
            refusal = error
        }
        await master.shutdown()
        let refused = try #require(refusal)
        #expect(refused.classification == .passwordRefused, "the server saw an empty password")
        #expect(refused.unstoredSecrets == [account], "Q10: the master carries the account out")
        #expect(
            bed.masterInvocations.last?.contains("UseKeychain=no") == true,
            "the master reads no passphrase out of Apple's keychain")

        // The location's own connection is refused the same way, and `status` says what
        // to run.
        let gate = try #require(await bed.harness.manager.gate(locationID: location.id))
        bed.harness.launcher.fail(
            classification: .passwordRefused,
            stderr: "Permission denied (publickey,password).",
            unstoredSecrets: refused.unstoredSecrets)
        await gate.drop(reason: "the master was killed")
        await bed.harness.settle { await gate.stateSentence().contains("stopped") }
        let advice = "the password for alec@nas is not stored; run `sshdrive auth nas`"
        #expect(try await Self.lastError(bed, "nas") == advice)
        #expect(
            try await bed.harness.control("show", ["name": "nas"])["lastError"] as? String
                == advice)

        let callsBefore = bed.harness.replica.calls.count
        let attemptsBefore = bed.harness.launcher.attempts
        bed.harness.launcher.succeed()
        let terminal = ScriptedTerminal([.init(match: "password", answer: "testbed-password")])
        let report = try await bed.harness.control("auth", ["name": "nas"], relay: terminal)

        #expect(
            terminal.prompts.map(\.prompt)
                == [OpenSSHPrompts.password(user: "alec", host: "nas")],
            "Q10: the prompt reached the terminal")
        #expect(
            terminal.prompts.first?.detail.hasPrefix(
                "It will be stored in your keychain as the password for alec@nas.") == true,
            "the banner names the item the answer becomes")
        #expect(terminal.unscripted.isEmpty)
        #expect(try bed.store.secret(forKey: account) == "testbed-password", "Q10: and is stored")
        #expect(try await bed.locations.first?.secrets == [account])
        #expect(report["stored"] as? [String] == ["password stored for alec@nas"])
        #expect(report["agentDependentChanged"] as? Bool == false)
        #expect(report["reconnecting"] as? Bool == true)

        await bed.harness.settle { await gate.isConnected }
        #expect(await gate.isConnected, "Q10: connected at once")
        #expect(bed.harness.launcher.attempts == attemptsBefore + 1, "with one attempt")
        #expect(try await Self.lastError(bed, "nas") == "none")
        #expect(
            !Self.touchesADomain(bed.harness.replica.calls.dropFirst(callsBefore)),
            "Q10: no domain was added or removed")
        #expect(try await bed.harness.replica.domains().count == 1)
        #expect(
            !terminal.notes.contains { $0.contains("Connecting once to check") },
            "a plain `auth` narrates nothing")
    }

    /// **Q11** - `auth` replaces a refused password, for every location that uses it.
    ///
    /// `passwordRefused` is never retried on its own, because a stale stored password
    /// tried on a schedule locks the account (docs/design/offline.md); `auth` is the user
    /// acting. Its first pass offers the stored password, is refused, masks it and asks
    /// the terminal, as `add` does for a second location on a host whose password has
    /// changed (docs/design/secrets.md). Two locations on one account share the item, so
    /// the second one, stopped the same way, reconnects with the new password too.
    @Test func q11AuthReplacesARefusedPasswordForEveryLocationThatUsesIt() async throws {
        let bed = try await Bed(profile: Self.passwordProfile("old-password")) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        let first = ScriptedTerminal([.init(match: "password", answer: "old-password")])
        _ = try await bed.add("alec@nas:2201", first, nickname: "nas")
        _ = try await bed.add("alec@nas:2201", ScriptedTerminal(), nickname: "nas2")
        let account = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        let locations = try await bed.locations
        #expect(locations.map(\.secrets) == [[account], [account]])

        // The password changes on the server, and both locations are refused with the
        // old one.
        try bed.stub.setPassword("new-password", forHost: "nas")
        bed.harness.launcher.fail(
            classification: .passwordRefused,
            stderr: "Permission denied (publickey,password).")
        var gates: [ConnectionGate] = []
        for location in locations {
            let gate = try #require(await bed.harness.manager.gate(locationID: location.id))
            await gate.drop(reason: "the master was killed")
            gates.append(gate)
        }
        for gate in gates {
            await bed.harness.settle { await gate.stateSentence().contains("stopped") }
        }
        let lastError = try await Self.lastError(bed, "nas")
        #expect(
            lastError.contains("Permission denied") && !lastError.contains("sshdrive auth"),
            "Q11: nothing was missing, so the server's own words: \(lastError)")

        bed.harness.launcher.succeed()
        let terminal = ScriptedTerminal([.init(match: "password", answer: "new-password")])
        let report = try await bed.harness.control("auth", ["name": "nas"], relay: terminal)

        #expect(terminal.prompts.count == 1, "Q11: asked once, after the stored one was refused")
        #expect(
            terminal.notes.contains { $0.contains("did not work; asking again") },
            "Q11: and `auth` says why it is asking")
        #expect(try bed.store.secret(forKey: account) == "new-password")
        #expect(report["alsoReconnecting"] as? [String] == ["nas2"])
        for gate in gates {
            await bed.harness.settle { await gate.isConnected }
            #expect(await gate.isConnected, "Q11: both locations connected again")
        }
    }

    /// **Q12** - `auth` updates `agentDependent`, and still leaves the domain alone.
    ///
    /// A location added through the key agent alone (Q9) keeps the config's
    /// `IdentityAgent` and waits for the agent after login. Answering the password prompt
    /// the first pass of `auth` raises makes it a location that authenticates without the
    /// agent: `agentDependent` is cleared in `config.json`, and the location's connection
    /// is started again from the saved location, because a gate keeps the location it
    /// was built with. No domain is added or removed.
    @Test func q12AuthClearsAgentDependentWithoutTouchingTheDomain() async throws {
        let bed = try await Bed(
            profile: ServerProfile.debian.with(auth: .keyOrPassword("testbed-password")),
            agentOnlyKey: true
        ) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        _ = try await bed.add(
            "alec@nas:2201", ScriptedTerminal([.init(match: "password", answer: "")]),
            nickname: "nas")
        let location = try #require(try await bed.locations.first)
        #expect(location.agentDependent, "Q12: added through the key agent alone")
        let before = try #require(await bed.harness.manager.gate(locationID: location.id))
        let callsBefore = bed.harness.replica.calls.count

        let terminal = ScriptedTerminal([.init(match: "password", answer: "testbed-password")])
        let report = try await bed.harness.control(
            "auth", ["name": "nas", "verbose": "true"], relay: terminal)

        let account = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        #expect(report["agentDependent"] as? Bool == false)
        #expect(report["agentDependentChanged"] as? Bool == true)
        let saved = try #require(try await bed.locations.first)
        #expect(!saved.agentDependent, "Q12: config.json says so")
        #expect(saved.secrets == [account])
        #expect(try bed.store.secret(forKey: account) == "testbed-password")
        let configuration = try SSHProcess.masterConfiguration(
            for: saved, environment: ProcessInfo.processInfo.environment)
        #expect(!configuration.agentDependent, "the next master runs `IdentityAgent=none`")

        let after = try #require(await bed.harness.manager.gate(locationID: location.id))
        #expect(after !== before, "Q12: the connection was started again from the saved location")
        await bed.harness.settle { await after.isConnected }
        #expect(await after.isConnected)
        #expect(
            !Self.touchesADomain(bed.harness.replica.calls.dropFirst(callsBefore)),
            "Q12: no domain was added or removed")
        #expect(
            terminal.notes.contains { $0.contains("Connecting once to check") },
            "`auth -v` narrates")
    }

    /// **Q13** - two locations that need one item neither has stored, as two locations
    /// behind one key whose passphrase only Apple's login keychain held: both masters ask
    /// for it, find nothing, and are refused. `auth` for either one stores it once,
    /// reconnects both, and records the item in the other's `secrets` as well, so `remove`
    /// of one never deletes an item the other uses (docs/design/secrets.md). The
    /// password stands in for the passphrase: the keychain item is shared the same way.
    @Test func q13AuthForOneLocationReconnectsEveryLocationMissingTheSameItem() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        let first = ScriptedTerminal([.init(match: "password", answer: "testbed-password")])
        _ = try await bed.add("alec@nas:2201", first, nickname: "workshop")
        _ = try await bed.add("alec@nas:2201", ScriptedTerminal(), nickname: "dencfg")
        let account = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account

        // The item is not in the keychain, and `dencfg` does not name it, so only what its
        // own prompt found missing can tie it to the item `auth` stores.
        try bed.store.removeSecret(forKey: account)
        try await bed.harness.manager.mutateConfiguration { file in
            if let index = file.locations.firstIndex(where: { $0.displayName == "dencfg" }) {
                file.locations[index].secrets = []
            }
        }
        bed.harness.launcher.fail(
            classification: .passwordRefused,
            stderr: "Permission denied (publickey,password).",
            unstoredSecrets: [account])
        var gates: [ConnectionGate] = []
        for location in try await bed.locations {
            let gate = try #require(await bed.harness.manager.gate(locationID: location.id))
            await gate.drop(reason: "the master was killed")
            gates.append(gate)
        }
        for gate in gates {
            await bed.harness.settle { await gate.stateSentence().contains("stopped") }
        }
        #expect(
            try await Self.lastError(bed, "dencfg")
                == "the password for alec@nas is not stored; run `sshdrive auth dencfg`")

        bed.harness.launcher.succeed()
        let terminal = ScriptedTerminal([.init(match: "password", answer: "testbed-password")])
        let report = try await bed.harness.control("auth", ["name": "workshop"], relay: terminal)

        #expect(terminal.prompts.count == 1, "Q13: asked once, for both")
        #expect(try bed.store.secret(forKey: account) == "testbed-password")
        #expect(report["alsoReconnecting"] as? [String] == ["dencfg"])
        for gate in gates {
            await bed.harness.settle { await gate.isConnected }
            #expect(await gate.isConnected, "Q13: both locations connected again")
        }
        #expect(
            try await bed.locations.map(\.secrets) == [[account], [account]],
            "Q13: and both name the item")
    }

    /// **Q14** - `auth` never sends the server the stored password it refused.
    ///
    /// The stored password a `passwordRefused` stop was refused with is known to be wrong,
    /// and a server counts every failed login towards locking the account
    /// (docs/design/offline.md rule 6). The broker records which stored item answered the
    /// master's last password prompt, the master carries it out with its exit, and the
    /// location's gate keeps it. `auth` masks it from its first attempt, so the prompt is
    /// relayed the first time `ssh` asks and the server sees one login, with the new
    /// password (docs/design/secrets.md).
    @Test func q14AuthNeverSendsTheServerAPasswordItRefused() async throws {
        let bed = try await Bed(profile: Self.passwordProfile("old-password")) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        let first = ScriptedTerminal([.init(match: "password", answer: "old-password")])
        _ = try await bed.add("alec@nas:2201", first, nickname: "nas")
        let account = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        let location = try #require(try await bed.locations.first)

        // The password changes on the server. The agent's next master answers its prompt
        // from the keychain and is refused.
        try bed.stub.setPassword("new-password", forHost: "nas")
        let refused = try await Self.refusedMaster(bed, location)
        #expect(refused.classification == .passwordRefused)
        #expect(refused.refusedSecret == account, "Q14: the master carries the refused item out")
        #expect(refused.unstoredSecrets.isEmpty, "Q14: and nothing was missing")

        let gate = try #require(await bed.harness.manager.gate(locationID: location.id))
        bed.harness.launcher.fail(
            classification: .passwordRefused,
            stderr: "Permission denied (publickey,password).",
            refusedSecret: refused.refusedSecret)
        await gate.drop(reason: "the master was killed")
        await bed.harness.settle { await gate.stateSentence().contains("stopped") }
        #expect(await gate.refusedSecret == account, "Q14: the gate keeps it")

        let sent = bed.stub.passwordAttempts.count
        bed.harness.launcher.succeed()
        let terminal = ScriptedTerminal([.init(match: "password", answer: "new-password")])
        let report = try await bed.harness.control("auth", ["name": "nas"], relay: terminal)

        #expect(
            bed.stub.passwordAttempts.dropFirst(sent).map(\.password) == ["new-password"],
            "Q14: the server saw one login, with the new password")
        #expect(
            terminal.prompts.map(\.prompt)
                == [OpenSSHPrompts.password(user: "alec", host: "nas")],
            "Q14: relayed the first time ssh asked")
        #expect(terminal.unscripted.isEmpty)
        #expect(
            terminal.notes.contains(
                "The password for alec@nas was refused on the last attempt; asking for it again."),
            "Q14: and `auth` says why it is asking")
        #expect(
            !terminal.notes.contains { $0.contains("did not work") },
            "Q14: no attempt was refused first")
        #expect(try bed.store.secret(forKey: account) == "new-password", "Q14: and stores it")
        #expect(report["reconnecting"] as? Bool == true)
        await bed.harness.settle { await gate.isConnected }
        #expect(await gate.isConnected, "Q14: the location reconnected")
        #expect(await gate.refusedSecret == nil, "and the connection cleared the record")
    }

    /// **Q14** on a `ProxyJump` chain: only the item the server refused is masked. The
    /// hop asked first and accepted its stored password, so `auth` sends it as before and
    /// only the destination's prompt reaches the terminal.
    @Test func q14OnAChainOnlyTheRefusedPasswordIsAskedFor() async throws {
        let bed = try await Bed(profile: Self.passwordProfile("old-password")) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        try bed.stub.setPassword("hop-a-password", forHost: "bastion-a")
        let first = ScriptedTerminal([
            .init(match: "alec@bastion-a's password: ", answer: "hop-a-password"),
            .init(match: "alec@nas's password: ", answer: "old-password"),
        ])
        _ = try await bed.add(
            "alec@nas:2201", first, nickname: "nas", jump: "alec@bastion-a:2301")
        let hop = SecretKey.password(
            SSHDestination(user: "alec", hostname: "bastion-a", port: 2301)).account
        let destination = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        let location = try #require(try await bed.locations.first)

        try bed.stub.setPassword("new-password", forHost: "nas")
        let refused = try await Self.refusedMaster(bed, location)
        #expect(refused.classification == .passwordRefused)
        #expect(
            refused.refusedSecret == destination, "Q14: the destination's item, not the hop's")

        let gate = try #require(await bed.harness.manager.gate(locationID: location.id))
        bed.harness.launcher.fail(
            classification: .passwordRefused,
            stderr: "Permission denied (publickey,password).",
            refusedSecret: refused.refusedSecret)
        await gate.drop(reason: "the master was killed")
        await bed.harness.settle { await gate.stateSentence().contains("stopped") }

        let sent = bed.stub.passwordAttempts.count
        bed.harness.launcher.succeed()
        let terminal = ScriptedTerminal([
            .init(match: "alec@nas's password: ", answer: "new-password")
        ])
        _ = try await bed.harness.control("auth", ["name": "nas"], relay: terminal)

        #expect(
            bed.stub.passwordAttempts.dropFirst(sent).map { "\($0.host) \($0.password)" }
                == ["bastion-a hop-a-password", "nas new-password"],
            "Q14: the hop was sent its stored password, the destination only the new one")
        #expect(
            terminal.prompts.map(\.prompt)
                == [OpenSSHPrompts.password(user: "alec", host: "nas")],
            "Q14: only the destination's prompt reached the terminal")
        #expect(terminal.unscripted.isEmpty)
        #expect(try bed.store.secret(forKey: hop) == "hop-a-password")
        #expect(try bed.store.secret(forKey: destination) == "new-password")
        await bed.harness.settle { await gate.isConnected }
        #expect(await gate.isConnected, "Q14: the location reconnected")
    }

    /// **Q14**, the other side: a location stopped by anything but a refused stored
    /// password has nothing masked. Here the passphrase of a key was not stored; `auth`
    /// asks for it, and sends the stored password, which is right, without asking.
    @Test func q14AStopThatRefusedNoStoredPasswordMasksNothing() async throws {
        let passphrasePrompt = "Enter passphrase for key '/Users/alec/.ssh/id_nas': "
        let bed = try await Bed(profile: Self.passwordProfile(), extraPrompt: passphrasePrompt) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        let first = ScriptedTerminal([
            .init(match: "passphrase", answer: ""),
            .init(match: "password", answer: "testbed-password"),
        ])
        _ = try await bed.add("alec@nas:2201", first, nickname: "nas")
        let password = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        let passphrase = SecretKey.passphrase(path: "/Users/alec/.ssh/id_nas").account
        let location = try #require(try await bed.locations.first)
        #expect(location.secrets == [password], "the passphrase was skipped at `add`")

        let gate = try #require(await bed.harness.manager.gate(locationID: location.id))
        bed.harness.launcher.fail(
            classification: .authenticationFailed, stderr: "Permission denied (publickey).",
            unstoredSecrets: [passphrase])
        await gate.drop(reason: "the master was killed")
        await bed.harness.settle { await gate.stateSentence().contains("stopped") }
        #expect(await gate.refusedSecret == nil, "Q14: no stored password was refused")

        let sent = bed.stub.passwordAttempts.count
        bed.harness.launcher.succeed()
        let terminal = ScriptedTerminal([.init(match: "passphrase", answer: "open sesame")])
        _ = try await bed.harness.control("auth", ["name": "nas"], relay: terminal)

        #expect(
            terminal.prompts.map(\.prompt) == [passphrasePrompt],
            "Q14: asked for the passphrase and nothing else")
        #expect(terminal.unscripted.isEmpty)
        #expect(
            bed.stub.passwordAttempts.dropFirst(sent).map(\.password) == ["testbed-password"],
            "Q14: the stored password was sent once, without asking")
        #expect(!terminal.notes.contains { $0.contains("was refused on the last attempt") })
        #expect(try bed.store.secret(forKey: passphrase) == "open sesame")
        await bed.harness.settle { await gate.isConnected }
        #expect(await gate.isConnected, "Q14: the location reconnected")
    }

    /// **Q14**, the gate's half: the refused item stays until a connection succeeds or a
    /// later refusal replaces it. A failure that says nothing about a credential - the
    /// network gone when `debug breaker --connect` tries - leaves it, so a later `auth`
    /// still masks it (docs/design/secrets.md).
    @Test func q14TheRefusedItemOutlivesAFailureThatSaysNothingAboutIt() async throws {
        let harness = try AgentHarness(clock: VirtualAgentClock())
        let location = try await harness.addLocation(nickname: "nas")
        _ = try await harness.manager.runtime(for: location)
        // The two timers a mounted location carries would call the transport mid-scenario
        // and connect a dropped gate.
        await harness.manager.detector(locationID: location.id)?.stop()
        await harness.manager.evictor(locationID: location.id)?.stop()
        await harness.quiesceConnects()
        let gate = try #require(await harness.manager.gate(locationID: location.id))
        let account = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account

        harness.launcher.fail(
            classification: .passwordRefused,
            stderr: "Permission denied (publickey,password).", refusedSecret: account)
        await gate.drop(reason: "the master was killed")
        await harness.settle { await gate.stateSentence().contains("stopped") }
        #expect(await gate.refusedSecret == account)

        harness.launcher.fail(
            classification: .transient,
            stderr: "ssh: connect to host nas port 2201: Network is unreachable")
        await gate.clearStopAndConnect()
        await harness.settle { await gate.stateSentence().contains("backing off") }
        #expect(await gate.refusedSecret == account, "Q14: a network failure leaves it")

        // The backoff's own attempt meets a refused key: a refusal with no stored
        // password behind it.
        harness.launcher.fail(
            classification: .authenticationFailed, stderr: "Permission denied (publickey).")
        await harness.clock.advanceAndSettle(5)
        await harness.settle { await gate.stateSentence().contains("stopped") }
        #expect(await gate.refusedSecret == nil, "Q14: a later refusal replaces it")

        harness.launcher.fail(
            classification: .passwordRefused,
            stderr: "Permission denied (publickey,password).", refusedSecret: account)
        await gate.clearStopAndConnect()
        await harness.settle { await gate.refusedSecret == account }
        #expect(await gate.refusedSecret == account)
        harness.launcher.succeed()
        await gate.clearStopAndConnect()
        await harness.settle { await gate.isConnected }
        #expect(await gate.refusedSecret == nil, "Q14: a connection clears it")

        await harness.manager.dropRuntime(locationID: location.id)
    }

    /// **Q14** across locations: `auth` reconnects another location only when that cannot
    /// send a refused password again. `inner` reaches its server through `nas` and was
    /// refused at its own destination. `auth nas` stores the bastion's item, which `inner`
    /// uses too, but not the one `inner` was refused with, so `inner` stays stopped until
    /// its own `auth` asks for its password.
    @Test func q14AuthLeavesStoppedALocationRefusedAPasswordItDidNotReplace() async throws {
        let bed = try await Bed(profile: Self.passwordProfile("nas-password")) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        try bed.stub.setPassword("inner-password", forHost: "inner")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "alec@nas's password: ", answer: "nas-password")]),
            nickname: "nas")
        _ = try await bed.add(
            "alec@inner:2202",
            ScriptedTerminal([
                .init(match: "alec@inner's password: ", answer: "inner-password")
            ]),
            nickname: "inner", jump: "alec@nas:2201")
        let bastion = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        let destination = SecretKey.password(
            SSHDestination(user: "alec", hostname: "inner", port: 2202)).account
        let locations = try await bed.locations
        let inner = try #require(locations.first { $0.displayName == "inner" })
        #expect(Set(inner.secrets) == [bastion, destination])

        try bed.stub.setPassword("inner-new-password", forHost: "inner")
        let refused = try await Self.refusedMaster(bed, inner)
        #expect(refused.refusedSecret == destination)
        let gate = try #require(await bed.harness.manager.gate(locationID: inner.id))
        bed.harness.launcher.fail(
            classification: .passwordRefused,
            stderr: "Permission denied (publickey,password).",
            refusedSecret: refused.refusedSecret)
        await gate.drop(reason: "the master was killed")
        await bed.harness.settle { await gate.stateSentence().contains("stopped") }

        let attempts = bed.harness.launcher.attempts
        let report = try await bed.harness.control(
            "auth", ["name": "nas"], relay: ScriptedTerminal())
        #expect(report["stored"] as? [String] == ["password stored for alec@nas"])
        #expect(report["alsoReconnecting"] as? [String] == [], "Q14: `inner` was not retried")
        #expect(bed.harness.launcher.attempts == attempts, "Q14: and made no attempt")
        #expect(await gate.refusedSecret == destination)

        bed.harness.launcher.succeed()
        let terminal = ScriptedTerminal([
            .init(match: "alec@inner's password: ", answer: "inner-new-password")
        ])
        _ = try await bed.harness.control("auth", ["name": "inner"], relay: terminal)
        #expect(
            terminal.prompts.map(\.prompt)
                == [OpenSSHPrompts.password(user: "alec", host: "inner")],
            "Q14: its own `auth` asks for the refused password")
        await bed.harness.settle { await gate.isConnected }
        #expect(await gate.isConnected, "Q14: and reconnects it")
    }

    /// **Q15** (`SQ-049`) - `auth` accepts a new host key once a changed one is removed,
    /// and `status` prints the commands.
    ///
    /// The agent's masters run `StrictHostKeyChecking=yes`, so a changed key and one
    /// `known_hosts` does not hold both stop the location, and the slow retry only checks
    /// the same file again. `auth`'s collect connection runs under `ask`. A changed key
    /// raises no question there either, so `auth` fails, stores nothing and leaves the
    /// location stopped, naming the entry to remove under the name `ssh` gave it. Once the
    /// entry is gone the key is unknown: `auth` relays the fingerprint question, and a yes
    /// reconnects the location at once (docs/design/secrets.md).
    @Test func q15AuthAcceptsANewHostKeyOnceTheChangedOneIsRemoved() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "nas")
        let location = try #require(try await bed.locations.first)
        let gate = try #require(await bed.harness.manager.gate(locationID: location.id))

        // The server's key changes, and the location's own master meets it.
        try bed.stub.setHostKey(.changed)
        let changed = try await Self.refusedMaster(bed, location)
        #expect(changed.classification == .hostKeyFailed)
        bed.harness.launcher.fail(
            classification: .hostKeyFailed, stderr: Self.stderr(of: changed))
        await gate.drop(reason: "the master was killed")
        await bed.harness.settle {
            await gate.stateSentence().hasPrefix("stopped: hostKeyFailed")
        }
        var row = try await Self.statusRow(bed, "nas")
        #expect(
            row["hostKeyAdvice"] as? [String]
                == ["ssh-keygen -R '[nas]:2201'", "sshdrive auth nas"],
            "Q15: the entry as `known_hosts` holds it, quoted for the shell, then `auth`")
        #expect(
            row["hostKeyProblem"] as? String
                == "the server's host key changed. If the server really has a new key, run:")

        // `auth` before the entry is removed: no question, nothing stored, still stopped.
        let attempts = bed.harness.launcher.attempts
        let early = ScriptedTerminal()
        var message = ""
        do {
            _ = try await bed.harness.control("auth", ["name": "nas"], relay: early)
            Issue.record("Q15: `auth` cannot accept a changed key")
        } catch {
            message = error.localizedDescription
        }
        #expect(message.contains("run `ssh-keygen -R '[nas]:2201'`"), "Q15: \(message)")
        #expect(early.prompts.isEmpty, "SQ-049: a changed key raises no question")
        #expect(bed.harness.launcher.attempts == attempts, "Q15: the location stays stopped")

        // `ssh-keygen -R`: `known_hosts` holds no key for the server now, and the slow
        // retry is refused for that too.
        try bed.stub.setHostKey(.unknown)
        let unknown = try await Self.refusedMaster(bed, location)
        #expect(unknown.classification == .hostKeyFailed)
        bed.harness.launcher.fail(
            classification: .hostKeyFailed, stderr: Self.stderr(of: unknown))
        await bed.harness.clock.advanceAndSettle(6 * 60 + 1)
        await bed.harness.settle {
            guard bed.harness.launcher.attempts > attempts else { return false }
            let sentence = await gate.lastFailureSentence() ?? ""
            return sentence.contains("Host key verification failed")
                && !sentence.contains("CHANGED")
        }
        row = try await Self.statusRow(bed, "nas")
        #expect(
            row["hostKeyAdvice"] as? [String] == ["sshdrive auth nas"],
            "Q15: nothing is left to remove")

        // `auth` relays the question, and a yes reconnects the location at once. The
        // password comes from the keychain, as it did for the master.
        bed.harness.launcher.succeed()
        let terminal = ScriptedTerminal([.init(match: "continue connecting", answer: "yes")])
        let report = try await bed.harness.control("auth", ["name": "nas"], relay: terminal)
        #expect(terminal.prompts.map(\.kind) == ["hostkey"], "Q15: the question alone")
        #expect(terminal.unscripted.isEmpty)
        #expect(report["reconnecting"] as? Bool == true)
        await bed.harness.settle { await gate.isConnected }
        #expect(await gate.isConnected, "Q15: connected at once")
        row = try await Self.statusRow(bed, "nas")
        #expect(row["hostKeyAdvice"] == nil)
        #expect(row["lastError"] as? String == "none")
    }

    /// The stderr a failed master carried out.
    static func stderr(of error: SSHProcessError) -> String {
        if case let .connectionFailed(_, stderr, _, _) = error { return stderr }
        return ""
    }

    /// `status`'s row for one location.
    static func statusRow(_ bed: Bed, _ name: String) async throws -> [String: Any] {
        let rows = try await bed.harness.control("status", ["name": name])
        return (rows["locations"] as? [[String: Any]])?.first ?? [:]
    }

    /// The location's own master, run once against the stub with the agent's broker, as
    /// the agent's next reconnect would run it, and the error it fails with.
    static func refusedMaster(_ bed: Bed, _ location: Location) async throws -> SSHProcessError {
        var configuration = try SSHProcess.masterConfiguration(
            for: location, environment: ProcessInfo.processInfo.environment)
        configuration.askpassPath = bed.bridge.executablePath
        configuration.askpass = bed.secrets.broker
        let master = SSHMaster(configuration: configuration)
        var refusal: SSHProcessError?
        do {
            try await master.connect()
        } catch let error as SSHProcessError {
            refusal = error
        }
        await master.shutdown()
        return try #require(refusal, "the master must not authenticate")
    }

    /// `status`'s last-error line for one location.
    static func lastError(_ bed: Bed, _ name: String) async throws -> String {
        let rows = try await bed.harness.control("status", ["name": name])
        let row = (rows["locations"] as? [[String: Any]])?.first
        return row?["lastError"] as? String ?? ""
    }
}

// MARK: - Q16 .. Q17: what `remove` deletes from the keychain

extension AgentScenarios.AddFlowScenarios {

    /// The host of every `ssh -G` the stub ran after the first `since` invocations.
    static func resolvedHosts(_ bed: Bed, since: Int) -> [String] {
        bed.stub.invocations.dropFirst(since).filter { $0.contains("-G") }.compactMap(\.last)
    }

    /// A server that takes a key held only in the key agent, or a password.
    static func agentKeyOrPasswordProfile(_ password: String = "testbed-password") -> ServerProfile {
        ServerProfile.debian.with(auth: .keyOrPassword(password))
    }

    /// **Q16** - `remove` keeps a keychain item that a location with no runtime can use.
    ///
    /// Items are keyed on the account, never on a location, and a location's `secrets`
    /// names only what its own collect connection used and what `auth` recorded for it
    /// (docs/design/secrets.md). Both locations here were added through the key agent
    /// alone, so neither stored anything, and the second was unmounted, so it had no
    /// runtime when `auth` for the first stored the password: nothing tied the item to
    /// it, and it can still be answered from it, since its master falls back to the
    /// password whenever the key agent has nothing to offer. `remove` of the first
    /// resolves both with one `ssh -G`, since their command lines are the same, for its
    /// helper check and for the keychain, keeps the item, says why, and records it in the
    /// second's `secrets`, so `remove` of that one deletes it, and resolves nothing, since
    /// no location is left to ask about. An item the removed location names and the
    /// keychain does not hold is reported neither removed nor kept.
    @Test func q16RemoveKeepsAnItemALocationWithNoRuntimeCanUse() async throws {
        let bed = try await Bed(profile: Self.agentKeyOrPasswordProfile(), agentOnlyKey: true) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        for name in ["nas", "nas-docs"] {
            _ = try await bed.add(
                "alec@nas:2201", ScriptedTerminal([.init(match: "password", answer: "")]),
                nickname: name)
        }
        #expect(try await bed.locations.map(\.agentDependent) == [true, true])
        _ = try await bed.harness.control("unmount", ["name": "nas-docs"])
        let docs = try #require(try await bed.locations.first { $0.displayName == "nas-docs" })
        #expect(await bed.harness.manager.gate(locationID: docs.id) == nil, "Q16: no runtime")

        let report = try await bed.harness.control(
            "auth", ["name": "nas"],
            relay: ScriptedTerminal([.init(match: "password", answer: "testbed-password")]))
        let account = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        #expect(report["alsoReconnecting"] as? [String] == [])
        #expect(try bed.store.accounts() == [account])
        #expect(
            try await bed.locations.map(\.secrets) == [[account], []],
            "Q16: the location with no runtime does not name the item")

        // An item `nas` names that the keychain no longer holds, as after
        // `sshdrive debug secrets delete`.
        let gone = SecretKey.passphrase(path: "/Users/alec/.ssh/id_gone").account
        try await bed.harness.manager.mutateConfiguration { file in
            if let index = file.locations.firstIndex(where: { $0.displayName == "nas" }) {
                file.locations[index].secrets.append(gone)
            }
        }

        var since = bed.stub.invocations.count
        let removal = try await bed.harness.control("remove", ["name": "nas"])
        #expect(removal["removed"] as? [String] == ["nas"])
        #expect(removal["secretsRemoved"] as? [String] == [], "Q16: nothing nas-docs can use")
        #expect(
            removal["secretsKept"] as? [[String: String]]
                == [["item": account, "reason": "nas-docs can use it"]],
            "Q16: kept, with the reason, and the item nobody holds is neither")
        #expect(
            Self.resolvedHosts(bed, since: since) == ["nas"],
            "one ssh -G, for the one command line both locations have")
        #expect(try bed.store.secret(forKey: account) == "testbed-password", "Q16: still there")
        #expect(
            try await bed.locations.map(\.secrets) == [[account]],
            "Q16: and the location that can use it names it now")

        since = bed.stub.invocations.count
        let last = try await bed.harness.control("remove", ["name": "nas-docs"])
        #expect(last["secretsRemoved"] as? [String] == [account], "Q16: it goes with the last")
        #expect((last["secretsKept"] as? [[String: String]])?.isEmpty == true)
        #expect(Self.resolvedHosts(bed, since: since).isEmpty, "with nobody left to ask about")
        #expect(try bed.store.accounts().isEmpty)
    }

    /// **Q17** - `remove` reads what a remaining location can use off `ssh -G`: here the
    /// same account under another alias.
    ///
    /// `ssh -G` resolves `nas` to `nas.example.internal`, and the second location was
    /// added under that name, so the two share `password:alec@nas.example.internal:2201`
    /// without naming each other. Both were added through the key agent alone, and the
    /// second was connected when `auth` for the first stored the password, so `auth` did
    /// not retry it and recorded nothing for it. `remove` of the first resolves itself and
    /// the second for its helper check, finds the same item in the second's resolution,
    /// and keeps it.
    @Test func q17RemoveKeepsAnItemTheSameAccountUnderAnotherAliasCanUse() async throws {
        let bed = try await Bed(profile: Self.agentKeyOrPasswordProfile(), agentOnlyKey: true) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        try bed.stub.setResolvedHostname("nas.example.internal", forAlias: "nas")
        _ = try await bed.add(
            "alec@nas:2201", ScriptedTerminal([.init(match: "password", answer: "")]),
            nickname: "nas")
        _ = try await bed.add(
            "alec@nas.example.internal:2201",
            ScriptedTerminal([.init(match: "password", answer: "")]), nickname: "fqdn")
        let fqdn = try #require(try await bed.locations.first { $0.displayName == "fqdn" })
        let gate = try #require(await bed.harness.manager.gate(locationID: fqdn.id))
        #expect(await gate.isConnected, "Q17: connected through the key agent")

        let report = try await bed.harness.control(
            "auth", ["name": "nas"],
            relay: ScriptedTerminal([.init(match: "password", answer: "testbed-password")]))
        let account = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas.example.internal", port: 2201)).account
        #expect(report["alsoReconnecting"] as? [String] == [], "a connected location is not retried")
        #expect(try bed.store.accounts() == [account], "keyed on the resolved hostname")
        #expect(
            try await bed.locations.map(\.secrets) == [[account], []],
            "Q17: the location under the other alias does not name the item")

        let since = bed.stub.invocations.count
        let removal = try await bed.harness.control("remove", ["name": "nas"])
        #expect(removal["secretsRemoved"] as? [String] == [])
        #expect(
            removal["secretsKept"] as? [[String: String]]
                == [["item": account, "reason": "fqdn can use it"]])
        #expect(
            Self.resolvedHosts(bed, since: since) == ["nas", "nas.example.internal"],
            "each location once, shared by the helper check and the keychain step")
        #expect(try bed.store.secret(forKey: account) == "testbed-password", "Q17: still there")
        #expect(try await bed.locations.map(\.secrets) == [[account]])
    }

    /// **Q17**, through a `ProxyJump` hop: `remove` resolves each hop of a remaining
    /// location's chain too, keeps the item of the bastion that location reaches its
    /// server through, and deletes the destination's, which nothing left uses.
    ///
    /// The second location's first pass took the bastion's password from the keychain and
    /// was skipped at its own server's prompt, so it connected through the key agent and
    /// stored nothing; its hop still falls back to that password whenever the key agent
    /// has nothing to offer.
    @Test func q17RemoveKeepsTheItemOfABastionARemainingLocationGoesThrough() async throws {
        let bed = try await Bed(
            profile: Self.agentKeyOrPasswordProfile("destination-password"), agentOnlyKey: true
        ) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        try bed.stub.setPassword("hop-a-password", forHost: "bastion-a")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([
                .init(match: "alec@bastion-a's password: ", answer: "hop-a-password"),
                .init(match: "alec@nas's password: ", answer: "destination-password"),
            ]),
            nickname: "one", jump: "alec@bastion-a:2301")
        _ = try await bed.add(
            "alec@den:2201",
            ScriptedTerminal([.init(match: "alec@den's password: ", answer: "")]),
            nickname: "two", jump: "alec@bastion-a:2301")
        let hop = SecretKey.password(
            SSHDestination(user: "alec", hostname: "bastion-a", port: 2301)).account
        let destination = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        let locations = try await bed.locations
        #expect(locations.map(\.agentDependent) == [false, true])
        #expect(
            locations.map(\.secrets) == [[hop, destination], []],
            "Q17: the second location names nothing")

        let since = bed.stub.invocations.count
        let removal = try await bed.harness.control("remove", ["name": "one"])
        #expect(removal["secretsRemoved"] as? [String] == [destination])
        #expect(
            removal["secretsKept"] as? [[String: String]]
                == [["item": hop, "reason": "two can use it"]])
        #expect(
            Self.resolvedHosts(bed, since: since) == ["nas", "den", "bastion-a"],
            "Q17: the removed location, the one left and its hop, each with its own ssh -G")
        #expect(try bed.store.accounts() == [hop])
        #expect(try await bed.locations.map(\.secrets) == [[hop]])
    }
}

// MARK: - Q18: what `set` leaves in the keychain

extension AgentScenarios.AddFlowScenarios {

    /// **Q18** - `set host` settles the items the location's old account used, by the rule
    /// `remove` follows.
    ///
    /// `work` reaches `den` through `bastion-a` and names both passwords; `docs` is on `nas`
    /// with its own. A `set` whose connection fails, here on a host key the user refuses,
    /// changes nothing. Moving `docs` to `den` answers its prompt from `den`'s item and
    /// deletes `nas`'s, which no location can use any more. Moving `work` to `nas`, where
    /// its password prompts are skipped and it connects through the key agent, keeps both
    /// its items: `den`'s because `docs` names it now, and the bastion's because `work`
    /// still goes through `bastion-a`, which `ssh -G` of `work` as it is now shows, so it
    /// is recorded on `work` again. The reply says what was deleted and why each item was
    /// kept, which is what `set -v` prints.
    @Test func q18SetHostSettlesTheItemsTheOldAccountUsed() async throws {
        let bed = try await Bed(profile: Self.agentKeyOrPasswordProfile(), agentOnlyKey: true) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        try bed.stub.setPassword("hop-a-password", forHost: "bastion-a")
        try bed.stub.setPassword("nas-password", forHost: "nas")
        func password(_ host: String, _ port: Int = 2201) -> String {
            SecretKey.password(SSHDestination(user: "alec", hostname: host, port: port)).account
        }
        let hop = password("bastion-a", 2301)
        let den = password("den")
        let nas = password("nas")

        _ = try await bed.add(
            "alec@den:2201",
            ScriptedTerminal([
                .init(match: "alec@bastion-a's password: ", answer: "hop-a-password"),
                .init(match: "alec@den's password: ", answer: "testbed-password"),
            ]),
            nickname: "work", jump: "alec@bastion-a:2301")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "alec@nas's password: ", answer: "nas-password")]),
            nickname: "docs")
        #expect(try await bed.locations.map(\.secrets) == [[hop, den], [nas]])
        #expect(Set(try bed.store.accounts()) == [hop, den, nas])

        // The user refuses the new destination's host key: nothing is saved, and the
        // keychain is as it was.
        try bed.stub.setHostKey(.unknown)
        await #expect(throws: (any Error).self) {
            _ = try await bed.harness.control(
                "set", ["name": "docs", "key": "host", "value": "alec@far:2201"],
                relay: ScriptedTerminal([.init(match: "continue connecting", answer: "no")]))
        }
        try bed.stub.setHostKey(.known)
        #expect(try await bed.locations.map(\.host) == ["den", "nas"], "Q18: nothing was saved")
        #expect(try await bed.locations.map(\.secrets) == [[hop, den], [nas]])
        #expect(Set(try bed.store.accounts()) == [hop, den, nas], "Q18: nothing was deleted")

        let moved = ScriptedTerminal()
        let first = try await bed.harness.control(
            "set", ["name": "docs", "key": "host", "value": "alec@den:2201"], relay: moved)
        #expect(moved.prompts.isEmpty, "answered from the item work stored for den")
        #expect(first["secretsRemoved"] as? [String] == [nas], "Q18: no location can use it")
        #expect((first["secretsKept"] as? [[String: String]])?.isEmpty == true)
        #expect(Set(try bed.store.accounts()) == [hop, den])
        #expect(
            try await bed.locations.map(\.secrets) == [[hop, den], [den]],
            "Q18: docs names only what it uses now")

        // Every password prompt skipped, the retry with the bastion's item masked included,
        // so the location connects through the key agent and stores nothing.
        let skipped = ScriptedTerminal([.init(match: "password", answer: "", uses: 4)])
        let second = try await bed.harness.control(
            "set", ["name": "work", "key": "host", "value": "alec@nas:2201"], relay: skipped)
        #expect(skipped.unscripted.isEmpty)
        #expect(second["secretsRemoved"] as? [String] == [])
        #expect(
            second["secretsKept"] as? [[String: String]] == [
                ["item": hop, "reason": "work can use it"],
                ["item": den, "reason": "docs names it"],
            ],
            "Q18: kept by the bastion work still goes through, and by the location that names it")
        #expect(Set(try bed.store.accounts()) == [hop, den])
        let locations = try await bed.locations
        #expect(locations.map(\.secrets) == [[hop], [den]], "Q18: recorded on work again")
        #expect(locations.map(\.agentDependent) == [true, false])
    }
}

// MARK: - Q19: what a failed `add` leaves in the keychain

extension AgentScenarios.AddFlowScenarios {

    /// **Q19** - an `add` that rolls back settles the items its collect connection used,
    /// by the rule `remove` follows.
    ///
    /// The collect connection writes what it used to the keychain before the mount is
    /// tried, so an `add` on a root the server does not have (Q7) fails with its items
    /// stored. `docs` is an unmounted location on `nas` that names no password, as a
    /// location added by key does. A failed `add` on `nas` keeps the password typed for it,
    /// because `docs` can use it, and records it there; the same `add` again is answered
    /// from that item and keeps it, because `docs` names it now; a failed `add` on `den`
    /// deletes the item it stored, which no location can use. `add -v` says what was
    /// deleted and why each item was kept, and `add` without it says neither.
    @Test func q19AFailedAddSettlesTheItemsItsCollectConnectionUsed() async throws {
        let bed = try await Bed(profile: Self.passwordProfile(), remoteRoot: "/srv/typo") {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        let docs = Location(nickname: "docs", host: "nas", user: "alec", port: 2201)
        try await bed.harness.manager.mutateConfiguration { $0.locations.append(docs) }
        let nas = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        let den = SecretKey.password(
            SSHDestination(user: "alec", hostname: "den", port: 2201)).account

        /// `add --remote-path /srv/typo`, which fails after the collect connection, and the
        /// keychain lines it relayed.
        func failedAdd(
            _ destination: String, _ terminal: ScriptedTerminal, verbose: Bool = true
        ) async throws -> [String] {
            await #expect(throws: (any Error).self) {
                try await bed.add(
                    destination, terminal, nickname: "typo", remotePath: "/srv/typo",
                    verbose: verbose)
            }
            #expect(
                try await bed.locations.map(\.displayName) == ["docs"], "Q19: nothing was added")
            #expect(try await bed.harness.replica.domains().isEmpty)
            return terminal.notes.filter { $0.hasPrefix("Keychain item") }
        }

        let typed = ScriptedTerminal([.init(match: "password", answer: "testbed-password")])
        #expect(
            try await failedAdd("alec@nas:2201", typed)
                == ["Keychain item kept: \(nas) (docs can use it)"])
        #expect(try bed.store.accounts() == [nas], "Q19: docs can use it")
        #expect(try await bed.locations.map(\.secrets) == [[nas]], "Q19: and names it now")

        let answered = ScriptedTerminal()
        #expect(
            try await failedAdd("alec@nas:2201", answered)
                == ["Keychain item kept: \(nas) (docs names it)"])
        #expect(answered.prompts.isEmpty, "answered from the item docs names")
        #expect(try bed.store.accounts() == [nas])

        #expect(
            try await failedAdd(
                "alec@den:2201",
                ScriptedTerminal([.init(match: "password", answer: "testbed-password")]))
                == ["Keychain items removed: \(den)"])
        #expect(try bed.store.accounts() == [nas], "Q19: no location can use den's")

        let quiet = ScriptedTerminal([.init(match: "password", answer: "testbed-password")])
        #expect(try await failedAdd("alec@den:2201", quiet, verbose: false).isEmpty)
        #expect(quiet.prompts.count == 1, "den's item was deleted, so it is asked for again")
        #expect(try bed.store.accounts() == [nas])
        #expect(try await bed.locations.map(\.secrets) == [[nas]])
    }
}

// MARK: - Q20: what `remove` records when it cannot tell

extension AgentScenarios.AddFlowScenarios {

    /// **Q20** - `remove` records an item an identity file's `%` token could name on the
    /// location with that identity file, in question.
    ///
    /// `ssh -G` prints an identity file before `ssh` expands its tokens, so `two`'s
    /// `%d/.ssh/id_shared` could be the key whose passphrase `one` names, and `remove` of
    /// `one` keeps the item. It is recorded in `two`'s `secretsInQuestion`, since `two` may
    /// never have used it, so `remove` of `two`, the last location that might use it,
    /// deletes it rather than leaving an item no location names.
    @Test func q20RemoveRecordsAnItemAnIdentityFilePatternCouldName() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        let item = SecretKey.passphrase(path: "/Users/alec/.ssh/id_shared").account
        try bed.store.setSecret("testbed-passphrase", forKey: item)
        let one = Location(
            nickname: "one", host: "nas", user: "alec", port: 2201, secrets: [item])
        let two = Location(
            nickname: "two", host: "den", user: "alec", port: 2201,
            sshOptions: ["-o", "IdentityFile=%d/.ssh/id_shared"])
        try await bed.harness.manager.mutateConfiguration { $0.locations += [one, two] }

        let first = try await bed.harness.control("remove", ["name": "one"])
        #expect(first["secretsRemoved"] as? [String] == [])
        #expect(
            first["secretsKept"] as? [[String: String]]
                == [["item": item, "reason": "two might use it"]])
        #expect(try await bed.locations.map(\.secrets) == [[]], "Q20: two does not name it")
        #expect(
            try await bed.locations.map(\.secretsInQuestion) == [[item]],
            "Q20: two might use it")

        let last = try await bed.harness.control("remove", ["name": "two"])
        #expect(last["secretsRemoved"] as? [String] == [item], "Q20: it goes with two")
        #expect(try bed.store.accounts().isEmpty)
    }

    /// **Q20** - `remove` records what it keeps on a location it cannot resolve on that
    /// location.
    ///
    /// `far`'s `ProxyJump` names a hop with an empty user name, which the agent cannot
    /// read, so `far` might use any item and `remove` of `one` keeps the password `one`
    /// stored. It is recorded in `far`'s `secretsInQuestion`, so `remove` of `far` deletes
    /// it.
    @Test func q20RemoveRecordsWhatALocationItCannotResolveMightUse() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "one")
        let nas = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        let far = Location(
            nickname: "far", host: "far", user: "alec", port: 2201,
            sshOptions: ["-o", "ProxyJump=@bastion"])
        try await bed.harness.manager.mutateConfiguration { $0.locations.append(far) }

        let first = try await bed.harness.control("remove", ["name": "one"])
        #expect(first["secretsRemoved"] as? [String] == [])
        #expect(
            first["secretsKept"] as? [[String: String]]
                == [["item": nas, "reason": "the ProxyJump of far cannot be read"]])
        #expect(try await bed.locations.map(\.secrets) == [[]])
        #expect(
            try await bed.locations.map(\.secretsInQuestion) == [[nas]],
            "Q20: in question on far")

        let last = try await bed.harness.control("remove", ["name": "far"])
        #expect(last["secretsRemoved"] as? [String] == [nas], "Q20: it goes with far")
        #expect(try bed.store.accounts().isEmpty)
    }
}

// MARK: - Q21: when `remove` takes the helper off the server

extension AgentScenarios.AddFlowScenarios {

    /// **Q21** - `remove` leaves the helper on the server while another location logs in
    /// to the same account, as `ssh -G` resolves it, and takes it off with the last one.
    ///
    /// `ssh -G` resolves `nas` to `nas.example.internal`, and the second location was added
    /// under that name, so the two share one account and one `~/.cache/sshdrive`, where an
    /// earlier connection left the helper. `remove` of `nas` keeps it for `fqdn`, though
    /// the two were typed differently, and its reply says why, for `remove -v` to print;
    /// `remove` of `fqdn`, the last location on that account, removes the binary and its
    /// directory and keeps nothing.
    @Test func q21RemoveKeepsTheHelperWhileAnotherLocationResolvesToTheSameAccount()
        async throws
    {
        let resources = try AgentScenarios.LifecycleScenarios.helperResources()
        defer { try? FileManager.default.removeItem(at: resources) }
        let bed = try await Bed(profile: Self.agentKeyOrPasswordProfile(), agentOnlyKey: true) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        bed.harness.bundle.helperResourcesURL = resources
        AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        defer {
            // The manifest is process-wide; every later scenario must find none.
            bed.harness.bundle.helperResourcesURL = nil
            AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        }
        let directory = "/home/alec/.cache/sshdrive"
        let binary = "sshdrive-helper-0.1.0-linux-x86_64"
        bed.server.putDirectory(directory)
        bed.server.put("\(directory)/\(binary)", mode: 0o755)
        var probe = ServerProbe.Result()
        probe.cacheDirectory = directory
        bed.harness.launcher.succeed(probe: probe)
        try bed.stub.setResolvedHostname("nas.example.internal", forAlias: "nas")
        for (destination, name) in [
            ("alec@nas:2201", "nas"), ("alec@nas.example.internal:2201", "fqdn"),
        ] {
            _ = try await bed.add(
                destination, ScriptedTerminal([.init(match: "password", answer: "")]),
                nickname: name)
        }

        let first = try await bed.harness.control("remove", ["name": "nas"])
        #expect(first["helperRemoved"] as? [String] == [], "Q21: fqdn logs in to the same account")
        let why = "fqdn logs in to alec@nas.example.internal:2201 too"
        #expect(
            first["helperKept"] as? [[String: String]] == [["name": "nas", "reason": why]],
            "Q21: the reply says why")
        #expect(bed.server.exists("\(directory)/\(binary)"))

        let last = try await bed.harness.control("remove", ["name": "fqdn"])
        #expect(last["helperRemoved"] as? [String] == [binary], "Q21: it goes with the last")
        #expect(last["helperKept"] as? [[String: String]] == [])
        #expect(!bed.server.exists(directory), "and its directory with it")
    }
}

// MARK: - Q26: `remove` of a location that is not connected

extension AgentScenarios.AddFlowScenarios {

    /// **Q26** - `remove` of a location that is not connected says its helper stays.
    ///
    /// `idle` was never started, so no connection reaches its server, and the helper an
    /// earlier session may have left in `~/.cache/sshdrive` is neither removed nor looked
    /// for. The reply says so beside the keychain items, for `remove -v` to print, rather
    /// than leaving the server unmentioned. A `remove --all` with nothing left to remove
    /// answers every list, empty.
    @Test func q26RemoveOfALocationThatIsNotConnectedSaysTheHelperStays() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        let idle = Location(nickname: "idle", host: "nas", user: "alec", port: 2201)
        try await bed.harness.manager.mutateConfiguration { $0.locations.append(idle) }

        let reply = try await bed.harness.control("remove", ["name": "idle"])
        #expect(reply["removed"] as? [String] == ["idle"])
        #expect(reply["helperRemoved"] as? [String] == [])
        #expect(
            reply["helperKept"] as? [[String: String]]
                == [["name": "idle", "reason": "not connected, so its server was not checked"]],
            "Q26: nothing reached the server")

        let none = try await bed.harness.control("remove", ["all": "true"])
        #expect(none["removed"] as? [String] == [])
        #expect(none["helperRemoved"] as? [String] == [])
        #expect(none["helperKept"] as? [[String: String]] == [])
    }
}

// MARK: - Q22: a `set` whose change cannot be saved

extension AgentScenarios.AddFlowScenarios {

    /// **Q22** - a `set` that cannot save `config.json` leaves the location as it was, and
    /// settles the items its collect connection stored.
    ///
    /// `docs` is mounted on `nas` and names `nas`'s password. With the file unwritable, as
    /// on a full disk, `set docs host den` runs the collect connection, which stores the
    /// password typed for `den`, and then fails to save. Nothing was torn down before the
    /// save, so `docs` is on `nas` with the same `secrets`, its domain was never removed,
    /// and the runtime it had, with change detection and eviction, is still running.
    /// `den`'s password, which no location names or can use, is deleted, and `set -v`
    /// says so. A `set` that runs no connection fails the same way, a `cache-ttl` that
    /// only changes a value and a `remote-path` whose teardown would remove the domain and
    /// delete the index, and keeps the runtime, the domain and the index too. With the
    /// file writable again the `set` asks for `den`'s password once more and goes through.
    @Test func q22ASetThatCannotBeSavedLeavesTheLocationAsItWas() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        try bed.stub.setPassword("den-password", forHost: "den")
        func password(_ host: String) -> String {
            SecretKey.password(SSHDestination(user: "alec", hostname: host, port: 2201)).account
        }
        let nas = password("nas")
        let den = password("den")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let docs = try #require(try await bed.locations.first)
        let manager = bed.harness.manager
        let runtime = try #require(await manager.startedRuntime(locationID: docs.id))
        bed.harness.replica.resetCalls()

        /// `set docs <key> <value> -v` while `config.json` cannot be written, and what the
        /// agent answered.
        func unsaved(
            _ key: String, _ value: String, _ terminal: ScriptedTerminal = ScriptedTerminal()
        ) async -> String {
            bed.harness.configWritable = false
            defer { bed.harness.configWritable = true }
            do {
                _ = try await bed.harness.control(
                    "set", ["name": "docs", "key": key, "value": value, "verbose": "true"],
                    relay: terminal)
                return "saved"
            } catch {
                return error.localizedDescription
            }
        }

        let typed = ScriptedTerminal([
            .init(match: "alec@den's password: ", answer: "den-password"),
        ])
        let refusal = await unsaved("host", "alec@den:2201", typed)
        #expect(refusal.hasPrefix("Could not save config.json"), "Q22: the save is what failed")
        #expect(typed.prompts.count == 1, "the collect connection ran and authenticated")
        #expect(
            typed.notes.filter { $0.hasPrefix("Keychain item") }
                == ["Keychain items removed: \(den)"],
            "Q22: set -v names what was deleted")
        #expect(try bed.store.accounts() == [nas], "Q22: no location names or can use den's")

        let container = bed.harness.environment.container
        let onDisk = try ConfigStore(url: container.configURL()).load().locations
        #expect(onDisk == [docs], "Q22: config.json is as it was")
        #expect(try await bed.locations == [docs])
        let removedDomain = {
            bed.harness.replica.calls.contains {
                if case .removeDomain = $0 { return true } else { return false }
            }
        }
        #expect(!removedDomain(), "Q22: the domain was never removed")
        #expect(try await bed.harness.replica.domains().map(\.identifier) == [docs.id])
        #expect(
            await manager.startedRuntime(locationID: docs.id) === runtime,
            "Q22: the runtime it had is still running")
        #expect(await manager.detector(locationID: docs.id) != nil)
        #expect(await manager.evictor(locationID: docs.id) != nil)

        // Changes that run no connection.
        #expect(await unsaved("cache-ttl", "1d").hasPrefix("Could not save config.json"))
        #expect(
            await unsaved("remote-path", "/srv/elsewhere").hasPrefix("Could not save config.json"))
        #expect(try await bed.locations == [docs])
        #expect(await manager.startedRuntime(locationID: docs.id) === runtime)
        #expect(await manager.detector(locationID: docs.id) != nil)
        #expect(!removedDomain(), "Q22: remote-path's teardown did not run")
        #expect(
            FileManager.default.fileExists(
                atPath: try container.indexURL(locationID: docs.id).path),
            "Q22: and the index is where it was")

        let again = ScriptedTerminal([
            .init(match: "alec@den's password: ", answer: "den-password"),
        ])
        let moved = try await bed.harness.control(
            "set", ["name": "docs", "key": "host", "value": "alec@den:2201"], relay: again)
        #expect(again.prompts.count == 1, "den's password was deleted, so it is asked for again")
        #expect(moved["secretsRemoved"] as? [String] == [nas])
        #expect(try await bed.locations.map(\.host) == ["den"])
        #expect(try await bed.locations.map(\.secrets) == [[den]])
        #expect(try bed.store.accounts() == [den])
        #expect(try await bed.harness.replica.domains().map(\.identifier) == [docs.id])
    }

    /// **Q22** - a `set helper off` that cannot be saved leaves the helper on the server.
    ///
    /// `helper off` takes the binary off the server over the connection the `set` is about
    /// to drop, so it is teardown, and it waits for the save. With `config.json`
    /// unwritable the binary an earlier connection left stays, and the location keeps
    /// `helper on`; with the file writable again the same `set` removes it.
    @Test func q22AHelperOffThatCannotBeSavedLeavesTheHelper() async throws {
        let resources = try AgentScenarios.LifecycleScenarios.helperResources()
        defer { try? FileManager.default.removeItem(at: resources) }
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        bed.harness.bundle.helperResourcesURL = resources
        AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        defer {
            // The manifest is process-wide; every later scenario must find none.
            bed.harness.bundle.helperResourcesURL = nil
            AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        }
        let directory = "/home/alec/.cache/sshdrive"
        let binary = "sshdrive-helper-0.1.0-linux-x86_64"
        bed.server.putDirectory(directory)
        bed.server.put("\(directory)/\(binary)", mode: 0o755)
        var probe = ServerProbe.Result()
        probe.cacheDirectory = directory
        bed.harness.launcher.succeed(probe: probe)
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let off = ["name": "docs", "key": "helper", "value": "off"]

        bed.harness.configWritable = false
        await #expect(throws: (any Error).self) {
            _ = try await bed.harness.control("set", off)
        }
        bed.harness.configWritable = true
        #expect(bed.server.exists("\(directory)/\(binary)"), "Q22: the helper is still there")
        #expect(try await bed.locations.map(\.helper) == [true])

        _ = try await bed.harness.control("set", off)
        #expect(!bed.server.exists("\(directory)/\(binary)"), "and goes once the change is saved")
        #expect(try await bed.locations.map(\.helper) == [false])
    }
}

// MARK: - Q23, Q24: `set option`

extension AgentScenarios.AddFlowScenarios {

    /// `set docs option add|remove <option>`, with a terminal attached; `verbose` is
    /// `set -v`.
    private static func setOption(
        _ bed: Bed, _ operation: String, _ option: String, _ terminal: ScriptedTerminal,
        verbose: Bool = false
    ) async throws -> [String: Any] {
        var arguments = ["name": "docs", "key": "option", "value": operation, "option": option]
        if verbose { arguments["verbose"] = "true" }
        return try await bed.harness.control("set", arguments, relay: terminal)
    }

    /// **Q23** - a `set option` that changes nothing the login can depend on brings the
    /// location's runtime back with the new list, and asks for nothing.
    ///
    /// `docs` is mounted and idle. A folder is enumerated once ever (gotcha 29), so an
    /// idle mount makes no File Provider call, and nothing here makes one. Every command
    /// line the agent authenticates with sets `ServerAliveInterval` ahead of the
    /// location's own options, so `set docs option add ServerAliveInterval=15` saves the
    /// option without connecting first: no prompt, no collect connection, and the domain
    /// is left alone. The runtime it drops is back before the command returns, built from
    /// the saved location, with change detection and eviction, and it is still there an
    /// hour later. Nothing else would have started it again: the agent's own timers belong
    /// to the runtime the `set` dropped, and only a File Provider call, `mount`,
    /// `status --probe` or an agent restart builds a new one. The same `set` again changes
    /// nothing and says so. `StrictHostKeyChecking=no`, which the agent overrides too, and
    /// `TCPKeepAlive=no`, on the short list of keywords that cannot change the login, are
    /// saved the same way.
    @Test func q23ASetOptionBringsTheRuntimeBack() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let docs = try #require(try await bed.locations.first)
        let manager = bed.harness.manager
        let before = try #require(await manager.startedRuntime(locationID: docs.id))
        bed.harness.replica.resetCalls()
        let masters = bed.masterInvocations.count
        let asked = bed.stub.askpassPrompts.count
        let attempts = bed.harness.launcher.attempts

        let terminal = ScriptedTerminal()
        let reply = try await Self.setOption(bed, "add", "ServerAliveInterval=15", terminal)
        let options = ["-o", "ServerAliveInterval=15"]
        #expect(reply["changed"] as? Bool == true)
        #expect(reply["sshOptions"] as? [String] == options)
        #expect(try await bed.locations.map(\.sshOptions) == [options])
        #expect(terminal.prompts.isEmpty, "Q23: nothing the account depends on moved")
        #expect(bed.stub.askpassPrompts.count == asked)
        #expect(bed.masterInvocations.count == masters, "Q23: no collect connection")
        #expect(
            !bed.harness.replica.calls.contains {
                if case .removeDomain = $0 { return true } else { return false }
            },
            "Q23: the domain was left alone")
        #expect(try await bed.harness.replica.domains().map(\.identifier) == [docs.id])

        let after = try #require(
            await manager.startedRuntime(locationID: docs.id), "Q23: the runtime is back")
        #expect(after !== before, "a new one")
        #expect(await after.location.sshOptions == options, "built from the saved location")
        #expect(bed.harness.launcher.attempts > attempts, "Q23: the connection restarted")
        #expect(await manager.detector(locationID: docs.id) != nil)
        #expect(await manager.evictor(locationID: docs.id) != nil)

        await bed.harness.clock.advanceAndSettle(60 * 60)
        #expect(
            await manager.startedRuntime(locationID: docs.id) === after,
            "Q23: still running an hour later, with no File Provider call")
        #expect(await manager.detector(locationID: docs.id) != nil)

        let again = try await Self.setOption(
            bed, "add", "ServerAliveInterval=15", ScriptedTerminal())
        #expect(again["changed"] as? Bool == false, "Q23: the option was there already")
        #expect(await manager.startedRuntime(locationID: docs.id) === after)

        for option in ["StrictHostKeyChecking=no", "TCPKeepAlive=no"] {
            let quiet = ScriptedTerminal()
            let reply = try await Self.setOption(bed, "add", option, quiet, verbose: true)
            #expect(reply["changed"] as? Bool == true, "\(option)")
            #expect(quiet.prompts.isEmpty, "Q23: \(option) asks for nothing")
            #expect(
                !quiet.notes.contains { $0.contains("checking the connection") },
                "Q23: \(option) is not checked")
        }
        #expect(bed.masterInvocations.count == masters, "Q23: no collect connection for either")
        #expect(
            !bed.harness.replica.calls.contains {
                if case .removeDomain = $0 { return true } else { return false }
            })
        #expect(
            try await bed.locations.map(\.sshOptions)
                == [options + ["-o", "StrictHostKeyChecking=no", "-o", "TCPKeepAlive=no"]])
    }

    /// **Q24** - a `set option` that changes what `ssh -G` resolves is checked with the
    /// collect connection before it is saved, as `set host` is, and settles the old
    /// account's password.
    ///
    /// `docs` is mounted on `nas` and names `nas`'s password. With `HostName=den`,
    /// `ssh -G` of `docs` resolves `den`, so `set docs option add HostName=den` runs the
    /// collect connection, prompts relayed. A wrong password for `den` authenticates
    /// nothing, and nothing changes: the options, the domain, the runtime and the
    /// keychain are as they were. The right one is stored, the option is saved, the
    /// domain is re-created and the runtime comes back on `den`, and `nas`'s password,
    /// which no location names or can use any more, is deleted; the reply says so, which
    /// is what `set -v` prints. Removing the option moves the account back to `nas` and
    /// is checked the same way. So is a keyword no list names, `PreferredAuthentications`,
    /// which decides whether the server lets the location in at all: the collect
    /// connection runs, and `nas`'s stored password answers it without a prompt.
    @Test func q24ASetOptionThatMovesTheAccountChecksItFirst() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        try bed.stub.setPassword("den-password", forHost: "den")
        func password(_ host: String) -> String {
            SecretKey.password(SSHDestination(user: "alec", hostname: host, port: 2201)).account
        }
        let nas = password("nas")
        let den = password("den")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let docs = try #require(try await bed.locations.first)
        let manager = bed.harness.manager
        let before = try #require(await manager.startedRuntime(locationID: docs.id))
        bed.harness.replica.resetCalls()
        let removedDomain = {
            bed.harness.replica.calls.contains {
                if case .removeDomain = $0 { return true } else { return false }
            }
        }

        // Twice, because a failed first pass earns the key-agent pass and that one asks
        // again (Q6).
        let wrong = ScriptedTerminal([
            .init(match: "alec@den's password: ", answer: "not-the-password", uses: 2),
        ])
        var refusal = ""
        do {
            _ = try await Self.setOption(bed, "add", "HostName=den", wrong, verbose: true)
            Issue.record("Q24: a wrong password must not change the location")
        } catch {
            refusal = error.localizedDescription
        }
        #expect(refusal.contains("Permission denied"), "Q24: ssh's own sentence is shown")
        #expect(
            wrong.notes.contains {
                $0.hasPrefix("HostName=den: ssh -G resolves hostname differently with it")
            },
            "Q24: set -v says why it connects")
        #expect(try await bed.locations == [docs], "Q24: nothing was saved")
        #expect(try bed.store.accounts() == [nas], "Q24: nothing was stored")
        #expect(!removedDomain(), "Q24: the domain was left alone")
        #expect(await manager.startedRuntime(locationID: docs.id) === before)

        let typed = ScriptedTerminal([
            .init(match: "alec@den's password: ", answer: "den-password"),
        ])
        let moved = try await Self.setOption(bed, "add", "HostName=den", typed)
        #expect(typed.prompts.count == 1, "Q24: the collect connection asked for den's")
        #expect(moved["changed"] as? Bool == true)
        #expect(moved["secretsRemoved"] as? [String] == [nas], "Q24: no location can use it")
        #expect((moved["secretsKept"] as? [[String: String]])?.isEmpty == true)
        #expect(try bed.store.accounts() == [den])
        let saved = try await bed.locations
        #expect(saved.map(\.sshOptions) == [["-o", "HostName=den"]])
        #expect(saved.map(\.secrets) == [[den]], "Q24: docs names what it uses now")
        #expect(removedDomain(), "Q24: the domain was re-created")
        #expect(try await bed.harness.replica.domains().map(\.identifier) == [docs.id])
        let after = try #require(await manager.startedRuntime(locationID: docs.id))
        #expect(await after.location.sshOptions == ["-o", "HostName=den"])
        #expect(await manager.detector(locationID: docs.id) != nil)

        let back = ScriptedTerminal([
            .init(match: "alec@nas's password: ", answer: "testbed-password"),
        ])
        let returned = try await Self.setOption(bed, "remove", "HostName", back)
        #expect(back.prompts.count == 1, "nas's password was deleted, so it is asked for again")
        #expect(returned["secretsRemoved"] as? [String] == [den])
        #expect(try bed.store.accounts() == [nas])
        #expect(try await bed.locations.map(\.sshOptions) == [[]])
        #expect(try await bed.locations.map(\.secrets) == [[nas]])

        let masters = bed.masterInvocations.count
        let login = ScriptedTerminal()
        let preferred = try await Self.setOption(
            bed, "add", "PreferredAuthentications=password", login, verbose: true)
        #expect(preferred["changed"] as? Bool == true)
        #expect(
            login.notes.contains {
                $0.hasPrefix(
                    "PreferredAuthentications=password: ssh -G resolves "
                        + "preferredauthentications differently with it")
            },
            "Q24: a keyword no list names counts as a change")
        #expect(bed.masterInvocations.count > masters, "Q24: the collect connection ran")
        #expect(login.prompts.isEmpty, "Q24: nas's stored password answered it")
        #expect(
            try await bed.locations.map(\.sshOptions)
                == [["-o", "PreferredAuthentications=password"]])
        #expect(try bed.store.accounts() == [nas])
    }
}

// MARK: - Q25: `ssh://` hops

extension AgentScenarios.AddFlowScenarios {

    /// **Q25** (`SQ-090`, `SQ-063`) - a hop written `ssh://user@host:port` reaches the hop's
    /// command line as the user, port and host it names.
    ///
    /// `ssh -G` prints the last hop of a chain as `[user@]host[:port]` and every earlier hop
    /// as it was written, so `ssh://alec@bastion-a:2301,ssh://bob@bastion-b:2302` comes back
    /// with its first hop still a URI. Read as a plain hop, that one would log in as the
    /// user `ssh://alec`. Each hop asks for its own password, which the askpass keys on the
    /// `-l`, `-p` and host of the asking hop's own argv, so three items are stored only
    /// when both hops were read right.
    @Test func q25AnSSHURIHopIsReadAsSSHReadsIt() async throws {
        let bed = try await Bed(profile: Self.passwordProfile("destination-password")) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        try bed.stub.setPassword("hop-a-password", forHost: "bastion-a")
        try bed.stub.setPassword("hop-b-password", forHost: "bastion-b")
        let jump = "ssh://alec@bastion-a:2301,ssh://bob@bastion-b:2302"
        let terminal = ScriptedTerminal([
            .init(match: "alec@bastion-a's password: ", answer: "hop-a-password"),
            .init(match: "bob@bastion-b's password: ", answer: "hop-b-password"),
            .init(match: "alec@nas's password: ", answer: "destination-password"),
        ])

        _ = try await bed.add("alec@nas:2201", terminal, nickname: "uri-hops", jump: jump)

        #expect(terminal.unscripted.isEmpty, "Q25: every prompt was one we expected")
        #expect(
            Set(terminal.prompts.map(\.prompt)) == [
                OpenSSHPrompts.password(user: "alec", host: "bastion-a"),
                OpenSSHPrompts.password(user: "bob", host: "bastion-b"),
                OpenSSHPrompts.password(user: "alec", host: "nas"),
            ],
            "Q25: each hop asked as the user its URI names")
        #expect(try await bed.locations.map(\.sshOptions) == [["-o", "ProxyJump=\(jump)"]])

        // The hop's own command line ends `-l <user> -p <port> <host>`
        // (`ProxyChainBuilder.hopArguments`).
        let hops = bed.stub.hopInvocations.map { Array($0.suffix(5)) }
        let expected = [
            ["-l", "alec", "-p", "2301", "bastion-a"],
            ["-l", "bob", "-p", "2302", "bastion-b"],
        ]
        #expect(!hops.isEmpty, "Q25: the chain ran")
        #expect(Set(hops) == Set(expected), "Q25: each hop as its URI names it; got \(hops)")

        let stored = [
            SSHDestination(user: "alec", hostname: "bastion-a", port: 2301),
            SSHDestination(user: "bob", hostname: "bastion-b", port: 2302),
            SSHDestination(user: "alec", hostname: "nas", port: 2201),
        ].map { SecretKey.password($0).account }
        #expect(Set(try bed.store.accounts()) == Set(stored), "Q25: one item per hop")

        let show = try await bed.harness.control("show", ["name": "uri-hops"])
        #expect(
            show["jumpChain"] as? [String] == ["alec@bastion-a:2301", "bob@bastion-b:2302"],
            "Q25: show prints the chain the agent built")
    }
}

// MARK: - Q27, Q28: items kept in question

extension AgentScenarios.AddFlowScenarios {

    /// **Q27** - an item a `set` keeps in question is listed apart from `secrets`.
    ///
    /// `far`'s `ProxyJump` names a hop with an empty user name, which the agent cannot
    /// read, so when `set host` moves `one` off `nas`, `far` might use `nas`'s password and
    /// it is kept. `far` never used it, so it goes into `far`'s `secretsInQuestion` and not
    /// its `secrets`: `show` carries the two lists apart, and so do `list --json`, whose
    /// table prints `secrets` alone, and `status --json`.
    @Test func q27AnItemASetKeepsInQuestionIsListedApart() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        try bed.stub.setPassword("den-password", forHost: "den")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "one")
        let nas = SecretKey.password(SSHDestination(user: "alec", hostname: "nas", port: 2201))
        let den = SecretKey.password(SSHDestination(user: "alec", hostname: "den", port: 2201))
        let far = Location(
            nickname: "far", host: "far", user: "alec", port: 2201,
            sshOptions: ["-o", "ProxyJump=@bastion"])
        try await bed.harness.manager.mutateConfiguration { $0.locations.append(far) }

        let typed = ScriptedTerminal([
            .init(match: "alec@den's password: ", answer: "den-password")
        ])
        let moved = try await bed.harness.control(
            "set", ["name": "one", "key": "host", "value": "den"], relay: typed)
        #expect(moved["secretsRemoved"] as? [String] == [])
        #expect(
            moved["secretsKept"] as? [[String: String]]
                == [["item": nas.account, "reason": "the ProxyJump of far cannot be read"]])
        let locations = try await bed.locations
        #expect(locations.map(\.secrets) == [[den.account], []], "Q27: far does not name it")
        #expect(
            locations.map(\.secretsInQuestion) == [[], [nas.account]],
            "Q27: far might use it")

        let show = try await bed.harness.control("show", ["name": "far"])
        #expect(show["secrets"] as? [String] == [])
        #expect(show["secretsInQuestion"] as? [String] == [nas.report])

        let list = try await bed.harness.control("list")
        let rows = list["locations"] as? [[String: Any]] ?? []
        #expect(rows.compactMap { $0["secrets"] as? [String] } == [[den.report], []])
        #expect(
            rows.compactMap { $0["secretsInQuestion"] as? [String] } == [[], [nas.report]])

        let status = try await bed.harness.control("status")
        let sections = status["locations"] as? [[String: Any]] ?? []
        #expect(sections.compactMap { $0["secrets"] as? [String] } == [[den.report], []])
        #expect(
            sections.compactMap { $0["secretsInQuestion"] as? [String] } == [[], [nas.report]],
            "Q27: status --json carries both")
    }

    /// **Q28** - an item a location has in question moves to its `secrets` once its own
    /// collect connection, or its `auth`, uses it.
    ///
    /// `den` logs in to `nas`'s account through a `ProxyJump` the agent cannot read, so
    /// `remove` of `one` keeps `nas`'s password in question on `den`. Taking the
    /// `ProxyJump` out runs `den`'s collect connection, which the stored password answers,
    /// so the item is one `den` uses. `docs`, holding the same item in question, gets there
    /// by `auth`.
    @Test func q28AnItemInQuestionMovesToSecretsWhenTheLocationUsesIt() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "one")
        let nas = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        let den = Location(
            nickname: "den", host: "nas", user: "alec", port: 2201,
            sshOptions: ["-o", "ProxyJump=@bastion"])
        try await bed.harness.manager.mutateConfiguration { $0.locations.append(den) }
        _ = try await bed.harness.control("remove", ["name": "one"])
        #expect(try await bed.locations.map(\.secretsInQuestion) == [[nas]])

        let set = ScriptedTerminal()
        let edited = try await bed.harness.control(
            "set",
            ["name": "den", "key": "option", "value": "remove", "option": "ProxyJump=@bastion"],
            relay: set)
        #expect(edited["changed"] as? Bool == true)
        #expect(set.prompts.isEmpty, "Q28: the stored password answered")
        #expect(edited["secretsRemoved"] as? [String] == [])
        #expect(try await bed.locations.map(\.secrets) == [[nas]], "Q28: den uses it")
        #expect(try await bed.locations.map(\.secretsInQuestion) == [[]])

        let docs = Location(
            nickname: "docs", host: "nas", user: "alec", port: 2201, secretsInQuestion: [nas])
        try await bed.harness.manager.mutateConfiguration { $0.locations.append(docs) }
        let auth = ScriptedTerminal()
        _ = try await bed.harness.control("auth", ["name": "docs"], relay: auth)
        #expect(auth.prompts.isEmpty)
        let after = try await bed.locations
        #expect(after.map(\.secrets) == [[nas], [nas]], "Q28: docs uses it")
        #expect(after.map(\.secretsInQuestion) == [[], []])
        #expect(try bed.store.accounts() == [nas])
    }
}

// MARK: - Q29, Q30: what a `set` does to the domain

extension AgentScenarios.AddFlowScenarios {

    /// `set docs <key> <value> -v`, with a terminal attached.
    private static func setKey(
        _ bed: Bed, _ key: String, _ value: String, _ terminal: ScriptedTerminal,
        force: Bool = false
    ) async throws -> [String: Any] {
        var arguments = ["name": "docs", "key": key, "value": value, "verbose": "true"]
        if force { arguments["force"] = "true" }
        return try await bed.harness.control("set", arguments, relay: terminal)
    }

    /// `docs` mounted on `nas`, with a cached file and an edit the system holds for
    /// upload. The agent has no upload in flight for the edit: the system offers it again
    /// on its own schedule (docs/design/offline.md).
    private static func mountedWithAnEdit() async throws -> (Bed, Location) {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        try bed.stub.setPassword("den-password", forHost: "den")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let docs = try #require(try await bed.locations.first)
        bed.harness.replica.setMaterialized(["notes-item"], locationID: docs.id)
        bed.harness.replica.setPending(["edit-item"], locationID: docs.id)
        bed.harness.replica.resetCalls()
        return (bed, docs)
    }

    /// **Q29** - a `set` that changes only the key keeps the domain, its cached files and
    /// its pending uploads.
    ///
    /// `docs` is mounted on `nas` with a cached file and a pending edit. With
    /// `set docs identity ~/.ssh/id_den`, `ssh -G` resolves the same user, hostname and
    /// port and no other route, so the paths in the domain name the same files: the
    /// collect connection runs, which `nas`'s stored password answers, the domain is not
    /// removed, the cached file and the edit are where they were, and only the connection
    /// restarts. An option that changes how the login goes, `Ciphers`, keeps them the same
    /// way. Removing a domain drops both, as the system does (`FakeReplica`), so a `set`
    /// that re-created it fails here.
    @Test func q29AKeyChangeKeepsTheDomain() async throws {
        let (bed, docs) = try await Self.mountedWithAnEdit()
        defer { bed.tearDown() }
        let manager = bed.harness.manager
        let replica = bed.harness.replica
        let removedDomain = {
            replica.calls.contains {
                if case .removeDomain = $0 { return true } else { return false }
            }
        }
        func cacheAndEdit() async -> [[String]?] {
            [
                await replica.materializedIdentifiers(locationID: docs.id),
                await replica.pendingItems(locationID: docs.id)?.map(\.identifier),
            ]
        }
        let before = try #require(await manager.startedRuntime(locationID: docs.id))
        let masters = bed.masterInvocations.count

        let terminal = ScriptedTerminal()
        let reply = try await Self.setKey(bed, "identity", "~/.ssh/id_den", terminal)
        #expect(reply["changed"] as? Bool == true)
        #expect(bed.masterInvocations.count > masters, "Q29: the collect connection ran")
        #expect(terminal.prompts.isEmpty, "nas's stored password answered it")
        #expect((reply["warnings"] as? [String])?.isEmpty == true, "Q29: nothing to warn of")
        #expect(
            (reply["notes"] as? [String] ?? []).contains {
                $0.hasPrefix("identity leaves the server and the account as they were")
            },
            "Q29: set -v says the domain is kept")
        #expect(
            try await bed.locations.map(\.identityFile)
                == [("~/.ssh/id_den" as NSString).expandingTildeInPath])
        #expect(!removedDomain(), "Q29: the domain was kept")
        #expect(try await replica.domains().map(\.identifier) == [docs.id])
        #expect(
            await cacheAndEdit() == [["notes-item"], ["edit-item"]],
            "Q29: the cached file is cached and the edit is pending")
        let after = try #require(await manager.startedRuntime(locationID: docs.id))
        #expect(after !== before, "Q29: the connection restarted")
        #expect(await manager.detector(locationID: docs.id) != nil)

        let masked = bed.masterInvocations.count
        let option = try await Self.setOption(
            bed, "add", "Ciphers=aes256-gcm@openssh.com", ScriptedTerminal(), verbose: true)
        #expect(option["changed"] as? Bool == true)
        #expect(bed.masterInvocations.count > masked, "Q29: the collect connection ran")
        #expect((option["warnings"] as? [String])?.isEmpty == true)
        #expect(!removedDomain(), "Q29: the domain was kept")
        #expect(await cacheAndEdit() == [["notes-item"], ["edit-item"]])
    }

    /// **Q30** - a `set` that moves the server is refused while uploads are pending, and
    /// with `--force` re-creates the domain and says what it dropped.
    ///
    /// `docs` is mounted on `nas` with a cached file and a pending edit.
    /// `set docs host alec@den:2201` points it at another server, whose paths name other
    /// files, so the domain would be re-created and the edit dropped: the `set` is refused
    /// before the collect connection asks for anything, and the location, its domain, its
    /// connection, its cache and its edit are as they were. An option that moves the
    /// hostname is refused the same way. With `--force` the collect connection asks for
    /// `den`'s password, the domain is re-created, the cached file and the edit are gone,
    /// and the warning the CLI prints with no `-v` says both.
    @Test func q30AServerMoveIsRefusedWhileUploadsArePending() async throws {
        let (bed, docs) = try await Self.mountedWithAnEdit()
        defer { bed.tearDown() }
        let manager = bed.harness.manager
        let replica = bed.harness.replica
        let removedDomain = {
            replica.calls.contains {
                if case .removeDomain = $0 { return true } else { return false }
            }
        }
        func cacheAndEdit() async -> [[String]?] {
            [
                await replica.materializedIdentifiers(locationID: docs.id),
                await replica.pendingItems(locationID: docs.id)?.map(\.identifier),
            ]
        }
        let before = try #require(await manager.startedRuntime(locationID: docs.id))

        let refused = ScriptedTerminal([
            .init(match: "alec@den's password: ", answer: "den-password"),
        ])
        var refusal = ""
        do {
            _ = try await Self.setKey(bed, "host", "alec@den:2201", refused)
            Issue.record("Q30: a pending edit must refuse a move to another server")
        } catch {
            refusal = error.localizedDescription
        }
        #expect(
            refusal
                == "docs has changes that are not uploaded yet; host re-creates the domain, "
                + "which would drop them. Wait, or pass --force.")
        #expect(refused.prompts.isEmpty, "Q30: refused before the collect connection asked")

        var optionRefusal = ""
        do {
            _ = try await Self.setOption(bed, "add", "HostName=den", ScriptedTerminal())
            Issue.record("Q30: an option that moves the hostname is refused too")
        } catch {
            optionRefusal = error.localizedDescription
        }
        #expect(optionRefusal.contains("HostName=den re-creates the domain"))

        #expect(try await bed.locations == [docs], "Q30: nothing was saved")
        #expect(!removedDomain(), "Q30: the domain was left alone")
        #expect(await manager.startedRuntime(locationID: docs.id) === before)
        #expect(await cacheAndEdit() == [["notes-item"], ["edit-item"]])

        let forced = ScriptedTerminal([
            .init(match: "alec@den's password: ", answer: "den-password"),
        ])
        let moved = try await Self.setKey(bed, "host", "alec@den:2201", forced, force: true)
        #expect(forced.prompts.count == 1, "Q30: the collect connection asked for den's")
        #expect(
            moved["warnings"] as? [String] == [
                "host re-creates the File Provider domain, so the local cache is dropped and "
                    + "every file is downloaded again on demand, and 1 change(s) not uploaded "
                    + "yet are lost."
            ],
            "Q30: the CLI prints what was dropped with no -v")
        #expect(try await bed.locations.map(\.host) == ["den"])
        #expect(removedDomain(), "Q30: the domain was re-created")
        #expect(try await replica.domains().map(\.identifier) == [docs.id])
        #expect(await cacheAndEdit() == [[], []], "Q30: the cache and the edit went with it")
        #expect(await manager.startedRuntime(locationID: docs.id) != nil)
    }
}

// MARK: - Q31: an `auth` whose save fails

extension AgentScenarios.AddFlowScenarios {

    /// **Q31** - an `auth` that cannot save `config.json` leaves the location as it was and
    /// settles what it stored.
    ///
    /// `docs` is on `nas`, names no keychain item, and is stopped: its last master found
    /// `nas`'s password missing. `auth docs` asks for it, authenticates, stores it and then
    /// cannot save. `docs` is as it was, its record and its stop included, with no attempt
    /// to connect, and the password, which `docs` cannot record and no other location
    /// names or can use, is deleted; `auth -v` says so. Once `work`, on the same account,
    /// names the item, the same failure keeps it. With the file writable again `auth`
    /// records it on `docs`, which connects.
    @Test func q31AnAuthThatCannotBeSavedLeavesTheLocationAsItWas() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let nas = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        try bed.store.removeSecret(forKey: nas)
        try await bed.harness.manager.mutateConfiguration { $0.locations[0].secrets = [] }
        let docs = try #require(try await bed.locations.first)
        let gate = try #require(await bed.harness.manager.gate(locationID: docs.id))
        bed.harness.launcher.fail(
            classification: .passwordRefused,
            stderr: "Permission denied (publickey,password).", unstoredSecrets: [nas])
        await gate.drop(reason: "the master was killed")
        await bed.harness.settle { await gate.stateSentence().contains("stopped") }
        let attempts = bed.harness.launcher.attempts
        bed.harness.replica.resetCalls()

        /// `auth docs -v` while `config.json` cannot be written: what the agent answered,
        /// and the terminal.
        func unsaved() async -> (String, ScriptedTerminal) {
            let terminal = ScriptedTerminal([
                .init(match: "alec@nas's password: ", answer: "testbed-password"),
            ])
            bed.harness.configWritable = false
            defer { bed.harness.configWritable = true }
            do {
                _ = try await bed.harness.control(
                    "auth", ["name": "docs", "verbose": "true"], relay: terminal)
                return ("saved", terminal)
            } catch {
                return (error.localizedDescription, terminal)
            }
        }

        let (refusal, typed) = await unsaved()
        #expect(refusal.hasPrefix("Could not save config.json"), "Q31: the save is what failed")
        #expect(refusal.hasSuffix("docs was left as it was."))
        #expect(typed.prompts.count == 1, "the connection asked for the password")
        #expect(
            typed.notes.filter { $0.hasPrefix("Keychain item") }
                == ["Keychain items removed: \(nas)"],
            "Q31: auth -v names what was deleted")
        #expect(try bed.store.accounts() == [], "Q31: only docs could use it")
        #expect(try await bed.locations == [docs], "Q31: docs is as it was")
        #expect(await gate.stateSentence().contains("stopped"), "Q31: and still stopped")
        #expect(bed.harness.launcher.attempts == attempts, "Q31: with no attempt to connect")
        #expect(!Self.touchesADomain(bed.harness.replica.calls))

        let work = Location(
            nickname: "work", host: "nas", user: "alec", port: 2201, secrets: [nas])
        try await bed.harness.manager.mutateConfiguration { $0.locations.append(work) }
        let (again, kept) = await unsaved()
        #expect(again.hasPrefix("Could not save config.json"))
        #expect(kept.prompts.count == 1)
        #expect(
            kept.notes.filter { $0.hasPrefix("Keychain item") }
                == ["Keychain item kept: \(nas) (work names it)"],
            "Q31: an item another location names stays")
        #expect(try bed.store.accounts() == [nas])
        #expect(try await bed.locations.map(\.secrets) == [[], [nas]])

        bed.harness.launcher.succeed()
        let terminal = ScriptedTerminal([
            .init(match: "alec@nas's password: ", answer: "testbed-password"),
        ])
        let report = try await bed.harness.control("auth", ["name": "docs"], relay: terminal)
        #expect(report["reconnecting"] as? Bool == true)
        #expect(try await bed.locations.map(\.secrets) == [[nas], [nas]], "Q31: docs records it")
        await bed.harness.settle { await gate.isConnected }
        #expect(await gate.isConnected, "Q31: and connects")
    }
}

// MARK: - Q32, Q33: commands that save before they act

extension AgentScenarios.AddFlowScenarios {

    /// **Q32** - an `unmount` that cannot save `config.json` leaves the location mounted.
    ///
    /// `docs` is mounted with a cached file. With `config.json` unwritable, `unmount docs`
    /// fails before it touches anything: `docs` is still mounted, its domain is there with
    /// the cached file, and the runtime it had is still running. With the file writable
    /// again it goes through: `mounted` is saved false, the domain goes and the runtime is
    /// dropped. `debug fake remove`, which tears a location down the same way, saves first
    /// too.
    @Test func q32AnUnmountThatCannotBeSavedLeavesTheLocationMounted() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let docs = try #require(try await bed.locations.first)
        let manager = bed.harness.manager
        let replica = bed.harness.replica
        replica.setMaterialized(["notes-item"], locationID: docs.id)
        replica.resetCalls()
        let runtime = try #require(await manager.startedRuntime(locationID: docs.id))

        bed.harness.configWritable = false
        await #expect(throws: (any Error).self) {
            _ = try await bed.harness.control("unmount", ["name": "docs"])
        }
        bed.harness.configWritable = true
        #expect(try await bed.locations == [docs], "Q32: docs is still mounted")
        #expect(!Self.touchesADomain(replica.calls), "Q32: its domain was left alone")
        #expect(await replica.materializedIdentifiers(locationID: docs.id) == ["notes-item"])
        #expect(
            await manager.startedRuntime(locationID: docs.id) === runtime,
            "Q32: and its runtime is still running")

        _ = try await bed.harness.control("unmount", ["name": "docs"])
        #expect(try await bed.locations.map(\.mounted) == [false])
        #expect(try await replica.domains().isEmpty, "the domain goes once it is saved")
        #expect(await manager.startedRuntime(locationID: docs.id) == nil)

        _ = try await bed.harness.control("debug.fake.add", ["name": "scratch"])
        let scratch = try #require(
            try await bed.locations.first { $0.displayName == "scratch" })
        replica.resetCalls()
        bed.harness.configWritable = false
        await #expect(throws: (any Error).self) {
            _ = try await bed.harness.control("debug.fake.remove", ["name": "scratch"])
        }
        bed.harness.configWritable = true
        #expect(try await bed.locations.map(\.displayName) == ["docs", "scratch"])
        #expect(!Self.touchesADomain(replica.calls), "Q32: scratch's domain was left alone")
        #expect(try await replica.domains().map(\.identifier) == [scratch.id])
    }

    /// **Q33** - a `remove` that cannot save `config.json` leaves the location, its domain,
    /// its helper and its keychain items as they were.
    ///
    /// `docs` is mounted on `nas`, the only location on its account, so `remove docs`
    /// takes the helper an earlier connection left on the server, the domain and `nas`'s
    /// password with it. With `config.json` unwritable it fails before any of that: the
    /// binary is on the server, the domain, the cached file and the runtime are there and
    /// the password is stored. With the file writable again `remove docs` takes all of
    /// them.
    @Test func q33ARemoveThatCannotBeSavedLeavesTheLocationAsItWas() async throws {
        let resources = try AgentScenarios.LifecycleScenarios.helperResources()
        defer { try? FileManager.default.removeItem(at: resources) }
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        bed.harness.bundle.helperResourcesURL = resources
        AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        defer {
            // The manifest is process-wide; every later scenario must find none.
            bed.harness.bundle.helperResourcesURL = nil
            AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        }
        let directory = "/home/alec/.cache/sshdrive"
        let binary = "sshdrive-helper-0.1.0-linux-x86_64"
        bed.server.putDirectory(directory)
        bed.server.put("\(directory)/\(binary)", mode: 0o755)
        var probe = ServerProbe.Result()
        probe.cacheDirectory = directory
        bed.harness.launcher.succeed(probe: probe)
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let docs = try #require(try await bed.locations.first)
        let nas = SecretKey.password(
            SSHDestination(user: "alec", hostname: "nas", port: 2201)).account
        let manager = bed.harness.manager
        let replica = bed.harness.replica
        replica.setMaterialized(["notes-item"], locationID: docs.id)
        replica.resetCalls()
        let runtime = try #require(await manager.startedRuntime(locationID: docs.id))

        bed.harness.configWritable = false
        await #expect(throws: (any Error).self) {
            _ = try await bed.harness.control("remove", ["name": "docs"])
        }
        bed.harness.configWritable = true
        #expect(try await bed.locations == [docs], "Q33: docs is still a location")
        #expect(bed.server.exists("\(directory)/\(binary)"), "Q33: the helper is still there")
        #expect(!Self.touchesADomain(replica.calls), "Q33: the domain was left alone")
        #expect(await replica.materializedIdentifiers(locationID: docs.id) == ["notes-item"])
        #expect(await manager.startedRuntime(locationID: docs.id) === runtime)
        #expect(try bed.store.accounts() == [nas], "Q33: the password is still stored")

        let removed = try await bed.harness.control("remove", ["name": "docs"])
        #expect(removed["removed"] as? [String] == ["docs"])
        #expect(removed["helperRemoved"] as? [String] == [binary])
        #expect(removed["secretsRemoved"] as? [String] == [nas])
        #expect(try await bed.locations.isEmpty)
        #expect(!bed.server.exists(directory))
        #expect(try await replica.domains().isEmpty)
        #expect(await manager.startedRuntime(locationID: docs.id) == nil)
        #expect(try bed.store.accounts() == [])
    }
}

// MARK: - Q34: `set helper off` and a helper another location runs

extension AgentScenarios.AddFlowScenarios {

    /// **Q34** - `set helper off` takes the helper off the server by `remove`'s rule: it
    /// stays while another location logs in to the same account, as `ssh -G` resolves it,
    /// and goes with the last one.
    ///
    /// `nas` and `fqdn` share one account and one `~/.cache/sshdrive`, as in Q21, where an
    /// earlier connection left the helper. `set nas helper off` keeps the binary and its
    /// directory for `fqdn`, which runs from them, and `set -v` says why in `remove -v`'s
    /// words. Once `nas` is removed, `fqdn` is the last location on that account, and
    /// `set fqdn helper off` removes both and names the file. A location that is not
    /// connected keeps its helper and says so.
    @Test func q34HelperOffKeepsTheHelperWhileAnotherLocationResolvesToTheSameAccount()
        async throws
    {
        let resources = try AgentScenarios.LifecycleScenarios.helperResources()
        defer { try? FileManager.default.removeItem(at: resources) }
        let bed = try await Bed(profile: Self.agentKeyOrPasswordProfile(), agentOnlyKey: true) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        bed.harness.bundle.helperResourcesURL = resources
        AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        defer {
            // The manifest is process-wide; every later scenario must find none.
            bed.harness.bundle.helperResourcesURL = nil
            AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        }
        let directory = "/home/alec/.cache/sshdrive"
        let binary = "sshdrive-helper-0.1.0-linux-x86_64"
        bed.server.putDirectory(directory)
        bed.server.put("\(directory)/\(binary)", mode: 0o755)
        var probe = ServerProbe.Result()
        probe.cacheDirectory = directory
        bed.harness.launcher.succeed(probe: probe)
        try bed.stub.setResolvedHostname("nas.example.internal", forAlias: "nas")
        for (destination, name) in [
            ("alec@nas:2201", "nas"), ("alec@nas.example.internal:2201", "fqdn"),
        ] {
            _ = try await bed.add(
                destination, ScriptedTerminal([.init(match: "password", answer: "")]),
                nickname: name)
        }
        /// `set <name> helper off -v`, and the notes `-v` prints.
        func helperOff(_ name: String) async throws -> [String] {
            let reply = try await bed.harness.control(
                "set", ["name": name, "key": "helper", "value": "off", "verbose": "true"])
            return reply["notes"] as? [String] ?? []
        }

        let why = "fqdn logs in to alec@nas.example.internal:2201 too"
        #expect(
            try await helperOff("nas") == ["Helper kept for nas (\(why))"],
            "Q34: fqdn logs in to the same account")
        #expect(bed.server.exists("\(directory)/\(binary)"), "Q34: the helper is still there")
        #expect(try await bed.locations.map(\.helper) == [false, true])

        _ = try await bed.harness.control("remove", ["name": "nas"])
        #expect(bed.server.exists("\(directory)/\(binary)"))
        #expect(
            try await helperOff("fqdn") == ["Helper files removed: \(binary)"],
            "Q34: it goes with the last")
        #expect(!bed.server.exists(directory), "and its directory with it")

        var idle = Location(nickname: "idle", host: "nas", user: "alec", port: 2201)
        idle.mounted = false
        try await bed.harness.manager.mutateConfiguration { $0.locations.append(idle) }
        #expect(
            try await helperOff("idle") == [
                "Helper removal waits for the next connection of idle "
                    + "(not connected, so its server was not checked)"
            ],
            "Q34: nothing reached the server")
    }
}

// MARK: - Q35: the removal `set helper off` owes

extension AgentScenarios.AddFlowScenarios {

    /// **Q35** - `set helper off` on a location with no connection saves the removal it
    /// owes in `config.json`, and the location's next connection makes it, once.
    ///
    /// `nas` is the only location on its account, and an earlier connection left the
    /// helper in `~/.cache/sshdrive`. Unmounted, it has no connection: `set nas helper off`
    /// leaves the binary where it is, says with `-v` that the removal waits, and saves the
    /// debt, which a fresh read of `config.json` finds as an agent restart would. `mount
    /// nas` brings a connection up, which removes the binary and its directory and clears
    /// the debt. A copy put back afterwards, as another Mac's deployment would, outlives
    /// the runtime's next connection: its own copy of the settings still says the removal
    /// is owed, and `config.json` says it is made.
    @Test func q35TheNextConnectionMakesTheRemovalSetHelperOffOwes() async throws {
        let resources = try AgentScenarios.LifecycleScenarios.helperResources()
        defer { try? FileManager.default.removeItem(at: resources) }
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        bed.harness.bundle.helperResourcesURL = resources
        AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        defer {
            // The manifest is process-wide; every later scenario must find none.
            bed.harness.bundle.helperResourcesURL = nil
            AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        }
        let directory = "/home/alec/.cache/sshdrive"
        let binary = "sshdrive-helper-0.1.0-linux-x86_64"
        func deployed() {
            bed.server.putDirectory(directory)
            bed.server.put("\(directory)/\(binary)", mode: 0o755)
        }
        deployed()
        var probe = ServerProbe.Result()
        probe.cacheDirectory = directory
        bed.harness.launcher.succeed(probe: probe)
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "nas")
        let nas = try #require(try await bed.locations.first)
        _ = try await bed.harness.control("unmount", ["name": "nas"])

        let reply = try await bed.harness.control(
            "set", ["name": "nas", "key": "helper", "value": "off", "verbose": "true"])
        #expect(
            reply["notes"] as? [String] == [
                "Helper removal waits for the next connection of nas "
                    + "(not connected, so its server was not checked)"
            ],
            "Q35: set -v says the removal waits")
        #expect(bed.server.exists("\(directory)/\(binary)"), "Q35: nothing reached the server")
        let configURL = try bed.harness.environment.container.configURL()
        #expect(
            try ConfigStore(url: configURL).load().locations.map(\.helperRemovalOwed) == [true],
            "Q35: the debt is in config.json, where the next agent reads it")

        _ = try await bed.harness.control("mount", ["name": "nas"])
        await bed.harness.settle { !bed.server.exists(directory) }
        #expect(!bed.server.exists(directory), "Q35: the next connection removed the helper")
        await bed.harness.settle {
            (try? await bed.locations.map(\.helperRemovalOwed)) == [false]
        }
        #expect(try await bed.locations.map(\.helperRemovalOwed) == [false], "Q35: and the debt")
        let runtime = try #require(await bed.harness.manager.startedRuntime(locationID: nas.id))
        #expect(await runtime.location.helperRemovalOwed, "the runtime was started owing it")

        deployed()
        let gate = try #require(await bed.harness.manager.gate(locationID: nas.id))
        let generation = await gate.connectionGeneration
        bed.harness.replica.resetCalls()
        await gate.drop(reason: "the master was killed")
        await bed.harness.settle {
            bed.harness.replica.calls.contains(.signalErrorResolved(locationID: nas.id))
        }
        #expect(await gate.connectionGeneration != generation, "a new connection came up")
        await bed.harness.settle(timeoutSeconds: 0.5) { false }
        #expect(
            bed.server.exists("\(directory)/\(binary)"),
            "Q35: the removal is made once, and this connection owes nothing")
    }
}

// MARK: - Q36: a location that never runs the helper does not keep it

extension AgentScenarios.AddFlowScenarios {

    /// **Q36** - A location on the same account that never starts the helper - one with
    /// `helper off`, and one whose `watchMode` stops below tier 2 - keeps neither `remove`
    /// nor `set helper off` from taking the helper off the server.
    ///
    /// `nas` runs the helper. `fqdn` resolves to the same account with `helper off`, and
    /// `sweeper` with `watchMode` `sweep`; neither needs a connection, so both are written
    /// to `config.json` as they stand. `remove nas` takes the binary and its directory.
    /// Put back, as `other` finds it on its first connection, it goes again with `set
    /// other helper off`.
    @Test func q36ALocationThatNeverRunsTheHelperDoesNotKeepIt() async throws {
        let resources = try AgentScenarios.LifecycleScenarios.helperResources()
        defer { try? FileManager.default.removeItem(at: resources) }
        let bed = try await Bed(profile: Self.agentKeyOrPasswordProfile(), agentOnlyKey: true) {
            $0.put("notes.txt")
        }
        defer { bed.tearDown() }
        bed.harness.bundle.helperResourcesURL = resources
        AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        defer {
            // The manifest is process-wide; every later scenario must find none.
            bed.harness.bundle.helperResourcesURL = nil
            AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        }
        let directory = "/home/alec/.cache/sshdrive"
        let binary = "sshdrive-helper-0.1.0-linux-x86_64"
        func putHelper() {
            bed.server.putDirectory(directory)
            bed.server.put("\(directory)/\(binary)", mode: 0o755)
        }
        putHelper()
        var probe = ServerProbe.Result()
        probe.cacheDirectory = directory
        bed.harness.launcher.succeed(probe: probe)
        try bed.stub.setResolvedHostname("nas.example.internal", forAlias: "nas")
        let terminal = { ScriptedTerminal([.init(match: "password", answer: "")]) }
        _ = try await bed.add("alec@nas:2201", terminal(), nickname: "nas")
        let fqdn = Location(
            nickname: "fqdn", host: "nas.example.internal", user: "alec", port: 2201,
            helper: false)
        let sweeper = Location(
            nickname: "sweeper", host: "nas", user: "alec", port: 2201, watchMode: .sweep)
        try await bed.harness.manager.mutateConfiguration { $0.locations += [fqdn, sweeper] }

        let removed = try await bed.harness.control("remove", ["name": "nas"])
        #expect(
            removed["helperRemoved"] as? [String] == [binary],
            "Q36: fqdn has the helper off and sweeper never reaches tier 2")
        #expect(removed["helperKept"] as? [[String: String]] == [])
        #expect(!bed.server.exists(directory), "and its directory with it")

        putHelper()
        _ = try await bed.add("alec@nas:2201", terminal(), nickname: "other")
        let reply = try await bed.harness.control(
            "set", ["name": "other", "key": "helper", "value": "off", "verbose": "true"])
        #expect(
            reply["notes"] as? [String] ?? [] == ["Helper files removed: \(binary)"],
            "Q36: set helper off asks the same question")
        #expect(!bed.server.exists(directory))
        #expect(try await bed.locations.map(\.helperRemovalOwed) == [false, false, false])
    }
}

// MARK: - Q37: `unmount` and the changes not uploaded yet

extension AgentScenarios.AddFlowScenarios {

    /// **Q37** - `unmount` is refused while uploads are pending, and with `--force` removes
    /// the domain and says how many changes it lost.
    ///
    /// `docs` is mounted on `nas` with a cached file and an edit the system holds for
    /// upload. Removing the domain drops both, as the system's remove-all mode does
    /// (`FakeReplica`), so `unmount docs` is refused and leaves the location mounted, with
    /// its domain, its runtime, the cached file and the edit. `unmount docs --force`
    /// removes the domain, and the warning the CLI prints with no `-v` says one change was
    /// lost. With nothing pending, `unmount` warns of nothing.
    @Test func q37AnUnmountIsRefusedWhileUploadsArePending() async throws {
        let (bed, docs) = try await Self.mountedWithAnEdit()
        defer { bed.tearDown() }
        let manager = bed.harness.manager
        let replica = bed.harness.replica
        func cacheAndEdit() async -> [[String]?] {
            [
                await replica.materializedIdentifiers(locationID: docs.id),
                await replica.pendingItems(locationID: docs.id)?.map(\.identifier),
            ]
        }
        let runtime = try #require(await manager.startedRuntime(locationID: docs.id))

        var refusal = ""
        do {
            _ = try await bed.harness.control("unmount", ["name": "docs"])
            Issue.record("Q37: a pending edit must refuse an unmount")
        } catch {
            refusal = error.localizedDescription
        }
        #expect(
            refusal
                == "docs has changes that are not uploaded yet, which unmounting it would "
                + "drop. Wait, or pass --force.")
        #expect(try await bed.locations == [docs], "Q37: docs is still mounted")
        #expect(!Self.touchesADomain(replica.calls), "Q37: its domain was left alone")
        #expect(await manager.startedRuntime(locationID: docs.id) === runtime)
        #expect(await cacheAndEdit() == [["notes-item"], ["edit-item"]])

        let forced = try await bed.harness.control(
            "unmount", ["name": "docs", "force": "true"])
        #expect(
            forced["warnings"] as? [String] == [
                "unmount removes the File Provider domain, and 1 change(s) not uploaded yet "
                    + "are lost."
            ],
            "Q37: the CLI prints what was lost with no -v")
        #expect(try await bed.locations.map(\.mounted) == [false])
        #expect(try await replica.domains().isEmpty, "Q37: the domain went")
        #expect(await cacheAndEdit() == [[], []], "Q37: the cache and the edit with it")
        #expect(await manager.startedRuntime(locationID: docs.id) == nil)

        _ = try await bed.harness.control("mount", ["name": "docs"])
        let quiet = try await bed.harness.control("unmount", ["name": "docs"])
        #expect(
            (quiet["warnings"] as? [String])?.isEmpty == true,
            "Q37: with nothing pending there is nothing to warn of")
    }
}

// MARK: - Q38: a `pins.json` that cannot be written

extension AgentScenarios.AddFlowScenarios {

    /// **Q38** - a `pins.json` that cannot be written is logged once and shown by
    /// `status`, and the next eviction pass or marker change writes it again.
    ///
    /// The file is the copy the reconcile walk takes the pin markers from after a restore
    /// (docs/design/pinning.md), so a write that fails must not go unnoticed. With a
    /// directory where `pins.json` goes, `pin nas Documents` still succeeds, since the
    /// index is the authority; the failure is logged at error level, and `status` carries
    /// the error and the time it started, which an eviction pass that fails again five
    /// minutes later keeps, without a second error line. With the path free, the next
    /// pass writes the file and `status` is clear. Blocked again, `unpin nas Documents`
    /// cannot write it, and the `pin` of `Documents/Reports` once it is free writes the
    /// whole list, which no longer has `Documents`.
    @Test func q38APinsCopyThatCannotBeWrittenIsShownAndWrittenAgain() async throws {
        let capture = LogCapture()
        capture.install()
        defer { capture.uninstall() }
        let harness = try AgentHarness()
        let added = try await harness.control("debug.fake.add", ["name": "nas", "files": "3"])
        let id = try #require(added["id"] as? String)
        let pinsURL = try harness.environment.container.pinsURL(locationID: id)
        // The passes are the scenario's own, not the five-minute timer's.
        let evictor = try #require(await harness.manager.evictor(locationID: id))
        await evictor.stop()
        // A directory where `pins.json` goes, which no write can replace.
        func block() throws {
            try? FileManager.default.removeItem(at: pinsURL)
            try FileManager.default.createDirectory(
                at: pinsURL.appendingPathComponent("in-the-way"),
                withIntermediateDirectories: true)
        }
        func unblock() throws { try FileManager.default.removeItem(at: pinsURL) }
        func pinsCopy() async throws -> [String: Any]? {
            let report = try await harness.control("status", ["name": "nas"])
            let row = try #require((report["locations"] as? [[String: Any]])?.first)
            return row["pinsCopy"] as? [String: Any]
        }
        func written() throws -> [[String]] {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: pinsURL))
            return AgentScenarios.EvictionAndPinScenarios.markerPairs(
                object as? [String: Any] ?? [:])
        }

        try block()
        _ = try await harness.control("pin", ["name": "nas", "path": "Documents"])
        let failed = try #require(try await pinsCopy(), "Q38: status shows the failed write")
        let since = try #require(failed["since"] as? Double)
        #expect((failed["error"] as? String)?.isEmpty == false)

        harness.clock.advance(300)
        _ = await evictor.runPass(reason: "q38")
        #expect(
            try await pinsCopy()?["since"] as? Double == since,
            "Q38: a pass that fails again keeps the time the failure started")
        // On Darwin `Log.*` is `os.Logger`, whose lines never reach a capture.
        #if !canImport(os)
            let errors = capture.messages(category: Log.Category.agent, level: .error)
                .filter { $0.hasPrefix(id) && $0.contains("pins.json cannot be written") }
            #expect(errors.count == 1, "Q38: one error line, not one per pass")
        #endif

        try unblock()
        _ = await evictor.runPass(reason: "q38")
        #expect(try await pinsCopy() == nil, "Q38: the pass wrote it, and status is clear")
        #expect(try written() == [["Documents", "pinned"]])

        try block()
        _ = try await harness.control("unpin", ["name": "nas", "path": "Documents"])
        #expect(try await pinsCopy() != nil, "Q38: the unpin could not write it")
        try unblock()
        _ = try await harness.control("pin", ["name": "nas", "path": "Documents/Reports"])
        #expect(try await pinsCopy() == nil, "Q38: the next marker change wrote it")
        #expect(
            try written() == [["Documents/Reports", "pinned"]],
            "Q38: the whole list, without the marker the failed write had to drop")
    }
}

// MARK: - Q39: what a server move keeps of the index

extension AgentScenarios.AddFlowScenarios {

    /// **Q39** - a `set` that moves the server drops the old server's rows and keeps every
    /// pin marker, waiting for its path.
    ///
    /// `docs` is mounted on `nas` with `projects` pinned, `projects/skip` excluded inside
    /// it, and `gone`, `away` and `made` pinned. Those three are taken off the server, and
    /// `set docs host alec@den:2201` moves the location to another address of the same
    /// files. The listing of the root that `set` makes takes `projects` back with its
    /// identifier and its pin, and the listing of `projects` takes back `projects/skip`
    /// with its exclusion; `notes.txt` gets a new identifier, and the old backup is gone.
    /// `gone`, `away` and `made` wait: hidden, named by `status` under "not shown", out of
    /// the root set, and still in `pins.json`. `gone` comes back with the listing that
    /// finds it on the server again, `unpin docs away` takes `away`, and a folder created
    /// at `made` from the Mac is a new item with no marker.
    @Test func q39AServerMoveKeepsThePinsWaitingForTheirPaths() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { server in
            server.put("notes.txt")
            server.putDirectory("projects")
            server.put("projects/a.txt")
            server.putDirectory("projects/skip")
            for name in ["gone", "away", "made"] { server.putDirectory(name) }
        }
        defer { bed.tearDown() }
        try bed.stub.setPassword("den-password", forHost: "den")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let docs = try #require(try await bed.locations.first)
        let harness = bed.harness
        for path in ["projects", "gone", "away", "made"] {
            _ = try await harness.control("pin", ["name": "docs", "path": path])
        }
        _ = try await harness.control("unpin", ["name": "docs", "path": "projects/skip"])
        let before = try #require(await harness.manager.startedRuntime(locationID: docs.id))
        // Its cycles would see the three go from the server and take their rows first.
        await harness.manager.detector(locationID: docs.id)?.stop()
        var identifiers: [String: String] = [:]
        for path in ["projects", "projects/skip", "notes.txt", "gone", "made"] {
            identifiers[path] = try await before.identifier(forPath: path).identifier
        }
        let backup = try harness.environment.container.indexBackupURL(locationID: docs.id)
        #expect(FileManager.default.createFile(atPath: backup.path, contents: Data("old".utf8)))
        let pinsURL = try harness.environment.container.pinsURL(locationID: docs.id)
        func written() throws -> [[String]] {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: pinsURL))
            return AgentScenarios.EvictionAndPinScenarios.markerPairs(
                object as? [String: Any] ?? [:])
        }
        for name in ["gone", "away", "made"] { bed.server.remove(name) }

        _ = try await Self.setKey(
            bed, "host", "alec@den:2201",
            ScriptedTerminal([.init(match: "alec@den's password: ", answer: "den-password")]))
        let runtime = try #require(await harness.manager.startedRuntime(locationID: docs.id))
        #expect(runtime !== before)
        #expect(
            (try? Data(contentsOf: backup)) != Data("old".utf8),
            "Q39: the backup of the old server's index went")

        // The same files at the new address: the listing of the root took `projects` back.
        let projects = try await runtime.identifier(forPath: "projects")
        #expect(projects.identifier == identifiers["projects"], "Q39: with its identifier")
        #expect(projects.row.hidden == 0 && projects.row.pinState == 1 && projects.row.kept)
        #expect(
            try await runtime.identifier(forPath: "notes.txt").identifier
                != identifiers["notes.txt"],
            "Q39: a row with no marker went with the old server")
        _ = await runtime.listOne(Data("projects".utf8))
        let skip = try await runtime.identifier(forPath: "projects/skip")
        #expect(skip.identifier == identifiers["projects/skip"])
        #expect(skip.row.hidden == 0 && skip.row.pinState == -1 && !skip.row.kept)

        // The paths the new server does not have wait.
        for name in ["gone", "away", "made"] {
            let row = try await runtime.identifier(forPath: name).row
            #expect(
                row.hidden == RowBuilder.hiddenAwaitingPath && row.pinState == 1,
                "Q39: \(name) waits")
        }
        let status = try await harness.control("status", ["name": "docs"])
        let statusRow = try #require((status["locations"] as? [[String: Any]])?.first)
        #expect(
            (statusRow["notShown"] as? [[String: Any]] ?? [])
                .compactMap { $0["path"] as? String }.sorted() == ["away", "gone", "made"],
            "Q39: status names them")
        let roots = try await runtime.currentRootSet().entries.map {
            String(decoding: $0.path, as: UTF8.self)
        }
        #expect(roots.contains("projects") && !roots.contains("gone"))
        #expect(
            try written() == [
                ["away", "pinned"], ["gone", "pinned"], ["made", "pinned"],
                ["projects", "pinned"], ["projects/skip", "excluded"],
            ],
            "Q39: pins.json keeps every marker")

        // `gone` is on the server again, and the next listing of the root takes it back.
        bed.server.putDirectory("gone")
        _ = await runtime.listOne(Data())
        let gone = try await runtime.identifier(forPath: "gone")
        #expect(gone.identifier == identifiers["gone"])
        #expect(gone.row.hidden == 0 && gone.row.pinState == 1)

        // `unpin` takes a waiting marker, row and all.
        _ = try await harness.control("unpin", ["name": "docs", "path": "away"])
        await #expect(throws: (any Error).self) {
            _ = try await runtime.identifier(forPath: "away")
        }

        // A folder created at `made` from the Mac is a new item, with no marker.
        let made = try await runtime.createItem(
            parentIdentifier: IndexWriter.rootIdentifier, filename: "made", isDirectory: true,
            symlinkTarget: nil, contents: nil)
        #expect(made.identifier != identifiers["made"])
        let madeRow = try await runtime.identifier(forPath: "made").row
        #expect(madeRow.hidden == 0 && madeRow.pinState == 0)
        #expect(
            try written() == [
                ["gone", "pinned"], ["projects", "pinned"], ["projects/skip", "excluded"],
            ],
            "Q39: pins.json lost the two markers that went")
    }
}

// MARK: - Q40: what a server move forgets of capabilities.json

extension AgentScenarios.AddFlowScenarios {

    /// **Q40** - a server move forgets what the old server answered.
    ///
    /// `docs` runs on a server that allows ten sessions, which caches a full channel
    /// budget, a probe and the free space in `capabilities.json`, beside the version the
    /// collect connection of `add` read. Unmounted, it is moved with `set docs host
    /// alec@den:2201` to a server that allows two: the file then holds the version the
    /// move's own collect connection read, and nothing else. Mounted again, the first
    /// connection probes the budget and runs on two channels. A full budget kept from the
    /// old server would be taken on trust as soon as the bulk channel opened, which two
    /// sessions allow.
    @Test func q40AServerMoveForgetsWhatTheOldServerAnswered() async throws {
        let clock = VirtualAgentClock()
        let host = FakeRemoteHost(profile: .debian, clock: clock)
        let bed = try await Bed(profile: Self.passwordProfile(), host: host, clock: clock)
        defer { bed.tearDown() }
        try bed.stub.setPassword("den-password", forHost: "den")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs", remotePath: host.root)
        let docs = try #require(try await bed.locations.first)
        let harness = bed.harness
        let cache = harness.capabilityCache
        #expect(
            cache.channelBudget(locationID: docs.id) == .unrestricted,
            "Q40: ten sessions are a full budget")
        #expect(cache.read(locationID: docs.id)["probe"] != nil)
        #expect(cache.read(locationID: docs.id)["freeSpace"] != nil)
        let version = try #require(cache.serverVersion(locationID: docs.id))
        // The old server's own reading, told apart from the one the move makes.
        cache.storeServerVersion("SSH-2.0-OpenSSH_old", locationID: docs.id)

        _ = try await harness.control("unmount", ["name": "docs"])
        host.maxSessions = 2
        _ = try await Self.setKey(
            bed, "host", "alec@den:2201",
            ScriptedTerminal([.init(match: "alec@den's password: ", answer: "den-password")]))
        let left = cache.read(locationID: docs.id).keys.sorted()
        #expect(left == ["serverVersion"], "Q40: nothing the old server answered is left: \(left)")
        #expect(
            cache.serverVersion(locationID: docs.id) == version,
            "Q40: the version is the one the move's collect connection read")

        _ = try await harness.control("mount", ["name": "docs"])
        let runtime = try #require(await harness.manager.startedRuntime(locationID: docs.id))
        let budget = await runtime.statusFacts().channelBudget
        #expect(
            budget.concurrentChannels == 2,
            "Q40: the new server's budget is probed, not believed: \(budget.concurrentChannels)")
        #expect(cache.channelBudget(locationID: docs.id)?.concurrentChannels == 2)
    }
}

// MARK: - Q43: a probe that writes nothing

extension AgentScenarios.AddFlowScenarios {

    /// **Q43** - the server probe of a location that does not run the helper is not asked
    /// to test the helper's directory, which is the one thing the probe writes.
    ///
    /// `docs` is added on a server whose probe the agent runs for real: it runs the helper,
    /// so its probe tests the directory, and this build ships no helper, so nothing is
    /// deployed and no directory is left on the server. `set docs helper off` restarts the
    /// connection with a probe that tests nothing; `helper on` tests again, and
    /// `watch-mode sweep`, which never reaches the helper, does not.
    @Test func q43AProbeWritesNothingForALocationThatDoesNotRunTheHelper() async throws {
        let clock = VirtualAgentClock()
        let host = FakeRemoteHost(profile: .debian, clock: clock)
        let bed = try await Bed(profile: Self.passwordProfile(), host: host, clock: clock)
        defer { bed.tearDown() }
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs", remotePath: host.root)
        #expect(!host.probeChecks.isEmpty && host.probeChecks.allSatisfy { $0 })
        #expect(host.sftp.node(host.cacheDirectory) == nil, "Q43: nothing was deployed")

        for (key, value, checks) in [
            ("helper", "off", false), ("helper", "on", true), ("watch-mode", "sweep", false),
        ] {
            let before = host.probeChecks.count
            _ = try await bed.harness.control("set", ["name": "docs", "key": key, "value": value])
            let probes = Array(host.probeChecks.dropFirst(before))
            #expect(
                !probes.isEmpty && probes.allSatisfy { $0 == checks },
                "Q43: after \(key) \(value) the probe \(checks ? "tests" : "does not test") the directory: \(probes)")
            #expect(host.sftp.node(host.cacheDirectory) == nil, "Q43: after \(key) \(value)")
        }
        #expect(host.unrecognisedScripts.isEmpty)
    }
}

// MARK: - Q42: a server move and the removal `helper off` owes

extension AgentScenarios.AddFlowScenarios {

    /// **Q42** - a server move clears the helper removal the location owes the old server.
    ///
    /// `docs` on `nas` turns its helper off while unmounted, which leaves the binary in
    /// `~/.cache/sshdrive` and saves the removal it owes (Q35). `set docs host
    /// alec@den:2201` moves it: the debt goes in the same save, and `set -v` says the
    /// helper stays on `alec@nas:2201` in the directory the last probe of `nas` named, as
    /// `remove` says of a location that is not connected. Mounted again, the location's
    /// first connection reaches the same disk in this bed, and removes nothing from it.
    @Test func q42AServerMoveLeavesTheHelperTheOldServerIsOwed() async throws {
        let resources = try AgentScenarios.LifecycleScenarios.helperResources()
        defer { try? FileManager.default.removeItem(at: resources) }
        let bed = try await Bed(profile: Self.passwordProfile()) { $0.put("notes.txt") }
        defer { bed.tearDown() }
        bed.harness.bundle.helperResourcesURL = resources
        AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        defer {
            // The manifest is process-wide; every later scenario must find none.
            bed.harness.bundle.helperResourcesURL = nil
            AgentRuntimeBootstrap.install(environment: bed.harness.environment)
        }
        let directory = "/home/alec/.cache/sshdrive"
        let binary = "sshdrive-helper-0.1.0-linux-x86_64"
        bed.server.putDirectory(directory)
        bed.server.put("\(directory)/\(binary)", mode: 0o755)
        var probe = ServerProbe.Result()
        probe.cacheDirectory = directory
        bed.harness.launcher.succeed(probe: probe)
        try bed.stub.setPassword("den-password", forHost: "den")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let docs = try #require(try await bed.locations.first)
        // What the last connection to `nas` probed, as a connection caches it.
        bed.harness.capabilityCache.storeProbe(probe, extensions: [], locationID: docs.id)
        _ = try await bed.harness.control("unmount", ["name": "docs"])
        _ = try await bed.harness.control(
            "set", ["name": "docs", "key": "helper", "value": "off", "verbose": "true"])
        #expect(try await bed.locations.map(\.helperRemovalOwed) == [true])

        let reply = try await Self.setKey(
            bed, "host", "alec@den:2201",
            ScriptedTerminal([.init(match: "alec@den's password: ", answer: "den-password")]))
        let notes = reply["notes"] as? [String] ?? []
        #expect(
            notes.contains(
                "Helper kept for docs on alec@nas:2201 in \(directory) "
                    + "(not connected, so its server was not checked)"),
            "Q42: set -v says where the old server keeps the helper: \(notes)")
        let configURL = try bed.harness.environment.container.configURL()
        #expect(
            try ConfigStore(url: configURL).load().locations.map(\.helperRemovalOwed) == [false],
            "Q42: the debt went with the move, in config.json")
        #expect(bed.server.exists("\(directory)/\(binary)"))

        bed.harness.replica.resetCalls()
        _ = try await bed.harness.control("mount", ["name": "docs"])
        await bed.harness.settle {
            bed.harness.replica.calls.contains(.signalErrorResolved(locationID: docs.id))
        }
        await bed.harness.settle(timeoutSeconds: 0.5) { false }
        #expect(
            bed.server.exists("\(directory)/\(binary)"),
            "Q42: the new server was asked to remove nothing for the old one")
        #expect(try await bed.locations.map(\.helperRemovalOwed) == [false])
    }
}

// MARK: - Q44: what `pins` and `debug policy` say of a marker that waits

extension AgentScenarios.AddFlowScenarios {

    /// **Q44** - `pins` says a marker waits for its path, and `debug policy` changes one.
    ///
    /// `docs` on `nas` pins `projects`, the 4 KB file `big.bin` and `keep`, and excludes
    /// `projects/skip`. All three pinned paths are taken off the server, and `set docs host
    /// alec@den:2201` moves the location. `pins` then reports each of the four markers as
    /// `awaitingPath` with no file and no byte, though `big.bin`'s row still carries the
    /// old server's size, and `status --json` carries the same entries. `debug policy`
    /// writes `lazy` on `keep` and `inherit` on `big.bin`, which takes that row as `unpin`
    /// would, and says of both that they wait. A pin below the waiting `projects` is
    /// refused with a sentence that says its marker waits.
    @Test func q44PinsSaysAMarkerWaitsForItsPath() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { server in
            server.put("notes.txt")
            server.putDirectory("projects")
            server.put("projects/a.txt")
            server.putDirectory("projects/skip")
            server.put("big.bin", contents: Data(repeating: 7, count: 4096))
            server.putDirectory("keep")
        }
        defer { bed.tearDown() }
        try bed.stub.setPassword("den-password", forHost: "den")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let docs = try #require(try await bed.locations.first)
        let harness = bed.harness
        for path in ["projects", "big.bin", "keep"] {
            _ = try await harness.control("pin", ["name": "docs", "path": path])
        }
        _ = try await harness.control("unpin", ["name": "docs", "path": "projects/skip"])
        // Its cycles would see the three go from the server and take their rows first.
        await harness.manager.detector(locationID: docs.id)?.stop()
        for name in ["projects", "big.bin", "keep"] {
            bed.server.removeTree(name, at: 1_700_000_100)
        }

        _ = try await Self.setKey(
            bed, "host", "alec@den:2201",
            ScriptedTerminal([.init(match: "alec@den's password: ", answer: "den-password")]))
        let runtime = try #require(await harness.manager.startedRuntime(locationID: docs.id))
        let big = try await runtime.identifier(forPath: "big.bin").row
        #expect(
            big.hidden == RowBuilder.hiddenAwaitingPath && big.size == 4096,
            "Q44: the waiting row still carries the old server's size")

        func entries(_ list: Any?) -> [String: [String: Any]] {
            var out: [String: [String: Any]] = [:]
            for entry in list as? [[String: Any]] ?? [] {
                out[entry["path"] as? String ?? ""] = entry
            }
            return out
        }
        let pins = entries(try await harness.control("pins", ["name": "docs"])["pins"])
        #expect(pins.keys.sorted() == ["big.bin", "keep", "projects", "projects/skip"])
        for (path, entry) in pins {
            #expect(entry["awaitingPath"] as? Bool == true, "Q44: pins says \(path) waits")
            #expect(
                entry["files"] as? Int == 0 && entry["bytes"] as? Int64 == 0,
                "Q44: and counts nothing for \(path): \(entry)")
        }
        let status = try await harness.control("status", ["name": "docs"])
        let statusRow = try #require((status["locations"] as? [[String: Any]])?.first)
        let statusPins = entries(statusRow["pins"])
        #expect(
            statusPins.keys.sorted() == pins.keys.sorted()
                && statusPins.values.allSatisfy { $0["awaitingPath"] as? Bool == true },
            "Q44: status --json carries the same entries")

        let lazy = try await harness.control(
            "debug.policy", ["name": "docs", "path": "keep", "policy": "lazy"])
        #expect(lazy["awaitingPath"] as? Bool == true, "Q44: debug policy says keep waits")
        let keep = try await runtime.identifier(forPath: "keep").row
        #expect(keep.hidden == RowBuilder.hiddenAwaitingPath && keep.pinState == -1)
        let cleared = try await harness.control(
            "debug.policy", ["name": "docs", "path": "big.bin", "policy": "inherit"])
        #expect(cleared["awaitingPath"] as? Bool == true)
        await #expect(throws: (any Error).self) {
            _ = try await runtime.identifier(forPath: "big.bin")
        }

        var message = ""
        do {
            _ = try await harness.control("pin", ["name": "docs", "path": "projects/a.txt"])
            Issue.record("Q44: a pin below a waiting folder must be refused")
        } catch {
            message = error.localizedDescription
        }
        #expect(
            message == "projects is not on the server; its pin marker is waiting for it.",
            "Q44: \(message)")
    }
}

// MARK: - Q45: a create from the Mac takes a waiting marker once the server has it

extension AgentScenarios.AddFlowScenarios {

    /// **Q45** - a marker that waits for its path goes only with a create or a move the
    /// server has made.
    ///
    /// `docs` on `nas` pins `report.txt`, `draft.txt` and `albums/x.jpg`. The three are
    /// taken off the server, `albums` with them, and `set docs host alec@den:2201` moves
    /// the location, so the three markers wait. A rename of `notes.txt`, gone from the
    /// server, onto `report.txt` fails, and so does a create of `report.txt` on a full
    /// disk: the marker still waits after each, and `pins.json` still has it. The create
    /// made again with room on the disk takes the marker, and the new item has none. A
    /// rename of `todo.txt` onto `draft.txt` takes that marker, and the folder `photos`
    /// renamed to `albums` takes the one waiting at `albums/x.jpg`, where its own `x.jpg`
    /// lands with its identifier.
    @Test func q45ACreateTakesAWaitingMarkerOnlyOnceTheServerHasIt() async throws {
        let bed = try await Bed(profile: Self.passwordProfile()) { server in
            for name in ["notes.txt", "todo.txt", "report.txt", "draft.txt"] { server.put(name) }
            for name in ["albums", "photos"] {
                server.putDirectory(name)
                server.put("\(name)/x.jpg")
            }
        }
        defer { bed.tearDown() }
        try bed.stub.setPassword("den-password", forHost: "den")
        _ = try await bed.add(
            "alec@nas:2201",
            ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
            nickname: "docs")
        let docs = try #require(try await bed.locations.first)
        let harness = bed.harness
        for path in ["report.txt", "draft.txt", "albums/x.jpg"] {
            _ = try await harness.control("pin", ["name": "docs", "path": path])
        }
        // Its cycles would see the three go from the server and take their rows first.
        await harness.manager.detector(locationID: docs.id)?.stop()
        for name in ["report.txt", "draft.txt", "albums"] {
            bed.server.removeTree(name, at: 1_700_000_100)
        }
        let pinsURL = try harness.environment.container.pinsURL(locationID: docs.id)
        func written() throws -> [[String]] {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: pinsURL))
            return AgentScenarios.EvictionAndPinScenarios.markerPairs(
                object as? [String: Any] ?? [:])
        }

        _ = try await Self.setKey(
            bed, "host", "alec@den:2201",
            ScriptedTerminal([.init(match: "alec@den's password: ", answer: "den-password")]))
        // The new connection's cycles would list the root and take `notes.txt` once it
        // has gone.
        await harness.manager.detector(locationID: docs.id)?.stop()
        let runtime = try #require(await harness.manager.startedRuntime(locationID: docs.id))
        func waits(_ path: String) async -> Bool {
            guard let row = try? await runtime.identifier(forPath: path).row else { return false }
            return row.hidden == RowBuilder.hiddenAwaitingPath && row.pinState == 1
        }
        for path in ["report.txt", "draft.txt", "albums/x.jpg"] {
            #expect(await waits(path), "Q45: \(path) waits")
        }

        // A rename the server refuses: `notes.txt` has gone from it.
        let notes = try await runtime.identifier(forPath: "notes.txt").identifier
        bed.server.remove("notes.txt")
        await #expect(throws: (any Error).self) {
            _ = try await runtime.modifyItem(
                identifier: notes, changedFields: [.filename], newParentIdentifier: nil,
                newFilename: "report.txt", newExtendedAttributes: nil, contents: nil)
        }
        #expect(await waits("report.txt"), "Q45: a refused rename leaves the marker waiting")

        // A create the server refuses: the disk is full.
        bed.server.availableBlocks = 0
        await #expect(throws: (any Error).self) {
            _ = try await runtime.createItem(
                parentIdentifier: IndexWriter.rootIdentifier, filename: "report.txt",
                isDirectory: false, symlinkTarget: nil,
                contents: try AgentScenarios.WriteScenarios.handle(
                    harness, name: "q45-full", bytes: Data("draft one\n".utf8)))
        }
        #expect(await waits("report.txt"), "Q45: a refused create leaves the marker waiting")
        #expect(try written().contains(["report.txt", "pinned"]))

        // The same create with room on the disk.
        bed.server.availableBlocks = 100_000
        let report = try await runtime.createItem(
            parentIdentifier: IndexWriter.rootIdentifier, filename: "report.txt",
            isDirectory: false, symlinkTarget: nil,
            contents: try AgentScenarios.WriteScenarios.handle(
                harness, name: "q45-room", bytes: Data("draft one\n".utf8)))
        let reportRow = try await runtime.identifier(forPath: "report.txt").row
        #expect(reportRow.identifier == report.identifier)
        #expect(reportRow.hidden == 0 && reportRow.pinState == 0, "Q45: a new item, no marker")

        // A rename the server makes takes the marker at its destination.
        let todo = try await runtime.identifier(forPath: "todo.txt").identifier
        _ = try await runtime.modifyItem(
            identifier: todo, changedFields: [.filename], newParentIdentifier: nil,
            newFilename: "draft.txt", newExtendedAttributes: nil, contents: nil)
        let draft = try await runtime.identifier(forPath: "draft.txt").row
        #expect(draft.identifier == todo && draft.hidden == 0 && draft.pinState == 0)

        // A folder renamed to `albums` lands its `x.jpg` where a marker waits.
        _ = await runtime.listOne(Data("photos".utf8))
        let photos = try await runtime.identifier(forPath: "photos").identifier
        let inside = try await runtime.identifier(forPath: "photos/x.jpg").identifier
        _ = try await runtime.modifyItem(
            identifier: photos, changedFields: [.filename], newParentIdentifier: nil,
            newFilename: "albums", newExtendedAttributes: nil, contents: nil)
        let landed = try await runtime.identifier(forPath: "albums/x.jpg").row
        #expect(
            landed.identifier == inside && landed.hidden == 0 && landed.pinState == 0,
            "Q45: the moved file took the waiting row's place")
        #expect(try written().isEmpty, "Q45: pins.json lost the three markers that went")
    }
}

// MARK: - The rule of silence

extension AgentScenarios.AddFlowScenarios {

    /// `sshdrive add` prints nothing about its own progress unless `-v` asked for it.
    ///
    /// The narration is written in the agent and relayed to the terminal, so the agent is
    /// the only place that can hold it back; the CLI's `-v` reaches it as the `verbose`
    /// argument. What the flag does **not** touch is anything the user has to read: the
    /// prompts of docs/design/secrets.md, and the notes `AddFlow` makes when an attempt fails and
    /// another is tried, which `q9` asserts arrive with no flag at all.
    @Test func addNarratesOnlyUnderVerbose() async throws {
        let bed = try await Bed(profile: .debian) { server in
            server.put("notes.txt", contents: Data("hello".utf8))
        }
        defer { bed.tearDown() }

        let quiet = ScriptedTerminal()
        _ = try await bed.add("alec@nas:2201", quiet, nickname: "nas")
        for narration in ["resolves to:", "Connecting once to check", "Connecting for real"] {
            #expect(
                !quiet.notes.contains { $0.contains(narration) },
                "a plain `add` says nothing about \"\(narration)\"")
        }

        let loud = ScriptedTerminal()
        _ = try await bed.add("alec@nas:2201", loud, nickname: "nas-again", verbose: true)
        for narration in ["resolves to:", "Connecting once to check", "Connecting for real"] {
            #expect(
                loud.notes.contains { $0.contains(narration) },
                "`add -v` says \"\(narration)\"")
        }
    }
}
