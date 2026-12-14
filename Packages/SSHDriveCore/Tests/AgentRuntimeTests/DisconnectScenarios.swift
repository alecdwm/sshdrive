import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import ProviderCore
import SSHProcess
import Testing

/// Suite F on the domain's side: which stops disconnect a location's File Provider domain,
/// and what reconnects it (docs/design/offline.md, `MQ-091`).
extension AgentScenarios {

    @Suite struct DisconnectScenarios {

        /// `ssh`'s lines for a changed key, as a master at `LogLevel=ERROR` prints them,
        /// every line ending CRLF (`SQ-035`): the banner, and the sentence that names the
        /// entry `ssh-keygen -R` removes.
        static let changedKey = [
            "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @",
            "Offending ED25519 key in /Users/alec/.ssh/known_hosts:3",
            "Host key for nas.local has changed and you have requested strict checking.",
            "Host key verification failed.",
        ].map { $0 + "\r\n" }.joined()

        static let changedKeyReason =
            "the server's host key changed. If the server really has a new key, run: "
            + "ssh-keygen -R nas.local, then sshdrive auth nas"

        /// `ssh`'s lines for a host key `known_hosts` does not hold, under
        /// `StrictHostKeyChecking=yes`.
        static let unknownKey = [
            "No ED25519 host key is known for nas.local and you have requested strict checking.",
            "Host key verification failed.",
        ].map { $0 + "\r\n" }.joined()

        static let unknownKeyReason =
            "the server's host key is not in known_hosts. To check its fingerprint and accept "
            + "it, run: sshdrive auth nas"

        static func passwordReason(_ name: String) -> String {
            "the server refused the password; not retried until `sshdrive auth \(name)`, "
                + "`sshdrive debug breaker \(name) --connect`, a `set` or `sshdrive agent restart`"
        }

        /// The agent starting, as `start()` does it after the login-shell snapshot and the
        /// orphan sweep: a runtime and then the domain, for every mounted location.
        static func start(_ manager: DomainManager) async throws {
            await manager.startLocations(
                ConfigAccess(store: ConfigStore(url: try manager.environment.container.configURL())))
        }

        /// **F19** - a stop only the user can end disconnects the domain, with the
        /// sentence `status` gives for it, and no other stop does.
        ///
        /// While the domain is disconnected the system answers every request for it itself
        /// and Finder draws the sentence across the top of the mount's window (`MQ-091`). A
        /// refused password and a host key the user has to replace or accept are the stops
        /// a retry cannot end; F24 covers a key `known_hosts` does not hold. A refused key
        /// is retried on the slow schedule, and a deadline stop is re-armed by a request
        /// that arrives while the user is present (`MQ-038`), so both leave the domain
        /// connected, as does an outage. A retry that meets the same stop leaves the
        /// disconnect as it is; one that meets another reconnects the domain first, because
        /// Finder keeps drawing the first sentence a domain was disconnected with until it
        /// is reconnected.
        @Test func f19AStopOnlyTheUserCanEndDisconnectsTheDomain() async throws {
            let connected: [(SSHExitClassification, String)] = [
                (.authenticationDeadline, ""),
                (.authenticationFailed, "Permission denied (publickey)."),
                (.transient, "ssh: connect to host nas.local port 22: Connection refused"),
            ]
            for (classification, stderr) in connected {
                let harness = try AgentHarness()
                let location = try await harness.addLocation(nickname: "nas")
                harness.launcher.fail(classification: classification, stderr: stderr)
                try await Self.start(harness.manager)
                await harness.quiesceConnects()
                #expect(harness.launcher.attempts >= 1)
                #expect(
                    harness.replica.connectionCalls(locationID: location.id).isEmpty,
                    "F19: a \(classification.rawValue) stop disconnected the domain")
                #expect(!harness.replica.isDisconnected(locationID: location.id))
                await harness.manager.shutdownAll()
            }

            // A refused password, with the location's name spelled as a shell needs it.
            do {
                let harness = try AgentHarness()
                let location = try await harness.addLocation(nickname: "My NAS")
                harness.launcher.fail(
                    classification: .passwordRefused,
                    stderr: "Permission denied (publickey,password).")
                try await Self.start(harness.manager)
                await harness.settle { harness.replica.isDisconnected(locationID: location.id) }
                #expect(
                    harness.replica.shownReason(locationID: location.id)
                        == Self.passwordReason("'My NAS'"),
                    "F19: the domain shows what the user has to do")
                #expect(harness.replica.connectionCalls(locationID: location.id).count == 1)
                await harness.manager.shutdownAll()
            }

            // A changed host key, then a retry that meets the same key, then one that meets
            // a refused password.
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            harness.launcher.fail(classification: .hostKeyFailed, stderr: Self.changedKey)
            try await Self.start(harness.manager)
            await harness.settle { harness.replica.isDisconnected(locationID: location.id) }
            #expect(harness.replica.shownReason(locationID: location.id) == Self.changedKeyReason)

            // A wake with the user at the Mac, past the minute an early attempt is merged
            // into the attempt before it.
            let gate = try #require(await harness.manager.gate(locationID: location.id))
            harness.presence.setPresent()
            await harness.clock.advanceAndSettle(CircuitBreaker.earlyRetryDebounceSeconds + 1)
            await gate.didWake(trigger: "F19")
            await harness.settle { harness.launcher.attempts >= 2 }
            await harness.quiesceConnects()
            #expect(harness.launcher.attempts == 2, "F19: the wake made its one early attempt")
            #expect(
                harness.replica.connectionCalls(locationID: location.id)
                    == [Self.changedKeyReason],
                "F19: the same stop leaves the disconnect alone")

            // The slow retry, on the clock that is driven here, meets a refused password.
            harness.launcher.fail(
                classification: .passwordRefused, stderr: "Permission denied (password).")
            var steps = 0
            while harness.launcher.attempts < 3, steps < 200 {
                await harness.clock.advanceToNextDeadline()
                steps += 1
            }
            #expect(harness.launcher.attempts == 3, "F19: the slow retry made its attempt")
            await harness.settle {
                harness.replica.shownReason(locationID: location.id) == Self.passwordReason("nas")
            }
            #expect(
                harness.replica.connectionCalls(locationID: location.id)
                    == [Self.changedKeyReason, nil, Self.passwordReason("nas")],
                "F19: a new sentence is a reconnect and a disconnect")
            #expect(harness.replica.shownReason(locationID: location.id) == Self.passwordReason("nas"))
            await harness.manager.shutdownAll()
        }

        /// **F20** - the domain is reconnected when the location connects again or the user
        /// acts, and an agent restart reconnects it either way.
        ///
        /// A connection coming up reconnects it in `ReconnectSequence` order, before the
        /// signal that flushes the writes the system queued while it was disconnected:
        /// `reconnect()` offers those again itself (`MQ-091`). `sshdrive auth` and
        /// `debug breaker --connect` clear the stop and reconnect at once, and an attempt
        /// that meets the same refusal disconnects it again. A new runtime - a `set`, an
        /// agent restart - starts with no stop and reconnects whatever the system still
        /// holds disconnected: the last agent's disconnect, or the extension's from a
        /// moment no agent answered. An agent that exits reconnects every domain it
        /// disconnected, because the system starts no extension for a disconnected domain
        /// that could say the agent is missing.
        @Test func f20TheDomainReconnectsWhenTheLocationCanConnect() async throws {
            // A connection coming up: the changed key was removed from `known_hosts`.
            do {
                let harness = try AgentHarness()
                let location = try await harness.addLocation(nickname: "nas")
                harness.launcher.fail(classification: .hostKeyFailed, stderr: Self.changedKey)
                try await Self.start(harness.manager)
                await harness.settle { harness.replica.isDisconnected(locationID: location.id) }
                harness.replica.resetCalls()

                harness.launcher.succeed()
                harness.presence.setPresent()
                await harness.clock.advanceAndSettle(CircuitBreaker.earlyRetryDebounceSeconds + 1)
                let gate = try #require(await harness.manager.gate(locationID: location.id))
                await gate.didWake(trigger: "F20")
                await harness.settle {
                    harness.replica.signalledContainers.contains { $0.contains("WorkingSet") }
                }
                #expect(!harness.replica.isDisconnected(locationID: location.id))
                let calls = harness.replica.calls
                let reconnectedAt = try #require(
                    calls.firstIndex { if case .reconnect = $0 { return true } else { return false } })
                let resolvedAt = try #require(
                    calls.lastIndex {
                        if case .signalErrorResolved = $0 { return true } else { return false }
                    })
                #expect(reconnectedAt < resolvedAt, "F20: the reconnect comes before the signals")
                #expect(harness.replica.connectionCalls(locationID: location.id) == [nil])
                await harness.manager.shutdownAll()
            }

            // The user acts: once while the server still refuses, once after it is fixed.
            do {
                let harness = try AgentHarness()
                let location = try await harness.addLocation(nickname: "nas")
                harness.launcher.fail(
                    classification: .passwordRefused, stderr: "Permission denied (password).")
                try await Self.start(harness.manager)
                await harness.settle { harness.replica.isDisconnected(locationID: location.id) }

                _ = try await harness.control("debug.breaker", ["name": "nas", "connect": "true"])
                await harness.settle { harness.launcher.attempts >= 2 }
                await harness.quiesceConnects()
                await harness.settle { harness.replica.isDisconnected(locationID: location.id) }
                #expect(
                    harness.replica.shownReason(locationID: location.id)
                        == Self.passwordReason("nas"),
                    "F20: the same refusal disconnects it again")

                harness.launcher.succeed()
                _ = try await harness.control("debug.breaker", ["name": "nas", "connect": "true"])
                await harness.settle { !harness.replica.isDisconnected(locationID: location.id) }
                await harness.quiesceConnects()
                #expect(!harness.replica.isDisconnected(locationID: location.id))
                #expect(harness.replica.connectionCalls(locationID: location.id).last == .some(nil))

                // A new runtime, as `set` makes one, over a domain still disconnected.
                harness.launcher.fail(
                    classification: .passwordRefused, stderr: "Permission denied (password).")
                await harness.manager.gate(locationID: location.id)?.drop(reason: "F20")
                await harness.settle { harness.replica.isDisconnected(locationID: location.id) }
                await harness.manager.dropRuntime(locationID: location.id)
                #expect(harness.replica.isDisconnected(locationID: location.id))
                harness.launcher.succeed()
                _ = try await harness.manager.runtime(for: location)
                await harness.settle { !harness.replica.isDisconnected(locationID: location.id) }
                #expect(
                    !harness.replica.isDisconnected(locationID: location.id),
                    "F20: the new runtime has no stop, so the domain is reconnected")
                await harness.manager.shutdownAll()
            }

            // An agent restart: the old agent reconnects as it exits, and the new one
            // disconnects again when it meets the same refusal.
            do {
                let harness = try AgentHarness()
                let location = try await harness.addLocation(nickname: "nas")
                harness.launcher.fail(
                    classification: .passwordRefused, stderr: "Permission denied (password).")
                try await Self.start(harness.manager)
                await harness.settle { harness.replica.isDisconnected(locationID: location.id) }
                await harness.manager.shutdownAll()
                #expect(
                    !harness.replica.isDisconnected(locationID: location.id),
                    "F20: an agent that exits leaves no disconnect behind")

                let restarted = DomainManager(environment: harness.environment)
                try await Self.start(restarted)
                await harness.settle { harness.replica.isDisconnected(locationID: location.id) }
                #expect(
                    harness.replica.shownReason(locationID: location.id)
                        == Self.passwordReason("nas"))
                await restarted.shutdownAll()
            }

            // An agent that did not exit cleanly, and the extension's own disconnect: the
            // next agent lifts either once it can connect.
            for left in ["the last agent's sentence", "SSH Drive's background agent is not running."] {
                let harness = try AgentHarness()
                let location = try await harness.addLocation(nickname: "nas")
                try await harness.manager.addDomain(for: location)
                harness.replica.stageDisconnect(locationID: location.id, reason: left)
                try await Self.start(harness.manager)
                await harness.quiesceConnects()
                #expect(
                    !harness.replica.isDisconnected(locationID: location.id),
                    "F20: \(left) was left on the domain")
                await harness.manager.shutdownAll()
            }
        }

        /// **F21** - the agent lifts a disconnect it did not make at its next look at the
        /// domains, and leaves its own as it is.
        ///
        /// The extension disconnects its domain when a call to the agent fails, and
        /// nothing tells the agent: the system starts no extension for a disconnected
        /// domain, so no request arrives (`MQ-091`), and a connection that never dropped
        /// runs no reconnect sequence. The agent asks the system for its domains every
        /// minute, which reports the extension's disconnect at once (`MQ-094`), and lifts a
        /// disconnect it did not make while the location's gate has no
        /// stop that disconnects. Its own disconnect stays through every look, and one of
        /// its own that the system no longer holds is made again.
        @Test func f21TheAgentLiftsADisconnectItDidNotMake() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            try await Self.start(harness.manager)
            await harness.installSystemObservers()
            await harness.quiesceConnects()
            let gate = try #require(await harness.manager.gate(locationID: location.id))
            #expect(await gate.isConnected)

            // The extension could not reach the agent for a moment; the agent's connection
            // never dropped.
            harness.replica.stageDisconnect(
                locationID: location.id, reason: ProviderService.agentMissingMessage)
            await harness.clock.advanceAndSettle(DomainManager.domainLookSeconds - 5)
            #expect(harness.replica.isDisconnected(locationID: location.id))
            await harness.clock.advanceAndSettle(10)
            await harness.settle { !harness.replica.isDisconnected(locationID: location.id) }
            #expect(
                !harness.replica.isDisconnected(locationID: location.id),
                "F21: the look left the extension's disconnect in place")
            #expect(harness.replica.connectionCalls(locationID: location.id) == [nil])

            // The agent's own disconnect stays through the looks.
            harness.launcher.fail(
                classification: .passwordRefused, stderr: "Permission denied (password).")
            await gate.drop(reason: "F21")
            await harness.settle { harness.replica.isDisconnected(locationID: location.id) }
            let own = harness.replica.connectionCalls(locationID: location.id)
            await harness.clock.advanceAndSettle(DomainManager.domainLookSeconds * 3)
            #expect(harness.replica.connectionCalls(locationID: location.id) == own)
            #expect(
                harness.replica.shownReason(locationID: location.id) == Self.passwordReason("nas"))

            // Someone else lifted it, and the stop still holds.
            harness.replica.stageReconnect(locationID: location.id)
            await harness.clock.advanceAndSettle(DomainManager.domainLookSeconds + 1)
            await harness.settle { harness.replica.isDisconnected(locationID: location.id) }
            #expect(
                harness.replica.shownReason(locationID: location.id) == Self.passwordReason("nas"),
                "F21: the agent's own disconnect was not made again")
            await harness.manager.shutdownAll()
        }

        /// The message a command failed with, or nil when it did not fail.
        static func failure(
            _ bed: AddFlowScenarios.Bed, _ command: String, _ arguments: [String: String]
        ) async -> String? {
            do {
                _ = try await bed.harness.control(command, arguments, relay: ScriptedTerminal())
                return nil
            } catch {
                return error.localizedDescription
            }
        }

        /// **F23** - a command whose connection meets a stop fails with the stop's own
        /// sentence, as `status` and the disconnect give it, and the location stays
        /// mounted.
        ///
        /// `set docs option add ServerAliveInterval=15` changes nothing the login depends
        /// on, so it saves the option and restarts the connection with no collect
        /// connection, and the root listing on the new connection meets the changed host
        /// key: the command names the stop, not "The server is unreachable.", and the
        /// domain shows the same sentence. A `set` that renames the location meets the
        /// stop under its new name and renames the domain all the same, and `mount` adds
        /// the domain while the stop lasts, as the agent does at its start. A host key
        /// `known_hosts` does not hold is named as `status` names it, and an outage is
        /// still "The server is unreachable.". `auth` waits for the reconnect it starts:
        /// its collect connection authenticates from the keychain, and the master meeting
        /// a refused password fails the command with that stop's sentence.
        @Test func f23ACommandThatMeetsAStopNamesIt() async throws {
            let bed = try await AddFlowScenarios.Bed(
                profile: AddFlowScenarios.passwordProfile()
            ) { $0.put("notes.txt") }
            defer { bed.tearDown() }
            _ = try await bed.add(
                "alec@nas:2201",
                ScriptedTerminal([.init(match: "password", answer: "testbed-password")]),
                nickname: "docs")
            let docs = try #require(try await bed.locations.first)
            let manager = bed.harness.manager
            let replica = bed.harness.replica

            bed.harness.launcher.fail(classification: .hostKeyFailed, stderr: Self.changedKey)
            let changed =
                "the server's host key changed. If the server really has a new key, run: "
                + "ssh-keygen -R nas.local, then sshdrive auth docs"
            var message = await Self.failure(
                bed, "set",
                ["name": "docs", "key": "option", "value": "add", "option": "ServerAliveInterval=15"])
            #expect(message == "docs: \(changed)", "F23: \(message ?? "it did not fail")")
            #expect(try await bed.locations.map(\.sshOptions) == [["-o", "ServerAliveInterval=15"]])
            await bed.harness.settle { replica.isDisconnected(locationID: docs.id) }
            #expect(replica.shownReason(locationID: docs.id) == changed)

            // Renamed while the stop lasts.
            message = await Self.failure(
                bed, "set", ["name": "docs", "key": "nickname", "value": "files"])
            #expect(
                message == "files: " + changed.replacingOccurrences(of: "auth docs", with: "auth files"),
                "F23: \(message ?? "it did not fail")")
            #expect(
                try await replica.domains().map(\.displayName) == ["files"],
                "F23: the domain is renamed though the root did not list")

            // Unmounted and mounted again.
            _ = try await bed.harness.control("unmount", ["name": "files"])
            #expect(try await replica.domains().isEmpty)
            message = await Self.failure(bed, "mount", ["name": "files"])
            #expect(message?.hasPrefix("files: the server's host key changed.") == true)
            #expect(
                try await replica.domains().map(\.identifier) == [docs.id],
                "F23: mount added the domain")

            // An outage, and a key `known_hosts` does not hold.
            bed.harness.launcher.fail(
                classification: .transient,
                stderr: "ssh: connect to host nas port 2201: Connection refused\r\n")
            message = await Self.failure(
                bed, "set", ["name": "files", "key": "cache-ttl", "value": "1d"])
            #expect(message == "The server is unreachable.", "F23: an outage is not a stop")
            bed.harness.launcher.fail(
                classification: .hostKeyFailed, stderr: "Host key verification failed.\r\n")
            message = await Self.failure(
                bed, "set",
                ["name": "files", "key": "option", "value": "remove", "option": "ServerAliveInterval=15"])
            #expect(
                message == "files: the server's host key is not in known_hosts. To check its "
                    + "fingerprint and accept it, run: sshdrive auth files",
                "F23: \(message ?? "it did not fail")")

            // `auth`: the collect connection authenticates, the reconnect is refused.
            bed.harness.launcher.fail(
                classification: .passwordRefused, stderr: "Permission denied (password).\r\n")
            let attempts = bed.harness.launcher.attempts
            message = await Self.failure(bed, "auth", ["name": "files"])
            #expect(bed.harness.launcher.attempts > attempts, "F23: auth reconnected")
            #expect(
                message == "files: " + Self.passwordReason("files"),
                "F23: \(message ?? "it did not fail")")
            await bed.harness.settle {
                replica.shownReason(locationID: docs.id) == Self.passwordReason("files")
            }
            #expect(replica.shownReason(locationID: docs.id) == Self.passwordReason("files"))

            bed.harness.launcher.succeed()
            #expect(await Self.failure(bed, "auth", ["name": "files"]) == nil)
            let gate = try #require(await manager.gate(locationID: docs.id))
            #expect(await gate.isConnected, "F23: auth returned connected")
            await bed.harness.settle { !replica.isDisconnected(locationID: docs.id) }
            #expect(!replica.isDisconnected(locationID: docs.id))
        }

        /// **F24** - a host key `known_hosts` does not hold disconnects the domain as a
        /// changed one does, and the slow retry reconnects it once the key is accepted.
        ///
        /// The masters run `StrictHostKeyChecking=yes`, so nothing the agent does on its own
        /// gets past the key, and the domain shows what `status` says: the command that
        /// asks the fingerprint question. The slow retry carries on behind the disconnect,
        /// each attempt a fresh `ssh` against `known_hosts`, and an attempt that meets the
        /// same stop leaves the disconnect as it is. A key accepted outside SSH Drive - the
        /// user answering the question in a terminal's `ssh` - tells the agent nothing, so
        /// the next slow retry is what connects, and the reconnect sequence reconnects the
        /// domain (docs/design/offline.md).
        @Test func f24AnUnknownHostKeyDisconnectsUntilTheKeyIsAccepted() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            harness.launcher.fail(classification: .hostKeyFailed, stderr: Self.unknownKey)
            try await Self.start(harness.manager)
            await harness.settle { harness.replica.isDisconnected(locationID: location.id) }
            #expect(
                harness.replica.shownReason(locationID: location.id) == Self.unknownKeyReason,
                "F24: the domain shows the command that accepts the key")

            // A slow retry that meets the same key.
            var steps = 0
            while harness.launcher.attempts < 2, steps < 200 {
                await harness.clock.advanceToNextDeadline()
                steps += 1
            }
            #expect(harness.launcher.attempts == 2, "F24: the slow retry carried on")
            await harness.quiesceConnects()
            #expect(
                harness.replica.connectionCalls(locationID: location.id)
                    == [Self.unknownKeyReason],
                "F24: the same stop leaves the disconnect alone")

            // The key is accepted in a terminal, and the next slow retry connects.
            harness.launcher.succeed()
            steps = 0
            while harness.launcher.attempts < 3, steps < 200 {
                await harness.clock.advanceToNextDeadline()
                steps += 1
            }
            #expect(harness.launcher.attempts == 3, "F24: the slow retry made its attempt")
            await harness.settle { !harness.replica.isDisconnected(locationID: location.id) }
            #expect(
                !harness.replica.isDisconnected(locationID: location.id),
                "F24: the connection reconnected the domain")
            #expect(
                harness.replica.connectionCalls(locationID: location.id)
                    == [Self.unknownKeyReason, nil])
            await harness.manager.shutdownAll()
        }
    }
}
