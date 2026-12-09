import XCTest
@testable import Index
import XPCProtocols

final class IndexTests: XCTestCase {

    private var directory: URL!
    private var indexPath: String!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshdrive-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        indexPath = directory.appendingPathComponent("index.sqlite").path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func item(_ identifier: String, _ path: String, parent: String) -> IndexItem {
        IndexItem(
            identifier: identifier,
            path: Data(path.utf8),
            parent: parent,
            type: "file",
            size: 10,
            mtime: 1_700_000_000,
            contentVersion: IndexItem.contentVersion(size: 10, mtime: 1_700_000_000, generation: 0))
    }

    /// Each of the three explicit pin states (docs/design/pinning.md) has to reach the
    /// extension as a different `contentPolicy`; the excluded one is what lets a lazy
    /// child override an eager ancestor.
    func testPinMarkerDecidesTheContentPolicy() throws {
        var row = item("id-p", "Projects", parent: IndexWriter.rootIdentifier)
        XCTAssertEqual(row.snapshot.contentPolicyRawValue, SSHDriveContentPolicy.unset.rawValue)

        row.pinState = 1
        row.kept = true
        XCTAssertEqual(
            row.snapshot.contentPolicyRawValue,
            SSHDriveContentPolicy.downloadEagerlyAndKeepDownloaded.rawValue)

        // Excluded: the marker is on the row, the effect is not kept, and the policy has
        // to be an explicit lazy rather than "no opinion", or the eager ancestor wins.
        row.pinState = -1
        row.kept = false
        XCTAssertEqual(
            row.snapshot.contentPolicyRawValue, SSHDriveContentPolicy.downloadLazily.rawValue)
    }

    func testCreatesSchemaAndRootRow() throws {
        let writer = try IndexWriter(path: indexPath)
        let root = try writer.ensureRoot()
        XCTAssertEqual(root.identifier, IndexWriter.rootIdentifier)
        XCTAssertTrue(root.path.isEmpty)
        XCTAssertEqual(try writer.meta(IndexSchema.MetaKey.schemaVersion), String(IndexSchema.version))
        // Version 4 carries the clock that counts sleep beside the wall clock for the held
        // deletions and the anchors (docs/design/item-index.md). A reader that finds a
        // version it does not understand falls back to the agent, so the number has to
        // move with the columns.
        XCTAssertEqual(IndexSchema.version, 4)
        // The root row is permanent, so a second call must not duplicate it.
        _ = try writer.ensureRoot()
        XCTAssertEqual(try writer.allItems().count, 1)
    }

    /// The version 3 and 4 columns are on a freshly created database too, not only on a
    /// migrated one: `CREATE TABLE IF NOT EXISTS` and the migration have to agree on the
    /// shape.
    func testAFreshDatabaseHasTheVersion3And4Columns() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.addRoot(path: Data("Photos".utf8), reason: "materialized")
        XCTAssertEqual(try writer.rootRows().first?.lastListed, 0)
        XCTAssertEqual(try writer.rootRows().first?.seenOrder, 1)
        XCTAssertEqual(try writer.rootRows().first?.listedOrder, 0)

        let first = StoredTime(wall: 1, continuous: 2, boot: "a")
        try writer.hold(
            path: Data("Photos/a.jpg".utf8), dir: Data("Photos".utf8),
            firstMissing: first, recheckDelay: 300, reason: "Photos emptied")
        let held = try writer.heldRow(path: Data("Photos/a.jpg".utf8))
        XCTAssertEqual(held?.checks, 0)
        XCTAssertEqual(held?.reason, "Photos emptied")
        XCTAssertEqual(held?.firstMissing, first)
        XCTAssertEqual(held?.recheckAt, 301)

        // The sweep's own stamps live in meta, so a restarted agent can answer for them.
        try writer.setMeta(IndexSchema.MetaKey.sweepServerTime, "1700000000")
        try writer.setMeta(IndexSchema.MetaKey.lastFullSweep, "1700000001")
        try writer.setMeta(IndexSchema.MetaKey.watchTier, "1")
        XCTAssertEqual(try writer.meta(IndexSchema.MetaKey.sweepServerTime), "1700000000")
        XCTAssertEqual(try writer.meta(IndexSchema.MetaKey.lastFullSweep), "1700000001")
        XCTAssertEqual(try writer.meta(IndexSchema.MetaKey.watchTier), "1")
    }

    func testReaderSeesWhatTheWriterWrote() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        try writer.upsert(item("id-1", "a.txt", parent: IndexWriter.rootIdentifier))

        let reader = try IndexReader(path: indexPath)
        let row = try reader.item(identifier: "id-1")
        XCTAssertEqual(row.filename, "a.txt")
        XCTAssertEqual(row.contentVersion, "10-1700000000-0")
        XCTAssertEqual(try reader.children(ofParent: IndexWriter.rootIdentifier).count, 1)
    }

    func testReaderStallsWhileReconciling() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        let reader = try IndexReader(path: indexPath)
        try writer.setReconciling(true)
        XCTAssertThrowsError(try reader.item(identifier: IndexWriter.rootIdentifier)) { error in
            XCTAssertEqual(error as? IndexError, .reconciling)
        }
        try writer.setReconciling(false)
        XCTAssertNoThrow(try reader.item(identifier: IndexWriter.rootIdentifier))
    }

    func testDeletingARowWritesADeletionAnchorAndLeavesNoTombstone() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        try writer.upsert(item("id-1", "a.txt", parent: IndexWriter.rootIdentifier))
        try writer.delete(identifier: "id-1")
        XCTAssertNil(try writer.item(identifier: "id-1"))
        let anchors = try writer.anchors()
        XCTAssertEqual(anchors.first?.identifier, "id-1")
        XCTAssertEqual(anchors.first?.kind, .deleted)
    }

    func testChangeStreamAndAnchorExpiry() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        let reader = try IndexReader(path: indexPath)

        let start = try reader.currentSequence()
        try writer.upsert(item("id-1", "a.txt", parent: IndexWriter.rootIdentifier))
        try writer.appendAnchor(identifier: "id-1", kind: .modified)
        let changes = try reader.changes(since: start)
        XCTAssertEqual(changes.entries.map(\.identifier), ["id-1"])
        XCTAssertFalse(changes.hasMore)

        // A rebuild, or pruning, is the only source of an expired anchor
        // (docs/design/item-index.md).
        try writer.expireAnchors()
        XCTAssertThrowsError(try reader.changes(since: start)) { error in
            XCTAssertEqual(error as? IndexError, .syncAnchorExpired)
        }
    }

    /// An anchor written in this boot is aged on the clock that counts sleep, so a step of
    /// the wall clock prunes nothing early and keeps nothing late
    /// (docs/design/item-index.md).
    func testAnAnchorOfThisBootIsAgedOnTheClockThatCountsSleep() throws {
        let clock = DrivenStoredClock(StoredTime(wall: 1_000_000_000, continuous: 1000, boot: "a"))
        let writer = try IndexWriter(path: indexPath, clock: { clock.now })
        try writer.appendAnchor(identifier: "old", kind: .modified)

        // Forty days forward on the wall clock alone: not forty days old.
        clock.now.wall += 40 * 86400
        try writer.pruneAnchors()
        XCTAssertEqual(try writer.anchors().map(\.identifier), ["old"])

        // Thirty-one days on the clock that counts sleep: thirty-one days old, wall clock
        // or not.
        clock.now.continuous! += 31 * 86400
        clock.now.wall -= 40 * 86400
        try writer.appendAnchor(identifier: "new", kind: .modified)
        try writer.pruneAnchors()
        XCTAssertEqual(try writer.anchors().map(\.identifier), ["new"])
    }

    /// The clock that counts sleep starts again at boot, so the anchors of an earlier boot
    /// are aged on the wall clock, however their readings of it compare with this boot's.
    func testAfterARebootTheAnchorsBeforeItAreAgedOnTheWallClock() throws {
        let start = StoredTime(wall: 1_000_000_000, continuous: 5_000_000, boot: "a")
        do {
            let writer = try IndexWriter(path: indexPath, clock: { start })
            try writer.appendAnchor(identifier: "before", kind: .modified)
        }
        let clock = DrivenStoredClock(
            StoredTime(wall: start.wall + 31 * 86400, continuous: 30, boot: "b"))
        let writer = try IndexWriter(path: indexPath, clock: { clock.now })
        XCTAssertEqual(try writer.meta(IndexSchema.MetaKey.anchorsBoot), "b")
        try writer.appendAnchor(identifier: "after", kind: .modified)
        try writer.pruneAnchors()
        XCTAssertEqual(try writer.anchors().map(\.identifier), ["after"])
    }

    /// A writer with no agent clock stamps the wall clock alone and ages on it.
    func testAWriterWithNoAgentClockAgesAnchorsOnTheWallClock() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.appendAnchor(identifier: "earlier", kind: .modified)
        try writer.appendAnchor(identifier: "now", kind: .modified)
        XCTAssertEqual(try writer.pruneAnchors(maximumAge: 3600), 0)
        XCTAssertEqual(try writer.anchors().map(\.identifier), ["now", "earlier"])
        XCTAssertEqual(try writer.pruneAnchors(maximumAge: -1), 1)
        XCTAssertEqual(try writer.anchors().map(\.identifier), ["now"])
        XCTAssertNil(try writer.meta(IndexSchema.MetaKey.anchorsBoot))
    }

    /// Age never takes the newest anchor. A table that age had emptied would answer an
    /// anchor the system held from before the prune with an empty change set, which the
    /// system reads as being up to date (MQ-004); with the newest row kept it is answered
    /// `.syncAnchorExpired`, and the agent sweeps (docs/design/item-index.md).
    func testAgeKeepsTheNewestAnchorSoAnAnchorHeldBelowItExpires() throws {
        let clock = DrivenStoredClock(StoredTime(wall: 1_000_000_000, continuous: 1000, boot: "a"))
        let writer = try IndexWriter(path: indexPath, clock: { clock.now })
        try writer.ensureRoot()
        let reader = try IndexReader(path: indexPath)
        let held = try reader.currentSequence()
        try writer.appendAnchor(identifier: "first", kind: .modified)
        try writer.appendAnchor(identifier: "second", kind: .modified)
        let newest = try reader.currentSequence()

        clock.now.continuous! += 31 * 86400
        clock.now.wall += 31 * 86400
        XCTAssertEqual(try writer.pruneAnchors(), 1)
        XCTAssertEqual(try writer.anchors().map(\.identifier), ["second"])

        XCTAssertThrowsError(try reader.changes(since: held)) { error in
            XCTAssertEqual(error as? IndexError, .syncAnchorExpired)
        }
        XCTAssertThrowsError(try writer.changes(since: held)) { error in
            XCTAssertEqual(error as? IndexError, .syncAnchorExpired)
        }
        let atNewest = try reader.changes(since: newest)
        XCTAssertTrue(atNewest.entries.isEmpty)
        XCTAssertEqual(atNewest.newAnchor, newest)
    }

    /// A re-anchor writes an anchor for every row the system holds, directories first and
    /// none for a hidden name, and the newest re-anchor is kept on top of the row cap
    /// (docs/design/item-index.md, "Pruning and expiry"). With more rows than the cap, the
    /// fresh anchor it follows is pruned by count only when more than the cap of other
    /// anchors follow it, as it would be with no re-anchor: a re-anchor never expires the
    /// anchor it was written for.
    func testTheNewestReanchorIsKeptOnTopOfTheRowCap() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        for index in 0..<10 {
            try writer.upsert(
                item("id-\(index)", "f\(index).txt", parent: IndexWriter.rootIdentifier))
            try writer.appendAnchor(identifier: "id-\(index)", kind: .modified)
        }
        var link = item("id-link", "link", parent: IndexWriter.rootIdentifier)
        link.hidden = 1
        try writer.upsert(link)
        let fresh = try writer.currentSequence()

        XCTAssertEqual(try writer.anchorEveryRow(shownHidden: [0]), 11, "ten files and the root")
        let reanchored = try writer.changes(since: fresh, limit: 100).entries
        XCTAssertEqual(reanchored.count, 11)
        XCTAssertEqual(reanchored.first?.identifier, IndexWriter.rootIdentifier)
        XCTAssertFalse(reanchored.contains { $0.identifier == "id-link" })

        // A cap of three, which the re-anchor alone is past: nothing after the fresh
        // anchor goes, and three anchors of other work keep it so.
        try writer.pruneAnchors(maximumRows: 3)
        XCTAssertEqual(try writer.changes(since: fresh, limit: 100).entries.count, 11)
        for index in 0..<3 { try writer.appendAnchor(identifier: "id-\(index)", kind: .modified) }
        try writer.pruneAnchors(maximumRows: 3)
        XCTAssertEqual(try writer.changes(since: fresh, limit: 100).entries.count, 14)

        // A fourth is more than the cap, and expires the fresh anchor.
        try writer.appendAnchor(identifier: "id-3", kind: .modified)
        try writer.pruneAnchors(maximumRows: 3)
        XCTAssertThrowsError(try writer.changes(since: fresh)) { error in
            XCTAssertEqual(error as? IndexError, .syncAnchorExpired)
        }

        // Expiring every anchor takes the allowance with them.
        try writer.expireAnchors()
        XCTAssertEqual(try writer.meta(IndexSchema.MetaKey.reanchoredRows), "0")
    }

    func testMovingADirectoryRewritesEveryDescendantPath() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        try writer.upsert(
            IndexItem(
                identifier: "dir", path: Data("Documents".utf8),
                parent: IndexWriter.rootIdentifier, type: "directory"))
        try writer.upsert(item("child", "Documents/a.txt", parent: "dir"))
        try writer.addRoot(path: Data("Documents".utf8), reason: "viewed")

        try writer.rewritePaths(from: Data("Documents".utf8), to: Data("Papers".utf8))

        XCTAssertEqual(try writer.item(identifier: "dir")?.path, Data("Papers".utf8))
        // The identifier survives the move, which is the whole point of the index.
        XCTAssertEqual(try writer.item(identifier: "child")?.path, Data("Papers/a.txt".utf8))
        XCTAssertEqual(try writer.roots().first?.path, Data("Papers".utf8))
    }

    func testBackupProducesAReadableCopy() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        try writer.upsert(item("id-1", "a.txt", parent: IndexWriter.rootIdentifier))
        let backup = directory.appendingPathComponent("index.sqlite.bak")
        try writer.backup(to: backup)
        let reader = try IndexReader(path: backup.path)
        XCTAssertEqual(try reader.item(identifier: "id-1").filename, "a.txt")
    }

    /// The backup is written beside the old one and renamed over it, so a backup that
    /// fails leaves the previous one whole. Here the failure is SQLite's own refusal of a
    /// `VACUUM` inside a transaction (docs/design/item-index.md, "Backup").
    func testABackupThatFailsLeavesThePreviousOneInPlace() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        try writer.upsert(item("id-1", "a.txt", parent: IndexWriter.rootIdentifier))
        let backup = directory.appendingPathComponent("index.sqlite.bak")
        try writer.backup(to: backup)

        try writer.upsert(item("id-2", "b.txt", parent: IndexWriter.rootIdentifier))
        try writer.batch {
            XCTAssertThrowsError(try writer.backup(to: backup))
        }
        let reader = try IndexReader(path: backup.path)
        XCTAssertEqual(try reader.item(identifier: "id-1").filename, "a.txt")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: backup.path + ".partial"),
            "the half-written file is removed")

        try writer.backup(to: backup)
        let replaced = try IndexReader(path: backup.path)
        XCTAssertEqual(try replaced.item(identifier: "id-2").filename, "b.txt")
    }

    /// No anchor a sequence hands out is past its newest row, so one that is came from a
    /// sequence a restore or a rebuild replaced, and is answered `.syncAnchorExpired`
    /// rather than with whatever this sequence holds past that number.
    func testAnAnchorPastTheNewestRowExpires() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        let reader = try IndexReader(path: indexPath)
        try writer.appendAnchor(identifier: "a", kind: .modified)
        try writer.appendAnchor(identifier: "b", kind: .modified)
        let newest = try reader.currentSequence()

        XCTAssertThrowsError(try reader.changes(since: newest + 1)) { error in
            XCTAssertEqual(error as? IndexError, .syncAnchorExpired)
        }
        XCTAssertThrowsError(try writer.changes(since: newest + 40)) { error in
            XCTAssertEqual(error as? IndexError, .syncAnchorExpired)
        }
        XCTAssertTrue(try reader.changes(since: newest).entries.isEmpty)
        XCTAssertEqual(try reader.changes(since: newest - 1).entries.map(\.identifier), ["b"])
    }
}

/// Nested transactions (docs/design/item-index.md).
///
/// A directory listing is written in one transaction, which wraps a loop whose body calls
/// `appendAnchor` and `delete` - both of which open a transaction of their own. SQLite has
/// no nested `BEGIN`, so `batch` opens a `SAVEPOINT` rather than a second transaction when
/// one is already running (gotcha 45).
final class NestedTransactionTests: XCTestCase {

    /// Every database a test made. They are removed once the test is over and its writer
    /// closed, each with the `-wal` and `-shm` files WAL mode keeps beside it.
    private var databases: [URL] = []

    override func tearDownWithError() throws {
        for url in databases {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path + suffix)
            }
        }
        databases = []
    }

    private func writer() throws -> IndexWriter {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshdrive-nested-\(UUID().uuidString).sqlite")
        databases.append(url)
        return try IndexWriter(path: url.path)
    }

    func testABatchMayContainTheCallsThatOpenTheirOwnTransactions() throws {
        let index = try writer()
        try index.ensureRoot(mode: 0o755, uid: 0, gid: 0)

        try index.batch {
            // `appendAnchor` takes a transaction of its own when there is not one open
            // already, and `delete` always does; either way a `batch` around them holds.
            try index.appendAnchor(identifier: "a", kind: .modified)
            try index.appendAnchor(identifier: "b", kind: .modified)
        }
        XCTAssertEqual(try index.anchors(limit: 10).count, 2)
    }

    func testAnInnerFailureThatPropagatesRollsTheWholeBatchBack() throws {
        let index = try writer()
        try index.ensureRoot(mode: 0o755, uid: 0, gid: 0)
        let before = try index.anchors(limit: 100).count

        struct Boom: Error {}
        XCTAssertThrowsError(
            try index.batch {
                try index.appendAnchor(identifier: "a", kind: .modified)
                throw Boom()
            })
        XCTAssertEqual(try index.anchors(limit: 100).count, before)
    }

    func testTheConnectionIsUsableAfterANestedRollback() throws {
        let index = try writer()
        try index.ensureRoot(mode: 0o755, uid: 0, gid: 0)
        struct Boom: Error {}
        XCTAssertThrowsError(try index.batch { throw Boom() })
        // A leaked BEGIN would make this one fail too.
        try index.batch { _ = try index.appendAnchor(identifier: "c", kind: .modified) }
        XCTAssertEqual(try index.anchors(limit: 10).count, 1)
    }
}

/// A `StoredTime` a test moves by hand, for an `IndexWriter`'s clock.
private final class DrivenStoredClock: @unchecked Sendable {
    var now: StoredTime
    init(_ now: StoredTime) { self.now = now }
}
