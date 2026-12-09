import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Index
import ServerModel
import Testing

/// The rows where the trouble is the order things happen in: an agent restart inside an
/// outage, a flapping network, the connection going away during the reconnect sequence,
/// the Mac going to sleep in the middle of a sweep, a deployment or a `ready`, clocks that
/// disagree, and a root that is not there yet.
extension AgentScenarios.ResilienceScenarios {

    // MARK: The agent restarts

    /// **R19** - the agent is restarted (`sshdrive agent restart`, or an upgrade) in the
    /// middle of an outage; the outage ends a minute later.
    @Test func r19AnAgentRestartMidOutage() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            harness.host.setLink(.unreachable)
            harness.host.severConnections()
            Self.changeTheServer(harness)
            try await harness.run(for: 60)
            try await harness.restartAgent()
            try await harness.run(for: 60)
            harness.host.setLink(.up)
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    /// The agent is restarted on a healthy connection.
    @Test func anAgentRestartOnAHealthyServer() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            try await harness.restartAgent()
            Self.changeTheServer(harness)
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    /// **R40** - the agent restarts on an index that opens but fails its integrity check,
    /// with no backup to restore. The file is emptied under its own inode, the agent's own
    /// connection closed before it is, and the walk builds the index again from the
    /// replica: the rows under the identifiers the system holds, and the folders it had
    /// listed back in the `viewed` set, since it will never list them again. A change on
    /// the server inside one then reaches the index.
    @Test func r40AnIndexEmptiedWithNoBackupToRestore() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            let locationID = harness.location.id
            let indexURL = try harness.base.environment.container.indexURL(locationID: locationID)
            let backupURL = try harness.base.environment.container.indexBackupURL(
                locationID: locationID)
            // What the system holds: the items it was given, under their identifiers.
            let held = try await Self.openDocsAndPlaceTheReplica(harness)
            // The damage and the backup's removal wait for the agent to stop, which waits out
            // a backup being written.
            try await harness.restartAgent(whileStopped: {
                try AgentScenarios.IndexUpkeepScenarios.damageTheSequence(indexURL)
                try? FileManager.default.removeItem(at: backupURL)
            })

            let runtime = try await harness.currentRuntime()
            let report = await runtime.recoveryReport
            #expect(report["state"] as? String == "rebuilt", "R40: the index was emptied")
            #expect(
                (report["errors"] as? [String] ?? []).isEmpty,
                "R40: the emptied file opened at once: \(report)")
            #expect(await runtime.isReconciling == false, "R40: the walk cleared the flag")
            for (name, identifier) in held.sorted(by: { $0.key < $1.key }) {
                #expect(
                    await harness.indexRow(name)?.identifier == identifier,
                    "R40: the walk wrote \(name) back under the identifier the system holds")
            }
            let viewed = try await runtime.currentRootSet().entries
                .filter { $0.reasons.contains(.viewed) }.map(\.path)
            #expect(
                viewed.contains(Data("docs".utf8)),
                "R40: the folder the system listed is watched again: \(viewed)")

            // The detector's first cycles after the walk, and the helper's stream, come first.
            try await harness.run(for: 60)
            let edit = "alpha, edited on the server\n"
            harness.host.writeFile("docs/a.txt", text: edit)
            Self.changeTheServer(harness)
            try await harness.run(for: Self.quiet)
            #expect(
                await harness.indexRow("docs/a.txt")?.size == Int64(edit.utf8.count),
                "R40: the edit inside the folder reached the index")
            await Self.expectConverged(harness)
        }
    }

    /// Opens `docs` as Finder does, so it is `viewed`, and puts in the mount everything the
    /// system then holds: `docs`, its two files and the three at the top. Answers each
    /// path's identifier.
    private static func openDocsAndPlaceTheReplica(_ harness: ResilienceHarness) async throws
        -> [String: String]
    {
        let locationID = harness.location.id
        let runtime = try await harness.currentRuntime()
        let docs = try await runtime.identifier(forPath: "docs").identifier
        try await harness.perform("opening docs in Finder") {
            _ = try await runtime.enumerateItems(container: docs, pageToken: nil)
        }
        var held: [String: String] = ["docs": docs]
        try harness.replica.placeInMount(
            "docs", identifier: docs, locationID: locationID, isDirectory: true)
        for name in ["README.txt", "notes.txt", "old.txt", "docs/a.txt", "docs/b.txt"] {
            let identifier = try await runtime.identifier(forPath: name).identifier
            try harness.replica.placeInMount(name, identifier: identifier, locationID: locationID)
            held[name] = identifier
        }
        return held
    }

    /// **R40**, a runtime a call still holds: the agent restarts while something holds the
    /// old runtime, as a request in flight does. The shutdown closes its connection to the
    /// index, so the new runtime empties the file without waiting on it, and the old
    /// runtime's next call fails rather than read the emptied file.
    @Test func r40ARuntimeACallStillHoldsDoesNotHoldUpTheRebuild() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            let locationID = harness.location.id
            let indexURL = try harness.base.environment.container.indexURL(locationID: locationID)
            let backupURL = try harness.base.environment.container.indexBackupURL(
                locationID: locationID)
            let old = try await harness.currentRuntime()
            let identifier = try await old.identifier(forPath: "notes.txt").identifier
            try harness.replica.placeInMount(
                "notes.txt", identifier: identifier, locationID: locationID)
            // The damage and the backup's removal wait for the agent to stop, which waits out
            // a backup being written.
            try await harness.restartAgent(whileStopped: {
                try AgentScenarios.IndexUpkeepScenarios.damageTheSequence(indexURL)
                try? FileManager.default.removeItem(at: backupURL)
            })

            let runtime = try await harness.currentRuntime()
            #expect(await runtime.recoveryReport["state"] as? String == "rebuilt")
            #expect(
                await harness.indexRow("notes.txt")?.identifier == identifier,
                "R40: the walk wrote the replica's file back")
            await #expect(throws: (any Error).self, "R40: the old runtime's index is closed") {
                _ = try await old.identifier(forPath: "notes.txt")
            }
            Self.changeTheServer(harness)
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    /// **R40**, a start that cannot empty the index: the file will not open for writing at the
    /// moment the recovery comes to truncate it. The location does not start and leaves no gate
    /// behind, it reconnects the domain the extension disconnected while no agent answered, or
    /// no request would reach it, and `status` says it did not start and why. The next request
    /// from the extension starts it again, and runs the walk the launch would have run.
    @Test(.enabled(if: getuid() != 0, "root writes through the file's mode"))
    func r40AStartThatCannotEmptyTheIndexIsTriedAgain() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            let locationID = harness.location.id
            let indexURL = try harness.base.environment.container.indexURL(locationID: locationID)
            let backupURL = try harness.base.environment.container.indexBackupURL(
                locationID: locationID)
            let identifier = try await harness.currentRuntime().identifier(forPath: "notes.txt")
                .identifier
            try harness.replica.placeInMount(
                "notes.txt", identifier: identifier, locationID: locationID)
            let path = indexURL.path
            let files = FileManager.default
            harness.base.readerPeers.setOnClose {
                try? files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
            }
            harness.replica.stageDisconnect(
                locationID: locationID, reason: "SSH Drive's background agent is not running.")
            // The damage and the backup's removal wait for the agent to stop, which waits out
            // a backup being written.
            await #expect(throws: (any Error).self, "R40: the location did not start") {
                try await harness.restartAgent(whileStopped: {
                    try AgentScenarios.IndexUpkeepScenarios.damageTheSequence(indexURL)
                    try? FileManager.default.removeItem(at: backupURL)
                })
            }
            harness.base.readerPeers.setOnClose(nil)
            try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
            let manager = harness.manager
            #expect(await manager.startedRuntime(locationID: locationID) == nil)
            #expect(
                await manager.gate(locationID: locationID) == nil,
                "R40: the start that failed left no gate behind")
            #expect(
                !harness.replica.isDisconnected(locationID: locationID),
                "R40: the start that failed reconnected the domain")
            let down = try await harness.statusRow()
            #expect(
                down["state"] as? String == "not started",
                "R40: status says the location did not start: \(down["state"] ?? "nothing")")
            #expect(
                (down["lastError"] as? String)?.contains("cannot open this location's index")
                    == true,
                "R40: and why: \(down["lastError"] ?? "nothing")")

            let runtime = try await harness.perform("a request from the extension") {
                try await manager.runtime(domainIdentifier: locationID)
            }
            let walked = try await harness.run(
                until: { !(await runtime.isReconciling) }, within: 120)
            #expect(walked, "R40: the walk ran after the request's start")
            #expect(
                await harness.indexRow("notes.txt")?.identifier == identifier,
                "R40: the walk wrote the replica's file back")
            let report = await runtime.recoveryReport
            #expect(report["state"] as? String == "rebuilt")
            let up = try await harness.statusRow()
            #expect(up["state"] as? String != "not started", "R40: the start succeeded")
            #expect(
                (up["lastError"] as? String)?.contains("cannot open this location's index")
                    != true,
                "R40: the failed start is no longer the last error")
        }
    }

    /// **R40**, `sshdrive mount` over an index that owes the walk: the location is
    /// unmounted, its index damaged while it is out of Finder, and mounted again. The start
    /// recovers the index and owes the walk, which reads the replica and so needs the
    /// domain, and every listing is refused until it has run: `mount` adds the domain first
    /// and the walk runs after it.
    @Test func r40AMountOverAnIndexThatOwesTheWalk() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            let locationID = harness.location.id
            let name = harness.location.displayName
            let indexURL = try harness.base.environment.container.indexURL(locationID: locationID)
            let manager = harness.manager
            try await harness.perform("sshdrive unmount") {
                try await AgentCommandContext.with(manager) {
                    _ = try await ControlCommands.run(
                        command: "unmount", arguments: ["name": name])
                }
            }
            try AgentScenarios.IndexUpkeepScenarios.damageTheSequence(indexURL)
            let before = harness.replica.calls.count
            try await harness.perform("sshdrive mount") {
                try await AgentCommandContext.with(manager) {
                    _ = try await ControlCommands.run(command: "mount", arguments: ["name": name])
                }
            }

            let runtime = try await harness.currentRuntime()
            let walked = try await harness.run(
                until: { !(await runtime.isReconciling) }, within: 120)
            #expect(walked, "R40: the walk ran after the mount")
            let calls = Array(harness.replica.calls.dropFirst(before))
            let added = calls.firstIndex {
                if case .addDomain(let identifier, _, _) = $0 { return identifier == locationID }
                return false
            }
            let walk = calls.firstIndex {
                if case .userVisibleURL(let location, let identifier) = $0 {
                    return location == locationID && identifier == IndexWriter.rootIdentifier
                }
                return false
            }
            #expect(
                added != nil && walk != nil && added! < walk!,
                "R40: the domain went in before the walk asked for its root: \(calls)")
            let report = await runtime.recoveryReport
            #expect(
                ["restored", "rebuilt"].contains(report["state"] as? String ?? ""),
                "R40: the start recovered the index: \(report)")
            // Finder lists the root of a domain added again, as it lists a new mount's, so
            // the location has its root whether or not the restored backup held it.
            try await harness.perform("Finder lists the mounted root") {
                manager.noteFileProviderRequest(
                    domainIdentifier: locationID, method: "enumerateItems")
                _ = try await runtime.enumerateItems(
                    container: IndexWriter.rootIdentifier, pageToken: nil)
            }
            Self.changeTheServer(harness)
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    /// **R41** - the agent restarts on an index SQLite will not read: its header is not a
    /// database's, so the open itself fails. The location starts all the same. Its
    /// runtime holds a writer that never opened, which the recovery reads as unopenable:
    /// the file is emptied under its own inode, the backup goes into it, and the walk
    /// puts back the rows the backup never had under the identifiers the system holds.
    /// The location then converges.
    @Test func r41AnIndexSQLiteCannotOpenIsBuiltAgain() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            let locationID = harness.location.id
            let indexURL = try harness.base.environment.container.indexURL(locationID: locationID)
            #expect(try await harness.currentRuntime().backupIndex(reason: "R41"))
            harness.host.writeFile("r41.txt", text: "after the backup\n")
            let seen = try await harness.run(
                until: { await harness.indexRow("r41.txt") != nil }, within: 120)
            #expect(seen, "R41: the sweep found the new file")
            var held = try await Self.openDocsAndPlaceTheReplica(harness)
            let later = try #require(await harness.indexRow("r41.txt")).identifier
            try harness.replica.placeInMount("r41.txt", identifier: later, locationID: locationID)
            held["r41.txt"] = later
            let inode = Self.inode(indexURL)

            try await harness.restartAgent(whileStopped: {
                let handle = try FileHandle(forWritingTo: indexURL)
                defer { try? handle.close() }
                try handle.write(contentsOf: Data(repeating: 0x5a, count: 100))
            })

            let runtime = try await harness.currentRuntime()
            let report = await runtime.recoveryReport
            #expect(
                report["state"] as? String == "rebuilt"
                    && report["restoredFromBackup"] as? Bool == true,
                "R41: the file was emptied and the backup went into it: \(report)")
            #expect(Self.inode(indexURL) == inode, "R41: under its own inode")
            #expect(await runtime.isReconciling == false, "R41: the walk cleared the flag")
            for (name, identifier) in held.sorted(by: { $0.key < $1.key }) {
                #expect(
                    await harness.indexRow(name)?.identifier == identifier,
                    "R41: \(name) is back under the identifier the system holds")
            }
            Self.changeTheServer(harness)
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    private static func inode(_ url: URL) -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    // MARK: Flapping

    /// **R20** - the Wi-Fi flaps: three seconds up, three seconds down, twenty times, with
    /// the path following it. Each path that comes back is owed one attempt, and nothing
    /// more: the busiest minute of the flapping holds no more attempts than path returns
    /// plus one, and the quiet period after it the ordinary limit.
    @Test func r20AFlappingNetworkPath() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            let flapStart = harness.host.serverNow
            for round in 0 ..< 20 {
                harness.host.setLink(.unreachable)
                try await harness.setNetworkPath(false)
                try await harness.run(for: 3)
                harness.host.setLink(.up)
                try await harness.setNetworkPath(true)
                try await harness.run(for: 3)
                if round == 10 { Self.changeTheServer(harness) }
            }
            let settled = harness.host.serverNow
            let during = harness.host.attempts.filter { $0.serverAt >= flapStart && $0.serverAt < settled }
            let (busiest, _) = ResilienceHarness.busiestMinute(during)
            // Ten path returns in any minute of a 3 s / 3 s flap.
            #expect(busiest <= 11, "\(busiest) connect attempts in one minute of flapping, with ten path returns")
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(
                harness, effort: ResilienceHarness.Effort(since: settled))
        }
    }

    /// The link flaps with no path change at all: the live connection stalls and resumes
    /// inside `ServerAliveInterval`, twenty times.
    @Test func aFlappingLinkWithNoPathChange() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            for round in 0 ..< 20 {
                harness.host.setLink(.unreachable)
                try await harness.run(for: 3)
                harness.host.setLink(.up)
                try await harness.run(for: 3)
                if round == 10 { Self.changeTheServer(harness) }
            }
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    // MARK: Connect hangs

    /// **R21** - TCP is accepted and the SSH banner never arrives, for two minutes: every
    /// connect waits out `ConnectTimeout`.
    @Test func r21ABannerThatNeverArrives() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            harness.host.sshd = .bannerHang
            harness.host.severConnections()
            Self.changeTheServer(harness)
            try await harness.run(for: 120)
            harness.host.sshd = .running
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    // MARK: The connection goes during the reconnect sequence

    /// **R22** - the connection drops while the reconnect's server probe is running, and
    /// the next connect is clean.
    @Test func r22ADropDuringTheServerProbe() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            harness.host.sever(when: .scriptOpened(.probe))
            harness.host.severConnections()
            Self.changeTheServer(harness)
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    /// **R22** - the connection drops while `LocationRuntime.applyConnection` is running
    /// (its `statvfs` of the root), after the master, the channels and the probe were
    /// all fine.
    @Test func r22ADropDuringApplyConnection() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            harness.host.sever(when: .sftpExtended(name: "statvfs@openssh.com"))
            harness.host.severConnections()
            Self.changeTheServer(harness)
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    /// **R22** - the connection drops while the helper's deployment is interrogating the
    /// binary on the server.
    @Test func r22ADropDuringTheHelperDeployment() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            harness.host.sever(when: .scriptOpened(.interrogate))
            harness.host.severConnections()
            Self.changeTheServer(harness)
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    // MARK: Sleep in the middle of something

    /// The Mac goes to sleep while the reconnect's full sweep is stuck in `find`, sleeps
    /// an hour, and wakes.
    @Test func aSleepThatLandsMidSweep() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            harness.host.stallScript(.sweep, count: 1)
            harness.host.severConnections()
            let opened = try await Self.runUntilOpen(.sweep, harness, within: 180)
            #expect(opened, "the reconnect ran no sweep")
            try await harness.sleepMac(willSleep: true)
            Self.changeTheServer(harness)
            harness.passTimeAsleep(3600)
            harness.host.clearScriptStalls()
            try await harness.wakeMac()
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    /// The Mac goes to sleep while the helper's deployment is interrogating the binary.
    @Test func aSleepThatLandsMidDeployment() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            harness.host.stallScript(.interrogate, count: 1)
            harness.host.severConnections()
            let opened = try await Self.runUntilOpen(.interrogate, harness, within: 180)
            #expect(opened, "the reconnect ran no deployment")
            try await harness.sleepMac(willSleep: true)
            Self.changeTheServer(harness)
            harness.passTimeAsleep(3600)
            harness.host.clearScriptStalls()
            try await harness.wakeMac()
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    /// The Mac goes to sleep while the helper is walking its roots before `ready`.
    @Test func aSleepThatLandsMidReady() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            harness.host.helperReadyDelay = 15
            harness.host.severConnections()
            let opened = try await harness.run(
                until: {
                    harness.host.liveMasters.contains { $0.openExecKinds.contains(.helper) }
                        && harness.host.runningHelperCount == 0
                },
                within: 180)
            #expect(opened, "the reconnect started no helper")
            try await harness.sleepMac(willSleep: true)
            harness.host.helperReadyDelay = 0.5
            Self.changeTheServer(harness)
            harness.passTimeAsleep(3600)
            try await harness.wakeMac()
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    // MARK: Clocks

    /// **R23** - the Mac's wall clock jumps an hour forward after a wake (an NTP
    /// correction); the server's does not move.
    @Test func r23TheMacsClockJumpsForwardAfterAWake() async throws {
        await Self.clockJump(by: 3600)
    }

    /// **R23** - and an hour back.
    @Test func r23TheMacsClockJumpsBackAfterAWake() async throws {
        await Self.clockJump(by: -3600)
    }

    static func clockJump(by seconds: Double) async {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            try await harness.sleepMac(willSleep: true)
            Self.changeTheServer(harness)
            harness.passTimeAsleep(600)
            harness.jumpMacWallClock(by: seconds)
            try await harness.wakeMac()
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    /// A server whose clock is five hours behind the Mac's, through a reconnect.
    @Test func aServerFiveHoursBehind() async throws {
        await Self.serverClockOff(by: -5 * 3600)
    }

    /// A server whose clock is five hours ahead of the Mac's, through a reconnect.
    @Test func aServerFiveHoursAhead() async throws {
        await Self.serverClockOff(by: 5 * 3600)
    }

    static func serverClockOff(by seconds: Double) async {
        await Self.scenario(prepare: { $0.host.serverClockOffset = seconds }) { harness in
            try await harness.run(for: 10)
            harness.host.severConnections()
            Self.changeTheServer(harness)
            try await harness.run(for: Self.quiet)
            harness.host.writeFile("after-reconnect.txt", text: "written once converged\n")
            try await harness.run(for: 5)
            await Self.expectConverged(harness)
        }
    }

    // MARK: Long sleeps

    /// **R24** - twelve hours asleep while the server changes a lot: forty new files, an
    /// edit, a deletion and a rename in the watched root.
    @Test func r24ATwelveHourSleepWithManyChanges() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            try await harness.sleepMac(willSleep: true)
            Self.changeTheServer(harness)
            for index in 0 ..< 40 {
                harness.host.writeFile("batch-\(index).txt", text: "file \(index)\n")
            }
            harness.host.rename("README.txt", to: "README.md")
            harness.passTimeAsleep(12 * 3600)
            try await harness.wakeMac()
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    // MARK: The root

    /// **R25** - the root is missing when the location reconnects (an autofs mount not
    /// there yet, a locked dataset), and appears a minute later.
    @Test func r25ARootMissingAtReconnect() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            harness.host.hideRoot()
            harness.host.severConnections()
            try await harness.run(for: 60)
            harness.host.restoreRoot()
            Self.changeTheServer(harness)
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }

    /// **R25** - the root disappears under a live connection for a minute (the dataset is
    /// unmounted and remounted) and nothing else happens.
    @Test func r25ARootMissingUnderALiveConnection() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            harness.host.hideRoot()
            try await harness.run(for: 60)
            harness.host.restoreRoot()
            Self.changeTheServer(harness)
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }
}
