import XCTest
import AgentCore
import Config
import Index
import ProviderCore
import SystemModel

/// **Extension lifecycle**, the system half of **packaging and lifecycle**, and the
/// system half of "a CLI command is a touch" (docs/design/testing.md).
///
/// The login item after a bundle replacement and `unregister` waiting for launchd have an
/// agent-side scenario each in `Tests/AgentRuntimeTests`, asserting what the *agent*
/// decides against `FakeLoginItem`/`FakeLaunchd`. These are the other half: what launchd
/// and `SMAppService` actually do, which is what makes those decisions necessary. The two
/// must agree, and both rest on the same two measurements: `register()` does not repair a
/// replaced bundle, and `unregister()` returns before launchd has dropped the job.
final class LifecycleScenarios: XCTestCase {

    // MARK: Disconnect in the invalidation handler

    /// A provider instance with a live agent channel, killed while idle.
    ///
    /// The system kills an idle instance and the extension's XPC connection invalidates
    /// **as part of that teardown** (measured on macOS 26.4, 2026-09-04), so an
    /// invalidation handler cannot be read as "the agent has gone". The domain must not be
    /// disconnected, and the next instance leaves its connection alone: an instance lifts
    /// only a disconnect it made itself, and one that an instance that has gone left
    /// behind is the agent's to lift.
    func testKillingAnIdleInstanceDoesNotDisconnectTheDomain() throws {
        let harness = try ScenarioHarness()
        try harness.serverCreates("a.txt")
        let domain = try harness.addDomain()
        domain.openFolder()

        domain.killIdleInstance()
        XCTAssertFalse(domain.isDisconnected, "an invalidation is not a missing agent")

        // The next call brings up a fresh instance, which made no disconnect to lift.
        domain.signalWorkingSet()
        XCTAssertFalse(domain.isDisconnected)
        XCTAssertFalse(
            domain.calls.contains(.reconnect), "an instance lifts only its own disconnect")
        XCTAssertEqual(harness.finderListing(), ["a.txt"])
    }

    /// **The bite-proof.** The one line version 0.1.0 had: the invalidation handler called
    /// `noteAgentUnreachable()`, which is the extension's own `disconnect(reason:)`.
    ///
    /// The domain goes disconnected, and the replica listing and a queued write survive it
    /// (both measured on macOS 26.4, 2026-09-04), so nothing looks broken - and every fetch
    /// fails for good, which is exactly how it shipped. The system starts no instance for a
    /// disconnected domain, so no instance hears from the agent again to lift it: the
    /// agent's look at its domains does.
    func testTheOldInvalidationHandlerDisconnectedTheDomainForGood() throws {
        let harness = try ScenarioHarness()
        try harness.serverCreates("a.txt")
        let domain = try harness.addDomain()
        domain.openFolder()

        // The 0.1.0 teardown, written out: the handler ran on the way out.
        domain.provider?.noteAgentUnreachable()
        domain.killIdleInstance()

        XCTAssertTrue(domain.isDisconnected, "disconnected from inside the extension")
        XCTAssertEqual(
            harness.finderListing(), ["a.txt"], "and the listing survives, so it looks fine")
        XCTAssertEqual(
            domain.disconnectReason, ProviderService.agentMissingMessage,
            "with a sentence about an agent that is running perfectly well")
    }

    // MARK: A torn-down instance is not a closed reader

    /// An instance the system kills reports its reader `exited`, and `doctor` passes it.
    ///
    /// The system tears idle instances down all the time, so the reader-state file of a
    /// healthy mount is almost always the last instance's goodbye. Written as the
    /// restore's `closed`, every location warned "closed" after any quiet spell, the
    /// same words a restore that never heard its reopen earns. The teardown has its own
    /// state; `closed` keeps its warning and now means the restore alone.
    func testATornDownInstanceReportsExitedAndDoctorPassesIt() throws {
        let harness = try ScenarioHarness()
        try harness.serverCreates("a.txt")
        let domain = try harness.addDomain()
        domain.openFolder()
        XCTAssertEqual(try readerState(harness)["state"] as? String, "ready")

        domain.killIdleInstance()
        let exited = try readerState(harness)
        XCTAssertEqual(exited["state"] as? String, "exited")
        let report = ReaderStateReport(stateFile: exited, now: Date())
        XCTAssertEqual(report.ok, true, "an instance that went away is not a fault")
        XCTAssertNil(report.remedy)
        XCTAssertTrue(report.detail.hasPrefix("last extension instance exited "), report.detail)

        // The next instance starts over and says `ready` again.
        domain.signalWorkingSet()
        XCTAssertEqual(try readerState(harness)["state"] as? String, "ready")

        // A restore's close, with no reopen after it, is still a warning.
        domain.provider?.reader.close()
        let closed = try readerState(harness)
        XCTAssertEqual(closed["state"] as? String, "closed")
        XCTAssertNil(ReaderStateReport(stateFile: closed, now: Date()).ok)
    }

    private func readerState(_ harness: ScenarioHarness) throws -> [String: Any] {
        let url = try harness.container.readerStateURL(locationID: harness.locationID)
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: A reader error is `.serverUnreachable`

    /// The index made unreadable - a reconcile in progress is the real case - with the
    /// agent unreachable too.
    ///
    /// `.serverUnreachable`, **never** `.noSuchItem`: the system reads that from
    /// `item(for:)` as "the item was deleted" and deletes the user's file. The replica
    /// keeps it.
    func testAnUnreadableIndexIsServerUnreachableAndNeverNoSuchItem() throws {
        let harness = try ScenarioHarness()
        let file = try harness.serverCreates("keep.txt")
        let domain = try harness.addDomain()
        domain.openFolder()
        XCTAssertEqual(harness.finderListing(), ["keep.txt"])

        try harness.writer.setReconciling(true)
        harness.agent.isReachable = false
        let answer = domain.item(for: harness.id(file))

        guard case .failure(let failure) = answer else {
            return XCTFail("a reader that cannot answer must not succeed")
        }
        XCTAssertEqual(failure, .serverUnreachable)
        XCTAssertNotEqual(failure, .noSuchItem, "that would take the user's file")
        XCTAssertEqual(harness.finderListing(), ["keep.txt"], "which is still there")
    }

    /// The same reconcile with the agent reachable. The reader hands the call over, and
    /// the agent refuses it too, for a row the walk has not written yet: its own index is
    /// the half-built one.
    func testTheAgentRefusesTooWhileReconciling() throws {
        let harness = try ScenarioHarness()
        let file = try harness.serverCreates("keep.txt")
        let domain = try harness.addDomain()
        domain.openFolder()
        let identifier = harness.id(file)
        try harness.writer.delete(identifier: identifier.rawValue)
        try harness.writer.setReconciling(true)

        let answer = domain.item(for: identifier)

        guard case .failure(let failure) = answer else {
            return XCTFail("a row the walk has not written cannot be answered")
        }
        XCTAssertEqual(failure, .serverUnreachable)
        XCTAssertTrue(harness.agent.calls.contains("item(\(identifier.rawValue))"))
        XCTAssertEqual(harness.finderListing(), ["keep.txt"], "the file is kept")
    }

    // MARK: A reimport settles each item by its reply

    /// `reimportItems(below:)` on a listed directory holding a file that came down, one
    /// that came down and has since changed on the server, one still dataless, a dataless
    /// one whose server copy has gone, and a subdirectory with a file of its own.
    ///
    /// The system offers the directory and then what it holds below it as creates with
    /// `mayAlreadyExist`, each parent before its children, with the bytes of a file that
    /// came down and none for a dataless one. The reply settles each item: the server's
    /// item replaces the disk's and leaves it downloaded or dataless as it was,
    /// `shouldFetchContent` brings the server's bytes 20 ms later, and no item takes the
    /// file off the disk. Nothing is left pending, and once every item is answered the
    /// system lists the root, the directory and the subdirectory again (measured on macOS
    /// 27.2, 2026-12-09). What the agent answers is tested in `AgentRuntimeTests`, where a
    /// reimported item is the server's and an edit is kept.
    func testAReimportSettlesEachItemByItsReply() throws {
        let harness = try ScenarioHarness()
        let work = try harness.serverCreatesDirectory("Work")
        let read = try harness.serverCreates("read.txt", in: work, identifier: "id-read")
        let changed = try harness.serverCreates("changed.txt", in: work, identifier: "id-changed")
        let dataless = try harness.serverCreates(
            "dataless.txt", in: work, identifier: "id-dataless")
        let gone = try harness.serverCreates("gone.txt", in: work, identifier: "id-gone")
        let sub = try harness.serverCreatesDirectory("Sub", identifier: "id-Sub", parent: work)
        let deep = try harness.serverCreates("deep.txt", in: sub, identifier: "id-deep")
        let domain = try harness.addDomain()
        domain.openFolder()
        domain.openFolder(harness.id(work))
        domain.openFolder(harness.id(sub))
        harness.finder.read(harness.id(read))
        harness.finder.read(harness.id(changed))
        try harness.serverDeletes(gone)

        var offered: [ItemTemplate] = []
        let writer = harness.writer
        let displayName = harness.displayName
        harness.agent.onReimport = { template in
            offered.append(template)
            // The server's copy moved on after it came down: the agent answers with the
            // server's item and asks for its bytes (docs/design/writes.md).
            guard template.filename == "changed.txt",
                let row = try? writer.item(identifier: changed)
            else { return nil }
            let view = ItemView(snapshot: row.snapshot, rootDisplayName: displayName)
            return .success(CreatedItem(item: view, shouldFetchContent: true))
        }
        let fetchDelay = harness.system.quirks.duration(.shouldFetchContentFetchDelay)
        let fetchOfChanged = ModelCall.fetchContents(identifier: changed, foreground: false)
        let callsBefore = domain.calls.count

        domain.reimportItems(below: harness.id(work))

        let order = offered.map(\.filename)
        XCTAssertEqual(order.first, "Work", "the directory is offered first")
        XCTAssertEqual(
            Set(order),
            ["Work", "read.txt", "changed.txt", "dataless.txt", "gone.txt", "Sub", "deep.txt"])
        XCTAssertLessThan(
            try XCTUnwrap(order.firstIndex(of: "Sub")),
            try XCTUnwrap(order.firstIndex(of: "deep.txt")), "a parent before its children")
        XCTAssertTrue(offered.allSatisfy(\.mayAlreadyExist))
        XCTAssertEqual(
            Set(offered.filter(\.contentsOffered).map(\.filename)), ["read.txt", "changed.txt"],
            "the bytes of a file that came down, and none for a dataless one")

        XCTAssertNil(domain.replica.item(harness.id(gone)), "no item takes it off the disk")
        XCTAssertTrue(try XCTUnwrap(domain.replica.item(harness.id(read))).isDownloaded)
        XCTAssertFalse(try XCTUnwrap(domain.replica.item(harness.id(dataless))).isDownloaded)
        XCTAssertFalse(try XCTUnwrap(domain.replica.item(harness.id(deep))).isDownloaded)

        XCTAssertFalse(domain.calls.contains(fetchOfChanged))
        harness.system.advance(fetchDelay - 0.001)
        XCTAssertFalse(domain.calls.contains(fetchOfChanged))
        harness.system.advance(0.001)
        XCTAssertTrue(
            domain.calls.contains(fetchOfChanged), "shouldFetchContent fetches it in 20 ms")
        XCTAssertEqual(domain.fetchFailures, [])

        XCTAssertFalse(domain.hasPendingWrites)
        XCTAssertEqual(domain.pendingItems, [], "nothing is left pending")
        let after = Array(domain.calls.dropFirst(callsBefore))
        let listings = after.enumerated().compactMap { index, call -> (Int, String)? in
            guard case .enumerateItems(let container, nil) = call else { return nil }
            return (index, container)
        }
        XCTAssertEqual(
            listings.map(\.1), [ProviderItemIdentifier.rootContainer.rawValue, work, sub],
            "the root, the directory and its subdirectory are listed again")
        let lastCreate = after.lastIndex {
            if case .createItem = $0 { return true } else { return false }
        }
        XCTAssertLessThan(
            try XCTUnwrap(lastCreate), try XCTUnwrap(listings.first?.0),
            "once every item is answered")
    }

    // MARK: A CLI command is a touch

    /// A location watched only from a terminal.
    ///
    /// Two measurements between them are why the root set (docs/design/root-set.md)
    /// has to count a CLI command as a touch: a folder is enumerated **once, ever**,
    /// and a `readdir`/`lstat` walk is answered from the replica and reaches the
    /// extension **not at all** (both measured on macOS 26.4, 2026-09-04). So a person
    /// can browse a mount all day and nothing in the system tells the agent that
    /// anyone is looking - the `viewed` reason has no other source.
    func testLookingAtAMountTellsTheAgentNothing() throws {
        let harness = try ScenarioHarness()
        let folder = try harness.serverCreatesDirectory("Documents")
        try harness.serverCreates("deep.txt", in: folder)
        let domain = try harness.addDomain()
        harness.finder.open()
        harness.finder.open(harness.id(folder))
        // Past the trash question the system asks itself at mount time, which is the
        // only other thing that reaches the extension on a quiet domain.
        harness.system.advance(5)
        domain.resetCalls()
        harness.agent.resetCalls()

        for _ in 0..<20 {
            harness.finder.open()
            harness.finder.open(harness.id(folder))
            _ = harness.finder.walk()
            harness.system.advance(30)
        }

        XCTAssertEqual(domain.calls, [], "not one call in ten minutes of looking")
        XCTAssertEqual(harness.agent.calls, [], "so the agent cannot know the location is viewed")
        XCTAssertEqual(harness.finder.walk().count, 2, "while the walk answers in full")
    }

    // MARK: `add(domain)` 4099 after landing

    /// A replica that reports `NSCocoaErrorDomain` 4099 *after* the call succeeded.
    ///
    /// The domain list is re-read before the error is believed, and the discrepancy is
    /// logged: the domain is there, the mount is there, and treating the error as a
    /// failure would remove a working location.
    func testA4099AfterLandingIsCheckedAgainstTheDomainList() throws {
        let harness = try ScenarioHarness()
        harness.system.launchd.installBundle(quarantined: false)
        harness.system.launchd.launchApp()
        harness.system.nextAddReportsError = FileProviderD.DomainError(
            domain: "NSCocoaErrorDomain", code: 4099,
            message: "connection to service named com.apple.FileProvider was invalidated",
            landedAnyway: true)

        var reported: FileProviderD.DomainError?
        do {
            _ = try harness.addDomain()
        } catch let error as FileProviderD.DomainError {
            reported = error
        }
        let error = try XCTUnwrap(reported)
        XCTAssertEqual(error.code, 4099)
        XCTAssertTrue(
            harness.system.domainList().contains(harness.locationID),
            "the domain is there; the error is about the connection, not the domain")
    }

    // MARK: A nickname renames in place

    /// Four materialized items and one pending upload, then `set nickname`.
    ///
    /// `add(domain)` with an identifier the system already holds and a new display name
    /// **renames the domain in place**. The mount directory moves; the materialized set
    /// and the pending upload are unchanged, nothing is re-fetched, and the pending
    /// write still flushes afterwards.
    func testANicknameRenamesInPlaceAndKeepsTheCacheAndTheQueue() throws {
        let harness = try ScenarioHarness()
        var files: [String] = []
        for index in 0..<4 { files.append(try harness.serverCreates("m\(index).txt")) }
        let pendingFile = try harness.serverCreates("edit.txt")
        let domain = try harness.addDomain()
        domain.openFolder()
        for file in files { harness.finder.read(harness.id(file)) }
        harness.finder.read(harness.id(pendingFile))
        harness.agent.isReachable = false
        harness.finder.save(harness.id(pendingFile))
        let fetchesBefore = domain.fetchesIssued.count
        XCTAssertEqual(domain.replica.downloadedCount, 5)
        XCTAssertEqual(domain.pendingIdentifiers, [harness.id(pendingFile)])

        let renamed = try harness.addDomain(nickname: "nas-renamed")
        XCTAssertTrue(renamed === domain, "the same domain, renamed")
        XCTAssertEqual(renamed.mountDirectoryName, "SSHDrive-nas-renamed")
        XCTAssertTrue(
            domain.calls.contains(.domainRenamedInPlace(from: "nas", to: "nas-renamed")))
        XCTAssertEqual(domain.replica.downloadedCount, 5, "the materialized set is untouched")
        XCTAssertEqual(domain.fetchesIssued.count, fetchesBefore, "and nothing was re-fetched")
        XCTAssertEqual(domain.pendingIdentifiers, [harness.id(pendingFile)])

        // And the write still flushes when the connection comes back.
        harness.agent.isReachable = true
        domain.signalErrorResolved(.serverUnreachable)
        harness.system.advance(0.05)
        XCTAssertFalse(domain.hasPendingWrites)
    }

    // MARK: The login item after a bundle replacement

    /// A registered job whose bundle is deleted and replaced - which is what an upgrade
    /// does to the app underneath a running login item.
    ///
    /// `register()` **does not repair** it. It returns success, `status` keeps saying
    /// `enabled`, and every spawn fails on a 10 s throttle for ever. Only `unregister()`
    /// followed by a launch clears it, which is why the handover waits for a whole one
    /// rather than calling `register()` again.
    func testRegisterAloneDoesNotRepairAReplacedBundle() throws {
        let harness = try ScenarioHarness()
        let launchd = harness.system.launchd
        launchd.installBundle(quarantined: false)
        launchd.launchApp()
        launchd.register()
        XCTAssertTrue(launchd.agentIsRunning)
        XCTAssertEqual(launchd.loginItemStatus, "enabled")

        launchd.replaceBundle()
        XCTAssertTrue(launchd.isSpawningAndDying)
        XCTAssertFalse(launchd.agentIsRunning)

        launchd.register()
        harness.system.advance(60)
        XCTAssertEqual(launchd.loginItemStatus, "enabled", "it keeps returning success")
        XCTAssertTrue(launchd.isSpawningAndDying, "while nothing works")
        XCTAssertGreaterThan(launchd.spawnFailures, 4, "on a 10 s throttle, for ever")

        // The handover: unregister, wait for launchd to drop it, then register.
        launchd.unregister()
        launchd.waitForServiceToBeDropped()
        launchd.register()
        XCTAssertFalse(launchd.isSpawningAndDying)
        XCTAssertTrue(launchd.agentIsRunning)
    }

    // MARK: `unregister` waits for launchd

    /// A job launchd has not yet dropped, and a back-to-back unregister/register.
    ///
    /// `unregister()` returns - and `status` says `notRegistered` - **before** launchd
    /// has dropped the job. A `register()` inside that window leaves the job carrying
    /// the previous bundle's launch constraint, dying
    /// `EXC_CRASH (SIGKILL (Code Signature Invalid))` on a 10 s retry, for ever, with
    /// the mach service accepting connections and answering nothing. Polling
    /// `launchctl print` until the service is gone is the whole of the fix.
    func testARegisterInsideTheUnregisterWindowLeavesAJobDyingForEver() throws {
        let harness = try ScenarioHarness()
        let launchd = harness.system.launchd
        launchd.installBundle(quarantined: false)
        launchd.launchApp()
        launchd.register()
        launchd.replaceBundle()

        launchd.unregister()
        XCTAssertEqual(launchd.loginItemStatus, "not registered", "and yet:")
        XCTAssertTrue(launchd.serviceIsLoaded, "launchd has not dropped the job")

        launchd.register()
        harness.system.advance(60)
        XCTAssertTrue(
            launchd.isSpawningAndDying,
            "the job carries the previous bundle's launch constraint")
        XCTAssertGreaterThan(launchd.spawnFailures, 4)

        // The role the CLI's unregister step plays: poll launchd, not `SMAppService`.
        launchd.unregister()
        let waited = launchd.waitForServiceToBeDropped()
        XCTAssertGreaterThan(waited, 0, "it really waited")
        XCTAssertFalse(launchd.serviceIsLoaded)
        launchd.register()
        harness.system.advance(60)
        XCTAssertFalse(launchd.isSpawningAndDying)
        XCTAssertEqual(launchd.spawnFailures, 0, "a job that spawns once and stays")
    }

    // MARK: A quarantined bundle registers no plugin

    /// The quarantine xattr present on the installed app, on the version it was measured
    /// on.
    ///
    /// LaunchServices registers **no plugin** of a quarantined bundle that no person
    /// has launched - `pluginkit -m` prints nothing and `fileproviderd` answers
    /// `FP -2001 / Underlying FP -2014` - so `add(domain)` cannot work and `doctor`'s
    /// quarantine check has to come ahead of "extension registered". `xattr -dr` then
    /// `open -g` is the durable order, and `open -g` is not an assessed launch.
    func testAQuarantinedBundleRegistersNoPluginUntilItIsStripped() throws {
        let harness = try ScenarioHarness(macOS: .v26_6)
        let launchd = harness.system.launchd
        launchd.installBundle(quarantined: true)
        launchd.launchApp()

        XCTAssertEqual(launchd.pluginKitListing, [], "pluginkit prints nothing")
        XCTAssertFalse(launchd.providerPluginIsRegistered)
        do {
            _ = try harness.addDomain()
            XCTFail("a domain cannot come up without the appex")
        } catch let error as FileProviderD.DomainError {
            XCTAssertEqual(error.code, -2001, "FP -2001, underlying FP -2014")
        }

        // The postflight's order: assess, strip, then launch.
        launchd.stripQuarantine()
        launchd.launchApp()
        XCTAssertEqual(launchd.pluginKitListing, ["org.shirls.sshdrive.fileprovider"])
        let domain = try harness.addDomain()
        XCTAssertTrue(harness.system.domainList().contains(domain.identifier))
    }

    /// The same install on **26.4**, where a quarantined fresh-user install had passed.
    ///
    /// This is what a per-version quirk column is for: the row for a quarantined bundle's
    /// plugin holds a different value in each column, the model branches on it, and
    /// neither measurement is thrown away. Which half of the difference matters is not
    /// claimed anywhere.
    func testTheSameInstallOn26_4TookThePluginRegistrationAnyway() throws {
        let harness = try ScenarioHarness(macOS: .v26_4)
        let launchd = harness.system.launchd
        launchd.installBundle(quarantined: true)
        launchd.launchApp()

        XCTAssertTrue(
            launchd.providerPluginIsRegistered,
            "on 26.4 the quarantined fresh-user install passed")
        XCTAssertNoThrow(try harness.addDomain())
    }
}
