import Foundation
import AgentCore
import Config
import Index
import Logging
import SFTP
import SSHProcess
import XPCProtocols

/// The half of a location that watches the server (docs/design/change-detection.md,
/// docs/design/root-set.md).
///
/// `ChangeDetector` decides *when* a cycle runs and *which tier* runs it; everything here
/// is what a cycle does to the index, and it lives on `LocationRuntime` because the agent
/// is the index's only writer and because a listing and its anchors are one transaction.
extension LocationRuntime {

    /// What one cycle, or one command, did.
    public struct ChangeApplication: Sendable {
        public var changed = 0
        public var deleted = 0
        public var held = 0
        public var released = 0
        /// The directories the cycle listed. One it could not list is not counted.
        public var listedDirectories = 0
        /// Everything the cycle could not do, in the order it met it: a listing the
        /// connection failed, an error the helper reported, an event it could not apply.
        /// A directory that could not be listed for a reason of its own is not here: the
        /// index keeps its error until it lists (`listOne`).
        public var errors: [String] = []
        /// How many listings the connection failed. A sweep with any stores no server
        /// stamp: the change a hit's listing was for is in no row, and the next window
        /// has to reach back for it (`ChangeDetector.runSweep`).
        public var listingsLostToTheConnection = 0
        /// The rows changed or deleted, by identifier, and the directories they sit in: a
        /// change to what a directory holds is a change to the directory. What the retry
        /// of a `.cannotSynchronize` failure asks about the item and its directory
        /// (`CannotSynchronizeRetry`).
        public var changedIdentifiers: Set<String> = []

        public init() {}

        /// A row changed or deleted, and the directory it sits in.
        public mutating func noteChange(_ identifier: String, in directory: String?) {
            changedIdentifiers.insert(identifier)
            if let directory { changedIdentifiers.insert(directory) }
        }

        public var isEmpty: Bool {
            changed == 0 && deleted == 0 && held == 0 && released == 0
        }

        public mutating func absorb(_ result: LocationRuntime.ReconcileResult) {
            changed += result.changed.count
            deleted += result.deleted.count
            held += result.held.count
            released += result.released.count
            if let failure = result.failure {
                if !result.failureIsKept { errors.append(failure) }
                if result.failedOnTheConnection { listingsLostToTheConnection += 1 }
            } else {
                listedDirectories += 1
            }
            changedIdentifiers.formUnion(result.changed.map(\.identifier))
            changedIdentifiers.formUnion(result.deleted)
            if !result.changed.isEmpty || !result.deleted.isEmpty,
                let directory = result.directoryIdentifier
            {
                changedIdentifiers.insert(directory)
            }
            if let container = result.container {
                changed += 1
                noteChange(container.identifier, in: container.parentIdentifier)
            }
        }
    }

    // MARK: The mass-deletion guard

    /// The paths the system currently lists in `enumeratorForPendingItems()`,
    /// refreshed at the start of every cycle, less the downloads the same set lists
    /// (measured on macOS 27.2, 2026-12-08). A deletion of one of these is held
    /// whatever the counts say: the system re-offers a pending edit on an item we
    /// report deleted as a `createItem`, that create collides with the path still on
    /// the server, and the system retries a collided create for ever with no alert -
    /// the save is stranded and the identifier is lost (measured 2026-09-04).
    public func setPendingPaths(_ pending: Set<Data>) {
        pendingPaths = pending
    }

    public func pendingPathCount() -> Int { pendingPaths.count }

    /// The guard, applied to the deletions one listing inferred. Runs inside the
    /// listing's own transaction, so a held path and its `held` row are written with the
    /// same atomicity as a deletion and its anchor.
    public func applyGuardedDeletions(
        directory: RelativePath,
        missing: [(path: Data, identifier: String)],
        knownNonHidden: Int,
        seenPaths: Set<Data>,
        into result: inout ReconcileResult
    ) throws {
        // A path that was held and has come back is not a deletion at all: "if they
        // reappear, the hold is cleared and nothing was ever reported."
        for existing in try index.heldRows(dir: directory.bytes) where seenPaths.contains(existing.path) {
            try index.releaseHold(path: existing.path)
            result.released.append(existing.path)
        }

        guard !missing.isEmpty else { return }

        // The `held` row's `first_missing` is what the 5- and 30-minute re-checks are
        // measured from, and it outlives the agent, so it is a `StoredTime`: the
        // interval since is on the clock that counts sleep within a boot and on the wall
        // clock across a reboot. The guard is given every time placed on the wall clock
        // as it reads now, which keeps those intervals and moves none of its arithmetic.
        let now = environment.clock.storedTime()
        var alreadyHeld: [Data: Double] = [:]
        var checksDone: [Data: Int64] = [:]
        for row in try index.heldRows(dir: directory.bytes) {
            alreadyHeld[row.path] = row.firstMissing(placedAt: now)
            checksDone[row.path] = row.checks
        }

        let decision = MassDeletionGuard.evaluate(
            MassDeletionGuard.Input(
                directory: directory.bytes,
                isLocationRoot: directory.isRoot,
                knownNonHiddenCount: knownNonHidden,
                missing: missing.map(\.path),
                pending: pendingPaths,
                alreadyHeld: alreadyHeld,
                now: now.wall))

        let identifiers = Dictionary(missing.map { ($0.path, $0.identifier) }) { first, _ in first }

        for path in decision.apply {
            guard let identifier = identifiers[path] else { continue }
            // Everything beneath a deleted directory goes with it: those paths are gone
            // whatever now sits at the name.
            let deleted = try RelativePath.fromIndexBytes(path)
            for descendant in try index.allItems()
            where descendant.path != path
                && (try? RelativePath.fromIndexBytes(descendant.path))?.isUnder(deleted) == true
            {
                try index.delete(identifier: descendant.identifier)
                result.deleted.append(descendant.identifier)
            }
            try index.delete(identifier: identifier)
            try index.releaseHolds(under: path)
            result.deleted.append(identifier)
        }

        for path in decision.hold {
            let done = Int(checksDone[path] ?? 0)
            // Both re-checks done and the items still missing: `recheckDelay` answers nil,
            // and the row is left due so the next cycle applies it rather than holding it
            // for another half hour. A row already held keeps its own `first_missing`;
            // `now` is the first absence of a new one.
            let delay = MassDeletionGuard.recheckDelay(checksDone: done)
                ?? MassDeletionGuard.secondRecheck
            try index.hold(
                path: path, dir: directory.bytes, firstMissing: now, recheckDelay: delay,
                reason: decision.reason ?? "held by the mass-deletion guard")
            result.held.append(path)
        }

        if let reason = decision.reason, !decision.hold.isEmpty {
            Log.agent.notice(
                "\(self.location.id, privacy: .public): \(reason, privacy: .public); `sshdrive accept-deletions` applies them now"
            )
        }
    }

    /// The re-check schedule: 5 minutes, then 30, then the deletions are
    /// applied. One re-`readdir` per directory that holds anything. Each is due when the
    /// time since the first absence, on the clock `StoredTime` picks, has reached its
    /// delay, so a step of the wall clock neither brings one forward nor holds it back.
    public func recheckHeldDeletions() async -> ChangeApplication {
        let now = environment.clock.storedTime()
        var application = ChangeApplication()
        let rows: [IndexWriter.HeldRow]
        do { rows = try index.heldRows() } catch {
            application.errors.append("\(error)")
            return application
        }
        let due = rows.filter { $0.recheckTime(placedAt: now) <= now.wall }
        guard !due.isEmpty else { return application }
        var directories = Set(due.map(\.dir))
        // A re-check bumps the counter first, so a directory the server refuses to list
        // cannot hold its items for ever.
        for row in due {
            let delay = MassDeletionGuard.recheckDelay(checksDone: Int(row.checks) + 1)
                ?? MassDeletionGuard.secondRecheck
            try? index.noteHoldChecked(path: row.path, recheckDelay: delay)
        }
        if directories.isEmpty { directories.insert(Data()) }
        var read: Set<Data> = []
        for directory in directories.sorted(by: { $0.count < $1.count }) {
            var result = await listOne(directory, read: &read)
            // The cycle's own listing of the same directory may have failed already; this
            // failure is the one that leaves the deletions held.
            if let failure = result.failure {
                result.failure = "re-checking the held deletions: \(failure)"
            }
            application.absorb(result)
        }
        return application
    }

    /// `sshdrive accept-deletions <name> [path]`: apply what the guard is
    /// holding, now. With no path, everything; with one, that path and its subtree.
    public func acceptDeletions(pathString: String?) async throws -> Int {
        let scope: Data?
        if let pathString, pathString != "/" && pathString != "." {
            scope = try RelativePath(string: pathString).bytes
        } else {
            scope = nil
        }
        let rows = try index.heldRows()
        var applied = 0
        try index.batch {
            for row in rows {
                if let scope {
                    let rowPath = try RelativePath.fromIndexBytes(row.path)
                    guard rowPath.isUnder(try RelativePath.fromIndexBytes(scope)) else { continue }
                }
                if let item = try index.item(path: row.path) {
                    let path = try RelativePath.fromIndexBytes(row.path)
                    for descendant in try index.allItems()
                    where descendant.path != row.path
                        && (try? RelativePath.fromIndexBytes(descendant.path))?.isUnder(path) == true
                    {
                        try index.delete(identifier: descendant.identifier)
                    }
                    try index.delete(identifier: item.identifier)
                    applied += 1
                }
                try index.releaseHold(path: row.path)
            }
        }
        noteDeletedMarkers()
        Log.agent.notice(
            "\(self.location.id, privacy: .public): accept-deletions applied \(applied, privacy: .public) held deletion(s)"
        )
        return applied
    }

    /// Every held deletion, from the writer's own connection, for `debug held` and
    /// `accept-deletions`; `status` reads the same entries through its reader
    /// (`StatusIndexReader.heldEntry`).
    public func heldReport() throws -> [[String: Any]] {
        let awaiting = MassDeletionGuard.withAncestors(pendingPaths)
        let now = environment.clock.storedTime()
        return try index.heldRows().map { row in
            StatusIndexReader.heldEntry(
                row: row, awaitingUpload: awaiting.contains(row.path), now: now)
        }
    }

    // MARK: The root set

    /// Rebuilds the `materialized` reason from the system's own
    /// `enumeratorForMaterializedItems()`, applies the 256-entry cap to `viewed`, and
    /// drops both reasons for directories that a recursive pin watch already covers and for
    /// paths that are no directory in the index.
    ///
    /// `materialized` is nil when the system had no manager for the domain, which happens
    /// while a domain is being added or removed. That is "no news", never "the user
    /// evicted everything": rebuilding the reason from an empty answer would silently
    /// stop watching every cached directory.
    @discardableResult
    public func refreshRootSet(
        materializedIdentifiers: [String]?, now: Double = Date().timeIntervalSince1970
    ) throws -> RootSet {
        var rows = try index.rootRows()
        // The markers in force: one that waits for its path gives nothing to watch.
        let markers = try pinMarkers(inForceOnly: true)
        // The pin roots alone: what "a recursive pin watch covers it" is asked of.
        let pins = try LocationRuntime.rootSet(
            from: [], markers: markers, isDirectory: { try self.isDirectoryRow($0) })

        // Only `materialized` and `viewed` are stored; the pin reasons are read from the
        // markers each time. A row with any other reason, such as the `pinned` row an index
        // written by an earlier version holds for every pin, says nothing the markers do
        // not, and goes.
        var stale = false
        for row in rows where RootReason(rawValue: row.reason).map({ !$0.isStored }) == true {
            try index.removeRoot(path: row.path, reason: row.reason)
            stale = true
        }
        if stale { rows = try index.rootRows() }

        if let materializedIdentifiers, !suppressMaterializedRefresh {
            // "every directory that contains at least one materialized file": the system
            // reports the files, so the root is each file's parent directory.
            var wanted: Set<Data> = []
            for identifier in materializedIdentifiers {
                guard let row = try index.item(identifier: identifier) else { continue }
                let path = try RelativePath.fromIndexBytes(row.path)
                let directory = row.type == "directory" ? path : (path.parent ?? .root)
                guard !pins.isUnderPinRoot(directory.bytes) else { continue }
                wanted.insert(directory.bytes)
            }
            let existing = Set(
                rows.filter { $0.reason == RootReason.materialized.rawValue }.map(\.path))
            for gone in existing.subtracting(wanted) {
                try index.removeRoot(path: gone, reason: RootReason.materialized.rawValue)
            }
            for fresh in wanted.subtracting(existing) {
                try index.addRoot(path: fresh, reason: RootReason.materialized.rawValue)
            }
            if wanted != existing { rows = try index.rootRows() }
        }

        // A directory a recursive pin watch covers is never *kept* in the viewed set
        // either: the pin already covers it, and it would only cost a readdir per cycle.
        // One inside an excluded subtree is not covered and keeps its reasons.
        //
        // Nor is a path with no directory row. A deletion takes its row's roots rows with
        // it, but an index written by 0.1.17 or earlier can hold one whose row has gone,
        // and nothing else would ever remove it: there is no row to list, so the server is
        // asked about it, and says it has gone, on every sweep.
        var dropped = false
        for row in rows
        where try pins.isUnderPinRoot(row.path) || !isDirectoryRow(row.path) {
            try index.removeRoot(path: row.path, reason: row.reason)
            dropped = true
        }
        if dropped { rows = try index.rootRows() }

        var set = try LocationRuntime.rootSet(
            from: rows, markers: markers, isDirectory: { try self.isDirectoryRow($0) })
        let evictions = set.viewedEvictions()
        if !evictions.isEmpty {
            for path in evictions {
                try index.removeRoot(path: path, reason: RootReason.viewed.rawValue)
            }
            set = try LocationRuntime.rootSet(
                from: try index.rootRows(), markers: markers,
                isDirectory: { try self.isDirectoryRow($0) })
        }

        // A listing error is kept for a directory the set watches. One the set no longer
        // watches would never be listed again, so its error would stay for ever; one whose
        // path is no longer a directory has no listing left to fail. The set is whole only
        // when this refresh rebuilt the `materialized` reason: without the system's
        // answer, a directory holding a cached file that a pin covered until a moment ago
        // has no `roots` row yet and reads as unwatched.
        if materializedIdentifiers != nil, !suppressMaterializedRefresh {
            for row in (try? index.listingErrorRows()) ?? []
            where !set.watches(row.path) || (try? isDirectoryRow(row.path)) != true {
                try? index.forgetListingError(path: row.path)
            }
        }
        return set
    }

    /// The root set every tier reads: tier 0's cycle, the sweep's two `find`s, the
    /// helper's roots, the catch-up sweep, `status` and `debug roots`.
    public func currentRootSet() throws -> RootSet {
        try LocationRuntime.rootSet(
            from: index.rootRows(), markers: pinMarkers(inForceOnly: true),
            isDirectory: { try self.isDirectoryRow($0) })
    }

    /// The one way the root set is built from an index, shared with the read-only reader
    /// `status` uses, so that the set `status` counts is the set the tiers watch.
    ///
    /// The stored rows give the `materialized` and `viewed` reasons, one row per (path,
    /// reason), grouped by path: a directory may carry several reasons and leaves the set
    /// only when the last one goes. The markers give the pin reasons, and whether a pin
    /// is a recursive root or a file watched through its parent is the pinned row's kind,
    /// which `isDirectory` answers.
    public static func rootSet(
        from rows: [IndexWriter.RootRow], markers: PinMarkerSet,
        isDirectory: (Data) throws -> Bool
    ) rethrows -> RootSet {
        var directoryPins: Set<Data> = []
        for pin in markers.pinRoots {
            if try isDirectory(pin) { directoryPins.insert(pin) }
        }
        let stored = rows.compactMap { row -> RootSet.Entry? in
            guard let reason = RootReason(rawValue: row.reason) else { return nil }
            return RootSet.Entry(
                path: row.path, reasons: [reason],
                seenOrder: row.seenOrder, listedOrder: row.listedOrder,
                lastSeen: row.lastSeen, lastListed: row.lastListed)
        }
        return RootSet(stored: stored, markers: markers, directoryPins: directoryPins)
    }

    /// Whether the row at `path` is a directory. The location root always is. A path
    /// with no row is not: there is nothing there to list.
    func isDirectoryRow(_ path: Data) throws -> Bool {
        if path.isEmpty { return true }
        return try index.item(path: path)?.type == "directory"
    }

    // MARK: Tier 0 - the SFTP poll

    /// The paths one tier 0 cycle lists: the root set's own cycle (`RootSet.tier0Cycle`)
    /// and every known directory under a pin root. A pin root is watched *recursively*,
    /// and at tier 0 that means a `readdir` of every directory beneath it per cycle -
    /// every directory in the location, for a pin on the root - which `pin` warns about
    /// along with the size. The root set holds the pin root itself; the directories under
    /// it are expanded here, with excluded subtrees skipped (docs/design/pinning.md).
    /// Tier 1 needs none of this - the pin roots go to `find` as recursive roots.
    ///
    /// The catch-up sweep lists what a full cycle lists, so both read the paths here.
    func tier0Paths(fullSweep: Bool) throws -> [Data] {
        var paths = try currentRootSet().tier0Cycle(fullSweep: fullSweep)
        let pinned = try pinnedSubtreeDirectories()
        if !pinned.isEmpty {
            var seen = Set(paths)
            for path in pinned where seen.insert(path).inserted { paths.append(path) }
        }
        return paths
    }

    /// One tier 0 cycle: `readdir` every `viewed`, `pinned` and `holdsPin` root, every
    /// known directory under a pin root, and at most 64 `materialized`-only roots,
    /// round-robin by least recent listing (`tier0Paths`). `fullSweep` suspends the
    /// rotation for that one cycle, which is what a reconnect and a fresh working-set
    /// anchor both ask for.
    public func runPollCycle(fullSweep: Bool, now: Double? = nil) async
        -> ChangeApplication
    {
        let now = now ?? environment.clock.now()
        var application = ChangeApplication()
        let paths: [Data]
        do {
            paths = try tier0Paths(fullSweep: fullSweep)
        } catch {
            application.errors.append("\(error)")
            return application
        }
        // Everything the cycle lists takes one place in the rotation's order, so the
        // roots it lists go behind every root it did not, together.
        let order = index.nextRootOrder()
        // Each directory is read once a cycle however many roots lead to it: a root
        // whose row is not a directory is listed through its parent (`listingDirectory`).
        var rootsByDirectory: [Data: [Data]] = [:]
        for path in paths {
            guard let directory = listingDirectory(for: path) else {
                try? index.markRootListed(path: path, order: order, at: now)
                continue
            }
            rootsByDirectory[directory, default: []].append(path)
        }
        let directories = rootsByDirectory.keys.sorted {
            $0.count == $1.count ? $0.lexicographicallyPrecedes($1) : $0.count < $1.count
        }
        var read: Set<Data> = []
        for directory in directories {
            application.absorb(await listOne(directory, read: &read))
            for path in rootsByDirectory[directory] ?? [] {
                try? index.markRootListed(path: path, order: order, at: now)
            }
        }
        return application
    }

    /// The directory a listing of `path` reads: the path itself while its row is a
    /// directory, and its parent while the row is anything else. SFTP `opendir` of a file
    /// is an error, and a file is kept current by its parent's listing anyway, so a path
    /// that stopped being a directory after it was put on a list is read that way,
    /// quietly. A row that waits for its path after a server move is read through its
    /// parent too: it is no directory of this server's until that listing takes it back.
    /// Nil when the index has no row at that path: there is nothing to list, and the
    /// deletion that took the row took its roots rows too.
    public func listingDirectory(for path: Data) -> Data? {
        guard let row = try? index.item(path: path) else { return nil }
        if path.isEmpty { return path }
        if row.type == "directory", row.hidden != RowBuilder.hiddenAwaitingPath { return path }
        return RootSet.parent(of: path)
    }

    /// One directory, listed and diffed - or, when the server no longer has it, the
    /// nearest ancestor it does have (`reconcileNearest`). Every failure is contained:
    /// one unreadable directory must not abandon the rest of a cycle. A failure comes back
    /// as the result's `failure`. One the connection caused is among the cycle's errors;
    /// any other is the directory's own, and the index keeps it, with the time the
    /// directory's listing first failed, until a listing of it succeeds, its row goes or
    /// the root set no longer watches it (`refreshRootSet`). A connection failure leaves a
    /// kept error as it was: it says nothing about the directory.
    public func listOne(_ pathBytes: Data) async -> ReconcileResult {
        var read: Set<Data> = []
        return await listOne(pathBytes, read: &read)
    }

    /// `listOne` as one step of a pass that lists several directories. `read` holds
    /// every directory the pass has listed or tried, so a fallback that reaches one of
    /// them stops there rather than reading it again: the pass lists a parent before its
    /// children, and that listing has already recorded whatever a child's absence means.
    func listOne(_ pathBytes: Data, read: inout Set<Data>) async -> ReconcileResult {
        guard let directory = listingDirectory(for: pathBytes) else { return ReconcileResult() }
        do {
            return try await reconcileNearest(directory, read: &read)
        } catch {
            Log.agent.debug(
                "\(self.location.id, privacy: .public): could not list \(String(decoding: pathBytes, as: UTF8.self), privacy: .public): \(error, privacy: .public)"
            )
            let name = pathBytes.isEmpty
                ? "the location root" : String(decoding: pathBytes, as: UTF8.self)
            var result = ReconcileResult()
            result.failure = "could not list \(name): \(error.localizedDescription)"
            if LocationRuntime.isConnectionFailure(error) {
                result.failedOnTheConnection = true
            } else {
                do {
                    try index.noteListingError(
                        path: directory, error: error.localizedDescription,
                        at: environment.clock.storedTime())
                    result.failureIsKept = true
                } catch let failure {
                    Log.agent.error(
                        "\(self.location.id, privacy: .public): could not keep the listing error of \(LocationRuntime.named(directory), privacy: .public): \(failure, privacy: .public)"
                    )
                }
            }
            return result
        }
    }

    /// Whether a listing failed for want of a connection - the gate's `noConnection`, a
    /// channel that went, a request past its deadline, an account that could not
    /// authenticate - rather than for something about the directory.
    static func isConnectionFailure(_ error: Error) -> Bool {
        switch (error as NSError).sshDriveAgentError {
        case .serverUnreachable, .notAuthenticated: return true
        default: return false
        }
    }

    /// The directories whose last listing failed for a reason of their own, in path order
    /// (`listOne`).
    public func listingErrors() -> [IndexWriter.ListingErrorRow] {
        (try? index.listingErrorRows()) ?? []
    }

    /// Lists `directory`, or, when the server no longer has it, the nearest ancestor it
    /// does have. A deletion is only visible as an absence in the listing of the
    /// directory it was in, and the parent of a watched directory need not be watched
    /// itself, so a root that has gone is recorded through its parent's listing, one
    /// level up at a time; the location root always answers. That listing goes through
    /// the mass-deletion guard like any other, and the deletion takes the row's roots
    /// rows and its pin marker with it. A directory already in `read` is not listed
    /// again (`listOne(_:read:)`).
    func reconcileNearest(_ directory: Data, read: inout Set<Data>) async throws
        -> ReconcileResult
    {
        var path = directory
        while read.insert(path).inserted {
            guard let containerRow = try index.item(path: path) else { break }
            // A row that waits for its path is never listed itself: the directory it sits
            // in is, and that listing takes it back when the server has it.
            if containerRow.hidden == RowBuilder.hiddenAwaitingPath {
                path = RootSet.parent(of: path)
                continue
            }
            do {
                return try await reconcile(
                    directory: try RelativePath.fromIndexBytes(path), containerRow: containerRow)
            } catch let error as NSError
                where error.sshDriveAgentError == .noSuchItem && !path.isEmpty
            {
                Log.agent.debug(
                    "\(self.location.id, privacy: .public): \(String(decoding: path, as: UTF8.self), privacy: .public) is not on the server; listing the directory it was in"
                )
                path = RootSet.parent(of: path)
            }
        }
        return ReconcileResult()
    }

    // MARK: Tier 1 - the remote sweep

    /// Turns the sweep's hits into index changes.
    ///
    /// All tiers produce the same thing: a set of dirty remote paths that the agent
    /// re-`stat`s over SFTP (re-`readdir`s, for a directory, since a deletion is only
    /// visible as an absence in its parent's listing), diffs against the index, and turns
    /// into working-set anchors.
    ///
    /// A GNU sweep carries type, size, ns-mtime, inode, mode and owner with every hit, so
    /// an item that already has a row needs no follow-up `stat` at all; elsewhere it is
    /// `lstat`ed, one round trip each.
    ///
    /// A hit on a directory lists it only when something is owed its contents
    /// (`listsOnAHit`). A one-level root prints the directories in it as well, and most of
    /// those nobody has opened: such a directory is an item like any other, and its row is
    /// rewritten from the hit.
    ///
    /// `goneRoots` are the roots the script found were no longer directories, which
    /// `find` prints nothing for. Each is listed like a directory hit: its own listing
    /// fails, and `reconcileNearest` lists the nearest directory the server still has,
    /// so the deletion goes through the mass-deletion guard and a renamed root is found
    /// there under its new name.
    ///
    /// `unreadable` are the directories the sweep could not read or search. Each is kept,
    /// and listed once a sweep no longer names it (`listOnceReadable`). A hit still lists
    /// a directory the sweep names: the shell's tests can name one that `find` read,
    /// since busybox's `test` reads the mode bits and an ACL can grant what they deny,
    /// and the listing of one it could not read fails and keeps every row.
    public func applySweepHits(
        _ hits: [SweepHit], goneRoots: [Data] = [], unreadable: [Data] = [],
        now: Double = Date().timeIntervalSince1970
    ) async -> ChangeApplication {
        var application = ChangeApplication()
        var dirty: Set<Data> = []
        var items: [(path: RelativePath, hit: SweepHit)] = []
        let inFlight = await writerInFlightPaths()
        let watched = try? currentRootSet()
        let failing = Set(((try? index.listingErrorRows()) ?? []).map(\.path))

        for hit in hits {
            let trimmed = LocationRuntime.stripLeadingDot(hit.path)
            guard let path = try? RelativePath.fromIndexBytes(trimmed) else { continue }
            if path.isRoot { dirty.insert(Data()); continue }
            // Our own uploads come back as remote changes without this.
            if inFlight.contains(path.bytes) { continue }
            // A row that waits for its path counts as none: its parent's listing is what
            // takes it back.
            let row = (try? index.item(path: path.bytes))
                .flatMap { $0.hidden == RowBuilder.hiddenAwaitingPath ? nil : $0 }
            let isDirectory = hit.type == "d" || (hit.type == nil && row?.type == "directory")
            if isDirectory,
                listsOnAHit(path.bytes, row: row, watched: watched, failing: failing)
            {
                dirty.insert(path.bytes)
            } else if let row, LocationRuntime.evidence(hit.type, describes: row) {
                items.append((path, hit))
            } else {
                // A path with no row is new, and its parent's listing is what mints it. The
                // same listing takes in an item that has changed kind.
                dirty.insert((path.parent ?? .root).bytes)
            }
        }
        for root in goneRoots {
            guard let path = try? RelativePath.fromIndexBytes(LocationRuntime.stripLeadingDot(root))
            else { continue }
            dirty.insert(path.bytes)
        }

        // An item whose row we already have and whose evidence the sweep carried needs no
        // listing: the row is rewritten from the hit.
        for entry in items {
            do {
                let attributes = try await attributesFor(entry.path, hit: entry.hit)
                guard let row = try index.item(path: entry.path.bytes),
                    row.type == attributes.type.rawValue,
                    let parentRow = try index.item(identifier: row.parent ?? IndexWriter.rootIdentifier)
                else {
                    dirty.insert((entry.path.parent ?? .root).bytes)
                    continue
                }
                let updated = try makeRow(
                    path: entry.path, attributes: attributes, parent: parentRow, existing: row,
                    hidden: row.hidden,
                    localAttributes: LocalAttributes.decode(row.xattrs))
                if updated.metadataVersion != row.metadataVersion {
                    try index.upsert(updated)
                    try index.appendAnchor(identifier: updated.identifier, kind: .modified)
                    application.changed += 1
                    application.noteChange(updated.identifier, in: updated.parent)
                }
            } catch {
                dirty.insert((entry.path.parent ?? .root).bytes)
            }
        }

        var named: Set<Data> = []
        for path in unreadable {
            guard let path = try? RelativePath.fromIndexBytes(LocationRuntime.stripLeadingDot(path))
            else { continue }
            named.insert(path.bytes)
        }

        var read: Set<Data> = []
        await listOnceReadable(named: named, into: &application, read: &read)
        for path in dirty.sorted(by: { $0.count < $1.count }) {
            application.absorb(await listOne(path, read: &read))
        }
        return application
    }

    /// Whether a sweep's hit on a directory lists it.
    ///
    /// A listing is owed where the directory is a root or a pin's recursive watch covers
    /// it, where the index already holds what is in it, and where its last listing failed
    /// and the hit may be what lets it through. Any other directory has never been listed,
    /// so the system has never asked what is in it: it lists the directory itself when it
    /// is opened, and until then rows for its contents would be anchors the system reads
    /// and drops, over again each time something inside changes.
    private func listsOnAHit(
        _ path: Data, row: IndexItem?, watched: RootSet?, failing: Set<Data>
    ) -> Bool {
        guard let watched else { return true }
        if watched.entries.contains(where: { $0.path == path }) || watched.isUnderPinRoot(path) {
            return true
        }
        guard let row else { return false }
        if failing.contains(path) { return true }
        guard let known = try? index.childKeys(ofParent: row.identifier) else { return true }
        return !known.isEmpty
    }

    /// Whether evidence of kind `type`, "d" or "f", can rewrite `row` as it stands. An item
    /// that changed kind goes through its directory's listing, which deletes what was
    /// beneath one that was a directory. So does a link, which the helper reports as "f"
    /// and whose target no evidence carries. Nil is a sweep that did not say.
    static func evidence(_ type: String?, describes row: IndexItem) -> Bool {
        switch row.type {
        case "symlink": return false
        case "directory": return type == nil || type == "d"
        default: return type != "d"
        }
    }

    /// Keeps the directories a sweep could not read or search, and lists each one a later
    /// sweep no longer names, then forgets it (docs/design/change-detection.md).
    ///
    /// Whatever changed in such a directory while the account could not read it was
    /// never printed, and the sweep's window moves on, so no later sweep prints it either.
    /// Nothing a sweep prints has to change for the directory to become readable - a
    /// group the account joins moves no ctime - so what brings it back is its absence
    /// from the sweep's names, and every sweep tests each directory it named before:
    /// the roots before `find` runs, and a directory inside a recursive root by the
    /// second walk, which runs whenever `find` met one it could not read. A directory
    /// at or under a pinned root is listed with every directory below it the pin's
    /// watch covers, any other root alone, each directory a sweep still names left to
    /// its own entry. One the root set no longer covers is forgotten unlisted; one
    /// whose listing fails is kept for the next sweep, and a directory below it whose
    /// listing fails becomes an entry of its own. A listing the connection failed says
    /// nothing about the directory: it is one of the cycle's errors, no directory takes
    /// an entry for it, and the entry it was for is kept. The entries are in the index,
    /// so an agent restart keeps them.
    ///
    /// Every directory it lists or tries goes into `read`, so the hits' listings that
    /// follow do not read it again.
    func listOnceReadable(
        named: Set<Data>, into application: inout ChangeApplication, read: inout Set<Data>
    ) async {
        let stored = (try? index.unreadableRows()) ?? []
        let known = Set(stored.map(\.path))
        let now = environment.clock.storedTime()
        for path in named.sorted(by: { $0.lexicographicallyPrecedes($1) })
        where !known.contains(path) {
            do {
                try index.noteUnreadable(path: path, at: now)
                Log.agent.notice(
                    "\(self.location.id, privacy: .public): the sweep cannot read \(LocationRuntime.named(path), privacy: .public); it is listed once a sweep can"
                )
            } catch {
                Log.agent.error(
                    "\(self.location.id, privacy: .public): could not record that the sweep cannot read \(LocationRuntime.named(path), privacy: .public): \(error, privacy: .public)"
                )
            }
        }

        let due = stored.filter { !named.contains($0.path) }
        guard !due.isEmpty, let set = try? currentRootSet() else { return }
        let roots = set.sweepRoots()
        let recursiveRoots = Set(roots.recursive)
        let shallowRoots = Set(roots.shallow)
        var outcomes: [Data: UnreadableListing] = [:]
        for entry in due {
            let recursive = recursiveRoots.contains(entry.path) || set.isUnderPinRoot(entry.path)
            guard recursive || shallowRoots.contains(entry.path) else {
                try? index.forgetUnreadable(path: entry.path)
                continue
            }
            var complete = true
            var listed = 0
            var queue = [entry.path]
            while !queue.isEmpty {
                let directory = queue.removeFirst()
                if named.contains(directory) { continue }
                let outcome: UnreadableListing
                if let known = outcomes[directory] {
                    outcome = known
                } else {
                    outcome = await listForUnreadable(directory, into: &application)
                    outcomes[directory] = outcome
                    read.insert(directory)
                    listed += 1
                }
                switch outcome {
                case .listed:
                    break
                case .failed:
                    // A directory below the entry that cannot be listed takes an entry of
                    // its own, so the next sweep lists it and its subtree rather than the
                    // entry's whole subtree again. On a BSD server a directory the
                    // account can read but not search is never named, so it can stay that
                    // way for good.
                    if directory != entry.path,
                        (try? index.noteUnreadable(path: directory, at: entry.firstSeen)) != nil
                    {
                        continue
                    }
                    complete = false
                    continue
                case .lostToTheConnection:
                    // Nothing is known about the directory, so it takes no entry, and the
                    // entry stays for the next sweep to list it and its subtree again.
                    complete = false
                    continue
                }
                guard recursive, let row = try? index.item(path: directory), row.type == "directory"
                else { continue }
                for child in (try? index.children(ofParent: row.identifier)) ?? []
                where child.type == "directory" && child.hidden == 0 && set.isUnderPinRoot(child.path) {
                    queue.append(child.path)
                }
            }
            guard complete else { continue }
            try? index.forgetUnreadable(path: entry.path)
            Log.agent.notice(
                "\(self.location.id, privacy: .public): the sweep can read \(LocationRuntime.named(entry.path), privacy: .public) again after \(Int(now.seconds(since: entry.firstSeen)), privacy: .public)s; listed \(listed, privacy: .public) dir(s)"
            )
        }
    }

    /// The directories a sweep could not read and the agent has not yet listed since it
    /// can, in path order (`listOnceReadable`).
    public func unreadableDirectories() -> [Data] {
        ((try? index.unreadableRows()) ?? []).map(\.path)
    }

    /// A path as a log line names it.
    static func named(_ path: Data) -> String {
        path.isEmpty ? "the location root" : String(decoding: path, as: UTF8.self)
    }

    /// How one directory's listing for `listOnceReadable` ended.
    private enum UnreadableListing {
        /// Listed, or there is nothing left there to list.
        case listed
        /// Failed for a reason of the directory's own.
        case failed
        /// The connection failed it (`isConnectionFailure`).
        case lostToTheConnection
    }

    /// One directory for `listOnceReadable`. A directory the index has no row for, which
    /// the second walk can name before any listing has met it, is reached through its
    /// parents, each listing minting the row the next one reads. A listing the
    /// connection failed goes into the cycle's errors, as in `listOne`; one that failed
    /// for the directory's own reason is the caller's to keep.
    private func listForUnreadable(
        _ path: Data, into application: inout ChangeApplication
    ) async -> UnreadableListing {
        var chain = [path]
        while let last = chain.last, !last.isEmpty, (try? index.item(path: last)) == nil {
            chain.append(RootSet.parent(of: last))
        }
        for directory in chain.reversed() {
            guard let target = listingDirectory(for: directory) else { return .listed }
            var read: Set<Data> = []
            do {
                application.absorb(try await reconcileNearest(target, read: &read))
            } catch {
                Log.agent.debug(
                    "\(self.location.id, privacy: .public): could not list \(LocationRuntime.named(target), privacy: .public): \(error, privacy: .public)"
                )
                guard LocationRuntime.isConnectionFailure(error) else { return .failed }
                var result = ReconcileResult()
                result.failure =
                    "could not list \(LocationRuntime.named(target)): \(error.localizedDescription)"
                result.failedOnTheConnection = true
                application.absorb(result)
                return .lostToTheConnection
            }
        }
        return .listed
    }

    // MARK: Tier 2 - the remote helper

    /// Turns one batch of NDJSON events into index changes.
    ///
    /// The same job `applySweepHits` does, with three differences that are the whole of
    /// what tier 2 buys:
    ///
    /// - a **delete** applies at once. The mass-deletion guard exists because a poll that
    ///   finds a directory empty is not always a directory that was emptied - an absence
    ///   in a listing is ambiguous. A delete event is not: the kernel watched it happen.
    /// - a **rename** keeps the identifier. Every other tier sees a delete and a create and
    ///   mints a new item, losing the pin, the tags and the cached content with it.
    /// - a hit carries ns-mtime and inode on every platform, not only where `find` is GNU.
    ///
    /// A `root_gone` is not a delete. The root's own watch saw it go, which cannot tell
    /// a deletion from a rename, so the root is listed like a sweep's gone root and the
    /// deletion goes through the guard. A `rescan` is a directory the helper could not
    /// read, or has read for the first time since its watch began, and is listed the
    /// same way: a listing that fails keeps every row, and one that succeeds goes
    /// through the guard.
    public func applyHelperEvents(_ events: [HelperEvent], now: Double = Date().timeIntervalSince1970)
        async -> ChangeApplication
    {
        var application = ChangeApplication()
        var dirty: Set<Data> = []
        let inFlight = await writerInFlightPaths()

        for event in events {
            switch event.kind {
            case .heartbeat, .ready, .sweepStart, .sweepEnd:
                continue
            case .error:
                if let message = event.message { application.errors.append(message) }
            case .overflow:
                // An `overflow` event makes the agent run a sweep rather than silently
                // miss changes. The detector reads this back.
                application.errors.append(
                    "helper overflow: \(event.message ?? "the event queue overflowed")")
            case .rootGone, .rescan:
                guard let raw = event.path, let path = try? RelativePath.fromIndexBytes(raw)
                else { continue }
                dirty.insert(path.bytes)
            case .rename:
                guard let from = event.from, let to = event.path,
                    let source = try? RelativePath.fromIndexBytes(from),
                    let destination = try? RelativePath.fromIndexBytes(to),
                    !inFlight.contains(source.bytes), !inFlight.contains(destination.bytes)
                else { continue }
                applyRename(from: source, to: destination, event: event, into: &application, dirty: &dirty)
            case .create, .modify, .delete:
                guard let raw = event.path, let path = try? RelativePath.fromIndexBytes(raw),
                    !path.isRoot
                else {
                    if event.path != nil { dirty.insert(Data()) }
                    continue
                }
                // Our own uploads come back as remote changes without this.
                if inFlight.contains(path.bytes) { continue }
                if event.kind == .delete {
                    applyHelperDeletion(path, into: &application)
                    continue
                }
                if !applyHelperChange(path, event: event, into: &application) {
                    dirty.insert((path.parent ?? .root).bytes)
                }
            }
        }

        var read: Set<Data> = []
        for path in dirty.sorted(by: { $0.count < $1.count }) {
            application.absorb(await listOne(path, read: &read))
        }
        noteDeletedMarkers()
        return application
    }

    /// A row rewritten straight from the event. Returns false when the event did not carry
    /// enough, or the path has no row yet, in which case the parent is listed instead -
    /// which is also what mints a new item.
    private func applyHelperChange(
        _ path: RelativePath, event: HelperEvent, into application: inout ChangeApplication
    ) -> Bool {
        guard event.isSelfSufficient, event.type != "d" else { return false }
        // A row that waits for its path is taken back by its parent's listing.
        guard let existing = try? index.item(path: path.bytes),
            existing.hidden != RowBuilder.hiddenAwaitingPath,
            LocationRuntime.evidence(event.type, describes: existing),
            let parentRow = try? index.item(identifier: existing.parent ?? IndexWriter.rootIdentifier)
        else { return false }
        let attributes = SFTPFileAttributes(
            type: .file,
            size: event.size ?? 0,
            mtime: event.mtimeSeconds ?? 0,
            mode: UInt32(truncatingIfNeeded: event.mode ?? 0o644),
            uid: UInt32(truncatingIfNeeded: event.uid ?? 0),
            gid: UInt32(truncatingIfNeeded: event.gid ?? 0),
            mtimeNanoseconds: event.mtimeNanoseconds,
            inode: event.inode.map { UInt64(bitPattern: $0) })
        do {
            let updated = try makeRow(
                path: path, attributes: attributes, parent: parentRow, existing: existing,
                hidden: existing.hidden,
                localAttributes: LocalAttributes.decode(existing.xattrs))
            if updated.metadataVersion != existing.metadataVersion {
                try index.upsert(updated)
                try index.appendAnchor(identifier: updated.identifier, kind: .modified)
                application.changed += 1
                application.noteChange(updated.identifier, in: updated.parent)
            }
            return true
        } catch {
            return false
        }
    }

    /// A delete the kernel watched happen. It goes through the guard's *bookkeeping* -
    /// a held path that has just been deleted for real is released - but not through its
    /// thresholds.
    private func applyHelperDeletion(_ path: RelativePath, into application: inout ChangeApplication) {
        // A row that waits for its path names nothing this server was seen to have: only a
        // listing that finds the path, or a marker change, ends the wait.
        guard let existing = try? index.item(path: path.bytes),
            existing.hidden != RowBuilder.hiddenAwaitingPath
        else { return }
        do {
            try index.batch {
                for descendant in try index.allItems()
                where descendant.path != existing.path
                    && (try? RelativePath.fromIndexBytes(descendant.path))?.isUnder(path) == true
                {
                    try index.delete(identifier: descendant.identifier)
                    application.deleted += 1
                    application.noteChange(descendant.identifier, in: descendant.parent)
                }
                try index.delete(identifier: existing.identifier)
                try index.releaseHolds(under: existing.path)
                application.deleted += 1
                application.noteChange(existing.identifier, in: existing.parent)
            }
        } catch {
            application.errors.append("could not apply a helper delete: \(error)")
        }
    }

    /// A rename onto an existing path is applied as a modify of that path. Otherwise the
    /// row moves and keeps its identifier, which no other tier can do.
    private func applyRename(
        from source: RelativePath, to destination: RelativePath, event: HelperEvent,
        into application: inout ChangeApplication, dirty: inout Set<Data>
    ) {
        guard let row = try? index.item(path: source.bytes),
            row.hidden != RowBuilder.hiddenAwaitingPath
        else {
            // Nothing of ours moved - a row that waits for its path is nothing this server
            // was seen to have - and the destination is simply new.
            dirty.insert((destination.parent ?? .root).bytes)
            return
        }
        if (try? index.item(path: destination.bytes)) != nil {
            // The destination already exists in the index: whatever was there is gone and
            // the source is gone too. Both parents are listed, and the identifiers fall
            // out of those listings.
            dirty.insert((source.parent ?? .root).bytes)
            dirty.insert((destination.parent ?? .root).bytes)
            return
        }
        do {
            var moved = row
            try index.batch {
                try index.rewritePaths(from: source.bytes, to: destination.bytes)
                if let parent = try index.item(path: (destination.parent ?? .root).bytes) {
                    moved.parent = parent.identifier
                } else if destination.parent == nil || destination.parent?.isRoot == true {
                    moved.parent = IndexWriter.rootIdentifier
                }
                moved.path = destination.bytes
                try index.upsert(moved)
                try index.appendAnchor(identifier: moved.identifier, kind: .modified)
            }
            application.changed += 1
            application.noteChange(moved.identifier, in: moved.parent)
            if let source = row.parent { application.changedIdentifiers.insert(source) }
            // Both parents change: one lost a name, one gained it, and their own rows are
            // what Finder redraws.
            dirty.insert((source.parent ?? .root).bytes)
            dirty.insert((destination.parent ?? .root).bytes)
        } catch {
            application.errors.append("could not apply a helper rename: \(error)")
            dirty.insert((destination.parent ?? .root).bytes)
        }
    }

    /// The hit's own evidence where the sweep carried it (GNU `-printf`), and one `lstat`
    /// where it did not (`-print0` on busybox and BSD).
    private func attributesFor(_ path: RelativePath, hit: SweepHit) async throws
        -> SFTPFileAttributes
    {
        guard let size = hit.size, let mtime = hit.mtime, let mode = hit.mode else {
            return try await transport.lstat(path)
        }
        return SFTPFileAttributes(
            type: hit.type == "d" ? .directory : .file,
            size: size,
            mtime: mtime,
            mode: UInt32(truncatingIfNeeded: mode),
            uid: UInt32(truncatingIfNeeded: hit.uid ?? 0),
            gid: UInt32(truncatingIfNeeded: hit.gid ?? 0),
            mtimeNanoseconds: hit.mtimeNanoseconds,
            inode: hit.inode.map { UInt64(bitPattern: $0) })
    }

    /// `find` run from the location root prints `./x` for a root of `.`; the index stores
    /// `x`.
    public static func stripLeadingDot(_ path: Data) -> Data {
        if path == Data(".".utf8) { return Data() }
        if path.starts(with: Data("./".utf8)) { return path.dropFirst(2) }
        return path
    }

    public func writerInFlightPaths() async -> Set<Data> { await writer.inFlightPaths() }

    // MARK: Bookkeeping the sweep and the tier need

    /// The server's own `date +%s`, stored once the sweep's results have been applied to
    /// the index, never before. Measured on the Mac's clock, a server running a few
    /// minutes behind would silently miss every change until the 30-minute insurance
    /// sweep.
    public func sweepServerTime() -> Int64? {
        (try? index.meta(IndexSchema.MetaKey.sweepServerTime)).flatMap { $0 }.flatMap(Int64.init)
    }

    public func setSweepServerTime(_ value: Int64) {
        // Stored with our own clocks at that moment, in one transaction. The next window
        // is the *elapsed* time since then, measured here and applied to the server's
        // value, which is the minutes between the stored value and the new one without
        // either clock's absolute value entering into it. Subtracting a server timestamp
        // from the Mac's wall clock instead would fold the whole skew into the window,
        // which is precisely what the rule exists to avoid.
        let clock = environment.clock
        try? index.batch {
            try index.setMeta(IndexSchema.MetaKey.sweepServerTime, String(value))
            try index.setMeta(IndexSchema.MetaKey.sweepServerTimeTakenWall, String(clock.now()))
            try index.setMeta(
                IndexSchema.MetaKey.sweepServerTimeTakenContinuous, String(clock.continuousTime()))
            try index.setMeta(IndexSchema.MetaKey.sweepServerTimeTakenBoot, clock.bootIdentifier())
        }
    }

    /// When the stored server stamp was written and the time now, or nil when there is no
    /// stamp: what `SweepWindow.forCycle` measures the elapsed time on. Both are times of
    /// day on the wall clock as it reads now; the interval between them is what was
    /// measured.
    ///
    /// It is measured on the clock that counts sleep while the Mac has not rebooted since
    /// the stamp was stored, by this run of the agent or an earlier one, because the
    /// server's clock runs on while the Mac sleeps and a window that left the sleep out
    /// would miss what changed meanwhile, and because a step of the wall clock does not
    /// move it: a step back would otherwise shrink the window to its one-minute floor and
    /// the sweep would miss everything older until the insurance pass. That clock starts
    /// again at every boot, so across a reboot the wall clock decides.
    public func sweepServerTimeTaken() -> (at: Double, now: Double)? {
        func stored(_ key: String) -> String? { (try? index.meta(key)).flatMap { $0 } }
        guard let wall = stored(IndexSchema.MetaKey.sweepServerTimeTakenWall).flatMap(Double.init)
        else { return nil }
        let taken = StoredTime(
            wall: wall,
            continuous: stored(IndexSchema.MetaKey.sweepServerTimeTakenContinuous)
                .flatMap(Double.init),
            boot: stored(IndexSchema.MetaKey.sweepServerTimeTakenBoot))
        let now = environment.clock.storedTime()
        return (now.wallClockTime(of: taken), now.wall)
    }

    public func lastFullSweep() -> Double {
        Double((try? index.meta(IndexSchema.MetaKey.lastFullSweep)).flatMap { $0 } ?? "") ?? 0
    }

    public func setLastFullSweep(_ value: Double) {
        try? index.setMeta(IndexSchema.MetaKey.lastFullSweep, String(value))
    }

    public func setWatchTier(_ tier: String) {
        try? index.setMeta(IndexSchema.MetaKey.watchTier, tier)
    }

    public func storedWatchTier() -> String? {
        (try? index.meta(IndexSchema.MetaKey.watchTier)).flatMap { $0 }
    }

    /// The probe the live connection made, for the sweep's `find` flavour.
    public func probeForSweep() -> ServerProbe.Result? { serverProbeResult }

    /// The master an exec channel is opened on, or nil while the location is offline.
    public func execMaster() async -> (any RemoteMaster)? {
        await liveConnection()?.execMaster
    }

    /// Whether the budget leaves a channel for the sweep at all. At a
    /// `MaxSessions` of 2 the exec channel is the one that is kept, so this is normally
    /// true wherever there is a shell.
    public func allowsExecChannel() -> Bool { channelBudget.allowsExecChannel }

    /// Whether a channel can be *held* for the life of the connection, which is what tier
    /// 2 needs and tier 1 does not.
    public func allowsPersistentExecChannel() -> Bool { channelBudget.allowsPersistentExecChannel }

    /// The canonical absolute root the sweep's `cd` uses. Resolved on the live connection
    /// so a root that moved is caught by the same rule as everything else.
    public func canonicalRoot() async throws -> String { try await transport.realpath(.root) }

    /// Identifiers from the system's replica enumerators, mapped back to the paths the
    /// index keys everything on. An identifier with no row is one the system still holds
    /// and we have deleted; it has no path to guard.
    public func paths(forIdentifiers identifiers: [String]) -> Set<Data> {
        var out: Set<Data> = []
        for identifier in identifiers {
            guard let row = try? index.item(identifier: identifier) else { continue }
            out.insert(row.path)
        }
        return out
    }

    /// The identifiers among these that the index has no row for: items the system still
    /// holds and the agent has deleted. An index that cannot be read answers none, so a
    /// failed read is never taken for a deletion.
    public func identifiersWithoutRows(_ identifiers: [String]) -> [String] {
        var out: [String] = []
        for identifier in identifiers {
            do {
                if try index.item(identifier: identifier) == nil { out.append(identifier) }
            } catch {
                return []
            }
        }
        return out
    }

    /// A sweep root has to survive a trip through `set --`, which is a String pipeline.
    /// Server names need not be valid UTF-8, so the ones that are not are excluded from
    /// the sweep and listed at tier 0 instead.
    /// Every root is spelled `./…` rather than bare. `find` has no portable `--`, so a
    /// top-level directory literally named `-name` would otherwise be read as an option
    /// and the whole sweep would fail; the `./` prefix is what makes a name a path. The
    /// output then carries the same prefix, which `stripLeadingDot` takes back off.
    ///
    /// Both halves are `SweepPlan.argvRoot`, which the sweep scenarios in
    /// Tests/ServerModelTests/SweepScenarios.swift exercise against a real `find`; this
    /// stays as the name the rest of the agent calls it by.
    public static func utf8Root(_ path: Data) -> String? { SweepPlan.argvRoot(path) }

    /// `sshdrive debug roots <name> --seed N`: marks the first N directory rows as
    /// `materialized` roots, so the rotation can be measured at a scale that
    /// would otherwise need N downloads. The directories are real and are really listed;
    /// only the reason is injected.
    public func seedMaterializedRoots(limit: Int) throws -> Int {
        // The system reports nothing materialized for these directories, so the ordinary
        // refresh at the start of every cycle would take the reason straight back off
        // again. The suppression is the hook's other half and lasts until the location is
        // restarted; nothing but `debug roots --seed` ever sets it.
        suppressMaterializedRefresh = true
        var added = 0
        try index.batch {
            for row in try index.allItems() where row.type == "directory" && !row.path.isEmpty {
                guard added < limit else { break }
                try index.addRoot(path: row.path, reason: RootReason.materialized.rawValue)
                added += 1
            }
        }
        return added
    }

    public func recordWatchCycle(_ outcome: [String: Any]) { lastWatchCycle = outcome }

    /// What `status` prints for change detection when the detector itself is not to hand.
    public func watchReport() -> [String: Any] {
        var out: [String: Any] = [:]
        if let tier = storedWatchTier() { out["tier"] = tier }
        if !lastWatchCycle.isEmpty { out["lastCycle"] = lastWatchCycle }
        if let stamp = sweepServerTime() { out["sweepServerTime"] = stamp }
        out["lastFullSweep"] = lastFullSweep()
        out["heldDeletions"] = (try? index.heldCount()) ?? 0
        if let set = try? currentRootSet() {
            out["roots"] = set.entries.count
            out["rotationPeriod"] = set.rotationPeriod()
        }
        return out
    }
}
