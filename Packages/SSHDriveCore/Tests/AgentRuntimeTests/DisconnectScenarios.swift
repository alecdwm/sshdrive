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
        /// refused password and a changed host key are the stops a retry cannot end. A
        /// refused key and a host key `known_hosts` does not hold are retried on the slow
        /// schedule, and a deadline stop is re-armed by a request that arrives while the
        /// user is present (`MQ-038`), so all three leave the domain connected, as does an
        /// outage. A retry that meets the same stop leaves the disconnect as it is; one
        /// that meets another reconnects the domain first, because Finder keeps drawing
        /// the first sentence a domain was disconnected with until it is reconnected.
        @Test func f19AStopOnlyTheUserCanEndDisconnectsTheDomain() async throws {
            let connected: [(SSHExitClassification, String)] = [
                (.authenticationDeadline, ""),
                (.authenticationFailed, "Permission denied (publickey)."),
                (.hostKeyFailed, "Host key verification failed."),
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
    }
}
