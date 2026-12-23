import AgentCore
@testable import AgentRuntime
import AgentRuntimeTestSupport
import Foundation
import Index
import Logging
import ServerModel
import SFTP
import Testing

/// The change-detection half of the resilience suite: faults that reach the helper's
/// stream, the ladder or the sweep rather than the connection, each followed by the
/// convergence checks of `ResilienceHarness.converged()`
/// (docs/design/change-detection.md, "Tiers and the ladder").
///
/// What every one of them defends is the same sentence: once the fault is gone the
/// location is back at the best tier the server supports, without anyone running a
/// command.
extension AgentScenarios {

    @Suite struct DetectionResilienceScenarios {

        private static func expectConverged(
            _ harness: ResilienceHarness, _ what: String,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async {
            let violations = await harness.converged()
            #expect(
                violations.isEmpty, "\(what):\n\(violations.joined(separator: "\n"))",
                sourceLocation: sourceLocation)
        }

        private static func downgrades(_ harness: ResilienceHarness) async -> [[String: Any]] {
            await harness.detectorStatus()["downgrades"] as? [[String: Any]] ?? []
        }

        // MARK: A slow `ready`

        /// The helper's first walk of a large pinned tree takes 40 s before its `ready`
        /// line. That is a helper starting, not one failing, and the location settles at
        /// tier 2 on the first attempt.
        @Test func aFortySecondReadyIsWaitedFor() async throws {
            let harness = try ResilienceHarness()
            do {
                harness.host.helperReadyDelay = 40
                let settled = try await harness.start(within: 120)
                #expect(settled, "the helper is running 120 s after the add")
                let downgrades = await Self.downgrades(harness)
                #expect(downgrades.isEmpty, "a 40 s ready costs nothing: \(downgrades)")
                try await harness.run(for: 30)
                await Self.expectConverged(harness, "a 40 s ready")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A helper that does not say `ready` within the 120 s deadline, for 130 s, and
        /// then does. The miss is transient: the stream is retried on the ladder's
        /// backoff and the location is back at tier 2 once the helper answers.
        @Test func aHelperThatNeverSaysReadyThenDoesIsRetried() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.helperNeverReady = true
                harness.host.killHelpers()
                ResilienceScenarios.changeTheServer(harness)
                try await harness.run(for: 130)
                let during = await Self.downgrades(harness)
                #expect(
                    during.allSatisfy { $0["permanence"] as? String == "transient" },
                    "a missing ready is never a verdict: \(during)")
                harness.host.helperNeverReady = false
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "never ready, then ready")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: The helper killed under a live connection

        /// The helper is killed on the server while the connection stays up. The
        /// stream's death is a transient tier failure: the location sweeps for the
        /// hold, climbs back, and starts a new helper on the same connection.
        @Test func aKilledHelperIsRestartedOnTheSameConnection() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let attempts = harness.host.attempts.count
                harness.host.killHelpers()
                ResilienceScenarios.changeTheServer(harness)
                try await harness.run(for: 180)
                #expect(
                    harness.host.attempts.count == attempts,
                    "the connection was never replaced")
                await Self.expectConverged(harness, "a helper killed under a live connection")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A helper the Mac's sleep explains

        /// Whether the agent logged the notice a death the sleep explains gets.
        private static func loggedSleepNotice(_ harness: ResilienceHarness, _ tail: String)
            -> Bool
        {
            harness.log.messages().contains {
                $0.contains("the helper stopped while the Mac slept; \(tail)")
            }
        }

        /// Whether a cycle's reasons include one of the two requests for a full sweep a
        /// sleep the clocks saw makes: the helper's death asks for one, the wake path the
        /// look at the clocks runs asks for another, and the sweep may answer either or
        /// both. A full sweep names every reason, separated by "; ".
        private static func isSleepSweepReason(_ reason: String?) -> Bool {
            (reason ?? "").components(separatedBy: "; ").contains {
                $0 == "the helper stopped while the Mac slept" || $0.hasSuffix(", seen on the clocks")
            }
        }

        /// The Mac sleeps ten minutes with no power message - in and out of a dark wake -
        /// over a connection that survives it, and the wrapper on the server gives up on
        /// the helper meanwhile and ends its channel: the clock that counts sleep moves 10
        /// minutes, uptime a few seconds. None of that is the tier failing: no downgrade,
        /// no hold and no note. The helper is restarted at once on the same connection,
        /// well before the schedule's next cycle, and a full sweep finds what changed on
        /// the server while nothing was watching.
        @Test func aHelperKilledWhileTheMacSleptIsRestartedWithNoDowngrade() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let attempts = harness.host.attempts.count
                let starts = harness.host.helperStarts
                let sweeps = harness.host.sweepCount
                harness.sleepUnannounced(for: 595)
                harness.host.expireHelperWrappers()
                ResilienceScenarios.changeTheServer(harness)
                // The restart and its sweep take a second or two of model time; steps of
                // a second keep the clock from being carried past them before they start.
                harness.maxStep = 1
                let back = try await harness.run(
                    until: {
                        let last = await harness.detectorStatus()["lastCycle"] as? [String: Any]
                        return await harness.helperIsRunning()
                            && Self.isSleepSweepReason(last?["reason"] as? String)
                    },
                    within: 20)
                #expect(back, "the helper is back and the sweep has run, inside 20 s")

                let status = await harness.detectorStatus()
                let downgrades = await Self.downgrades(harness)
                #expect(downgrades.isEmpty, "the sleep is not a tier failure: \(downgrades)")
                #expect(status["note"] == nil, "no note: \(status["note"] ?? "")")
                #expect(status["retryingHigherTierInSeconds"] == nil, "no hold")
                #expect(status["tier"] as? String == "helper")
                // On Darwin `Log.*` is `os.Logger`, whose lines never reach a capture
                // (`Logging/LogCapture.swift`), so this half is the Linux build's.
                #if !canImport(os)
                    #expect(Self.loggedSleepNotice(harness, "restarting it"))
                #endif
                #expect(harness.host.helperStarts == starts + 1)
                #expect(
                    harness.host.attempts.count == attempts,
                    "on the connection that survived the sleep")
                #expect(harness.host.sweepCount > sweeps, "a sweep covered the gap")
                let last = status["lastCycle"] as? [String: Any]
                #expect(last?["full"] as? Bool == true, "and it was a full one: \(last ?? [:])")
                #expect(await harness.indexRow("during-outage.txt") != nil)
                #expect(await harness.indexRow("old.txt") == nil)

                harness.maxStep = 5
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "a helper killed while the Mac slept")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The control for `aHelperKilledWhileTheMacSleptIsRestartedWithNoDowngrade`: the
        /// same death on a Mac that stayed awake: the wrapper ended the channel and nothing
        /// explains it. That is a transient failure of the tier: the location sweeps for
        /// the ladder's hold, says why, and climbs back. On `deb` the wrapper leads its
        /// process group and its last kill takes it, so the channel exits 255 with nothing
        /// on stderr, with the connection still up.
        @Test func theSameDeathWithNoSleepIsATransientFailure() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.expireHelperWrappers()
                // Read inside the ladder's 2 s hold, in steps short enough not to pass it.
                harness.maxStep = 0.25
                let recorded = try await harness.run(
                    until: { !(await Self.downgrades(harness)).isEmpty }, within: 1.5)
                #expect(recorded, "the death was recorded")

                let status = await harness.detectorStatus()
                let downgrades = await Self.downgrades(harness)
                #expect(downgrades.count == 1, "\(downgrades)")
                #expect(downgrades.first?["permanence"] as? String == "transient")
                let reason = downgrades.first?["reason"] as? String ?? ""
                #expect(reason.contains("the channel exited 255"), "\(reason)")
                #expect(status["tier"] as? String == "sweep", "held below the helper")
                #expect(status["retryingHigherTierInSeconds"] != nil, "for the ladder's backoff")
                let note = status["note"] as? String ?? ""
                #expect(note.contains("the channel exited 255"), "and says why: \(note)")
                #expect(!Self.loggedSleepNotice(harness, ""))

                ResilienceScenarios.changeTheServer(harness)
                harness.maxStep = 5
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "a helper that exited with no sleep")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The same sleep, taking the connection with it: the Mac sleeps ten minutes
        /// with no power message and the server drops the connection meanwhile, so
        /// the helper's channel exits 255 along with everything else on the master.
        /// The sleep explains that too: no downgrade and no note. The connection is
        /// gone, so the restart is the reconnect's.
        @Test func aHelperWhoseConnectionDiedWhileTheMacSleptRestartsOnTheReconnect()
            async throws
        {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let attempts = harness.host.attempts.count
                harness.sleepUnannounced(for: 595)
                harness.host.severConnections()
                ResilienceScenarios.changeTheServer(harness)
                let back = try await harness.run(
                    until: {
                        await harness.helperIsRunning() && harness.host.attempts.count > attempts
                    },
                    within: 60)
                #expect(back, "the reconnect started a new helper")

                let downgrades = await Self.downgrades(harness)
                #expect(downgrades.isEmpty, "the sleep is not a tier failure: \(downgrades)")
                #expect(await harness.detectorStatus()["note"] == nil)
                // On Darwin `Log.*` is `os.Logger`, whose lines never reach a capture
                // (`Logging/LogCapture.swift`), so this half is the Linux build's.
                #if !canImport(os)
                    #expect(Self.loggedSleepNotice(harness, "it restarts on the reconnect"))
                    #expect(
                        harness.log.messages().contains { $0.contains("the channel exited 255") },
                        "the helper's channel went with the connection")
                #endif

                try await harness.run(for: 180)
                await Self.expectConverged(harness, "a connection that died while the Mac slept")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A step of the wall clock is not a sleep

        /// The Mac's wall clock steps ten minutes forward while the Mac is awake, as NTP
        /// correcting a drifted clock or the user setting the date does, and then the
        /// wrapper on the server gives up on the helper for a reason of its own. The clocks
        /// that measure a sleep do not move with the wall clock, so nothing explains the
        /// death: it is `theSameDeathWithNoSleepIsATransientFailure` again, a transient
        /// failure of the tier with its hold and its note, and the location climbs back
        /// from it.
        @Test func aWallClockStepIsNotASleep() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.jumpMacWallClock(by: 600)
                // A heartbeat goes out across the step before the death, so the step sits
                // between two of the agent's heartbeats as well as before the death.
                try await harness.run(for: 15)
                harness.host.expireHelperWrappers()
                // Read inside the ladder's 2 s hold, in steps short enough not to pass it.
                harness.maxStep = 0.25
                let recorded = try await harness.run(
                    until: { !(await Self.downgrades(harness)).isEmpty }, within: 1.5)
                #expect(recorded, "the death was recorded as the tier's")

                let status = await harness.detectorStatus()
                let downgrades = await Self.downgrades(harness)
                #expect(downgrades.count == 1, "\(downgrades)")
                #expect(downgrades.first?["permanence"] as? String == "transient")
                let reason = downgrades.first?["reason"] as? String ?? ""
                #expect(reason.contains("the channel exited 255"), "\(reason)")
                #expect(status["tier"] as? String == "sweep", "held below the helper")
                #expect(status["retryingHigherTierInSeconds"] != nil, "for the ladder's backoff")
                #expect(!Self.loggedSleepNotice(harness, ""), "nothing was put down to a sleep")
                let wake = await harness.manager.wakeReport()
                #expect(wake["sleepsSeenOnClocks"] as? Int == 0, "and no look saw one: \(wake)")

                ResilienceScenarios.changeTheServer(harness)
                harness.maxStep = 5
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "a helper that exited after a wall-clock step")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A step of the wall clock moves no interval

        /// A step of the wall clock moves no ladder hold. The wrapper gives up on the
        /// helper and the location sweeps for the ladder's 2 s; the Mac's wall clock
        /// then steps an hour forward, and the hold is still there with its own seconds
        /// left, and ends on them. A second death holds for 4 s, the wall clock steps
        /// two hours back, and the location is at the helper again within seconds rather
        /// than two hours.
        @Test func aStepOfTheWallClockMovesNoLadderHold() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.expireHelperWrappers()
                // Read inside the ladder's 2 s hold, in steps short enough not to pass it.
                harness.maxStep = 0.25
                let recorded = try await harness.run(
                    until: { !(await Self.downgrades(harness)).isEmpty }, within: 1.5)
                #expect(recorded, "the death was recorded")

                harness.jumpMacWallClock(by: 3600)
                let forward = await harness.detectorStatus()
                #expect(forward["tier"] as? String == "sweep", "an hour forward ended the hold")
                let left = forward["retryingHigherTierInSeconds"] as? Double ?? 0
                #expect(left > 0 && left <= 2, "the hold keeps its own 2 s: \(left) s left")
                let climbed = try await harness.run(
                    until: { await harness.helperIsRunning() }, within: 10)
                #expect(climbed, "and the location climbs back when they are up")

                harness.host.expireHelperWrappers()
                let held = try await harness.run(
                    until: { await harness.detectorStatus()["tier"] as? String == "sweep" },
                    within: 1.5)
                #expect(held, "the second death was recorded")
                harness.jumpMacWallClock(by: -7200)
                harness.maxStep = 1
                let back = try await harness.run(
                    until: { await harness.helperIsRunning() }, within: 10)
                #expect(back, "two hours back on the wall clock stretched the hold")

                ResilienceScenarios.changeTheServer(harness)
                harness.maxStep = 5
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "a wall-clock step and the ladder's hold")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A step of the wall clock moves neither the poll schedule nor the eviction loop.
        /// At the sweep tier a location the user has touched sweeps every minute; the
        /// Mac's wall clock stepping an hour back costs it no sweep, and the eviction pass
        /// still comes within its five minutes. Two hours forward do not end the touch's
        /// ten minutes, which end when ten minutes have passed.
        @Test func aStepOfTheWallClockMovesNoCadence() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let settled = try await harness.start()
                #expect(settled)
                try await harness.run(for: 10)
                let id = harness.location.id
                let evictor = try #require(await harness.manager.evictor(locationID: id))
                harness.manager.noteDomainTouched(id)
                let first = harness.host.sweepCount
                let swept = try await harness.run(
                    until: { harness.host.sweepCount > first }, within: 65)
                #expect(swept, "a touched location sweeps within the minute")

                harness.jumpMacWallClock(by: -3600)
                let afterBack = harness.host.sweepCount
                let again = try await harness.run(
                    until: { harness.host.sweepCount > afterBack }, within: 65)
                #expect(again, "an hour back on the wall clock put off the next sweep")
                let passBefore = await evictor.lastPass["at"] as? Double
                let wait = await evictor.secondsUntilNextPass()
                #expect(wait <= CacheEvictor.interval, "the next eviction pass is \(wait) s away")
                try await harness.run(for: wait + 5)
                let passAfter = await evictor.lastPass["at"] as? Double
                #expect(
                    passAfter != nil && passAfter != passBefore,
                    "the eviction pass ran on its five minutes")

                harness.manager.noteDomainTouched(id)
                try await harness.run(for: 1)
                harness.jumpMacWallClock(by: 7200)
                let forward = await harness.detectorStatus()
                #expect(forward["active"] as? Bool == true, "two hours forward ended the touch")
                #expect(
                    forward["intervalSeconds"] as? Double == PollSchedule.activeInterval,
                    "and with it the minute's cadence: \(forward["intervalSeconds"] ?? "?")")
                let afterForward = harness.host.sweepCount
                let still = try await harness.run(
                    until: { harness.host.sweepCount > afterForward }, within: 65)
                #expect(still, "the sweeps go on every minute")

                try await harness.run(for: PollSchedule.touchWindow)
                let idle = await harness.detectorStatus()
                #expect(idle["active"] as? Bool == false, "the ten minutes end on time")
                await Self.expectConverged(harness, "a wall-clock step and the cadence")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A step of the wall clock moves no permanent verdict's 30 minutes. A refusal
        /// about the server holds the location at the sweep for the connection, and an hour
        /// forward on the wall clock neither lifts it nor makes it decided again. Once the
        /// server is fixed, two hours back do not put the re-decision off: it comes at the
        /// 30 minutes, on the same connection.
        @Test func aStepOfTheWallClockMovesNoPermanentVerdict() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let attempts = harness.host.attempts.count
                Self.setCacheOwner(harness, uid: 4242)
                harness.host.killHelpers()
                try await harness.run(for: 60)
                #expect(await harness.detectorStatus()["tier"] as? String == "sweep")

                harness.jumpMacWallClock(by: 3600)
                try await harness.run(for: 120)
                let forward = await harness.detectorStatus()
                #expect(forward["tier"] as? String == "sweep", "still held")
                let permanent = await Self.downgrades(harness).filter {
                    $0["permanence"] as? String == "permanent"
                }
                #expect(
                    permanent.count == 1 && permanent.first?["count"] as? Int == 1,
                    "an hour forward lifted the verdict and it was made again: \(permanent)")
                let recheck = forward["permanentRecheckInSeconds"] as? Double ?? 0
                #expect(
                    recheck > 25 * 60 && recheck < 28 * 60,
                    "the re-decision is still most of 30 minutes away: \(recheck) s")

                Self.setCacheOwner(harness, uid: harness.host.uid)
                harness.jumpMacWallClock(by: -7200)
                try await harness.run(for: 22 * 60)
                let held = await harness.detectorStatus()["tier"] as? String
                #expect(held == "sweep", "held until the 30 minutes are up")
                try await harness.run(for: 8 * 60)
                #expect(
                    harness.host.attempts.count == attempts,
                    "the connection was never replaced, so only the expiry can have lifted it")
                await Self.expectConverged(harness, "a wall-clock step and a permanent verdict")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A step of the wall clock narrows no sweep window, which is the time since the
        /// last sweep's server stamp as the Mac measures it. The server changes just after
        /// a sweep, five minutes pass with no other, and the Mac's wall clock steps an
        /// hour back: the next sweep still reaches back over the five minutes and finds
        /// the change, rather than looking at the last minute alone and leaving it to the
        /// 30-minute insurance pass.
        @Test func aStepOfTheWallClockNarrowsNoSweepWindow() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let settled = try await harness.start()
                #expect(settled)
                try await harness.run(for: 10)
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                // The scenario runs the cycles, so the two sweeps are exactly these two.
                await detector.setPaused(true)
                try await harness.perform("a sweep that stores its server stamp") {
                    _ = await detector.runCycle()
                }
                ResilienceScenarios.changeTheServer(harness)
                try await harness.run(for: 300)
                #expect(await harness.indexRow("during-outage.txt") == nil, "not swept yet")

                harness.jumpMacWallClock(by: -3600)
                let sweeps = harness.host.sweepCount
                try await harness.perform("the next sweep") { _ = await detector.runCycle() }
                #expect(harness.host.sweepCount == sweeps + 1)
                #expect(
                    await harness.indexRow("during-outage.txt") != nil,
                    "an hour back on the wall clock narrowed the window to its last minute")
                #expect(await harness.indexRow("old.txt") == nil, "and the deletion")

                await detector.setPaused(false)
                try await harness.run(for: 120)
                await Self.expectConverged(harness, "a wall-clock step and the sweep window")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: The sweep's window across an agent restart and a reboot

        /// `docs` opened in Finder, so it is a root of its own, and a sweep on the paused
        /// detector, so the stamp it stores is the scenario's. Then the change the next
        /// window has to reach back for, five minutes before the next sweep. It is made in
        /// `docs` and not in the location root, because every agent start writes and
        /// removes the rename probe's two files in the root, and a sweep of any window
        /// then reports the root and lists it.
        private static func storeAStampAndChangeTheServer(
            _ harness: ResilienceHarness, _ what: String
        ) async throws {
            let runtime = try await harness.currentRuntime()
            let docs = try await runtime.identifier(forPath: "docs").identifier
            try await harness.perform("opening docs in Finder") {
                _ = try await runtime.enumerateItems(container: docs, pageToken: nil)
            }
            let detector = try #require(
                await harness.manager.detector(locationID: harness.location.id))
            await detector.setPaused(true)
            try await harness.perform("a sweep that stores its server stamp") {
                _ = await detector.runCycle()
            }
            harness.host.writeFile("docs/c.txt", text: "charlie\n")
            harness.host.delete("docs/b.txt")
            try await harness.run(for: 300)
            #expect(await harness.indexRow("docs/c.txt") == nil, "\(what): not swept yet")
        }

        /// What the first sweep after the agent comes back has to have found.
        private static func expectTheChangeSwept(
            _ harness: ResilienceHarness, _ what: String
        ) async {
            #expect(await harness.indexRow("docs/c.txt") != nil, "\(what): the new file")
            #expect(await harness.indexRow("docs/b.txt") == nil, "\(what): and the deletion")
        }

        /// Runs until the new agent's first sweep has run and been applied. A new agent's
        /// first cycle is due at once, whatever the clock that counts sleep reads, so the
        /// sweep comes within seconds of the agent being up.
        private static func runTheFirstSweep(_ harness: ResilienceHarness, after sweeps: Int)
            async throws -> Bool
        {
            let swept = try await harness.run(
                until: { harness.host.sweepCount > sweeps }, within: 30)
            try await harness.run(for: 5)
            return swept
        }

        /// The sweep's window after an agent restart. The window is the time since the last
        /// sweep's server stamp, and the index keeps that moment on the clock that counts
        /// sleep as well as the wall clock, with the boot it was read in, so the next run
        /// of the agent measures it on the same clock as the run that stored it. The server
        /// changes just after a sweep, five minutes pass, the Mac's wall clock steps an
        /// hour back and the agent restarts: its first sweep still reaches back over the
        /// five minutes, rather than looking at the last minute alone.
        @Test func aStepOfTheWallClockAcrossARestartNarrowsNoSweepWindow() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let settled = try await harness.start()
                #expect(settled)
                try await harness.run(for: 10)
                try await Self.storeAStampAndChangeTheServer(harness, "across a restart")

                harness.jumpMacWallClock(by: -3600)
                let sweeps = harness.host.sweepCount
                try await harness.restartAgent()
                let swept = try await Self.runTheFirstSweep(harness, after: sweeps)
                #expect(swept, "the restarted agent sweeps")
                await Self.expectTheChangeSwept(
                    harness, "an hour back on the wall clock across the restart")

                try await harness.run(for: 120)
                await Self.expectConverged(harness, "the sweep window across a restart")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The same window across a reboot. The clock that counts sleep starts again at
        /// boot, so a reading stored before one cannot be subtracted from one taken after
        /// it, and the window is measured on the wall clock instead: the Mac is off for
        /// two minutes, and the first sweep after the reboot reaches back over those and
        /// the five before them. Subtracting one reading from the other regardless
        /// measures nothing real: here it is negative, and the window stays at its
        /// one-minute floor. The agent comes up 30 s after the boot, and its first cycle
        /// runs at once all the same, rather than when the boot is ten minutes old.
        @Test func acrossARebootTheWallClockMeasuresTheSweepWindow() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let settled = try await harness.start()
                #expect(settled)
                try await harness.run(for: 10)
                try await Self.storeAStampAndChangeTheServer(harness, "across a reboot")

                let sweeps = harness.host.sweepCount
                try await harness.rebootMac(downFor: 120)
                let swept = try await Self.runTheFirstSweep(harness, after: sweeps)
                #expect(swept, "the agent sweeps as soon as it is up after the reboot")
                await Self.expectTheChangeSwept(harness, "across the reboot")

                try await harness.run(for: 120)
                await Self.expectConverged(harness, "the sweep window across a reboot")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: The guard's re-checks across steps of the wall clock and a restart

        /// The held rows, by path, as `debug held` gives them.
        private static func held(_ harness: ResilienceHarness) async throws -> [String: [String: Any]] {
            let runtime = try await harness.currentRuntime()
            var out: [String: [String: Any]] = [:]
            for row in try await runtime.heldReport() { out[row["path"] as? String ?? ""] = row }
            return out
        }

        /// The mass-deletion guard's two re-checks are 5 and 30 minutes after the
        /// deletions were first held, on the clock that counts sleep, and the `held` rows
        /// keep that moment across an agent restart. Twenty of thirty files in a directory
        /// go from the server and the guard holds them. The Mac's wall clock then steps an
        /// hour forward, which on the wall clock would make both re-checks overdue and
        /// apply the deletions at the next cycle: nothing is applied, and the re-check
        /// stays five minutes away. It runs at five minutes, the agent restarts, the wall
        /// clock steps two hours back, and the deletions are applied at thirty minutes,
        /// not two hours later.
        @Test func aStepOfTheWallClockMovesNoReCheckOfAHeldDeletion() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let settled = try await harness.start()
                #expect(settled)
                harness.host.makeDirectory("bulk")
                for index in 0 ..< 30 { harness.host.writeFile("bulk/f\(index).txt", text: "\(index)\n") }
                let runtime = try await harness.currentRuntime()
                try await harness.perform("listing the root and opening bulk in Finder") {
                    _ = try await runtime.enumerateItems(
                        container: IndexWriter.rootIdentifier, pageToken: nil)
                    let bulk = try await runtime.identifier(forPath: "bulk").identifier
                    _ = try await runtime.enumerateItems(container: bulk, pageToken: nil)
                }
                #expect(await harness.indexRow("bulk/f0.txt") != nil)
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                await detector.setPaused(true)

                for index in 0 ..< 20 { harness.host.delete("bulk/f\(index).txt") }
                try await harness.run(for: 10)
                try await harness.perform("the cycle that holds them") { _ = await detector.runCycle() }
                var rows = try await Self.held(harness)
                #expect(rows.count == 20, "the guard holds the twenty")
                let firstMissing = try #require(rows["bulk/f0.txt"]?["firstMissing"] as? Double)
                let firstAbsence = harness.clock.continuousTime()

                harness.jumpMacWallClock(by: 3600)
                try await harness.run(for: 60)
                try await harness.perform("a cycle an hour later on the wall clock") {
                    _ = await detector.runCycle()
                }
                rows = try await Self.held(harness)
                #expect(rows.count == 20, "an hour forward on the wall clock applied the deletions")
                #expect(rows["bulk/f0.txt"]?["checks"] as? Int64 == 0, "and ran a re-check early")
                #expect(await harness.indexRow("bulk/f0.txt") != nil)
                // `status` places both on the wall clock as it reads now: an hour later than
                // they were, and the re-check still five minutes after the first absence.
                let placed = rows["bulk/f0.txt"]?["firstMissing"] as? Double ?? 0
                let recheck = rows["bulk/f0.txt"]?["recheckAt"] as? Double ?? 0
                #expect(abs(placed - (firstMissing + 3600)) < 0.001, "\(placed)")
                #expect(
                    abs(recheck - (placed + MassDeletionGuard.firstRecheck)) < 0.001,
                    "\(recheck)")

                try await harness.run(for: MassDeletionGuard.firstRecheck - 60)
                try await harness.perform("the first re-check") { _ = await detector.runCycle() }
                rows = try await Self.held(harness)
                #expect(rows.count == 20, "one re-check is not two")
                #expect(rows["bulk/f0.txt"]?["checks"] as? Int64 == 1, "the first re-check ran")

                try await harness.restartAgent()
                harness.jumpMacWallClock(by: -7200)
                let applied = try await harness.run(
                    until: { await harness.indexRow("bulk/f0.txt") == nil },
                    within: MassDeletionGuard.secondRecheck + PollSchedule.idleInterval)
                #expect(applied, "two hours back on the wall clock held the deletions")
                let elapsed = harness.clock.continuousTime() - firstAbsence
                #expect(
                    elapsed >= MassDeletionGuard.secondRecheck,
                    "applied \(Int(elapsed)) s after the first absence, before the second re-check")
                #expect(try await Self.held(harness).isEmpty)

                try await harness.run(for: 120)
                await Self.expectConverged(harness, "a wall-clock step and the guard's re-checks")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A read's deadline across a sleep

        /// A read's deadline counts the time asleep. A sweep hangs in `find` - an NFS mount
        /// under the root stopped answering - and a minute into it the Mac sleeps for an
        /// hour with no power message, over a connection that is left as it was. The
        /// sweep's 300 s ran out while the Mac slept, so its read gives up at the wake, and
        /// the next cycle finds what the server changed meanwhile. A read on uptime would
        /// owe the last four minutes of its 300 s of time awake first.
        @Test func aHungSweepGivesUpAtTheWakeFromASleepThatOutlastedIt() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let settled = try await harness.start()
                #expect(settled)
                harness.host.stallScript(.sweep, count: 1)
                let hung = try await ResilienceScenarios.runUntilOpen(.sweep, harness, within: 180)
                #expect(hung, "no sweep started")
                try await harness.run(for: 60)

                harness.sleepUnannounced(for: 3600)
                harness.host.writeFile("while-asleep.txt", text: "written while the Mac slept\n")
                let caught = try await harness.run(
                    until: { await harness.indexRow("while-asleep.txt") != nil }, within: 120)
                #expect(caught, "the hung sweep's read outlived the wake")

                try await harness.run(for: 120)
                await Self.expectConverged(harness, "a hung sweep across a sleep")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A step of the wall clock reorders no root

        /// The paths the index holds a `viewed` reason for.
        private static func viewedPaths(_ harness: ResilienceHarness) async throws -> Set<String> {
            var out: Set<String> = []
            for row in try await harness.currentRuntime().dumpRoots()
            where row.reason == RootReason.viewed.rawValue {
                out.insert(String(decoding: row.path, as: UTF8.self))
            }
            return out
        }

        /// Opens each folder as Finder does the first time, which makes it a `viewed` root,
        /// and then refreshes the root set as a cycle does, which applies the cap.
        private static func open(_ paths: [String], _ harness: ResilienceHarness) async throws {
            let runtime = try await harness.currentRuntime()
            try await harness.perform("opening \(paths.count) folder(s)") {
                for path in paths {
                    let identifier = try await runtime.identifier(forPath: path).identifier
                    _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
                }
                _ = try await runtime.refreshRootSet(materializedIdentifiers: nil)
            }
        }

        /// A step of the wall clock and the `viewed` cap. 256 folders are open,
        /// the location root the first of them, and the Mac's wall clock steps a
        /// day back: the folder opened next is the newest of 257, so the cap takes
        /// the location root's `viewed` reason and keeps the new folder. After an
        /// agent restart the next folder opened takes `v`, the next oldest, and
        /// after a reboot and two more days back on the wall clock the next takes
        /// `v/d000`. An order read off the wall clock would evict each new folder
        /// as it was opened.
        @Test func aStepOfTheWallClockEvictsNoNewerViewedFolder() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let folders = (0 ..< 256).map { String(format: "v/d%03d", $0) }
                harness.host.makeDirectory("v")
                for folder in folders + ["v/later"] { harness.host.makeDirectory(folder) }
                try await harness.start()
                // The location root is open already; `v` and 254 of its folders make 256.
                try await Self.open(["v"] + folders.prefix(254), harness)
                let full = try await Self.viewedPaths(harness)
                #expect(full.count == RootSet.viewedCap, "\(full.count) folders open")

                harness.jumpMacWallClock(by: -86400)
                try await Self.open([folders[254]], harness)
                var viewed = try await Self.viewedPaths(harness)
                #expect(viewed.contains(folders[254]), "a day back evicted the newest folder")
                #expect(!viewed.contains(""), "the cap takes the least recently opened")
                #expect(viewed.count == RootSet.viewedCap)

                try await harness.restartAgent()
                try await Self.open([folders[255]], harness)
                viewed = try await Self.viewedPaths(harness)
                #expect(
                    viewed.isSuperset(of: [folders[254], folders[255]]),
                    "after a restart the order runs on")
                #expect(!viewed.contains("v"), "and the next oldest goes")

                try await harness.rebootMac(downFor: 600)
                harness.jumpMacWallClock(by: -2 * 86400)
                try await Self.open(["v/later"], harness)
                viewed = try await Self.viewedPaths(harness)
                #expect(
                    viewed.isSuperset(of: [folders[254], folders[255], "v/later"]),
                    "after a reboot the order runs on")
                #expect(!viewed.contains(folders[0]), "and the next oldest goes")
                #expect(viewed.count == RootSet.viewedCap)
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A step of the wall clock and the tier 0 rotation. Seventy folders hold cached
        /// files and nothing else, so a cycle lists 64 of them and any two cycles in a row
        /// list all seventy. The Mac's wall clock steps a day back after the first cycle;
        /// the agent restarts; the Mac reboots and the wall clock steps two more days back.
        /// After each, the next two cycles still list every one of the seventy. An order
        /// read off the wall clock puts the folders listed after the step at the front,
        /// lists them again cycle after cycle, and leaves six folders unlisted for a day.
        @Test func aStepOfTheWallClockStarvesNoRotatingFolder() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let folders = (0 ..< 70).map { String(format: "m/d%02d", $0) }
                harness.host.makeDirectory("m")
                for folder in folders { harness.host.makeDirectory(folder) }
                try await harness.start()
                try await Self.open(["m"], harness)
                let all = Set(folders)

                // Only the cycles run here list anything, and the system reports the seventy
                // folders materialized, which makes them `materialized` roots and nothing else.
                func prepare() async throws -> LocationRuntime {
                    let runtime = try await harness.currentRuntime()
                    let detector = try #require(
                        await harness.manager.detector(locationID: harness.location.id))
                    await detector.setPaused(true)
                    var cached = [try await runtime.identifier(forPath: "README.txt").identifier]
                    for folder in folders {
                        cached.append(try await runtime.identifier(forPath: folder).identifier)
                    }
                    harness.replica.setMaterialized(cached, locationID: harness.location.id)
                    _ = try await runtime.refreshRootSet(materializedIdentifiers: cached)
                    return runtime
                }
                // One tier 0 cycle, answering which of the seventy it listed.
                func cycle(_ runtime: LocationRuntime) async throws -> Set<String> {
                    let listed = try await runtime.currentRootSet().tier0Cycle()
                        .map { String(decoding: $0, as: UTF8.self) }
                    _ = try await harness.perform("a tier 0 cycle") {
                        _ = await runtime.runPollCycle(fullSweep: false)
                        return true
                    }
                    return Set(listed).intersection(all)
                }
                func twoCycles(_ runtime: LocationRuntime) async throws -> Set<String> {
                    try await cycle(runtime).union(try await cycle(runtime))
                }

                var runtime = try await prepare()
                #expect(try await runtime.currentRootSet().rotationPeriod() == 2)
                let first = try await cycle(runtime)
                #expect(first.count == RootSet.materializedPerCycle, "\(first.count) listed")

                harness.jumpMacWallClock(by: -86400)
                var listed = try await twoCycles(runtime)
                #expect(
                    listed == all,
                    "a day back on the wall clock left \(all.subtracting(listed).sorted()) unlisted")

                try await harness.restartAgent()
                runtime = try await prepare()
                listed = try await twoCycles(runtime)
                #expect(
                    listed == all,
                    "after a restart \(all.subtracting(listed).sorted()) went unlisted")

                try await harness.rebootMac(downFor: 600)
                harness.jumpMacWallClock(by: -2 * 86400)
                runtime = try await prepare()
                listed = try await twoCycles(runtime)
                #expect(
                    listed == all,
                    "after a reboot \(all.subtracting(listed).sorted()) went unlisted")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A wake-up between the loop's look and its sleep

        /// A wake-up between the loop's look and its sleep is kept. Something that wakes
        /// the loop - a hold the ladder records when a helper dies, a cycle asked for -
        /// either lands before the loop looks at its schedule, which then reads it, or ends
        /// the sleep that follows the look. Nothing may land between the two: there it is
        /// in neither, and the loop sleeps out an interval it no longer owes, a minute
        /// where a helper's hold is 4 s. Each round asks a fresh, paused loop for a cycle a
        /// different number of scheduler turns after starting it, which walks the request
        /// across the loop's first look and sleep, and the cycle must run with the clock
        /// where it is.
        @Test func aWakeUpBetweenTheLoopsLookAndItsSleepIsKept() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let runtime = try harness.makeRuntime(
                location: location, transport: FakeTransport(root: "/srv/fake"))
            try await runtime.start()

            for round in 0 ..< 1200 {
                let detector = ChangeDetector(
                    locationID: location.id, runtime: runtime, location: location,
                    capabilities: ChangeDetectionLadder.ServerCapabilities(),
                    environment: harness.environment)
                // Paused, the loop's first look finds five seconds to sleep.
                await detector.setPaused(true)
                await detector.start()
                for _ in 0 ..< round % 60 { await Task.yield() }
                await detector.resumeWithACycleNow()
                await harness.settle(timeoutSeconds: 5) {
                    (await detector.status()["cycles"] as? Int ?? 0) > 0
                }
                let cycles = await detector.status()["cycles"] as? Int ?? 0
                await detector.stop()
                #expect(cycles > 0, "round \(round): the loop slept through the request")
                guard cycles > 0 else { break }
            }
        }

        // MARK: One stream per connection

        /// The master killed abruptly, twenty times over. The reconnect and the cycle
        /// that climbs back from the stream's death both want a helper, and exactly one
        /// may run: a second stream holds an exec session on the server for nothing.
        @Test func neverLeavesTwoHelpersOnOneConnection() async throws {
            for round in 1 ... 20 {
                let harness = try ResilienceHarness()
                do {
                    try await harness.start()
                    try await harness.run(for: 10)
                    harness.host.severConnections()
                    ResilienceScenarios.changeTheServer(harness)
                    try await harness.run(for: 180)
                    await Self.expectConverged(harness, "a killed master, round \(round)")
                } catch {
                    Issue.record(error, "a killed master, round \(round)")
                }
                await harness.tearDown()
            }
        }

        // MARK: A stream that goes silent

        /// A helper whose channel stops carrying anything at all - no events, no
        /// heartbeats - while the connection and its other channels are fine. The helper
        /// writes a heartbeat every 15 s, so 60 s of silence is a dead stream: it is torn
        /// down as a transient failure and a new one is started.
        @Test func aSilentHelperStreamIsDeclaredDeadAndReplaced() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.freezeHelpers()
                ResilienceScenarios.changeTheServer(harness)
                try await harness.run(for: 180)
                let reasons = await Self.downgrades(harness).compactMap { $0["reason"] as? String }
                #expect(
                    reasons.contains { $0.contains("went silent") },
                    "the watchdog is what ended the stream: \(reasons)")
                await Self.expectConverged(harness, "silent helper")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A new root set - a folder opened in Finder - makes the helper walk every root
        /// again, and on a large tree an older helper says nothing until the walk is done:
        /// here 100 s with no event and no heartbeat. Silence that long is not death while
        /// a walk the agent asked for may be running, and the stream is not torn down.
        @Test func aHelperSilentWhileItWalksANewRootSetIsNotKilled() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let starts = harness.host.helperStarts
                harness.host.helperRootsWalkSeconds = 100
                let runtime = try await harness.currentRuntime()
                let docs = try await runtime.identifier(forPath: "docs").identifier
                try await harness.perform("opening docs in Finder") {
                    _ = try await runtime.enumerateItems(container: docs, pageToken: nil)
                }
                ResilienceScenarios.changeTheServer(harness)
                try await harness.run(for: 240)
                let reasons = await Self.downgrades(harness).compactMap { $0["reason"] as? String }
                #expect(reasons.isEmpty, "the stream was ended during the walk: \(reasons)")
                #expect(harness.host.helperStarts == starts, "the helper was restarted")
                harness.host.helperRootsWalkSeconds = 0
                await Self.expectConverged(harness, "a silent re-walk")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: Permanent verdicts last for the connection

        /// Takes the helper's directory away from the account, or gives it back: the one
        /// refusal the deployment makes on a live connection that is about the server.
        private static func setCacheOwner(_ harness: ResilienceHarness, uid: UInt32) {
            var taken = harness.host.sftp.detachTree(harness.host.cacheDirectory)
            let key = harness.host.sftp.absolute(harness.host.cacheDirectory)
            taken[key]?.uid = uid
            harness.host.sftp.attachTree(taken)
        }

        /// A permanent refusal on a connection that stays up for hours is re-decided every
        /// 30 minutes rather than held for the session: a directory someone else owned is
        /// a fact about the server, and facts about a server change.
        @Test func aPermanentVerdictExpiresAfterThirtyMinutes() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                let attempts = harness.host.attempts.count
                Self.setCacheOwner(harness, uid: 4242)
                harness.host.killHelpers()
                try await harness.run(for: 60)
                let status = await harness.detectorStatus()
                #expect(status["tier"] as? String == "sweep")
                let permanent = await Self.downgrades(harness).filter {
                    $0["permanence"] as? String == "permanent"
                }
                #expect(permanent.count == 1, "the refusal is a verdict: \(permanent)")

                Self.setCacheOwner(harness, uid: harness.host.uid)
                try await harness.run(for: 25 * 60)
                let held = await harness.detectorStatus()["tier"] as? String
                #expect(held == "sweep", "held for the connection until the 30 minutes are up")
                try await harness.run(for: 6 * 60)
                #expect(
                    harness.host.attempts.count == attempts,
                    "the connection was never replaced, so only the expiry can have lifted it")
                await Self.expectConverged(harness, "permanent verdict, expired")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The same verdict, lifted by the next connection instead: its probe and its
        /// deployment decide again.
        @Test func aPermanentVerdictIsReDecidedByTheNextConnection() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                Self.setCacheOwner(harness, uid: 4242)
                harness.host.killHelpers()
                try await harness.run(for: 60)
                let refused = await harness.detectorStatus()["tier"] as? String
                #expect(refused == "sweep")
                Self.setCacheOwner(harness, uid: harness.host.uid)
                harness.host.severConnections()
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "permanent verdict, new connection")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A sweep that times out

        /// A sweep that times out, at tier 2: the reconnect's full sweep hangs on the
        /// server (a `find` stuck on an NFS mount) and times out, while the helper
        /// cannot start either. Neither costs the location anything once both are well:
        /// a sweep failure is a note on that cycle, never a verdict and never the
        /// helper tier.
        @Test func aSweepTimeoutAtTheHelperTierIsOnlyACycleNote() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.stallScript(.sweep)
                harness.host.helperNeverReady = true
                harness.host.severConnections()
                ResilienceScenarios.changeTheServer(harness)
                try await harness.run(for: 1000)
                let during = await Self.downgrades(harness)
                #expect(
                    during.allSatisfy { $0["permanence"] as? String == "transient" },
                    "a sweep timeout is not a verdict: \(during)")
                harness.host.clearScriptStalls()
                harness.host.helperNeverReady = false
                try await harness.run(for: 240)
                await Self.expectConverged(harness, "a sweep timeout at tier 2")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A sweep that times out, at tier 1, for hours: a `find` stuck on a hung NFS
        /// mount under a root, every time. Each timeout is a note on its cycle and never a
        /// verdict, but the sweep backs off: one paced interval after the first, doubling
        /// to 30 minutes, with those cycles polling instead. The first sweep that
        /// completes ends the backoff.
        @Test func aSweepThatAlwaysTimesOutBacksOff() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let settled = try await harness.start()
                #expect(settled)
                try await harness.run(for: 10)
                let before = harness.host.sweepsStarted
                harness.host.stallScript(.sweep)
                harness.maxStep = 10
                try await harness.run(for: 3 * 3600)
                let sweeps = harness.host.sweepsStarted - before
                // At a fixed 900 s pace - the 300 s timeout times three - three hours is
                // twelve sweeps; the backoff makes it six or fewer.
                #expect(sweeps <= 7, "\(sweeps) sweeps in three hours of timeouts")
                let downgrades = await Self.downgrades(harness)
                #expect(
                    downgrades.allSatisfy { $0["permanence"] as? String == "transient" },
                    "a sweep timeout is not a verdict: \(downgrades)")
                harness.host.clearScriptStalls()
                harness.host.resumeStalledScripts()
                ResilienceScenarios.changeTheServer(harness)
                try await harness.run(for: SweepTimeoutBackoff.capSeconds + 300)
                harness.maxStep = 5
                try await harness.run(for: 60)
                await Self.expectConverged(harness, "a sweep that always times out at tier 1")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A full sweep that cannot run beside a running helper

        /// The helper is running, and the full sweep a cycle owes to a request cannot
        /// open its exec channel. That costs the cycle a listing of every root at tier 0
        /// and nothing more: no downgrade, no hold, the same helper still running. The
        /// cycle's note names the sweep by what asked for it and the failure in the
        /// error's own words, and the agent logs it, which is where a user reading
        /// `sshdrive logs` finds it.
        @Test func aFullSweepThatCannotRunBesideTheHelperNamesItsReason() async throws {
            let harness = try ResilienceHarness()
            let capture = LogCapture()
            capture.install()
            defer { capture.uninstall() }
            do {
                try await harness.start()
                try await harness.run(for: 10)
                #expect(await harness.helperIsRunning(), "tier 2 is up")
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                let starts = harness.host.helperStarts
                let sweeps = harness.host.sweepCount

                harness.host.refuseExec(.sessionLimit, count: 1)
                await detector.requestFullSweep(reason: "network up")
                // The stream's own request may still be waiting for a cycle, and the cycle
                // that answers this one answers it too.
                let answered = try await harness.run(
                    until: {
                        let last = await harness.detectorStatus()["lastCycle"] as? [String: Any]
                        return (last?["reason"] as? String)?.contains("network up") == true
                    },
                    within: PollSchedule.idleInterval + 60)
                #expect(answered, "a cycle took the request")

                let status = await harness.detectorStatus()
                let last = status["lastCycle"] as? [String: Any] ?? [:]
                let reason = last["reason"] as? String ?? ""
                let note = last["note"] as? String ?? ""
                #expect(
                    note.hasPrefix("the full sweep (\(reason)) could not run: no exec channel"),
                    "the note names what asked for the sweep: \(last)")
                #expect(
                    note == note.trimmingCharacters(in: .whitespacesAndNewlines),
                    "without ssh's CRLF: \(note.debugDescription)")
                #expect(last["full"] as? Bool == true, "\(last)")
                #expect(last["tier"] as? String == "helper", "\(last)")
                #expect(harness.host.sweepCount == sweeps, "no sweep ran")
                #expect(await Self.downgrades(harness).isEmpty, "not a tier failure")
                #expect(status["retryingHigherTierInSeconds"] == nil, "no hold")
                #expect(await harness.helperIsRunning())
                #expect(harness.host.helperStarts == starts, "the same helper")
                // On Darwin `Log.*` is `os.Logger`, whose lines never reach a capture
                // (`Logging/LogCapture.swift`), so this half is the Linux build's.
                #if !canImport(os)
                    let lines = capture.messages(category: Log.Category.agent)
                    #expect(
                        lines.contains { $0.contains(note) && !note.isEmpty },
                        "\(lines.filter { $0.contains("full sweep") })")
                #endif

                // The refusal was one channel's: the next full sweep runs.
                await detector.requestFullSweep(reason: "reconnect")
                let swept = try await harness.run(
                    until: { harness.host.sweepCount > sweeps },
                    within: PollSchedule.idleInterval + 60)
                #expect(swept, "the next full sweep runs")
                await Self.expectConverged(harness, "a full sweep beside the helper")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: The connection going during tier 2's own work

        /// The connection drops in the middle of the helper's upload, leaving a temp file
        /// behind. The failed deployment belongs to a connection that is gone and costs
        /// nothing; the next connection uploads again.
        @Test func aDropMidUploadIsNotAVerdict() async throws {
            let harness = try ResilienceHarness()
            do {
                harness.host.sever(
                    when: .treeChange(pathContaining: "/.cache/sshdrive/.sshdrive-upload-"))
                try await harness.start(within: 200)
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "a drop mid-upload")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The connection drops while the reconnect is deploying the helper.
        @Test func aDropDuringTheDeploymentIsNotAVerdict() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.sever(when: .scriptOpened(.interrogate))
                harness.host.severConnections()
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "a drop during the deployment")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The location root stops resolving for a minute after a reconnect (an autofs
        /// mount, a locked dataset). The helper cannot start without its root; that is a
        /// hold of seconds, not a wait for the next idle cycle.
        @Test func aRootMissingForAWhileHoldsTheHelperBriefly() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.hideRoot()
                harness.host.severConnections()
                try await harness.run(for: 60)
                harness.host.restoreRoot()
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "a root missing after a reconnect")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A pinned item is watched through its parent, at the helper and the sweep

        /// At tier 2, a pinned file and a pinned directory, two levels down in a directory
        /// nothing else watches. The helper watches the directory each one sits in, one
        /// level deep, so the file's edit and both deletions on the server arrive as
        /// events, with no sweep, and each deletion takes its pin and its roots with it.
        /// The pinned directory's own deletion is reported there, as a `delete`: its own
        /// watch writes `root_gone` only where nothing watches its parent.
        @Test func theHelperWatchesPinnedItemsThroughTheirParents() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await Self.pinnedItemsAreWatchedThroughTheirParents(
                    harness, at: .helper, within: 10)
                await Self.expectConverged(harness, "pinned items at tier 2")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// At tier 1, the same on a server this build carries no helper for. The shallow
        /// `find` of each parent reports the edited file, and the parent itself once a
        /// deletion has moved its ctime. A `find` of a root that has gone prints nothing
        /// at all, and the parents are too deep for the location root's own shallow
        /// `find` to report.
        @Test func theSweepWatchesPinnedItemsThroughTheirParents() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                try await Self.pinnedItemsAreWatchedThroughTheirParents(
                    harness, at: .sweep, within: 700)
                await Self.expectConverged(harness, "pinned items at tier 1")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// Pins `work/notes/todo.txt` and `work/projects/app`, which nothing has listed,
        /// lets the next cycle hand the tier the new root set, edits the file on the
        /// server, and deletes both.
        private static func pinnedItemsAreWatchedThroughTheirParents(
            _ harness: ResilienceHarness, at tier: ChangeDetectionLadder.Tier,
            within seconds: Double,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let file = "work/notes/todo.txt"
            let directory = "work/projects/app"
            for path in ["work", "work/notes", "work/projects", directory] {
                harness.host.makeDirectory(path)
            }
            harness.host.writeFile(file, text: "first\n")
            harness.host.writeFile(directory + "/main.c", text: "int main(void) { return 0; }\n")
            let base = harness.base
            for path in [file, directory] {
                _ = try await harness.perform("sshdrive pin nas \(path)") {
                    _ = try await base.control("pin", ["name": "nas", "path": path])
                }
            }
            let runtime = try await harness.currentRuntime()
            let roots = try await runtime.currentRootSet().sweepRoots()
            #expect(
                Set(roots.shallow).isSuperset(of: [Data("work/notes".utf8), Data("work/projects".utf8)]),
                "the directory each pinned item is in is a shallow root: \(roots.shallow)",
                sourceLocation: sourceLocation)
            #expect(
                roots.recursive == [Data(directory.utf8)],
                "only the pinned directory is a recursive root",
                sourceLocation: sourceLocation)
            try await harness.run(for: 70)

            let sweeps = harness.host.sweepCount
            let edited = "second, edited on the server\n"
            harness.host.writeFile(file, text: edited)
            let seen = try await harness.run(
                until: { await harness.indexRow(file)?.size == Int64(edited.utf8.count) },
                within: seconds)
            #expect(seen, "tier \(tier.rawValue) saw the edit", sourceLocation: sourceLocation)

            for path in [file, directory] {
                harness.host.delete(path)
                let gone = try await harness.run(
                    until: { await harness.indexRow(path) == nil }, within: seconds)
                #expect(
                    gone, "tier \(tier.rawValue) saw \(path) deleted",
                    sourceLocation: sourceLocation)
            }
            #expect(
                await harness.detectorStatus()["tier"] as? String == tier.rawValue,
                "at the tier the scenario is about", sourceLocation: sourceLocation)
            if tier == .helper {
                #expect(
                    harness.host.sweepCount == sweeps, "with no sweep",
                    sourceLocation: sourceLocation)
                #expect(
                    harness.host.helperEvents.contains("delete \(directory)")
                        && !harness.host.helperEvents.contains { $0.hasPrefix("root_gone") },
                    "the parent's watch reported the pinned directory: \(harness.host.helperEvents)",
                    sourceLocation: sourceLocation)
            }
            #expect(
                try await runtime.pinMarkers().pinRoots.isEmpty, "the pins went with them",
                sourceLocation: sourceLocation)
            let left = Set(try await runtime.currentRootSet().entries.map(\.path))
            #expect(
                left.isDisjoint(with: [
                    Data("work/notes".utf8), Data("work/projects".utf8), Data(directory.utf8),
                ]),
                "and so did their roots", sourceLocation: sourceLocation)
        }

        // MARK: An exclusion at the helper

        /// A pinned `media` with `media/raw` excluded, at tier 2. The helper is sent the
        /// exclusion in the index's spelling, which is the spelling of its roots and of its
        /// events, and the line is byte for byte the one `helper/src/main.rs` feeds the
        /// real helper. A write two levels inside the exclusion then produces no event and
        /// leaves its row as it was, and a write beside it in the pinned directory arrives
        /// with no sweep. A directory inside the exclusion that is a root for its own
        /// reason - the one a re-pinned file sits in - is still watched: the exclusion
        /// prunes the pin's walk and nothing else.
        @Test func theHelperPrunesAnExcludedSubtree() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                let host = harness.host
                for path in ["media", "media/raw", "media/raw/2023", "media/raw/2024"] {
                    host.makeDirectory(path)
                }
                host.writeFile("media/notes.txt", text: "first\n")
                host.writeFile("media/raw/2023/clip.mov", text: "take one\n")
                host.writeFile("media/raw/2024/keep.mov", text: "take two\n")
                let base = harness.base
                for (command, path) in [("pin", "media"), ("unpin", "media/raw")] {
                    _ = try await harness.perform("sshdrive \(command) nas \(path)") {
                        _ = try await base.control(command, ["name": "nas", "path": path])
                    }
                }
                let runtime = try await harness.currentRuntime()
                #expect(
                    try await runtime.pinMarkers().prunedExclusions() == [Data("media/raw".utf8)],
                    "the unpin inside the pin is an exclusion")
                // Rows for everything, listed the way a cycle lists, which makes none of
                // these directories a root.
                try await harness.perform("listing media") {
                    for path in ["media", "media/raw", "media/raw/2023", "media/raw/2024"] {
                        _ = await runtime.listOne(Data(path.utf8))
                    }
                }
                let sent = try await harness.run(
                    until: { Self.lastRootsLine(host).contains(#""recursive":["media"]"#) },
                    within: 130)
                #expect(sent, "the next cycle sent the helper the pin")
                #expect(
                    Self.lastRootsLine(host)
                        == #"{"excluded":["media\/raw"],"op":"roots","recursive":["media"],"shallow":[""]}"#
                        + "\n",
                    "the root set the helper was sent")

                var sweeps = host.sweepCount
                let clip = await harness.indexRow("media/raw/2023/clip.mov")
                #expect(clip != nil, "the file inside the exclusion has a row")
                host.writeFile("media/raw/2023/clip.mov", text: "take one, edited on the server\n")
                let notes = "second, edited on the server\n"
                host.writeFile("media/notes.txt", text: notes)
                let seen = try await harness.run(
                    until: { await harness.indexRow("media/notes.txt")?.size == Int64(notes.utf8.count) },
                    within: 10)
                #expect(seen, "the write beside the exclusion arrived")
                #expect(host.sweepCount == sweeps, "as an event, with no sweep")
                #expect(
                    !host.helperEvents.contains { $0.contains("media/raw/2023") },
                    "no event from inside the exclusion: \(host.helperEvents)")
                #expect(
                    await harness.indexRow("media/raw/2023/clip.mov")?.metadataVersion
                        == clip?.metadataVersion,
                    "and its row as it was")

                let kept = "media/raw/2024/keep.mov"
                _ = try await harness.perform("sshdrive pin nas \(kept)") {
                    _ = try await base.control("pin", ["name": "nas", "path": kept])
                }
                #expect(
                    try await runtime.currentRootSet().sweepRoots().shallow
                        .contains(Data("media/raw/2024".utf8)),
                    "the re-pinned file's directory is a shallow root")
                let resent = try await harness.run(
                    until: { Self.lastRootsLine(host).contains(#""media\/raw\/2024""#) },
                    within: 130)
                #expect(resent, "the next cycle sent the helper that root")
                sweeps = host.sweepCount
                let edited = "take two, edited on the server\n"
                host.writeFile(kept, text: edited)
                let keptSeen = try await harness.run(
                    until: { await harness.indexRow(kept)?.size == Int64(edited.utf8.count) },
                    within: 10)
                #expect(keptSeen, "a root inside the exclusion is still watched")
                #expect(host.sweepCount == sweeps, "by the helper, with no sweep")
                #expect(
                    await harness.detectorStatus()["tier"] as? String == "helper",
                    "at tier 2 throughout")
                await Self.expectConverged(harness, "an exclusion at the helper")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A root that has gone where nothing watches its parent

        /// Two `viewed` roots in a directory that is not a root, deleted on the server, at
        /// tier 1. `find` reports a root that is not there on stderr alone, and the
        /// deletion moves nothing inside the root, so the sweep's `gone` record is the
        /// only report there is. The agent lists the nearest directory the server still
        /// has, and the deletion goes through the mass-deletion guard there: the root with
        /// a pending change of its own is held until nothing is pending, the other goes at
        /// once, and each takes its roots with it.
        @Test func theSweepReportsARootThatHasGone() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await Self.openRootsWithUnwatchedParents(harness)
                try await harness.run(for: 70)
                let sweeps = harness.host.sweepCount
                harness.host.delete("work/projects/app")
                harness.host.delete("work/projects/lib")
                let gone = try await harness.run(
                    until: { await harness.indexRow("work/projects/app") == nil }, within: 700)
                #expect(gone, "the sweep reported the root gone and its parent's listing took it")
                #expect(harness.host.sweepCount > sweeps, "by a sweep")
                #expect(
                    await harness.detectorStatus()["tier"] as? String == "sweep",
                    "at tier 1")
                try await Self.expectHeldThenReleased(harness, runtime, "a root gone at tier 1")
                await Self.expectConverged(harness, "a root gone at tier 1")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The same at tier 2, and a third root renamed. A root's own watch sees
        /// `IN_DELETE_SELF` or `IN_MOVE_SELF` and nothing else - not where a renamed root
        /// went - and nothing watches the directory it sat in, so the helper says
        /// `root_gone`, never `delete`, which would apply at once past the guard. The
        /// agent lists the nearest directory the server still has: the deletions go
        /// through the guard as at tier 1, the renamed root is found there under its new
        /// name, and none of it waits for a sweep.
        @Test func theHelperReportsARootThatHasGone() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                let host = harness.host
                let runtime = try await Self.openRootsWithUnwatchedParents(harness)
                let sent = try await harness.run(
                    until: { Self.lastRootsLine(host).contains(#""work\/projects\/old""#) },
                    within: 130)
                #expect(sent, "the next cycle sent the helper the three roots")
                let sweeps = host.sweepCount
                host.delete("work/projects/app")
                host.delete("work/projects/lib")
                let gone = try await harness.run(
                    until: { await harness.indexRow("work/projects/app") == nil }, within: 10)
                #expect(gone, "the helper reported the root gone and its parent's listing took it")
                #expect(
                    host.helperEvents.contains("root_gone work/projects/app")
                        && host.helperEvents.contains("root_gone work/projects/lib"),
                    "\(host.helperEvents)")
                #expect(
                    !host.helperEvents.contains { $0.hasPrefix("delete work/projects") },
                    "never a delete: \(host.helperEvents)")

                host.rename("work/projects/old", to: "work/projects/new")
                let renamed = try await harness.run(
                    until: {
                        let new = await harness.indexRow("work/projects/new")
                        let old = await harness.indexRow("work/projects/old")
                        return new != nil && old == nil
                    },
                    within: 10)
                #expect(renamed, "the renamed root is found under its new name")
                #expect(
                    !Set(try await runtime.currentRootSet().entries.map(\.path))
                        .contains(Data("work/projects/old".utf8)),
                    "and the old name is no longer a root")
                #expect(host.sweepCount == sweeps, "with no sweep")
                #expect(
                    await harness.detectorStatus()["tier"] as? String == "helper",
                    "at tier 2 throughout")
                try await Self.expectHeldThenReleased(harness, runtime, "a root gone at tier 2")
                await Self.expectConverged(harness, "a root gone at tier 2")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// Opens `work/projects/app`, `work/projects/lib` and `work/projects/old` in Finder,
        /// which makes each a `viewed` root, while `work` and `work/projects`, listed only
        /// on the way to them as a cycle lists, are none. `work/projects/lib` is then given
        /// a pending change of its own, which the next cycle reads.
        private static func openRootsWithUnwatchedParents(
            _ harness: ResilienceHarness, sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> LocationRuntime {
            let host = harness.host
            for path in ["work", "work/projects", "work/projects/app", "work/projects/lib",
                         "work/projects/old", "work/notes"] {
                host.makeDirectory(path)
            }
            host.writeFile("work/projects/app/main.c", text: "int main(void) { return 0; }\n")
            host.writeFile("work/projects/lib/util.c", text: "int util(void);\n")
            host.writeFile("work/projects/old/plan.txt", text: "the plan\n")
            host.writeFile("work/notes/todo.txt", text: "first\n")
            let runtime = try await harness.currentRuntime()
            let manager = harness.manager
            let location = harness.location
            let opened = ["work/projects/app", "work/projects/lib", "work/projects/old"]
            try await harness.perform("opening three folders in Finder") {
                for path in ["", "work", "work/projects"] {
                    _ = await runtime.listOne(Data(path.utf8))
                }
                for path in opened {
                    let (identifier, _) = try await runtime.identifier(forPath: path)
                    manager.noteFileProviderRequest(
                        domainIdentifier: location.id, method: "enumerateItems")
                    _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
                }
            }
            let shallow = Set(try await runtime.currentRootSet().sweepRoots().shallow)
            #expect(
                shallow.isSuperset(of: opened.map { Data($0.utf8) }),
                "each folder opened is a shallow root", sourceLocation: sourceLocation)
            #expect(
                shallow.isDisjoint(with: [Data("work".utf8), Data("work/projects".utf8)]),
                "the directories above them are not roots", sourceLocation: sourceLocation)
            let lib = try await runtime.identifier(forPath: "work/projects/lib").identifier
            harness.replica.setPending([lib], locationID: location.id)
            return runtime
        }

        /// `work/projects/lib`, deleted on the server with a change of its own pending, is
        /// held by the guard. Once nothing is pending it is a hold like any other, applied
        /// by the first listing after the 30-minute re-check, and neither deleted root is
        /// left in the root set.
        private static func expectHeldThenReleased(
            _ harness: ResilienceHarness, _ runtime: LocationRuntime, _ what: String,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let lib = "work/projects/lib"
            #expect(
                await harness.indexRow(lib) != nil,
                "\(what): the root with a pending change is not deleted",
                sourceLocation: sourceLocation)
            let held = try await runtime.heldReport().compactMap { $0["path"] as? String }
            #expect(
                held.contains(lib), "\(what): the guard holds it: \(held)",
                sourceLocation: sourceLocation)
            harness.replica.setPending([], locationID: harness.location.id)
            let released = try await harness.run(
                until: { await harness.indexRow(lib) == nil }, within: 3000)
            #expect(
                released, "\(what): applied after the re-check once nothing was pending",
                sourceLocation: sourceLocation)
            let left = Set(try await runtime.currentRootSet().entries.map(\.path))
            #expect(
                left.isDisjoint(with: ["work/projects/app", lib].map { Data($0.utf8) }),
                "\(what): the roots went with their rows: \(left)",
                sourceLocation: sourceLocation)
        }

        // MARK: A directory the sweep cannot read

        /// What the agent does about a directory the sweep cannot read, with a pinned
        /// `docs/A/D` at tier 1. `docs/A` loses every permission, and a file is created in
        /// `docs/A/D` by a process that opened the directory before. The sweep cannot reach
        /// either directory, names both `unreadable`, and its window moves on past the
        /// file; the agent keeps both in the index, across a restart, and once a sweep can
        /// read them again lists `docs/A` and the whole of `docs/A/D`, and the file gets
        /// its row. Then `docs/A/D/G` is given to another owner and group with mode `770`,
        /// so the account cannot read it, a file is created in it, and the account joins
        /// the group: nothing a sweep tests by time moves, and the directory is listed
        /// because the sweep no longer names it.
        ///
        /// On the modelled server rather than a real `find`: the window is minutes on the
        /// server's clock, so the miss needs sweeps minutes apart, which a driven clock
        /// gives at once and a real one in real minutes. The model runs the script's own
        /// tests on the SFTP model's permissions (`FakeRemoteHost.runSweep`);
        /// `testASweepNamesEveryDirectoryItCannotRead` in
        /// `Tests/ServerModelTests/SweepScenarios.swift` holds those tests to a real
        /// shell and a real `find`.
        @Test func aDirectoryTheSweepCannotReadIsListedOnceItCan() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let host = harness.host
                host.makeDirectory("docs/A")
                host.makeDirectory("docs/A/D")
                host.writeFile("docs/A/D/d.txt", text: "delta\n")
                let base = harness.base
                _ = try await harness.perform("sshdrive pin nas docs/A/D") {
                    _ = try await base.control("pin", ["name": "nas", "path": "docs/A/D"])
                }
                try await harness.run(for: 130)
                #expect(await harness.indexRow("docs/A/D/d.txt") != nil, "the pin was listed")

                host.changeMode("docs/A", to: 0)
                host.writeFile("docs/A/D/new.txt", text: "written through a descriptor\n")
                let blocked = [Data("docs/A".utf8), Data("docs/A/D".utf8)]
                let kept = try await harness.run(
                    until: { await Self.unreadable(harness) == blocked }, within: 700)
                #expect(kept, "the agent keeps both directories the sweep could not read")
                try await Self.sweepPast("docs/A/D/new.txt", harness)
                #expect(
                    await harness.indexRow("docs/A/D/d.txt") != nil, "and no row went with them")

                try await harness.restartAgent()
                try await harness.run(for: 130)
                #expect(await Self.unreadable(harness) == blocked, "an agent restart keeps them")
                #expect(await harness.indexRow("docs/A/D/new.txt") == nil, "the file is not seen yet")

                host.changeMode("docs/A", to: 0o755)
                let found = try await harness.run(
                    until: { await harness.indexRow("docs/A/D/new.txt") != nil }, within: 700)
                #expect(found, "the file created while docs/A could not be read has a row")
                #expect(
                    await Self.unreadable(harness).isEmpty,
                    "and the agent has forgotten both directories")

                host.makeDirectory("docs/A/D/G")
                host.writeFile("docs/A/D/G/g.txt", text: "golf\n")
                let listed = try await harness.run(
                    until: { await harness.indexRow("docs/A/D/G/g.txt") != nil }, within: 700)
                #expect(listed, "the pin's sweep found docs/A/D/G")
                host.changeOwner("docs/A/D/G", uid: 2000, gid: 3000)
                host.changeMode("docs/A/D/G", to: 0o770)
                host.writeFile("docs/A/D/G/h.txt", text: "hotel\n")
                let named = try await harness.run(
                    until: { await Self.unreadable(harness) == [Data("docs/A/D/G".utf8)] },
                    within: 700)
                #expect(named, "a directory of another owner and group is named by the second walk")
                try await Self.sweepPast("docs/A/D/G/h.txt", harness)
                #expect(await harness.indexRow("docs/A/D/G/h.txt") == nil, "its new file is not seen yet")

                host.joinGroup(3000)
                let joined = try await harness.run(
                    until: { await harness.indexRow("docs/A/D/G/h.txt") != nil }, within: 700)
                #expect(joined, "joining the group, which moves no ctime, lets the file be listed")
                #expect(await Self.unreadable(harness).isEmpty, "and the directory is forgotten")
                #expect(
                    await harness.detectorStatus()["tier"] as? String == "sweep", "at tier 1")
                await Self.expectConverged(harness, "a directory the sweep cannot read")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A directory below one the sweep can read again that still cannot be listed. A
        /// BSD `find` skips a directory the account can read but not search without a word
        /// or a failing exit, so no sweep names it; the agent's listing of it fails, and
        /// it keeps an entry of its own while the directory above it is forgotten, so each
        /// later sweep lists it alone rather than the whole subtree again. Its file
        /// arrives once it can be searched.
        @Test func aDirectoryBelowThatStillCannotBeListedKeepsAnEntryOfItsOwn() async throws {
            let harness = try ResilienceHarness(profile: .freeBSD, shipsHelper: false)
            do {
                try await harness.start()
                let host = harness.host
                host.makeDirectory("docs/A")
                host.makeDirectory("docs/A/S")
                host.writeFile("docs/A/S/s.txt", text: "sierra\n")
                let base = harness.base
                _ = try await harness.perform("sshdrive pin nas docs") {
                    _ = try await base.control("pin", ["name": "nas", "path": "docs"])
                }
                try await harness.run(for: 130)
                #expect(await harness.indexRow("docs/A/S/s.txt") != nil, "the pin was listed")

                host.changeMode("docs/A", to: 0)
                host.writeFile("docs/A/S/new.txt", text: "written through a descriptor\n")
                let named = try await harness.run(
                    until: { await Self.unreadable(harness) == [Data("docs/A".utf8)] }, within: 700)
                #expect(named, "the second walk names docs/A")
                try await Self.sweepPast("docs/A/S/new.txt", harness)

                host.changeMode("docs/A/S", to: 0o600)
                host.changeMode("docs/A", to: 0o755)
                let narrowed = try await harness.run(
                    until: { await Self.unreadable(harness) == [Data("docs/A/S".utf8)] }, within: 700)
                #expect(
                    narrowed,
                    "docs/A is listed and forgotten, and docs/A/S, which cannot be, has an entry of its own")
                try await harness.run(for: 130)
                #expect(
                    await Self.unreadable(harness) == [Data("docs/A/S".utf8)],
                    "which it keeps while the directory cannot be listed")
                #expect(await harness.indexRow("docs/A/S/s.txt") != nil, "and no row went")

                host.changeMode("docs/A/S", to: 0o755)
                let found = try await harness.run(
                    until: { await harness.indexRow("docs/A/S/new.txt") != nil }, within: 700)
                #expect(found, "the file arrives once docs/A/S can be searched")
                #expect(await Self.unreadable(harness).isEmpty, "and the entry is forgotten")
                await Self.expectConverged(harness, "a directory below that cannot be listed")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A directory the shell's tests call unreadable while `find` reads it. busybox's
        /// `test` reads the mode bits rather than asking the kernel, so where an ACL
        /// grants what the bits deny, a sweep names a directory and prints a change inside
        /// it as well. The hit is listed all the same, and the directory stays kept while
        /// the sweep names it.
        @Test func aHitInADirectoryTheSweepNamesIsStillListed() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let host = harness.host
                host.makeDirectory("docs/A")
                host.writeFile("docs/A/a.txt", text: "alpha\n")
                let base = harness.base
                _ = try await harness.perform("sshdrive pin nas docs") {
                    _ = try await base.control("pin", ["name": "nas", "path": "docs"])
                }
                try await harness.run(for: 130)
                #expect(await harness.indexRow("docs/A/a.txt") != nil, "the pin was listed")

                host.writeFile("docs/A/new.txt", text: "written where an ACL grants\n")
                let runtime = try await harness.currentRuntime()
                _ = await runtime.applySweepHits(
                    [SweepHit(path: Data("./docs/A/new.txt".utf8))],
                    unreadable: [Data("./docs/A".utf8)])
                #expect(
                    await harness.indexRow("docs/A/new.txt") != nil,
                    "the hit in a directory the sweep names is listed")
                #expect(
                    await Self.unreadable(harness) == [Data("docs/A".utf8)],
                    "and the directory is kept while the sweep names it")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        private static func unreadable(_ harness: ResilienceHarness) async -> [Data] {
            (try? await harness.currentRuntime().unreadableDirectories()) ?? []
        }

        // MARK: A directory's listing error stays until it lists

        /// A directory whose listing fails for a reason of its own stays on `status`
        /// until a listing of it succeeds, it is deleted, or the root set no longer
        /// watches it, and an agent restart keeps it.
        ///
        /// At tier 1 a directory is listed only when a sweep finds a change in it, so the
        /// cycles after a failed listing list nothing there, and an error that lasted only
        /// as long as its cycle would be gone from `status` within a minute while the
        /// directory still could not be listed. The SFTP server refuses `docs/A` while the
        /// sweep's `find` reads it, as an ACL or a chroot can arrange.
        @Test func aDirectorysListingErrorStaysUntilItLists() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let host = harness.host
                host.makeDirectory("docs/A")
                host.writeFile("docs/A/a.txt", text: "alpha\n")
                // A sibling, so that losing docs/A does not empty docs, which the guard
                // would hold.
                host.writeFile("docs/keep.txt", text: "kept\n")
                try await Self.control(harness, "pin", ["name": "nas", "path": "docs"])
                try await harness.run(for: 130)
                #expect(await harness.indexRow("docs/A/a.txt") != nil, "the pin was listed")

                // A file written into docs/A is a hit there, and the listing is refused.
                let refused = "\(host.root)/docs/A"
                host.sftp.denied.insert(refused)
                host.writeFile("docs/A/b.txt", text: "bravo\n")
                let named = try await harness.run(
                    until: { await Self.listingErrors(harness).map(\.path) == ["docs/A"] },
                    within: 300)
                #expect(named, "status names docs/A")
                let first = await Self.listingErrors(harness)
                #expect(first.first?.error == "Permission denied.", "\(first)")

                // Cycles that list nothing there, and an agent restart, leave it named,
                // with the time its listing first failed.
                try await harness.run(for: 700)
                var now = await Self.listingErrors(harness)
                #expect(Self.same(now, first), "ten minutes of cycles later: \(now)")
                try await harness.restartAgent()
                try await harness.run(for: 130)
                now = await Self.listingErrors(harness)
                #expect(Self.same(now, first), "after an agent restart: \(now)")
                #expect(await harness.indexRow("docs/A/b.txt") == nil, "b.txt not seen yet")

                // Readable again: the next change found in docs/A lists it, the file it
                // could not take in arrives, and the error goes.
                host.sftp.denied.remove(refused)
                host.writeFile("docs/A/c.txt", text: "charlie\n")
                let listed = try await harness.run(
                    until: { await harness.indexRow("docs/A/c.txt") != nil }, within: 300)
                #expect(listed, "docs/A is listed once it can be")
                #expect(await harness.indexRow("docs/A/b.txt") != nil, "with b.txt")
                #expect(await Self.listingErrors(harness).isEmpty, "and its error has gone")

                // Refused again, then unpinned with a.txt still cached: docs/A holds a
                // materialized file, so it is a root of its own and keeps its error. Once
                // the file is evicted nothing watches docs/A, and the error goes.
                let location = harness.location.id
                let readme = try await harness.currentRuntime()
                    .identifier(forPath: "README.txt").identifier
                let cached = try await harness.currentRuntime()
                    .identifier(forPath: "docs/A/a.txt").identifier
                harness.replica.setMaterialized([readme, cached], locationID: location)
                await harness.manager.materializedItemsChanged(locationID: location)
                host.sftp.denied.insert(refused)
                host.writeFile("docs/A/d.txt", text: "delta\n")
                let again = try await harness.run(
                    until: { await Self.listingErrors(harness).map(\.path) == ["docs/A"] },
                    within: 300)
                #expect(again, "refused again")
                try await Self.control(harness, "unpin", ["name": "nas", "path": "docs"])
                try await harness.run(for: 130)
                now = await Self.listingErrors(harness)
                #expect(now.map(\.path) == ["docs/A"], "unpinned with a file cached: \(now)")
                harness.replica.setMaterialized([readme], locationID: location)
                await harness.manager.materializedItemsChanged(locationID: location)
                now = await Self.listingErrors(harness)
                #expect(now.isEmpty, "evicted, docs/A is no longer watched: \(now)")

                // Pinned and refused once more, then deleted on the server: the listing of
                // docs takes its row, and its error with it.
                try await Self.control(harness, "pin", ["name": "nas", "path": "docs"])
                host.writeFile("docs/A/e.txt", text: "echo\n")
                let third = try await harness.run(
                    until: { await Self.listingErrors(harness).map(\.path) == ["docs/A"] },
                    within: 300)
                #expect(third, "refused once more")
                host.delete("docs/A")
                let deleted = try await harness.run(
                    until: { await harness.indexRow("docs/A") == nil }, within: 300)
                #expect(deleted, "docs/A is deleted")
                now = await Self.listingErrors(harness)
                #expect(now.isEmpty, "deleted: \(now)")
                host.sftp.denied.remove(refused)
                await Self.expectConverged(harness, "a directory's listing error")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The same for a folder directly in a shallow root. The location root is a root of
        /// its own, since README.txt is cached there, and is watched one level deep: a file
        /// written into `private` changes that folder's own entry, the sweep finds it, and
        /// the agent lists `private`, whose contents it holds rows for, which the server
        /// refuses. The folder is no root, but
        /// the next change to it gets it listed all the same, so its error stays through
        /// the cycles that rebuild the root set, and goes when it lists.
        @Test func aFolderInAShallowRootKeepsItsErrorUntilItLists() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let host = harness.host
                host.makeDirectory("private")
                host.writeFile("private/first.txt", text: "first\n")
                try await harness.run(for: 130)
                #expect(await harness.indexRow("private") != nil, "the folder has a row")
                let runtime = try await harness.currentRuntime()
                try await harness.perform("listing private") {
                    _ = await runtime.listOne(Data("private".utf8))
                }
                #expect(await harness.indexRow("private/first.txt") != nil, "and so has its file")

                let refused = "\(host.root)/private"
                host.sftp.denied.insert(refused)
                host.writeFile("private/a.txt", text: "alpha\n")
                let named = try await harness.run(
                    until: { await Self.listingErrors(harness).map(\.path) == ["private"] },
                    within: 300)
                #expect(named, "status names private")
                try await harness.run(for: 300)
                var now = await Self.listingErrors(harness)
                #expect(now.map(\.path) == ["private"], "five minutes of cycles later: \(now)")

                host.sftp.denied.remove(refused)
                host.writeFile("private/b.txt", text: "bravo\n")
                let listed = try await harness.run(
                    until: { await harness.indexRow("private/b.txt") != nil }, within: 300)
                #expect(listed, "private is listed once it can be")
                #expect(await harness.indexRow("private/a.txt") != nil, "with a.txt")
                now = await Self.listingErrors(harness)
                #expect(now.isEmpty, "and its error has gone: \(now)")
                await Self.expectConverged(harness, "a folder in a shallow root")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: The directories the sweep cannot read, on status

        /// `status` names each directory a sweep cannot read, with when a sweep first named
        /// it, until the agent has listed it after a sweep can, and an agent restart keeps
        /// them. They are the `unreadable` entries
        /// `aDirectoryTheSweepCannotReadIsListedOnceItCan` keeps: a change made in such a
        /// directory is not found until then, and the user is the one who can give the
        /// account its permission back.
        @Test func statusNamesTheDirectoriesTheSweepCannotRead() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let host = harness.host
                host.makeDirectory("docs/A")
                host.makeDirectory("docs/A/D")
                host.writeFile("docs/A/D/d.txt", text: "delta\n")
                try await Self.control(harness, "pin", ["name": "nas", "path": "docs/A/D"])
                try await harness.run(for: 130)
                #expect(await Self.unreadableOnStatus(harness).isEmpty, "nothing named yet")

                host.changeMode("docs/A", to: 0)
                let before = harness.clock.now()
                let named = try await harness.run(
                    until: {
                        await Self.unreadableOnStatus(harness).map(\.path) == ["docs/A", "docs/A/D"]
                    },
                    within: 700)
                #expect(named, "status names both directories")
                let first = await Self.unreadableOnStatus(harness)
                #expect(
                    first.allSatisfy { $0.firstSeen >= before - 1 && $0.firstSeen <= harness.clock.now() + 1 },
                    "each with the time a sweep first named it: \(first), from \(before)")
                var watch = (try await Self.status(harness))["watch"] as? [String: Any] ?? [:]
                #expect(watch["unreadableCount"] as? Int == 2, "\(watch)")

                // Later sweeps that name them again, and an agent restart, move nothing.
                try await harness.run(for: 700)
                try await harness.restartAgent()
                try await harness.run(for: 130)
                let now = await Self.unreadableOnStatus(harness)
                #expect(
                    now.map(\.path) == first.map(\.path)
                        && zip(now, first).allSatisfy { abs($0.firstSeen - $1.firstSeen) < 1 },
                    "after sweeps and an agent restart: \(now), first \(first)")

                // Readable again: the agent lists both, and status no longer names them.
                host.changeMode("docs/A", to: 0o755)
                let listed = try await harness.run(
                    until: { await Self.unreadableOnStatus(harness).isEmpty }, within: 700)
                #expect(listed, "gone from status once listed")
                watch = (try await Self.status(harness))["watch"] as? [String: Any] ?? [:]
                #expect(watch["unreadable"] == nil && watch["unreadableCount"] == nil, "\(watch)")
                #expect(await Self.unreadable(harness).isEmpty, "and from the index")
                await Self.expectConverged(harness, "unreadable directories on status")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// One `sweep cannot read` entry of `status`.
        struct UnreadableEntry: Equatable {
            var path: String
            var firstSeen: Double
        }

        /// The directories a sweep cannot read as `status` reports them, from the agent
        /// running now.
        private static func unreadableOnStatus(_ harness: ResilienceHarness) async -> [UnreadableEntry] {
            let watch = (try? await status(harness))?["watch"] as? [String: Any] ?? [:]
            return (watch["unreadable"] as? [[String: Any]] ?? []).map {
                UnreadableEntry(
                    path: $0["path"] as? String ?? "?", firstSeen: $0["firstSeen"] as? Double ?? 0)
            }
        }

        /// One `cannot list` entry of `status`.
        struct ListingError: Equatable {
            var path: String
            var error: String
            var firstFailed: Double
        }

        /// The listing errors `status` reports, from the agent running now.
        private static func listingErrors(_ harness: ResilienceHarness) async -> [ListingError] {
            let watch = (try? await status(harness))?["watch"] as? [String: Any] ?? [:]
            return (watch["listingErrors"] as? [[String: Any]] ?? []).map {
                ListingError(
                    path: $0["path"] as? String ?? "?", error: $0["error"] as? String ?? "?",
                    firstFailed: $0["firstFailed"] as? Double ?? 0)
            }
        }

        /// The same directories, errors and first failures, a time of day being placed
        /// on the wall clock afresh by every `status`.
        private static func same(_ left: [ListingError], _ right: [ListingError]) -> Bool {
            left.count == right.count
                && zip(left, right).allSatisfy {
                    $0.path == $1.path && $0.error == $1.error
                        && abs($0.firstFailed - $1.firstFailed) < 1
                }
        }

        /// The `status` row of the harness's location, from the agent running now:
        /// `harness.base` keeps the one it was made with, which a restart has shut down.
        private static func status(_ harness: ResilienceHarness) async throws -> [String: Any] {
            let data = try await AgentCommandContext.with(harness.manager) {
                try await ControlCommands.run(command: "status", arguments: ["name": "nas"])
            }
            let report = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (report?["locations"] as? [[String: Any]])?.first ?? [:]
        }

        /// A command against the agent running now, with the clock driven while it waits.
        private static func control(
            _ harness: ResilienceHarness, _ command: String, _ arguments: [String: String]
        ) async throws {
            let manager = harness.manager
            _ = try await harness.perform("sshdrive \(command) \(arguments)") {
                try await AgentCommandContext.with(manager) {
                    _ = try await ControlCommands.run(command: command, arguments: arguments)
                }
            }
        }

        /// Runs until a sweep has stored a server stamp more than two minutes after `path`
        /// last changed. A sweep's window reaches back at most two minutes before the last
        /// stored stamp, so from then on no sweep prints `path` by its change time.
        private static func sweepPast(
            _ path: String, _ harness: ResilienceHarness,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let changed = Double(harness.host.node(path)?.ctime ?? 0)
            let past = try await harness.run(
                until: {
                    guard let stamp = try? await harness.currentRuntime().sweepServerTime()
                    else { return false }
                    return Double(stamp) - changed > 120
                },
                within: 1300)
            #expect(past, "a sweep's window has moved past \(path)", sourceLocation: sourceLocation)
        }

        // MARK: A sweep whose listing the connection failed

        /// A sweep stores its server stamp only when every listing its hits asked for was
        /// made, or failed for a reason of the directory's own. The server changes in
        /// `docs` five minutes before a sweep, and restarts as that sweep's listing opens
        /// `docs`: the connection goes, and `sshd` refuses the reconnect that the listing's
        /// one retry waits for. The stamp stays where it was, and the sweep after the
        /// reconnect, five minutes on, reaches back over the change and lists `docs`.
        /// Stored, the stamp would open every later window a minute before the sweep that
        /// failed, and no sweep would print the change again. A listing refused for the
        /// directory's own sake, as in `aDirectorysListingErrorStaysUntilItLists`, holds
        /// nothing back: the index keeps the directory's error until it lists, and the
        /// stamp moves on.
        @Test func aSweepWhoseListingTheConnectionFailedStoresNoStamp() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let settled = try await harness.start()
                #expect(settled)
                try await harness.run(for: 10)
                try await Self.storeAStampAndChangeTheServer(harness, "a lost sweep listing")
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                let stamp = try await harness.currentRuntime().sweepServerTime()

                harness.host.sshd = .refusing
                harness.host.sever(when: .sftpOpendir(pathSuffix: "/docs"))
                let cut = try await harness.perform("the sweep whose listing is cut off") {
                    await detector.runCycle()
                }
                harness.host.sshd = .running
                #expect(cut.listingsLostToTheConnection == 1, "the listing of docs failed")
                #expect(await harness.indexRow("docs/c.txt") == nil, "docs was not listed")
                let kept = try await harness.currentRuntime().sweepServerTime()
                #expect(kept == stamp, "the stamp stays where it was")

                // The reconnect, and five more minutes before the next sweep.
                try await harness.run(for: 300)
                try await harness.perform("the sweep after the reconnect") {
                    _ = await detector.runCycle()
                }
                await Self.expectTheChangeSwept(harness, "the sweep after the reconnect")
                let stored = try await harness.currentRuntime().sweepServerTime()
                #expect((stored ?? 0) > (stamp ?? 0), "which stores its stamp")

                // A listing the server refuses: the directory keeps its error, and the stamp
                // is stored all the same.
                let host = harness.host
                let refused = "\(host.root)/docs"
                host.sftp.denied.insert(refused)
                host.writeFile("docs/d.txt", text: "delta\n")
                try await harness.run(for: 60)
                let denied = try await harness.perform("a sweep whose listing is refused") {
                    await detector.runCycle()
                }
                #expect(denied.listingsLostToTheConnection == 0)
                let after = try await harness.currentRuntime().sweepServerTime()
                #expect((after ?? 0) > (stored ?? 0), "a refused listing holds no stamp")
                let errors = await Self.listingErrors(harness).map(\.path)
                #expect(errors == ["docs"], "docs keeps its error: \(errors)")

                // Readable again: the next change found there lists it, with the file the
                // refused listing could not take in.
                host.sftp.denied.remove(refused)
                host.writeFile("docs/e.txt", text: "echo\n")
                try await harness.run(for: 60)
                try await harness.perform("a sweep that lists docs again") {
                    _ = await detector.runCycle()
                }
                #expect(await harness.indexRow("docs/d.txt") != nil, "d.txt arrives")
                #expect(await Self.listingErrors(harness).isEmpty, "and the error goes")

                await detector.setPaused(false)
                try await harness.run(for: 120)
                await Self.expectConverged(harness, "a lost sweep listing")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A `readlink` the connection fails

        /// A `readlink` the connection fails fails the listing it is part of, as a
        /// `readdir` the connection fails does, and every row in the directory stays as
        /// it was. `docs` holds a link to the file beside it, listed and shown. The
        /// server changes in `docs`, and restarts as the sweep's listing reads the link:
        /// the connection goes, and `sshd` refuses the reconnect that the `readlink`'s
        /// one retry waits for. The link keeps its row and its target, nothing in `docs`
        /// is anchored, the stamp stays where it was, and the sweep after the reconnect
        /// lists `docs` with the change and the link. Taken for the link's own failure,
        /// the `readlink` would leave the link without a target: its row hidden and
        /// anchored, and the link gone from Finder until something listed `docs` again. A
        /// `readlink` the server refuses for the link's own sake still hides the link and
        /// fails nothing.
        @Test func aReadlinkTheConnectionFailsFailsTheListing() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let settled = try await harness.start()
                #expect(settled)
                harness.host.sftp.putSymlink("docs/link", target: "a.txt")
                try await harness.run(for: 10)
                try await Self.storeAStampAndChangeTheServer(harness, "a lost readlink")
                let shown = await harness.indexRow("docs/link")
                #expect(shown?.hidden == 0, "the link is listed and shown")
                #expect(shown?.linkTarget == Data("a.txt".utf8))
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                let runtime = try await harness.currentRuntime()
                let stamp = await runtime.sweepServerTime()
                let anchor = try await runtime.dumpAnchors(limit: 1).first?.sequence ?? 0
                var inDocs: Set<String> = []
                for path in ["docs/a.txt", "docs/b.txt", "docs/link"] {
                    if let row = await harness.indexRow(path) { inDocs.insert(row.identifier) }
                }

                harness.host.sshd = .refusing
                harness.host.sever(when: .sftpReadlink(pathSuffix: "/docs/link"))
                let cut = try await harness.perform("the sweep whose readlink is cut off") {
                    await detector.runCycle()
                }
                harness.host.sshd = .running
                #expect(cut.listingsLostToTheConnection == 1, "the listing of docs failed")
                let kept = await harness.indexRow("docs/link")
                #expect(kept?.hidden == 0, "the link is still shown")
                #expect(kept?.linkTarget == Data("a.txt".utf8), "with its target")
                #expect(await harness.indexRow("docs/c.txt") == nil, "docs was not listed")
                #expect(await harness.indexRow("docs/b.txt") != nil, "nor its deletion")
                // The root's listing, which has no link to read, rewrites `docs`'s own row.
                let anchored = try await runtime.dumpAnchors(limit: 20)
                    .filter { $0.sequence > anchor }.map(\.identifier)
                #expect(inDocs.isDisjoint(with: anchored), "nothing in docs is anchored")
                let held = await runtime.sweepServerTime()
                #expect(held == stamp, "the stamp stays where it was")

                // The reconnect, and five more minutes before the next sweep.
                try await harness.run(for: 300)
                try await harness.perform("the sweep after the reconnect") {
                    _ = await detector.runCycle()
                }
                await Self.expectTheChangeSwept(harness, "the sweep after the reconnect")
                let listed = await harness.indexRow("docs/link")
                #expect(listed?.hidden == 0, "the link is shown")
                #expect(listed?.linkTarget == Data("a.txt".utf8), "with its target")

                await detector.setPaused(false)
                try await harness.run(for: 120)
                await Self.expectConverged(harness, "a lost readlink")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A listing the connection fails below a directory the sweep could not read

        /// A listing the connection fails, of a directory below one the sweep could not
        /// read, is one of the cycle's errors and takes no entry, and the entry it was for
        /// stays. The `docs/A` of `aDirectoryTheSweepCannotReadIsListedOnceItCan`, which
        /// the sweep could not read, under a pinned `docs`, with a file created in
        /// `docs/A/S` meanwhile: once `docs/A` can be read again the agent lists it and
        /// walks the pin's subtree, and the server restarts as that walk opens `docs/A/S`,
        /// with `sshd` refusing the reconnect the listing's one retry waits for. `docs/A`
        /// keeps its entry, `docs/A/S` takes none, and the cycle reports the listing it
        /// lost. The sweep after the reconnect lists both again, and the file arrives.
        /// Taken for the directory's own failure, the listing would give `docs/A/S` an
        /// entry of its own, which `status` names as a directory the sweep cannot read.
        @Test func aListingTheConnectionFailsBelowAnEntryTakesNoEntry() async throws {
            let harness = try ResilienceHarness(profile: .freeBSD, shipsHelper: false)
            do {
                try await harness.start()
                let host = harness.host
                host.makeDirectory("docs/A")
                host.makeDirectory("docs/A/S")
                host.writeFile("docs/A/S/s.txt", text: "sierra\n")
                let base = harness.base
                _ = try await harness.perform("sshdrive pin nas docs") {
                    _ = try await base.control("pin", ["name": "nas", "path": "docs"])
                }
                try await harness.run(for: 130)
                #expect(await harness.indexRow("docs/A/S/s.txt") != nil, "the pin was listed")

                host.changeMode("docs/A", to: 0)
                host.writeFile("docs/A/S/new.txt", text: "written through a descriptor\n")
                let entry = [Data("docs/A".utf8)]
                let named = try await harness.run(
                    until: { await Self.unreadable(harness) == entry }, within: 700)
                #expect(named, "the sweep names docs/A")
                try await Self.sweepPast("docs/A/S/new.txt", harness)

                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                await detector.setPaused(true)
                host.changeMode("docs/A", to: 0o755)
                host.sshd = .refusing
                host.sever(when: .sftpOpendir(pathSuffix: "/docs/A/S"))
                let cut = try await harness.perform("the sweep whose walk is cut off") {
                    await detector.runCycle()
                }
                host.sshd = .running
                #expect(
                    await Self.unreadable(harness) == entry,
                    "docs/A keeps its entry, and docs/A/S takes none")
                #expect(
                    cut.errors.contains { $0.hasPrefix("could not list docs/A/S:") },
                    "the lost listing is one of the cycle's errors: \(cut.errors)")
                #expect(cut.listingsLostToTheConnection >= 1, "and is counted as lost")
                #expect(await harness.indexRow("docs/A/S/new.txt") == nil, "not listed yet")

                // The reconnect, and the sweep after it.
                try await harness.run(for: 300)
                try await harness.perform("the sweep after the reconnect") {
                    _ = await detector.runCycle()
                }
                #expect(await harness.indexRow("docs/A/S/new.txt") != nil, "the file arrives")
                #expect(await Self.unreadable(harness).isEmpty, "and the entry is forgotten")

                await detector.setPaused(false)
                try await harness.run(for: 120)
                await Self.expectConverged(harness, "a lost listing below an unreadable directory")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A listing the connection failed at tier 2

        /// `docs` pinned and listed, and sent to the helper as a recursive root by the
        /// next cycle, so a change in it reaches the agent as an event, as
        /// `theHelperRescansADirectoryItCannotRead` sets it up.
        private static func pinDocsAtTheHelper(
            _ harness: ResilienceHarness, _ what: String,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let base = harness.base
            _ = try await harness.perform("sshdrive pin nas docs") {
                _ = try await base.control("pin", ["name": "nas", "path": "docs"])
            }
            let runtime = try await harness.currentRuntime()
            try await harness.perform("listing docs") {
                _ = await runtime.listOne(Data("docs".utf8))
            }
            let host = harness.host
            let sent = try await harness.run(
                until: { Self.lastRootsLine(host).contains(#""recursive":["docs"]"#) },
                within: 130)
            #expect(
                sent, "\(what): the next cycle sent the helper the pin",
                sourceLocation: sourceLocation)
        }

        /// Whether the detector's last cycle was a full one that gave one of `reasons`. A
        /// full sweep that cannot run is answered by a listing of every root at tier 0, so
        /// the cycle's reason, not the host's sweep count, says the request was answered.
        private static func lastCycleAnswered(
            _ harness: ResilienceHarness, _ reasons: [String]
        ) async -> Bool {
            let last = await harness.detectorStatus()["lastCycle"] as? [String: Any]
            guard last?["full"] as? Bool == true, let given = last?["reason"] as? String
            else { return false }
            return reasons.contains { given.contains($0) }
        }

        /// What the last full cycle may name once a lost listing has been answered. The
        /// sweep the listing asks for finds the dead channel and reconnects, and the
        /// reconnect asks for a full sweep of its own, which runs as soon as that cycle
        /// ends: the last cycle is either. Without the request neither runs, since at tier
        /// 2 nothing else goes to the server.
        private static let answeredLostListing = [ChangeDetector.lostListingReason, "reconnect"]

        /// A batch of helper events whose listing the connection failed asks for a full
        /// sweep at once. `docs` is pinned, so the helper watches it, and a file is
        /// created there: the event reaches the agent, and the `opendir` of the listing it
        /// asks for is never answered. The request misses its deadline, which takes the
        /// SFTP channel and leaves the master and the helper's stream up, so nothing
        /// reconnects and nothing else asks for a sweep. The full sweep the batch asks for
        /// runs at once, its first SFTP call finds the dead channel and reconnects through
        /// the breaker, and the cycle lists `docs` and gives the file its row. Otherwise
        /// the file would wait for the next event in `docs` or the 30-minute insurance
        /// sweep, since nothing else at tier 2 goes to the server.
        @Test func aHelperBatchWhoseListingTheConnectionFailedAsksForAFullSweep() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await Self.pinDocsAtTheHelper(harness, "a helper batch whose listing failed")
                let host = harness.host
                host.withholdReply(when: .sftpOpendir(pathSuffix: "/docs"))
                host.writeFile("docs/new.txt", text: "november\n")
                let found = try await harness.run(
                    until: {
                        guard await harness.indexRow("docs/new.txt") != nil else { return false }
                        return await Self.lastCycleAnswered(harness, Self.answeredLostListing)
                    },
                    within: 60)
                #expect(found, "the full cycle the batch asked for listed docs, inside 60 s")
                // On Darwin `Log.*` is `os.Logger`, whose lines never reach a capture.
                #if !canImport(os)
                    #expect(
                        harness.log.entries.contains {
                            $0.message.contains("SFTP request deadline missed")
                        }, "the batch's listing missed its deadline")
                #endif
                try await harness.run(for: 60)
                await Self.expectConverged(harness, "a helper batch whose listing failed")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A full sweep at tier 2 whose listing the connection failed asks for another at
        /// once. A file is written into the pinned `docs` below the model's notifications,
        /// as a change the helper lost would be, so only a full pass finds it. A full
        /// sweep prints it, and the `opendir` of its listing of `docs` is never answered:
        /// the request misses its deadline, the master stays up, and the sweep stores no
        /// stamp. The full cycle it asks for runs as soon as the detector may run one and
        /// lists `docs` with the file. Otherwise the file would wait for the 30-minute
        /// insurance sweep.
        @Test func aFullSweepWhoseListingTheConnectionFailedAsksForAnother() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await Self.pinDocsAtTheHelper(harness, "a full sweep whose listing failed")
                let host = harness.host
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                await detector.setPaused(true)
                host.sftp.put(
                    "docs/missed.txt", contents: Data("mike\n".utf8), mtime: Int64(host.serverNow))
                host.withholdReply(when: .sftpOpendir(pathSuffix: "/docs"))
                let cut = try await harness.perform("a full sweep whose listing goes unanswered") {
                    await detector.runCycle(forceFull: true)
                }
                #expect(
                    cut.listingsLostToTheConnection == 1,
                    "the listing of docs missed its deadline")
                #expect(await harness.indexRow("docs/missed.txt") == nil, "no row yet")

                await detector.setPaused(false)
                let found = try await harness.run(
                    until: {
                        guard await harness.indexRow("docs/missed.txt") != nil else {
                            return false
                        }
                        return await Self.lastCycleAnswered(harness, Self.answeredLostListing)
                    },
                    within: 30)
                #expect(found, "the full cycle it asked for listed docs, inside 30 s")
                try await harness.run(for: 60)
                await Self.expectConverged(harness, "a full sweep whose listing failed")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A directory the helper cannot read

        /// A pinned `docs` at tier 2 on a server whose helper watches with kqueue, which
        /// learns what changed in a directory by reading it. `docs/sub` loses its read
        /// permission: the helper says `rescan` for it rather than reporting what is in it
        /// deleted, which would apply at once past the guard, and the agent's listing of
        /// it fails and keeps every row. A file deleted and one created while it cannot be
        /// read arrive once it can, by the helper's comparison of its last two complete
        /// readings, and the file that stayed keeps its identifier. `docs/locked`, which
        /// the account could not search when the helper began watching it, is listed once
        /// it can be read, and its file gets a row. None of it waits for a sweep.
        @Test func theHelperRescansADirectoryItCannotRead() async throws {
            let harness = try ResilienceHarness(profile: .freeBSD)
            do {
                try await harness.start()
                let host = harness.host
                host.makeDirectory("docs/sub")
                host.writeFile("docs/sub/c.txt", text: "charlie\n")
                host.writeFile("docs/sub/d.txt", text: "delta\n")
                host.makeDirectory("docs/locked")
                host.writeFile("docs/locked/l.txt", text: "lima\n")
                host.changeMode("docs/locked", to: 0o644)
                let base = harness.base
                _ = try await harness.perform("sshdrive pin nas docs") {
                    _ = try await base.control("pin", ["name": "nas", "path": "docs"])
                }
                let runtime = try await harness.currentRuntime()
                try await harness.perform("listing docs") {
                    for path in ["docs", "docs/sub"] {
                        _ = await runtime.listOne(Data(path.utf8))
                    }
                }
                let sent = try await harness.run(
                    until: { Self.lastRootsLine(host).contains(#""recursive":["docs"]"#) },
                    within: 130)
                #expect(sent, "the next cycle sent the helper the pin")
                let kept = await harness.indexRow("docs/sub/c.txt")
                let deleted = await harness.indexRow("docs/sub/d.txt")
                #expect(kept != nil && deleted != nil, "the files in docs/sub have rows")
                #expect(
                    await harness.indexRow("docs/locked/l.txt") == nil,
                    "the file in docs/locked has none")

                let sweeps = host.sweepCount
                let opendir = "opendir \(host.root)/docs/sub"
                host.sftp.clearRequestLog()
                host.changeMode("docs/sub", to: 0o311)
                let listed = try await harness.run(
                    until: { host.sftp.requests.contains(opendir) }, within: 10)
                #expect(listed, "the agent listed the directory the helper could not read")
                #expect(
                    host.helperEvents.contains("rescan docs/sub"),
                    "the helper said rescan: \(host.helperEvents)")
                host.delete("docs/sub/d.txt")
                host.writeFile("docs/sub/e.txt", text: "echo\n")
                try await harness.run(for: 5)
                #expect(
                    !host.helperEvents.contains { $0.hasPrefix("delete docs/sub") },
                    "never a delete while it cannot be read: \(host.helperEvents)")
                let rows = [
                    await harness.indexRow("docs/sub/c.txt"),
                    await harness.indexRow("docs/sub/d.txt"),
                ]
                #expect(
                    rows.map { $0?.identifier } == [kept?.identifier, deleted?.identifier],
                    "the failed listing kept every row")

                host.changeMode("docs/sub", to: 0o755)
                let caughtUp = try await harness.run(
                    until: {
                        let gone = await harness.indexRow("docs/sub/d.txt") == nil
                        let new = await harness.indexRow("docs/sub/e.txt") != nil
                        return gone && new
                    },
                    within: 10)
                #expect(
                    caughtUp, "what changed while it could not be read arrives once it can")
                #expect(
                    await harness.indexRow("docs/sub/c.txt")?.identifier == kept?.identifier,
                    "and the file that stayed keeps its identifier")

                host.changeMode("docs/locked", to: 0o755)
                let found = try await harness.run(
                    until: { await harness.indexRow("docs/locked/l.txt") != nil }, within: 10)
                #expect(
                    found, "a directory first read in full after its watch began is listed")
                #expect(
                    host.helperEvents.contains("rescan docs/locked"),
                    "on the helper's rescan: \(host.helperEvents)")
                #expect(host.sweepCount == sweeps, "with no sweep")
                #expect(
                    await harness.detectorStatus()["tier"] as? String == "helper",
                    "at tier 2 throughout")
                await Self.expectConverged(harness, "a directory the kqueue helper cannot read")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The same on a Linux server, whose helper watches with inotify and names every
        /// entry whatever the directory's mode. `docs/sub` loses its read permission: a
        /// file deleted in it arrives as a delete and applies, and one created in it
        /// arrives as a create, but the agent learns about a new name by listing the
        /// directory, and that listing fails. Once the permission is back the helper says
        /// `rescan` for the directory, and the new file gets a row. None of it waits for
        /// a sweep.
        @Test func theInotifyHelperRescansADirectoryOnceItCanBeRead() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                let host = harness.host
                host.makeDirectory("docs/sub")
                host.writeFile("docs/sub/c.txt", text: "charlie\n")
                host.writeFile("docs/sub/d.txt", text: "delta\n")
                let base = harness.base
                _ = try await harness.perform("sshdrive pin nas docs") {
                    _ = try await base.control("pin", ["name": "nas", "path": "docs"])
                }
                let runtime = try await harness.currentRuntime()
                try await harness.perform("listing docs") {
                    for path in ["docs", "docs/sub"] {
                        _ = await runtime.listOne(Data(path.utf8))
                    }
                }
                let sent = try await harness.run(
                    until: { Self.lastRootsLine(host).contains(#""recursive":["docs"]"#) },
                    within: 130)
                #expect(sent, "the next cycle sent the helper the pin")
                let kept = await harness.indexRow("docs/sub/c.txt")
                #expect(kept != nil, "the files in docs/sub have rows")

                let sweeps = host.sweepCount
                let opendir = "opendir \(host.root)/docs/sub"
                host.changeMode("docs/sub", to: 0o311)
                host.sftp.clearRequestLog()
                host.delete("docs/sub/d.txt")
                host.writeFile("docs/sub/e.txt", text: "echo\n")
                let listed = try await harness.run(
                    until: { host.sftp.requests.contains(opendir) }, within: 10)
                #expect(listed, "the new name sent the agent to list the directory")
                try await harness.run(for: 5)
                let deleted = await harness.indexRow("docs/sub/d.txt")
                let unlisted = await harness.indexRow("docs/sub/e.txt")
                #expect(deleted == nil, "the delete the helper saw applied")
                #expect(unlisted == nil, "the listing failed, so the new file has no row")
                #expect(
                    !host.helperEvents.contains("rescan docs/sub"),
                    "no rescan while it cannot be read: \(host.helperEvents)")

                host.changeMode("docs/sub", to: 0o755)
                let found = try await harness.run(
                    until: { await harness.indexRow("docs/sub/e.txt") != nil }, within: 10)
                #expect(found, "the new file gets a row once the directory can be read")
                #expect(
                    host.helperEvents.contains("rescan docs/sub"),
                    "on the helper's rescan: \(host.helperEvents)")
                let stayed = await harness.indexRow("docs/sub/c.txt")
                #expect(
                    stayed?.identifier == kept?.identifier,
                    "and the file that stayed keeps its identifier")
                #expect(host.sweepCount == sweeps, "with no sweep")
                let tier = await harness.detectorStatus()["tier"] as? String
                #expect(tier == "helper", "at tier 2 throughout")
                await Self.expectConverged(harness, "a directory the inotify helper cannot read")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A directory the account cannot search lists as empty

        /// The same pinned `docs` on the kqueue server, and `docs/sub` loses its search
        /// permission instead. The helper says `rescan` for it, and the agent's listing
        /// comes back empty with no error, because OpenSSH's `sftp-server` leaves out
        /// every name it cannot `lstat`. Three files are under the guard's thresholds, so
        /// that listing taken at its word deletes every row at once. The agent `lstat`s
        /// one of the names it knows instead, which fails `PERMISSION_DENIED`, and the
        /// listing fails with it and keeps the rows. Once the permission is back the
        /// helper's two readings agree, nothing is reported, and every file still has the
        /// identifier it had.
        @Test func anEmptyListingOfADirectoryTheAccountCannotSearchDeletesNothing() async throws {
            let harness = try ResilienceHarness(profile: .freeBSD)
            do {
                try await harness.start()
                let host = harness.host
                let files = ["docs/sub/c.txt", "docs/sub/d.txt", "docs/sub/e.txt"]
                host.makeDirectory("docs/sub")
                for file in files { host.writeFile(file, text: "\(file)\n") }
                let base = harness.base
                _ = try await harness.perform("sshdrive pin nas docs") {
                    _ = try await base.control("pin", ["name": "nas", "path": "docs"])
                }
                let runtime = try await harness.currentRuntime()
                try await harness.perform("listing docs") {
                    for path in ["docs", "docs/sub"] {
                        _ = await runtime.listOne(Data(path.utf8))
                    }
                }
                let sent = try await harness.run(
                    until: { Self.lastRootsLine(host).contains(#""recursive":["docs"]"#) },
                    within: 130)
                #expect(sent, "the next cycle sent the helper the pin")
                var identifiers: [String?] = []
                for file in files { identifiers.append(await harness.indexRow(file)?.identifier) }
                #expect(!identifiers.contains(nil), "the files in docs/sub have rows")

                let sweeps = host.sweepCount
                host.sftp.clearRequestLog()
                host.changeMode("docs/sub", to: 0o644)
                let listed = try await harness.run(
                    until: { host.sftp.requests.contains("opendir \(host.root)/docs/sub") },
                    within: 10)
                #expect(listed, "the agent listed the directory on the helper's rescan")
                try await harness.run(for: 5)
                #expect(
                    host.sftp.requests.contains { $0.hasPrefix("lstat \(host.root)/docs/sub/") },
                    "and asked about a name it knows: \(host.sftp.requests)")
                var kept: [String?] = []
                for file in files { kept.append(await harness.indexRow(file)?.identifier) }
                #expect(kept == identifiers, "the empty listing deleted nothing")

                host.changeMode("docs/sub", to: 0o755)
                try await harness.run(for: 10)
                var after: [String?] = []
                for file in files { after.append(await harness.indexRow(file)?.identifier) }
                #expect(after == identifiers, "every file keeps its identifier")
                #expect(
                    !host.helperEvents.contains { $0.hasPrefix("delete docs/sub") },
                    "the helper reported nothing gone: \(host.helperEvents)")
                #expect(host.sweepCount == sweeps, "with no sweep")
                await Self.expectConverged(harness, "a directory the account cannot search")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// The last `roots` line a helper on `host` read, or "" before the first.
        private static func lastRootsLine(_ host: FakeRemoteHost) -> String {
            host.helperRootsLines.last.map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }
}

extension ChangeDetector {
    /// Unpauses the loop and asks it for a cycle at once, in one turn on the detector, as
    /// a helper's death records its hold and wakes the loop in one.
    fileprivate func resumeWithACycleNow() {
        setPaused(false)
        requestCycleNow()
    }
}
