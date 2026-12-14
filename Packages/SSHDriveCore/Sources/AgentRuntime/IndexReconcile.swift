import Foundation
import AgentCore
import Config
import Index
import SFTP
import Logging
import ProviderCore

/// The index recovery path (docs/design/item-index.md): the health check the agent runs
/// before it serves a location, the restore from `index.sqlite.bak`, and the reconcile
/// walk against the system's replica that runs after either one.
///
/// Everything here is called from `LocationRuntime.start()`, before anything is served.
/// The order is fixed: judge the index, put it back if a backup can, empty it if nothing
/// can, and then walk the replica so that every path the user can still see
/// keeps the identifier the system already holds. The walk is what stops a rebuild from
/// looking like a mass deletion followed by a mass create: the identifiers are the only
/// thing the index held that the server cannot re-supply, and the replica is the only
/// other copy of them.
///
/// **The `meta.reconciling` flag is the contract between the two halves.** `recoverIfNeeded`
/// leaves it set whenever a walk is owed - after any restore, after any rebuild, and after
/// a crash that left it set - and `reconcileAgainstReplica` is the only thing that clears
/// it. So the wiring is: call `recoverIfNeeded`, and then, while the returned writer
/// reports `isReconciling`, call `reconcileAgainstReplica`. Nothing may be enumerated,
/// fetched or answered from the index in between: the extension is stalled on the same
/// flag and the agent answers `.serverUnreachable` for the domain, because
/// an agent serving an empty index would answer `.noSuchItem` and the system would delete
/// the user's files.
enum IndexReconcile {

    // MARK: The three states of an index at start

    /// Which of the three cases a location's index is in.
    enum IndexHealth: String, Sendable {
        /// Opened, and `PRAGMA integrity_check` said "ok".
        case healthy
        /// Opened, but `PRAGMA integrity_check` did not say "ok". The live connection is
        /// usable, so the backup goes in through the online backup API and the file keeps
        /// its inode.
        case corrupt
        /// `IndexWriter(path:)` itself threw. There is no connection to restore into, so
        /// the file and its sidecars are truncated first. A runtime gets here only for a
        /// file SQLite reads as no database at all - a header that is not SQLite's, a
        /// malformed page - which leaves it a writer that never opened
        /// (`IndexWriter(unopenedAt:)`); `probe` reports every open that fails as this.
        case unopenable
    }

    /// The health of an index the caller has already opened. A nil writer, or one that
    /// never opened, is the "cannot open at all" case, which only the caller can observe,
    /// since it is `IndexWriter(path:)` that throws.
    static func health(of writer: IndexWriter?) -> IndexHealth {
        guard let writer, writer.isOpen else { return .unopenable }
        do {
            return try writer.integrityCheck() ? .healthy : .corrupt
        } catch {
            // A connection that cannot even run `PRAGMA integrity_check` is corrupt for
            // our purposes: it opened, so the truncate path is not needed, but nothing it
            // answers can be trusted.
            return .corrupt
        }
    }

    /// Opens the index and judges it in one step, for a caller that does not already hold
    /// a writer - `sshdrive doctor` and the debug hook.
    static func probe(indexURL: URL) -> (health: IndexHealth, writer: IndexWriter?) {
        do {
            let writer = try IndexWriter(path: indexURL.path)
            return (health(of: writer), writer)
        } catch {
            Log.agent.error(
                "the index at \(indexURL.path, privacy: .public) cannot be opened at all: \(error.localizedDescription, privacy: .public)"
            )
            return (.unopenable, nil)
        }
    }

    // MARK: The report

    /// What one recovery did, for the log line, for `sshdrive status` and for
    /// `sshdrive debug reconcile --json`.
    struct Report: Sendable {
        /// "healthy" | "restored" | "rebuilt" | "resumed" | "reconciled" | "failed".
        /// "resumed" is a start that found the debt of a walk an earlier start's
        /// recovery wrote down and did not take off (`reconcilingMarkerURL`).
        var state: String = "failed"
        var restoredFromBackup: Bool = false
        /// Replica entries visited.
        var walked: Int = 0
        var rowsCreated: Int = 0
        /// Rows whose identifier the replica overruled, because the item was deleted and
        /// re-created after the backup was taken.
        var identifiersAdopted: Int = 0
        var pendingLeftUnversioned: Int = 0
        /// Rows written for files the system holds the content of, which take the walk's
        /// time as their last fetch.
        var downloadedRows: Int = 0
        var pinsRestored: Int = 0
        /// Directories the walk put back in the `viewed` set (`refillViewedRoots`).
        var viewedRestored: Int = 0
        var seconds: Double = 0
        /// "deadline" | "item cap" | nil.
        var hitLimit: String?
        var errors: [String] = []

        var asJSON: [String: Any] {
            var out: [String: Any] = [
                "state": state,
                "restoredFromBackup": restoredFromBackup,
                "walked": walked,
                "rowsCreated": rowsCreated,
                "identifiersAdopted": identifiersAdopted,
                "pendingLeftUnversioned": pendingLeftUnversioned,
                "downloadedRows": downloadedRows,
                "pinsRestored": pinsRestored,
                "viewedRestored": viewedRestored,
                "seconds": seconds,
            ]
            if let hitLimit { out["hitLimit"] = hitLimit }
            if !errors.isEmpty { out["errors"] = errors }
            return out
        }
    }

    /// The `index` line of `status`: what the location's start did to the index and what
    /// the walk after it did, for as long as the runtime lives. Nil for a start that found
    /// the index sound and owed no walk, which is every ordinary one. A recovery that
    /// failed leaves no runtime: the location reads `not started`, with the start's error
    /// as its last error (`DomainManager.startFailure`).
    static func statusLine(start: Report?, walk: Report?) -> String? {
        var parts: [String] = []
        switch (start?.state, start?.restoredFromBackup) {
        case ("restored", _):
            parts.append("restored from its backup when the location started")
        case ("rebuilt", true):
            parts.append("emptied and restored from its backup when the location started")
        case ("rebuilt", _):
            parts.append("emptied when the location started, with no backup it could restore")
        case ("resumed", _):
            parts.append(
                "a recovery an earlier start began had not finished when the location started")
        default:
            break
        }
        if let walk {
            if walk.state == "reconciled" {
                parts.append(
                    "reconciled against the replica: \(walk.walked) entries walked, "
                        + "\(walk.rowsCreated) rows created, "
                        + "\(walk.identifiersAdopted) identifiers adopted"
                        + (walk.hitLimit.map { ", stopped at its \($0)" } ?? ""))
            } else {
                parts.append(
                    "the walk against the replica did not finish"
                        + (walk.errors.first.map { ": \($0)" } ?? ""))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// How long the agent waits for the extension to close its reader before truncating.
    /// It must not wait for ever: an extension that is not running cannot be waiting on
    /// anything, and there is no reply from a process that does not exist.
    static let readerCloseSeconds: Double = 20

    // MARK: 1 and 2 - the health check and the restore

    /// Called from `LocationRuntime.start()`, before anything is served.
    ///
    /// `writer` may be nil when the database could not be opened at all; in that case
    /// `reopen` is called to get a fresh one after the truncate.
    ///
    /// Returns the writer the caller should go on using - the same one on the restore
    /// path, since a restore never replaces the file, and a fresh one on the truncate
    /// path - and a report. **The caller must then run `reconcileAgainstReplica` while
    /// the returned writer reports `isReconciling`**: this call sets that flag whenever a
    /// walk is owed and never clears it.
    ///
    /// A nil writer back means the location must not be served: the file could not be
    /// emptied and opened again, or the walk could not be recorded as owed. The writer
    /// passed in is closed by then, and the caller has no index to serve from. A reader
    /// closed for the truncate stays closed until a start sets the flag.
    ///
    /// The debt of a walk is written down beside the index (`reconcilingMarkerURL`) before
    /// a restore or a truncate touches the database, and taken off only once
    /// `meta.reconciling` is set in what the recovery leaves. A start that finds it owes
    /// the walk whatever the database says: one that emptied the file and could not open
    /// it again, or that died before setting the flag, leaves an empty index that passes
    /// its check, and served without the flag every row missing from it would be answered
    /// `.noSuchItem`. The marker holds the replaced database's anchor sequence, so the
    /// start that finds it can still start the sequence past every anchor the system may
    /// hold.
    ///
    /// It runs on the caller's actor (`isolation`), as the walk does, which in the
    /// agent is the location's runtime: the health check, the restore and the truncate
    /// use the runtime's one `IndexWriter`, whose connection is not safe on two
    /// threads at once. `start()` calls it before the runtime can be reached by
    /// anything else, and the isolation, not that order, is what keeps a call made
    /// meanwhile off the index (`E12`).
    static func recoverIfNeeded(
        locationID: String,
        indexURL: URL,
        backupURL: URL,
        writer: IndexWriter?,
        wasReconciling: Bool,
        closeReader: @escaping @Sendable () async -> Void,
        reopenReader: @Sendable () -> Void,
        reopen: @Sendable () throws -> IndexWriter,
        isolation: isolated (any Actor)? = #isolation
    ) async -> (writer: IndexWriter?, report: Report) {
        let began = BootClocks.uptime()
        var report = Report()
        var live = writer
        let files = FileManager.default
        let haveBackup = files.fileExists(atPath: backupURL.path)
        let marker = reconcilingMarkerURL(for: indexURL)
        let markerOwed = files.fileExists(atPath: marker.path)
        let state = health(of: live)

        if state == .healthy {
            report.state = "healthy"
            if markerOwed {
                // A recovery an earlier start began and did not finish. What it left opens
                // and passes its check - an emptied file opens as a new database - and may
                // hold none of the rows the replica has, so the walk is owed all the same.
                Log.agent.error(
                    "\(locationID, privacy: .public): a recovery an earlier start began did not finish; the walk runs before anything is served"
                )
                report.state = "resumed"
            } else if wasReconciling {
                // The flag outlives a crash: an agent that starts and finds
                // it set redoes the walk before serving anything, because the extension is
                // stalled on that flag and nothing else will clear it. The index itself is
                // sound, so there is nothing to restore - only the walk to finish.
                Log.agent.notice(
                    "\(locationID, privacy: .public): the index is sound but a reconcile was left unfinished; the walk runs again before anything is served"
                )
            }
            if markerOwed, let sound = live {
                // What the earlier start did to the anchors is not known, so the sequence
                // starts again past the one it replaced, as a rebuild's does.
                startSequenceAgain(
                    in: sound, afterReplacing: owedSequence(in: marker), locationID: locationID,
                    report: &report)
            }
            if markerOwed || wasReconciling {
                guard let sound = live,
                    oweTheWalk(on: sound, marker: marker, locationID: locationID, report: &report)
                else {
                    live?.close()
                    report.state = "failed"
                    report.seconds = BootClocks.uptime() - began
                    return (nil, report)
                }
            }
            // A reader the earlier start shut for its truncate comes back now that the flag
            // is set, and reads the flag first.
            if markerOwed { reopenReader() }
            report.seconds = BootClocks.uptime() - began
            return (live, report)
        }

        Log.agent.error(
            "\(locationID, privacy: .public): the index is \(state.rawValue, privacy: .public); recovering from \(haveBackup ? "the backup" : "nothing", privacy: .public)"
        )

        // The system may hold any anchor this database handed out, so whatever replaces it
        // starts its sequence past the highest number it issued. Read here, before a
        // restore copies over it or a truncate empties it; nil when it cannot be read. A
        // marker an earlier start left holds the number it read off the same database,
        // before anything of that start's could have damaged it further.
        let replacedSequence = [
            live.flatMap { try? $0.issuedAnchorSequence() },
            markerOwed ? owedSequence(in: marker) : nil,
        ].compactMap { $0 }.max()

        // The debt goes down beside the index before anything touches the database. A
        // marker that cannot be written stops the recovery here, with the database as it
        // was: the next start finds it corrupt and tries again.
        guard
            files.createFile(
                atPath: marker.path, contents: replacedSequence.map { Data(String($0).utf8) })
        else {
            report.errors.append(
                "\(marker.lastPathComponent) could not be written, so the index was left as it was")
            Log.agent.error(
                "\(locationID, privacy: .public): \(marker.lastPathComponent, privacy: .public) could not be written beside the index; the recovery waits for the next start"
            )
            live?.close()
            report.state = "failed"
            report.seconds = BootClocks.uptime() - began
            return (nil, report)
        }

        // Openable and corrupt: the backup goes in through SQLite's online backup API,
        // into the live database and never over the file, so the inode is stable and the
        // extension's reader keeps reading the file it already has open.
        // No close-and-reopen is needed on this path, which is the whole reason it is a
        // separate one; the flag goes in with the backup's rows instead (`restore`).
        if state == .corrupt, haveBackup, let openable = live {
            if restore(
                backupAt: backupURL, into: openable, locationID: locationID,
                replacedSequence: replacedSequence, report: &report)
            {
                report.state = "restored"
                report.restoredFromBackup = true
                // Then, and also when there is no backup at all, the index is reconciled
                // against the replica before anything is re-enumerated. A backup is a
                // point in the past, so even a clean restore owes the walk.
                guard
                    oweTheWalk(
                        on: openable, marker: marker, locationID: locationID, report: &report)
                else {
                    openable.close()
                    report.state = "failed"
                    report.seconds = BootClocks.uptime() - began
                    return (nil, report)
                }
                report.seconds = BootClocks.uptime() - began
                return (live, report)
            }
        }

        // Everything else empties the file: unopenable, or corrupt with no backup, or
        // corrupt with a backup that did not take. The close comes FIRST and the order is
        // not negotiable - the reader holds the `-shm` mapped, and truncating a mapped
        // file under a live process faults it on its next access.
        await closeReaderBeforeTruncate(closeReader, locationID: locationID)
        // Our own connection is closed too, and explicitly: the caller holds this same
        // writer, so dropping the reference here closes nothing. The connections one
        // process holds on a file share one record of its locks and one mapping of its
        // `-shm`, so the connection opened after the truncate would wait out its busy
        // timeout on the open one's lock, or read the truncated mapping and fault.
        live?.close()
        live = nil

        do {
            try IndexWriter.truncateDatabaseFiles(at: indexURL.path)
            live = try reopen()
        } catch {
            report.errors.append(
                "the index could not be emptied and reopened: \(error.localizedDescription)")
            Log.agent.error(
                "\(locationID, privacy: .public): the index could not be emptied and reopened: \(error.localizedDescription, privacy: .public)"
            )
            // The reader stays shut. Let back in on an emptied file, it would read what the
            // next start creates there before that start sets the flag, and answer
            // `.noSuchItem` for every row the replica has; the start that finishes the
            // recovery lets it back in.
            report.state = "failed"
            report.seconds = BootClocks.uptime() - began
            return (nil, report)
        }

        var restored = false
        if haveBackup, let fresh = live {
            if restore(
                backupAt: backupURL, into: fresh, locationID: locationID,
                replacedSequence: replacedSequence, report: &report)
            {
                report.restoredFromBackup = true
                restored = true
            } else {
                // The backup itself is no good. Empty the file a second time rather than
                // leaving half a restored database behind, and let the walk start from
                // nothing.
                fresh.close()
                live = nil
                do {
                    try IndexWriter.truncateDatabaseFiles(at: indexURL.path)
                    live = try reopen()
                } catch {
                    report.errors.append(
                        "the index could not be emptied after a bad backup: \(error.localizedDescription)"
                    )
                    report.state = "failed"
                    report.seconds = BootClocks.uptime() - began
                    return (nil, report)
                }
            }
        }

        if !restored, let empty = live {
            // An emptied file starts its sequence again at 0, and the walk and the first
            // sweep write their anchors from there; so it starts past the replaced one as
            // a restore does, with one fresh row beyond every anchor the system can hold.
            startSequenceAgain(
                in: empty, afterReplacing: replacedSequence, locationID: locationID,
                report: &report)
        }

        report.state = "rebuilt"
        // Set before the reader is let back in, so that the first thing it reads off the
        // rebuilt database is the flag that tells it to answer `.serverUnreachable`
        // rather than rows that are not there yet.
        guard let rebuilt = live,
            oweTheWalk(on: rebuilt, marker: marker, locationID: locationID, report: &report)
        else {
            live?.close()
            report.state = "failed"
            report.seconds = BootClocks.uptime() - began
            return (nil, report)
        }
        reopenReader()
        report.seconds = BootClocks.uptime() - began
        return (live, report)
    }

    /// `index.sqlite.reconciling` beside the index: the debt of a walk while the database
    /// cannot hold it (`recoverIfNeeded`). It holds the replaced database's anchor
    /// sequence in decimal, or nothing when that could not be read.
    static func reconcilingMarkerURL(for indexURL: URL) -> URL {
        URL(fileURLWithPath: indexURL.path + ".reconciling")
    }

    /// The anchor sequence a marker holds; nil when it holds none or cannot be read.
    private static func owedSequence(in marker: URL) -> Int64? {
        guard let data = FileManager.default.contents(atPath: marker.path),
            let text = String(data: data, encoding: .utf8)
        else { return nil }
        return Int64(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Starts the anchor sequence past `replaced`, or past the margin when that is nil,
    /// and expires every anchor, so that the fresh row is beyond each one the system can
    /// hold. A failure is reported and the recovery goes on: the walk is still owed.
    private static func startSequenceAgain(
        in writer: IndexWriter, afterReplacing replaced: Int64?, locationID: String,
        report: inout Report
    ) {
        do {
            let start = try writer.startSequence(afterReplacing: replaced)
            try writer.expireAnchors()
            logSequenceStart(start, locationID: locationID)
        } catch {
            report.errors.append(
                "the anchor sequence could not be started past the replaced index's: \(error.localizedDescription)"
            )
        }
    }

    /// Records the walk as owed in the database and then takes the marker off, the flag
    /// now holding the debt. False when the flag is not set afterwards, which leaves the
    /// marker for the next start.
    private static func oweTheWalk(
        on writer: IndexWriter, marker: URL, locationID: String, report: inout Report
    ) -> Bool {
        owe(theWalkOn: writer, locationID: locationID, report: &report)
        guard writer.isReconciling else { return false }
        if FileManager.default.fileExists(atPath: marker.path) {
            do {
                try FileManager.default.removeItem(at: marker)
            } catch {
                // Left behind, it costs the next start one more walk and an expiry of the
                // anchors, and nothing else.
                Log.agent.notice(
                    "\(locationID, privacy: .public): \(marker.lastPathComponent, privacy: .public) could not be removed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        return true
    }

    /// Copies the backup in and expires the anchors it brought with it. False when the
    /// restore threw or when the result still fails `PRAGMA integrity_check`, which is
    /// answered the same way as no backup at all: the reconcile walk, with an empty
    /// index.
    ///
    /// `replacedSequence` is the highest anchor number the database being replaced had
    /// issued, read before anything was copied over it or emptied, or nil when it could
    /// not be read; the restored sequence starts past it.
    private static func restore(
        backupAt backupURL: URL, into writer: IndexWriter, locationID: String,
        replacedSequence: Int64?, report: inout Report
    ) -> Bool {
        let staged = stagedBackupURL(for: backupURL)
        defer { removeDatabaseFiles(at: staged) }
        do {
            // The flag goes in with the backup's rows, in the copy's one transaction. A
            // reader that is not shut reads the rows from the moment the copy commits, and
            // the backup was written with the flag clear: set after the copy, it would
            // leave a moment in which every row created since the backup reads as
            // `.noSuchItem`. So what goes in is a copy of the backup with the flag set.
            try stage(backupAt: backupURL, as: staged)
            // `restore(fromBackupAt:)` bumps `meta.generation` itself - that is the
            // signal that says the contents were replaced wholesale - so
            // the generation is deliberately not bumped a second time here.
            let start = try writer.restore(
                fromBackupAt: staged, replacedSequence: replacedSequence)
            // The anchors that came back are the backup's, and the system may hold one
            // newer than any of them. Expiring them makes the extension answer
            // `.syncAnchorExpired`, which the agent answers with one full sweep and an
            // anchor for every row.
            try writer.expireAnchors()
            guard try writer.integrityCheck() else {
                report.errors.append(
                    "the backup was copied in but the index still fails PRAGMA integrity_check")
                return false
            }
            Log.agent.notice(
                "\(locationID, privacy: .public): restored the index from its backup and expired the anchors"
            )
            logSequenceStart(start, locationID: locationID)
            return true
        } catch {
            report.errors.append(
                "restoring \(backupURL.lastPathComponent) failed: \(error.localizedDescription)")
            Log.agent.error(
                "\(locationID, privacy: .public): restoring the index backup failed: \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }

    /// `index.sqlite.bak.restoring` beside the backup: the copy of it that goes in, with
    /// `meta.reconciling` set.
    static func stagedBackupURL(for backupURL: URL) -> URL {
        URL(fileURLWithPath: backupURL.path + ".restoring")
    }

    /// Copies the backup to `staged` and sets the flag in the copy, leaving the backup as
    /// it was. A copy an earlier start left there is replaced. A backup that cannot be
    /// copied, or whose copy will not take the flag, does not go in.
    private static func stage(backupAt backupURL: URL, as staged: URL) throws {
        removeDatabaseFiles(at: staged)
        try FileManager.default.copyItem(at: backupURL, to: staged)
        let copy = try IndexWriter(path: staged.path)
        defer { copy.close() }
        try copy.setReconciling(true)
    }

    private static func removeDatabaseFiles(at url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }

    /// Says when the replaced sequence could not be read. That start is the one that
    /// leaves a jump of `IndexWriter.unreadSequenceMargin` in the anchor numbers, and
    /// nothing else records why.
    private static func logSequenceStart(
        _ start: IndexWriter.SequenceStart, locationID: String
    ) {
        guard case .pastMargin(let own) = start else { return }
        let from = own == 0 ? "0" : "the backup's \(own)"
        Log.agent.notice(
            "\(locationID, privacy: .public): the anchor sequence of the index being replaced could not be read; anchors start \(IndexWriter.unreadSequenceMargin, privacy: .public) past \(from, privacy: .public), so every anchor the system holds expires"
        )
    }

    /// Asks the extension to close its reader, and gives up waiting rather than blocking
    /// the location's start for ever. An extension that is not running cannot be waiting
    /// on anything, and an instance the system launches between this and the truncate is
    /// covered by the ready check on the agent: a mid-restore agent answers
    /// `indexReady` no, and the instance opens nothing.
    private static func closeReaderBeforeTruncate(
        _ closeReader: @escaping @Sendable () async -> Void, locationID: String
    ) async {
        do {
            try await Deadline.run(
                "asking the extension to close its index reader", seconds: readerCloseSeconds
            ) {
                await closeReader()
            }
        } catch {
            Log.agent.notice(
                "\(locationID, privacy: .public): the extension did not answer the close within \(Int(readerCloseSeconds), privacy: .public) s; truncating anyway, since an extension that is not running cannot be waiting on anything"
            )
        }
    }

    /// Sets `meta.reconciling`, which is how this file tells the caller a walk is owed and
    /// how the extension is told to stall (docs/design/extension.md, docs/design/item-index.md).
    private static func owe(
        theWalkOn writer: IndexWriter?, locationID: String, report: inout Report
    ) {
        guard let writer else { return }
        do {
            try writer.setReconciling(true)
        } catch {
            report.errors.append(
                "meta.reconciling could not be set: \(error.localizedDescription)")
            Log.agent.error(
                "\(locationID, privacy: .public): meta.reconciling could not be set, so the extension will not stall: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    // MARK: 3 - the reconcile walk

    /// The reconcile walk, on its own, for `sshdrive debug reconcile` and for the
    /// crash-recovery path where the index is fine but the flag was left set.
    ///
    /// `meta.reconciling` is set for the whole walk and cleared only at the end, so the
    /// extension's own `item(for:)` and working-set reads stall too: the agent-side stall
    /// alone would leave the extension answering from a half-built index, and a row that
    /// is not there yet reads as `.noSuchItem`, which deletes the file.
    ///
    /// The mount is walked with `readdir` and `lstat` only. Nothing is ever opened: an
    /// open would materialize a dataless file, and a walk of a large location would pull
    /// the whole share down.
    ///
    /// The walk runs on the caller's actor (`isolation`), which in the agent is the
    /// location's runtime. Every change-detection cycle, eviction pass, upkeep pass and
    /// request uses the runtime's one `IndexWriter` as well, and neither its connection
    /// nor its statement cache may be used from two threads at once. A `nonisolated`
    /// async function runs on the global executor whoever calls it, so without the
    /// parameter the walk would use the writer beside them. With it, nothing else on the
    /// runtime runs between the walk's own waits for the system (`E12`).
    ///
    /// `now` is the wall-clock time a row written for a file the system holds the content
    /// of takes as its last fetch.
    static func reconcileAgainstReplica(
        locationID: String,
        writer: IndexWriter,
        permissions: PermissionsMode,
        identity: ServerIdentity,
        replica: any ReplicaControlling,
        container: GroupContainer,
        now: Double,
        deadline: TimeInterval = 300,
        itemCap: Int = 500_000,
        isolation: isolated (any Actor)? = #isolation
    ) async -> Report {
        let began = BootClocks.uptime()
        // On uptime, so a step of the wall clock neither cuts the walk short nor lets it
        // stall every call for longer than the deadline.
        let expiry = began + deadline
        var report = Report()

        // Set first and cleared last. A walk the runtime runs is one the flag owes, so it
        // is already set; setting it again means the walk never runs without it.
        do {
            try writer.setReconciling(true)
        } catch {
            report.errors.append(
                "meta.reconciling could not be set: \(error.localizedDescription)")
        }

        guard let mount = await mountURL(locationID: locationID, replica: replica) else {
            // The flag is deliberately left SET. There is no safe way to serve an index
            // that may be empty while the replica still holds the user's files: every
            // missing row would be answered `.noSuchItem` and the file would go. The walk
            // stays owed, and the location stalled, until a later walk can resolve the
            // mount: the next start, or `sshdrive debug reconcile` once the domain is back.
            report.errors.append(
                "the mount under ~/Library/CloudStorage could not be resolved, so the walk did not run; the domain stays stalled on meta.reconciling"
            )
            Log.agent.error(
                "\(locationID, privacy: .public): no user-visible URL for the domain root, so the reconcile walk cannot run"
            )
            report.seconds = BootClocks.uptime() - began
            return report
        }

        // The pending exception. An item the system lists here as waiting for an upload
        // holds a pending edit in its replica file, so its size and mtime are the edit's
        // and not the server's: its content version is left empty and comes back through
        // its own `modifyItem`. A download the set lists (`MQ-086`) holds the server's
        // size and mtime like any other replica file and is versioned like one. A nil
        // answer means there was no manager to ask, which is "no news", never "no
        // pending items", and the safe reading of no news here is to treat nothing as
        // pending rather than to leave every version empty.
        let pending = Set(
            (await replica.pendingItems(locationID: locationID) ?? [])
                .filter(\.awaitsUpload).map(\.identifier))

        // The files the system holds the content of. The index has no record of when each
        // was fetched, and a row without a last fetch is measured from its mtime alone, so
        // an old file would go at the first eviction pass after the walk: each takes the
        // walk's time instead and stays one more TTL (`E19`). Only these, because `status`
        // reads a last fetch as content held when the system has not answered. A nil
        // answer gives none of them one.
        let downloaded = Set(await replica.materializedIdentifiers(locationID: locationID) ?? [])

        let rootRow: IndexItem
        do {
            // The root's real mode, owner and identity come from the first connection
            // (`applyConnection` refreshes the row); the replica cannot report the
            // server's, so the defaults stand until then.
            rootRow = try writer.ensureRoot()
        } catch {
            report.errors.append("the root row could not be created: \(error.localizedDescription)")
            report.seconds = BootClocks.uptime() - began
            return report
        }

        // Every derived field goes through `RowBuilder`, exactly as `LocationRuntime.makeRow`
        // does, so that no capability, attribute or symlink rule is written twice. There
        // is no server on this path and therefore no root spelling to measure a symlink
        // against: the target read from the replica is already the Mac-side one the
        // symlink policy wrote, and "/" makes the lexical check judge it on its own
        // merits.
        let rows = RowBuilder(
            permissions: permissions, identity: identity,
            roots: SymlinkPolicy.Roots(canonical: "/"))

        var stack: [(url: URL, path: RelativePath, parent: IndexItem)] = [
            (mount, .root, rootRow)
        ]
        // The directories the replica holds a listing for, in the order the walk read them:
        // the root, which the system lists as soon as the domain is added, and every other
        // one with an entry in it.
        var listed: [RelativePath] = []

        while let directory = stack.popLast() {
            if BootClocks.uptime() >= expiry {
                report.hitLimit = "deadline"
                break
            }

            guard
                let read = await readMountDirectory(
                    directory.url, path: directory.path, locationID: locationID,
                    identity: identity, replica: replica, expiry: expiry, itemCap: itemCap,
                    report: &report)
            else { continue }
            if directory.path.isRoot || read.hadEntries { listed.append(directory.path) }
            let resolved = read.entries

            // Pass two: one transaction for the directory, which is what every multi-row
            // change takes.
            do {
                let descend: [(url: URL, path: RelativePath, parent: IndexItem)] =
                    try writer.batch {
                        var next: [(url: URL, path: RelativePath, parent: IndexItem)] = []
                        for item in resolved {
                            let existing = try writer.item(path: item.path.bytes)
                            if let existing, existing.identifier == item.identifier {
                                // The row is already keyed by the identifier the system
                                // holds. The walk creates rows only for a path without
                                // one: rewriting this would throw away the xattrs and the
                                // pin marker only the index has, and move its versions
                                // for nothing.
                                if item.attributes.type == .directory {
                                    next.append((item.url, item.path, existing))
                                }
                                continue
                            }
                            if let existing {
                                // A different identifier means the item was deleted and
                                // re-created after the backup was taken. The replica's
                                // identifier wins, since that is what the user's file is
                                // keyed by, and the old row's pin marker and xattrs go
                                // with the old identifier as they would for any deletion -
                                // which is exactly what `delete` does, deletion anchor
                                // included.
                                try writer.delete(identifier: existing.identifier)
                                report.identifiersAdopted += 1
                            }

                            // `existing: nil` is what gives the row generation 0, and
                            // with it the content version `"\(size)-\(mtime)-0"` the
                            // system already holds for an item whose generation never
                            // moved. That item is therefore not re-fetched.
                            var row = rows.build(
                                path: item.path,
                                attributes: item.attributes,
                                parent: directory.parent,
                                existing: nil,
                                hidden: item.isDSStore ? RowBuilder.hiddenLocalOnly : nil
                            ).row
                            row.identifier = item.identifier

                            if pending.contains(item.identifier) {
                                // The pending exception: the replica file
                                // holds the edit, so its size and mtime are the edit's,
                                // not the server's. An empty version comes back through
                                // the item's own `modifyItem`, whose post-upload `lstat`
                                // sets it.
                                row.contentVersion = ""
                                RowBuilder.restamp(&row)
                                report.pendingLeftUnversioned += 1
                            }
                            if item.attributes.type == .file,
                                downloaded.contains(item.identifier)
                            {
                                row.lastFetch = now
                                report.downloadedRows += 1
                            }

                            try writer.upsert(row)
                            // The walk's rows travel through the working set once the
                            // flag is cleared and the caller signals the enumerator.
                            try writer.appendAnchor(identifier: row.identifier, kind: .modified)
                            report.rowsCreated += 1

                            if item.attributes.type == .directory {
                                next.append((item.url, item.path, row))
                            }
                        }
                        return next
                    }
                stack.append(contentsOf: descend)
            } catch {
                report.errors.append(
                    "writing the rows for \(directory.path.description) failed: \(error.localizedDescription)"
                )
            }

            if report.hitLimit != nil { break }
        }

        restorePins(
            locationID: locationID, container: container, writer: writer, report: &report)
        refillViewedRoots(listed, writer: writer, report: &report)

        if let limit = report.hitLimit {
            // A walk that stopped early has left paths without rows, and those will be
            // minted fresh on the next enumeration - a delete plus a create for each, as
            // far as the system is concerned. That is bad, but a domain stalled for ever
            // on `meta.reconciling` is worse: nothing else would ever clear it. So the
            // flag comes off and the limit is reported loudly instead.
            Log.agent.error(
                "\(locationID, privacy: .public): the reconcile walk hit its \(limit, privacy: .public) after \(report.walked, privacy: .public) entries; paths it never reached will be re-identified on their next enumeration"
            )
        }

        do {
            try writer.setReconciling(false)
            report.state = "reconciled"
        } catch {
            report.errors.append(
                "meta.reconciling could not be cleared: \(error.localizedDescription)")
            Log.agent.error(
                "\(locationID, privacy: .public): meta.reconciling could not be cleared, so the domain stays stalled: \(error.localizedDescription, privacy: .public)"
            )
        }

        report.seconds = BootClocks.uptime() - began
        Log.agent.notice(
            "\(locationID, privacy: .public): reconcile walked \(report.walked, privacy: .public) replica entries, created \(report.rowsCreated, privacy: .public) rows, adopted \(report.identifiersAdopted, privacy: .public) identifiers, left \(report.pendingLeftUnversioned, privacy: .public) pending items unversioned, gave \(report.downloadedRows, privacy: .public) downloaded files the walk's time as their last fetch, restored \(report.pinsRestored, privacy: .public) pin markers and \(report.viewedRestored, privacy: .public) viewed directories in \(Int(report.seconds), privacy: .public) s"
        )
        return report
    }

    /// Puts the directories the walk found listed in the replica back in the `viewed` set.
    ///
    /// The viewed set is kept in the index and nowhere else, and a folder is enumerated once
    /// ever, so an index rebuilt without it would never again watch a folder the user had
    /// opened. A directory the replica holds a listing for has been enumerated, which is
    /// what `viewed` means. They join shallowest first, into the room the 256-entry cap has
    /// left, and none a recursive pin watch already covers: the walk evicts nothing, so a
    /// viewed set restored from the backup keeps its order. The deepest joins first, which
    /// makes the shallowest the most recently seen and the last the cap evicts.
    private static func refillViewedRoots(
        _ listed: [RelativePath], writer: IndexWriter, report: inout Report
    ) {
        do {
            let viewed = Set(
                try writer.roots().filter { $0.reason == RootReason.viewed.rawValue }.map(\.path))
            let room = RootSet.viewedCap - viewed.count
            guard room > 0 else { return }
            let pins = try LocationRuntime.rootSet(
                from: [], markers: PinMarkerSet(rows: try writer.pinMarkerRows()),
                isDirectory: { path in
                    try path.isEmpty || writer.item(path: path)?.type == "directory"
                })
            let joining = listed.enumerated()
                .filter { !viewed.contains($0.element.bytes) && !pins.isUnderPinRoot($0.element.bytes) }
                .sorted {
                    ($0.element.components.count, $0.offset) < ($1.element.components.count, $1.offset)
                }
                .prefix(room)
                .map(\.element.bytes)
            try writer.batch {
                for path in joining.reversed() {
                    try writer.addRoot(path: path, reason: RootReason.viewed.rawValue)
                }
            }
            report.viewedRestored = joining.count
        } catch {
            report.errors.append(
                "the viewed directories could not be put back: \(error.localizedDescription)")
        }
    }

    // MARK: 4 - the walk after an anchor expiry

    /// What the walk after an anchor expiry did, for its log line.
    struct ExpiryWalkReport: Sendable {
        /// Replica entries visited.
        var walked = 0
        /// Items without a row, anchored so the working set reports them deleted.
        var anchored = 0
        /// Items without a row that the pending set lists, left alone.
        var pending = 0
        /// "deadline" | "item cap" | nil.
        var hitLimit: String?
        var errors: [String] = []
        var seconds: Double = 0
    }

    /// After an expiry of the working-set anchor, anchors every item the system holds in
    /// the mount and the index does not, so the working set reports each one deleted
    /// (`A13`).
    ///
    /// The system learns of a deletion only from the anchor written with it. An expired
    /// anchor is one pruned before the system read it, and the fresh anchor it is handed
    /// starts after every anchor that is left, so a deletion among the ones it never read
    /// reaches it no other way: the row is gone, so no listing or sweep names it and the
    /// re-anchor has nothing to anchor, and the item would stay in Finder.
    ///
    /// The walk reads the mount as the reconcile walk does, and goes down only into
    /// directories the index holds, since a directory without a row goes with everything
    /// in it. It writes `modified` anchors, which the working set reports as a deletion for
    /// as long as no row has the identifier, so a row that comes back before the system
    /// reads one is reported as the item it is. It writes nothing else and leaves
    /// `meta.reconciling` alone, and it anchors nothing while the flag is set, when a
    /// missing row means a rebuild that has not reached it.
    ///
    /// It leaves alone an item the pending set lists, read before the walk and again after
    /// it, because a new file waiting for its `createItem` has no row yet and reporting it
    /// deleted would take it from the user; a `.DS_Store`, which the system keeps in the
    /// mount and never gives the extension (`MQ-046`); and everything, when the pending set
    /// cannot be read. Each identifier is looked up again in the transaction that anchors
    /// it, so a `createItem` that finished during the walk is not anchored.
    static func anchorItemsWithoutRows(
        locationID: String,
        writer: IndexWriter,
        replica: any ReplicaControlling,
        deadline: TimeInterval = 300,
        itemCap: Int = 500_000,
        isolation: isolated (any Actor)? = #isolation
    ) async -> ExpiryWalkReport {
        let began = BootClocks.uptime()
        let expiry = began + deadline
        var walk = Report()
        var result = ExpiryWalkReport()
        var candidates: [String] = []

        func finished() -> ExpiryWalkReport {
            var out = result
            out.walked = walk.walked
            out.hitLimit = walk.hitLimit
            out.errors = walk.errors + result.errors
            out.seconds = BootClocks.uptime() - began
            return out
        }

        guard !writer.isReconciling else {
            result.errors.append("meta.reconciling is set, so the walk did not run")
            return finished()
        }
        guard let before = await replica.pendingItems(locationID: locationID) else {
            result.errors.append("the pending set could not be read, so the walk did not run")
            return finished()
        }
        var pending = Set(before.map(\.identifier))
        guard let mount = await mountURL(locationID: locationID, replica: replica) else {
            result.errors.append(
                "the mount under ~/Library/CloudStorage could not be resolved, so the walk did not run"
            )
            return finished()
        }

        var stack: [(url: URL, path: RelativePath)] = [(mount, .root)]
        while let directory = stack.popLast() {
            if BootClocks.uptime() >= expiry {
                walk.hitLimit = "deadline"
                break
            }
            guard
                let read = await readMountDirectory(
                    directory.url, path: directory.path, locationID: locationID,
                    identity: .unknown, replica: replica, expiry: expiry, itemCap: itemCap,
                    report: &walk)
            else { continue }
            for entry in read.entries where !entry.isDSStore {
                let row: IndexItem?
                do {
                    row = try writer.item(identifier: entry.identifier)
                } catch {
                    walk.errors.append(
                        "reading the row for \(entry.path.description) failed: \(error.localizedDescription)"
                    )
                    continue
                }
                if row != nil {
                    if entry.attributes.type == .directory {
                        stack.append((entry.url, entry.path))
                    }
                } else if pending.contains(entry.identifier) {
                    result.pending += 1
                } else {
                    candidates.append(entry.identifier)
                }
            }
            if walk.hitLimit != nil { break }
        }

        guard let after = await replica.pendingItems(locationID: locationID) else {
            result.errors.append("the pending set could not be read again, so nothing was anchored")
            return finished()
        }
        pending.formUnion(after.map(\.identifier))
        do {
            try writer.batch {
                guard !writer.isReconciling else {
                    result.errors.append("meta.reconciling was set during the walk, so nothing was anchored")
                    return
                }
                for identifier in candidates {
                    if pending.contains(identifier) {
                        result.pending += 1
                        continue
                    }
                    guard try writer.item(identifier: identifier) == nil else { continue }
                    try writer.appendAnchor(identifier: identifier, kind: .modified)
                    result.anchored += 1
                }
            }
        } catch {
            result.anchored = 0
            result.errors.append("writing the anchors failed: \(error.localizedDescription)")
        }
        return finished()
    }

    // MARK: The replica

    /// One directory of the mount, read as every walk of it reads one: `readdir`, then for
    /// each entry one `lstat` and one question to the system, and never an open, which would
    /// materialize a dataless file. An entry the `RelativePath` chokepoint rejects, an upload
    /// temporary and a socket, FIFO or device node are left out. Nil when the directory cannot
    /// be listed; `hadEntries` is whether it held any entry at all. A walk that reaches its
    /// deadline or its item cap stops part-way, with `report.hitLimit` saying which.
    private static func readMountDirectory(
        _ url: URL, path: RelativePath, locationID: String, identity: ServerIdentity,
        replica: any ReplicaControlling, expiry: Double, itemCap: Int, report: inout Report,
        isolation: isolated (any Actor)? = #isolation
    ) async -> (entries: [ResolvedEntry], hadEntries: Bool)? {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: url,
                // `.isSymbolicLinkKey` is the "do not descend" guard: a walk that
                // followed a link would leave the mount, and a link to an ancestor
                // would not terminate. `.skipsHiddenFiles` is deliberately NOT set -
                // a dotfile has a row like anything else.
                includingPropertiesForKeys: [.isSymbolicLinkKey],
                options: [])
        } catch {
            report.errors.append(
                "listing \(path.description) failed: \(error.localizedDescription)")
            return nil
        }

        // Pass one, off the database: one `lstat` and one question to the system per
        // entry. Both are slow enough that holding a write transaction across them
        // would keep the index locked for the whole directory.
        var resolved: [ResolvedEntry] = []
        for entry in entries {
            if BootClocks.uptime() >= expiry {
                report.hitLimit = "deadline"
                break
            }
            if report.walked >= itemCap {
                report.hitLimit = "item cap"
                break
            }
            report.walked += 1

            let name = entry.lastPathComponent
            let nameBytes = Data(name.utf8)
            guard let childPath = try? path.appending(component: nameBytes) else {
                // The `RelativePath` chokepoint has the last word on what can be a path
                // component. A name it rejects can never be addressed, so it gets no row.
                continue
            }
            if NameVisibility.isUploadTemporary(nameBytes) { continue }

            // `Foundation.stat`, because the bare name is also the function.
            var buffer = Foundation.stat()
            guard lstat(entry.path, &buffer) == 0 else {
                report.errors.append(
                    "lstat \(childPath.description) failed: \(String(cString: strerror(errno)))")
                continue
            }
            let type = fileType(of: buffer)
            // Sockets, FIFOs and device nodes are never enumerated and never get a
            // row. Nothing in the replica should be one.
            guard type != .other else { continue }

            let isSymbolicLink = type == .symlink
            guard
                let identifier = await replicaIdentifier(
                    at: entry, locationID: locationID, expiry: expiry, replica: replica)
            else {
                report.errors.append(
                    "the system has no identifier for \(childPath.description)")
                continue
            }

            // `readlink`, not `open`: reading a link's target never materializes
            // anything, and the target the replica holds is the Mac-side string the
            // symlink policy already rewrote. `link_target` is set from the replica
            // only when the entry really is a link.
            var target: String?
            if isSymbolicLink {
                target = try? FileManager.default.destinationOfSymbolicLink(
                    atPath: entry.path)
            }

            resolved.append(
                ResolvedEntry(
                    url: entry,
                    path: childPath,
                    identifier: identifier,
                    attributes: attributes(
                        from: buffer, type: type, identity: identity, symlinkTarget: target),
                    isDSStore: NameVisibility.isDSStore(nameBytes)))
        }
        return (resolved, !entries.isEmpty)
    }

    /// One replica entry, resolved off the database.
    private struct ResolvedEntry {
        var url: URL
        var path: RelativePath
        var identifier: String
        var attributes: SFTPFileAttributes
        var isDSStore: Bool
    }

    /// The mount under `~/Library/CloudStorage`, which is the only place the walk reads.
    private static func mountURL(
        locationID: String, replica: any ReplicaControlling
    ) async -> URL? {
        try? await Deadline.run("asking for the domain's user-visible URL") {
            try await replica.userVisibleURL(
                locationID: locationID,
                identifier: ProviderItemIdentifier.rootContainer.rawValue)
        }
    }

    /// The identifier the system already knows for one replica path, which is the whole
    /// point of the walk. Under a deadline of its own, like every other call the agent
    /// makes into File Provider, and never longer than the walk's own, whose `expiry` is
    /// on uptime.
    private static func replicaIdentifier(
        at url: URL, locationID: String, expiry: Double, replica: any ReplicaControlling
    ) async -> String? {
        let remaining = min(Deadline.fileProviderSeconds, max(1, expiry - BootClocks.uptime()))
        // A path that answers for another domain is not ours to write a row for. The
        // adapter applies that filter, because it is the only side that sees the domain
        // the system named; it should not be possible under our own mount anyway.
        let outcome: String?? = try? await Deadline.run(
            "asking the system for an identifier", seconds: remaining
        ) {
            await replica.identifierForUserVisibleFile(at: url, locationID: locationID)
        }
        return outcome ?? nil
    }

    // MARK: The lstat

    /// Widened to `UInt32` on both sides, because `st_mode` is a 16-bit `mode_t` while
    /// the `S_IF*` macros arrive from the importer as plain integers.
    private static func fileType(of buffer: Foundation.stat) -> SFTPFileType {
        let format = UInt32(buffer.st_mode) & UInt32(S_IFMT)
        if format == UInt32(S_IFDIR) { return .directory }
        if format == UInt32(S_IFREG) { return .file }
        if format == UInt32(S_IFLNK) { return .symlink }
        return .other
    }

    /// The row's attributes, rebuilt from the replica's `lstat`.
    ///
    /// Size and second-mtime are the values the system was given for the item, dataless
    /// or not, so they are taken verbatim: that is what makes the rebuilt content version
    /// match the one the system holds.
    ///
    /// Everything else is deliberately not the replica's:
    ///
    /// - `mtimeNanoseconds` and `inode` are nil. The columns hold the *server's* values,
    ///   and change detection bumps the generation when either moves while size and mtime
    ///   do not. Writing the Mac's would make the first real `lstat` look like a change
    ///   and re-fetch every file. Nil means "record whatever comes next without
    ///   comparing".
    /// - mode and owner are the connecting account's, not the replica's. Mode, owner and
    ///   the xattr hash are not in the replica, and the metadata version moving for it is
    ///   accepted; the replica's own mode and uid are the Mac's and would derive the
    ///   wrong capabilities, so the item is given the generous reading until the first
    ///   real `lstat` arrives - the same stance taken for an unknown identity.
    private static func attributes(
        from buffer: Foundation.stat, type: SFTPFileType, identity: ServerIdentity,
        symlinkTarget: String?
    ) -> SFTPFileAttributes {
        let mode: UInt32
        switch type {
        case .directory: mode = 0o755
        case .symlink: mode = 0o777
        default: mode = 0o644
        }
        return SFTPFileAttributes(
            type: type,
            size: Int64(buffer.st_size),
            mtime: Int64(StatTimes.modificationSeconds(of: buffer)),
            mode: mode,
            uid: identity.uid ?? 0,
            gid: identity.gid ?? 0,
            mtimeNanoseconds: nil,
            inode: nil,
            symlinkTarget: symlinkTarget)
    }

    // MARK: pins.json

    /// Pin markers are one of the two things the walk cannot recover from the replica,
    /// and `pins.json` beside the index is the copy that brings them back.
    /// `LocationRuntime.writePinsSidecar` writes it on every pin change; this reads it
    /// defensively and does nothing at all if it is missing or unparseable, because an
    /// index rebuilt on an older install may have no sidecar at all.
    private static func restorePins(
        locationID: String, container: GroupContainer, writer: IndexWriter,
        report: inout Report
    ) {
        guard let url = try? container.pinsURL(locationID: locationID),
            let data = try? Data(contentsOf: url)
        else { return }
        guard let markers = parsePins(data), !markers.isEmpty else {
            Log.agent.notice(
                "\(locationID, privacy: .public): pins.json is present but says nothing this build understands; the walk leaves every marker clear"
            )
            return
        }
        for (pathString, marker) in markers {
            guard marker != 0, let path = try? LocationRuntime.pinPath(pathString) else { continue }
            do {
                guard var row = try writer.item(path: path.bytes) else {
                    // A marker on a path that has gone vanishes with it.
                    continue
                }
                row.pinState = marker
                row.kept = marker == 1
                // A row that waits for its path after a server move takes the marker and
                // nothing else, and no anchor: the system has never been told of it.
                if row.hidden == RowBuilder.hiddenAwaitingPath {
                    try writer.upsert(row)
                    report.pinsRestored += 1
                    continue
                }
                // The same bit `setPinState` moves: it is the eager content policy, not
                // the capability, that refuses an eviction, but the bit is part of the
                // metadata version and has to agree with the marker.
                row.capabilities =
                    row.kept
                    ? row.capabilities & ~Int64(ProviderCapabilities.allowsEvicting.rawValue)
                    : row.capabilities | Int64(ProviderCapabilities.allowsEvicting.rawValue)
                RowBuilder.restamp(&row)
                try writer.upsert(row)
                try writer.appendAnchor(identifier: row.identifier, kind: .modified)
                // Nothing is written to `roots`: the root set reads the marker itself.
                report.pinsRestored += 1
            } catch {
                report.errors.append(
                    "restoring the pin marker on \(pathString) failed: \(error.localizedDescription)")
            }
        }
        // The markers are back; the *effect* of them is not. Every row under a restored
        // pin inherits its kept state (docs/design/pinning.md), and a rebuilt row is
        // written before the marker above it exists, so the whole tree is re-derived here
        // rather than left disagreeing with the markers it carries.
        reapplyKept(writer: writer, report: &report)
    }

    /// Recomputes `kept` (and the `allowsEvicting` bit and metadata version that follow
    /// from it) on every row, from the markers the index holds. Cheap: no `lstat`, no
    /// network, one pass over the table, and only the rows that disagree are written.
    private static func reapplyKept(writer: IndexWriter, report: inout Report) {
        guard let markerRows = try? writer.pinMarkerRows(), !markerRows.isEmpty else { return }
        let markers = PinMarkerSet(rows: markerRows)
        do {
            try writer.batch {
                // A row that waits for its path is never given an anchor.
                for var row in try writer.allItems()
                where row.hidden != RowBuilder.hiddenAwaitingPath {
                    let kept = markers.isKept(row.path)
                    guard kept != row.kept else { continue }
                    row.kept = kept
                    row.capabilities =
                        kept
                        ? row.capabilities & ~Int64(ProviderCapabilities.allowsEvicting.rawValue)
                        : row.capabilities | Int64(ProviderCapabilities.allowsEvicting.rawValue)
                    RowBuilder.restamp(&row)
                    try writer.upsert(row)
                    try writer.appendAnchor(identifier: row.identifier, kind: .modified)
                }
            }
        } catch {
            report.errors.append("re-deriving the kept state failed: \(error.localizedDescription)")
        }
    }

    /// Reads whatever shape `pins.json` turns out to have. Three are accepted and
    /// anything else is ignored: a list of objects, an object with that list under
    /// `pins`, and a plain path-to-marker map. A marker is `1` pinned, `-1` excluded, `0`
    /// inherit, as the `pin_state` column spells them, or the words themselves.
    private static func parsePins(_ data: Data) -> [(path: String, marker: Int64)]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var out: [(path: String, marker: Int64)] = []

        func marker(_ value: Any) -> Int64? {
            if let number = value as? NSNumber { return number.int64Value }
            guard let text = value as? String else { return nil }
            switch text {
            case "pinned", "pin", "keep": return 1
            case "excluded", "exclude": return -1
            case "inherit", "none", "unset": return 0
            default: return Int64(text)
            }
        }

        func absorb(_ entry: [String: Any]) {
            guard
                let path = ["path", "remotePath", "remote_path"]
                    .compactMap({ entry[$0] as? String }).first
            else { return }
            guard
                let value = ["state", "pinState", "pin_state", "marker"]
                    .compactMap({ entry[$0] }).first, let found = marker(value)
            else { return }
            out.append((path, found))
        }

        if let array = json as? [[String: Any]] {
            for entry in array { absorb(entry) }
        } else if let object = json as? [String: Any] {
            if let array = (object["pins"] ?? object["markers"]) as? [[String: Any]] {
                for entry in array { absorb(entry) }
            } else {
                for (path, value) in object {
                    if let found = marker(value) { out.append((path, found)) }
                }
            }
        } else {
            return nil
        }
        return out
    }
}
