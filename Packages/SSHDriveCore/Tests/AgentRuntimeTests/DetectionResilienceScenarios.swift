import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Foundation
import ServerModel
import Testing

/// The change-detection half of the resilience suite: faults that reach the helper's
/// stream, the ladder or the sweep rather than the connection, each followed by the
/// convergence checks C1-C8 (docs/design/change-detection.md, "Tiers and the ladder").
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

        // MARK: R10 - a slow `ready`

        /// **R10** - the helper's first walk of a large pinned tree takes 40 s before its
        /// `ready` line. That is a helper starting, not one failing, and the location
        /// settles at tier 2 on the first attempt.
        @Test func r10AFortySecondReadyIsWaitedFor() async throws {
            let harness = try ResilienceHarness()
            do {
                harness.host.helperReadyDelay = 40
                let settled = try await harness.start(within: 120)
                #expect(settled, "R10: the helper is running 120 s after the add")
                let downgrades = await Self.downgrades(harness)
                #expect(downgrades.isEmpty, "R10: a 40 s ready costs nothing: \(downgrades)")
                try await harness.run(for: 30)
                await Self.expectConverged(harness, "R10 (40 s)")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **R10** - a helper that does not say `ready` within the 120 s deadline, for
        /// 130 s, and then does. The miss is transient: the stream is retried on the
        /// ladder's backoff and the location is back at tier 2 once the helper answers.
        @Test func r10AHelperThatNeverSaysReadyThenDoesIsRetried() async throws {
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
                    "R10: a missing ready is never a verdict: \(during)")
                harness.host.helperNeverReady = false
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "R10 (never ready, then ready)")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: R11 - the helper killed under a live connection

        /// **R11** - the helper is killed on the server while the connection stays up.
        /// The stream's death is a transient tier failure: the location sweeps for the
        /// hold, climbs back, and starts a new helper on the same connection.
        @Test func r11AKilledHelperIsRestartedOnTheSameConnection() async throws {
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
                    "R11: the connection was never replaced")
                await Self.expectConverged(harness, "R11")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: R27 - a helper the Mac's sleep explains (MQ-084)

        /// Whether the agent logged the notice a death the sleep explains gets.
        private static func loggedSleepNotice(_ harness: ResilienceHarness, _ tail: String)
            -> Bool
        {
            harness.log.messages().contains {
                $0.contains("the helper stopped while the Mac slept; \(tail)")
            }
        }

        /// The reason a cycle records for the full sweep the sleep path asks for.
        private static let sleepSweepReason = "the helper stopped while the Mac slept"

        /// **R27** - the Mac sleeps ten minutes with no power message - in and out of a dark wake -
        /// over a connection that survives it, and the wrapper on the server gives up on the helper
        /// meanwhile, so its channel exits 0: wall time moves 10 minutes and uptime a few seconds.
        /// None of that is the tier failing: no downgrade, no hold and no note. The helper is
        /// restarted at once on the same connection, well before the schedule's next cycle, and a
        /// full sweep finds what changed on the server while nothing was watching.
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
                            && last?["reason"] as? String == Self.sleepSweepReason
                    },
                    within: 20)
                #expect(back, "the helper is back and the sweep has run, inside 20 s")

                let status = await harness.detectorStatus()
                let downgrades = await Self.downgrades(harness)
                #expect(downgrades.isEmpty, "the sleep is not a tier failure: \(downgrades)")
                #expect(status["note"] == nil, "no note: \(status["note"] ?? "")")
                #expect(status["retryingHigherTierInSeconds"] == nil, "no hold")
                #expect(status["tier"] as? String == "helper")
                #expect(Self.loggedSleepNotice(harness, "restarting it"))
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

        /// **R27**, the control - the same death on a Mac that stayed awake: the wrapper exited 0
        /// and nothing explains it. That is a transient failure of the tier: the location sweeps
        /// for the ladder's hold, says why, and climbs back.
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
                #expect(reason.contains("the channel exited 0"), "\(reason)")
                #expect(status["tier"] as? String == "sweep", "held below the helper")
                #expect(status["retryingHigherTierInSeconds"] != nil, "for the ladder's backoff")
                let note = status["note"] as? String ?? ""
                #expect(note.contains("the channel exited 0"), "and says why: \(note)")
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

        /// **R27** with the connection - the Mac sleeps ten minutes with no power message and the
        /// server drops the connection meanwhile, so the helper's channel exits 255 along with
        /// everything else on the master. The sleep explains that too: no downgrade and no note.
        /// The connection is gone, so the restart is the reconnect's.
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
                #expect(Self.loggedSleepNotice(harness, "it restarts on the reconnect"))
                #expect(
                    harness.log.messages().contains { $0.contains("the channel exited 255") },
                    "the helper's channel went with the connection")

                try await harness.run(for: 180)
                await Self.expectConverged(harness, "a connection that died while the Mac slept")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: R4 - one stream per connection

        /// **R4**, twenty times - the master killed abruptly. The reconnect and the cycle
        /// that climbs back from the stream's death both want a helper, and exactly one
        /// may run: a second stream holds an exec session on the server for nothing.
        @Test func r4NeverLeavesTwoHelpersOnOneConnection() async throws {
            for round in 1 ... 20 {
                let harness = try ResilienceHarness()
                do {
                    try await harness.start()
                    try await harness.run(for: 10)
                    harness.host.severConnections()
                    ResilienceScenarios.changeTheServer(harness)
                    try await harness.run(for: 180)
                    await Self.expectConverged(harness, "R4 round \(round)")
                } catch {
                    Issue.record(error, "R4 round \(round)")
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

        // MARK: R15 - a sweep that times out

        /// **R15** at tier 2 - the reconnect's full sweep hangs on the server (a `find`
        /// stuck on an NFS mount) and times out, while the helper cannot start either.
        /// Neither costs the location anything once both are well: a sweep failure is a
        /// note on that cycle, never a verdict and never the helper tier.
        @Test func r15ASweepTimeoutAtTheHelperTierIsOnlyACycleNote() async throws {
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
                    "R15: a sweep timeout is not a verdict: \(during)")
                harness.host.clearScriptStalls()
                harness.host.helperNeverReady = false
                try await harness.run(for: 240)
                await Self.expectConverged(harness, "R15 at tier 2")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **R15** at tier 1, for hours - a `find` stuck on a hung NFS mount under a root,
        /// every time. Each timeout is a note on its cycle and never a verdict, but the
        /// sweep backs off: one paced interval after the first, doubling to 30 minutes, with
        /// those cycles polling instead. The first sweep that completes ends the backoff.
        @Test func r15ASweepThatAlwaysTimesOutBacksOff() async throws {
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
                #expect(sweeps <= 7, "R15: \(sweeps) sweeps in three hours of timeouts")
                let downgrades = await Self.downgrades(harness)
                #expect(
                    downgrades.allSatisfy { $0["permanence"] as? String == "transient" },
                    "R15: a sweep timeout is not a verdict: \(downgrades)")
                harness.host.clearScriptStalls()
                harness.host.resumeStalledScripts()
                ResilienceScenarios.changeTheServer(harness)
                try await harness.run(for: SweepTimeoutBackoff.capSeconds + 300)
                harness.maxStep = 5
                try await harness.run(for: 60)
                await Self.expectConverged(harness, "R15 at tier 1")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: The connection going during tier 2's own work

        /// **R12** - the connection drops in the middle of the helper's upload, leaving a
        /// temp file behind. The failed deployment belongs to a connection that is gone and
        /// costs nothing; the next connection uploads again.
        @Test func r12ADropMidUploadIsNotAVerdict() async throws {
            let harness = try ResilienceHarness()
            do {
                harness.host.sever(
                    when: .treeChange(pathContaining: "/.cache/sshdrive/.sshdrive-upload-"))
                try await harness.start(within: 200)
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "R12")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **R22** - the connection drops while the reconnect is deploying the helper.
        @Test func r22ADropDuringTheDeploymentIsNotAVerdict() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.sever(when: .scriptOpened(.interrogate))
                harness.host.severConnections()
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "R22 (deploy)")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **R25** - the location root stops resolving for a minute after a reconnect (an
        /// autofs mount, a locked dataset). The helper cannot start without its root; that
        /// is a hold of seconds, not a wait for the next idle cycle.
        @Test func r25ARootMissingForAWhileHoldsTheHelperBriefly() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await harness.run(for: 10)
                harness.host.hideRoot()
                harness.host.severConnections()
                try await harness.run(for: 60)
                harness.host.restoreRoot()
                try await harness.run(for: 180)
                await Self.expectConverged(harness, "R25")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: H12 at the helper and the sweep

        /// **H12** at tier 2 - a pinned file and a pinned directory, two levels down in a
        /// directory nothing else watches. The helper watches the directory each one sits
        /// in, one level deep, so the file's edit and both deletions on the server arrive
        /// as events, with no sweep, and each deletion takes its pin and its roots with it.
        /// The pinned directory's own deletion is seen only there: on the directory's own
        /// watch `IN_DELETE_SELF` reports nothing.
        @Test func h12TheHelperWatchesPinnedItemsThroughTheirParents() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                try await Self.pinnedItemsAreWatchedThroughTheirParents(
                    harness, at: .helper, within: 10)
                await Self.expectConverged(harness, "H12 at tier 2")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **H12** at tier 1 - the same on a server this build carries no helper for. The
        /// shallow `find` of each parent reports the edited file, and the parent itself
        /// once a deletion has moved its ctime. A `find` of a root that has gone prints
        /// nothing at all, and the parents are too deep for the location root's own
        /// shallow `find` to report.
        @Test func h12TheSweepWatchesPinnedItemsThroughTheirParents() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                try await Self.pinnedItemsAreWatchedThroughTheirParents(
                    harness, at: .sweep, within: 700)
                await Self.expectConverged(harness, "H12 at tier 1")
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
                "H12: the directory each pinned item is in is a shallow root: \(roots.shallow)",
                sourceLocation: sourceLocation)
            #expect(
                roots.recursive == [Data(directory.utf8)],
                "H12: only the pinned directory is a recursive root",
                sourceLocation: sourceLocation)
            try await harness.run(for: 70)

            let sweeps = harness.host.sweepCount
            let edited = "second, edited on the server\n"
            harness.host.writeFile(file, text: edited)
            let seen = try await harness.run(
                until: { await harness.indexRow(file)?.size == Int64(edited.utf8.count) },
                within: seconds)
            #expect(seen, "H12: tier \(tier.rawValue) saw the edit", sourceLocation: sourceLocation)

            for path in [file, directory] {
                harness.host.delete(path)
                let gone = try await harness.run(
                    until: { await harness.indexRow(path) == nil }, within: seconds)
                #expect(
                    gone, "H12: tier \(tier.rawValue) saw \(path) deleted",
                    sourceLocation: sourceLocation)
            }
            #expect(
                await harness.detectorStatus()["tier"] as? String == tier.rawValue,
                "H12: at the tier the scenario is about", sourceLocation: sourceLocation)
            if tier == .helper {
                #expect(
                    harness.host.sweepCount == sweeps, "H12: with no sweep",
                    sourceLocation: sourceLocation)
            }
            #expect(
                try await runtime.pinMarkers().pinRoots.isEmpty, "H12: the pins went with them",
                sourceLocation: sourceLocation)
            let left = Set(try await runtime.currentRootSet().entries.map(\.path))
            #expect(
                left.isDisjoint(with: [
                    Data("work/notes".utf8), Data("work/projects".utf8), Data(directory.utf8),
                ]),
                "H12: and so did their roots", sourceLocation: sourceLocation)
        }

        // MARK: J16 - an exclusion at the helper

        /// **J16** - a pinned `media` with `media/raw` excluded, at tier 2. The helper is
        /// sent the exclusion in the index's spelling, which is the spelling of its roots
        /// and of its events, and the line is byte for byte the one `helper/src/main.rs`
        /// feeds the real helper. A write two levels inside the exclusion then produces no
        /// event and leaves its row as it was, and a write beside it in the pinned
        /// directory arrives with no sweep. A directory inside the exclusion that is a root
        /// for its own reason - the one a re-pinned file sits in - is still watched: the
        /// exclusion prunes the pin's walk and nothing else.
        @Test func j16TheHelperPrunesAnExcludedSubtree() async throws {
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
                    "J16: the unpin inside the pin is an exclusion")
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
                #expect(sent, "J16: the next cycle sent the helper the pin")
                #expect(
                    Self.lastRootsLine(host)
                        == #"{"excluded":["media\/raw"],"op":"roots","recursive":["media"],"shallow":[""]}"#
                        + "\n",
                    "J16: the root set the helper was sent")

                var sweeps = host.sweepCount
                let clip = await harness.indexRow("media/raw/2023/clip.mov")
                #expect(clip != nil, "J16: the file inside the exclusion has a row")
                host.writeFile("media/raw/2023/clip.mov", text: "take one, edited on the server\n")
                let notes = "second, edited on the server\n"
                host.writeFile("media/notes.txt", text: notes)
                let seen = try await harness.run(
                    until: { await harness.indexRow("media/notes.txt")?.size == Int64(notes.utf8.count) },
                    within: 10)
                #expect(seen, "J16: the write beside the exclusion arrived")
                #expect(host.sweepCount == sweeps, "J16: as an event, with no sweep")
                #expect(
                    !host.helperEvents.contains { $0.contains("media/raw/2023") },
                    "J16: no event from inside the exclusion: \(host.helperEvents)")
                #expect(
                    await harness.indexRow("media/raw/2023/clip.mov")?.metadataVersion
                        == clip?.metadataVersion,
                    "J16: and its row as it was")

                let kept = "media/raw/2024/keep.mov"
                _ = try await harness.perform("sshdrive pin nas \(kept)") {
                    _ = try await base.control("pin", ["name": "nas", "path": kept])
                }
                #expect(
                    try await runtime.currentRootSet().sweepRoots().shallow
                        .contains(Data("media/raw/2024".utf8)),
                    "J16: the re-pinned file's directory is a shallow root")
                let resent = try await harness.run(
                    until: { Self.lastRootsLine(host).contains(#""media\/raw\/2024""#) },
                    within: 130)
                #expect(resent, "J16: the next cycle sent the helper that root")
                sweeps = host.sweepCount
                let edited = "take two, edited on the server\n"
                host.writeFile(kept, text: edited)
                let keptSeen = try await harness.run(
                    until: { await harness.indexRow(kept)?.size == Int64(edited.utf8.count) },
                    within: 10)
                #expect(keptSeen, "J16: a root inside the exclusion is still watched")
                #expect(host.sweepCount == sweeps, "J16: by the helper, with no sweep")
                #expect(
                    await harness.detectorStatus()["tier"] as? String == "helper",
                    "J16: at tier 2 throughout")
                await Self.expectConverged(harness, "J16")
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
