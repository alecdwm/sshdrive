import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Logging
import SSHProcess
import SFTP
import ServerModel
import Testing

/// The connection side of the resilience suite: the gate, the breaker, the probes and the
/// reconnect sequence, driven through a fault on a `FakeRemoteHost` in virtual time
/// (docs/design/offline.md, docs/design/ssh.md, docs/design/secrets.md).
///
/// Each scenario asserts what the connection side owns - connected, the breaker not
/// stopped, the channel budget and the server probe in `capabilities.json` equal to the
/// server's, one live connection, bounded effort - rather than the whole of
/// `converged()`, whose tier and helper checks belong to change detection.
extension AgentScenarios {

    @Suite struct ConnectionResilienceScenarios {

        /// A harness that waits a little longer for the agent to go quiet before it moves
        /// the clock. These scenarios measure deadlines - the channel probe's 10 s
        /// handshake, the server probe's 25 s - and a step taken while a connect is still
        /// running on a loaded machine spends virtual time the connect never waited for.
        static func makeHarness() throws -> ResilienceHarness {
            let harness = try ResilienceHarness()
            harness.quietWindows = 4
            harness.quietWindowNanoseconds = 3_000_000
            return harness
        }

        /// The harness for a scenario that counts sweeps or bounds a wait around a helper's
        /// start. It looks for longer before it steps the clock, because on a busy machine
        /// the steps taken while the start is still working use up the cycle's 10 s wait for
        /// it, and the cycle then rightly sweeps once without the helper and once after.
        static func makePatientHarness() throws -> ResilienceHarness {
            let harness = try ResilienceHarness()
            harness.quietWindows = 6
            harness.quietWindowNanoseconds = 8_000_000
            return harness
        }

        // MARK: Reading the outcome

        static func isConnected(_ harness: ResilienceHarness) async -> Bool {
            await harness.gateReport()["connected"] as? Bool == true
        }

        /// The convergence checks the connection side answers for: the connection,
        /// resolved signal, capabilities and effort checks, and the live-connection
        /// count of the sessions check.
        static func connectionViolations(
            _ harness: ResilienceHarness, effort: ResilienceHarness.Effort = .init()
        ) async -> [String] {
            await harness.converged(effort: effort).filter {
                $0.hasPrefix("connection:") || $0.hasPrefix("resolved signal:") || $0.hasPrefix("capabilities:")
                    || $0.hasPrefix("effort:") || $0.hasPrefix("sessions: the server holds")
            }
        }

        static func attempts(_ harness: ResilienceHarness, since index: Int) -> [FakeRemoteHost.Attempt] {
            Array(harness.host.attempts.dropFirst(index))
        }

        /// The probe a reconnect after a fault is held to: the server's own answer.
        static func expectShellProbe(_ harness: ResilienceHarness, _ what: String) async {
            let cached = harness.capabilityCache.probe(locationID: harness.location.id)?.probe
            #expect(cached?.hasShellAccess == true, "\(what): capabilities.json says \(cached?.failure ?? "nothing")")
            #expect(cached?.unanswered == false, "\(what): capabilities.json holds an answer")
            let runtime = try? await harness.currentRuntime()
            let applied = await runtime?.probeForSweep()
            #expect(applied?.hasShellAccess == true, "\(what): the runtime decides on \(applied?.failure ?? "nothing")")
        }

        // MARK: A master that dies with nothing asking

        /// A master dies on an idle location. Nothing calls the transport - no
        /// detector, no eviction pass, no Finder - so no request can be what finds the
        /// dead master. The gate's own watch does, within `masterWatchSeconds`, and the
        /// drop reconnects.
        @Test func anIdleLocationReplacesAMasterThatDied() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let id = harness.location.id
                await harness.manager.detector(locationID: id)?.stop()
                await harness.manager.evictor(locationID: id)?.stop()
                try await harness.run(for: 5)
                let before = harness.host.attempts.count
                let killedAt = harness.clock.now()
                harness.host.severConnections()
                let back = try await harness.run(
                    until: {
                        await Self.isConnected(harness) && harness.host.liveMasters.count == 1
                            && harness.host.attempts.count > before
                    },
                    within: 60)
                #expect(back, "the dead master was noticed and replaced without a request")
                let replacedAt = try #require(harness.host.attempts.last).at
                #expect(
                    replacedAt - killedAt <= ConnectionGate.masterWatchSeconds + 1,
                    "the watch found it within one period")
                #expect(Self.attempts(harness, since: before).count == 1, "one attempt, not a loop")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: Sleep and wake

        /// A sleep with the will-sleep message, and a wake onto a network that is not
        /// there yet: the path is reported down for ten seconds and the first two lookups
        /// after it fail. The path coming up connects at once, and the failures after it
        /// are the ordinary short backoff.
        @Test func aWakeOntoAPathThatComesUpLaterConnects() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                try await harness.sleepMac()
                // The Wi-Fi goes with the sleep, before the clock passes: the wake message
                // and the look at the clocks meet it.
                try await harness.setNetworkPath(false)
                harness.host.failNameResolution(times: 2)
                let before = harness.host.attempts.count
                harness.passTimeAsleep(1800)
                try await harness.wakeMac()
                try await harness.run(for: 10)
                #expect(
                    Self.attempts(harness, since: before).isEmpty,
                    "nothing is attempted while there is no path")
                try await harness.setNetworkPath(true)
                let upAt = harness.clock.now()
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 60)
                #expect(back)
                let made = Self.attempts(harness, since: before)
                #expect(made.map(\.succeeded) == [false, false, true])
                #expect(
                    (made.last?.at ?? .infinity) - upAt < 15,
                    "two failed lookups cost the short backoff")
                try await harness.run(for: 180)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A sleep with the will-sleep message and a wake onto a dead link, with the
        /// path never reported down: the wake's attempt and the next ones fail on a link
        /// that is not there for ten seconds, and the backoff brings the location back
        /// once it is.
        @Test func aWakeOntoADeadLinkConnectsOnTheBackoff() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                try await harness.sleepMac()
                harness.host.setLink(.unreachable)
                harness.host.failNameResolution(times: 2)
                harness.passTimeAsleep(1800)
                harness.host.after(10) { harness.host.setLink(.up) }
                try await harness.wakeMac()
                let wokeAt = harness.clock.now()
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 60)
                #expect(back)
                let connectedAt = harness.host.attempts.last(where: \.succeeded)?.at ?? .infinity
                #expect(connectedAt - wokeAt < 30, "the backoff, not a poll, brought it back")
                try await harness.run(for: 180)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// Between the will-sleep message and the wake nothing connects. The helper's
        /// stream ends with the dropped master, and a stream ending on a gate that holds no
        /// connection is not a reason to call the transport: the gate dropped it on purpose
        /// and decides for itself when to reconnect.
        @Test func nothingConnectsBetweenWillSleepAndWake() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let before = harness.host.attempts.count
                try await harness.sleepMac()
                try await harness.run(for: 5)
                #expect(
                    Self.attempts(harness, since: before).isEmpty,
                    "connected after the will-sleep drop: \(Self.attempts(harness, since: before).map(\.outcome))")
                #expect(harness.host.liveMasters.isEmpty)
                try await harness.wakeMac()
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 30)
                #expect(back)
                #expect(Self.attempts(harness, since: before).map(\.succeeded) == [true])
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A sleep with no will-sleep message. The connection is still held on wake,
        /// half-open: the master process is alive and nothing on the far end answers. The
        /// wake message checks it with one round trip, shuts it down when nothing comes
        /// back within `wakeCheckSeconds`, and connects once, well inside the 45 s
        /// `ServerAliveInterval` would take. Afterwards the old master is gone, shut down
        /// by the agent rather than by `ServerAliveInterval`; exactly one new master runs,
        /// from one successful attempt; the location is connected; and three minutes later
        /// it is still that master and the connection side has converged.
        @Test func aHalfOpenConnectionIsCheckedOnWake() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let first = try #require(harness.host.liveMasters.first)
                #expect(harness.host.liveMasters.count == 1, "one master before the sleep")
                let before = harness.host.attempts.count
                try await harness.sleepMac(willSleep: false)
                harness.passTimeAsleep(20)
                try await harness.wakeMac()
                let wokeAt = harness.clock.now()
                let back = try await harness.run(
                    until: {
                        await Self.isConnected(harness) && !first.alive
                            && harness.host.liveMasters.count == 1
                    },
                    within: 60)
                #expect(back, "connected on one new master, the half-open one gone")
                #expect(!first.alive, "the half-open master is gone")
                #expect(first.shutDownByClient, "the agent shut it down, not ServerAliveInterval")
                let newMasters = harness.host.masters.filter { $0.ordinal > first.ordinal }
                #expect(newMasters.count == 1, "exactly one new master, not \(newMasters.count)")
                let second = try #require(newMasters.first)
                #expect(harness.host.liveMasters.map(\.ordinal) == [second.ordinal])
                let made = Self.attempts(harness, since: before)
                #expect(
                    made.map(\.succeeded) == [true],
                    "one attempt, and it connected: \(made.map(\.outcome))")
                let replacedAt = try #require(made.last).at
                #expect(
                    replacedAt - wokeAt <= ConnectionGate.wakeCheckSeconds + 1,
                    "the wake check, not ServerAliveInterval, found it")
                try await harness.run(for: 180)
                #expect(await Self.isConnected(harness), "still connected")
                #expect(
                    harness.host.liveMasters.map(\.ordinal) == [second.ordinal],
                    "the new master stays the only one")
                #expect(Self.attempts(harness, since: before).count == 1, "no attempt after it")
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A sleep with no will-sleep message, where the connection did survive the
        /// sleep: it is kept.
        @Test func aConnectionThatAnswersOnWakeIsKept() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let before = harness.host.attempts.count
                try await harness.sleepMac(willSleep: false)
                harness.passTimeAsleep(20)
                harness.host.resumeLiveConnections()
                try await harness.wakeMac()
                try await harness.run(for: 30)
                #expect(await Self.isConnected(harness))
                #expect(harness.host.attempts.count == before, "a live connection is not replaced")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A sleep with no power message

        /// How often the wake path has run, as `debug power` reports it.
        static func wakePathRuns(_ harness: ResilienceHarness) async -> Int {
            await harness.manager.wakeReport()["runs"] as? Int ?? 0
        }

        /// The Mac sleeps ten minutes with no power message, in and out of a dark wake, and
        /// the server forgets the connection meanwhile without the Mac hearing of it: on
        /// wake the master is alive and nothing answers. No did-wake message comes to check
        /// it. The agent's look at its clocks goes off at the wake, finds the sleep and
        /// runs the wake path, so the connection is checked with one round trip, dropped
        /// and replaced inside the check's 10 s rather than the 45 s `ServerAliveInterval`
        /// would take, and a full sweep finds what changed meanwhile.
        @Test func aSleepWithNoPowerMessageRunsTheWakePath() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let first = try #require(harness.host.liveMasters.first)
                let before = harness.host.attempts.count
                let sweeps = harness.host.sweepCount
                let runs = await Self.wakePathRuns(harness)
                harness.host.stallLiveConnections()
                harness.sleepUnannounced(for: 600)
                ResilienceScenarios.changeTheServer(harness)
                let wokeAt = harness.clock.now()
                let looked = try await harness.run(
                    until: { await Self.wakePathRuns(harness) > runs }, within: 1)
                #expect(looked, "the look goes off at the wake, not up to 15 s after it")
                // A new master, not merely the old one gone: `ServerAliveInterval` ends the
                // old one 45 s into the wake whatever the agent does.
                let back = try await harness.run(
                    until: {
                        await Self.isConnected(harness)
                            && harness.host.liveMasters.contains { $0.ordinal > first.ordinal }
                    },
                    within: 60)
                #expect(back, "the connection was replaced")
                let made = Self.attempts(harness, since: before).filter(\.succeeded)
                let replacedAt = try #require(made.last).at
                #expect(
                    replacedAt - wokeAt <= ConnectionGate.wakeCheckSeconds + 1,
                    "the look at the clocks, not ServerAliveInterval, found it")
                #expect(first.shutDownByClient, "the half-open master was shut down by us")
                #expect(harness.power.didWakeCount == 0, "with no message to say so")
                #expect(await Self.wakePathRuns(harness) == runs + 1, "one wake path")
                // On Darwin `Log.*` is `os.Logger`, whose lines never reach a capture
                // (`Logging/LogCapture.swift`), so this half is the Linux build's.
                #if !canImport(os)
                    #expect(
                        harness.log.messages().contains {
                            $0.contains("wake from a 600 s sleep, seen on the clocks")
                        },
                        "the log says why")
                #endif

                try await harness.run(for: 180)
                #expect(harness.host.sweepCount > sweeps, "a sweep covered the sleep")
                #expect(await harness.indexRow("during-outage.txt") != nil)
                #expect(await harness.indexRow("old.txt") == nil)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// Runs to 5 s short of the next cycle and puts the Mac to sleep for ten minutes
        /// over a connection that does not survive it, so that the cycle comes due while the
        /// wake path is still checking that connection.
        static func sleepWithACycleDueAtTheWake(_ harness: ResilienceHarness) async throws {
            func cycles() async -> Int { await harness.detectorStatus()["cycles"] as? Int ?? 0 }
            let before = await cycles()
            let ran = try await harness.run(until: { await cycles() > before }, within: 130)
            #expect(ran, "a cycle to measure from")
            try await harness.run(for: 55)
            harness.host.stallLiveConnections()
            harness.sleepUnannounced(for: 600)
        }

        /// One wake costs one full sweep.
        ///
        /// The wake, the reconnect it leads to and the helper's stream starting on the new
        /// connection each ask for a full sweep, within seconds of one another. A cycle that
        /// comes due in the middle of that waits for the stream and answers all three with
        /// one sweep, which begins after the helper is watching: so it finds what changed
        /// during the sleep and what changed while the helper was starting.
        @Test func aWakeCostsOneFullSweep() async throws {
            let harness = try Self.makePatientHarness()
            do {
                try await harness.start()
                let first = try #require(harness.host.liveMasters.first)
                harness.host.helperReadyDelay = 3
                try await Self.sleepWithACycleDueAtTheWake(harness)
                ResilienceScenarios.changeTheServer(harness)
                let sweeps = harness.host.sweepCount
                let back = try await harness.run(
                    until: {
                        await Self.isConnected(harness)
                            && harness.host.liveMasters.contains { $0.ordinal > first.ordinal }
                    },
                    within: 120)
                #expect(back, "the connection was replaced")
                #expect(await !harness.helperIsRunning(), "the helper is still starting")
                harness.host.writeFile("during-start.txt", text: "before the helper watched\n")

                let found = try await harness.run(
                    until: {
                        let slept = await harness.indexRow("during-outage.txt")
                        let started = await harness.indexRow("during-start.txt")
                        return slept != nil && started != nil
                    },
                    within: 60)
                #expect(found, "both changes are in the index, with no wait for the schedule")
                try await harness.run(for: 180)
                #expect(
                    harness.host.sweepCount == sweeps + 1,
                    "\(harness.host.sweepCount - sweeps) sweeps for one wake")
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// One dropped connection costs one full sweep. The stream that ended with it, the
        /// reconnect and the stream that starts on the new connection each ask for one, and
        /// the cycle the first brings answers all three once the helper is watching. A
        /// change made while the helper was starting is found with no wait for the schedule.
        @Test func aDroppedConnectionCostsOneFullSweep() async throws {
            let harness = try Self.makePatientHarness()
            do {
                try await harness.start()
                try await harness.run(for: 70)
                let first = try #require(harness.host.liveMasters.first)
                harness.host.helperReadyDelay = 3
                let sweeps = harness.host.sweepCount
                harness.host.severConnections()
                ResilienceScenarios.changeTheServer(harness)
                let back = try await harness.run(
                    until: {
                        await Self.isConnected(harness)
                            && harness.host.liveMasters.contains { $0.ordinal > first.ordinal }
                    },
                    within: 120)
                #expect(back, "the connection was replaced")
                harness.host.writeFile("during-start.txt", text: "before the helper watched\n")
                let found = try await harness.run(
                    until: { await harness.indexRow("during-start.txt") != nil }, within: 20)
                #expect(found, "found with no wait for the schedule")
                #expect(await harness.indexRow("during-outage.txt") != nil)
                try await harness.run(for: 180)
                #expect(
                    harness.host.sweepCount == sweeps + 1,
                    "\(harness.host.sweepCount - sweeps) sweeps for one drop")
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A reconnect on an idle location, whose next cycle is ten minutes away, runs its
        /// full sweep at once. Nobody has touched the location for ten minutes and a cycle
        /// has just run, so nothing on the schedule could find these changes in time.
        @Test func aReconnectOnAnIdleLocationSweepsAtOnce() async throws {
            let harness = try Self.makePatientHarness()
            func cycles() async -> Int { await harness.detectorStatus()["cycles"] as? Int ?? 0 }
            do {
                try await harness.start()
                try await harness.run(for: 610)
                let before = await cycles()
                let ran = try await harness.run(until: { await cycles() > before }, within: 610)
                #expect(ran, "a cycle to measure from")
                let first = try #require(harness.host.liveMasters.first)
                harness.host.helperReadyDelay = 3
                let sweeps = harness.host.sweepCount
                try await harness.sleepMac()
                harness.passTimeAsleep(20)
                ResilienceScenarios.changeTheServer(harness)
                try await harness.wakeMac()
                let back = try await harness.run(
                    until: {
                        await Self.isConnected(harness)
                            && harness.host.liveMasters.contains { $0.ordinal > first.ordinal }
                    },
                    within: 120)
                #expect(back, "the connection was replaced")
                harness.host.writeFile("during-start.txt", text: "before the helper watched\n")
                let found = try await harness.run(
                    until: {
                        let slept = await harness.indexRow("during-outage.txt")
                        let started = await harness.indexRow("during-start.txt")
                        return slept != nil && started != nil
                    },
                    within: 60)
                #expect(found, "both changes are in the index, with no wait for the schedule")
                #expect(
                    harness.host.sweepCount == sweeps + 1,
                    "\(harness.host.sweepCount - sweeps) sweeps for one reconnect")
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A helper that takes 40 s to start after a wake does not hold the sweep back: the
        /// cycle waits 10 s for it and then sweeps, and the stream's own request brings
        /// another sweep once it is watching.
        @Test func aSlowHelperDoesNotHoldTheSweepBack() async throws {
            let harness = try Self.makePatientHarness()
            do {
                try await harness.start()
                let first = try #require(harness.host.liveMasters.first)
                harness.host.helperReadyDelay = 40
                try await Self.sleepWithACycleDueAtTheWake(harness)
                ResilienceScenarios.changeTheServer(harness)
                let back = try await harness.run(
                    until: {
                        await Self.isConnected(harness)
                            && harness.host.liveMasters.contains { $0.ordinal > first.ordinal }
                    },
                    within: 120)
                #expect(back, "the connection was replaced")
                let found = try await harness.run(
                    until: { await harness.indexRow("during-outage.txt") != nil }, within: 30)
                #expect(found, "a sweep found it")
                #expect(await !harness.helperIsRunning(), "before the helper was watching")
                try await harness.run(for: 180)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A sleep noticed twice - a sleep the system announced and woke from, which the
        /// clocks see as well. The did-wake message and the look that goes off at the wake
        /// are two notices of one sleep and arrive in either order; the wake path runs
        /// once, with one connect for the masters the will-sleep message dropped.
        @Test(arguments: [true, false])
        func aSleepNoticedTwiceRunsTheWakePathOnce(messageFirst: Bool) async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let before = harness.host.attempts.count
                let runs = await Self.wakePathRuns(harness)
                try await harness.sleepMac()
                harness.passTimeAsleep(600)
                if !messageFirst {
                    // The clock moves before the message arrives, and the look the sleep
                    // made due goes off with it.
                    try await harness.run(for: 1)
                }
                // The message is delivered without moving the clock, so with nothing before
                // it the look is still parked when it is handled.
                await harness.power.wake()
                try await harness.run(for: 30)
                #expect(await Self.isConnected(harness))
                #expect(
                    await Self.wakePathRuns(harness) == runs + 1,
                    "one wake path for one sleep, message first: \(messageFirst)")
                #expect(
                    Self.attempts(harness, since: before).map(\.succeeded) == [true],
                    "one connect")
                let report = await harness.manager.wakeReport()
                #expect(
                    report["messagesAlreadyAnswered"] as? Int == (messageFirst ? 0 : 1),
                    "\(report)")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: The channel budget

        /// The server probe's exec channel is refused while other sessions hold the limit.
        /// That is not "no shell": `capabilities.json` keeps the answer it had, the ladder
        /// decides on it, and the probe is asked again on the live connection.
        @Test func aRefusedProbeChannelIsNotNoShell() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let before = harness.host.attempts.count
                harness.host.refuseExec(.sessionLimit, count: 1)
                harness.host.severConnections()
                let back = try await harness.run(
                    until: { await Self.isConnected(harness) && harness.host.attempts.count > before },
                    within: 60)
                #expect(back)
                await Self.expectShellProbe(harness, "a refused probe channel, right after the connect")
                try await harness.run(for: 180)
                await Self.expectShellProbe(harness, "a refused probe channel, once settled")
                #expect(Self.attempts(harness, since: before).count == 1, "re-asked on the same connection")
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// Other sessions hold the server's limit during the channel probe: a server that
        /// is full when the location connects refuses the third channel, and that
        /// connection runs on two. A budget below the full three is asked again on every
        /// connect, so the next one - a reconnect, or an agent restart over a
        /// `capabilities.json` that says one - finds the room again.
        @Test func aLowBudgetIsAskedAgainOnEveryConnect() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let id = harness.location.id
                // Full but for two: the third channel of the probe is the one refused.
                harness.host.extraSessionsHeld = harness.host.maxSessions - 2
                harness.host.severConnections()
                let measured = try await harness.run(
                    until: { harness.capabilityCache.channelBudget(locationID: id)?.concurrentChannels == 2 },
                    within: 60)
                #expect(measured, "the full server's refusal is a verdict for that connection")
                harness.host.extraSessionsHeld = 0
                try await harness.run(for: 20)

                harness.host.severConnections()
                let restored = try await harness.run(
                    until: { harness.capabilityCache.channelBudget(locationID: id) == .unrestricted },
                    within: 60)
                #expect(restored, "the next connect asked again")

                // A wrong "MaxSessions 1" does not survive an agent restart either.
                harness.capabilityCache.store(.forConcurrentChannels(1), locationID: id)
                try await harness.restartAgent()
                let afterRestart = try await harness.run(
                    until: {
                        await Self.isConnected(harness)
                            && harness.capabilityCache.channelBudget(locationID: id) == .unrestricted
                    },
                    within: 60)
                #expect(afterRestart, "the restart's connect re-probed the low budget")
                let runtime = try await harness.currentRuntime()
                #expect(await runtime.channelBudgetValue() == .unrestricted)
                try await harness.run(for: 180)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The channel probe's second channel opens and never answers its handshake. That
        /// is neither a refusal nor a death, so the connection runs on one channel,
        /// nothing is cached as a verdict, and the budget is asked again on the live
        /// connection; the clear answer, once the stall is gone, is room for three, and
        /// the location reconnects to use it.
        @Test(arguments: [2, 3])
        func aStalledProbeChannelIsInconclusive(ordinal: Int) async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let id = harness.location.id
                let before = harness.host.attempts.count
                harness.host.stalledSFTPChannelOrdinals = [ordinal]
                harness.host.severConnections()
                let reduced = try await harness.run(
                    until: {
                        guard await Self.isConnected(harness),
                            harness.host.attempts.count > before,
                            let runtime = try? await harness.currentRuntime()
                        else { return false }
                        return await !runtime.channelBudgetValue().conclusive
                    },
                    within: 60)
                #expect(reduced, "the connection came up on the channels it got")
                let runtime = try await harness.currentRuntime()
                #expect(await runtime.channelBudgetValue().concurrentChannels == ordinal - 1)
                let cached = harness.capabilityCache.channelBudget(locationID: id)
                #expect(cached == nil || cached == .unrestricted, "no verdict was cached: \(String(describing: cached))")
                harness.host.stalledSFTPChannelOrdinals = []

                let full = try await harness.run(
                    until: {
                        guard await Self.isConnected(harness),
                            harness.capabilityCache.channelBudget(locationID: id) == .unrestricted,
                            let runtime = try? await harness.currentRuntime()
                        else { return false }
                        return await runtime.channelBudgetValue() == .unrestricted
                    },
                    within: 120)
                #expect(full, "the re-check found room for three and the location took it")
                try await harness.run(for: 180)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: The server probe

        /// The server probe stalls past its deadline on a reconnect. The ladder keeps
        /// deciding on the last answer, `capabilities.json` is not overwritten with "no
        /// shell", and the probe answers on the re-check.
        @Test func aStalledProbeKeepsTheLastAnswer() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let before = harness.host.attempts.count
                harness.host.stallScript(.probe, count: 1)
                harness.host.severConnections()
                let back = try await harness.run(
                    until: { await Self.isConnected(harness) && harness.host.attempts.count > before },
                    within: 60)
                #expect(back)
                await Self.expectShellProbe(harness, "a stalled server probe, unanswered")
                try await harness.run(for: 180)
                await Self.expectShellProbe(harness, "a stalled server probe, once settled")
                #expect(Self.attempts(harness, since: before).count == 1)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The server probe stalls on a location whose very first probe it is: there is no
        /// earlier answer to keep, so it starts without a shell, and the re-check on the
        /// same connection is what brings the shell - and the tiers above poll - back.
        @Test func aFirstProbeThatStallsIsAskedAgain() async throws {
            let harness = try Self.makeHarness()
            do {
                harness.host.stallScript(.probe, count: 1)
                let reached = try await harness.start(within: 180)
                #expect(reached, "the location reached its best tier after the re-check")
                #expect(harness.host.attempts.count == 1, "on the connection it came up on")
                await Self.expectShellProbe(harness, "a first server probe that stalled")
                try await harness.run(for: 60)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: Authentication and host keys

        /// The home directory is not mounted yet, so the server refuses every key in it:
        /// twice, once at wake and once on the network change a minute later, which is the
        /// stop's one early attempt - the user is at the Mac, so neither is left to an
        /// unlock. The refusal stops the fast backoff, the early attempt leaves the slow
        /// retry where it was, and that retry brings the location back within one interval
        /// of the home mounting, with no user action and no attempt in between.
        @Test func aRefusalIsRetriedSlowlyAndRecovers() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.base.presence.setPresent()
                try await harness.sleepMac()
                // In place before the clock passes: the wake message and the look at the
                // clocks both run the wake path, and either may be the first attempt.
                harness.host.failAuthentication(times: 2)
                let before = harness.host.attempts.count
                harness.passTimeAsleep(600)
                try await harness.wakeMac()
                // Past the debounce: a path change within a minute of the wake's attempt is
                // merged into it and makes none of its own.
                try await harness.run(for: 65)
                try await harness.setNetworkPath(false)
                try await harness.setNetworkPath(true)
                try await harness.run(for: 1)
                // The second refusal was the last: the home directory is there from now.
                let mountedAt = harness.clock.now()
                let refused = Self.attempts(harness, since: before)
                #expect(refused.map(\.succeeded) == [false, false])

                let report = await harness.gateReport()
                #expect(report["stopped"] as? Bool == true)
                #expect(report["lastClassification"] as? String == "authenticationFailed")
                // Five minutes from the first refusal, +/-20 % jitter: the early attempt did not
                // move it. The report counts down from now, which is a moment later.
                let next = report["nextAttemptSeconds"] as? Double ?? 0
                let interval = next + (harness.clock.now() - (refused.first?.at ?? harness.clock.now()))
                #expect(
                    interval >= 239.8 && interval <= 360.2,
                    "the slow retry is 5 minutes (+/-20 %) after the refusal: \(interval)")
                let sentence = await harness.manager.gate(locationID: harness.location.id)?.stateSentence() ?? ""
                #expect(sentence.contains("authenticationFailed") && sentence.contains("next attempt in"))

                harness.maxStep = 5
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 400)
                harness.maxStep = 1
                #expect(back)
                let retriedAt = harness.host.attempts.last(where: \.succeeded)?.at ?? .infinity
                #expect(retriedAt - mountedAt <= 361, "back within ~6 minutes of the mount")
                #expect(
                    Self.attempts(harness, since: before).map(\.succeeded) == [false, false, true],
                    "nothing between the refusals and the retry that worked")
                try await harness.run(for: 180)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A refusal that lasts: an hour of it costs at most five attempts, each at least
        /// four minutes after the last, and a screen unlock afterwards is one attempt at
        /// once. The slow timer's attempts were made behind the locked screen, so the
        /// unlock is not merged into the last of them, however recent.
        @Test func aLastingRefusalCostsTheSlowCadenceAndNoMore() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.failAuthentication(times: 1000)
                let before = harness.host.attempts.count
                harness.host.severConnections()
                harness.maxStep = 5
                try await harness.run(for: 3600)
                harness.maxStep = 1
                let refused = Self.attempts(harness, since: before)
                #expect(refused.allSatisfy { !$0.succeeded })
                #expect((3...5).contains(refused.count), "\(refused.count) attempts in an hour")
                let gaps = zip(refused.dropFirst(), refused).map { $0.at - $1.at }
                #expect(gaps.allSatisfy { $0 >= 240 }, "never faster than the slow cadence: \(gaps)")

                harness.host.failAuthentication(times: 0)
                let refusals = await harness.gateReport()["refusalsInLastTenMinutes"] as? Int
                #expect((refusals ?? 0) < 4, "the slow cadence never fills the budget: \(refusals ?? -1)")
                let unlockedAt = harness.clock.now()
                harness.base.presence.setPresent()
                await harness.base.screenLock.unlock()
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 60)
                let report = await harness.gateReport()
                #expect(back, "the unlock is one attempt at once: \(report) \(harness.host.attempts.suffix(3))")
                let made = Self.attempts(harness, since: before)
                #expect(made.count == refused.count + 1)
                #expect((made.last?.at ?? .infinity) - unlockedAt < 2)
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A refused password - the password in the keychain went stale. Each attempt
        /// sends it, and `pam_faillock` counts every one, so it is tried once and never
        /// again on its own: not by the slow timer, and not by a lid opening's wake,
        /// path change and unlock, nor by four hours of them. Once the password is
        /// fixed, `sshdrive auth` or `debug breaker --connect` is the one attempt, and
        /// it connects.
        @Test func aStalePasswordIsTriedOnceAndNeverAgain() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                try await harness.sleepMac()
                harness.host.refusePassword(times: 1000)
                let before = harness.host.attempts.count
                harness.passTimeAsleep(600)
                try await harness.wakeMac()
                try await harness.run(for: 3)
                try await harness.setNetworkPath(false)
                try await harness.setNetworkPath(true)
                try await harness.run(for: 5)
                await harness.base.screenLock.unlock()
                try await harness.run(for: 120)
                // And a second lid opening, well after the first.
                try await harness.sleepMac()
                harness.passTimeAsleep(3600)
                try await harness.wakeMac()
                try await harness.setNetworkPath(false)
                try await harness.setNetworkPath(true)
                await harness.base.screenLock.unlock()
                harness.maxStep = 30
                try await harness.run(for: 4 * 3600)
                harness.maxStep = 1
                let made = Self.attempts(harness, since: before)
                #expect(made.count == 1, "the stale password was sent \(made.count) times: \(made.map(\.outcome))")
                #expect(made.first?.outcome.hasPrefix("password refused") == true)
                let report = await harness.gateReport()
                #expect(report["stopped"] as? Bool == true)
                #expect(report["lastClassification"] as? String == "passwordRefused")
                #expect(report["nextAttemptSeconds"] == nil, "no slow retry for a refused password")

                harness.host.refusePassword(times: 0)
                let gate = try #require(await harness.manager.gate(locationID: harness.location.id))
                try await harness.perform("debug breaker --connect") { await gate.clearStopAndConnect() }
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 60)
                #expect(back)
                #expect(Self.attempts(harness, since: before).count == 2)
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The stop the next three start from: every key refused while the screen is
        /// locked, so the refusal, and the slow retry four to six minutes after it, belong
        /// to nobody at the Mac. Answers the attempt count before the refusal.
        static func refusedBehindTheLockedScreen(_ harness: ResilienceHarness) async throws -> Int {
            try await harness.start()
            try await harness.run(for: 10)
            harness.host.failAuthentication(times: 1000)
            let before = harness.host.attempts.count
            harness.host.severConnections()
            let stopped = try await harness.run(
                until: { await harness.gateReport()["stopped"] as? Bool == true }, within: 120)
            #expect(stopped)
            #expect(await harness.gateReport()["lastClassification"] as? String == "authenticationFailed")
            return before
        }

        /// A refused key, and a lid opened onto the locked screen. The Mac wakes and the
        /// network path comes back with nobody signed in yet, and an attempt then would
        /// meet whatever refused the last one - a key agent, a keychain or a person not
        /// there yet - so neither makes one, and the interval's early attempt is left
        /// unspent. The unlock ten seconds later makes it, at once, and it connects.
        @Test func aLidOpenedOntoTheLockedScreenLeavesTheAttemptToTheUnlock() async throws {
            let harness = try Self.makeHarness()
            do {
                let before = try await Self.refusedBehindTheLockedScreen(harness)
                try await harness.sleepMac()
                harness.passTimeAsleep(120)
                try await harness.wakeMac()
                try await harness.setNetworkPath(false)
                try await harness.setNetworkPath(true)
                try await harness.run(for: 10)
                #expect(
                    Self.attempts(harness, since: before).map(\.succeeded) == [false],
                    "no attempt behind the locked screen")
                let report = await harness.gateReport()
                #expect(report["stopped"] as? Bool == true)
                #expect(report["earlyRetryUsed"] as? Bool == false, "the allowance is kept")

                harness.host.failAuthentication(times: 0)
                harness.base.presence.setPresent()
                let unlockedAt = harness.clock.now()
                await harness.base.screenLock.unlock()
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 60)
                let afterUnlock = await harness.gateReport()
                #expect(back, "the unlock is the early attempt: \(afterUnlock)")
                let made = Self.attempts(harness, since: before)
                #expect(made.map(\.succeeded) == [false, true])
                #expect((made.last?.at ?? .infinity) - unlockedAt < 2, "at once")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A refused key, and a lid opened with the user there. The wake is the interval's
        /// early attempt, the key is still refused, and the unlock and the path change in
        /// the seconds after it make none: one early attempt per interval, and the slow
        /// timer, which the early attempt did not move, is the next.
        @Test func aWakeWithTheUserThereSpendsTheAttemptAndTheUnlockMakesNone() async throws {
            let harness = try Self.makeHarness()
            do {
                let before = try await Self.refusedBehindTheLockedScreen(harness)
                try await harness.sleepMac()
                harness.passTimeAsleep(60)
                harness.base.presence.setPresent()
                try await harness.wakeMac()
                try await harness.run(for: 10)
                #expect(Self.attempts(harness, since: before).map(\.succeeded) == [false, false])
                #expect(await harness.gateReport()["earlyRetryUsed"] as? Bool == true)
                await harness.base.screenLock.unlock()
                try await harness.setNetworkPath(false)
                try await harness.setNetworkPath(true)
                // Past the debounce, and still short of the slow retry.
                try await harness.run(for: 70)
                await harness.base.screenLock.unlock()
                try await harness.run(for: 10)
                #expect(
                    Self.attempts(harness, since: before).count == 2,
                    "one early attempt in the interval: \(Self.attempts(harness, since: before).map(\.outcome))")
                let next = await harness.gateReport()["nextAttemptSeconds"] as? Double
                #expect(next != nil, "the slow retry is still scheduled")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A refused key: the slow timer's attempt made behind the locked screen and
        /// refused, and the user unlocking seconds later. The attempt could not have had
        /// what the unlock brings, so the unlock is not merged into it: it is the
        /// interval's early attempt, at once.
        @Test func anUnlockSecondsAfterALockedAttemptIsNotMergedIntoIt() async throws {
            let harness = try Self.makeHarness()
            do {
                let before = try await Self.refusedBehindTheLockedScreen(harness)
                harness.maxStep = 5
                let retried = try await harness.run(
                    until: { Self.attempts(harness, since: before).count == 2 }, within: 400)
                harness.maxStep = 1
                #expect(retried, "the slow retry came due")
                try await harness.run(for: 5)
                let lastAttempt = Self.attempts(harness, since: before).last?.at ?? 0
                #expect(harness.clock.now() - lastAttempt < 60, "inside the debounce")

                harness.host.failAuthentication(times: 0)
                harness.base.presence.setPresent()
                let unlockedAt = harness.clock.now()
                await harness.base.screenLock.unlock()
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 60)
                let afterUnlock = await harness.gateReport()
                #expect(back, "the unlock is not merged into the locked attempt: \(afterUnlock)")
                let made = Self.attempts(harness, since: before)
                #expect(made.map(\.succeeded) == [false, false, true])
                #expect((made.last?.at ?? .infinity) - unlockedAt < 2, "at once")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// An `agentDependent` location wakes before its key agent is ready. The pre-spawn
        /// socket probe fails: that is the key agent, on its own backoff, not an
        /// authentication stop. The agent's socket then appears but the key is not in it
        /// yet, and the server refuses with a bare `Permission denied (publickey)`; with
        /// the socket answering that is a refusal, on the slow retry. The user unlocking
        /// the screen a minute later is its early attempt, and it connects.
        @Test func aKeyAgentThatIsNotReadyIsRetried() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start(agentDependent: true)
                try await harness.run(for: 10)
                harness.base.presence.setPresent()
                try await harness.sleepMac()
                // In place before the clock passes: the wake message and the look at the
                // clocks both run the wake path, and either may be the first attempt.
                harness.host.enqueueConnectOutcomes([.keyAgentNotReady])
                harness.host.failAuthentication(times: 1, stderr: "alec@nas: Permission denied (publickey).")
                let before = harness.host.attempts.count
                harness.passTimeAsleep(600)
                try await harness.wakeMac()
                let stopped = try await harness.run(
                    until: { await harness.gateReport()["stopped"] as? Bool == true }, within: 60)
                #expect(stopped)
                #expect(await harness.gateReport()["lastClassification"] as? String == "authenticationFailed")
                #expect(Self.attempts(harness, since: before).map(\.succeeded) == [false, false])
                try await harness.run(for: 65)
                await harness.base.screenLock.unlock()
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 60)
                #expect(back)
                #expect(Self.attempts(harness, since: before).map(\.succeeded) == [false, false, true])
                try await harness.run(for: 180)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The authentication deadline: a key agent that waits for a touch nobody gives
        /// stops the location, and nothing is attempted unattended - two hours of an
        /// unlocked but idle Mac cost no attempt at all, because an attempt can make a
        /// security key blink or a phone prompt fire. The unlock is the one attempt, and
        /// it connects.
        @Test func aDeadlineStopMakesNoUnattendedAttempt() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start(agentDependent: true)
                try await harness.run(for: 10)
                harness.base.presence.set(idleSeconds: 3600, screenLocked: false)
                harness.host.enqueueConnectOutcomes([.authenticationDeadline])
                let before = harness.host.attempts.count
                harness.host.severConnections()
                let stopped = try await harness.run(
                    until: { await harness.gateReport()["stopped"] as? Bool == true }, within: 120)
                #expect(stopped)
                #expect(await harness.gateReport()["nextAttemptSeconds"] == nil, "no slow retry for a deadline")
                let stoppedAttempts = harness.host.attempts.count
                harness.maxStep = 5
                try await harness.run(for: 7200)
                harness.maxStep = 1
                #expect(harness.host.attempts.count == stoppedAttempts, "nothing unattended")
                harness.base.presence.setPresent()
                await harness.base.screenLock.unlock()
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 60)
                #expect(back)
                #expect(Self.attempts(harness, since: before).count == 2)
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A foreign network whose server presents another host key. Every retry is a
        /// fresh `ssh` that checks `known_hosts`, so the location never connects there,
        /// and it tries no faster than the slow cadence. Home again with the user at the
        /// Mac, the path change is one attempt at once and it connects.
        @Test func aChangedHostKeyNeverConnectsAndRecoversAtHome() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                try await harness.setNetworkPath(false)
                harness.host.failHostKey(true)
                let before = harness.host.attempts.count
                try await harness.setNetworkPath(true)
                harness.maxStep = 5
                try await harness.run(for: 1200)
                harness.maxStep = 1
                let foreign = Self.attempts(harness, since: before)
                #expect(!foreign.isEmpty && foreign.allSatisfy { !$0.succeeded }, "never connected")
                #expect(foreign.count <= 3, "\(foreign.count) attempts in 20 minutes")
                #expect(await harness.gateReport()["lastClassification"] as? String == "hostKeyFailed")

                harness.host.failHostKey(false)
                harness.base.presence.setPresent()
                try await harness.setNetworkPath(false)
                let homeAt = harness.clock.now()
                try await harness.setNetworkPath(true)
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 60)
                #expect(back)
                let connectedAt = harness.host.attempts.last(where: \.succeeded)?.at ?? .infinity
                #expect(connectedAt - homeAt < 2, "home again, at once")
                try await harness.run(for: 180)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: Restarts and flapping

        /// The agent restarts while the server is unreachable. The new agent starts
        /// offline, backs off, and connects on its own once the link is back.
        @Test func anAgentRestartedMidOutageReconnects() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.setLink(.unreachable)
                harness.host.severConnections()
                // Long enough for the backoff to have grown: a fresh agent starts its own
                // breaker from the first interval, by design.
                try await harness.run(for: 90)
                try await harness.restartAgent()
                try await harness.run(for: 30)
                #expect(await !Self.isConnected(harness))
                harness.host.setLink(.up)
                let linkUpAt = harness.clock.now()
                let back = try await harness.run(until: { await Self.isConnected(harness) }, within: 120)
                #expect(back, "the restarted agent's own backoff brought it back")
                let connectedAt = harness.host.attempts.last(where: \.succeeded)?.at ?? .infinity
                #expect(connectedAt - linkUpAt <= 60 * 1.2 + 1, "within one capped backoff interval")
                try await harness.run(for: 180)
                await Self.expectShellProbe(harness, "an agent restarted mid-outage")
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The link flaps, three seconds up and three down, twenty times. The breaker's
        /// backoff bounds the attempts, and once the link is steady the location is
        /// connected on one connection with its budget and probe intact.
        @Test func aFlappingLinkSettles() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                for _ in 0..<20 {
                    harness.host.setLink(.unreachable)
                    try await harness.run(for: 3)
                    harness.host.setLink(.up)
                    try await harness.run(for: 3)
                }
                try await harness.run(for: 180)
                await Self.expectShellProbe(harness, "a flapping link")
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A drop inside the reconnect

        /// The connection drops while the server probe is running on it. That connection
        /// is not handed out with "no shell" on it: the attempt fails, and the next
        /// connection's probe is the one in force.
        @Test func aDropDuringTheProbeLeavesNoStaleAnswer() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.sever(when: .scriptOpened(.probe))
                harness.host.severConnections()
                try await harness.run(for: 180)
                await Self.expectShellProbe(harness, "a drop during the server probe")
                let runtime = try await harness.currentRuntime()
                #expect(await runtime.allowsExecChannel())
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The connection drops while its reconnect sequence is deploying the helper. The
        /// rest of that sequence is skipped and the next connection's runs in full, so
        /// the probe and budget in force are the live connection's.
        @Test func aDropDuringTheSequenceLeavesTheNextConnectionInForce() async throws {
            let harness = try Self.makeHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.sever(when: .scriptOpened(.interrogate))
                harness.host.severConnections()
                try await harness.run(for: 180)
                await Self.expectShellProbe(harness, "a drop during the helper deployment")
                let runtime = try await harness.currentRuntime()
                #expect(await runtime.channelBudgetValue() == .unrestricted)
                let violations = await Self.connectionViolations(harness)
                #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: The sequence itself

        /// The first connection is made from inside `runtime(for:)`, while `start()` is
        /// still connecting and before the runtime and the detector are in their maps. Its
        /// reconnect sequence still runs - it waits for both - and two callers asking for
        /// the runtime at once share one start and one connection.
        @Test func theFirstConnectionsSequenceRunsAndStartsAreShared() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            let capture = LogCapture()
            capture.install()
            defer { capture.uninstall() }
            let manager = harness.manager
            async let one = manager.runtime(for: location)
            async let two = manager.runtime(for: location)
            let (first, second) = try await (one, two)
            #expect(first === second)
            await harness.quiesceConnects()
            #expect(harness.launcher.attempts == 1)
            // `applyConnection` is the only `statvfs` here (the other is `status --probe`),
            // so one call is the sequence having run, once. The log line says the same on
            // Linux; on Darwin `Log.agent` is os.Logger and a LogCapture never sees it.
            #expect(harness.launcher.live?.statvfsCount == 1,
                    "the first connection's sequence ran, and did not apply it twice")
            #if !canImport(os)
                let applied = capture.messages().filter {
                    $0.contains(location.id) && $0.contains("connection 1 is applied")
                }
                #expect(applied.count == 1, "the first connection's sequence ran: \(applied)")
            #endif
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// `applyConnection` records the connection's budget and probe before anything
        /// that can fail. Here the root call fails because the gate is backing off, and
        /// the runtime still holds what the connection found.
        @Test func applyConnectionRecordsBeforeItCanFail() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            let runtime = try await harness.manager.runtime(for: location)
            await harness.manager.detector(locationID: location.id)?.stop()
            await harness.manager.evictor(locationID: location.id)?.stop()
            await harness.quiesceConnects()
            let gate = try #require(await harness.manager.gate(locationID: location.id))
            harness.launcher.fail()
            await gate.drop(reason: "the master was killed")
            await harness.settle { await gate.stateSentence().contains("backing off") }

            var probe = ServerProbe.Result()
            probe.uname = "Linux x86_64"
            probe.failure = "no shell access (ForceCommand)."
            let budget = ChannelBudget.forConcurrentChannels(2)
            let stale = FakeLiveConnection(
                transport: FakeTransport(root: location.remotePath ?? "/srv/fake"),
                budget: budget, probe: probe)
            await #expect(throws: (any Error).self) { try await runtime.applyConnection(stale) }
            #expect(await runtime.channelBudgetValue() == budget)
            #expect(await runtime.probeForSweep()?.uname == "Linux x86_64")
            #expect(await !runtime.allowsPersistentExecChannel())
            await harness.manager.dropRuntime(locationID: location.id)
        }
    }
}
