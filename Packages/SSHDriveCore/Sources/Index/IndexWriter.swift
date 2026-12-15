import Foundation
#if canImport(SQLite3)
    import SQLite3
#else
    import CSQLite
#endif
import Logging

/// The agent's connection to a domain's index. The agent is the only writer
/// (docs/design/components.md, docs/design/extension.md), so this class holds no lock of
/// its own beyond the one serial queue the agent runs it on.
public final class IndexWriter {
    /// The permanent row for the location root: the empty path, and the identifier the
    /// system knows as `NSFileProviderItemIdentifier.rootContainer`.
    public static let rootIdentifier = "NSFileProviderRootContainerItemIdentifier"

    private let connection: SQLiteConnection
    public let path: String
    /// The paths whose pin marker a `delete` has taken with its row, collected until
    /// `takeDeletedMarkers` hands them over.
    private var deletedMarkers: [Data] = []
    /// What an anchor is stamped with and `pruneAnchors` measures against: the agent's
    /// three readings (`AgentClock.storedTime()`), or the wall clock alone for a writer
    /// that has no agent clock to read.
    private let clock: () -> StoredTime
    /// The last value `nextRootOrder` handed out. It is read back from `roots` whenever the
    /// schema is applied, at every open and after every restore, so the count runs on
    /// across a restart of the agent, a reboot and a restore.
    private var rootOrder: Int64 = 0

    public init(path: String, clock: @escaping () -> StoredTime = IndexWriter.wallClock) throws {
        self.path = path
        self.clock = clock
        self.connection = try SQLiteConnection(path: path, mode: .readWrite)
        try applySchema()
    }

    /// A writer with no connection, for an index SQLite will not read as a database
    /// (`SQLiteError.meansTheFileIsNotADatabase`): every call throws as after `close()`.
    /// The agent's recovery reads it as an index that cannot be opened at all, empties
    /// the file and opens it again (`IndexReconcile.health(of:)`).
    public init(unopenedAt path: String, clock: @escaping () -> StoredTime = IndexWriter.wallClock) {
        self.path = path
        self.clock = clock
        self.connection = SQLiteConnection(closedAt: path)
    }

    /// Whether the connection is open: false once `close()` has run, and for a
    /// writer that never opened.
    public var isOpen: Bool { !connection.isClosed }

    /// Closes the connection now (`SQLiteConnection.close()`), for a caller about to
    /// truncate the file: whoever else holds this writer has their next call fail.
    public func close() { connection.close() }

    /// The wall clock alone. Anchors stamped with it are aged on the wall clock.
    public static func wallClock() -> StoredTime {
        StoredTime(wall: Date().timeIntervalSince1970)
    }

    // MARK: migration

    /// Creates whatever `IndexSchema.createStatements` names that the database lacks, puts
    /// in the `meta` keys the reader checks, and migrates. It runs on every open and after
    /// every restore, since a backup brings back the schema of the version that wrote it.
    private func applySchema() throws {
        try connection.execute(IndexSchema.createStatements)
        try setMetaIfAbsent(IndexSchema.MetaKey.schemaVersion, String(IndexSchema.version))
        try setMetaIfAbsent(IndexSchema.MetaKey.generation, "0")
        try setMetaIfAbsent(IndexSchema.MetaKey.reconciling, "0")
        try migrate()
        try noteAnchorsBoot()
        rootOrder = try highestRootOrder()
    }

    /// Records where this boot's anchors start, the first time a writer opens the index
    /// in a boot (`IndexSchema.MetaKey.anchorsBoot`). A later open in the same boot, by
    /// this run of the agent or another, changes nothing. A restore brings back the
    /// backup's pair, and this runs again after it: a backup taken in another boot then
    /// has all of its anchors aged on the wall clock.
    private func noteAnchorsBoot() throws {
        guard let boot = clock().boot else { return }
        guard try meta(IndexSchema.MetaKey.anchorsBoot) != boot else { return }
        try connection.transaction {
            try setMeta(IndexSchema.MetaKey.anchorsBootAfterSequence, String(try currentSequence()))
            try setMeta(IndexSchema.MetaKey.anchorsBoot, boot)
        }
    }

    /// Brings an existing database up to `IndexSchema.version` without losing it.
    ///
    /// An added table or index needs nothing here, since the create statements make
    /// whatever is missing. An added column does, because `CREATE TABLE IF NOT EXISTS`
    /// does not alter a table that is already there: it sees the name, does nothing,
    /// and leaves a version 2 database on the version 2 shape while the create
    /// statements describe version 3. So each added column is applied explicitly,
    /// guarded by `PRAGMA table_info`, and only then does `meta.schema_version` move.
    /// The index is the only copy of the identifiers we hold, so an upgrade that
    /// dropped and recreated a table would cost every item its identity, its cache and
    /// its Finder tags for the sake of two columns.
    private func migrate() throws {
        try connection.transaction {
            // Version 3: the round-robin key of the tier 0 rotation
            // (docs/design/root-set.md). `last_seen` keeps its own meaning - when the
            // reason was last refreshed, which is the viewed set's LRU key - and the two
            // move at different times.
            try addColumnIfAbsent(table: "roots", column: "last_listed", definition: "REAL NOT NULL DEFAULT 0")
            // Version 3: the guard re-checks at 5 and 30 minutes and applies the deletions
            // after the second, so it has to count them (docs/design/change-detection.md),
            // and `status` prints why a deletion is being held.
            try addColumnIfAbsent(table: "held", column: "checks", definition: "INTEGER NOT NULL DEFAULT 0")
            try addColumnIfAbsent(table: "held", column: "reason", definition: "TEXT NOT NULL DEFAULT ''")
            // Version 4: the clock that counts sleep beside the wall clock, for the guard's
            // re-checks and the anchors' age (docs/design/item-index.md). Null on a row
            // written before, which is then measured on the wall clock.
            try addColumnIfAbsent(table: "held", column: "first_missing_continuous", definition: "REAL")
            try addColumnIfAbsent(table: "held", column: "first_missing_boot", definition: "TEXT")
            try addColumnIfAbsent(table: "anchors", column: "at_continuous", definition: "REAL")
            // Version 4: the root set's two orders, in a count the writer keeps
            // (`nextRootOrder`), which the viewed cap and the tier 0 rotation sort by in place
            // of the wall-clock columns beside them (docs/design/root-set.md). A row written
            // before is ranked on its wall-clock column, so the order it had carries over.
            try addRootOrderColumnIfAbsent("seen_order", rankedBy: "last_seen")
            try addRootOrderColumnIfAbsent("listed_order", rankedBy: "last_listed")

            let stored = Int(try meta(IndexSchema.MetaKey.schemaVersion) ?? "") ?? 0
            if stored < IndexSchema.version {
                try setMeta(IndexSchema.MetaKey.schemaVersion, String(IndexSchema.version))
            }
        }
    }

    private func addColumnIfAbsent(table: String, column: String, definition: String) throws {
        if try columnExists(table: table, column: column) { return }
        // The default has to be a constant for SQLite to add a NOT NULL column in place,
        // which is why every NOT NULL column added here carries one.
        try connection.execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition)")
    }

    /// Adds one of the root set's order columns and ranks the rows already there on the
    /// wall-clock column it replaces: equal readings share a rank, and a row never listed
    /// (`last_listed` 0) stays 0, first in the rotation as it was.
    private func addRootOrderColumnIfAbsent(_ column: String, rankedBy wallColumn: String) throws {
        if try columnExists(table: "roots", column: column) { return }
        try connection.execute("ALTER TABLE roots ADD COLUMN \(column) INTEGER NOT NULL DEFAULT 0")
        try connection.execute("""
            UPDATE roots SET \(column) = (
                SELECT COUNT(DISTINCT earlier.\(wallColumn)) FROM roots AS earlier
                WHERE earlier.\(wallColumn) > 0 AND earlier.\(wallColumn) <= roots.\(wallColumn))
            WHERE \(wallColumn) > 0
            """)
    }

    private func columnExists(table: String, column: String) throws -> Bool {
        let statement = try connection.prepare("PRAGMA table_info(\(table))")
        defer { statement.reset() }
        while try statement.step() {
            if statement.string(1) == column { return true }
        }
        return false
    }

    // MARK: meta

    public func setMeta(_ key: String, _ value: String) throws {
        let statement = try connection.prepare(
            "INSERT INTO meta (key, value) VALUES (?1, ?2) "
                + "ON CONFLICT(key) DO UPDATE SET value = excluded.value")
        statement.bind(1, key)
        statement.bind(2, value)
        try statement.run()
    }

    private func setMetaIfAbsent(_ key: String, _ value: String) throws {
        let statement = try connection.prepare(
            "INSERT OR IGNORE INTO meta (key, value) VALUES (?1, ?2)")
        statement.bind(1, key)
        statement.bind(2, value)
        try statement.run()
    }

    public func meta(_ key: String) throws -> String? {
        let statement = try connection.prepare("SELECT value FROM meta WHERE key = ?1")
        statement.bind(1, key)
        defer { statement.reset() }
        guard try statement.step() else { return nil }
        return statement.string(0)
    }

    /// Set for the whole reconcile walk, so the extension's own reads stall too. It
    /// outlives a crash: an agent that starts and finds it set redoes the walk before
    /// serving anything.
    public var isReconciling: Bool {
        get { ((try? meta(IndexSchema.MetaKey.reconciling)).flatMap { $0 } ?? "0") != "0" }
    }

    public func setReconciling(_ value: Bool) throws {
        try setMeta(IndexSchema.MetaKey.reconciling, value ? "1" : "0")
    }

    /// Bumped whenever the contents have been replaced wholesale, which is what the
    /// extension's state file reports and what `doctor` reads.
    public func bumpGeneration() throws {
        let current = Int64(try meta(IndexSchema.MetaKey.generation) ?? "0") ?? 0
        try setMeta(IndexSchema.MetaKey.generation, String(current + 1))
    }

    // MARK: items

    /// Creates the root row if it is not there. Called when the domain is.
    @discardableResult
    public func ensureRoot(mode: Int64 = 0o755, uid: Int64 = 0, gid: Int64 = 0) throws -> IndexItem {
        if let existing = try item(identifier: Self.rootIdentifier) { return existing }
        let root = IndexItem(
            identifier: Self.rootIdentifier,
            path: Data(),
            parent: nil,
            type: "directory",
            uid: uid,
            gid: gid,
            mode: mode,
            contentVersion: IndexItem.contentVersion(size: 0, mtime: 0, generation: 0))
        try upsert(root)
        return root
    }

    private static let upsertStatement = """
        INSERT INTO items (
            identifier, path, parent, type, size, mtime, mtime_ns, inode, uid, gid, mode,
            generation, content_version, metadata_version, last_fetch, pin_state, kept,
            capabilities, fs_flags, link_target, hidden, xattrs, local_content)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17,
                ?18, ?19, ?20, ?21, ?22, ?23)
        ON CONFLICT(identifier) DO UPDATE SET
            path = excluded.path, parent = excluded.parent, type = excluded.type,
            size = excluded.size, mtime = excluded.mtime, mtime_ns = excluded.mtime_ns,
            inode = excluded.inode, uid = excluded.uid, gid = excluded.gid,
            mode = excluded.mode, generation = excluded.generation,
            content_version = excluded.content_version,
            metadata_version = excluded.metadata_version,
            last_fetch = excluded.last_fetch, pin_state = excluded.pin_state,
            kept = excluded.kept, capabilities = excluded.capabilities,
            fs_flags = excluded.fs_flags, link_target = excluded.link_target,
            hidden = excluded.hidden, xattrs = excluded.xattrs,
            local_content = excluded.local_content
        """

    /// Writes a finished row. Every derived field is already computed by the caller: a row
    /// is a finished item.
    public func upsert(_ item: IndexItem) throws {
        let statement = try connection.prepare(Self.upsertStatement)
        IndexWriter.bind(item, into: statement)
        try statement.run()
    }

    /// The two statements a listing's write pass binds, compiled once and held for the
    /// length of the pass.
    ///
    /// A directory of ten thousand entries writes ten thousand rows and up to ten thousand
    /// anchors, interleaved in listing order. Going back to the statement cache for each
    /// of them is a dictionary round trip, a wrapper allocation and two resets per write;
    /// gathering them into arrays first and writing each kind in a run of its own costs a
    /// copy of every row instead. Holding both statements open costs neither, and the
    /// order the writes land in is exactly the order the caller makes them in.
    public struct ListingWriter {
        fileprivate let rowStatement: SQLiteStatement
        fileprivate let anchorStatement: SQLiteStatement
        /// One reading for the whole pass, which is one transaction.
        fileprivate let now: StoredTime
        fileprivate final class Counter { var rows = 0; var anchors = 0 }
        fileprivate let counter = Counter()

        /// One finished row, bound and stepped exactly as `upsert` binds and steps it.
        public func upsert(_ item: IndexItem) throws {
            if counter.rows > 0 { rowStatement.noteExecution() }
            counter.rows += 1
            IndexWriter.bind(item, into: rowStatement)
            try rowStatement.run()
        }

        /// One anchor, appended inside the transaction the caller already holds.
        public func appendAnchor(identifier: String, kind: IndexAnchorEntry.Kind) throws {
            if counter.anchors > 0 { anchorStatement.noteExecution() }
            counter.anchors += 1
            anchorStatement.bind(1, identifier)
            anchorStatement.bind(2, kind.rawValue)
            anchorStatement.bind(3, now.wall)
            anchorStatement.bind(4, now.continuous)
            try anchorStatement.run()
        }
    }

    /// Runs `body` with both of a listing's write statements held open. The caller is
    /// already inside the listing's one transaction; nothing here opens another.
    public func writingListing<T>(_ body: (ListingWriter) throws -> T) throws -> T {
        let writer = ListingWriter(
            rowStatement: try connection.prepare(Self.upsertStatement),
            anchorStatement: try connection.prepare(Self.anchorInsert),
            now: clock())
        defer {
            writer.rowStatement.reset()
            writer.anchorStatement.reset()
        }
        return try body(writer)
    }

    private static func bind(_ item: IndexItem, into statement: SQLiteStatement) {
        statement.bind(1, item.identifier)
        statement.bind(2, item.path)
        statement.bind(3, item.parent)
        statement.bind(4, item.type)
        statement.bind(5, item.size)
        statement.bind(6, item.mtime)
        statement.bind(7, item.mtimeNanoseconds)
        statement.bind(8, item.inode)
        statement.bind(9, item.uid)
        statement.bind(10, item.gid)
        statement.bind(11, item.mode)
        statement.bind(12, item.generation)
        statement.bind(13, item.contentVersion)
        statement.bind(14, item.metadataVersion)
        statement.bind(15, item.lastFetch)
        statement.bind(16, item.pinState)
        statement.bind(17, Int64(item.kept ? 1 : 0))
        statement.bind(18, item.capabilities)
        statement.bind(19, item.fileSystemFlags)
        statement.bind(20, item.linkTarget)
        statement.bind(21, item.hidden)
        statement.bind(22, item.xattrs)
        statement.bind(23, item.localContent)
    }

    public func item(identifier: String) throws -> IndexItem? {
        let statement = try connection.prepare(
            "SELECT \(Self.columns) FROM items WHERE identifier = ?1")
        statement.bind(1, identifier)
        defer { statement.reset() }
        guard try statement.step() else { return nil }
        return IndexReader.decodeItem(statement)
    }

    public func item(path: Data) throws -> IndexItem? {
        let statement = try connection.prepare("SELECT \(Self.columns) FROM items WHERE path = ?1")
        statement.bind(1, path)
        defer { statement.reset() }
        guard try statement.step() else { return nil }
        return IndexReader.decodeItem(statement)
    }

    /// The rows a listing's entries already have, by path, on one compiled statement.
    ///
    /// Exactly `item(path:)` per path and nothing else - the same question, the same
    /// answer, and paths that have no row are simply absent - but the statement is compiled
    /// and handed out once rather than ten thousand times. It is keyed by path and not by
    /// parent on purpose: a helper rename into a directory the index has never listed
    /// leaves a row whose `path` is under this directory and whose `parent` is not this row
    /// (docs/design/change-detection.md), and `items.path` is UNIQUE, so a listing that
    /// failed to find it would mint a second identifier for a path that already has one and
    /// the insert would fail. Answered in the order asked, one element per path, so the
    /// caller needs no dictionary and no second hash of every path it already has.
    public func rows(atPaths paths: [Data]) throws -> [IndexItem?] {
        guard !paths.isEmpty else { return [] }
        var out: [IndexItem?] = []
        out.reserveCapacity(paths.count)
        let statement = try connection.prepare("SELECT \(Self.columns) FROM items WHERE path = ?1")
        defer { statement.reset() }
        var first = true
        for path in paths {
            if first { first = false } else { statement.noteExecution() }
            statement.bind(1, path)
            out.append(try statement.step() ? IndexReader.decodeItem(statement) : nil)
            statement.reset()
        }
        return out
    }

    /// Runs `body` inside one transaction. A directory listing writes a row per entry
    /// and an anchor per change, and a `data/many` with 10,000 entries is 10,000
    /// autocommits without this - each its own WAL frame and fsync, which is most of the
    /// time an enumeration of a large directory spends (measured against the testbed,
    /// 2026-09-04).
    public func batch<T>(_ body: () throws -> T) throws -> T {
        try connection.transaction(body)
    }

    /// The test seam of `SQLiteConnection.statementObserver`, which is how
    /// `theTransactionHoldsTheWritesAlone` asserts that a listing is one transaction and
    /// that the transaction holds the writes alone. Nil in the shipping agent.
    public func observeStatements(_ observer: (@Sendable (_ sql: String, _ depth: Int) -> Void)?) {
        connection.statementObserver = observer
    }

    /// The observer `observeStatements` set, for a connection that runs statements on this
    /// index beside the writer's: the backup's (`backup(databaseAt:to:observer:)`).
    public var statementObserver: (@Sendable (_ sql: String, _ depth: Int) -> Void)? {
        connection.statementObserver
    }

    /// The other half of the seam: called only when a statement is actually compiled, so a
    /// test can assert that a listing's compilations are a constant rather than a multiple
    /// of its entries. Nil in the shipping agent.
    public func observeCompilations(_ observer: (@Sendable (_ sql: String, _ depth: Int) -> Void)?) {
        connection.compileObserver = observer
    }

    public func children(ofParent identifier: String) throws -> [IndexItem] {
        let statement = try connection.prepare(
            "SELECT \(Self.columns) FROM items WHERE parent = ?1 ORDER BY path")
        statement.bind(1, identifier)
        defer { statement.reset() }
        var rows: [IndexItem] = []
        while try statement.step() { rows.append(IndexReader.decodeItem(statement)) }
        return rows
    }

    /// The three fields a listing's own bookkeeping needs from the children it already
    /// knows: which names are taken, which rows the listing did not mention, and whether
    /// the user was ever shown them (docs/design/names-and-attributes.md,
    /// docs/design/change-detection.md).
    public struct ChildKey: Equatable, Sendable {
        public var identifier: String
        public var path: Data
        public var hidden: Int64

        public init(identifier: String, path: Data, hidden: Int64) {
            self.identifier = identifier
            self.path = path
            self.hidden = hidden
        }
    }

    /// `children(ofParent:)` without the twenty other columns. A listing asks for the
    /// incumbents twice - once for the name rules, once for the deletion pass - and a whole
    /// `IndexItem` per row would be two blob copies and a `LocalAttributes` worth of
    /// decoding per row per listing that nothing reads.
    public func childKeys(ofParent identifier: String) throws -> [ChildKey] {
        let statement = try connection.prepare(
            "SELECT identifier, path, hidden FROM items WHERE parent = ?1 ORDER BY path")
        statement.bind(1, identifier)
        defer { statement.reset() }
        var rows: [ChildKey] = []
        while try statement.step() {
            rows.append(
                ChildKey(
                    identifier: statement.string(0) ?? "",
                    path: statement.data(1) ?? Data(),
                    hidden: statement.int(2)))
        }
        return rows
    }

    public func allItems() throws -> [IndexItem] {
        let statement = try connection.prepare("SELECT \(Self.columns) FROM items ORDER BY path")
        defer { statement.reset() }
        var rows: [IndexItem] = []
        while try statement.step() { rows.append(IndexReader.decodeItem(statement)) }
        return rows
    }

    /// Every path carrying an explicit pin marker. `pin_state` in the index is the sole
    /// authority (docs/design/pinning.md); `pins.json` beside it is a write-only copy for
    /// recovery and is never read while the index is healthy. With `inForceOnly`, the
    /// markers whose row waits for its path are left out
    /// (`IndexSchema.pinMarkerInForceQuery`).
    public func pinMarkerRows(inForceOnly: Bool = false) throws -> [(path: Data, marker: Int64)] {
        let statement = try connection.prepare(
            inForceOnly ? IndexSchema.pinMarkerInForceQuery : IndexSchema.pinMarkerQuery)
        defer { statement.reset() }
        var rows: [(path: Data, marker: Int64)] = []
        while try statement.step() {
            guard let path = statement.data(0) else { continue }
            rows.append((path, statement.int(1)))
        }
        return rows
    }

    /// Every row strictly under `path`, which is what a pin change rewrites: the affected
    /// row **and every known descendant row**, because `contentPolicy` is inherited by the
    /// system but `userInfo.kept`, the badge and the capabilities are per item and cached
    /// until that item's own metadata version moves (docs/design/pinning.md).
    ///
    /// A byte range rather than a `LIKE`: paths are blobs (a server name need not be valid
    /// UTF-8) and SQLite compares blobs with `memcmp`, so everything under "a/b" is
    /// exactly `path >= "a/b/"` and `path < "a/b0"` - `0x30` being `0x2F + 1`. The empty
    /// path is the location root and contains every row but itself.
    public func items(under path: Data) throws -> [IndexItem] {
        let statement: SQLiteStatement
        if path.isEmpty {
            statement = try connection.prepare(
                "SELECT \(Self.columns) FROM items WHERE length(path) > 0 ORDER BY path")
        } else {
            let lower = path + Data([0x2F])
            var upper = path
            upper.append(0x30)
            statement = try connection.prepare(
                "SELECT \(Self.columns) FROM items WHERE path >= ?1 AND path < ?2 ORDER BY path")
            statement.bind(1, lower)
            statement.bind(2, upper)
        }
        defer { statement.reset() }
        var rows: [IndexItem] = []
        while try statement.step() { rows.append(IndexReader.decodeItem(statement)) }
        return rows
    }

    /// Deleted rows are deleted: no tombstones. The row goes in the same transaction that
    /// writes the deletion anchor, and its pin marker and xattrs go with it, and so do
    /// the `roots` rows, the `unreadable` entry and the listing error at its path: a
    /// root-set reason names a directory to watch, an entry a directory to list, an
    /// error a directory that could not be listed, and there is no longer one there. A
    /// marker that goes is noted for `takeDeletedMarkers`.
    public func delete(identifier: String) throws {
        try connection.transaction {
            let select = try connection.prepare(
                "SELECT path, pin_state FROM items WHERE identifier = ?1")
            select.bind(1, identifier)
            var gone: (path: Data, marker: Int64)?
            if try select.step() { gone = (select.data(0) ?? Data(), select.int(1)) }
            select.reset()

            let statement = try connection.prepare("DELETE FROM items WHERE identifier = ?1")
            statement.bind(1, identifier)
            try statement.run()
            if let gone {
                for table in ["roots", "unreadable", "listing_errors"] {
                    let statement = try connection.prepare("DELETE FROM \(table) WHERE path = ?1")
                    statement.bind(1, gone.path)
                    try statement.run()
                }
                if gone.marker != 0 { deletedMarkers.append(gone.path) }
            }
            try appendAnchorLocked(identifier: identifier, kind: .deleted)
        }
    }

    /// The paths whose pin marker went with a deleted row since the last call, oldest
    /// first, and empties the list. The agent rewrites `pins.json` when it is not empty:
    /// the sidecar is the copy a restored index takes its markers back from, and a marker
    /// left in it would come back on whatever is later created at the same path.
    ///
    /// A delete inside a transaction that later rolls back is still listed, so the list
    /// says which markers may have gone and the index says which have.
    public func takeDeletedMarkers() -> [Data] {
        defer { deletedMarkers.removeAll() }
        return deletedMarkers
    }

    /// What a `set` that moves the location to another server or account keeps of the
    /// index (docs/design/item-index.md#a-server-move). Every item row goes, with what
    /// hangs off a row: `roots`, `held`, `unreadable`, xattrs and the anchors, and with
    /// the sweep's server-clock stamp and the tier. The location root stays, without its
    /// xattrs. So does every row that carries a pin marker, at its path, with its
    /// identifier and its marker and nothing else of the old server's, as a row that waits
    /// for its path (`IndexSchema.hiddenAwaitingPath`). Its versions are emptied, so the
    /// listing that finds the path on the new server rewrites it and gives it an anchor.
    /// The anchors go as `expireAnchors` takes them, and the generation moves, as for any
    /// wholesale change. Returns how many markers wait.
    @discardableResult
    public func forgetServer() throws -> Int {
        try connection.transaction {
            let root = Self.rootIdentifier
            let serverKeys = [
                IndexSchema.MetaKey.sweepServerTime,
                IndexSchema.MetaKey.sweepServerTimeTakenWall,
                IndexSchema.MetaKey.sweepServerTimeTakenContinuous,
                IndexSchema.MetaKey.sweepServerTimeTakenBoot,
                IndexSchema.MetaKey.lastFullSweep,
                IndexSchema.MetaKey.watchTier,
            ].map { "'\($0)'" }.joined(separator: ", ")
            try connection.execute("""
                DELETE FROM items WHERE pin_state = 0 AND identifier != '\(root)';
                UPDATE items SET hidden = \(IndexSchema.hiddenAwaitingPath), xattrs = NULL,
                    local_content = NULL, last_fetch = NULL, mtime_ns = NULL, inode = NULL,
                    link_target = NULL, generation = 0, content_version = '',
                    metadata_version = ''
                    WHERE identifier != '\(root)';
                UPDATE items SET xattrs = NULL, local_content = NULL, last_fetch = NULL,
                    mtime_ns = NULL, inode = NULL
                    WHERE identifier = '\(root)';
                DELETE FROM roots;
                DELETE FROM held;
                DELETE FROM unreadable;
                DELETE FROM anchors;
                DELETE FROM meta WHERE key IN (\(serverKeys));
                """)
            // One fresh row keeps MIN(seq) above any anchor the system holds, as in
            // `expireAnchors`.
            try appendAnchorLocked(identifier: root, kind: .modified)
            try bumpGeneration()
            let count = try connection.prepare("SELECT COUNT(*) FROM items WHERE identifier != ?1")
            count.bind(1, root)
            defer { count.reset() }
            _ = try count.step()
            return Int(count.int(0))
        }
    }

    /// Deletes the rows that wait for their path (`IndexSchema.hiddenAwaitingPath`) under
    /// `path`, and the one at it with `includingPath`, and returns their paths. A marker
    /// change that clears such a row's marker takes the row, which holds nothing else,
    /// and so does a create or a rename onto its path. No deletion anchor and no
    /// `takeDeletedMarkers` entry: the system was never told of the row, and the caller
    /// rewrites `pins.json`.
    @discardableResult
    public func dropAwaitingRows(at path: Data, includingPath: Bool) throws -> [Data] {
        try connection.transaction {
            var gone = try items(under: path)
                .filter { $0.hidden == IndexSchema.hiddenAwaitingPath }.map(\.path)
            if includingPath, let own = try item(path: path),
                own.hidden == IndexSchema.hiddenAwaitingPath
            {
                gone.insert(own.path, at: 0)
            }
            for path in gone {
                let statement = try connection.prepare("DELETE FROM items WHERE path = ?1")
                statement.bind(1, path)
                try statement.run()
            }
            return gone
        }
    }

    /// Moving a directory rewrites `path` on every descendant row, and on the matching rows
    /// of `roots`, `held`, `unreadable` and `listing_errors`, in one transaction. `parent`
    /// is kept alongside `path` so the rewrite walks by identifier rather than by string
    /// prefix.
    public func rewritePaths(from oldPath: Data, to newPath: Data) throws {
        try connection.transaction {
            let prefix = oldPath.isEmpty ? Data() : oldPath + Data([0x2F])
            let replacement = newPath.isEmpty ? Data() : newPath + Data([0x2F])

            var rewritten: [(String, Data)] = []
            let select = try connection.prepare("SELECT identifier, path FROM items")
            while try select.step() {
                let identifier = select.string(0) ?? ""
                guard let path = select.data(1) else { continue }
                if path == oldPath {
                    rewritten.append((identifier, newPath))
                } else if path.starts(with: prefix) {
                    rewritten.append((identifier, replacement + path.dropFirst(prefix.count)))
                }
            }
            select.reset()

            let update = try connection.prepare("UPDATE items SET path = ?2 WHERE identifier = ?1")
            for (identifier, path) in rewritten {
                update.bind(1, identifier)
                update.bind(2, path)
                try update.run()
                try appendAnchorLocked(identifier: identifier, kind: .modified)
            }

            for table in ["roots", "held", "unreadable", "listing_errors"] {
                let rows = try connection.prepare("SELECT rowid, path FROM \(table)")
                var moves: [(Int64, Data)] = []
                while try rows.step() {
                    guard let path = rows.data(1) else { continue }
                    if path == oldPath {
                        moves.append((rows.int(0), newPath))
                    } else if path.starts(with: prefix) {
                        moves.append((rows.int(0), replacement + path.dropFirst(prefix.count)))
                    }
                }
                rows.reset()
                // An `unreadable` entry or a listing error already at the new path names
                // a directory the move has replaced, so it gives way rather than failing
                // the move.
                let verb = ["unreadable", "listing_errors"].contains(table)
                    ? "UPDATE OR REPLACE" : "UPDATE"
                let move = try connection.prepare("\(verb) \(table) SET path = ?2 WHERE rowid = ?1")
                for (rowid, path) in moves {
                    move.bind(1, rowid)
                    move.bind(2, path)
                    try move.run()
                }
            }

            // `held` also carries the directory the deletion was inferred from, and the
            // guard's 5- and 30-minute re-checks are driven by re-listing that directory
            // (docs/design/change-detection.md). Left behind by a rename, every hold under
            // the renamed directory would be re-checked for ever against a name that no
            // longer exists and would never resolve.
            let dirs = try connection.prepare("SELECT rowid, dir FROM held")
            var dirMoves: [(Int64, Data)] = []
            while try dirs.step() {
                guard let dir = dirs.data(1) else { continue }
                if dir == oldPath {
                    dirMoves.append((dirs.int(0), newPath))
                } else if dir.starts(with: prefix) {
                    dirMoves.append((dirs.int(0), replacement + dir.dropFirst(prefix.count)))
                }
            }
            dirs.reset()
            let moveDir = try connection.prepare("UPDATE held SET dir = ?2 WHERE rowid = ?1")
            for (rowid, dir) in dirMoves {
                moveDir.bind(1, rowid)
                moveDir.bind(2, dir)
                try moveDir.run()
            }
        }
    }

    // MARK: anchors

    /// Appends one change-stream entry and returns its sequence number.
    ///
    /// The transaction is taken only when there is not one already. Inside a listing's
    /// `batch`, a `SAVEPOINT` per anchor would be two `sqlite3_exec` calls around one
    /// `INSERT` that is atomic by itself - 4,000 of them in a 2,000-entry listing - and
    /// would buy nothing: a savepoint's only effect is to let an error inside it be caught
    /// and undone on its own, nothing catches one here, and a throw fails the whole batch
    /// either way.
    @discardableResult
    public func appendAnchor(identifier: String, kind: IndexAnchorEntry.Kind) throws -> Int64 {
        if connection.isInTransaction {
            return try appendAnchorLocked(identifier: identifier, kind: kind)
        }
        return try connection.transaction {
            try appendAnchorLocked(identifier: identifier, kind: kind)
        }
    }

    @discardableResult
    private func appendAnchorLocked(identifier: String, kind: IndexAnchorEntry.Kind) throws -> Int64 {
        let now = clock()
        let statement = try connection.prepare(Self.anchorInsert)
        statement.bind(1, identifier)
        statement.bind(2, kind.rawValue)
        statement.bind(3, now.wall)
        statement.bind(4, now.continuous)
        try statement.run()
        return connection.lastInsertRowID
    }

    private static let anchorInsert =
        "INSERT INTO anchors (changed_identifier, change_kind, at, at_continuous) VALUES (?1, ?2, ?3, ?4)"

    /// The same working-set change stream the extension's reader serves, answered from the
    /// writer's connection. This is the XPC fallback: an extension whose own reader is not
    /// usable asks the agent rather than answering `.serverUnreachable`, and both sides run
    /// `IndexChangeStream` so they cannot drift.
    public func changes(since anchor: Int64, limit: Int = 500) throws -> IndexChangeStream.Page {
        if isReconciling { throw IndexError.reconciling }
        return try IndexChangeStream.changes(connection, since: anchor, limit: limit)
    }

    public func currentSequence() throws -> Int64 {
        let statement = try connection.prepare("SELECT COALESCE(MAX(seq), 0) FROM anchors")
        defer { statement.reset() }
        guard try statement.step() else { return 0 }
        return statement.int(0)
    }

    /// The row cap `pruneAnchors` keeps beyond the newest re-anchor.
    public static let anchorRowCap: Int64 = 1_000_000

    /// Pruned to the newest 30 days and to the newest 1,000,000 rows beyond the newest
    /// re-anchor's, both limits applying. Returns how many rows went.
    ///
    /// The row cap is deliberately generous: a pin change writes an anchor per known
    /// descendant. The newest re-anchor (`anchorEveryRow`) is kept on top of it, because it
    /// writes one anchor per row: on a location with more rows than the cap it would
    /// otherwise prune away the fresh anchor it was written after, the system holding that
    /// anchor would be expired again, and the agent would re-anchor again. With the
    /// allowance, that fresh anchor is pruned by count only when more than `maximumRows`
    /// anchors other than the re-anchor's follow it, as it would be with no re-anchor.
    ///
    /// An anchor written in this boot is aged on the clock that counts sleep, which no
    /// step of the wall clock moves; one written in an earlier boot, or with no reading of
    /// that clock, on the wall clock (docs/design/item-index.md).
    ///
    /// The newest anchor stays whatever its age. It is what keeps the oldest sequence
    /// number above every anchor pruned before it: in a table that age had emptied, any
    /// anchor the system holds would be answered with an empty change set rather than
    /// `.syncAnchorExpired` (`IndexChangeStream`), and the system would take itself to be
    /// up to date with every change it had not read.
    @discardableResult
    public func pruneAnchors(
        maximumRows: Int64 = anchorRowCap, maximumAge: TimeInterval = 30 * 86400
    ) throws -> Int {
        let now = clock()
        return try connection.transaction {
            let newest = try currentSequence()
            var pruned = 0
            var after: Int64?
            if let boot = now.boot, now.continuous != nil,
                try meta(IndexSchema.MetaKey.anchorsBoot) == boot
            {
                after = try meta(IndexSchema.MetaKey.anchorsBootAfterSequence).flatMap { Int64($0) }
            }
            if let after, let continuous = now.continuous {
                let thisBoot = try connection.prepare("""
                    DELETE FROM anchors
                    WHERE seq > ?1 AND seq < ?3 AND at_continuous IS NOT NULL
                        AND at_continuous < ?2
                    """)
                thisBoot.bind(1, after)
                thisBoot.bind(2, continuous - maximumAge)
                thisBoot.bind(3, newest)
                try thisBoot.run()
                pruned += connection.lastChangeCount
                let earlier = try connection.prepare("""
                    DELETE FROM anchors
                    WHERE (seq <= ?1 OR at_continuous IS NULL) AND seq < ?3 AND at < ?2
                    """)
                earlier.bind(1, after)
                earlier.bind(2, now.wall - maximumAge)
                earlier.bind(3, newest)
                try earlier.run()
                pruned += connection.lastChangeCount
            } else {
                let byAge = try connection.prepare(
                    "DELETE FROM anchors WHERE seq < ?2 AND at < ?1")
                byAge.bind(1, now.wall - maximumAge)
                byAge.bind(2, newest)
                try byAge.run()
                pruned += connection.lastChangeCount
            }

            let reanchored =
                try meta(IndexSchema.MetaKey.reanchoredRows).flatMap { Int64($0) } ?? 0
            let byCount = try connection.prepare("""
                DELETE FROM anchors WHERE seq <= (
                    SELECT COALESCE(MAX(seq), 0) - ?1 FROM anchors)
                """)
            byCount.bind(1, maximumRows + max(0, reanchored))
            try byCount.run()
            pruned += connection.lastChangeCount
            return pruned
        }
    }

    /// Expires every anchor the system might still hold, which is what a rebuild does and
    /// what `sshdrive debug anchor expire` simulates. The re-anchor goes with the rest, and
    /// so does the allowance `pruneAnchors` keeps for it.
    public func expireAnchors() throws {
        try connection.transaction {
            try connection.execute("DELETE FROM anchors")
            try setMeta(IndexSchema.MetaKey.reanchoredRows, "0")
            // One fresh row keeps MIN(seq) above any anchor the system holds, so the
            // reader answers syncAnchorExpired rather than an empty change set.
            try appendAnchorLocked(identifier: Self.rootIdentifier, kind: .modified)
        }
    }

    /// Appends a `.modified` anchor for every row whose `hidden` is one of `shownHidden`,
    /// in path order so that a directory comes before what is in it, keeps their number in
    /// `meta.reanchored_rows` for `pruneAnchors`, and answers it. A hidden name is left
    /// out: the system never holds it, and an anchor would show it to the system.
    ///
    /// This is the agent's answer to an expired anchor, after the full sweep
    /// (docs/design/item-index.md, "Pruning and expiry"). A change the index already held
    /// when its anchor was pruned is no difference a listing can find, so it reaches the
    /// system only through an anchor written after the fresh one.
    @discardableResult
    public func anchorEveryRow(shownHidden: [Int64]) throws -> Int {
        guard !shownHidden.isEmpty else { return 0 }
        let now = clock()
        let values = (0..<shownHidden.count).map { "?\($0 + 4)" }.joined(separator: ", ")
        return try connection.transaction {
            let statement = try connection.prepare("""
                INSERT INTO anchors (changed_identifier, change_kind, at, at_continuous)
                SELECT identifier, ?1, ?2, ?3 FROM items
                WHERE hidden IN (\(values)) ORDER BY path
                """)
            statement.bind(1, IndexAnchorEntry.Kind.modified.rawValue)
            statement.bind(2, now.wall)
            statement.bind(3, now.continuous)
            for (offset, value) in shownHidden.enumerated() {
                statement.bind(Int32(offset + 4), value)
            }
            try statement.run()
            let written = connection.lastChangeCount
            try setMeta(IndexSchema.MetaKey.reanchoredRows, String(written))
            return written
        }
    }

    public func anchors(limit: Int = 100) throws -> [IndexAnchorEntry] {
        let statement = try connection.prepare(
            "SELECT seq, changed_identifier, change_kind FROM anchors ORDER BY seq DESC LIMIT ?1")
        statement.bind(1, Int64(limit))
        defer { statement.reset() }
        var out: [IndexAnchorEntry] = []
        while try statement.step() {
            out.append(
                IndexAnchorEntry(
                    sequence: statement.int(0),
                    identifier: statement.string(1) ?? "",
                    kind: IndexAnchorEntry.Kind(rawValue: statement.string(2) ?? "modified") ?? .modified))
        }
        return out
    }

    /// The change stream from `sequence` forward, in order. The reader has its own version
    /// of this (`changes(since:)`, which also raises `.syncAnchorExpired`); the agent needs
    /// the plain query when it builds the working set itself, so this one reports what is
    /// there and leaves expiry to the reader, which is the side the system presents anchors
    /// to.
    public func anchorsSince(_ sequence: Int64, limit: Int) throws -> [IndexAnchorEntry] {
        let statement = try connection.prepare(
            "SELECT seq, changed_identifier, change_kind FROM anchors "
                + "WHERE seq > ?1 ORDER BY seq LIMIT ?2")
        statement.bind(1, sequence)
        statement.bind(2, Int64(limit))
        defer { statement.reset() }
        var out: [IndexAnchorEntry] = []
        while try statement.step() {
            out.append(
                IndexAnchorEntry(
                    sequence: statement.int(0),
                    identifier: statement.string(1) ?? "",
                    kind: IndexAnchorEntry.Kind(rawValue: statement.string(2) ?? "modified") ?? .modified))
        }
        return out
    }

    // MARK: roots

    /// The change-detection root set (docs/design/root-set.md). One directory may carry
    /// several reasons and leaves the set only when the last one goes. Adding a reason that is
    /// already there refreshes it, which moves it to the newest end of the viewed set's order.
    public func addRoot(path: Data, reason: String) throws {
        let statement = try connection.prepare("""
            INSERT INTO roots (path, reason, last_seen, seen_order) VALUES (?1, ?2, ?3, ?4)
            ON CONFLICT(path, reason) DO UPDATE
                SET last_seen = excluded.last_seen, seen_order = excluded.seen_order
            """)
        statement.bind(1, path)
        statement.bind(2, reason)
        statement.bind(3, clock().wall)
        statement.bind(4, nextRootOrder())
        try statement.run()
    }

    /// The next value of the count the root set is ordered by. Every refresh of a reason
    /// takes one (`addRoot`), and so does every tier 0 cycle, for everything it lists
    /// (`markRootListed`). A count and not a clock, because the order has to hold across
    /// a step of the wall clock, which would reorder it, and across a reboot, where the
    /// clock that counts sleep starts again.
    public func nextRootOrder() -> Int64 {
        rootOrder += 1
        return rootOrder
    }

    /// The highest order any row holds, which `nextRootOrder` counts on from.
    private func highestRootOrder() throws -> Int64 {
        let statement = try connection.prepare(
            "SELECT COALESCE(MAX(MAX(seen_order, listed_order)), 0) FROM roots")
        defer { statement.reset() }
        guard try statement.step() else { return 0 }
        return statement.int(0)
    }

    public func removeRoot(path: Data, reason: String) throws {
        let statement = try connection.prepare(
            "DELETE FROM roots WHERE path = ?1 AND reason = ?2")
        statement.bind(1, path)
        statement.bind(2, reason)
        try statement.run()
    }

    /// Drops a directory from the root set whatever its reasons, which is what a path that
    /// stopped being a directory needs: every root-set reason is refreshed from live
    /// evidence and there is nothing left to refresh them from. `delete` does the same for
    /// a row that goes.
    public func removeRoot(path: Data) throws {
        let statement = try connection.prepare("DELETE FROM roots WHERE path = ?1")
        statement.bind(1, path)
        try statement.run()
    }

    /// One row of `roots`: one directory under one reason (docs/design/root-set.md).
    public struct RootRow: Equatable, Sendable {
        public var path: Data
        public var reason: String
        /// Where the reason was last refreshed in the writer's count (`nextRootOrder`).
        /// The `viewed` set's LRU key, which is what the 256-entry cap evicts by.
        public var seenOrder: Int64
        /// Where tier 0 last `readdir`'d this directory in the same count. The round-robin
        /// key: a cycle takes the 64 least recently listed `materialized`-only roots, so
        /// the cost per cycle is bounded whatever the set's size.
        public var listedOrder: Int64
        /// The wall clock at those two moments, for `debug roots` to show. Nothing orders
        /// by them: a step of the wall clock would reorder the set.
        public var lastSeen: Double
        public var lastListed: Double

        public init(
            path: Data, reason: String, seenOrder: Int64 = 0, listedOrder: Int64 = 0,
            lastSeen: Double = 0, lastListed: Double = 0
        ) {
            self.path = path
            self.reason = reason
            self.seenOrder = seenOrder
            self.listedOrder = listedOrder
            self.lastSeen = lastSeen
            self.lastListed = lastListed
        }

        /// One row of a `SELECT` of `columns`, in that order.
        init(_ statement: SQLiteStatement) {
            self.init(
                path: statement.data(0) ?? Data(), reason: statement.string(1) ?? "",
                seenOrder: statement.int(2), listedOrder: statement.int(3),
                lastSeen: statement.double(4), lastListed: statement.double(5))
        }

        /// The columns `init(_:)` reads.
        static let columns = "path, reason, seen_order, listed_order, last_seen, last_listed"
    }

    /// The whole root set, least recently listed first, which is the order tier 0's
    /// rotation consumes it in (docs/design/root-set.md).
    public func rootRows() throws -> [RootRow] {
        try rootRows(orderedBy: "listed_order")
    }

    /// The whole root set, least recently seen first: the order the viewed cap evicts in.
    public func roots() throws -> [RootRow] {
        try rootRows(orderedBy: "seen_order")
    }

    private func rootRows(orderedBy column: String) throws -> [RootRow] {
        let statement = try connection.prepare(
            "SELECT \(RootRow.columns) FROM roots ORDER BY \(column), path")
        defer { statement.reset() }
        var out: [RootRow] = []
        while try statement.step() { out.append(RootRow(statement)) }
        return out
    }

    /// Records that tier 0 has just listed this directory: `order` is the cycle's place in
    /// the writer's count, taken once for everything the cycle lists (`nextRootOrder`),
    /// and `at` the wall clock, for `debug roots` to show. It moves every reason row for
    /// the path, because the listing is of the directory and not of one reason for
    /// watching it, and it deliberately leaves `seen_order` alone: a `materialized` root
    /// that the rotation lists is not thereby a directory the user has looked at, and
    /// moving the LRU key would keep it in the capped `viewed` set for ever.
    public func markRootListed(path: Data, order: Int64, at: Double) throws {
        let statement = try connection.prepare(
            "UPDATE roots SET listed_order = ?2, last_listed = ?3 WHERE path = ?1")
        statement.bind(1, path)
        statement.bind(2, order)
        statement.bind(3, at)
        try statement.run()
    }

    /// How many rows carry this reason. `status` reports the rotation period from the
    /// `materialized` count, which is `ceil(M / 64)` cycles (docs/design/root-set.md).
    public func rootCount(reason: String) throws -> Int {
        let statement = try connection.prepare("SELECT COUNT(*) FROM roots WHERE reason = ?1")
        statement.bind(1, reason)
        defer { statement.reset() }
        guard try statement.step() else { return 0 }
        return Int(statement.int(0))
    }

    // MARK: held

    /// One held deletion: an item a listing said was gone, which the mass-deletion guard is
    /// not reporting yet (docs/design/change-detection.md).
    public struct HeldRow: Equatable, Sendable {
        public var path: Data
        /// The directory whose listing the item went missing from. The re-check re-lists
        /// this, once, for every item held under it.
        public var dir: Data
        /// When the item was first seen missing, which both re-checks count from.
        public var firstMissing: StoredTime
        /// The next re-check as booked: `firstMissing.wall` plus the delay to it, so
        /// `recheckDelay` is the delay whatever the wall clock has done since. What is
        /// due, and what `status` prints, is `recheckTime(placedAt:)`.
        public var recheckAt: Double
        /// How many re-checks have run. The deletions are applied after the second, at 5
        /// and then 30 minutes (docs/design/change-detection.md).
        public var checks: Int64
        /// Why it is held, for `sshdrive status`.
        public var reason: String

        public init(
            path: Data, dir: Data, firstMissing: StoredTime, recheckAt: Double,
            checks: Int64 = 0, reason: String = ""
        ) {
            self.path = path
            self.dir = dir
            self.firstMissing = firstMissing
            self.recheckAt = recheckAt
            self.checks = checks
            self.reason = reason
        }

        /// Seconds from the first absence to the next re-check.
        public var recheckDelay: Double { recheckAt - firstMissing.wall }

        /// `firstMissing` as a time of day on the wall clock as `now` reads it.
        public func firstMissing(placedAt now: StoredTime) -> Double {
            now.wallClockTime(of: firstMissing)
        }

        /// The next re-check as a time of day on the wall clock as `now` reads it: due
        /// once `now.wall` has reached it.
        public func recheckTime(placedAt now: StoredTime) -> Double {
            firstMissing(placedAt: now) + recheckDelay
        }
    }

    /// Holds one inferred deletion, with its next re-check `recheckDelay` seconds after it
    /// was first seen missing. An existing row keeps its `firstMissing` and its `checks`:
    /// the guard applies the deletions after the second re-check counted from when the
    /// item was *first* seen missing, so a re-list that finds it missing again must not
    /// restart that clock - it would hold the deletion for ever, one 5-minute re-check at
    /// a time.
    public func hold(
        path: Data, dir: Data, firstMissing: StoredTime, recheckDelay: Double, reason: String
    ) throws {
        let statement = try connection.prepare("""
            INSERT INTO held (
                path, dir, first_missing, first_missing_continuous, first_missing_boot,
                recheck_at, checks, reason)
            VALUES (?1, ?2, ?3, ?4, ?5, ?3 + ?6, 0, ?7)
            ON CONFLICT(path) DO UPDATE SET
                dir = excluded.dir, recheck_at = held.first_missing + ?6,
                reason = excluded.reason
            """)
        statement.bind(1, path)
        statement.bind(2, dir)
        statement.bind(3, firstMissing.wall)
        statement.bind(4, firstMissing.continuous)
        statement.bind(5, firstMissing.boot)
        statement.bind(6, recheckDelay)
        statement.bind(7, reason)
        try statement.run()
    }

    public func heldRows() throws -> [HeldRow] {
        let statement = try connection.prepare(
            "SELECT \(Self.heldColumns) FROM held ORDER BY path")
        defer { statement.reset() }
        var out: [HeldRow] = []
        while try statement.step() { out.append(Self.decodeHeld(statement)) }
        return out
    }

    /// Everything held under one directory, which is the unit the re-check works in: one
    /// `readdir` answers for every item that went missing from it.
    public func heldRows(dir: Data) throws -> [HeldRow] {
        let statement = try connection.prepare(
            "SELECT \(Self.heldColumns) FROM held WHERE dir = ?1 ORDER BY path")
        statement.bind(1, dir)
        defer { statement.reset() }
        var out: [HeldRow] = []
        while try statement.step() { out.append(Self.decodeHeld(statement)) }
        return out
    }

    public func heldRow(path: Data) throws -> HeldRow? {
        let statement = try connection.prepare(
            "SELECT \(Self.heldColumns) FROM held WHERE path = ?1")
        statement.bind(1, path)
        defer { statement.reset() }
        guard try statement.step() else { return nil }
        return Self.decodeHeld(statement)
    }

    /// Internal rather than private: the read-only `IndexReader` decodes the same rows for
    /// the agent's own `status` path (docs/design/cli.md), and two copies of a column order
    /// are one drift away from a wrong report.
    static func decodeHeld(_ statement: SQLiteStatement) -> HeldRow {
        HeldRow(
            path: statement.data(0) ?? Data(),
            dir: statement.data(1) ?? Data(),
            firstMissing: StoredTime(
                wall: statement.double(2),
                continuous: statement.doubleOrNil(6),
                boot: statement.string(7)),
            recheckAt: statement.double(3),
            checks: statement.int(4),
            reason: statement.string(5) ?? "")
    }

    /// The item came back, so nothing was ever reported (docs/design/change-detection.md).
    public func releaseHold(path: Data) throws {
        let statement = try connection.prepare("DELETE FROM held WHERE path = ?1")
        statement.bind(1, path)
        try statement.run()
    }

    /// Releases the holds on a path and on everything beneath it, for when the directory
    /// itself comes back or is deleted outright.
    ///
    /// Containment is decided on bytes, never on a decoded `String`: server names need not
    /// be UTF-8 (docs/design/names-and-attributes.md), and a lossy decode would make two
    /// different remote paths compare equal.
    public func releaseHolds(under path: Data) throws {
        try connection.transaction {
            var doomed: [Data] = []
            let select = try connection.prepare("SELECT path FROM held")
            while try select.step() {
                guard let candidate = select.data(0) else { continue }
                if Self.isPath(candidate, under: path) { doomed.append(candidate) }
            }
            select.reset()

            let delete = try connection.prepare("DELETE FROM held WHERE path = ?1")
            for candidate in doomed {
                delete.bind(1, candidate)
                try delete.run()
            }
        }
    }

    /// True when `root` is `candidate` itself or one of its ancestors. The separator is
    /// required, so "photos2" is not under "photos"; the empty root contains everything,
    /// which is the location root's own path.
    static func isPath(_ candidate: Data, under root: Data) -> Bool {
        if root.isEmpty { return true }
        if candidate == root { return true }
        return candidate.starts(with: root + Data([0x2F]))
    }

    /// One re-check has run and the item is still missing: count it and book the next,
    /// `recheckDelay` seconds after the first absence (docs/design/change-detection.md).
    /// After the second the caller applies the deletions.
    public func noteHoldChecked(path: Data, recheckDelay: Double) throws {
        let statement = try connection.prepare(
            "UPDATE held SET checks = checks + 1, recheck_at = first_missing + ?2 WHERE path = ?1")
        statement.bind(1, path)
        statement.bind(2, recheckDelay)
        try statement.run()
    }

    public func heldCount() throws -> Int {
        let statement = try connection.prepare("SELECT COUNT(*) FROM held")
        defer { statement.reset() }
        guard try statement.step() else { return 0 }
        return Int(statement.int(0))
    }

    // MARK: unreadable

    /// One directory a sweep could not read or search, so `find` left out everything below
    /// it (docs/design/change-detection.md). It stays until a sweep no longer names it and
    /// the agent has listed what is below it, across agent restarts.
    public struct UnreadableRow: Equatable, Sendable {
        public var path: Data
        /// When a sweep first named it.
        public var firstSeen: StoredTime

        public init(path: Data, firstSeen: StoredTime) {
            self.path = path
            self.firstSeen = firstSeen
        }
    }

    /// Records a directory a sweep named. One already recorded keeps the time it was first
    /// named.
    public func noteUnreadable(path: Data, at time: StoredTime) throws {
        let statement = try connection.prepare("""
            INSERT INTO unreadable (path, first_seen, first_seen_continuous, first_seen_boot)
            VALUES (?1, ?2, ?3, ?4)
            ON CONFLICT(path) DO NOTHING
            """)
        statement.bind(1, path)
        statement.bind(2, time.wall)
        statement.bind(3, time.continuous)
        statement.bind(4, time.boot)
        try statement.run()
    }

    public func unreadableRows() throws -> [UnreadableRow] {
        let statement = try connection.prepare(Self.unreadableQuery)
        defer { statement.reset() }
        var out: [UnreadableRow] = []
        while try statement.step() { out.append(Self.decodeUnreadable(statement)) }
        return out
    }

    public func forgetUnreadable(path: Data) throws {
        let statement = try connection.prepare("DELETE FROM unreadable WHERE path = ?1")
        statement.bind(1, path)
        try statement.run()
    }

    // MARK: listing_errors

    /// A directory whose last listing failed for a reason of its own rather than the
    /// connection's (docs/design/change-detection.md). It stays, across agent restarts,
    /// until a listing of it succeeds, its row goes, or the root set no longer watches it.
    public struct ListingErrorRow: Equatable, Sendable {
        public var path: Data
        /// What the last failed listing met.
        public var error: String
        /// When a listing of it first failed.
        public var firstFailed: StoredTime

        public init(path: Data, error: String, firstFailed: StoredTime) {
            self.path = path
            self.error = error
            self.firstFailed = firstFailed
        }
    }

    /// Records a failed listing. A directory already recorded keeps the time its listing
    /// first failed and takes the newest error.
    public func noteListingError(path: Data, error: String, at time: StoredTime) throws {
        let statement = try connection.prepare("""
            INSERT INTO listing_errors (
                path, error, first_failed, first_failed_continuous, first_failed_boot)
            VALUES (?1, ?2, ?3, ?4, ?5)
            ON CONFLICT(path) DO UPDATE SET error = excluded.error
            """)
        statement.bind(1, path)
        statement.bind(2, error)
        statement.bind(3, time.wall)
        statement.bind(4, time.continuous)
        statement.bind(5, time.boot)
        try statement.run()
    }

    /// Every listing error, in path order.
    public func listingErrorRows() throws -> [ListingErrorRow] {
        let statement = try connection.prepare(Self.listingErrorQuery)
        defer { statement.reset() }
        var out: [ListingErrorRow] = []
        while try statement.step() { out.append(Self.decodeListingError(statement)) }
        return out
    }

    public func forgetListingError(path: Data) throws {
        let statement = try connection.prepare("DELETE FROM listing_errors WHERE path = ?1")
        statement.bind(1, path)
        try statement.run()
    }

    /// The queries and the decoding the read-only `IndexReader` shares for `status`.
    static let unreadableQuery =
        "SELECT path, first_seen, first_seen_continuous, first_seen_boot FROM unreadable ORDER BY path"

    static func decodeUnreadable(_ statement: SQLiteStatement) -> UnreadableRow {
        UnreadableRow(
            path: statement.data(0) ?? Data(),
            firstSeen: StoredTime(
                wall: statement.double(1),
                continuous: statement.doubleOrNil(2),
                boot: statement.string(3)))
    }

    static let listingErrorQuery = """
        SELECT path, error, first_failed, first_failed_continuous, first_failed_boot
        FROM listing_errors ORDER BY path
        """

    static func decodeListingError(_ statement: SQLiteStatement) -> ListingErrorRow {
        ListingErrorRow(
            path: statement.data(0) ?? Data(),
            error: statement.string(1) ?? "",
            firstFailed: StoredTime(
                wall: statement.double(2),
                continuous: statement.doubleOrNil(3),
                boot: statement.string(4)))
    }

    static let heldColumns =
        "path, dir, first_missing, recheck_at, checks, reason, first_missing_continuous, first_missing_boot"

    // MARK: backup

    /// Writes a backup to `url` through the writer's own connection, as
    /// `backup(databaseAt:to:observer:)` writes one through a connection of its own.
    public func backup(to url: URL) throws {
        try Self.writeBackup(from: connection, to: url)
    }

    /// Writes a backup of the index at `path` to `url` (docs/design/item-index.md,
    /// "Backup") through a read-only connection of its own, which any thread may use while
    /// the writer's goes on: `VACUUM INTO` reads one snapshot of the WAL database, the last
    /// commit before it began, and neither waits for the writer nor holds it up. `observer`
    /// is set on that connection as `observeStatements` sets one on the writer's.
    public static func backup(
        databaseAt path: String, to url: URL,
        observer: (@Sendable (_ sql: String, _ depth: Int) -> Void)? = nil
    ) throws {
        let connection = try SQLiteConnection(path: path, mode: .readOnly)
        connection.statementObserver = observer
        try writeBackup(from: connection, to: url)
    }

    /// `VACUUM INTO` goes to a file beside `url`, which is flushed to disk and then renamed
    /// over `url`, so the file at `url` is always a whole backup: one that fails part-way,
    /// or a power cut during one, leaves the previous backup where it was. `VACUUM INTO`
    /// writes its file without `fsync`, which is why the flush is ours.
    private static func writeBackup(from connection: SQLiteConnection, to url: URL) throws {
        let staging = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".partial")
        try? FileManager.default.removeItem(at: staging)
        do {
            let escaped = staging.path.replacingOccurrences(of: "'", with: "''")
            try connection.execute("VACUUM INTO '\(escaped)'")
            let handle = try FileHandle(forUpdating: staging)
            defer { try? handle.close() }
            try handle.synchronize()
            guard rename(staging.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// Restores a backup **into the live database, never over it**.
    ///
    /// The backup file is opened read-only and copied in with SQLite's online backup API,
    /// with this connection - the live one - as the destination, so the database keeps its
    /// inode and every handle already open on it keeps working. Replacing the file at the
    /// path was rejected twice over: the `-wal` and `-shm` sidecars belong to the old inode
    /// and a stale WAL would be replayed into the new file on first open, and the
    /// extension's reader, which holds the database open across calls, would go on reading
    /// the unlinked one and serve the corrupt index it was restored from.
    ///
    /// The schema is applied again afterwards, as on an open: a backup written by an
    /// earlier version brings that version's schema back with it. `meta.generation` is
    /// then bumped because the contents have been replaced wholesale: that is the signal
    /// the reader re-reads its cached statements on. The anchors that came back are the
    /// backup's, so the caller expires them and the agent answers the resulting fresh
    /// anchor with one full sweep.
    ///
    /// The backup's anchor sequence is older than the one it replaces, and the system may
    /// hold any anchor the replaced database handed out. So the highest sequence number that
    /// database had issued is read before its pages go, where it still answers, and the next
    /// number is set past it (`startSequence(afterReplacing:)`): the fresh row the caller's
    /// expiry writes is then beyond every anchor the system can hold, and each of them is
    /// answered `.syncAnchorExpired` rather than the changes of a different sequence.
    @discardableResult
    public func restore(fromBackupAt url: URL) throws -> SequenceStart {
        try restore(fromBackupAt: url, replacedSequence: try? issuedAnchorSequence())
    }

    /// `restore(fromBackupAt:)` for a caller that read the replaced database's sequence
    /// itself, before anything was copied over it or emptied: nil when it could not be read.
    @discardableResult
    public func restore(fromBackupAt url: URL, replacedSequence: Int64?) throws -> SequenceStart {
        // Nothing compiled against the contents that are about to be replaced is kept:
        // `sqlite3_prepare_v2` would re-prepare them, but an idle statement is one more
        // thing for `sqlite3_backup_init` to call a use of the destination.
        connection.purgeStatementCache()
        let destination = try connection.rawHandle()
        let source = try SQLiteConnection(path: url.path, mode: .readOnly)
        guard let backup = sqlite3_backup_init(destination, "main", try source.rawHandle(), "main")
        else {
            throw SQLiteConnection.SQLiteError(
                code: sqlite3_errcode(destination), message: connection.lastErrorMessage)
        }
        // -1: copy every remaining page in one step, so the whole restore is one write
        // transaction on the destination and no reader ever sees a half-restored index.
        let stepResult = sqlite3_backup_step(backup, -1)
        let finishResult = sqlite3_backup_finish(backup)
        guard stepResult == SQLITE_DONE else {
            throw SQLiteConnection.SQLiteError(code: stepResult, message: connection.lastErrorMessage)
        }
        guard finishResult == SQLITE_OK else {
            throw SQLiteConnection.SQLiteError(code: finishResult, message: connection.lastErrorMessage)
        }
        withExtendedLifetime(source) {}
        try applySchema()
        let start = try startSequence(afterReplacing: replacedSequence)
        try bumpGeneration()
        return start
    }

    /// How far past its own sequence a database starts its anchors when the sequence of
    /// the database it replaced could not be read. After a restore its own sequence is the
    /// backup's, and the replaced database issued more than this past the backup only if
    /// it wrote 2^40 anchors between two backups. Backups are a day apart, an hour more
    /// while one fails, and 2^40 anchors at a hundred thousand a second take four months.
    /// An emptied file with no backup to restore starts at the margin itself, which takes
    /// a thousand anchors a second for 35 years to reach. The guard in
    /// `liftAnchorSequence` leaves room for four million such starts.
    public static let unreadSequenceMargin: Int64 = 1 << 40

    /// Where a restore or a rebuild started the anchor sequence.
    public enum SequenceStart: Equatable, Sendable {
        /// Past the highest number the replaced database had issued, which was read.
        case pastReplaced(Int64)
        /// The replaced database's sequence could not be read, so the next anchor
        /// follows `unreadSequenceMargin` past `own`: the backup's sequence after a
        /// restore, 0 in an emptied file.
        case pastMargin(own: Int64)
    }

    /// Sets the next anchor past every number the database this one replaced can have
    /// handed out: past `replaced` when that was read and can be a sequence number, and
    /// otherwise `unreadSequenceMargin` past this database's own sequence. A restore calls
    /// it; so does the agent after it has emptied a file it could not restore into.
    @discardableResult
    public func startSequence(afterReplacing replaced: Int64?) throws -> SequenceStart {
        if let replaced, Self.canBeSequenceNumber(replaced) {
            try liftAnchorSequence(past: replaced)
            return .pastReplaced(replaced)
        }
        let own = try issuedAnchorSequence()
        let (past, overflow) = own.addingReportingOverflow(Self.unreadSequenceMargin)
        if !overflow { try liftAnchorSequence(past: past) }
        return .pastMargin(own: own)
    }

    /// Whether `value` can be a number this sequence issued. One read off a damaged page
    /// can be anything, and one near `Int64.max` would leave no room for the next anchor.
    static func canBeSequenceNumber(_ value: Int64) -> Bool {
        value >= 0 && value < Int64.max / 2
    }

    /// The highest sequence number `anchors` has handed out. `AUTOINCREMENT` keeps it in
    /// `sqlite_sequence` whatever has been pruned or expired since; 0 before the first.
    public func issuedAnchorSequence() throws -> Int64 {
        let statement = try connection.prepare(
            "SELECT seq FROM sqlite_sequence WHERE name = 'anchors'")
        defer { statement.reset() }
        guard try statement.step() else { return 0 }
        return statement.int(0)
    }

    /// Makes the next anchor at least two past `issued`, so an `expireAnchors` that
    /// follows writes its fresh row beyond `issued + 1` and every anchor up to `issued` is
    /// older than the oldest row less one. A value that cannot be a sequence number
    /// (`canBeSequenceNumber`) is ignored.
    func liftAnchorSequence(past issued: Int64) throws {
        guard Self.canBeSequenceNumber(issued) else { return }
        guard try issuedAnchorSequence() < issued + 1 else { return }
        try connection.transaction {
            let update = try connection.prepare(
                "UPDATE sqlite_sequence SET seq = ?1 WHERE name = 'anchors'")
            update.bind(1, issued + 1)
            try update.run()
            if connection.lastChangeCount == 0 {
                let insert = try connection.prepare(
                    "INSERT INTO sqlite_sequence (name, seq) VALUES ('anchors', ?1)")
                insert.bind(1, issued + 1)
                try insert.run()
            }
        }
    }

    /// Truncates the database and its `-wal` and `-shm` sidecars to zero length **under
    /// their own inodes**, for the case where SQLite cannot open the file at all and there
    /// is no live connection to restore into.
    ///
    /// The extension is asked to close its reader before this runs, and that order is not
    /// negotiable: the reader holds the `-shm` mapped, and truncating a mapped file under
    /// a live process faults it on its next access. The sidecars go with the database
    /// because a zero-length database with a surviving WAL would have that WAL replayed
    /// into it on the next open. Truncating rather than unlinking is what keeps the inode,
    /// so a handle that survives anyway sees an empty file rather than a stale one.
    ///
    /// A file that is there and cannot be opened for writing throws, before any of the
    /// three is emptied: the database would otherwise be opened again as it was and called
    /// rebuilt, or emptied beside a WAL that the next open replays into it.
    public static func truncateDatabaseFiles(at path: String) throws {
        var handles: [FileHandle] = []
        defer { for handle in handles { try? handle.close() } }
        for suffix in ["", "-wal", "-shm"] {
            let file = path + suffix
            guard FileManager.default.fileExists(atPath: file) else { continue }
            guard let handle = FileHandle(forWritingAtPath: file) else {
                throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: file])
            }
            handles.append(handle)
        }
        for handle in handles { try handle.truncate(atOffset: 0) }
    }

    /// `PRAGMA integrity_check`. False is the agent's cue to restore from the backup and,
    /// failing that, to reconcile against the replica.
    public func integrityCheck() throws -> Bool {
        let statement = try connection.prepare("PRAGMA integrity_check")
        defer { statement.reset() }
        guard try statement.step() else { return false }
        return statement.string(0) == "ok"
    }

    private static let columns = """
        identifier, path, parent, type, size, mtime, mtime_ns, inode, uid, gid, mode, \
        generation, content_version, metadata_version, last_fetch, pin_state, kept, \
        capabilities, fs_flags, link_target, hidden, xattrs, local_content
        """
}
