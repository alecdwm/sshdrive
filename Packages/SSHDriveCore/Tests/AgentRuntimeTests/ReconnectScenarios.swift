import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import SFTP
import SSHProcess
import Testing
import XPCProtocols

/// The offline and reconnection scenarios on the agent's side: the breaker, the
/// reconnect sequence, the ladder's climb-back and the will-sleep drop
/// (`docs/design/testing.md`).
extension AgentScenarios {

    @Suite struct ReconnectScenarios {

        /// The reconnect re-opens what the connection took with it, in
        /// `ReconnectSequence` order: after `applyConnection`, before the signals.
        ///
        /// Signalling before the helper's stream is reopened would leave the stream to the
        /// next poll cycle, up to ten minutes away, and, on a location a runtime failure had
        /// dropped, never.
        @Test func reconnectRunsTheSequenceInOrder() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            let runtime = try await harness.manager.runtime(for: location)
            let connected = await runtime.isConnected()
            #expect(connected)
            #expect(harness.launcher.attempts == 1)

            harness.replica.resetCalls()
            let gate = try #require(await harness.manager.gate(locationID: location.id))
            await gate.drop(reason: "the master was killed")
            // The sequence's *last* step is the working-set signal, so waiting for that is
        // waiting for the whole of it.
        await harness.settle {
            harness.replica.signalledContainers.contains { $0.contains("WorkingSet") }
        }

            // The two signals, in `ReconnectSequence`'s order and only after a connection.
            let steps = ReconnectSequence.steps
            #expect(steps.firstIndex(of: .applyConnection)! < steps.firstIndex(of: .reopenHelperStream)!)
            #expect(steps.firstIndex(of: .reopenHelperStream)! < steps.firstIndex(of: .signalErrorResolved)!)
            #expect(steps.firstIndex(of: .signalErrorResolved)! < steps.firstIndex(of: .signalWorkingSet)!)

            let calls = harness.replica.calls
            let resolvedAt = try #require(
                calls.firstIndex { if case .signalErrorResolved = $0 { return true } else { return false } })
            let workingSetAt = try #require(
                calls.firstIndex {
                    if case let .signalEnumerator(_, container) = $0 {
                        return container.contains("WorkingSet")
                    }
                    return false
                })
            #expect(resolvedAt < workingSetAt, "the flush cue comes before the working set")
            // The connection really was re-made rather than the old one being reused.
            #expect(harness.launcher.attempts == 2)
            #expect(harness.launcher.connections[0].shutdownCount == 1)
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// An outage is not a tier verdict.
        ///
        /// A tier-2 failure that says nothing about the server holds the tier for a bounded,
        /// doubling backoff and no longer. The permanent list (docs/design/change-detection.md) -
        /// no shell, no exec
        /// channel, an unsupported arch, `noexec`, a hash mismatch after a redeploy - is about
        /// the server, and only those cost the location the tier for the session.
        @Test func aTransientHelperFailureIsHeldNotVerdicted() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", watchMode: .auto)
            let runtime = try await harness.manager.runtime(for: location)
            // The ladder runs on the agent's clock that counts sleep, which `status` counts
            // the hold down against and the harness drives.
            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: Self.helperCapable, environment: harness.environment)
            #expect(await detector.currentTier() == .helper)

            // The connection this location has is one with no exec channel, so the deployment
            // meets a transport failure - the shape of a channel that died under it.
            _ = await detector.runCycle()
            #expect(await detector.currentTier() == .sweep, "dropped one tier")

            var status = await detector.status()
            let remaining = try #require(status["retryingHigherTierInSeconds"] as? Double)
            #expect(
                remaining <= ChangeDetectionLadder.firstRetrySeconds,
                "held for 2 s, not for the session")
            let downgrades = try #require(status["downgrades"] as? [[String: Any]])
            #expect(downgrades.last?["permanence"] as? String == "transient")

            // The cycle after the hold expires climbs back, unprompted.
            harness.clock.advance(3)
            _ = await detector.runCycle()
            status = await detector.status()
            #expect(status["downgrades"] as? [[String: Any]] != nil)
            #expect(
                downgrades.allSatisfy { $0["permanence"] as? String == "transient" },
                "it never becomes the session-long downgrade reserved (docs/design/change-detection.md) for the server's own refusals")
            await detector.stop()
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// Repeated down/up cycles converge: every round ends at tier 2, and the ladder's
        /// backoff does not compound across rounds.
        ///
        /// Four outages in a row with link between them. `noteConnected` is what clears the
        /// hold outright - the stream died with the link, the link is back, so the backoff
        /// starts again from the bottom rather than at four doublings.
        @Test func repeatedOutagesConverge() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", watchMode: .auto)
            let runtime = try await harness.manager.runtime(for: location)
            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: Self.helperCapable, environment: harness.environment)

            for round in 1...4 {
                _ = await detector.runCycle()
                #expect(await detector.currentTier() == .sweep, "round \(round): the failure held it")
                await detector.connectionWentAway(reason: "the link went")
                harness.clock.advance(30)
                await detector.connectionCameUp()
                // The reconnect climbs the tier back at once; the deployment then fails again
                // on the new connection, which is the hold this round is measured by.
                await harness.settle {
                    await detector.status()["retryingHigherTierInSeconds"] != nil
                }
                // The link came back, so the ladder's backoff starts again from the bottom.
                // Without that reset, four rounds would compound to 16 s and then to the cap,
                // and a location that had seen a few outages would take a minute to come back
                // each time.
                let status = await detector.status()
                let remaining = try #require(status["retryingHigherTierInSeconds"] as? Double)
                #expect(
                    remaining <= ChangeDetectionLadder.firstRetrySeconds,
                    "round \(round)'s hold is the 2 s one, not a compounded one")
                #expect(remaining <= ChangeDetectionLadder.retryCapSeconds)
                harness.clock.advance(30)
            }
            await detector.stop()
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// Sleep drops every master, wake brings them back.
        ///
        /// At the will-sleep message the agent does not wait to find out whether the
        /// connection survived: it runs `-O exit` on every master, because a connection that
        /// slept through a network change is dead more often than not. No reconnect is
        /// scheduled from the drop - that would defeat the point - and the masters come back at
        /// `kIOMessageSystemHasPoweredOn`.
        @Test func sleepDropsAndWakeRestoresEveryMaster() async throws {
            let harness = try AgentHarness()
            let first = try await harness.addLocation(nickname: "nas")
            let second = try await harness.addLocation(nickname: "backups", host: "other")
            await harness.installSystemObservers()
            _ = try await harness.manager.runtime(for: first)
            _ = try await harness.manager.runtime(for: second)
            #expect(harness.launcher.attempts == 2)
            // The two timers a mounted location carries would otherwise make a transport
            // call of their own mid-scenario, and a call that meets a dropped gate
            // connects - which is right, and is not what this scenario is about
            // (docs/design/change-detection.md, docs/design/root-set.md).
            for location in [first, second] {
                await harness.manager.detector(locationID: location.id)?.stop()
                await harness.manager.evictor(locationID: location.id)?.stop()
            }
            await harness.quiesceConnects()
            let beforeSleep = harness.launcher.connections
            let attemptsBeforeSleep = harness.launcher.attempts

            await harness.power.sleepNow()
            await harness.settle {
                harness.launcher.connections.allSatisfy { $0.shutdownCount == 1 }
            }
            #expect(
                beforeSleep.allSatisfy { $0.shutdownCount == 1 },
                "both masters dropped by -O exit")
            #expect(
                harness.launcher.attempts == attemptsBeforeSleep, "the drop does not connect")
            let firstGate = try #require(await harness.manager.gate(locationID: first.id))
            #expect(
                (await firstGate.report())["retryScheduled"] as? Bool == false,
                "no reconnect is scheduled by the will-sleep drop - that would defeat it")
            let connectedAfterSleep = await firstGate.isConnected
            #expect(!connectedAfterSleep)

            await harness.power.wake()
            // An attempt *started* is not a master back up: the gate records the connection
            // when the attempt returns, which is what `status` and every later call read.
            // Both gates, not the first one: the wake reaches them one after the other, and
            // "one new master per location" is a count of what has happened, so waiting on
            // one of the two reads it while the other is still spawning.
            let secondGate = try #require(await harness.manager.gate(locationID: second.id))
            await harness.settle {
                let first = await firstGate.isConnected
                let second = await secondGate.isConnected
                return first && second
            }
            #expect(
                harness.launcher.attempts == attemptsBeforeSleep + 2,
                "one new master per location after wake")
            let connectedAfterWake = await firstGate.isConnected
            #expect(connectedAfterWake)
            await harness.manager.dropRuntime(locationID: first.id)
            await harness.manager.dropRuntime(locationID: second.id)
        }

        /// The authentication deadline re-arms once per trigger.
        ///
        /// docs/design/secrets.md: a location stopped by the 60 s deadline is re-armed
        /// **for one attempt** when a human is demonstrably present, and each of the two
        /// triggers - the screen unlock and a File Provider request with the presence test
        /// passing - fires exactly once per stop. A request on its own is not evidence of a
        /// human: Spotlight, Quick Look and the working-set enumerator issue them on an
        /// unattended Mac all day.
        @Test func theDeadlineRearmsOncePerTrigger() async throws {
            let harness = try AgentHarness()
            harness.launcher.fail(classification: .authenticationDeadline, stderr: "deadline")
            let location = try await harness.addLocation(nickname: "nas")
            await harness.installSystemObservers()
            _ = try? await harness.manager.runtime(for: location)
            await harness.settle()
            let gate = try #require(await harness.manager.gate(locationID: location.id))
            let stopped = await gate.report()
            #expect(stopped["stopped"] as? Bool == true, "the deadline stops reconnection")
            let attemptsWhenStopped = harness.launcher.attempts

            #expect(stopped["rearmArmed"] as? Bool == true, "a deadline stop arms both triggers")

            // Nobody at the keyboard: the request trigger reads the presence test and refuses.
            harness.presence.set(idleSeconds: 3600, screenLocked: true)
            await gate.fileProviderRequestArrived()
            await harness.settle()
            #expect(harness.launcher.attempts == attemptsWhenStopped)
            #expect((await gate.report())["presenceEvaluations"] as? Int == 1)

            // And a second request inside the minute does not even read it:
            // docs/design/secrets.md's "evaluated at most once a minute so the test itself
            // costs nothing".
            await gate.fileProviderRequestArrived()
            await harness.settle()
            #expect((await gate.report())["presenceEvaluations"] as? Int == 1)
            #expect(harness.launcher.attempts == attemptsWhenStopped)

            // A minute later, with a human there, the request re-arms exactly one attempt.
            harness.clock.advance(61)
            harness.presence.setPresent()
            await gate.fileProviderRequestArrived()
            await harness.settle { harness.launcher.attempts == attemptsWhenStopped + 1 }
            #expect(
                harness.launcher.attempts == attemptsWhenStopped + 1,
                "one attempt, re-armed by a request with the user present")

            // That attempt hit the deadline too, so the stop is fresh and both triggers are
            // armed again - which is why the unlock still works.
            await harness.settle {
                await (gate.report()["rearmRequestUsed"] as? Bool) == false
            }
            let afterRequest = await gate.report()
            #expect(afterRequest["rearmArmed"] as? Bool == true)
            #expect(afterRequest["rearmRequestUsed"] as? Bool == false)
            await harness.screenLock.unlock()
            await harness.settle { harness.launcher.attempts == attemptsWhenStopped + 2 }
            #expect(
                harness.launcher.attempts == attemptsWhenStopped + 2,
                "the screen unlock is the other trigger, and needs no presence test")
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// A call waits for the attempt in flight.
        ///
        /// The circuit breaker's gating rule (docs/design/offline.md, "Failing fast: the
        /// gating rules"), and the number it turns on: two reads three seconds apart
        /// during a 20 s connect both wait for the **one** attempt, and the wait is
        /// bounded by *that attempt's own remaining deadline* - the 60 s authentication
        /// deadline of docs/design/secrets.md measured from the spawn of `ssh`, which
        /// already contains the 15 s `ConnectTimeout` - never by 60 s from now and never
        /// by the two added together.
        ///
        /// Failing the second call fast instead was considered and rejected: the first
        /// enumeration after login or wake arrives during the connect, the system never
        /// retries an enumeration on its own (a folder is enumerated once, ever), and it
        /// holds one for the full 60 s and takes the answer (measured on macOS 26.4,
        /// 2026-09-04), so Finder would show the folder as unavailable until the user
        /// clicked again. A spinner for the length of one connect is the better of the two.
        ///
        /// Everything here is on `VirtualAgentClock`: the 20 s connect and the three
        /// seconds between the reads are model time and cost the suite nothing.
        @Test func twoCallsWaitForTheOneAttemptInFlight() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            _ = try await harness.manager.runtime(for: location)
            await harness.manager.detector(locationID: location.id)?.stop()
            await harness.manager.evictor(locationID: location.id)?.stop()
            await harness.quiesceConnects()
            let gate = try #require(await harness.manager.gate(locationID: location.id))

            // A server that accepts the TCP connection and then takes its time: 20 s of
            // connect, the world of `ConnectTimeout=15` in docs/design/offline.md's
            // gating rules with nothing else in it.
            await gate.setFault(
                unreachable: nil, hangMilliseconds: nil, connectHangMilliseconds: 20_000)
            await gate.drop(reason: "the master was killed", reconnect: false)
            let attemptsBefore = harness.launcher.attempts
            // The transport every call goes through, held directly: two calls on one
            // `LocationRuntime` would serialise on the actor and never meet the gate
            // together, which is not what docs/design/offline.md is about.
            let transport = ReconnectingTransport(gate: gate, locationID: location.id)

            let gateAttemptsBefore = await gate.attempts
            let connectStarts = harness.clock.uptime()
            async let firstRead = transport.readdir(.root)
            // The gate counts the attempt when it starts it; the launcher counts it when
            // the 20 s of connect are over, which is exactly the window under test. The
            // clock must not move until the attempt's own 20 s sleep is parked, and the
            // agent parks other timers on it - the index's upkeep, the connection's
            // recheck - so the wait is for the one sleeper due at exactly 20 s.
            await harness.settle {
                await gate.attempts == gateAttemptsBefore + 1
                    && harness.clock.sleeperCount(until: connectStarts + 20) == 1
            }
            #expect(await gate.attempts == gateAttemptsBefore + 1, "the first call connects")
            #expect(
                harness.launcher.attempts == attemptsBefore,
                "and it is still in the connect while the second call arrives")

            // Three seconds in, a second call arrives. It waits on the same attempt.
            harness.clock.advance(3)
            async let secondRead = transport.lstat(.root)
            await harness.settle { await gate.waitedCalls == 1 }

            // The attempt finishes. Both calls run.
            harness.clock.advance(17)
            let entries = try await firstRead
            let attributes = try await secondRead
            #expect(entries.isEmpty, "an empty root is still an answer, and both calls got one")
            #expect(attributes.type == .directory, "the second call ran on the same connection")

            #expect(
                harness.launcher.attempts == attemptsBefore + 1,
                "one attempt, not one per call")
            #expect(await gate.attempts == gateAttemptsBefore + 1)
            #expect(await gate.waitedCalls == 1, "and the second call waited for it")
            let bound = try #require(await gate.lastWaitBoundSeconds)
            #expect(
                abs(bound - (CircuitBreaker.authenticationDeadlineSeconds - 3)) < 0.001,
                "bounded by what is left of the attempt's own deadline - 57 s, not 60")
            #expect(
                bound < CircuitBreaker.authenticationDeadlineSeconds,
                "a fresh 60 s from now would be the deadline plus the time already spent")
            let connected = await gate.isConnected
            #expect(connected)
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// The network path gate fails fast, and a returning path connects at once.
        ///
        /// The no-path gating rule of docs/design/offline.md: `NWPathMonitor` says there is
        /// no path at all, so the call is `.serverUnreachable` immediately and **no `ssh`
        /// is spawned**. Waiting out a connect timeout instead is what freezes Finder, and
        /// it is the one case where the answer is free.
        ///
        /// The circuit breaker rule's other half is here too: "a path change ... resets
        /// the breaker". A location that was backing off when the Wi-Fi went does not owe
        /// that backoff to the network that just came back - waiting it out would mean a
        /// mount that reconnects up to a minute after the user can see they are online
        /// again. The backoff is a reconnect schedule, not a punishment.
        ///
        /// How a dropped master is killed and its socket swept is tested in
        /// `MasterScenarios`; what this asserts is that the launcher was never asked
        /// while the path was down.
        @Test func noNetworkPathFailsFastAndSpawnsNothing() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            await harness.installSystemObservers()
            let runtime = try await harness.manager.runtime(for: location)
            await harness.manager.detector(locationID: location.id)?.stop()
            await harness.manager.evictor(locationID: location.id)?.stop()
            // The index's upkeep loop parks a sleep of its own on the driven clock once
            // its first pass has run, at a moment the test does not choose, and the
            // sleepers are counted below.
            await runtime.stopIndexUpkeep()
            await harness.quiesceConnects()
            let gate = try #require(await harness.manager.gate(locationID: location.id))

            // A failed attempt first, so the breaker is genuinely backing off when the path
            // goes: that is the state the returning path has to clear.
            harness.launcher.fail(classification: .transient, stderr: "no route to host")
            await gate.drop(reason: "the link went")
            await harness.settle { await (gate.report()["state"] as? String)?.hasPrefix("backing off") == true }
            #expect(await gate.report()["retryScheduled"] as? Bool == true)
            // The dropped connection's recheck is cancelled by a task the drop does not wait
            // for, and the sleepers are counted below.
            await harness.settle {
                await harness.manager.recheckIsScheduled(locationID: location.id) == false
            }

            await harness.network.setAvailable(false)
            await harness.settle()
            let attemptsWhileDown = harness.launcher.attempts
            #expect(await gate.report()["hasNetworkPath"] as? Bool == false)

            let transport = ReconnectingTransport(gate: gate, locationID: location.id)
            let failFastBefore = await gate.failFastCalls
            let sleepersWhileDown = harness.clock.sleeperCount
            await #expect(throws: SFTPError.noConnection) { try await transport.readdir(.root) }
            #expect(
                await gate.failFastCalls == failFastBefore + 1,
                "the no-path gate answered it, without touching the network")
            #expect(
                harness.launcher.attempts == attemptsWhileDown,
                "no `ssh` is spawned at all while there is no path")
            #expect(
                harness.clock.sleeperCount == sleepersWhileDown,
                "and nothing new is waiting out a connect timeout")

            // Not even the reconnect schedule: an attempt on an interface that is down is
            // a spawn that can only fail.
            harness.clock.advance(300)
            await harness.settle()
            #expect(
                harness.launcher.attempts == attemptsWhileDown,
                "five minutes of backoff expiries produce nothing while the path is gone")

            // The path comes back. The breaker connects at once - it does not sit out the
            // backoff it owed the failure before the outage.
            harness.launcher.succeed()
            await harness.network.setAvailable(true)
            await harness.settle { await gate.isConnected }
            #expect(
                harness.launcher.attempts == attemptsWhileDown + 1,
                "one attempt, the moment the path returned")
            let connected = await gate.isConnected
            #expect(connected)

            // Bite-proof: the gate is the whole of the no-path rule. The same breaker,
            // in the same state, with the path flag left alone hands out a connect -
            // which is a spawned `ssh` on an interface that is down, and a call held for
            // its timeout.
            var breaker = CircuitBreaker(jitter: { $0 })
            breaker.setNetworkPath(false)
            #expect(breaker.admit(now: 0) == .failFast(.noNetworkPath))
            var unguarded = CircuitBreaker(jitter: { $0 })
            #expect(unguarded.admit(now: 0) == .connect, "without the no-path rule it would dial")
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// While the breaker is backing off there is exactly one retry asleep until the
        /// backoff ends, whatever drops arrive meanwhile. A second call failing on the
        /// stale connection after a failed reconnect and a will-sleep drop both find no
        /// connection up; neither may take the retry away, or the location sits at "backing
        /// off for 0 s" with nothing left to try again (docs/design/offline.md).
        @Test func aDropWithNoConnectionKeepsTheScheduledRetry() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            let runtime = try await harness.manager.runtime(for: location)
            await harness.manager.detector(locationID: location.id)?.stop()
            await harness.manager.evictor(locationID: location.id)?.stop()
            // As in `noNetworkPathFailsFastAndSpawnsNothing`: the upkeep loop's sleep
            // would land among the sleepers counted.
            await runtime.stopIndexUpkeep()
            await harness.quiesceConnects()
            let gate = try #require(await harness.manager.gate(locationID: location.id))

            harness.launcher.fail(classification: .transient, stderr: "no route to host")
            await gate.drop(reason: "the link went")
            await harness.settle { await (gate.report()["state"] as? String)?.hasPrefix("backing off") == true }
            #expect(await gate.report()["retryScheduled"] as? Bool == true)
            // As in `noNetworkPathFailsFastAndSpawnsNothing`: the dropped connection's
            // recheck goes once the drop's task has run.
            await harness.settle {
                await harness.manager.recheckIsScheduled(locationID: location.id) == false
            }
            let sleepers = harness.clock.sleeperCount

            await gate.noteCallFailed(.connectionLost, generation: 1)
            #expect(
                await gate.report()["retryScheduled"] as? Bool == true,
                "a stale call's failure cancelled the retry")
            await gate.willSleep()
            #expect(
                await gate.report()["retryScheduled"] as? Bool == true,
                "the will-sleep drop cancelled the retry")
            await harness.settle()
            #expect(harness.clock.sleeperCount == sleepers, "one retry, not one per drop")

            // No wake message: the retry alone brings the connection back.
            harness.launcher.succeed()
            harness.clock.advance(CircuitBreaker.firstBackoffSeconds * 1.2 + 0.1)
            await harness.settle { await gate.isConnected }
            #expect(await gate.isConnected, "the scheduled retry did not reconnect")
            #expect(await gate.report()["retryScheduled"] as? Bool == false)
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// A gate released while its attempt is still connecting: the runtime was dropped
        /// by `set` or `remove`, or the agent is shutting down. The master that attempt
        /// brings up belongs to nobody, and is shut down rather than left running.
        @Test func anAttemptThatOutlivesItsGateShutsItsMasterDown() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            let held = HeldLauncher()
            var environment = harness.environment
            environment.launcher = held
            var gate: ConnectionGate? = ConnectionGate(
                location: location, askpassPath: nil, askpass: nil, uploadTag: "abcd1234",
                environment: environment)
            await gate?.setPresenceSource {
                PresenceReading(secondsSinceLastInputEvent: 1, screenLocked: false)
            }
            await gate?.connectInBackground(trigger: "a test")
            await harness.settle { held.isWaiting }
            await gate?.shutdown()
            gate = nil
            let connection = FakeLiveConnection(
                transport: FakeTransport(root: "/srv/fake"), budget: .unrestricted,
                probe: ServerProbe.Result(), uploadTag: "abcd1234")
            held.release(connection)
            await harness.settle { connection.shutdownCount > 0 }
            #expect(connection.shutdownCount == 1, "the orphaned master was left running")
        }

        /// A launcher whose one connect waits until the test hands it a connection.
        final class HeldLauncher: TransportLauncher, @unchecked Sendable {
            private let lock = NSLock()
            private var waiting: CheckedContinuation<any LiveConnection, Never>?

            var isWaiting: Bool { lock.withLock { waiting != nil } }

            func release(_ connection: any LiveConnection) {
                let continuation = lock.withLock { () -> CheckedContinuation<any LiveConnection, Never>? in
                    defer { waiting = nil }
                    return waiting
                }
                continuation?.resume(returning: connection)
            }

            func connect(
                location: Location, askpassPath: String?, askpass: (any AskpassTokenProviding)?,
                uploadTag: String, reprobeChannels: Bool, capabilityCache: CapabilityCache
            ) async throws -> any LiveConnection {
                await withCheckedContinuation { continuation in
                    lock.withLock { waiting = continuation }
                }
            }
        }

        /// A call's failure counts against the connection it ran on and no other. A call
        /// that started on a connection since dropped and replaced, and fails late, neither
        /// drops the new connection nor counts as one of its missed deadlines.
        @Test func aLateFailureFromAReplacedConnectionLeavesItsSuccessorAlone() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            _ = try await harness.manager.runtime(for: location)
            await harness.manager.detector(locationID: location.id)?.stop()
            await harness.manager.evictor(locationID: location.id)?.stop()
            await harness.quiesceConnects()
            let gate = try #require(await harness.manager.gate(locationID: location.id))
            let first = try #require(await gate.connectionGeneration)

            await gate.drop(reason: "the master was killed")
            await harness.settle { await gate.connectionGeneration.map { $0 != first } ?? false }
            // The successor's reconnect sequence makes calls of its own, and a success on
            // it resets its run of missed deadlines. It finishes before the misses below are
            // counted, or one of its calls can land between them.
            await harness.quiesceConnects()
            let second = try #require(await gate.connectionGeneration)
            #expect(second != first)
            let attempts = harness.launcher.attempts

            await gate.noteCallFailed(.connectionLost, generation: first)
            #expect(await gate.connectionGeneration == second, "a late loss dropped the successor")
            await gate.noteCallFailed(.deadlineExceeded, generation: first)
            await gate.noteCallFailed(.deadlineExceeded, generation: second)
            await gate.noteCallFailed(.deadlineExceeded, generation: first)
            #expect(
                await gate.connectionGeneration == second,
                "the old connection's misses counted against the new one")
            await harness.settle()
            #expect(harness.launcher.attempts == attempts)

            // The connection's own second miss in a row is what drops it.
            await gate.noteCallFailed(.deadlineExceeded, generation: second)
            #expect(await gate.connectionGeneration != second)
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// A path that goes away and comes back while the first change is still dropping
        /// masters leaves every location with a path.
        ///
        /// The two changes overlap whenever an `-O exit` is slow: the "down" pass is
        /// suspended in one location's drop, and the "up" pass runs through every location
        /// in the meantime. If the "down" pass then carried on, every location after the
        /// one it stopped at would be marked as having no path - with the Mac's path
        /// satisfied, no further change coming, and no timer, because a location with no
        /// path fails every call fast and schedules nothing.
        @Test func anOverlappingPathChangeLeavesNoLocationWithoutAPath() async throws {
            let harness = try AgentHarness()
            var gates: [(location: Location, gate: ConnectionGate)] = []
            for name in ["attic", "films", "workshop", "dencfg"] {
                let location = try await harness.addLocation(nickname: name)
                _ = try await harness.manager.runtime(for: location)
                gates.append(
                    (location, try #require(await harness.manager.gate(locationID: location.id))))
            }
            await harness.quiesceConnects()
            #expect(harness.launcher.connections.count == 4)

            // The first master the "down" pass drops takes as long as the scenario says.
            let hold = AsyncHold()
            for connection in harness.launcher.connections { connection.shutdownHold = hold }

            let manager = harness.manager
            let down = Task { await manager.networkPathChanged(available: false) }
            await harness.settle { hold.waiters == 1 }
            #expect(hold.waiters == 1, "the down pass never reached a drop")

            await manager.networkPathChanged(available: true)
            hold.release()
            await down.value
            await harness.quiesceConnects()

            for (location, gate) in gates {
                let report = await gate.report()
                #expect(
                    report["hasNetworkPath"] as? Bool == true,
                    "\(location.nickname) was left with no network path")
                #expect(
                    report["connected"] as? Bool == true,
                    "\(location.nickname) did not reconnect")
            }
            for (location, _) in gates { await harness.manager.dropRuntime(locationID: location.id) }
        }

        /// The attended window lasts its five minutes whatever the wall clock does. A
        /// key-agent location whose agent was not ready waits behind the locked
        /// screen for the user, and a command typed for it opens the window in which
        /// a call may connect it anyway (a user logged in over `ssh`). The wall clock
        /// stepping an hour back once the window has closed does not open it again,
        /// and stepping two hours forward while it is open does not close it
        /// (docs/design/secrets.md).
        @Test func theAttendedWindowIsNotMovedByTheWallClock() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", agentDependent: true)
            _ = try await harness.manager.runtime(for: location)
            await harness.manager.detector(locationID: location.id)?.stop()
            await harness.manager.evictor(locationID: location.id)?.stop()
            await harness.quiesceConnects()
            let gate = try #require(await harness.manager.gate(locationID: location.id))

            // The key agent is not ready and nobody is at the Mac.
            harness.presence.set(idleSeconds: 3600, screenLocked: true)
            harness.launcher.fail(
                classification: .keyAgentNotReady, stderr: "Permission denied (publickey).")
            let before = harness.launcher.attempts
            await gate.drop(reason: "the link went")
            await harness.settle { harness.launcher.attempts == before + 1 }
            await harness.settle {
                await gate.report()["lastClassification"] as? String == "keyAgentNotReady"
            }
            #expect(await gate.report()["lastClassification"] as? String == "keyAgentNotReady")
            // Past the first backoff, so only the screen holds the location back: the
            // retry it schedules finds the screen locked and makes no attempt.
            harness.clock.advance(CircuitBreaker.firstBackoffSeconds * 1.2 + 0.1)
            await harness.settle()
            let waiting = harness.launcher.attempts
            _ = try? await gate.acquire()
            #expect(harness.launcher.attempts == waiting, "a call waits for the user")

            // The window closes after its five minutes, and an hour back on the wall clock
            // does not open it again.
            await gate.noteUserAtTerminal()
            harness.clock.advance(ConnectionGate.attendedSeconds + 1)
            harness.clock.jumpWallClock(by: -3600)
            _ = try? await gate.acquire()
            await harness.settle()
            #expect(
                harness.launcher.attempts == waiting,
                "a step of the wall clock back reopened the attended window")

            // Two hours forward while it is open does not close it: the call connects.
            await gate.noteUserAtTerminal()
            harness.clock.jumpWallClock(by: 7200)
            harness.launcher.succeed()
            _ = try await gate.acquire()
            #expect(harness.launcher.attempts == waiting + 1, "one attempt, in the window")
            #expect(await gate.isConnected)
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// A server that can run the helper as far as the probe can tell: `auto` tries the
        /// tiers from the top, and the deployment is what refutes it.
        static let helperCapable = ChangeDetectionLadder.ServerCapabilities(
            hasExecChannel: true, hasFind: true, takesCmin: true, takesPrintf: true,
            helperAvailable: true, helperEnabledForLocation: true)
    }
}
