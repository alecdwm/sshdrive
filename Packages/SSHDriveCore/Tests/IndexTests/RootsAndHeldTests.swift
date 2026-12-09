import XCTest
@testable import Index

/// The change-detection root set (docs/design/root-set.md), the mass-deletion guard's
/// held table (docs/design/change-detection.md), and the restore-into-the-live-database
/// half of docs/design/item-index.md.
final class RootsAndHeldTests: XCTestCase {

    private var directory: URL!
    private var indexPath: String!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshdrive-roots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        indexPath = directory.appendingPathComponent("index.sqlite").path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func bytes(_ string: String) -> Data { Data(string.utf8) }

    // MARK: migration

    /// Writes the version 2 schema by hand, with rows already in the tables and
    /// `meta.schema_version` at 2. The connection is local so it is closed by the time the
    /// writer opens the same file.
    private func makeVersion2Database() throws {
        let connection = try SQLiteConnection(path: indexPath, mode: .readWrite)
        try connection.execute("""
            CREATE TABLE roots (
                path BLOB NOT NULL,
                reason TEXT NOT NULL,
                last_seen REAL NOT NULL,
                PRIMARY KEY (path, reason)
            );
            CREATE TABLE held (
                path BLOB PRIMARY KEY,
                dir BLOB NOT NULL,
                first_missing REAL NOT NULL,
                recheck_at REAL NOT NULL
            );
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO meta (key, value) VALUES ('schema_version', '2');
            """)

        let root = try connection.prepare("INSERT INTO roots (path, reason, last_seen) VALUES (?1, ?2, ?3)")
        root.bind(1, bytes("Documents"))
        root.bind(2, "viewed")
        root.bind(3, 100.0)
        try root.run()

        let held = try connection.prepare(
            "INSERT INTO held (path, dir, first_missing, recheck_at) VALUES (?1, ?2, ?3, ?4)")
        held.bind(1, bytes("Documents/a.txt"))
        held.bind(2, bytes("Documents"))
        held.bind(3, 50.0)
        held.bind(4, 350.0)
        try held.run()
    }

    /// `CREATE TABLE IF NOT EXISTS` does not alter a table that is already there, so the
    /// added columns have to be applied explicitly - and the rows have to survive, since
    /// the index is the only copy of the identifiers we hold (docs/design/item-index.md).
    func testAVersion2DatabaseIsMigratedInPlaceAndKeepsItsRows() throws {
        try makeVersion2Database()

        let writer = try IndexWriter(path: indexPath)
        XCTAssertEqual(try writer.meta(IndexSchema.MetaKey.schemaVersion), "4")

        let roots = try writer.rootRows()
        XCTAssertEqual(roots.count, 1)
        XCTAssertEqual(roots.first?.path, bytes("Documents"))
        XCTAssertEqual(roots.first?.reason, "viewed")
        XCTAssertEqual(roots.first?.lastSeen, 100.0)
        // The new columns arrive with their defaults, nothing listed yet, and the row is
        // ranked in the order the root set sorts by.
        XCTAssertEqual(roots.first?.lastListed, 0)
        XCTAssertEqual(roots.first?.seenOrder, 1)
        XCTAssertEqual(roots.first?.listedOrder, 0)

        let held = try writer.heldRow(path: bytes("Documents/a.txt"))
        XCTAssertEqual(held?.dir, bytes("Documents"))
        XCTAssertEqual(held?.firstMissing, StoredTime(wall: 50))
        XCTAssertEqual(held?.checks, 0)
        XCTAssertEqual(held?.reason, "")
    }

    /// Writes the version 3 schema by hand, with an anchor and a held deletion in it and
    /// `meta.schema_version` at 3.
    private func makeVersion3Database() throws {
        let connection = try SQLiteConnection(path: indexPath, mode: .readWrite)
        try connection.execute("""
            CREATE TABLE anchors (
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                changed_identifier TEXT NOT NULL,
                change_kind TEXT NOT NULL,
                at REAL NOT NULL
            );
            CREATE TABLE held (
                path BLOB PRIMARY KEY,
                dir BLOB NOT NULL,
                first_missing REAL NOT NULL,
                recheck_at REAL NOT NULL,
                checks INTEGER NOT NULL DEFAULT 0,
                reason TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO meta (key, value) VALUES ('schema_version', '3');
            INSERT INTO anchors (changed_identifier, change_kind, at) VALUES ('a', 'modified', 100);
            INSERT INTO anchors (changed_identifier, change_kind, at) VALUES ('b', 'deleted', 200);
            INSERT INTO held (path, dir, first_missing, recheck_at, checks, reason)
                VALUES (X'446F63756D656E74732F612E747874', X'446F63756D656E7473', 50, 1850, 1, 'held');
            """)
    }

    /// Version 4 adds the readings of the clock that counts sleep. The rows already there
    /// keep their wall-clock times and carry no such reading, so they are measured on the
    /// wall clock; everything the agent writes from then on carries one. The anchors
    /// already there belong to no boot the writer knows, so the boot's anchors start
    /// after them.
    func testAVersion3DatabaseIsMigratedInPlaceAndKeepsItsRows() throws {
        try makeVersion3Database()
        let now = StoredTime(wall: 10_000, continuous: 700, boot: "boot-a")
        let writer = try IndexWriter(path: indexPath, clock: { now })
        XCTAssertEqual(try writer.meta(IndexSchema.MetaKey.schemaVersion), "4")

        let held = try writer.heldRow(path: bytes("Documents/a.txt"))
        XCTAssertEqual(held?.firstMissing, StoredTime(wall: 50))
        XCTAssertEqual(held?.recheckAt, 1_850)
        XCTAssertEqual(held?.checks, 1)
        XCTAssertEqual(held?.reason, "held")

        XCTAssertEqual(try writer.anchors().map(\.identifier), ["b", "a"])
        XCTAssertEqual(try writer.meta(IndexSchema.MetaKey.anchorsBoot), "boot-a")
        XCTAssertEqual(try writer.meta(IndexSchema.MetaKey.anchorsBootAfterSequence), "2")

        // A deletion held from now on carries all three readings.
        try writer.hold(
            path: bytes("Photos/b.jpg"), dir: bytes("Photos"), firstMissing: now,
            recheckDelay: 300, reason: "")
        XCTAssertEqual(try writer.heldRow(path: bytes("Photos/b.jpg"))?.firstMissing, now)
    }

    /// A held row's times, placed on the wall clock as it reads now: inside one boot the
    /// interval since the first absence is on the clock that counts sleep, whatever the
    /// wall clock did meanwhile; across a reboot it is on the wall clock.
    func testAHeldRowIsPlacedOnTheWallClockAsItReadsNow() {
        let first = StoredTime(wall: 1_000_000, continuous: 50, boot: "a")
        let row = IndexWriter.HeldRow(
            path: bytes("Photos/a.jpg"), dir: bytes("Photos"), firstMissing: first,
            recheckAt: 1_000_300)
        XCTAssertEqual(row.recheckDelay, 300)

        // Two minutes on, with the wall clock an hour back.
        let stepped = StoredTime(wall: 1_000_000 - 3600 + 120, continuous: 170, boot: "a")
        XCTAssertEqual(row.firstMissing(placedAt: stepped), stepped.wall - 120)
        XCTAssertEqual(row.recheckTime(placedAt: stepped), stepped.wall + 180)

        // After a reboot, ten minutes on by the wall clock.
        let rebooted = StoredTime(wall: 1_000_600, continuous: 30, boot: "b")
        XCTAssertEqual(row.firstMissing(placedAt: rebooted), 1_000_000)
        XCTAssertEqual(row.recheckTime(placedAt: rebooted), 1_000_300)
    }

    /// Opening twice must be a no-op the second time: the migration is guarded by
    /// `PRAGMA table_info`, and a second `ALTER TABLE` for a column that is there is an
    /// error that would take the whole open with it.
    func testMigratingTwiceIsHarmless() throws {
        try makeVersion2Database()
        _ = try IndexWriter(path: indexPath)
        let second = try IndexWriter(path: indexPath)
        XCTAssertEqual(try second.meta(IndexSchema.MetaKey.schemaVersion), "4")
        XCTAssertEqual(try second.rootRows().count, 1)
    }

    // MARK: roots

    func testOneDirectoryCarriesSeveralReasonsAndLeavesWhenTheLastGoes() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.addRoot(path: bytes("Photos"), reason: "viewed")
        try writer.addRoot(path: bytes("Photos"), reason: "materialized")
        XCTAssertEqual(try writer.rootRows().count, 2)
        XCTAssertEqual(Set(try writer.rootRows().map(\.path)), [bytes("Photos")])

        // One reason at a time leaves the directory in the set (docs/design/root-set.md).
        try writer.removeRoot(path: bytes("Photos"), reason: "viewed")
        XCTAssertEqual(try writer.rootRows().map(\.reason), ["materialized"])

        try writer.addRoot(path: bytes("Photos"), reason: "viewed")
        try writer.removeRoot(path: bytes("Photos"))
        XCTAssertTrue(try writer.rootRows().isEmpty)
    }

    /// The listing is of the directory, not of one reason for watching it, so the rotation
    /// key moves on every row - and the LRU key does not move at all, or a rotated
    /// `materialized` root would keep itself in the capped `viewed` set for ever.
    func testMarkRootListedMovesEveryReasonAndLeavesTheSeenOrderAlone() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.addRoot(path: bytes("Photos"), reason: "viewed")
        try writer.addRoot(path: bytes("Photos"), reason: "materialized")
        let seen = try writer.rootRows().map(\.seenOrder)
        let lastSeen = try writer.rootRows().map(\.lastSeen)

        let order = writer.nextRootOrder()
        try writer.markRootListed(path: bytes("Photos"), order: order, at: 1_700_000_500)

        let rows = try writer.rootRows()
        XCTAssertEqual(rows.map(\.listedOrder), [order, order])
        XCTAssertEqual(rows.map(\.lastListed), [1_700_000_500, 1_700_000_500])
        XCTAssertEqual(rows.map(\.seenOrder), seen)
        XCTAssertEqual(rows.map(\.lastSeen), lastSeen)
    }

    /// `status` reports the rotation period from the `materialized` count, which is
    /// `ceil(M / 64)` cycles (docs/design/root-set.md).
    func testRootCountCountsOneReasonOnly() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.addRoot(path: bytes("a"), reason: "materialized")
        try writer.addRoot(path: bytes("b"), reason: "materialized")
        try writer.addRoot(path: bytes("a"), reason: "viewed")
        XCTAssertEqual(try writer.rootCount(reason: "materialized"), 2)
        XCTAssertEqual(try writer.rootCount(reason: "viewed"), 1)
        XCTAssertEqual(try writer.rootCount(reason: "pinned"), 0)
    }

    /// Least recently listed first, which is the order the rotation consumes the set in.
    func testRootRowsComeBackInRotationOrder() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.addRoot(path: bytes("old"), reason: "materialized")
        try writer.addRoot(path: bytes("new"), reason: "materialized")
        try writer.markRootListed(path: bytes("old"), order: writer.nextRootOrder(), at: 10)
        try writer.markRootListed(path: bytes("new"), order: writer.nextRootOrder(), at: 20)
        XCTAssertEqual(try writer.rootRows().map(\.path), [bytes("old"), bytes("new")])
    }

    /// The root set's two orders are a count the writer keeps, so a step of the wall clock
    /// reorders nothing: a directory opened after the wall clock stepped back an hour is
    /// still the most recently seen, and one listed after it is still the most recently
    /// listed. The wall-clock readings are kept beside the orders, as they were taken.
    func testAStepOfTheWallClockReordersNoRoot() throws {
        let clock = WallClockBox(wall: 1_700_000_000)
        let writer = try IndexWriter(path: indexPath, clock: { StoredTime(wall: clock.wall) })
        try writer.addRoot(path: bytes("before"), reason: "viewed")
        clock.wall -= 3600
        try writer.addRoot(path: bytes("after"), reason: "viewed")
        XCTAssertEqual(try writer.roots().map(\.path), [bytes("before"), bytes("after")])
        XCTAssertEqual(try writer.roots().map(\.lastSeen), [1_700_000_000, 1_699_996_400])

        // Seeing the first again makes it the newest, wherever the wall clock is.
        clock.wall -= 3600
        try writer.addRoot(path: bytes("before"), reason: "viewed")
        XCTAssertEqual(try writer.roots().map(\.path), [bytes("after"), bytes("before")])

        try writer.markRootListed(path: bytes("before"), order: writer.nextRootOrder(), at: 2_000)
        try writer.markRootListed(path: bytes("after"), order: writer.nextRootOrder(), at: 1_000)
        XCTAssertEqual(try writer.rootRows().map(\.path), [bytes("before"), bytes("after")])
    }

    /// The count is read back from the table, so it runs on across a reopen - an agent
    /// restart, a reboot - and across a restore, whose rows bring their own orders back.
    func testTheCountRunsOnAcrossAReopenAndARestore() throws {
        let backupURL = directory.appendingPathComponent("index.sqlite.bak")
        do {
            let writer = try IndexWriter(path: indexPath)
            try writer.addRoot(path: bytes("a"), reason: "viewed")
            try writer.addRoot(path: bytes("b"), reason: "viewed")
        }
        let writer = try IndexWriter(path: indexPath)
        try writer.addRoot(path: bytes("c"), reason: "viewed")
        XCTAssertEqual(try writer.roots().map(\.path), [bytes("a"), bytes("b"), bytes("c")])
        XCTAssertEqual(try writer.roots().map(\.seenOrder), [1, 2, 3])

        try writer.backup(to: backupURL)
        for _ in 0 ..< 10 { try writer.addRoot(path: bytes("d"), reason: "viewed") }
        try writer.restore(fromBackupAt: backupURL)
        try writer.addRoot(path: bytes("e"), reason: "viewed")
        XCTAssertEqual(
            try writer.roots().map(\.path), [bytes("a"), bytes("b"), bytes("c"), bytes("e")])
        XCTAssertEqual(try writer.roots().last?.seenOrder, 4)
    }

    /// Version 4 adds the two orders to a `roots` table that sorted by the wall clock, and
    /// ranks the rows already there on it, so the order they had carries over: equal
    /// readings share a rank, a row never listed stays first in the rotation, and the
    /// count runs on past the highest rank.
    func testAVersion3RootsTableIsRankedOnItsWallClockColumns() throws {
        do {
            let connection = try SQLiteConnection(path: indexPath, mode: .readWrite)
            try connection.execute("""
                CREATE TABLE roots (
                    path BLOB NOT NULL,
                    reason TEXT NOT NULL,
                    last_seen REAL NOT NULL,
                    last_listed REAL NOT NULL DEFAULT 0,
                    PRIMARY KEY (path, reason)
                );
                CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                INSERT INTO meta (key, value) VALUES ('schema_version', '3');
                INSERT INTO roots VALUES (X'61', 'viewed', 300, 0);
                INSERT INTO roots VALUES (X'62', 'viewed', 100, 50);
                INSERT INTO roots VALUES (X'63', 'materialized', 200, 50);
                INSERT INTO roots VALUES (X'63', 'viewed', 400, 50);
                INSERT INTO roots VALUES (X'64', 'materialized', 100, 20);
                """)
        }
        let writer = try IndexWriter(path: indexPath)
        let seen = try writer.roots()
        XCTAssertEqual(seen.map { String(decoding: $0.path, as: UTF8.self) }, ["b", "d", "c", "a", "c"])
        XCTAssertEqual(seen.map(\.seenOrder), [1, 1, 2, 3, 4])
        let listed = try writer.rootRows()
        XCTAssertEqual(listed.map { String(decoding: $0.path, as: UTF8.self) }, ["a", "d", "b", "c", "c"])
        XCTAssertEqual(listed.map(\.listedOrder), [0, 1, 2, 2, 2])

        try writer.addRoot(path: bytes("e"), reason: "viewed")
        XCTAssertEqual(try writer.roots().last?.path, bytes("e"))
        XCTAssertEqual(try writer.roots().last?.seenOrder, 5)
    }

    /// A directory move rewrites `path` on the matching rows of `roots` and `held` in one
    /// transaction (docs/design/item-index.md), and must carry the version 3 columns
    /// across with them.
    func testMovingADirectoryKeepsTheRotationKeyAndTheHoldsClock() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        try writer.upsert(
            IndexItem(
                identifier: "dir", path: bytes("Documents"),
                parent: IndexWriter.rootIdentifier, type: "directory"))
        try writer.addRoot(path: bytes("Documents"), reason: "materialized")
        let order = writer.nextRootOrder()
        try writer.markRootListed(path: bytes("Documents"), order: order, at: 111)
        try writer.hold(
            path: bytes("Documents/a.txt"), dir: bytes("Documents"),
            firstMissing: StoredTime(wall: 50), recheckDelay: 300, reason: "half of Documents went missing")
        try writer.noteHoldChecked(path: bytes("Documents/a.txt"), recheckDelay: 1_800)

        try writer.rewritePaths(from: bytes("Documents"), to: bytes("Papers"))

        let root = try writer.rootRows().first
        XCTAssertEqual(root?.path, bytes("Papers"))
        XCTAssertEqual(root?.listedOrder, order)
        XCTAssertEqual(root?.lastListed, 111)

        let held = try writer.heldRow(path: bytes("Papers/a.txt"))
        XCTAssertEqual(held?.firstMissing, StoredTime(wall: 50))
        XCTAssertEqual(held?.checks, 1)
        XCTAssertEqual(held?.reason, "half of Documents went missing")
        XCTAssertNil(try writer.heldRow(path: bytes("Documents/a.txt")))
    }

    /// Deleted rows are deleted (docs/design/item-index.md), and a path that is gone has
    /// nothing left to watch: every `roots` row at it goes in the same transaction, while
    /// a sibling sharing the prefix keeps its own. A pin marker that goes with its row is
    /// handed over once, which is what tells the agent to rewrite `pins.json`.
    func testDeletingARowTakesItsRootsRowsAndHandsOverItsMarker() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        var photos = IndexItem(
            identifier: "photos", path: bytes("Photos"),
            parent: IndexWriter.rootIdentifier, type: "directory")
        photos.pinState = 1
        try writer.upsert(photos)
        try writer.upsert(
            IndexItem(
                identifier: "photos2", path: bytes("Photos2"),
                parent: IndexWriter.rootIdentifier, type: "directory"))
        try writer.addRoot(path: bytes("Photos"), reason: "viewed")
        try writer.addRoot(path: bytes("Photos"), reason: "materialized")
        try writer.addRoot(path: bytes("Photos2"), reason: "viewed")

        try writer.delete(identifier: "photos")

        XCTAssertNil(try writer.item(identifier: "photos"))
        XCTAssertEqual(try writer.rootRows().map(\.path), [bytes("Photos2")])
        XCTAssertEqual(writer.takeDeletedMarkers(), [bytes("Photos")])
        XCTAssertEqual(writer.takeDeletedMarkers(), [], "each marker is handed over once")
        XCTAssertTrue(try writer.pinMarkerRows().isEmpty)

        // A row with no marker goes without a note.
        try writer.delete(identifier: "photos2")
        XCTAssertTrue(try writer.rootRows().isEmpty)
        XCTAssertEqual(writer.takeDeletedMarkers(), [])

        // Deleting an identifier that has no row still writes its anchor and nothing else.
        let before = try writer.currentSequence()
        try writer.delete(identifier: "never-existed")
        XCTAssertEqual(try writer.currentSequence(), before + 1)
        XCTAssertEqual(writer.takeDeletedMarkers(), [])
    }

    /// A server move keeps the pin markers and nothing else of the old server's
    /// (docs/design/item-index.md#a-server-move). Every other row goes, with the `roots`
    /// rows, held deletions, `unreadable` entries and anchors, the sweep's stamp and the
    /// tier; a row with a marker stays at its path with its identifier and marker, waiting
    /// for it, with no xattrs, no change evidence and empty versions. The markers in force
    /// leave it out, and a waiting row that goes takes no anchor and hands over no marker.
    func testForgettingTheServerKeepsOnlyTheMarkersWaitingForTheirPaths() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        try writer.upsert(
            IndexItem(
                identifier: "docs", path: bytes("docs"), parent: IndexWriter.rootIdentifier,
                type: "directory", mtimeNanoseconds: 5, inode: 7, generation: 2,
                contentVersion: "0-0-2", metadataVersion: "old", lastFetch: 100, pinState: 1,
                kept: true, xattrs: bytes("tags")))
        try writer.upsert(
            IndexItem(
                identifier: "skip", path: bytes("docs/skip"), parent: "docs",
                type: "directory", pinState: -1))
        try writer.upsert(
            IndexItem(
                identifier: "notes", path: bytes("docs/notes.txt"), parent: "docs",
                type: "file", kept: true))
        try writer.upsert(
            IndexItem(
                identifier: "old", path: bytes("old"), parent: IndexWriter.rootIdentifier,
                type: "directory"))
        try writer.addRoot(path: bytes("old"), reason: "viewed")
        try writer.hold(
            path: bytes("old/a.txt"), dir: bytes("old"), firstMissing: StoredTime(wall: 1),
            recheckDelay: 300, reason: "old emptied")
        try writer.noteUnreadable(path: bytes("old"), at: StoredTime(wall: 1))
        try writer.setMeta(IndexSchema.MetaKey.sweepServerTime, "1000")
        try writer.setMeta(IndexSchema.MetaKey.watchTier, "helper")
        _ = try writer.appendAnchor(identifier: "notes", kind: .modified)
        let generation = try writer.meta(IndexSchema.MetaKey.generation)

        XCTAssertEqual(try writer.forgetServer(), 2, "two markers wait")

        XCTAssertEqual(
            try writer.allItems().map(\.identifier),
            [IndexWriter.rootIdentifier, "docs", "skip"])
        let docs = try XCTUnwrap(try writer.item(identifier: "docs"))
        XCTAssertEqual(docs.path, bytes("docs"))
        XCTAssertEqual(docs.pinState, 1)
        XCTAssertEqual(docs.hidden, IndexSchema.hiddenAwaitingPath)
        XCTAssertNil(docs.xattrs)
        XCTAssertNil(docs.mtimeNanoseconds)
        XCTAssertNil(docs.inode)
        XCTAssertNil(docs.lastFetch)
        XCTAssertEqual(docs.generation, 0)
        XCTAssertEqual(docs.contentVersion, "")
        XCTAssertEqual(docs.metadataVersion, "")
        XCTAssertEqual(try writer.item(identifier: "skip")?.pinState, -1)
        XCTAssertEqual(try writer.item(identifier: IndexWriter.rootIdentifier)?.hidden, 0)
        XCTAssertTrue(try writer.rootRows().isEmpty)
        XCTAssertTrue(try writer.heldRows().isEmpty)
        XCTAssertTrue(try writer.unreadableRows().isEmpty)
        XCTAssertNil(try writer.meta(IndexSchema.MetaKey.sweepServerTime))
        XCTAssertNil(try writer.meta(IndexSchema.MetaKey.watchTier))
        XCTAssertNotEqual(try writer.meta(IndexSchema.MetaKey.generation), generation)
        XCTAssertEqual(try writer.anchors().map(\.identifier), [IndexWriter.rootIdentifier])
        XCTAssertEqual(try writer.pinMarkerRows().map(\.marker), [1, -1])
        XCTAssertTrue(try writer.pinMarkerRows(inForceOnly: true).isEmpty)
        XCTAssertEqual(writer.takeDeletedMarkers(), [])

        let sequence = try writer.currentSequence()
        XCTAssertEqual(
            try writer.dropAwaitingRows(at: bytes("docs"), includingPath: false),
            [bytes("docs/skip")])
        XCTAssertEqual(
            try writer.dropAwaitingRows(at: bytes("docs"), includingPath: true), [bytes("docs")])
        XCTAssertEqual(try writer.currentSequence(), sequence, "no anchor for either")
        XCTAssertEqual(writer.takeDeletedMarkers(), [])
        XCTAssertTrue(try writer.pinMarkerRows().isEmpty)
    }

    // MARK: unreadable

    /// A directory a sweep could not read is kept with the time it was first named, which
    /// naming it again does not move, until the agent forgets it (`SQ-093`).
    func testAnUnreadableDirectoryKeepsTheTimeItWasFirstNamed() throws {
        let writer = try IndexWriter(path: indexPath)
        let first = StoredTime(wall: 100, continuous: 40, boot: "boot-1")
        try writer.noteUnreadable(path: bytes("docs/B"), at: first)
        try writer.noteUnreadable(path: bytes("docs/A"), at: StoredTime(wall: 150))
        try writer.noteUnreadable(path: bytes("docs/B"), at: StoredTime(wall: 200, continuous: 140, boot: "boot-1"))
        XCTAssertEqual(
            try writer.unreadableRows(),
            [
                IndexWriter.UnreadableRow(path: bytes("docs/A"), firstSeen: StoredTime(wall: 150)),
                IndexWriter.UnreadableRow(path: bytes("docs/B"), firstSeen: first),
            ])
        try writer.forgetUnreadable(path: bytes("docs/B"))
        XCTAssertEqual(try writer.unreadableRows().map(\.path), [bytes("docs/A")])

        // A new writer on the same file, as an agent restart opens it, and the read-only
        // reader `status` takes them from.
        let reopened = try IndexWriter(path: indexPath)
        XCTAssertEqual(try reopened.unreadableRows().map(\.path), [bytes("docs/A")])
        let reader = try IndexReader(path: indexPath)
        XCTAssertEqual(try reader.unreadableRows(), try reopened.unreadableRows())
    }

    /// A directory's row and its entry go together, and a move takes the entries under
    /// it along: an entry left at the old path names a directory there is no row for,
    /// and one already at the new path names the directory the move replaced.
    func testAnUnreadableEntryGoesWithItsRowAndMovesWithItsDirectory() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        for (identifier, path) in [("docs", "docs"), ("b", "docs/B"), ("c", "docs/C")] {
            try writer.upsert(
                IndexItem(
                    identifier: identifier, path: bytes(path),
                    parent: path.contains("/") ? "docs" : IndexWriter.rootIdentifier,
                    type: "directory"))
        }
        for path in ["docs/B", "docs/C", "papers/C", "docs2"] {
            try writer.noteUnreadable(path: bytes(path), at: StoredTime(wall: 10))
        }

        try writer.delete(identifier: "b")
        XCTAssertEqual(
            try writer.unreadableRows().map(\.path), [bytes("docs/C"), bytes("docs2"), bytes("papers/C")])

        try writer.rewritePaths(from: bytes("docs"), to: bytes("papers"))
        XCTAssertEqual(
            try writer.unreadableRows().map(\.path), [bytes("docs2"), bytes("papers/C")],
            "docs/C moved over the entry already at papers/C, and docs2 is not under docs")
    }

    // MARK: listing_errors

    /// A directory whose listing failed keeps the time of its first failure, which another
    /// failure does not move, and what the last failure met, until it is forgotten.
    func testAListingErrorKeepsItsFirstFailureAndItsLastError() throws {
        let writer = try IndexWriter(path: indexPath)
        let first = StoredTime(wall: 100, continuous: 40, boot: "boot-1")
        try writer.noteListingError(path: bytes("docs/B"), error: "Permission denied.", at: first)
        try writer.noteListingError(path: bytes("docs/A"), error: "Failure", at: StoredTime(wall: 150))
        try writer.noteListingError(
            path: bytes("docs/B"), error: "Failure",
            at: StoredTime(wall: 200, continuous: 140, boot: "boot-1"))
        XCTAssertEqual(
            try writer.listingErrorRows(),
            [
                IndexWriter.ListingErrorRow(
                    path: bytes("docs/A"), error: "Failure", firstFailed: StoredTime(wall: 150)),
                IndexWriter.ListingErrorRow(path: bytes("docs/B"), error: "Failure", firstFailed: first),
            ])
        try writer.forgetListingError(path: bytes("docs/B"))
        XCTAssertEqual(try writer.listingErrorRows().map(\.path), [bytes("docs/A")])

        // A new writer on the same file, as an agent restart opens it, and the read-only
        // reader `status` takes them from.
        let reopened = try IndexWriter(path: indexPath)
        XCTAssertEqual(try reopened.listingErrorRows().map(\.path), [bytes("docs/A")])
        let reader = try IndexReader(path: indexPath)
        XCTAssertEqual(try reader.listingErrorRows(), try reopened.listingErrorRows())
    }

    /// A directory's row and its listing error go together, and a move takes the errors
    /// under it along: one left at the old path names a directory there is no row for,
    /// and one already at the new path names the directory the move replaced.
    func testAListingErrorGoesWithItsRowAndMovesWithItsDirectory() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        for (identifier, path) in [("docs", "docs"), ("b", "docs/B"), ("c", "docs/C")] {
            try writer.upsert(
                IndexItem(
                    identifier: identifier, path: bytes(path),
                    parent: path.contains("/") ? "docs" : IndexWriter.rootIdentifier,
                    type: "directory"))
        }
        for path in ["docs/B", "docs/C", "papers/C", "docs2"] {
            try writer.noteListingError(path: bytes(path), error: path, at: StoredTime(wall: 10))
        }

        try writer.delete(identifier: "b")
        XCTAssertEqual(
            try writer.listingErrorRows().map(\.path),
            [bytes("docs/C"), bytes("docs2"), bytes("papers/C")])

        try writer.rewritePaths(from: bytes("docs"), to: bytes("papers"))
        XCTAssertEqual(
            try writer.listingErrorRows().map { [String(decoding: $0.path, as: UTF8.self), $0.error] },
            [["docs2", "docs2"], ["papers/C", "docs/C"]],
            "docs/C moved over the error already at papers/C, and docs2 is not under docs")
    }

    // MARK: held

    func testHoldingAndReleasingOneDeletion() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.hold(
            path: bytes("Photos/a.jpg"), dir: bytes("Photos"),
            firstMissing: StoredTime(wall: 100), recheckDelay: 300, reason: "Photos emptied")

        let row = try writer.heldRow(path: bytes("Photos/a.jpg"))
        XCTAssertEqual(row?.dir, bytes("Photos"))
        XCTAssertEqual(row?.firstMissing, StoredTime(wall: 100))
        XCTAssertEqual(row?.recheckAt, 400)
        XCTAssertEqual(row?.checks, 0)
        XCTAssertEqual(row?.reason, "Photos emptied")
        XCTAssertEqual(try writer.heldCount(), 1)

        // It reappeared, so nothing was ever reported (docs/design/change-detection.md).
        try writer.releaseHold(path: bytes("Photos/a.jpg"))
        XCTAssertNil(try writer.heldRow(path: bytes("Photos/a.jpg")))
        XCTAssertEqual(try writer.heldCount(), 0)
    }

    /// The deletions are applied after the second re-check counted from when the item was
    /// *first* seen missing. A re-list that finds it missing again must not restart that
    /// clock, or the hold would renew itself for ever, 5 minutes at a time.
    func testHoldingAnAlreadyHeldPathKeepsItsFirstMissingAndItsChecks() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.hold(
            path: bytes("Photos/a.jpg"), dir: bytes("Photos"),
            firstMissing: StoredTime(wall: 100), recheckDelay: 300, reason: "Photos emptied")
        try writer.noteHoldChecked(path: bytes("Photos/a.jpg"), recheckDelay: 1_800)
        XCTAssertEqual(try writer.heldRow(path: bytes("Photos/a.jpg"))?.checks, 1)

        try writer.hold(
            path: bytes("Photos/a.jpg"), dir: bytes("Photos"),
            firstMissing: StoredTime(wall: 999, continuous: 5_000, boot: "b"),
            recheckDelay: 1_800, reason: "still missing")

        let row = try writer.heldRow(path: bytes("Photos/a.jpg"))
        XCTAssertEqual(row?.firstMissing, StoredTime(wall: 100))
        XCTAssertEqual(row?.checks, 1)
        // What the second hold does refresh: when to look again, counted from the first
        // absence it kept, and what to tell the user.
        XCTAssertEqual(row?.recheckAt, 1_900)
        XCTAssertEqual(row?.recheckDelay, 1_800)
        XCTAssertEqual(row?.reason, "still missing")
    }

    func testNoteHoldCheckedCountsTheTwoRechecks() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.hold(
            path: bytes("Photos/a.jpg"), dir: bytes("Photos"),
            firstMissing: StoredTime(wall: 0), recheckDelay: 300, reason: "")
        try writer.noteHoldChecked(path: bytes("Photos/a.jpg"), recheckDelay: 1_800)
        XCTAssertEqual(try writer.heldRow(path: bytes("Photos/a.jpg"))?.checks, 1)
        XCTAssertEqual(try writer.heldRow(path: bytes("Photos/a.jpg"))?.recheckAt, 1_800)
        try writer.noteHoldChecked(path: bytes("Photos/a.jpg"), recheckDelay: 3_600)
        XCTAssertEqual(try writer.heldRow(path: bytes("Photos/a.jpg"))?.checks, 2)
    }

    /// The re-check works one directory at a time: one `readdir` answers for every item
    /// that went missing from it.
    func testHeldRowsByDirectory() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.hold(path: bytes("Photos/a.jpg"), dir: bytes("Photos"), firstMissing: StoredTime(wall: 0), recheckDelay: 300, reason: "")
        try writer.hold(path: bytes("Photos/b.jpg"), dir: bytes("Photos"), firstMissing: StoredTime(wall: 0), recheckDelay: 300, reason: "")
        try writer.hold(path: bytes("Docs/c.txt"), dir: bytes("Docs"), firstMissing: StoredTime(wall: 0), recheckDelay: 300, reason: "")

        XCTAssertEqual(try writer.heldRows(dir: bytes("Photos")).map(\.path),
                       [bytes("Photos/a.jpg"), bytes("Photos/b.jpg")])
        XCTAssertEqual(try writer.heldRows(dir: bytes("Docs")).count, 1)
        XCTAssertEqual(try writer.heldRows().count, 3)
    }

    /// Containment is decided on bytes: server names need not be UTF-8
    /// (docs/design/names-and-attributes.md), and the separator is required, so
    /// "photos2" is not under "photos".
    func testReleasingASubtreeTakesNonUTF8NamesAndSparesAPrefixSibling() throws {
        let writer = try IndexWriter(path: indexPath)
        let invalid = bytes("photos/") + Data([0xFF, 0xFE, 0x80])
        try writer.hold(path: bytes("photos"), dir: bytes(""), firstMissing: StoredTime(wall: 0), recheckDelay: 300, reason: "")
        try writer.hold(path: bytes("photos/a.jpg"), dir: bytes("photos"), firstMissing: StoredTime(wall: 0), recheckDelay: 300, reason: "")
        try writer.hold(path: invalid, dir: bytes("photos"), firstMissing: StoredTime(wall: 0), recheckDelay: 300, reason: "")
        try writer.hold(path: bytes("photos2/a.jpg"), dir: bytes("photos2"), firstMissing: StoredTime(wall: 0), recheckDelay: 300, reason: "")
        try writer.hold(path: bytes("photosaurus"), dir: bytes(""), firstMissing: StoredTime(wall: 0), recheckDelay: 300, reason: "")

        try writer.releaseHolds(under: bytes("photos"))

        XCTAssertEqual(
            try writer.heldRows().map(\.path),
            [bytes("photos2/a.jpg"), bytes("photosaurus")])
    }

    /// The location root is the empty path, and it contains everything
    /// (docs/design/item-index.md).
    func testTheEmptyRootContainsEveryHeldPath() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.hold(path: bytes("a"), dir: bytes(""), firstMissing: StoredTime(wall: 0), recheckDelay: 300, reason: "")
        try writer.hold(path: bytes("b/c"), dir: bytes("b"), firstMissing: StoredTime(wall: 0), recheckDelay: 300, reason: "")
        try writer.releaseHolds(under: Data())
        XCTAssertEqual(try writer.heldCount(), 0)
    }

    // MARK: restore

    /// The restore goes **into** the live database (docs/design/item-index.md): the same
    /// `IndexWriter`
    /// instance, holding the same connection, sees the restored rows, and the file keeps
    /// its inode. A replace of the file at the path would satisfy neither, and the
    /// extension's reader - which holds the database open across calls - would go on
    /// reading the unlinked one.
    func testRestoreGoesIntoTheLiveConnectionAndBumpsTheGeneration() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        try writer.upsert(
            IndexItem(
                identifier: "id-1", path: bytes("a.txt"),
                parent: IndexWriter.rootIdentifier, type: "file"))
        let backup = directory.appendingPathComponent("index.sqlite.bak")
        try writer.backup(to: backup)

        // Diverge from the backup: one row gone, one row that the backup never had.
        try writer.delete(identifier: "id-1")
        try writer.upsert(
            IndexItem(
                identifier: "id-2", path: bytes("b.txt"),
                parent: IndexWriter.rootIdentifier, type: "file"))

        let generationBefore = try writer.meta(IndexSchema.MetaKey.generation)
        let inodeBefore = try FileManager.default.attributesOfItem(atPath: indexPath)[.systemFileNumber] as? NSNumber

        try writer.restore(fromBackupAt: backup)

        XCTAssertNotNil(try writer.item(identifier: "id-1"))
        XCTAssertNil(try writer.item(identifier: "id-2"))
        XCTAssertNotEqual(try writer.meta(IndexSchema.MetaKey.generation), generationBefore)

        let inodeAfter = try FileManager.default.attributesOfItem(atPath: indexPath)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(inodeBefore, inodeAfter)
    }

    /// A reader opened before the restore sees the restored rows too, since the file it
    /// has open is still the file that was restored into.
    func testAReaderOpenedBeforeTheRestoreSeesTheRestoredRows() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        try writer.upsert(
            IndexItem(
                identifier: "id-1", path: bytes("a.txt"),
                parent: IndexWriter.rootIdentifier, type: "file"))
        let backup = directory.appendingPathComponent("index.sqlite.bak")
        try writer.backup(to: backup)

        let reader = try IndexReader(path: indexPath)
        try writer.delete(identifier: "id-1")
        XCTAssertThrowsError(try reader.item(identifier: "id-1"))

        try writer.restore(fromBackupAt: backup)
        XCTAssertNoThrow(try reader.item(identifier: "id-1"))
    }

    /// The system may hold any anchor the replaced database handed out, and the walk and
    /// the sweep after a restore write anchors of their own. The restore sets the sequence
    /// past every number the replaced database issued, so after the expiry each anchor the
    /// system can hold is answered `.syncAnchorExpired`, however many anchors the new
    /// sequence has written by the time the system asks.
    func testARestoreSetsTheSequencePastEveryAnchorTheReplacedDatabaseIssued() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        try writer.appendAnchor(identifier: "a", kind: .modified)
        let backup = directory.appendingPathComponent("index.sqlite.bak")
        try writer.backup(to: backup)
        for name in ["b", "c", "d", "e"] {
            try writer.appendAnchor(identifier: name, kind: .modified)
        }
        let held = try writer.currentSequence()
        let issued = try writer.issuedAnchorSequence()
        XCTAssertEqual(issued, held)

        try writer.restore(fromBackupAt: backup)
        try writer.expireAnchors()
        // The walk and the first sweep write anchors before the system asks.
        for name in ["w1", "w2", "w3", "w4", "w5"] {
            try writer.appendAnchor(identifier: name, kind: .modified)
        }
        XCTAssertGreaterThan(try writer.currentSequence(), held)
        for anchor in [held, held - 2, Int64(0)] {
            XCTAssertThrowsError(try writer.changes(since: anchor), "anchor \(anchor)") { error in
                XCTAssertEqual(error as? IndexError, .syncAnchorExpired)
            }
        }
        let fresh = try writer.changes(since: held + 1)
        XCTAssertEqual(fresh.entries.map(\.identifier).suffix(5), ["w1", "w2", "w3", "w4", "w5"])
    }

    /// A sequence number read off a damaged page is ignored rather than set: one near
    /// `Int64.max` would leave no room for the next anchor.
    func testASequenceNumberThatCannotBeOneIsNotSet() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.appendAnchor(identifier: "a", kind: .modified)
        try writer.liftAnchorSequence(past: Int64.max - 1)
        try writer.liftAnchorSequence(past: -5)
        XCTAssertEqual(try writer.issuedAnchorSequence(), 1)
        try writer.liftAnchorSequence(past: 10)
        XCTAssertEqual(try writer.issuedAnchorSequence(), 11)
        try writer.appendAnchor(identifier: "b", kind: .modified)
        XCTAssertEqual(try writer.anchors().first?.sequence, 12)
    }

    /// A database too damaged to say how far its sequence had got gives no number, and a
    /// number read off a damaged page that cannot be a sequence number is no number either.
    /// The restore then starts the sequence `unreadSequenceMargin` past the backup's own,
    /// so every anchor the replaced database issued after the backup still expires, however
    /// many anchors the walk and the first sweep write before the system asks.
    func testARestoreThatCannotReadTheReplacedSequenceStartsPastTheBackupByTheMargin() throws {
        for (index, replaced) in [nil, Int64.max - 1, -5].enumerated() {
            let path = directory.appendingPathComponent("unread-\(index).sqlite").path
            let writer = try IndexWriter(path: path)
            try writer.ensureRoot()
            try writer.appendAnchor(identifier: "a", kind: .modified)
            let backup = directory.appendingPathComponent("unread-\(index).sqlite.bak")
            try writer.backup(to: backup)
            let own = try writer.issuedAnchorSequence()
            for name in ["b", "c", "d", "e"] {
                try writer.appendAnchor(identifier: name, kind: .modified)
            }
            let held = try writer.currentSequence()

            let start = try writer.restore(fromBackupAt: backup, replacedSequence: replaced)
            XCTAssertEqual(start, .pastMargin(own: own), "replaced \(String(describing: replaced))")
            try writer.expireAnchors()
            for name in ["w1", "w2", "w3", "w4", "w5", "w6"] {
                try writer.appendAnchor(identifier: name, kind: .modified)
            }
            let fresh = try XCTUnwrap(try writer.anchors(limit: 7).last?.sequence)
            XCTAssertGreaterThan(fresh, own + IndexWriter.unreadSequenceMargin)
            for anchor in [held, held - 2, Int64(0)] {
                XCTAssertThrowsError(
                    try writer.changes(since: anchor),
                    "replaced \(String(describing: replaced)), anchor \(anchor)"
                ) { error in
                    XCTAssertEqual(error as? IndexError, .syncAnchorExpired)
                }
            }
        }
    }

    /// An emptied file has a sequence of its own of 0. One that replaced a database
    /// whose sequence was read starts past that number, and one that replaced a database
    /// nothing could read starts at the margin, with the expiry's fresh row beyond it.
    func testAnEmptiedFileStartsItsSequencePastTheOneItReplaced() throws {
        let read = try IndexWriter(path: indexPath)
        XCTAssertEqual(try read.startSequence(afterReplacing: 40), .pastReplaced(40))
        try read.expireAnchors()
        XCTAssertEqual(try read.currentSequence(), 42)

        let unread = try IndexWriter(
            path: directory.appendingPathComponent("emptied.sqlite").path)
        XCTAssertEqual(try unread.startSequence(afterReplacing: nil), .pastMargin(own: 0))
        try unread.expireAnchors()
        XCTAssertEqual(try unread.currentSequence(), IndexWriter.unreadSequenceMargin + 2)
        XCTAssertThrowsError(try unread.changes(since: 1_000_000)) { error in
            XCTAssertEqual(error as? IndexError, .syncAnchorExpired)
        }
    }

    func testIntegrityCheckPassesOnAHealthyDatabase() throws {
        let writer = try IndexWriter(path: indexPath)
        try writer.ensureRoot()
        XCTAssertTrue(try writer.integrityCheck())
    }

    /// The sidecars go with the database, because a zero-length database with a surviving
    /// WAL would have that WAL replayed into it on the next open (docs/design/item-index.md),
    /// and each is truncated under its own inode. Run against plain files rather than a
    /// live index:
    /// the whole point of the close-first rule is that truncating the `-shm` under a
    /// process that has it mapped faults that process, and a test that did it to its own
    /// connection would be testing the crash.
    func testTruncateDatabaseFilesEmptiesTheDatabaseAndItsSidecars() throws {
        let base = directory.appendingPathComponent("corrupt.sqlite").path
        for suffix in ["", "-wal", "-shm"] {
            XCTAssertTrue(FileManager.default.createFile(atPath: base + suffix, contents: Data(repeating: 0x41, count: 4096)))
        }

        try IndexWriter.truncateDatabaseFiles(at: base)

        for suffix in ["", "-wal", "-shm"] {
            let file = base + suffix
            // Truncated, not unlinked: the inode is what a surviving handle still points at.
            XCTAssertTrue(FileManager.default.fileExists(atPath: file), "\(file) should still be there")
            let size = (try FileManager.default.attributesOfItem(atPath: file)[.size] as? NSNumber)?.intValue
            XCTAssertEqual(size, 0, "\(file) should be empty")
        }

        // A database with no sidecars at all is the ordinary case after a clean close.
        let lonely = directory.appendingPathComponent("lonely.sqlite").path
        XCTAssertTrue(FileManager.default.createFile(atPath: lonely, contents: Data([0x41])))
        XCTAssertNoThrow(try IndexWriter.truncateDatabaseFiles(at: lonely))
    }

    /// A file whose header is not SQLite's fails the open as no database at all, which is
    /// what the agent empties and builds again; a file it may not read fails it as
    /// something else, which says nothing about what the file holds. A writer that never
    /// opened throws on every call, as a closed one does.
    func testOnlyAFileThatIsNoDatabaseIsReadAsOne() throws {
        let junk = directory.appendingPathComponent("junk.sqlite")
        try Data(repeating: 0x5a, count: 4096).write(to: junk)
        XCTAssertThrowsError(try IndexWriter(path: junk.path)) { error in
            XCTAssertEqual(
                (error as? SQLiteConnection.SQLiteError)?.meansTheFileIsNotADatabase, true,
                "\(error)")
        }
        if getuid() != 0 {
            let locked = directory.appendingPathComponent("locked.sqlite")
            _ = try IndexWriter(path: locked.path)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o000], ofItemAtPath: locked.path)
            defer {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o644], ofItemAtPath: locked.path)
            }
            XCTAssertThrowsError(try IndexWriter(path: locked.path)) { error in
                XCTAssertEqual(
                    (error as? SQLiteConnection.SQLiteError)?.meansTheFileIsNotADatabase, false,
                    "\(error)")
            }
        }
        let unopened = IndexWriter(unopenedAt: junk.path)
        XCTAssertFalse(unopened.isOpen)
        XCTAssertThrowsError(try unopened.integrityCheck())
        XCTAssertFalse(unopened.isReconciling)
    }

    /// A file that is there and cannot be written is not skipped: the truncate throws
    /// before it has emptied any of the three, so the database is neither opened again as it
    /// was nor emptied beside a WAL the next open would replay into it.
    func testTruncateDatabaseFilesThrowsForAFileItCannotWrite() throws {
        // Root writes through the mode, so there is nothing to refuse.
        try XCTSkipIf(getuid() == 0, "running as root")
        for locked in ["", "-wal", "-shm"] {
            let base = directory.appendingPathComponent("locked\(locked).sqlite").path
            for suffix in ["", "-wal", "-shm"] {
                XCTAssertTrue(FileManager.default.createFile(atPath: base + suffix, contents: Data(repeating: 0x41, count: 4096)))
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: base + locked)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: base + locked) }

            XCTAssertThrowsError(try IndexWriter.truncateDatabaseFiles(at: base), "locked\(locked)")
            for suffix in ["", "-wal", "-shm"] {
                let size = (try FileManager.default.attributesOfItem(atPath: base + suffix)[.size] as? NSNumber)?.intValue
                XCTAssertEqual(size, 4096, "locked\(locked): \(suffix) is left as it was")
            }
        }
    }

    /// The recovery closes the agent's own writer before it empties the file. Every call on
    /// a closed writer throws, and the writer opened after the truncate takes the file at
    /// once rather than waiting out the busy timeout on the closed one's lock.
    func testAWriterClosedBeforeATruncateLeavesTheFileToTheNextOne() throws {
        let first = try IndexWriter(path: indexPath)
        try first.ensureRoot()
        XCTAssertTrue(try first.integrityCheck())
        XCTAssertTrue(first.isOpen)

        first.close()
        XCTAssertFalse(first.isOpen)
        XCTAssertThrowsError(try first.integrityCheck())
        XCTAssertThrowsError(try first.item(identifier: IndexWriter.rootIdentifier))
        first.close()

        try IndexWriter.truncateDatabaseFiles(at: indexPath)
        let began = Date()
        let second = try IndexWriter(path: indexPath)
        XCTAssertLessThan(Date().timeIntervalSince(began), 2, "no wait on the closed writer's lock")
        XCTAssertTrue(try second.integrityCheck())
        XCTAssertNil(try second.item(identifier: IndexWriter.rootIdentifier), "the file was emptied")
    }
}

// MARK: the pin queries (docs/design/pinning.md)

/// `pin_state` is the sole authority for markers, and the two queries the pin machinery
/// asks of it: which paths carry a marker, and which rows a marker change has to rewrite.
final class PinQueryTests: XCTestCase {

    private var directory: URL!
    private var writer: IndexWriter!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshdrive-pinq-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        writer = try IndexWriter(path: directory.appendingPathComponent("index.sqlite").path)
        _ = try writer.ensureRoot()
    }

    override func tearDownWithError() throws {
        writer = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func add(_ path: String, pinState: Int64 = 0, type: String = "file") throws {
        try writer.upsert(
            IndexItem(
                identifier: "id-\(path)", path: Data(path.utf8),
                parent: IndexWriter.rootIdentifier, type: type, pinState: pinState))
    }

    func testOnlyExplicitMarkersAreReturned() throws {
        try add("Projects", pinState: 1, type: "directory")
        try add("Projects/archive", pinState: -1, type: "directory")
        try add("Projects/src/main.swift")
        let rows = try writer.pinMarkerRows()
        XCTAssertEqual(rows.map { String(decoding: $0.path, as: UTF8.self) },
                       ["Projects", "Projects/archive"])
        XCTAssertEqual(rows.map(\.marker), [1, -1])
    }

    func testItemsUnderIsAByteRangeAndRespectsTheSeparator() throws {
        try add("Photos", type: "directory")
        try add("Photos/2026/a.jpg")
        try add("Photos/2026/b.jpg")
        // Shares the prefix but is not under it: the separator is what tells them apart.
        try add("Photos2/c.jpg")
        let under = try writer.items(under: Data("Photos".utf8))
        XCTAssertEqual(under.map { String(decoding: $0.path, as: UTF8.self) },
                       ["Photos/2026/a.jpg", "Photos/2026/b.jpg"])
    }

    func testEverythingIsUnderTheLocationRootExceptTheRootRow() throws {
        try add("a")
        try add("a/b")
        let under = try writer.items(under: Data())
        XCTAssertEqual(under.map { String(decoding: $0.path, as: UTF8.self) }, ["a", "a/b"])
        XCTAssertFalse(under.contains { $0.identifier == IndexWriter.rootIdentifier })
    }

    func testANameThatIsNotUTF8StaysDistinct() throws {
        // Two directories that decode alike but are different bytes: a `LIKE` on a decoded
        // string would put one's children under the other.
        let pin = Data([0x70, 0xFF])
        let other = Data([0x70, 0xFE])
        try writer.upsert(
            IndexItem(identifier: "p", path: pin, parent: IndexWriter.rootIdentifier,
                      type: "directory", pinState: 1))
        try writer.upsert(
            IndexItem(identifier: "pc", path: pin + Data([0x2F, 0x78]),
                      parent: "p", type: "file"))
        try writer.upsert(
            IndexItem(identifier: "oc", path: other + Data([0x2F, 0x78]),
                      parent: IndexWriter.rootIdentifier, type: "file"))
        let under = try writer.items(under: pin)
        XCTAssertEqual(under.map(\.identifier), ["pc"])
    }

    // MARK: the marker index

    private var indexPath: String { directory.appendingPathComponent("index.sqlite").path }

    /// `EXPLAIN QUERY PLAN` of `IndexSchema.pinMarkerQuery` on a connection of its own,
    /// one `detail` per step.
    private func markerQueryPlan(_ mode: SQLiteConnection.OpenMode) throws -> [String] {
        let connection = try SQLiteConnection(path: indexPath, mode: mode)
        let statement = try connection.prepare("EXPLAIN QUERY PLAN " + IndexSchema.pinMarkerQuery)
        defer { statement.reset() }
        var details: [String] = []
        while try statement.step() { details.append(statement.string(3) ?? "") }
        return details
    }

    /// `COVERING` says no row of `items` is read, and a single step says nothing is
    /// sorted: a sort is a step of its own.
    private func assertReadsOnlyTheMarkerIndex(
        _ plan: [String], _ connection: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(plan.count, 1, "\(connection): \(plan)", file: file, line: line)
        XCTAssertTrue(
            plan.first?.contains("USING COVERING INDEX items_pin_markers") == true,
            "\(connection): \(plan)", file: file, line: line)
    }

    /// The root set is built from the markers several times a cycle. Without the partial
    /// index the query walks the whole path index and reads every row of `items` to find
    /// a handful of markers; with it, the query reads one index entry per marker, on the
    /// writer's connection and on the read-only reader's alike.
    func testTheMarkerQueryReadsOnlyItsPartialIndex() throws {
        try add("Projects", pinState: 1, type: "directory")
        try add("Projects/archive", pinState: -1, type: "directory")
        try add("Projects/src/main.swift")
        assertReadsOnlyTheMarkerIndex(try markerQueryPlan(.readWrite), "read-write")
        assertReadsOnlyTheMarkerIndex(try markerQueryPlan(.readOnly), "read-only")
    }

    /// A database an earlier version wrote has no marker index. The writer's next open
    /// creates it, and the reader, which can create nothing, reads it from then on.
    func testAnIndexWithoutTheMarkerIndexGetsItWhenTheWriterOpensIt() throws {
        try add("Projects", pinState: 1, type: "directory")
        writer = nil
        try SQLiteConnection(path: indexPath, mode: .readWrite)
            .execute("DROP INDEX items_pin_markers")
        XCTAssertFalse(try markerQueryPlan(.readOnly).contains { $0.contains("items_pin_markers") })

        writer = try IndexWriter(path: indexPath)
        assertReadsOnlyTheMarkerIndex(try markerQueryPlan(.readOnly), "after the open")
        XCTAssertEqual(try writer.pinMarkerRows().map(\.marker), [1])
    }

    /// A backup brings back the schema of the version that wrote it, and the restore
    /// copies it into the live database without the open that would create the index.
    /// The restore applies the schema itself.
    func testARestoreFromABackupWithoutTheMarkerIndexLeavesTheIndexInPlace() throws {
        try add("Projects", pinState: 1, type: "directory")
        let backup = directory.appendingPathComponent("index.sqlite.bak")
        try writer.backup(to: backup)
        try SQLiteConnection(path: backup.path, mode: .readWrite)
            .execute("DROP INDEX items_pin_markers")

        try writer.restore(fromBackupAt: backup)
        assertReadsOnlyTheMarkerIndex(try markerQueryPlan(.readOnly), "after the restore")
        XCTAssertEqual(try writer.pinMarkerRows().map(\.marker), [1])
    }
}

/// A wall clock a test steps by hand, for an `IndexWriter`'s clock.
private final class WallClockBox: @unchecked Sendable {
    var wall: Double
    init(wall: Double) { self.wall = wall }
}
