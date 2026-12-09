import AgentCore
@testable import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Index
import SFTP
import Testing
import XPCProtocols

/// The agent's upkeep of a location's index (docs/design/item-index.md): the anchors are
/// pruned when the location starts and once a day after that, on the clock that counts
/// sleep, and an anchor the system held from before a prune is answered
/// `.syncAnchorExpired` and followed by one full sweep and an anchor for every row, which
/// the row cap leaves in place. `index.sqlite.bak` is written once a day, after a
/// reconcile and after pin changes, beside the location's runtime rather than on it, a
/// backup that fails is tried again an hour later, and a corrupt index is restored from
/// the backup by a walk that holds the runtime while it uses the index.
extension AgentScenarios {

    @Suite struct IndexUpkeepScenarios {

        /// Whether the system, holding `anchor`, would be told it has expired.
        private static func isExpired(_ anchor: Int64, _ harness: ResilienceHarness) async
            -> Bool
        {
            guard let runtime = try? await harness.currentRuntime() else { return false }
            do {
                _ = try await runtime.workingSetChanges(since: anchor)
                return false
            } catch let error as IndexError {
                return error == .syncAnchorExpired
            } catch {
                return false
            }
        }

        /// The backups `runtime` has written, once the one it is writing, if any, has been:
        /// a backup is written off the runtime's actor, where the harness cannot see it.
        private static func backups(_ runtime: LocationRuntime) async -> [String: Int] {
            _ = await (await runtime.backupWrite)?.value
            return await runtime.backupsTaken
        }

        private static func lastCycle(_ harness: ResilienceHarness) async -> [String: Any] {
            await harness.detectorStatus()["lastCycle"] as? [String: Any] ?? [:]
        }

        private static func cycles(_ harness: ResilienceHarness) async -> Int {
            await harness.detectorStatus()["cycles"] as? Int ?? 0
        }

        private static let expiryReason = "working-set anchor expired"

        // MARK: E9 - Pruning expires an anchor the system held, and the agent sweeps once

        /// **E9** - two changes reach the index and the system has read neither; the Mac
        /// then sleeps 31 days. The day the upkeep waits counts sleep, so the anchors are
        /// pruned at the wake, the newest kept. The anchor the system holds is answered
        /// `.syncAnchorExpired`, while one at the newest anchor before the sleep is not. The
        /// expiry is then reported as the extension reports it: the catch-up walk lists the
        /// root set at once, a change nothing had listed yet becomes an anchor after the
        /// fresh one and the working set is signalled, and the detector's next cycle is the
        /// one full sweep that names the expiry (A5).
        @Test func e9APrunedAnchorExpiresAndTheAgentSweepsOnce() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let settled = try await harness.start()
                #expect(settled, "E9: the location is at the sweep tier")
                let runtime = try await harness.currentRuntime()
                let held = try await runtime.currentSequence()

                harness.host.writeFile("e9-a.txt", text: "a\n")
                harness.host.writeFile("e9-b.txt", text: "b\n")
                let seen = try await harness.run(
                    until: {
                        let a = await harness.indexRow("e9-a.txt")
                        let b = await harness.indexRow("e9-b.txt")
                        return a != nil && b != nil
                    },
                    within: 120)
                #expect(seen, "E9: the sweep found both files")
                let newestBeforeSleep = try await runtime.currentSequence()
                #expect(newestBeforeSleep >= held + 2, "E9: two anchors past the held one")
                #expect(await Self.isExpired(held, harness) == false)

                try await harness.sleepMac()
                harness.passTimeAsleep(31 * 86400)
                try await harness.wakeMac()
                let pruned = try await harness.run(
                    until: { await Self.isExpired(held, harness) }, within: 60)
                #expect(pruned, "E9: the anchors were pruned at the wake, not a day after it")
                try await harness.run(for: 120)
                #expect(
                    await Self.isExpired(newestBeforeSleep, harness) == false,
                    "E9: a system that had read everything is not expired by a prune")

                // The extension answers `.syncAnchorExpired`, hands the system a fresh
                // anchor and reports it. Nothing has listed `e9-c.txt` yet: the detector
                // is held for the length of the report.
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                await detector.setPaused(true)
                harness.host.writeFile("e9-c.txt", text: "c\n")
                let fresh = try await runtime.currentSequence()
                let signalsBefore = Self.workingSetSignals(harness)
                let manager = harness.manager
                let locationID = harness.location.id
                let changes = try await harness.perform("the expiry report") {
                    try await manager.workingSetAnchorExpired(
                        locationID: locationID, freshAnchor: String(fresh))
                }
                #expect(changes >= 1, "E9: the catch-up walk found the new file")
                let page = try await runtime.workingSetChanges(since: fresh)
                #expect(
                    page.items.contains { $0.filename == "e9-c.txt" },
                    "E9: the new file is an anchor after the fresh one")
                #expect(
                    Self.workingSetSignals(harness) > signalsBefore,
                    "E9: the working set is signalled for it")

                // The detector's next cycle is the full sweep, and it names the expiry once.
                await detector.setPaused(false)
                let swept = try await harness.run(
                    until: {
                        (await Self.lastCycle(harness)["reason"] as? String)?
                            .contains(Self.expiryReason) == true
                    },
                    within: 700)
                #expect(swept, "E9: the next cycle is a full sweep for the expiry")
                #expect(await Self.lastCycle(harness)["full"] as? Bool == true)
                let cyclesAtSweep = await Self.cycles(harness)
                let another = try await harness.run(
                    until: { await Self.cycles(harness) > cyclesAtSweep }, within: 700)
                #expect(another, "E9: the detector runs on after the sweep")
                #expect(
                    (await Self.lastCycle(harness)["reason"] as? String)?
                        .contains(Self.expiryReason) != true,
                    "E9: one expiry, one full sweep")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **E9** - the Mac is off for 31 days. The anchors from before the reboot are
        /// aged on the wall clock, the location's start prunes them, the newest kept, and
        /// the anchor the system held from before them is answered `.syncAnchorExpired`.
        @Test func e9TheLocationsStartPrunesTheAnchorsOfAnEarlierBoot() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let held = try await runtime.currentSequence()
                harness.host.writeFile("e9-a.txt", text: "a\n")
                harness.host.writeFile("e9-b.txt", text: "b\n")
                try await harness.run(
                    until: {
                        let a = await harness.indexRow("e9-a.txt")
                        let b = await harness.indexRow("e9-b.txt")
                        return a != nil && b != nil
                    },
                    within: 120)
                let newestBeforeReboot = try await runtime.currentSequence()

                try await harness.rebootMac(downFor: 31 * 86400)
                #expect(
                    await Self.isExpired(held, harness),
                    "E9: the start pruned the anchors of the earlier boot")
                #expect(
                    await Self.isExpired(newestBeforeReboot, harness) == false,
                    "E9: the newest anchor stays")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: E10 - The backup's three triggers

        /// **E10** - the location's start writes the first backup. A restart within the day
        /// writes none, because the moment is in the index, and neither does a step of the
        /// wall clock two days forward; a day asleep is a day, and the backup comes at the
        /// wake. A reconcile writes one when its walk is done, a pin change one a minute
        /// later, and a reboot a day on writes one at the start, the wall clock measuring
        /// the day across it.
        @Test func e10TheBackupIsDailyAfterAReconcileAndAfterPinChanges() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let backupURL = try harness.base.environment.container.indexBackupURL(
                    locationID: harness.location.id)
                let started = try await harness.currentRuntime()
                let wrote = try await harness.run(
                    until: { await Self.backups(started) == ["daily": 1] }, within: 30)
                #expect(wrote, "E10: the start wrote one")
                #expect(FileManager.default.fileExists(atPath: backupURL.path))
                let first = try #require(await started.lastBackup())

                try await harness.restartAgent()
                let runtime = try await harness.currentRuntime()
                try await harness.run(for: 30)
                #expect(await Self.backups(runtime).isEmpty, "E10: a restart within the day")
                #expect(await runtime.lastBackup() == first)

                harness.jumpMacWallClock(by: 2 * 86400)
                // Past the upkeep loop's longest sleep, so it has looked at the clock since.
                try await harness.run(for: IndexUpkeep.backupRetry + 60)
                #expect(
                    await Self.backups(runtime).isEmpty,
                    "E10: two days forward on the wall clock are not a day")

                try await harness.sleepMac()
                harness.passTimeAsleep(86400)
                try await harness.wakeMac()
                let daily = try await harness.run(
                    until: { await Self.backups(runtime)["daily"] == 1 }, within: 30)
                #expect(daily, "E10: a day asleep is a day, and the backup comes at the wake")

                try await harness.perform("a reconcile") {
                    try await runtime.markReconciling()
                    _ = await runtime.finishReconcileIfOwed()
                }
                #expect(
                    await Self.backups(runtime)["reconcile"] == 1,
                    "E10: the reconcile wrote one once its walk was done")

                _ = try await harness.perform("a pin") {
                    try await runtime.applyPin(pathString: "docs", request: .keep)
                }
                #expect(await Self.backups(runtime)["pin changes"] == nil)
                let afterPin = try await harness.run(
                    until: { await Self.backups(runtime)["pin changes"] == 1 }, within: 65)
                #expect(afterPin, "E10: the pin change was backed up a minute later")

                try await harness.rebootMac(downFor: 86400 + 60)
                let rebooted = try await harness.currentRuntime()
                let acrossTheReboot = try await harness.run(
                    until: { await Self.backups(rebooted)["daily"] == 1 }, within: 30)
                #expect(acrossTheReboot, "E10: across a reboot the wall clock measures the day")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **E10** - a backup is written beside the runtime, not on it. The backup's
        /// `VACUUM INTO` is held up on its way in; a call to the runtime made meanwhile is
        /// answered, and the backup is written once its statement goes on.
        @Test func e10TheRuntimeAnswersWhileABackupIsWritten() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let gate = StatementGate()
                await runtime.observeStatements { sql, _ in
                    if sql.hasPrefix("VACUUM INTO") { gate.holdTheFirst() }
                }
                let backup = Task { await runtime.backupIndex(reason: "E10") }
                let holding = await gate.isHolding(within: 5)
                #expect(holding, "the backup ran its statement")
                let answered = Latch()
                let call = Task {
                    _ = try? await runtime.dumpRoots()
                    answered.set()
                }
                let ranBeside = await answered.holds(within: 5)
                gate.release()
                let written = await backup.value
                await call.value
                #expect(ranBeside, "E10: the runtime answered while the backup was written")
                #expect(written, "E10: and the backup was written once its statement went on")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **E10** - a backup that fails is tried again an hour later. With a directory where
        /// `index.sqlite.bak` goes, the backup a pin change arms fails at its minute and
        /// leaves the directory where it was. Once the directory has gone, the same backup is
        /// taken an hour after the failure, and not before.
        @Test func e10ABackupThatFailsIsTriedAgainAnHourLater() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let clock = harness.clock
                let backupURL = try harness.base.environment.container.indexBackupURL(
                    locationID: harness.location.id)
                // The start's backup is written off the actor and may not be done yet.
                let wrote = try await harness.run(
                    until: { await Self.backups(runtime) == ["daily": 1] }, within: 30)
                #expect(wrote, "E10: the start wrote one")
                try FileManager.default.removeItem(at: backupURL)
                try FileManager.default.createDirectory(
                    at: backupURL, withIntermediateDirectories: false)

                _ = try await harness.perform("a pin") {
                    try await runtime.applyPin(pathString: "docs", request: .keep)
                }
                let changedAt = clock.continuousTime()
                try await harness.run(
                    until: { clock.continuousTime() - changedAt >= 65 }, within: 70)
                #expect(
                    await Self.backups(runtime)["pin changes"] == nil,
                    "E10: the backup could not be written")
                var isDirectory: ObjCBool = false
                #expect(
                    FileManager.default.fileExists(atPath: backupURL.path, isDirectory: &isDirectory)
                        && isDirectory.boolValue,
                    "E10: and left what was there")
                try FileManager.default.removeItem(at: backupURL)

                try await harness.run(
                    until: { clock.continuousTime() - changedAt >= 60 + 3590 }, within: 3600)
                #expect(
                    await Self.backups(runtime)["pin changes"] == nil,
                    "E10: the retry waits its hour")
                let retried = try await harness.run(
                    until: { await Self.backups(runtime)["pin changes"] == 1 }, within: 20)
                #expect(retried, "E10: the failed backup was taken an hour after it failed")
                #expect(FileManager.default.fileExists(atPath: backupURL.path))
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: E11 - Pin changes are backed up at most once a minute

        /// **E11** - twelve pin changes over 22 s are one backup, a minute after the first of
        /// them. A change straight after that backup arms the next, a minute after it, so
        /// two backups for pin changes are never less than a minute apart.
        @Test func e11PinChangesAreBackedUpAtMostOnceAMinute() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let clock = harness.clock
                harness.maxStep = 1

                func change(_ request: PinPolicy.Request) async throws {
                    _ = try await harness.perform("a pin change") {
                        try await runtime.applyPin(pathString: "notes.txt", request: request)
                    }
                }
                let firstChange = clock.continuousTime()
                for round in 0 ..< 12 {
                    try await change(round.isMultiple(of: 2) ? .keep : .dontKeep)
                    try await harness.run(for: 2)
                }
                #expect(await Self.backups(runtime)["pin changes"] == nil, "E11: not within the minute")
                try await harness.run(
                    until: { clock.continuousTime() - firstChange >= 59 }, within: 60)
                #expect(await Self.backups(runtime)["pin changes"] == nil, "E11: not before it")
                let one = try await harness.run(
                    until: { await Self.backups(runtime)["pin changes"] == 1 }, within: 3)
                #expect(one, "E11: one backup for the twelve changes")
                let backedUpAt = clock.continuousTime()
                #expect(backedUpAt - firstChange < 62)

                try await change(.keep)
                try await harness.run(
                    until: { clock.continuousTime() - backedUpAt >= 59 }, within: 60)
                #expect(
                    await Self.backups(runtime)["pin changes"] == 1,
                    "E11: never two within a minute")
                let two = try await harness.run(
                    until: { await Self.backups(runtime)["pin changes"] == 2 }, within: 4)
                #expect(two, "E11: the next change is backed up a minute after it")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: E12 - A corrupt index is restored from its backup

        /// Damages the index the way a bad page does while leaving it openable: the root
        /// page of `items_parent` is overwritten, so `PRAGMA integrity_check` fails on it
        /// and the anchor sequence still reads. No connection may be open on the index
        /// (`zeroRootPage`).
        private static func damage(_ url: URL) throws {
            try zeroRootPage(of: "items_parent", in: url)
        }

        /// Overwrites the root page of the table or index `name` with zeros, the way a bad
        /// sector or a torn write leaves a page: the file still opens, and a read of that
        /// tree, or `PRAGMA integrity_check`, fails `SQLITE_CORRUPT`. It writes the file
        /// and not `sqlite_master`, because Apple's SQLite runs in defensive mode and
        /// ignores `PRAGMA writable_schema`. So no connection may be open on the index: the
        /// write-ahead log is folded into the file first, and a connection that still held
        /// the page would write it back.
        static func zeroRootPage(of name: String, in url: URL) throws {
            struct NotFolded: Error {}
            let connection = try SQLiteConnection(path: url.path, mode: .readWrite)
            let pageSize: Int64
            let root: Int64
            do {
                defer { connection.close() }
                let fold = try connection.prepare("PRAGMA wal_checkpoint(TRUNCATE)")
                guard try fold.step(), fold.int(0) == 0 else { throw NotFolded() }
                let size = try connection.prepare("PRAGMA page_size")
                _ = try size.step()
                pageSize = size.int(0)
                let page = try connection.prepare(
                    "SELECT rootpage FROM sqlite_master WHERE name = ?1")
                _ = page.bind(1, name)
                guard try page.step() else { throw NotFolded() }
                root = page.int(0)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64((root - 1) * pageSize))
            try handle.write(contentsOf: Data(count: Int(pageSize)))
            try handle.synchronize()
        }

        private static func inode(_ url: URL) -> UInt64? {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
        }

        /// **E12** - the index moves on past its backup: a file appears on the server and
        /// the system reads its anchor. The index is then damaged and the agent restarts.
        /// The backup goes into the live database, under the same inode, with the rows it
        /// held under their identifiers; every anchor the system can hold is answered
        /// `.syncAnchorExpired`; the reconcile walk runs, clears the flag and is backed up;
        /// `status` still says the index was restored once it has; and the first full sweep
        /// lists the file the backup never had.
        @Test func e12ACorruptIndexIsRestoredFromItsBackup() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                // The start's own backup can be taken before the root is listed, so the one
                // this restores is taken once it has been.
                #expect(try await harness.currentRuntime().backupIndex(reason: "E12"))
                let indexURL = try harness.base.environment.container.indexURL(
                    locationID: harness.location.id)
                let docs = try #require(await harness.indexRow("docs")).identifier
                harness.host.writeFile("e12.txt", text: "after the backup\n")
                let seen = try await harness.run(
                    until: { await harness.indexRow("e12.txt") != nil }, within: 120)
                #expect(seen, "E12: the sweep found the new file")
                let held = try await harness.currentRuntime().currentSequence()
                let inodeBefore = Self.inode(indexURL)

                try await harness.restartAgent(whileStopped: { try Self.damage(indexURL) })
                let runtime = try await harness.currentRuntime()

                #expect(Self.inode(indexURL) == inodeBefore, "E12: restored into the live file")
                #expect(
                    await harness.indexRow("docs")?.identifier == docs,
                    "E12: the backup's rows came back under their identifiers")
                #expect(
                    await Self.isExpired(held, harness),
                    "E12: the anchor the system holds is answered syncAnchorExpired")
                #expect(
                    await Self.backups(runtime)["reconcile"] == 1,
                    "E12: the walk ran, cleared the flag, and was backed up")
                let row = try await harness.statusRow()
                let recovery = row["indexRecoveryReport"] as? [String: Any] ?? [:]
                #expect(
                    recovery["state"] as? String == "restored"
                        && recovery["restoredFromBackup"] as? Bool == true,
                    "E12: the walk's report did not take the place of the start's")
                #expect(
                    (recovery["walk"] as? [String: Any])?["state"] as? String == "reconciled",
                    "E12: the walk's report is kept beside it")
                #expect(
                    (row["indexRecovery"] as? String)?.hasPrefix(
                        "restored from its backup when the location started; "
                            + "reconciled against the replica") == true,
                    "E12: status says the index was restored: \(row["indexRecovery"] ?? "nothing")")
                let back = try await harness.run(
                    until: { await harness.indexRow("e12.txt") != nil }, within: 120)
                #expect(back, "E12: the full sweep listed the file the backup never had")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **E12** - the `index` line `status` prints names what the location's start did
        /// and what the walk after it did, and nothing after an ordinary start.
        @Test func e12StatusNamesWhatTheStartAndTheWalkDid() {
            typealias Report = IndexReconcile.Report
            func report(
                _ state: String, fromBackup: Bool = false, error: String? = nil,
                limit: String? = nil
            ) -> Report {
                var report = Report()
                report.state = state
                report.restoredFromBackup = fromBackup
                report.walked = 7
                report.rowsCreated = 2
                report.identifiersAdopted = 1
                report.hitLimit = limit
                if let error { report.errors = [error] }
                return report
            }
            let walked = "reconciled against the replica: 7 entries walked, 2 rows created, "
                + "1 identifiers adopted"
            let line = IndexReconcile.statusLine
            #expect(line(report("healthy"), nil) == nil)
            #expect(line(nil, nil) == nil)
            #expect(
                line(report("restored", fromBackup: true), report("reconciled"))
                    == "restored from its backup when the location started; " + walked)
            #expect(
                line(report("rebuilt", fromBackup: true), nil)
                    == "emptied and restored from its backup when the location started")
            #expect(
                line(report("rebuilt"), report("reconciled", limit: "deadline"))
                    == "emptied when the location started, with no backup it could restore; "
                    + walked + ", stopped at its deadline")
            #expect(
                line(report("resumed"), report("reconciled"))
                    == "a recovery an earlier start began had not finished when the location "
                    + "started; " + walked)
            #expect(
                line(report("healthy"), report("failed", error: "no mount"))
                    == "the walk against the replica did not finish: no mount")
            #expect(line(report("healthy"), report("reconciled")) == walked)
        }

        /// **E12** - the recovery at start holds the runtime as the walk does. Its health
        /// check is held up on its way in; a call to the runtime made meanwhile waits for it
        /// instead of using the index beside it. Nothing reaches a runtime before `start()`
        /// returns when `DomainManager` builds it, so this one is built by hand.
        @Test func e12TheRecoveryAtStartHoldsTheRuntime() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let runtime = try harness.makeRuntime(
                location: location, transport: FakeTransport(root: "/srv/fake"))
            let gate = StatementGate()
            await runtime.observeStatements { sql, _ in
                if sql.contains("integrity_check") { gate.holdTheFirst() }
            }
            let start = Task { try await runtime.start() }
            let holding = await gate.isHolding(within: 5)
            #expect(holding, "the health check ran its statement")
            let answered = Latch()
            let call = Task {
                _ = try? await runtime.dumpRoots()
                answered.set()
            }
            let ranBeside = await answered.holds(within: 0.5)
            gate.release()
            try await start.value
            await call.value
            #expect(!ranBeside, "E12: a call used the index while the health check ran")
            #expect(answered.isSet, "the call was answered once the start went on")
        }

        /// **E12**, the viewed set: the walk puts each directory the replica holds a listing
        /// for back in the `viewed` set, into the room the 256-entry cap has left, the
        /// shallowest first and as the most recently seen, and none a recursive pin covers.
        /// It evicts nothing, so a viewed set restored from the backup keeps its order.
        @Test func e12TheWalkPutsTheListedFoldersBackInTheViewedSet() async throws {
            let directory = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("sshdrive-refill-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let writer = try IndexWriter(path: directory.appendingPathComponent("index.sqlite").path)
            let replica = FakeReplica(mountRoot: directory.appendingPathComponent("CloudStorage"))
            let locationID = UUID().uuidString
            let viewed = RootReason.viewed.rawValue

            // What the backup brought back: 249 viewed directories, leaving room for seven.
            for index in 0 ..< 249 { try writer.addRoot(path: Data("kept-\(index)".utf8), reason: viewed) }
            let kept = try writer.roots()
            // A pinned folder whose row the backup holds with its marker.
            _ = try writer.ensureRoot()
            try writer.upsert(
                IndexItem(
                    identifier: "pinned", path: Data("pinned".utf8),
                    parent: IndexWriter.rootIdentifier, type: "directory", pinState: 1))

            // The replica: six folders listed at the top, one inside the pin, one a level
            // deeper, and one empty, which might never have been listed.
            for folder in ["pinned", "pinned/inner", "a", "a/deep", "b", "c", "d", "e", "empty"] {
                try replica.placeInMount(
                    folder, identifier: folder, locationID: locationID, isDirectory: true)
            }
            for file in ["pinned/inner/x.txt", "a/1.txt", "a/deep/1.txt", "b/1.txt", "c/1.txt", "d/1.txt", "e/1.txt"] {
                try replica.placeInMount(file, identifier: file, locationID: locationID)
            }

            let report = await IndexReconcile.reconcileAgainstReplica(
                locationID: locationID, writer: writer, permissions: .mode, identity: .unknown,
                replica: replica, container: GroupContainer(directory: directory), now: 0)
            #expect(report.viewedRestored == 7, "\(report.asJSON)")

            let after = try writer.roots().filter { $0.reason == viewed }
            let paths = after.map { String(decoding: $0.path, as: UTF8.self) }
            #expect(after.count == RootSet.viewedCap)
            #expect(Set(["", "pinned", "a", "b", "c", "d", "e"]).isSubset(of: paths))
            #expect(!paths.contains("a/deep"), "E12: the shallowest go in first")
            #expect(!paths.contains("pinned/inner"), "E12: the pin's watch already covers it")
            #expect(!paths.contains("empty"))
            for row in kept {
                #expect(
                    after.first { $0.path == row.path }?.seenOrder == row.seenOrder,
                    "E12: the walk moves nothing the backup brought back")
            }
            #expect(
                after.max { $0.seenOrder < $1.seenOrder }?.path == Data(),
                "E12: the location root is the most recently seen")
        }

        /// **E12**, the restore's one transaction: the extension's reader is not shut while
        /// a backup goes into an index that opened, so the flag has to arrive with the
        /// backup's rows. At the first statement after the copy, a reader asked for a row
        /// created since the backup stalls on the flag rather than answer `.noSuchItem`,
        /// though the backup was written with the flag clear; the backup is left as it was
        /// and the copy that went in is gone.
        @Test func e12TheFlagGoesInWithTheBackupsRows() async throws {
            let directory = try Self.scratchDirectory("e12-flag")
            defer { try? FileManager.default.removeItem(at: directory) }
            let indexURL = directory.appendingPathComponent("index.sqlite")
            let backupURL = directory.appendingPathComponent("index.sqlite.bak")
            let path = indexURL.path
            do {
                let writer = try IndexWriter(path: path)
                _ = try writer.ensureRoot()
                try writer.upsert(
                    IndexItem(
                        identifier: "kept", path: Data("kept.txt".utf8),
                        parent: IndexWriter.rootIdentifier, type: "file"))
                try writer.backup(to: backupURL)
                try writer.upsert(
                    IndexItem(
                        identifier: "later", path: Data("later.txt".utf8),
                        parent: IndexWriter.rootIdentifier, type: "file"))
                writer.close()
            }
            try Self.damage(indexURL)
            let live = try IndexWriter(path: path)
            let watch = AnswerAfterTheCopy(path: path, identifier: "later")
            live.observeStatements { sql, _ in watch.saw(sql) }
            let result = await IndexReconcile.recoverIfNeeded(
                locationID: "e12", indexURL: indexURL, backupURL: backupURL, writer: live,
                wasReconciling: false, closeReader: {}, reopenReader: {},
                reopen: { try IndexWriter(path: path) })
            live.observeStatements(nil)

            #expect(result.report.state == "restored", "\(result.report.asJSON)")
            #expect(
                watch.answer == "\(IndexError.reconciling)",
                "E12: the restored rows came in with the flag")
            #expect(try IndexReader(path: backupURL.path).isReconciling() == false)
            let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            #expect(
                !left.contains { $0.hasPrefix("index.sqlite.bak.restoring") },
                "the copy that went in is gone: \(left)")
        }

        /// **E12** - the walk holds the runtime. Every change-detection cycle, eviction
        /// pass, upkeep pass and request goes through the location's runtime and its one
        /// `IndexWriter`, whose connection and statement cache are not safe on two threads
        /// at once. The walk's first statement is held up on its way in; a call to the
        /// runtime made meanwhile waits for it instead of using the index beside it, and
        /// both finish once the walk goes on.
        @Test func e12TheReconcileWalkHoldsTheRuntime() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                // So that the first statement the gate sees is the walk's: the detector is
                // paused, and the eviction and upkeep timers wait on a clock nothing moves.
                await detector.setPaused(true)
                try await runtime.markReconciling()

                let gate = StatementGate()
                await runtime.observeStatements { _, _ in gate.holdTheFirst() }
                let walk = Task { await runtime.finishReconcileIfOwed() }
                let holding = await gate.isHolding(within: 5)
                #expect(holding, "the walk ran a statement")
                let answered = Latch()
                let call = Task {
                    _ = try? await runtime.dumpRoots()
                    answered.set()
                }
                let ranBeside = await answered.holds(within: 0.5)
                gate.release()
                let report = await walk.value
                await call.value
                #expect(!ranBeside, "E12: a call used the index while the walk's statement ran")
                #expect(report != nil, "the walk ran to its end")
                #expect(answered.isSet, "the call was answered once the walk went on")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// How the agent answers an `item(for:)` the extension's reader handed it.
        private static func itemAnswer(_ identifier: String, _ runtime: LocationRuntime)
            async -> SSHDriveAgentError?
        {
            do {
                _ = try await runtime.snapshot(identifier: identifier)
                return nil
            } catch let error as NSError {
                return error.sshDriveAgentError
            }
        }

        /// **E12** - the agent refuses the `item(for:)` calls the extension's reader hands
        /// it while the index is reconciled, for a row the walk has not written yet and for
        /// one it has, with `.serverUnreachable`. The reader hands every call over while
        /// `meta.reconciling` is set, and `.noSuchItem` would make the system delete the
        /// user's file (`MQ-011`). Once the walk is done, a row is answered and an
        /// identifier with none is `.noSuchItem`.
        @Test func e12TheAgentRefusesAnItemWhileTheIndexIsReconciled() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                await detector.setPaused(true)
                let readme = try #require(await harness.indexRow("README.txt"))
                let unwritten = UUID().uuidString
                try await runtime.markReconciling()
                #expect(
                    await Self.itemAnswer(unwritten, runtime) == .serverUnreachable,
                    "E12: a row the walk has not written is refused, not .noSuchItem")
                #expect(
                    await Self.itemAnswer(readme.identifier, runtime) == .serverUnreachable,
                    "E12: and so is one it has")

                let report = await runtime.finishReconcileIfOwed()
                #expect(report != nil, "the walk ran to its end")
                #expect(await Self.itemAnswer(readme.identifier, runtime) == nil)
                #expect(await Self.itemAnswer(unwritten, runtime) == .noSuchItem)
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: R40 - The walk a recovery owes outlives the start that took it on

        /// A directory of its own, for a test that drives `recoverIfNeeded` directly.
        private static func scratchDirectory(_ name: String) throws -> URL {
            let directory = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("sshdrive-\(name)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }

        /// An index that has handed out a few anchors, damaged so that it opens and fails
        /// its check with its sequence still readable. Answers the sequence.
        private static func damagedIndex(at url: URL) throws -> Int64 {
            let writer = try IndexWriter(path: url.path)
            _ = try writer.ensureRoot()
            for name in ["a", "b", "c"] { _ = try writer.appendAnchor(identifier: name, kind: .modified) }
            let issued = try writer.issuedAnchorSequence()
            writer.close()
            try damage(url)
            return issued
        }

        private static func size(of url: URL) -> Int {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes?[.size] as? NSNumber)?.intValue ?? -1
        }

        /// **R40**, a start that empties the index and cannot open it again. It leaves the
        /// marker beside the index, holding the sequence the emptied file replaced, and the
        /// reader shut. The next start opens the emptied file as a new database, which passes
        /// its check; it owes the walk all the same, starts the sequence past the replaced
        /// one, lets the reader back in only once the flag is set, and takes the marker off.
        @Test func r40AnEmptiedIndexTheStartCouldNotOpenStillOwesTheWalk() async throws {
            struct Refused: Error {}
            let directory = try Self.scratchDirectory("r40-resume")
            defer { try? FileManager.default.removeItem(at: directory) }
            let indexURL = directory.appendingPathComponent("index.sqlite")
            let backupURL = directory.appendingPathComponent("index.sqlite.bak")
            let path = indexURL.path
            let marker = IndexReconcile.reconcilingMarkerURL(for: indexURL)
            let held = try Self.damagedIndex(at: indexURL)
            let readers = ReaderCalls(path: path)

            let first = try IndexWriter(path: path)
            let failed = await IndexReconcile.recoverIfNeeded(
                locationID: "r40", indexURL: indexURL, backupURL: backupURL, writer: first,
                wasReconciling: false, closeReader: { readers.close() },
                reopenReader: { readers.reopen() }, reopen: { throw Refused() })
            #expect(failed.writer == nil && failed.report.state == "failed")
            #expect(!first.isOpen)
            #expect(Self.size(of: indexURL) == 0, "the file was emptied")
            #expect(
                FileManager.default.contents(atPath: marker.path) == Data(String(held).utf8),
                "R40: the marker holds the walk and the sequence the file replaced")
            #expect(readers.calls == ["close"], "R40: the reader stays shut over the emptied file")

            let second = try IndexWriter(path: path)
            #expect(IndexReconcile.health(of: second) == .healthy, "an emptied file opens as new")
            let resumed = await IndexReconcile.recoverIfNeeded(
                locationID: "r40", indexURL: indexURL, backupURL: backupURL, writer: second,
                wasReconciling: second.isReconciling, closeReader: { readers.close() },
                reopenReader: { readers.reopen() }, reopen: { try IndexWriter(path: path) })
            #expect(resumed.writer === second)
            #expect(resumed.report.state == "resumed", "\(resumed.report.asJSON)")
            #expect(second.isReconciling, "R40: the next start owes the walk")
            #expect(
                !FileManager.default.fileExists(atPath: marker.path),
                "R40: the flag holds the debt once it is set")
            #expect(
                readers.calls == ["close", "reopen after the flag"],
                "R40: the reader comes back once the flag is set, and not before")
            #expect(try second.issuedAnchorSequence() > held)
            try second.setReconciling(false)
            #expect(throws: IndexError.syncAnchorExpired, "R40: the anchor the system holds expires") {
                try second.changes(since: held)
            }
        }

        /// **R40**, a marker that cannot be written: the directory takes no new file, though
        /// the index in it can still be written. The recovery stops before it touches the
        /// database. The file is as it was, the reader was never shut, and the next start
        /// finds the same damage and tries again.
        @Test(.enabled(if: getuid() != 0, "root writes through the directory's mode"))
        func r40ARecoveryThatCannotRecordItsDebtLeavesTheIndexAlone() async throws {
            let directory = try Self.scratchDirectory("r40-marker")
            let files = FileManager.default
            defer {
                try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
                try? files.removeItem(at: directory)
            }
            let indexURL = directory.appendingPathComponent("index.sqlite")
            let path = indexURL.path
            _ = try Self.damagedIndex(at: indexURL)
            let readers = ReaderCalls(path: path)
            let writer = try IndexWriter(path: path)
            try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
            let result = await IndexReconcile.recoverIfNeeded(
                locationID: "r40", indexURL: indexURL,
                backupURL: directory.appendingPathComponent("index.sqlite.bak"), writer: writer,
                wasReconciling: false, closeReader: { readers.close() },
                reopenReader: { readers.reopen() }, reopen: { try IndexWriter(path: path) })
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)

            #expect(result.writer == nil && result.report.state == "failed")
            #expect(!writer.isOpen)
            #expect(readers.calls.isEmpty, "R40: the reader was never shut")
            #expect(Self.size(of: indexURL) > 0, "R40: the index was not emptied")
            let again = try IndexWriter(path: path)
            #expect(
                IndexReconcile.health(of: again) == .corrupt,
                "R40: the next start finds the same damage")
        }

        /// **R40**, the next start: an earlier one wrote the marker and did not live to set
        /// the flag, leaving an index that opens and passes its check, so nothing but the
        /// marker says a walk is owed. The start that finds it starts the anchor sequence
        /// past the number in it, sets the flag and only then lets the reader back in; the
        /// walk runs, and `status` says what happened.
        @Test func r40AStartFinishesTheRecoveryAnEarlierOneBegan() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let indexURL = try harness.base.environment.container.indexURL(
                    locationID: harness.location.id)
                let marker = IndexReconcile.reconcilingMarkerURL(for: indexURL)
                let held = try await harness.currentRuntime().currentSequence()
                // The number the earlier start read off the database it replaced.
                let replaced = held + 1_000
                #expect(
                    FileManager.default.createFile(
                        atPath: marker.path, contents: Data(String(replaced).utf8)))
                try await harness.restartAgent()
                let runtime = try await harness.currentRuntime()

                #expect(await runtime.isReconciling == false, "R40: the walk ran and cleared the flag")
                #expect(!FileManager.default.fileExists(atPath: marker.path))
                #expect(try await runtime.currentSequence() > replaced)
                #expect(
                    await Self.isExpired(held, harness),
                    "R40: the anchor the system holds is answered syncAnchorExpired")
                #expect(
                    harness.base.readerPeers.calls == [.reopen],
                    "R40: the reader an earlier start shut is let back in")
                #expect(
                    await Self.backups(runtime)["reconcile"] == 1,
                    "R40: the walk ran and was backed up")
                let row = try await harness.statusRow()
                #expect(
                    (row["indexRecovery"] as? String)?.hasPrefix(
                        "a recovery an earlier start began had not finished when the location "
                            + "started; reconciled against the replica") == true,
                    "R40: \(row["indexRecovery"] ?? "nothing")")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: E13 - An anchor expiry anchors every row again

        /// Everything the system reads from `anchor` on, page by page, as the extension does.
        private static func changes(since anchor: Int64, _ runtime: LocationRuntime)
            async throws -> (names: Set<String>, identifiers: Set<String>)
        {
            var names: Set<String> = []
            var identifiers: Set<String> = []
            var from = anchor
            while true {
                let page = try await runtime.workingSetChanges(since: from)
                for item in page.items {
                    names.insert(item.filename)
                    identifiers.insert(item.identifier)
                }
                from = page.newAnchor
                if !page.hasMore { return (names, identifiers) }
            }
        }

        /// **E13** - two files reach the index, and the system, holding the anchor from
        /// before them, reads nothing; the Mac then sleeps 31 days and the prune at the wake
        /// expires that anchor. The first file's anchor has gone, the second's is the newest
        /// the prune keeps, and the fresh anchor is past both. The catch-up walk the expiry
        /// starts has nothing to change, since the index already has both files, so the
        /// agent anchors every row the system holds again, after the fresh anchor. The files
        /// and the location root reach the system from it, a link that leaves the share,
        /// whose name the index holds hidden, does not, and the working set is signalled.
        @Test func e13AnAnchorExpiryAnchorsEveryRowAgain() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                harness.host.sftp.putSymlink("e13-out", target: "/etc/passwd")
                let settled = try await harness.start()
                #expect(settled, "E13: the location is at the sweep tier")
                let runtime = try await harness.currentRuntime()
                let link = try #require(await harness.indexRow("e13-out"))
                #expect(link.hidden != 0, "E13: the link's name is held hidden")
                let held = try await runtime.currentSequence()

                harness.host.writeFile("e13-a.txt", text: "a\n")
                harness.host.writeFile("e13-b.txt", text: "b\n")
                let seen = try await harness.run(
                    until: {
                        let a = await harness.indexRow("e13-a.txt")
                        let b = await harness.indexRow("e13-b.txt")
                        return a != nil && b != nil
                    },
                    within: 120)
                #expect(seen, "E13: the sweep found both files")

                try await harness.sleepMac()
                harness.passTimeAsleep(31 * 86400)
                try await harness.wakeMac()
                let pruned = try await harness.run(
                    until: { await Self.isExpired(held, harness) }, within: 60)
                #expect(pruned, "E13: the prune at the wake expired the anchor the system held")
                try await harness.run(for: 120)

                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                await detector.setPaused(true)
                let fresh = try await runtime.currentSequence()
                let signalsBefore = Self.workingSetSignals(harness)
                let manager = harness.manager
                let locationID = harness.location.id
                _ = try await harness.perform("the expiry report") {
                    try await manager.workingSetAnchorExpired(
                        locationID: locationID, freshAnchor: String(fresh))
                }
                let read = try await Self.changes(since: fresh, runtime)
                #expect(
                    read.names.isSuperset(of: ["e13-a.txt", "e13-b.txt"]),
                    "E13: both files reach the system from the fresh anchor")
                #expect(
                    read.identifiers.contains(IndexWriter.rootIdentifier),
                    "E13: so does the location root")
                #expect(
                    !read.identifiers.contains(link.identifier),
                    "E13: the hidden link is not shown to the system")
                #expect(
                    Self.workingSetSignals(harness) > signalsBefore,
                    "E13: the working set is signalled for them")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: E14 - A re-anchor is not pruned by the row cap

        /// **E14** - a location with more rows than the anchor cap: ten files against a
        /// cap of three. A prune expires the anchor the system holds, and the expiry's
        /// re-anchor writes an anchor for every row, more than the cap. Pruned to the cap
        /// alone, the next prune would take the fresh anchor they follow, the system would
        /// be expired again, and the agent would re-anchor again, at every prune. The
        /// newest re-anchor is kept on top of the cap instead, so the prunes that follow,
        /// the next day's and the next start's, leave the fresh anchor where it was, and
        /// every file is still read from it.
        @Test func e14AReanchorIsNotPrunedByTheRowCap() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let held = try await runtime.currentSequence()
                let names = (0..<10).map { "e14-\($0).txt" }
                for name in names { harness.host.writeFile(name, text: "\(name)\n") }
                let seen = try await harness.run(
                    until: {
                        for name in names {
                            if await harness.indexRow(name) == nil { return false }
                        }
                        return true
                    },
                    within: 120)
                #expect(seen, "E14: the sweep found every file")
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                await detector.setPaused(true)

                let cap: Int64 = 3
                #expect(await runtime.pruneAnchors(maximumRows: cap) > 0)
                #expect(
                    await Self.isExpired(held, harness),
                    "E14: the prune expired the anchor the system held")

                let fresh = try await runtime.currentSequence()
                let manager = harness.manager
                let locationID = harness.location.id
                _ = try await harness.perform("the expiry report") {
                    try await manager.workingSetAnchorExpired(
                        locationID: locationID, freshAnchor: String(fresh))
                }
                #expect(
                    try await runtime.currentSequence() - fresh > cap,
                    "E14: the re-anchor wrote more anchors than the cap")

                for prune in ["the next day's", "the next start's"] {
                    await runtime.pruneAnchors(maximumRows: cap)
                    #expect(
                        await Self.isExpired(fresh, harness) == false,
                        "E14: \(prune) prune leaves the fresh anchor where it was")
                }
                let read = try await Self.changes(since: fresh, runtime)
                #expect(
                    Set(names).isSubset(of: read.names), "E14: every file is read from it")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: A13 - An expiry reports a deletion whose anchor was pruned

        /// Every identifier the system is told is deleted from `anchor` on, page by page.
        private static func deletions(since anchor: Int64, _ runtime: LocationRuntime)
            async throws -> Set<String>
        {
            var deleted: Set<String> = []
            var from = anchor
            while true {
                let page = try await runtime.workingSetChanges(since: from)
                deleted.formUnion(page.deleted)
                from = page.newAnchor
                if !page.hasMore { return deleted }
            }
        }

        /// **A13** - a file and a folder are deleted on the server and their rows go,
        /// and the system, holding the anchor from before, reads nothing; a prune then
        /// takes that anchor. The fresh anchor the expiry hands out starts after the
        /// deletion anchors, and the rows are gone, so neither the catch-up walk nor the
        /// re-anchor has anything to say about them. The walk of the mount that follows
        /// finds both still in the replica with no row and anchors them, so the system
        /// is told they are deleted, and the working set is signalled. It does not go
        /// into the folder, which goes with what is in it, and it leaves alone the rows
        /// the index holds, a `.DS_Store` the system never handed over, and a new file
        /// waiting for its `createItem`.
        @Test func a13AnExpiryReportsADeletionWhoseAnchorWasPruned() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                harness.host.writeFile("a13-gone.txt", text: "gone\n")
                harness.host.makeDirectory("a13-dir")
                harness.host.writeFile("a13-dir/inner.txt", text: "inner\n")
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let folder = try #require(await harness.indexRow("a13-dir"))
                try await harness.perform("opening a13-dir") {
                    _ = try await runtime.enumerateItems(
                        container: folder.identifier, pageToken: nil)
                }

                // The system holds what the agent listed, a `.DS_Store` it never handed
                // the extension, and a new file it has not uploaded yet.
                let locationID = harness.location.id
                let replica = harness.replica
                var held: [String: String] = [:]
                for path in ["README.txt", "notes.txt", "old.txt", "docs", "a13-gone.txt",
                             "a13-dir", "a13-dir/inner.txt"] {
                    let row = try #require(await harness.indexRow(path), "\(path) has a row")
                    held[path] = row.identifier
                    try replica.placeInMount(
                        path, identifier: row.identifier, locationID: locationID,
                        isDirectory: row.type == "directory")
                }
                try replica.placeInMount(
                    ".DS_Store", identifier: "a13-ds-store", locationID: locationID)
                try replica.placeInMount(
                    "a13-new.txt", identifier: "a13-new", locationID: locationID)
                replica.setPending(["a13-new"], locationID: locationID)
                let systemAnchor = try await runtime.currentSequence()

                harness.host.delete("a13-gone.txt")
                harness.host.delete("a13-dir")
                let gone = try await harness.run(
                    until: {
                        let file = await harness.indexRow("a13-gone.txt")
                        let directory = await harness.indexRow("a13-dir")
                        return file == nil && directory == nil
                    },
                    within: 120)
                #expect(gone, "A13: the sweep deleted both rows")
                let detector = try #require(
                    await harness.manager.detector(locationID: locationID))
                await detector.setPaused(true)
                #expect(await runtime.pruneAnchors(maximumRows: 1) > 0)
                #expect(
                    await Self.isExpired(systemAnchor, harness),
                    "A13: the prune expired the anchor the system held")

                let fresh = try await runtime.currentSequence()
                let signalsBefore = Self.workingSetSignals(harness)
                let manager = harness.manager
                _ = try await harness.perform("the expiry report") {
                    try await manager.workingSetAnchorExpired(
                        locationID: locationID, freshAnchor: String(fresh))
                }
                let goneFile = try #require(held["a13-gone.txt"])
                let goneFolder = try #require(held["a13-dir"])
                let deleted = try await Self.deletions(since: fresh, runtime)
                #expect(
                    deleted == [goneFile, goneFolder],
                    "A13: the system is told of both deletions, and of nothing else: \(deleted)")
                #expect(
                    Self.workingSetSignals(harness) > signalsBefore,
                    "A13: the working set is signalled for them")
                #expect(await !runtime.isReconciling, "A13: the walk sets no meta.reconciling")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: E15 - A replaced sequence that cannot be read still expires every anchor

        /// Damages the index so that it still opens but its anchor sequence cannot be read:
        /// the root page of `sqlite_sequence` is overwritten, so a read of it fails
        /// `SQLITE_CORRUPT`, and `PRAGMA integrity_check` fails the same way. No connection
        /// may be open on the index (`zeroRootPage`).
        static func damageTheSequence(_ url: URL) throws {
            try zeroRootPage(of: "sqlite_sequence", in: url)
        }

        /// Writes files on the server until the location's anchor sequence is past `held`:
        /// the walk and the sweeps write anchors before the system asks, and here they
        /// write more than the replaced sequence had issued since the backup.
        private static func writeAnchorsPast(
            _ held: Int64, _ harness: ResilienceHarness, prefix: String
        ) async throws -> Bool {
            for round in 1 ... 8 {
                if try await harness.currentRuntime().currentSequence() > held { return true }
                let names = (1 ... 5).map { "\(prefix)-more-\(round)-\($0).txt" }
                for name in names { harness.host.writeFile(name, text: "more\n") }
                let last = names[names.count - 1]
                _ = try await harness.run(
                    until: { await harness.indexRow(last) != nil }, within: 120)
            }
            return try await harness.currentRuntime().currentSequence() > held
        }

        /// Whether the agent said the replaced sequence could not be read, and from where
        /// it started the new one.
        private static func loggedTheMargin(_ harness: ResilienceHarness, from: String) -> Bool {
            harness.log.messages().contains {
                $0.contains("the anchor sequence of the index being replaced could not be read")
                    && $0.contains("\(IndexWriter.unreadSequenceMargin) past \(from)")
            }
        }

        /// **E15** - the index moves on past its backup and the system reads its anchor.
        /// The index is then damaged so that it still opens but its anchor sequence cannot
        /// be read, and the agent restarts. The restore starts the sequence
        /// `unreadSequenceMargin` past the backup's own, so the anchor the system holds is
        /// answered `.syncAnchorExpired` even once the new sequence has written more
        /// anchors than the replaced one had issued since the backup; and the agent says
        /// why the numbers jumped.
        @Test func e15ARestoreThatCannotReadTheReplacedSequenceExpiresEveryAnchor() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                #expect(try await harness.currentRuntime().backupIndex(reason: "E15"))
                let backupSequence = try await harness.currentRuntime().currentSequence()
                let indexURL = try harness.base.environment.container.indexURL(
                    locationID: harness.location.id)
                for name in ["e15-1.txt", "e15-2.txt", "e15-3.txt"] {
                    harness.host.writeFile(name, text: "after the backup\n")
                }
                let seen = try await harness.run(
                    until: { await harness.indexRow("e15-3.txt") != nil }, within: 120)
                #expect(seen, "E15: the sweep found the new files")
                let held = try await harness.currentRuntime().currentSequence()
                #expect(held > backupSequence, "E15: the index issued anchors past its backup")

                try await harness.restartAgent(whileStopped: {
                    try Self.damageTheSequence(indexURL)
                })

                #expect(
                    try await Self.writeAnchorsPast(held, harness, prefix: "e15"),
                    "E15: the new sequence wrote past the anchor the system holds")
                #expect(
                    await Self.isExpired(held, harness),
                    "E15: the anchor the system holds is answered syncAnchorExpired")
                // On Darwin `Log.*` is `os.Logger`, whose lines never reach a capture
                // (`Logging/LogCapture.swift`), so this half is the Linux build's.
                #if !canImport(os)
                    #expect(
                        Self.loggedTheMargin(harness, from: "the backup's"),
                        "E15: the agent said the replaced sequence could not be read")
                #endif
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        private static func workingSetSignals(_ harness: ResilienceHarness) -> Int {
            let locationID = harness.location.id
            return harness.replica.calls.filter {
                if case .signalEnumerator(let location, _) = $0 { return location == locationID }
                return false
            }.count
        }

        // MARK: E16 - Change detection waits for the reconcile walk

        /// **E16** - an agent stops with `meta.reconciling` set, and the server deletes a file
        /// in `docs`, a folder opened in Finder, ten minutes before the agent comes back. The
        /// system still shows the file, since it is refused the working set until the walk
        /// ends, so the replica holds it. The walk is held on its first question to the system
        /// until the restarted agent's first cycle has come due. That cycle lists nothing: had
        /// it listed `docs`, it would have deleted the row, the walk would have written it
        /// back from the replica, and every later sweep's window would have started at the
        /// stamp that cycle stored, after the deletion. The full sweep after the walk deletes
        /// the row. The file is in `docs` because every agent start writes the rename probe's
        /// files in the location root, which a sweep of any window then lists (`R35`).
        @Test func e16ChangeDetectionWaitsForTheReconcileWalk() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let docs = try await runtime.identifier(forPath: "docs").identifier
                try await harness.perform("opening docs in Finder") {
                    _ = try await runtime.enumerateItems(container: docs, pageToken: nil)
                }
                let file = try #require(await harness.indexRow("docs/a.txt"))
                let locationID = harness.location.id
                try harness.replica.placeInMount(
                    "docs", identifier: docs, locationID: locationID, isDirectory: true)
                try harness.replica.placeInMount(
                    "docs/a.txt", identifier: file.identifier, locationID: locationID)
                // The agent stops here: no cycle of its own runs past this point.
                let detector = try #require(
                    await harness.manager.detector(locationID: locationID))
                await detector.setPaused(true)
                try await runtime.markReconciling()
                #expect(harness.host.delete("docs/a.txt"))
                try await harness.run(for: 600)

                let root = IndexWriter.rootIdentifier
                let held = Latch()
                harness.replica.setOnUserVisibleURL { _, identifier in
                    guard identifier == root, !held.isSet else { return }
                    held.set()
                    let deadline = Date().addingTimeInterval(20)
                    while Date() < deadline {
                        let status = await harness.detectorStatus()
                        let ran = status["cycles"] as? Int ?? 0
                        let waited = status["cyclesHeldForReconcile"] as? Int ?? 0
                        if ran + waited > 0 { return }
                        try? await Task.sleep(nanoseconds: 2_000_000)
                    }
                }
                try await harness.restartAgent()
                harness.replica.setOnUserVisibleURL(nil)
                #expect(held.isSet, "the walk asked for the domain root")
                let gone = try await harness.run(
                    until: { await harness.indexRow("docs/a.txt") == nil }, within: 120)
                #expect(gone, "E16: the row of the file the server deleted is gone")
                let status = await harness.detectorStatus()
                #expect(status["heldForReconcile"] == nil, "E16: the walk released the detector")
                let reason = (status["lastCycle"] as? [String: Any])?["reason"] as? String ?? ""
                #expect(
                    reason.contains("the reconcile walk"),
                    "E16: a full sweep followed the walk: \(reason)")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **E16** - a walk asked for while one runs is not started beside it, and none is
        /// owed. Each walk clears `meta.reconciling` at its own end, so the first to finish
        /// would let requests and change detection back in while the other was still
        /// writing rows; and a walk owed past the running one's end would have the flag
        /// down and nothing to run it.
        @Test func e16ASecondWalkIsNotStartedBesideTheFirst() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                await detector.setPaused(true)
                try await runtime.markReconciling()

                let root = IndexWriter.rootIdentifier
                let entered = Latch()
                let release = Latch()
                harness.replica.setOnUserVisibleURL { _, identifier in
                    guard identifier == root, !entered.isSet else { return }
                    entered.set()
                    _ = await release.holds(within: 20)
                }
                let first = Task { await runtime.finishReconcileIfOwed() }
                #expect(await entered.holds(within: 10), "the first walk is under way")
                #expect(
                    try await runtime.markReconciling() == false,
                    "E16: no walk is owed beside the one running")
                let second = await runtime.finishReconcileIfOwed()
                release.set()
                let report = await first.value
                harness.replica.setOnUserVisibleURL(nil)
                #expect(second == nil, "E16: no second walk was started beside the first")
                #expect(report?["state"] as? String == "reconciled", "the first walk finished")
                #expect(await !runtime.isReconciling)
                #expect(
                    await runtime.finishReconcileIfOwed() == nil,
                    "E16: no walk is left owed once the first has finished")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **E16** - `sshdrive debug reconcile` while a walk runs answers that one is under
        /// way, with `--force` or without, and leaves no walk of its own owed. Change
        /// detection stays held until the running walk ends, and is released then.
        @Test func e16DebugReconcileDuringAWalkLeavesItAlone() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let manager = harness.manager
                let locationID = harness.location.id
                let name = harness.location.displayName
                let detector = try #require(await manager.detector(locationID: locationID))
                try await harness.perform("holding change detection for a walk") {
                    await detector.holdForReconcile()
                    try await runtime.markReconciling()
                }

                let root = IndexWriter.rootIdentifier
                let entered = Latch()
                let release = Latch()
                harness.replica.setOnUserVisibleURL { _, identifier in
                    guard identifier == root, !entered.isSet else { return }
                    entered.set()
                    _ = await release.holds(within: 20)
                }
                let first = Task { await manager.finishReconcile(runtime, locationID: locationID) }
                #expect(await entered.holds(within: 10), "the walk is under way")

                for force in [false, true] {
                    let arguments = force ? ["name": name, "force": "true"] : ["name": name]
                    let answer = try await harness.perform("debug reconcile, force \(force)") {
                        try await AgentCommandContext.with(manager) {
                            try await ControlCommands.run(
                                command: "debug.reconcile", arguments: arguments)
                        }
                    }
                    let json = try JSONSerialization.jsonObject(with: answer) as? [String: Any]
                    let report = json?["report"] as? [String: Any]
                    #expect(
                        report?["state"] as? String == "a walk is under way",
                        "E16: debug reconcile, force \(force), names the walk under way")
                }
                #expect(
                    await detector.status()["heldForReconcile"] as? Bool == true,
                    "detection is held while the walk runs")

                release.set()
                let report = await first.value
                harness.replica.setOnUserVisibleURL(nil)
                #expect(report?["state"] as? String == "reconciled", "the walk finished")
                #expect(await !runtime.isReconciling)
                #expect(
                    await runtime.finishReconcileIfOwed() == nil,
                    "E16: the forced command left no walk owed")
                #expect(
                    await detector.status()["heldForReconcile"] == nil,
                    "the walk's end released change detection")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **E16** - the helper's events wait for the walk as well, and are applied before
        /// the full sweep that follows it. `docs` is open in Finder and watched by the
        /// helper; `sshdrive debug reconcile --force` runs the walk, and while it is held on
        /// its first question to the system the server renames `docs/a.txt` to
        /// `docs/c.txt`. Applied beside the walk, the rename would move the row, the walk
        /// would write it back at `docs/a.txt` from the replica, and the sweep would read
        /// `docs/c.txt` as a new item. Applied after it, the item keeps its identifier.
        @Test func e16TheHelperEventsWaitForTheWalk() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                let running = try await harness.run(
                    until: { await harness.helperIsRunning() }, within: 30)
                #expect(running, "the helper is running")
                let runtime = try await harness.currentRuntime()
                let locationID = harness.location.id
                let detector = try #require(
                    await harness.manager.detector(locationID: locationID))
                let docs = try await runtime.identifier(forPath: "docs").identifier
                try await harness.perform("opening docs in Finder, and a cycle that watches it") {
                    _ = try await runtime.enumerateItems(container: docs, pageToken: nil)
                    _ = await detector.runCycle()
                }
                let file = try #require(await harness.indexRow("docs/a.txt"))
                try harness.replica.placeInMount(
                    "docs", identifier: docs, locationID: locationID, isDirectory: true)
                try harness.replica.placeInMount(
                    "docs/a.txt", identifier: file.identifier, locationID: locationID)

                let root = IndexWriter.rootIdentifier
                let held = Latch()
                harness.replica.setOnUserVisibleURL { _, identifier in
                    guard identifier == root, !held.isSet else { return }
                    held.set()
                    _ = harness.host.rename("docs/a.txt", to: "docs/c.txt")
                    let deadline = Date().addingTimeInterval(20)
                    while Date() < deadline {
                        let status = await harness.detectorStatus()
                        if status["queuedHelperEvents"] as? Int ?? 0 > 0 { return }
                        if await harness.indexRow("docs/c.txt") != nil { return }
                        try? await Task.sleep(nanoseconds: 2_000_000)
                    }
                }
                let manager = harness.manager
                let name = harness.location.displayName
                _ = try await harness.perform("debug reconcile --force") {
                    try await AgentCommandContext.with(manager) {
                        try await ControlCommands.run(
                            command: "debug.reconcile", arguments: ["name": name, "force": "true"])
                    }
                }
                harness.replica.setOnUserVisibleURL(nil)
                #expect(held.isSet, "the walk asked for the domain root")
                let settled = try await harness.run(
                    until: {
                        let last = await harness.detectorStatus()["lastCycle"] as? [String: Any]
                        let reason = last?["reason"] as? String ?? ""
                        return await harness.indexRow("docs/c.txt") != nil
                            && reason.contains("the reconcile walk")
                    },
                    within: 60)
                #expect(settled, "the rename was applied and the full sweep ran")
                #expect(await harness.indexRow("docs/a.txt") == nil)
                #expect(
                    await harness.indexRow("docs/c.txt")?.identifier == file.identifier,
                    "E16: the renamed item kept its identifier")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: E17 - A walk that cannot run is still owed

        /// **E17** - the walk cannot find the mount: the system has no manager for the
        /// domain when the walk asks for its root, so the walk runs nothing and
        /// `meta.reconciling` stays set. Every request is still refused and change
        /// detection still held, and the walk is still owed: `sshdrive debug reconcile`,
        /// without `--force`, runs it once the domain answers, and its end lets requests
        /// and change detection back in.
        @Test func e17AWalkThatCannotFindTheMountIsStillOwed() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let locationID = harness.location.id
                let detector = try #require(
                    await harness.manager.detector(locationID: locationID))

                harness.replica.setUnmanaged(locationID)
                let failed = try await Self.debugReconcile(harness, force: true)
                harness.replica.setUnmanaged(locationID, false)
                #expect(failed["state"] as? String == "failed", "the walk did not run: \(failed)")
                #expect(await runtime.isReconciling, "the flag stays set")
                await #expect(throws: (any Error).self, "every request stays refused") {
                    _ = try await runtime.enumerateItems(
                        container: IndexWriter.rootIdentifier, pageToken: nil)
                }
                #expect(
                    await detector.status()["heldForReconcile"] as? Bool == true,
                    "change detection stays held")

                let owed = try await Self.debugReconcile(harness, force: false)
                #expect(
                    owed["state"] as? String == "reconciled",
                    "E17: the walk that did not run was still owed, and ran: \(owed)")
                #expect(await !runtime.isReconciling, "E17: the walk cleared the flag")
                #expect(
                    await detector.status()["heldForReconcile"] == nil,
                    "E17: the walk's end released change detection")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: E18 - A forced walk asked for as a walk ends keeps its hold

        /// **E18** - `sshdrive debug reconcile --force` takes its hold as a walk ends, and
        /// sets the flag only after that walk's end has read it clear. The walk's release
        /// and the command's hold take turns, so the release leaves the command's hold in
        /// place, and the forced walk runs with change detection held. What keeps the
        /// command between its hold and its flag here is a cycle under way, which the hold
        /// waits for; the first walk runs without a hold of its own, so that the cycle can
        /// be under way while it walks.
        @Test func e18AForcedWalkAskedForAsAWalkEndsKeepsItsHold() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let manager = harness.manager
                let locationID = harness.location.id
                let name = harness.location.displayName
                let detector = try #require(await manager.detector(locationID: locationID))
                await detector.setPaused(true)

                // A cycle under way, held at its question for the materialized set.
                let cycleEntered = Latch()
                let cycleGoes = Latch()
                harness.replica.setOnMaterializedIdentifiers { _ in
                    guard !cycleEntered.isSet else { return }
                    cycleEntered.set()
                    _ = await cycleGoes.holds(within: 30)
                }
                let cycle = Task { await detector.runCycle() }
                #expect(await cycleEntered.holds(within: 10), "a cycle is under way")

                // The first walk, held at its first question to the system. The forced
                // walk's first question looks at change detection.
                let root = IndexWriter.rootIdentifier
                let walkEntered = Latch()
                let walkGoes = Latch()
                let forcedWalkHeld = Latch()
                harness.replica.setOnUserVisibleURL { _, identifier in
                    guard identifier == root else { return }
                    if !walkEntered.isSet {
                        walkEntered.set()
                        _ = await walkGoes.holds(within: 30)
                    } else if await detector.status()["heldForReconcile"] as? Bool == true {
                        forcedWalkHeld.set()
                    }
                }
                try await runtime.markReconciling()
                let first = Task { await manager.finishReconcile(runtime, locationID: locationID) }
                #expect(await walkEntered.holds(within: 10), "the first walk is under way")

                let forced = Task {
                    try await AgentCommandContext.with(manager) {
                        try await ControlCommands.run(
                            command: "debug.reconcile", arguments: ["name": name, "force": "true"])
                    }
                }
                let holding = await Self.eventually(within: 10) {
                    await detector.status()["heldForReconcile"] as? Bool == true
                }
                #expect(holding, "the command holds change detection and waits for the cycle")

                walkGoes.set()
                let walked = await Self.eventually(within: 10) {
                    let walking = await runtime.isWalking
                    let reconciling = await runtime.isReconciling
                    return !walking && !reconciling
                }
                #expect(walked, "the first walk ended and cleared the flag")
                let released = await Self.eventually(within: 2) {
                    await detector.status()["heldForReconcile"] == nil
                }
                #expect(!released, "E18: the first walk's end left the command's hold in place")

                cycleGoes.set()
                _ = await cycle.value
                let answer = try await forced.value
                _ = await first.value
                harness.replica.setOnUserVisibleURL(nil)
                harness.replica.setOnMaterializedIdentifiers(nil)
                let json = try JSONSerialization.jsonObject(with: answer) as? [String: Any]
                let report = json?["report"] as? [String: Any]
                #expect(report?["state"] as? String == "reconciled", "the forced walk ran")
                #expect(forcedWalkHeld.isSet, "E18: the forced walk ran with change detection held")
                #expect(await !runtime.isReconciling)
                #expect(
                    await detector.status()["heldForReconcile"] == nil,
                    "E18: the forced walk's end released change detection")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: E19 - A rebuilt index keeps each downloaded file one more TTL

        /// **E19** - the walk writes a row for each item the replica holds and the index
        /// does not, and the index has no record of when any of them was fetched. A file
        /// the system holds the content of takes the walk's time as its last fetch, so the
        /// eviction pass measures it from the walk and keeps it for one more TTL; a file it
        /// holds no content for takes none, and neither does a directory. Measured from its
        /// month-old mtime alone, the downloaded file would go at the first pass.
        @Test func e19ARebuiltIndexKeepsEachDownloadedFileOneMoreTTL() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(
                nickname: "nas", backend: .fake, cacheTTL: .oneHour)
            let runtime = try harness.makeRuntime(
                location: location, transport: FakeTransport(root: "/srv/fake"))
            try await runtime.start()
            let replica = harness.replica
            let now = harness.clock.now()
            let monthAgo = now - 30 * 86400
            try replica.placeInMount(
                "docs", identifier: "docs", locationID: location.id, isDirectory: true)
            for file in ["docs/held.txt", "docs/dataless.txt"] {
                try replica.placeInMount(file, identifier: file, locationID: location.id)
                try FileManager.default.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: monthAgo)],
                    ofItemAtPath: replica.placedURL(file, locationID: location.id).path)
            }
            replica.setMaterialized(["docs/held.txt"], locationID: location.id)
            replica.setReplicaTimes(
                identifier: "docs/held.txt", atime: monthAgo, mtime: monthAgo,
                locationID: location.id)

            try await runtime.markReconciling()
            let report = await runtime.finishReconcileIfOwed() ?? [:]
            #expect(report["state"] as? String == "reconciled", "\(report)")
            #expect(report["rowsCreated"] as? Int == 3, "\(report)")
            #expect(report["downloadedRows"] as? Int == 1, "E19: \(report)")
            let rows = try await runtime.evictionRows(
                identifiers: ["docs", "docs/held.txt", "docs/dataless.txt"])
            func lastFetch(_ identifier: String) -> Double? {
                rows.first { $0.identifier == identifier }?.lastFetch
            }
            #expect(rows.count == 3)
            #expect(lastFetch("docs/held.txt") == now, "E19: the walk's time")
            #expect(lastFetch("docs/dataless.txt") == nil, "E19: no content, no fetch")
            #expect(lastFetch("docs") == nil)

            let evictor = CacheEvictor(
                locationID: location.id, runtime: runtime, ttl: .oneHour,
                environment: harness.environment)
            let within = await evictor.runPass(reason: "e19", now: now + 3000)
            #expect(within["evicted"] as? Int == 0, "E19: evicted within a TTL of the walk")
            #expect(replica.evictedIdentifiers.isEmpty)
            let past = await evictor.runPass(reason: "e19-later", now: now + 3700)
            #expect(past["evicted"] as? Int == 1, "E19: \(past)")
            #expect(replica.evictedIdentifiers == ["docs/held.txt"])
        }

        /// Polls `condition` in real time for up to `seconds`.
        private static func eventually(
            within seconds: Double, _ condition: @Sendable () async -> Bool
        ) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if await condition() { return true }
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            return await condition()
        }

        /// `sshdrive debug reconcile <name>`, with `--force` or without, and the report of
        /// the walk it ran, or of why it ran none.
        private static func debugReconcile(
            _ harness: ResilienceHarness, force: Bool
        ) async throws -> [String: Any] {
            let manager = harness.manager
            let name = harness.location.displayName
            let arguments = force ? ["name": name, "force": "true"] : ["name": name]
            let answer = try await harness.perform("debug reconcile, force \(force)") {
                try await AgentCommandContext.with(manager) {
                    try await ControlCommands.run(command: "debug.reconcile", arguments: arguments)
                }
            }
            let json = try JSONSerialization.jsonObject(with: answer) as? [String: Any]
            return json?["report"] as? [String: Any] ?? [:]
        }
    }
}

/// Holds the first statement it is called for, on whatever thread runs it, until
/// `release()`, and lets every later one through. The hold gives up after ten seconds, so
/// a test that never releases it fails instead of hanging the suite.
private final class StatementGate: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = false
    private var holding = false
    private let released = DispatchSemaphore(value: 0)

    func holdTheFirst() {
        let first = lock.withLock { () -> Bool in
            defer { seen = true }
            return !seen
        }
        guard first else { return }
        lock.withLock { holding = true }
        _ = released.wait(timeout: .now() + 10)
        lock.withLock { holding = false }
    }

    func release() { released.signal() }

    /// Whether a statement is held, polled in real time for up to `seconds`.
    func isHolding(within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if lock.withLock({ holding }) { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return lock.withLock { holding }
    }
}

/// The reader callbacks one recovery made, in order. A reopen records whether the flag was
/// set when it came, read through a connection of its own as the extension's reader reads it.
private final class ReaderCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    private let path: String

    init(path: String) { self.path = path }

    var calls: [String] { lock.withLock { list } }

    func close() { lock.withLock { list.append("close") } }

    func reopen() {
        let flag = (try? IndexReader(path: path).isReconciling()) ?? false
        lock.withLock { list.append(flag ? "reopen after the flag" : "reopen before the flag") }
    }
}

/// What a reader of its own answers for `identifier`, as the extension's `item(for:)` asks
/// it, at the first statement the writer runs after the restore's copy. The recovery's last
/// statement before the copy is its read of the replaced sequence, and the copy itself runs
/// no statement of the writer's.
private final class AnswerAfterTheCopy: @unchecked Sendable {
    private let lock = NSLock()
    private let path: String
    private let identifier: String
    private var sequenceRead = false
    private var recorded: String?

    init(path: String, identifier: String) {
        self.path = path
        self.identifier = identifier
    }

    var answer: String? { lock.withLock { recorded } }

    func saw(_ sql: String) {
        let ask = lock.withLock { () -> Bool in
            guard recorded == nil else { return false }
            if !sequenceRead {
                sequenceRead = sql.contains("sqlite_sequence")
                return false
            }
            return true
        }
        guard ask else { return }
        let answer: String
        do {
            _ = try IndexReader(path: path).item(identifier: identifier)
            answer = "the row"
        } catch {
            answer = "\(error)"
        }
        lock.withLock { recorded = answer }
    }
}

/// A flag one task sets and another waits for in real time.
private final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() { lock.withLock { value = true } }

    var isSet: Bool { lock.withLock { value } }

    /// Whether the flag is set within `seconds` of real time.
    func holds(within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if isSet { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return isSet
    }
}
