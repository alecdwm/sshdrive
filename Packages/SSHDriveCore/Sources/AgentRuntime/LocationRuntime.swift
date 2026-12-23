import Foundation
import AgentCore
import ProviderCore
import Config
import Index
import SFTP
import XPCProtocols
import Logging

/// Everything the agent holds for one location: the index it is the only writer of, and
/// the transport it talks to. The transport is either the real SFTP client or
/// `FakeTransport`, behind the same protocol, and nothing here knows which.
///
/// An actor because the index has a single writer by design and because the transport is
/// one too.
public actor LocationRuntime {
    public let location: Location
    /// Every seam this location was made with (docs/design/testing.md):
    /// the replica, the transport launcher and the clock.
    public let environment: AgentEnvironment
    /// Internal rather than private: the change-detection half of this actor lives in
    /// `LocationRuntime+ChangeDetection.swift`, and `private` in Swift is file-scoped even
    /// for an extension of the same type in the same module.
    public var index: IndexWriter
    public let transport: any SFTPTransport
    public let indexURL: URL
    public let backupURL: URL

    /// The read-only WAL reader `sshdrive status` reads this location's index through
    /// (`StatusIndexReader`). `nonisolated`, and deliberately so: reaching it
    /// costs no hop onto this actor, which is the whole point - a report taken while a
    /// listing is writing its rows must neither wait for the listing nor delay it.
    public nonisolated let statusIndex: StatusIndexReader

    /// The last drained `enumeratorForMaterializedItems()` answer, published by whichever
    /// of the change-detection cycle, the TTL eviction pass or the extension's
    /// `materializedItemsDidChange` took it.
    ///
    /// `status` needs the same set for its Cache and Pins lines, and draining it a third
    /// time is a File Provider round trip for an answer one of those three has almost
    /// always just taken. Every *change* to the materialized set arrives as
    /// `materializedItemsDidChange`, which refreshes this, so a fresh entry is the current
    /// set and not merely a recent one; `status` drains for itself when there is none.
    public nonisolated let materialized = MaterializedSnapshot()

    /// The identity the capability probe found. The fake backend reports its own uid and
    /// gid, so the mode-to-capabilities derivation has something real there too.
    private var identity: ServerIdentity

    /// Every derived field of a row, in one place. Rebuilt when the identity or the root
    /// spellings change, since both feed the derivation.
    private var rows: RowBuilder

    /// The server half of a write: the temp-file-plus-rename upload protocol, the
    /// conflict check, the conflict copy, the stale-temp rule and the delete rules. It
    /// owns the transport and the in-flight set; this actor stays the only writer of the
    /// index.
    public var writer: RemoteWriter

    /// The two spellings of the location root a symlink target is measured against
    /// (docs/design/symlinks.md): the canonical one `realpath` returned, and the one the
    /// user typed - or `$HOME` for a default root.
    private var symlinkRoots: SymlinkPolicy.Roots

    /// This install's `<mac8>`, for the upload temp names.
    private let macID: String

    /// The catch-up sweep the agent runs when the extension hands out a fresh working-set
    /// anchor. `sshdrive debug sweep off` turns it off, which is how the system's own
    /// behaviour after `.syncAnchorExpired` is made visible.
    public var catchUpSweepEnabled = true

    /// The transfer scheduler: four transfers at once on the bulk channel, foreground
    /// before background, the pipelined window split between them, and the backlog bounded
    /// by the six-fetch ceiling the system keeps open. It is also what a cancel reaches:
    /// cancelling the extension's `Progress` cancels the transfer's Task and every SFTP
    /// request it has not sent yet.
    public let scheduler: TransferScheduler

    /// What the server let us hold at once, and the sentence `status` shows for it.
    /// `.unrestricted` for a fake location, which has no channels at all.
    public private(set) var channelBudget: ChannelBudget = .unrestricted

    /// Names in the tree that are recorded but never shown, with the reason, for
    /// `status`'s "not shown" list. Keyed by the path bytes.
    public var hiddenReasons: [Data: String] = [:]

    /// The paths the system lists in `enumeratorForPendingItems()`, refreshed at the
    /// start of every change-detection cycle. The mass-deletion guard holds a deletion of
    /// any of them whatever the counts say.
    public var pendingPaths: Set<Data> = []

    /// `sshdrive debug roots <name> --seed N` sets this, and nothing else does: the
    /// system reports none of the seeded directories as materialized, so the ordinary
    /// refresh would undo the seeding on the next cycle.
    public var suppressMaterializedRefresh = false

    /// The re-assert net for pins: the kept files the agent has *seen* materialized in an
    /// earlier `enumeratorForMaterializedItems` pass. A kept file that leaves this set has
    /// turned dataless without our handler having run, and the pin is re-asserted rather
    /// than read as an unpin. Kept files that are dataless because their eager download has
    /// not reached them yet were never in it, which is what "turning" means.
    public var keptAndMaterialized: Set<String> = []
    /// How many times that has happened, for `status` ("3 kept files were evicted outside
    /// SSH Drive and re-downloaded").
    public var keptEvictedOutside = 0
    /// A `pins.json` write that failed, while every write since has failed too: the error,
    /// and the wall-clock time of the first failure. `status` shows it, and every eviction
    /// pass writes the file again until a write succeeds (`retryPinsSidecar`).
    public var pinsSidecarFailure: (error: String, since: Double)?

    /// The change-detection tier ladder for this location, owned by `ChangeDetector` and
    /// kept here so `status` can answer for a location whose detector is not running.
    public var watchState: ChangeDetectionLadder?
    /// The last cycle's outcome, for `status`: when, which tier, how long, what it found.
    public var lastWatchCycle: [String: Any] = [:]

    // MARK: Debug faults and transfer accounting

    /// `sshdrive debug fault <name> --writes on`: every create/modify fails
    /// `.serverUnreachable`, so an edit made in the mount stays in the system's pending
    /// set. That is how an item with pending changes is produced on purpose.
    private var writesFail = false

    /// `sshdrive debug fault <name> --fetch-delay MS`: hold each `fetchContents` open for
    /// this long. A fake-backed fetch is a memory copy and finishes before the next one
    /// starts, so without a delay the measured concurrency is always 1.
    private var fetchDelayMilliseconds = 0

    /// `sshdrive debug fault <name> --version-mismatch on`: `modifyItem` returns an item
    /// whose content and metadata versions are not the ones just written, which is the
    /// case the conflict path rests on. The index keeps the true versions; only the reply
    /// to the system is wrong.
    private var versionMismatch = false

    /// `sshdrive debug fault <name> --collisions on`: every `createItem` fails
    /// `.filenameCollision`. The agent answers a name the server holds with a conflict
    /// copy instead, so this is how to see what Finder draws for the error.
    private var createsCollide = false

    /// `sshdrive debug fault <name> --upload-delay MS`: holds every upload between the
    /// bytes landing in the temp file and the destination `lstat`, which is the conflict
    /// window. Changing the file on the server inside that window produces a **real**
    /// conflict rather than a simulated one.
    private var uploadDelayMilliseconds = 0

    /// `sshdrive debug fault <name> --frozen-metadata on`: `modifyItem` replies with the
    /// metadata version the item had *before* the change, which is what the xattr hash in
    /// the metadata version exists to prevent. This is how to see what it costs.
    private var frozenMetadata = false

    /// `sshdrive debug fault <name> --fetch-error noSuchItem|cannotSynchronize|none`: what
    /// every `fetchContents` answers instead of reading bytes. The mass-deletion guard
    /// needs `.cannotSynchronize` to leave the item in place where `.noSuchItem` would
    /// delete it, and this is how each is exercised.
    private var fetchError: String?

    /// The capability probe as the last connection found it. Kept on the runtime rather
    /// than read off the transport, because there may be no live connection at all:
    /// `status` on an offline location still has to print what the server was.
    public var serverProbeResult: ServerProbe.Result?
    /// The connection `applyConnection` last ran to the end for. Weak, so a connection
    /// that has gone can never be mistaken for a new one at the same address.
    private weak var appliedConnection: AnyObject?

    /// Index recovery: what `IndexReconcile` found and did at start, and what the replica
    /// walk after it did. The walk needs the File Provider domain to exist, so it runs after
    /// `add(domain)` rather than inside `start()`. Its report is kept beside the start's and
    /// never over it: the start's is the one that says the index was restored or rebuilt.
    /// The walk is owed for as long as `meta.reconciling` is set, and only a walk that
    /// finishes clears it (`finishReconcileIfOwed`).
    private var startRecovery: IndexReconcile.Report?
    private var walkRecovery: IndexReconcile.Report?
    /// Set for the length of a walk, so that a second one is never started beside it.
    private var walking = false

    /// The start's report, with the last walk's under `walk`.
    public var recoveryReport: [String: Any] {
        var report = startRecovery?.asJSON ?? [:]
        if let walkRecovery { report["walk"] = walkRecovery.asJSON }
        return report
    }

    /// The index's upkeep loop, and when it last pruned the anchors, on the clock that
    /// counts sleep (`LocationRuntime+IndexUpkeep.swift`).
    var upkeepLoop: Task<Void, Never>?
    var lastAnchorPrune: Double?
    /// The backup a pin change has armed, while it waits for its minute.
    var pinBackup: Task<Void, Never>?
    /// A backup that failed, or that a reconcile under way put off: what it was for, and
    /// when the upkeep loop tries it again, on the clock that counts sleep.
    var backupRetry: (reason: String, at: Double)?
    /// The backup being written off the actor (`backupIndex(reason:)`), until it has been.
    var backupWrite: Task<Bool, Never>?
    /// The backups this run of the agent has written, by what asked for them.
    public internal(set) var backupsTaken: [String: Int] = [:]

    private var concurrentFetches = 0
    private var peakConcurrentFetches = 0
    private var totalFetches = 0
    /// One entry per fetch: start, end (0 while running) and the path, as seconds of uptime,
    /// so the overlap can be seen rather than inferred from a peak.
    private var fetchTimeline: [(path: String, start: Double, end: Double)] = []

    public init(
        location: Location, transport: any SFTPTransport, indexURL: URL, backupURL: URL,
        macID: String = "00000000",
        environment: AgentEnvironment = .unconfigured
    ) throws {
        self.location = location
        self.environment = environment
        self.transport = transport
        self.indexURL = indexURL
        self.backupURL = backupURL
        self.statusIndex = StatusIndexReader(locationID: location.id, path: indexURL.path)
        let clock = environment.clock
        do {
            self.index = try IndexWriter(path: indexURL.path, clock: { clock.storedTime() })
        } catch let error as SQLiteConnection.SQLiteError where error.meansTheFileIsNotADatabase {
            // A file SQLite will not read as a database is the recovery's to empty and
            // build again, and the recovery runs in `start()`: the writer it is handed has
            // no connection, which the health check reads as unopenable. Any other error
            // says nothing about what the file holds, and the location does not start
            // until the file opens.
            Log.agent.error(
                "\(location.id, privacy: .public): the index is not a database SQLite can read (\(error.localizedDescription, privacy: .public)); the start empties it and builds it again"
            )
            self.index = IndexWriter(unopenedAt: indexURL.path, clock: { clock.storedTime() })
        }
        self.identity = .unknown
        self.macID = macID
        self.scheduler = TransferScheduler(locationID: location.id)
        // Provisional until `start()` has asked the server where its root really is; a
        // location that never starts never writes, so nothing is judged against it.
        self.symlinkRoots = SymlinkPolicy.Roots(canonical: location.remotePath ?? "/")
        self.rows = RowBuilder(
            permissions: location.permissions, identity: .unknown, roots: self.symlinkRoots)
        self.writer = RemoteWriter(
            locationID: location.id,
            transport: transport,
            options: RemoteWriter.Options(
                macID: macID,
                localHostName: LocationRuntime.localHostName,
                createCheck: location.createCheck))
    }

    /// This Mac's `LocalHostName`, which is what names a conflict copy: it is the Mac's
    /// content that is being set aside, so it is the Mac that signs it.
    /// `ProcessInfo.hostName` is `<LocalHostName>.local` on a Mac with no domain, so the
    /// suffix comes off rather than pulling in SystemConfiguration for one string.
    public static var localHostName: String {
        var name = ProcessInfo.processInfo.hostName
        if name.hasSuffix(".local") { name.removeLast(6) }
        return name.isEmpty ? "this Mac" : name
    }

    public func start() async throws {
        if let fake = transport as? FakeTransport {
            identity = ServerIdentity(
                uid: await fake.serverUID, gid: await fake.serverGID, supplementaryGroups: [])
        }
        // Index recovery, before anything is served: an index that fails its integrity
        // check is restored from `index.sqlite.bak` **into** the live database through the
        // online backup API, and one SQLite cannot open at all is truncated under its own
        // inode after the extension's reader has been asked to close. Either way the flag
        // is left set and the replica walk below is owed. The flag also outlives a crash:
        // an agent that starts and finds it set redoes the walk, since the extension is
        // stalled on that flag and nothing else will clear it. Until the flag is set, the
        // debt is a marker file beside the index, which a crash leaves behind as well.
        let wasReconciling = index.isReconciling
        let indexPath = indexURL.path
        let environment = self.environment
        let statusIndex = self.statusIndex
        let recovery = await IndexReconcile.recoverIfNeeded(
            locationID: location.id,
            indexURL: indexURL,
            backupURL: backupURL,
            writer: index,
            wasReconciling: wasReconciling,
            // Our own status reader closes with the extension's and for the same reason:
            // it holds the `-shm` mapped, and truncating a mapped file under a live
            // process faults it on its next access.
            closeReader: {
                await statusIndex.close()
                await environment.readerPeers.closeReaders()
            },
            reopenReader: {
                Task { await statusIndex.reopen() }
                environment.readerPeers.reopenReaders()
            },
            reopen: { [clock = environment.clock] in
                try IndexWriter(path: indexPath, clock: { clock.storedTime() })
            })
        startRecovery = recovery.report
        walkRecovery = nil
        // No writer back means the index must not be served: the file could not be
        // emptied and opened again, or the walk could not be recorded as owed. The writer
        // this runtime held is closed by then. The location does not start: the next
        // request or command naming it starts it again from the top.
        guard let recovered = recovery.writer else {
            let detail = recovery.report.errors.last ?? "the index could not be recovered"
            throw SSHDriveAgentError.serverUnreachable.asNSError(
                "SSH Drive cannot open this location's index (\(detail)). It tries again on the next request."
            )
        }
        index = recovered
        // `recoverIfNeeded` never clears the flag; the walk is the only thing that does,
        // and the walk needs the domain to exist so the replica can be read. So it runs
        // from `DomainManager` after `add(domain)`, through `finishReconcileIfOwed`.
        if index.isReconciling {
            Log.agent.notice(
                "\(self.location.id, privacy: .public): a reconcile against the replica is owed (\(recovery.report.state, privacy: .public))"
            )
        }
        do {
            try await applyConnection()
        } catch {
            // A location whose server is down still mounts. The domain is added,
            // `item(for:)` and the replica keep working, a save is queued, and the breaker
            // answers every remote call `.serverUnreachable` until it connects - at which
            // point `applyConnection` runs again from the gate's hook. Failing `start()`
            // here instead would leave the location with no domain at all, so a laptop
            // booted on a train would come back with nothing in Finder.
            Log.agent.notice(
                "\(self.location.id, privacy: .public): starting offline (\(error.localizedDescription, privacy: .public)); the domain is served from the replica until the breaker connects"
            )
        }
    }

    /// Everything about a location that can only be known from a live connection: the
    /// identity behind the capability mapping, the channel budget, the two spellings of
    /// the root, and the root row itself.
    ///
    /// Called from `start()` and again from the reconnect sequence for every connection the
    /// gate brings up, because a server can come back with a different `MaxSessions`, a
    /// different `id`, or a root that has moved. The sequence hands over the connection it
    /// is for; without one this reads whatever the gate is holding now.
    ///
    /// The budget and the probe are recorded **before** anything here can fail. A root that
    /// is missing for the moment or a single missed deadline then fails the rest, and the
    /// ladder still decides on what this connection found rather than on the last one's.
    public func applyConnection(_ connection: (any LiveConnection)? = nil) async throws {
        var applying = connection
        if applying == nil { applying = await gateConnection() }
        if let applying { await record(applying) }

        // Both spellings of the root, because on a host where `/home` is a symlink the
        // canonical root is `/var/home/alec` while every absolute link the user ever made
        // says `/home/alec/…`, and checked against the canonical spelling alone all of
        // them would be hidden.
        //
        // This is also the first remote call of the location, so on the `start()` path it
        // is what makes the breaker open its first connection, and only then is there a
        // connection to record.
        let canonical = try await transport.realpath(.root)
        if applying == nil, let connected = await gateConnection() {
            applying = connected
            await record(connected)
        }
        let live = serverProbeResult

        var alternate: String? = nil
        if let typed = location.remotePath, typed.hasPrefix("/") {
            alternate = typed
        } else if let live, !live.home.isEmpty {
            alternate = live.home
        }
        symlinkRoots = SymlinkPolicy.Roots(canonical: canonical, alternate: alternate)
        rows = RowBuilder(
            permissions: location.permissions, identity: identity, roots: symlinkRoots)
        await writer.setOptions(
            RemoteWriter.Options(
                macID: macID,
                localHostName: LocationRuntime.localHostName,
                createCheck: location.createCheck))

        let rootAttributes = try await transport.lstat(.root)
        try index.ensureRoot(
            mode: Int64(rootAttributes.mode),
            uid: Int64(rootAttributes.uid),
            gid: Int64(rootAttributes.gid))
        try refreshRootRow(rootAttributes)

        // The "server free space" figure `status` prints, taken on the connection that is
        // already here. One round trip beside the `realpath` and the `lstat` above, so
        // that `status` never has to make one of its own.
        await refreshFreeSpace()

        if let applying { appliedConnection = applying as AnyObject }

        // The rename-semantics probe runs once, in the location root. Off the start path,
        // because it is five round trips and nothing before the first write needs its
        // answer - `needsPreflight` assumes OpenSSH's refusal until it lands.
        let writer = self.writer
        Task.detached { await writer.probeRenameSemantics() }
    }

    private func gateConnection() async -> (any LiveConnection)? {
        guard let reconnecting = transport as? ReconnectingTransport else { return nil }
        return await reconnecting.gate.currentConnection()
    }

    /// Whether `applyConnection` has already run to the end for this connection, so the
    /// reconnect sequence of the connection `start()` brought up does not pay for the root
    /// row, the free-space figure and the rename probe a second time.
    public func hasApplied(_ connection: any LiveConnection) -> Bool {
        appliedConnection != nil && appliedConnection === (connection as AnyObject)
    }

    private func record(_ connection: any LiveConnection) async {
        channelBudget = connection.budget
        record(probe: connection.probe, on: connection)
        await scheduler.setSharesMetadataChannel(connection.transfersShareMetadataChannel)
    }

    /// The identity comes from one `id` exec channel at connect, and an SFTP-only account -
    /// no shell, or no channel to spare for one - keeps `.unknown`, which is what gives
    /// every item full capabilities.
    ///
    /// A probe that went unanswered says nothing about the account, so the last probe the
    /// server did answer - this runtime's own, or the one `capabilities.json` holds - stays
    /// in force until the re-check on the live connection gets an answer
    /// (docs/design/offline.md). With no answer ever, the unanswered one is all there is.
    ///
    /// The answer in force is handed to the connection too, because what runs on it - the
    /// helper's deployment - reads the probe from the connection.
    private func record(probe: ServerProbe.Result, on connection: any LiveConnection) {
        var applied = probe
        if probe.unanswered {
            if let previous = serverProbeResult, !previous.unanswered {
                applied = previous
            } else if let cached = environment.capabilityCache.lastAnsweredProbe(
                locationID: location.id)
            {
                applied = cached
            }
            if !applied.unanswered { (connection as? SSHBackedTransport)?.adopt(probe: applied) }
        }
        identity = applied.identity
        serverProbeResult = applied
    }

    /// Whether this server's plain `rename` refuses an existing name, as the probe found
    /// it, for `status` and the debug hooks. Nil until the probe has answered.
    public func renameRefusesExistingNames() async -> Bool? { await writer.renameSemantics() }

    /// Runs the rename-semantics probe now, or reports the answer it already has.
    /// `sshdrive debug transport rename-check` is this.
    public func probeRenameSemantics() async -> Bool { await writer.probeRenameSemantics() }

    /// The canonical root the transport resolved, for `sshdrive show` and the debug hooks.
    public func rootDescription() async throws -> String {
        try await transport.realpath(.root)
    }

    /// The canonical-root check every connection makes before it is used (`RootCheck`):
    /// records `resolved` in `meta.remote_root` when the index holds no root, and answers
    /// whether the root still resolves where it was recorded. An index that cannot be
    /// read or written fails the attempt, which the breaker retries: a record that cannot
    /// be read proves nothing either way.
    public func checkRoot(_ resolved: String) throws -> RootCheck.Verdict {
        let verdict = RootCheck.verdict(
            recorded: try index.meta(IndexSchema.MetaKey.remoteRoot), resolved: resolved)
        if verdict == .record { try index.setMeta(IndexSchema.MetaKey.remoteRoot, resolved) }
        return verdict
    }

    /// The live `SSHBackedTransport`, when there is one. A location's transport is a
    /// `ReconnectingTransport` and the connection behind it comes and goes, so everything
    /// that wants the connection itself asks here rather than casting the transport, and
    /// gets nil for "offline" as well as for "fake".
    public func liveConnection() async -> (any LiveConnection)? {
        if let ssh = transport as? any LiveConnection { return ssh }
        if let reconnecting = transport as? ReconnectingTransport {
            return await reconnecting.gate.currentConnection()
        }
        return nil
    }

    private var isRemoteBacked: Bool {
        transport is (any LiveConnection) || transport is ReconnectingTransport
    }

    /// Whether a call made now goes to a connection: the gate holds one, live or not yet
    /// found dead, or the transport has no gate. A gate that holds none dropped its
    /// connection itself - a failed call, the will-sleep message, a lost network path -
    /// and has decided when to reconnect.
    public func holdsConnection() async -> Bool {
        guard isRemoteBacked else { return true }
        return await liveConnection() != nil
    }

    /// `-O exit` on the master and the SFTP channel with it, for a location that is
    /// being unmounted or removed. A fake-backed location has nothing to shut down.
    public func shutdownTransport() async {
        if let reconnecting = transport as? ReconnectingTransport {
            await reconnecting.gate.shutdown()
            return
        }
        if let ssh = transport as? any LiveConnection { await ssh.shutdown() }
    }

    /// Closes the index writer and the status reader, for a runtime `DomainManager` has
    /// dropped or is shutting down. A call in flight can still hold this runtime after the
    /// location's next runtime has opened the index, and the connections one process holds
    /// on a file share one record of its locks and one mapping of its `-shm`: a recovery in
    /// the next runtime that empties the file would wait out its busy timeout on this one's
    /// lock, or fault on the truncated mapping. A call that reaches this runtime afterwards
    /// fails as on a closed connection, never with an answer read off the file.
    public func closeIndex() async {
        index.close()
        await statusIndex.close()
    }

    // MARK: Reading

    /// The path an identifier maps to, or nil when there is no row.
    private func path(for identifier: String) throws -> RelativePath? {
        guard let row = try index.item(identifier: identifier) else { return nil }
        return try RelativePath.fromIndexBytes(row.path)
    }

    /// The agent's answer to an `item(for:)` the extension's reader handed it. While the
    /// index is reconciled it refuses, as it refuses every other call: the reader hands
    /// every call over while `meta.reconciling` is set, and a row the walk has not written
    /// yet must not read as `.noSuchItem`, which makes the system delete the user's file.
    public func snapshot(identifier: String) throws -> SSHDriveItemSnapshot {
        try refuseWhileReconciling()
        guard let row = try index.item(identifier: identifier) else {
            throw SSHDriveAgentError.noSuchItem.asNSError("No row for \(identifier).")
        }
        return LocationRuntime.snapshot(from: row)
    }

    /// Directory listings travel as XPC values, paged for directories with tens of
    /// thousands of entries. One `readdir` and one reconcile produce the whole listing;
    /// the pages are cut from it, so a page token names a listing the agent already holds
    /// and an offset into it, and a second page never re-lists the directory.
    ///
    /// Every page's token is different. The system restarts the enumeration from the
    /// first page when a page hands back the token it was asked with, and a 10,000-entry
    /// folder then never finishes listing: `ls` answers `fts_read: Operation timed out`
    /// (measured on macOS 27.2, 2026-11-24).
    public static let enumerationPageSize = 2_000

    private struct PendingListing {
        let items: [SSHDriveItemSnapshot]
        /// On uptime: the system pages nothing while the Mac sleeps.
        let takenAt: Double
    }

    /// Cut listings, by listing id. Dropped as soon as their last page is handed over,
    /// and after five minutes in case the system abandons an enumeration half way.
    private var pendingListings: [String: PendingListing] = [:]

    /// readdir the mapped path, reconcile with the index, return items. Records the
    /// folder as recently viewed, which puts it in the root set.
    public func enumerateItems(container identifier: String, pageToken: String?) async throws
        -> (items: [SSHDriveItemSnapshot], nextPageToken: String?)
    {
        try refuseWhileReconciling()
        if let pageToken {
            return try continueListing(token: pageToken)
        }
        guard let containerRow = try index.item(identifier: identifier) else {
            throw SSHDriveAgentError.noSuchItem.asNSError("No row for \(identifier).")
        }
        let path = try RelativePath.fromIndexBytes(containerRow.path)
        try index.addRoot(path: path.bytes, reason: "viewed")
        let items = try await reconcile(directory: path, containerRow: containerRow).items
        guard items.count > LocationRuntime.enumerationPageSize else { return (items, nil) }

        let listingID = UUID().uuidString
        expireStaleListings()
        pendingListings[listingID] = PendingListing(
            items: items, takenAt: environment.clock.uptime())
        Log.agent.notice(
            "\(self.location.id, privacy: .public): paging \(items.count, privacy: .public) entries of \(path.description, privacy: .public) in \(LocationRuntime.enumerationPageSize, privacy: .public)s"
        )
        return try continueListing(token: "\(listingID)/0")
    }

    /// A token is `<listing id>/<offset>`. One the agent no longer holds - it expired, or
    /// the agent restarted between pages - is `.pageExpired`, which makes the system start
    /// the listing again. An empty last page would instead tell it the folder ends there.
    private func continueListing(token: String) throws
        -> (items: [SSHDriveItemSnapshot], nextPageToken: String?)
    {
        let parts = token.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let start = Int(parts[1]), start >= 0,
            let listing = pendingListings[parts[0]], start < listing.items.count
        else {
            // `.pageExpired` is `.syncAnchorExpired`'s code; the extension passes an error
            // in the system's own domain through unchanged.
            throw NSError(
                domain: ProviderFailure.syncAnchorExpired.appleErrorDomain,
                code: ProviderFailure.syncAnchorExpired.appleErrorCode,
                userInfo: [NSLocalizedDescriptionKey: "The listing this page belongs to has expired."])
        }
        let end = min(start + LocationRuntime.enumerationPageSize, listing.items.count)
        let page = Array(listing.items[start..<end])
        if end >= listing.items.count {
            pendingListings.removeValue(forKey: parts[0])
            return (page, nil)
        }
        return (page, "\(parts[0])/\(end)")
    }

    private func expireStaleListings() {
        let cutoff = environment.clock.uptime() - 300
        pendingListings = pendingListings.filter { $0.value.takenAt > cutoff }
    }

    /// The same listing, diffed against the index, which is how a folder refreshes when
    /// Finder shows it.
    public func enumerateChanges(container identifier: String) async throws
        -> (items: [SSHDriveItemSnapshot], deleted: [String])
    {
        try refuseWhileReconciling()
        guard let containerRow = try index.item(identifier: identifier) else {
            throw SSHDriveAgentError.noSuchItem.asNSError("No row for \(identifier).")
        }
        let path = try RelativePath.fromIndexBytes(containerRow.path)
        let result = try await reconcile(directory: path, containerRow: containerRow)
        return (result.changed, result.deleted)
    }

    public struct ReconcileResult {
        public var items: [SSHDriveItemSnapshot] = []
        public var changed: [SSHDriveItemSnapshot] = []
        public var deleted: [String] = []
        /// The listed directory's own row, when the `lstat` the listing starts with moved
        /// it. Not one of `changed`, which are the directory's children.
        public var container: SSHDriveItemSnapshot?
        /// The listed directory's identifier, which `changed` and `deleted` sit in.
        public var directoryIdentifier: String?
        /// Deletions the mass-deletion guard held rather than reported.
        public var held: [Data] = []
        /// Holds cleared because the items came back.
        public var released: [Data] = []
        /// Why the directory could not be listed, when it could not. Only `listOne` sets
        /// it: it contains every failure, so the cycle carries on and reports this instead.
        public var failure: String?
        /// The failure was the directory's own rather than the connection's, and the index
        /// keeps it until the directory lists (`IndexWriter.noteListingError`), so it is
        /// not one of the cycle's errors as well.
        public var failureIsKept = false
        /// The connection failed the listing (`isConnectionFailure`): it says nothing
        /// about the directory, and whatever the listing was for is in no row yet.
        public var failedOnTheConnection = false

        public init() {}
    }

    /// How many `readlink`s a listing keeps in the air at once: the transport's window,
    /// the same sixteen a transfer and a `readdir` use. It is a window and not a fan-out -
    /// one more goes out for each answer that lands - so a directory of ten thousand
    /// links costs sixteen requests of channel, not ten thousand.
    public static let readlinkWindow = 16

    /// The target of every link in one listing, keyed by the link's own path bytes.
    ///
    /// A link whose `readlink` the server refused is absent - it went, or stopped being a
    /// link, between the `readdir` and the `readlink` - and so is a name that cannot be
    /// joined to the directory at all. Both are what the symlink policy hides, and neither
    /// fails the listing. A `readlink` the connection failed (`isConnectionFailure`)
    /// throws instead, mapped as the `readdir`'s failure would be, and the listing fails
    /// with it: the failure says nothing about the link, and a row built without its
    /// target would hide the link and anchor the change.
    private func readlinks(
        in directory: RelativePath, entries: [SFTPDirectoryEntry]
    ) async throws -> [Data: String] {
        let paths: [RelativePath] = entries.compactMap { entry in
            guard entry.attributes.type == .symlink, entry.attributes.symlinkTarget == nil
            else { return nil }
            return try? directory.appending(component: entry.name)
        }
        guard !paths.isEmpty else { return [:] }
        // Hoisted out of the actor so the child tasks call the transport directly rather
        // than hopping back through `self` for each one, which would serialise them again.
        let transport = self.transport
        return try await withThrowingTaskGroup(of: (Data, String?).self) { group in
            var targets: [Data: String] = [:]
            targets.reserveCapacity(paths.count)
            var next = 0
            func issue(into group: inout ThrowingTaskGroup<(Data, String?), Error>) {
                let path = paths[next]
                next += 1
                group.addTask {
                    do {
                        return (path.bytes, try await transport.readlink(path))
                    } catch let error as SFTPError {
                        let mapped = LocationRuntime.mapped(error)
                        if LocationRuntime.isConnectionFailure(mapped) { throw mapped }
                        return (path.bytes, nil)
                    } catch is CancellationError {
                        throw LocationRuntime.mapped(.cancelled)
                    } catch {
                        if LocationRuntime.isConnectionFailure(error) { throw error }
                        return (path.bytes, nil)
                    }
                }
            }
            while next < min(LocationRuntime.readlinkWindow, paths.count) { issue(into: &group) }
            // A connection failure leaves the group by throwing, which cancels the
            // `readlink`s still in flight.
            while let (bytes, target) = try await group.next() {
                if let target { targets[bytes] = target }
                if next < paths.count { issue(into: &group) }
            }
            return targets
        }
    }

    /// One listing, diffed against the index. Every difference becomes a row change and
    /// an anchor, so the working set carries it to the system whatever else happens.
    public func reconcile(directory: RelativePath, containerRow listedRow: IndexItem) async throws
        -> ReconcileResult
    {
        // A listing deletes what it no longer finds, and a deleted item's pin marker goes
        // with it; so does every row under a directory that stopped being one.
        defer { noteDeletedMarkers() }
        var containerRow = listedRow

        // Never descend through a link: the container is re-`lstat`ed before anything is
        // done inside it, because SFTP `opendir` **follows** a symlink. Without this, a
        // directory replaced on the server by a link to `/etc` after it was enumerated is
        // read straight through and every name under it gets a row (measured against the
        // testbed, 2026-09-04). `lstat` semantics are what keep the index free of any path
        // with a link as an intermediate component.
        let entries: [SFTPDirectoryEntry]
        var containerAttributes: SFTPFileAttributes?
        do {
            if !directory.isRoot {
                let attributes = try await transport.lstat(directory)
                containerAttributes = attributes
                guard attributes.type == .directory else {
                    Log.agent.error(
                        "\(self.location.id, privacy: .public): \(directory.description, privacy: .public) is no longer a directory (\(attributes.type.rawValue, privacy: .public)); refusing to descend"
                    )
                    try replaceDirectoryRow(
                        directory, attributes: attributes, containerRow: containerRow)
                    throw SSHDriveAgentError.noSuchItem.asNSError(
                        "\(directory.description) is no longer a directory on the server.")
                }
            }
            entries = try await transport.readdir(directory)
            if entries.isEmpty { try await confirmEmptyListing(of: containerRow) }
        } catch let error as SFTPError {
            throw LocationRuntime.mapped(error)
        } catch is CancellationError {
            // The transfer's own Task was cancelled. Reported as the transport's
            // `.cancelled` rather than Swift's error, so the extension maps it like any other.
            throw LocationRuntime.mapped(.cancelled)
        }

        // Stale temp files: one carrying this Mac's `<mac8>` that is not in the in-flight
        // set died with a connection or an agent and is removed as soon as the agent lists
        // its directory, however new it is; another Mac's is left for 30 days. This runs
        // before the rows are built, so a temp file never gets one.
        await writer.sweepTemporaries(in: directory, entries: entries)

        // The in-flight set: the differ skips paths with an upload in flight, or our own
        // writes come back as remote changes and the system re-fetches what it just wrote.
        let dirty = await writer.inFlightPaths()

        // SFTP v3's `readdir` carries attributes but no link target, so every link in the
        // listing costs one `readlink`. The lexical containment check is done once per
        // link at enumeration time, and this is that once: the answer is stored on the
        // row and the extension never repeats it.
        //
        // They go out **through the transport's window rather than one at a time**: they
        // are independent requests on one channel, the same pipelining a transfer uses.
        // One at a time, a directory of a thousand links is a thousand serial round trips
        // - a listing costing the link count times the link latency. Nothing about the
        // result depends on the order they come back in: each answer is filed under its
        // own path, and a link whose `readlink` the server refused is absent from the
        // map, which becomes an omitted row. A `readlink` the connection failed fails the
        // listing here, before any row is written, as a failed `readdir` does.
        let targets = try await readlinks(in: directory, entries: entries)

        var result = ReconcileResult()
        result.directoryIdentifier = listedRow.identifier
        var seenPaths: Set<Data> = []

        // The name rules give the slot to the name already visible in the index, so the
        // incumbents go in first: without them the shown name would flip every time a
        // hash-ordered readdir came back in a different order.
        var visibleNames: Set<Data> = []
        for child in try index.childKeys(ofParent: containerRow.identifier) where child.hidden == 0 {
            if let last = (try? RelativePath.fromIndexBytes(child.path))?.lastComponent {
                visibleNames.insert(last)
            }
        }
        let classified = NameVisibility.classify(entries: entries, visibleNames: visibleNames)
        for skipped in classified.skipped {
            Log.agent.debug(
                "\(self.location.id, privacy: .public): not enumerated: \(String(decoding: skipped.name, as: UTF8.self), privacy: .public) - \(skipped.reason, privacy: .public)"
            )
        }

        // Everything a listing can work out without holding the database's write lock is
        // worked out here, ahead of the transaction: the child path, the incumbent row,
        // and the finished row `RowBuilder` derives from the two. Inside the `batch`
        // below, this work would make the transaction - and with it every other call on
        // this actor, `sshdrive status` included - as long as a `makeRow` per entry rather
        // than as long as the writes.
        //
        // Reading the incumbents out here is safe for the same reason the listing is one
        // transaction at all: `LocationRuntime` is an actor, the agent is the index's only
        // writer, and there is no `await` between these reads and the transaction that
        // follows them, so nothing can write a row in between. The reconcile walk against
        // the replica runs on this actor as well, and no listing runs beside it: a request
        // is refused while `meta.reconciling` is set, and change detection is held.
        //
        // The paths are gathered first so that the incumbent rows can be read on one
        // compiled statement, bound once per path and answered in the order asked. The
        // question put to the index is unchanged - the row at this path, or none - and it
        // is asked by path rather than by parent on purpose (`IndexWriter.rows(atPaths:)`
        // says why).
        var wanted: [(path: RelativePath, hidden: Int64, entry: Int)] = []
        wanted.reserveCapacity(classified.entries.count)
        for (offset, classifiedEntry) in classified.entries.enumerated() {
            guard let childPath = try? directory.appending(component: classifiedEntry.entry.name)
            else { continue }
            seenPaths.insert(childPath.bytes)
            // A path the agent is uploading to right now is skipped whole: its row is
            // written by the upload's own post-upload `lstat`.
            if dirty.contains(childPath.bytes) { continue }

            if classifiedEntry.hidden == 0 {
                hiddenReasons.removeValue(forKey: childPath.bytes)
            } else {
                hiddenReasons[childPath.bytes] = classifiedEntry.reason
            }
            wanted.append((childPath, classifiedEntry.hidden, offset))
        }
        let incumbents = try index.rows(atPaths: wanted.map { $0.path.bytes })

        /// What the transaction below needs to know about an entry, worked out here: the
        /// finished row, and the three answers its incumbent gives. The incumbent row
        /// itself is deliberately **not** carried across - a second `IndexItem` per entry
        /// is twenty-odd fields to retain and release for three questions.
        struct Prepared {
            var row: IndexItem
            /// The stored row is byte for byte this one, so `upsert` would be a no-op.
            var unchanged: Bool
            /// The user has been shown this name, so hiding it now is a deletion.
            var wasVisible: Bool
            /// New, or its metadata version or visibility moved: one `modified` anchor.
            var anchored: Bool
            /// The row was a directory and the server has something else at the name.
            var stoppedBeingADirectory: Bool
        }

        // The listing's own `lstat` is the directory's newest attributes, and the children
        // are built against them, since a child's capabilities come from its directory's
        // mode and owner. Without this a directory is rewritten only when its parent is
        // listed, which a sweep that found the change on the directory itself never does:
        // a `chmod u+w` there would reach neither the directory's row nor its children's.
        // Only a change to what the directory grants rewrites it here. Its size and mtime
        // move with every entry added or removed, our own uploads included, and an anchor
        // for each would have the system re-read the directory after every save; those
        // wait for a listing of the parent. Re-read first, because a listing of the parent
        // may have rewritten the row while this one waited on the wire.
        var refreshedContainer: IndexItem?
        if let containerAttributes, !dirty.contains(directory.bytes),
            let current = try index.item(identifier: containerRow.identifier),
            let parentRow = try index.item(
                identifier: current.parent ?? IndexWriter.rootIdentifier)
        {
            containerRow = current
            let rebuilt = try makeRow(
                path: directory, attributes: containerAttributes, parent: parentRow,
                existing: current, hidden: current.hidden)
            if RowBuilder.accessChanged(from: current, to: rebuilt) {
                refreshedContainer = rebuilt
                containerRow = rebuilt
            }
        }

        var prepared: [Prepared] = []
        prepared.reserveCapacity(wanted.count)
        for (position, item) in wanted.enumerated() {
            let (childPath, hidden, offset) = item
            var attributes = classified.entries[offset].entry.attributes
            if attributes.type == .symlink, attributes.symlinkTarget == nil {
                attributes.symlinkTarget = targets[childPath.bytes]
            }
            let existing = incumbents[position]
            let row = try makeRow(
                path: childPath,
                attributes: attributes,
                parent: containerRow,
                existing: existing,
                hidden: hidden)
            prepared.append(
                Prepared(
                    row: row,
                    unchanged: row == existing,
                    wasVisible: existing?.hidden == 0,
                    anchored: existing == nil || existing?.metadataVersion != row.metadataVersion
                        || existing?.hidden != row.hidden,
                    stoppedBeingADirectory: existing?.type == "directory"
                        && existing?.hidden != RowBuilder.hiddenAwaitingPath
                        && row.type != "directory"))
        }

        // One transaction for the whole listing: a directory with 10,000 entries is
        // 10,000 autocommits otherwise, and that, not the wire, is what a large
        // enumeration spends its time on. Exactly one, and it holds the writes and the
        // deletion pass alone: the rule is that a listing is written atomically, not that
        // everything a listing works out happens under the lock.
        try index.batch {
        for entry in prepared where entry.stoppedBeingADirectory {
            result.deleted += try deleteContents(
                ofFormerDirectory: try RelativePath.fromIndexBytes(entry.row.path))
        }
        // Both write statements are compiled once and held for the whole pass, so the
        // rows and their anchors land interleaved, in listing order, with nothing
        // gathered into an array in between.
        try index.writingListing { writer in
        if let refreshedContainer {
            try writer.upsert(refreshedContainer)
            try writer.appendAnchor(identifier: refreshedContainer.identifier, kind: .modified)
            result.container = LocationRuntime.snapshot(from: refreshedContainer)
        }
        for entry in prepared {
            let row = entry.row
            // A row that is byte for byte the one already stored is not written again.
            // `IndexItem` is the whole of what `upsert` binds, so an equal row is a
            // no-op statement, and an equal row also has the metadata version and the
            // `hidden` the anchor test below compares - so this cannot change which
            // anchors a listing appends, only how many rows an unchanged directory
            // rewrites.
            if !entry.unchanged { try writer.upsert(row) }

            // A hidden row holds its name and nothing else: it is never enumerated, a
            // rename onto it fails `.filenameCollision`, and a create there goes beside
            // it as a conflict copy.
            // The row's own `hidden`, not the name rules': a link whose target leaves the
            // share is judged by `RowBuilder`, after the names have been sorted out.
            guard row.hidden == 0 else {
                // A name that was shown and is now hidden - a newcomer took the slot, or
                // the incumbent was renamed away - has to reach the system as a deletion,
                // or the replica keeps a file no enumeration will ever mention again.
                if entry.wasVisible {
                    try writer.appendAnchor(identifier: row.identifier, kind: .deleted)
                    result.deleted.append(row.identifier)
                }
                continue
            }

            let snapshot = LocationRuntime.snapshot(from: row)
            result.items.append(snapshot)
            if entry.anchored {
                try writer.appendAnchor(identifier: row.identifier, kind: .modified)
                result.changed.append(snapshot)
            }
        }
        }

        // Deleted rows are deleted: no tombstones - but a deletion inferred from a
        // **listing** goes through the mass-deletion guard first, which holds a diff that
        // is implausibly large and any deletion of an item the system lists as pending. A
        // local-only row (`hidden = 3`, a `.DS_Store` Finder wrote) is outside both rules:
        // it has no remote content by definition, so a listing that does not mention it is
        // not evidence that it went. Nor is it for a row that waits for its path
        // (`hidden = 4`), a pin marker a server move kept: this server was never seen to
        // have the path, and the marker waits until a listing names it.
        var missing: [(path: Data, identifier: String)] = []
        var knownNonHidden = 0
        for child in try index.childKeys(ofParent: containerRow.identifier)
        where child.hidden != RowBuilder.hiddenLocalOnly
            && child.hidden != RowBuilder.hiddenAwaitingPath
        {
            if child.hidden == 0 { knownNonHidden += 1 }
            guard !seenPaths.contains(child.path) else { continue }
            if child.hidden == 0 {
                missing.append((child.path, child.identifier))
            } else {
                // A hidden row holds a name and nothing else; the user never saw it, so
                // there is no half-applied deletion for the guard to prevent.
                try index.delete(identifier: child.identifier)
            }
        }
        try applyGuardedDeletions(
            directory: directory, missing: missing, knownNonHidden: knownNonHidden,
            seenPaths: seenPaths, into: &result)
        // The directory has listed, so an error kept for it has gone, whoever listed it.
        try? index.forgetListingError(path: directory.bytes)
        }

        return result
    }

    /// The second question an empty listing asks. OpenSSH's `sftp-server` `lstat`s every
    /// name `readdir` gives it and leaves out each one that fails, so a directory the
    /// account cannot search lists as empty, with no error, and taken at its word that
    /// listing deletes every row in it - at once, below the guard's thresholds. So an
    /// empty listing of a directory the index holds names in `lstat`s one of them. Without
    /// search permission on the directory that fails `PERMISSION_DENIED` whatever the
    /// name, and the listing fails with it and keeps every row; so does any failure other
    /// than `NO_SUCH_FILE`, since the listing could not be checked. A name that is gone,
    /// or one that is there again, leaves the listing to say what it says.
    private func confirmEmptyListing(of containerRow: IndexItem) async throws {
        // A row that waits for its path names nothing this server was seen to hold.
        guard
            let known = try index.childKeys(ofParent: containerRow.identifier)
                .first(where: {
                    $0.hidden != RowBuilder.hiddenLocalOnly
                        && $0.hidden != RowBuilder.hiddenAwaitingPath
                }),
            let path = try? RelativePath.fromIndexBytes(known.path)
        else { return }
        do {
            _ = try await transport.lstat(path)
        } catch SFTPError.noSuchFile {
            return
        }
    }

    /// Deletes every row beneath a path that was a directory and is not one any more, and
    /// answers their identifiers: those paths are gone, whatever now sits at the name. The
    /// path leaves the root set and takes its holds with it, since there is no directory
    /// there to list.
    private func deleteContents(ofFormerDirectory directory: RelativePath) throws -> [String] {
        var deleted: [String] = []
        for row in try index.allItems()
        where row.path != directory.bytes
            && (try? RelativePath.fromIndexBytes(row.path))?.isUnder(directory) == true
        {
            try index.delete(identifier: row.identifier)
            deleted.append(row.identifier)
        }
        try index.releaseHolds(under: directory.bytes)
        try index.removeRoot(path: directory.bytes)
        return deleted
    }

    /// A directory whose own listing found something else at its name. What was beneath it
    /// goes, and the row itself is rewritten from the fresh `lstat`, so the item the system
    /// next asks about is the link (or the file) that is really there. The symlink policy
    /// decides whether that link is shown; the enumeration that found it fails either way.
    private func replaceDirectoryRow(
        _ directory: RelativePath, attributes: SFTPFileAttributes, containerRow: IndexItem
    ) throws {
        _ = try deleteContents(ofFormerDirectory: directory)
        guard let parentIdentifier = containerRow.parent,
            let parentRow = try index.item(identifier: parentIdentifier)
        else { return }
        var replaced = try makeRow(
            path: directory, attributes: attributes, parent: parentRow, existing: containerRow)
        replaced.identifier = containerRow.identifier
        try index.upsert(replaced)
        try index.appendAnchor(identifier: replaced.identifier, kind: .modified)
    }

    /// Builds a finished row. Every derived field - the version formula, the generation
    /// bump, the two bitmasks, the symlink containment check - is `RowBuilder`'s, in the
    /// package, so that none of it lives in the extension and all of it is unit-testable
    /// without an app bundle.
    public func makeRow(
        path: RelativePath,
        attributes: SFTPFileAttributes,
        parent: IndexItem,
        existing: IndexItem?,
        hidden: Int64? = nil,
        localAttributes: LocalAttributes? = nil
    ) throws -> IndexItem {
        let built = rows.build(
            path: path, attributes: attributes, parent: parent, existing: existing,
            hidden: hidden, localAttributes: localAttributes)
        if built.hiddenReason.isEmpty {
            if built.row.hidden == 0 { hiddenReasons.removeValue(forKey: path.bytes) }
        } else {
            hiddenReasons[path.bytes] = built.hiddenReason
        }
        return built.row
    }

    private func refreshRootRow(_ attributes: SFTPFileAttributes) throws {
        guard var root = try index.item(identifier: IndexWriter.rootIdentifier) else { return }
        let capabilities = ItemDerivation.capabilities(
            type: .directory,
            mode: attributes.mode, uid: attributes.uid, gid: attributes.gid,
            parentMode: attributes.mode, parentUID: attributes.uid, parentGID: attributes.gid,
            permissions: location.permissions,
            identity: identity,
            kept: root.pinState == 1)
        let flags = ItemDerivation.fileSystemFlags(
            type: .directory,
            mode: attributes.mode, uid: attributes.uid, gid: attributes.gid,
            permissions: location.permissions,
            identity: identity,
            capabilities: capabilities,
            filename: location.displayName)
        root.mode = Int64(attributes.mode)
        root.uid = Int64(attributes.uid)
        root.gid = Int64(attributes.gid)
        root.capabilities = Int64(capabilities.rawValue)
        root.fileSystemFlags = Int64(flags.rawValue)
        root.contentVersion = IndexItem.contentVersion(
            size: 0, mtime: attributes.mtime, generation: root.generation)
        root.metadataVersion = ItemDerivation.metadataVersion(
            contentVersion: root.contentVersion,
            mode: root.mode, uid: root.uid, gid: root.gid,
            capabilities: root.capabilities, fileSystemFlags: root.fileSystemFlags,
            kept: root.kept, xattrs: root.xattrs)
        try index.upsert(root)
    }

    // MARK: Transfers

    /// Download through the file handle the extension opened on its temp file, on the
    /// bulk channel, under the transfer scheduler.
    ///
    /// The agent `lstat`s before and after the download; if size or mtime moved in
    /// between, the file changed under the transfer and the download is made again, once,
    /// after which a still-moving file fails the fetch as `.serverUnreachable` so the
    /// system retries later rather than keeping a torn copy. The item returned carries the
    /// version the final `lstat` read.
    public func fetchContents(
        identifier: String, into handle: FileHandle, transferID: String,
        kind: TransferScheduler.Kind = .foreground,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws -> SSHDriveItemSnapshot {
        try await fetch(
            identifier: identifier, into: handle, transferID: transferID, kind: kind,
            range: nil, progress: progress)
    }

    /// `fetchPartialContents`: a range request, for large media. Always a foreground
    /// transfer, and never re-tried on a moving file: the caller asked for a window of a
    /// file it is streaming, and a fresh window is one call away.
    public func fetchPartialContents(
        identifier: String, offset: Int64, length: Int64, into handle: FileHandle,
        transferID: String,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws -> SSHDriveItemSnapshot {
        try await fetch(
            identifier: identifier, into: handle, transferID: transferID, kind: .foreground,
            range: (UInt64(max(0, offset)), UInt64(max(0, length))), progress: progress)
    }

    private func fetch(
        identifier: String, into handle: FileHandle, transferID: String,
        kind: TransferScheduler.Kind,
        range: (offset: UInt64, length: UInt64)?,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> SSHDriveItemSnapshot {
        try refuseWhileReconciling()
        guard let row = try index.item(identifier: identifier) else {
            throw SSHDriveAgentError.noSuchItem.asNSError("No row for \(identifier).")
        }
        let path = try RelativePath.fromIndexBytes(row.path)

        // `.noSuchItem` against `.cannotSynchronize`, which is what decides whether the
        // mass-deletion guard also has to hold deletions of pending items. The refusal is
        // raised before anything is read, exactly as the guard would raise it.
        switch fetchError {
        case "noSuchItem":
            throw SSHDriveAgentError.noSuchItem.asNSError(
                "debug fault --fetch-error noSuchItem")
        case "cannotSynchronize":
            throw SSHDriveAgentError.cannotSynchronize.asNSError(
                "debug fault --fetch-error cannotSynchronize: the item is held by the mass-deletion guard.")
        default:
            break
        }

        // While a deletion is held, opening one of the items fetches from the server and
        // fails. The failure is reported as `.cannotSynchronize` carrying the ENOENT,
        // never as `.noSuchItem`: that error tells the system the item does not exist and
        // it would remove the item locally while the row, the pin and the hold remain,
        // which is the half-applied deletion the guard exists to avoid.
        if (try? index.heldRow(path: row.path)) ?? nil != nil {
            throw SSHDriveAgentError.cannotSynchronize.asNSError(
                "\"\(path.description)\" is missing on the server. SSH Drive is holding the deletion "
                    + "until it can confirm it; `sshdrive accept-deletions` applies it now.")
        }

        // A local-only item has no remote content, so a `fetchContents` for one - after
        // Finder's "Remove Download", or a system-side eviction - returns the bytes the
        // row kept rather than an empty file that would reset the folder's view settings.
        if row.hidden == RowBuilder.hiddenLocalOnly {
            let sink = HandleSink(handle: handle, locationID: location.id)
            try sink.truncate()
            let bytes = row.localContent ?? Data()
            if !bytes.isEmpty {
                let slice = range.map { window -> Data in
                    let start = Int(min(window.offset, UInt64(bytes.count)))
                    let end = min(start + Int(window.length), bytes.count)
                    return start < end ? bytes.subdata(in: start..<end) : Data()
                } ?? bytes
                sink.write(at: 0, data: slice)
            }
            try sink.finish()
            progress(Int64(bytes.count), max(Int64(bytes.count), 1))
            return LocationRuntime.snapshot(from: row)
        }

        let slot = noteFetchStarted(path: path.description)
        defer { noteFetchFinished(slot) }

        let transport = self.transport
        let delay = fetchDelayMilliseconds
        do {
            // The transfer waits here, with its XPC call open, until one of the four
            // slots is free, and is handed its share of the pipelined window.
            let after = try await scheduler.run(transferID: transferID, kind: kind) { window in
                var attempt = 0
                while true {
                    attempt += 1
                    let before = try await transport.lstat(path)
                    let total = range.map { Int64($0.length) } ?? before.size
                    let sink = HandleSink(handle: handle, locationID: self.location.id)
                    try sink.truncate()
                    progress(0, max(total, 1))
                    _ = try await transport.readStreaming(
                        path, offset: range?.offset ?? 0,
                        length: range.map { $0.length },
                        window: window
                    ) { chunkOffset, data in
                        sink.write(at: chunkOffset - (range?.offset ?? 0), data: data)
                        progress(sink.written, max(total, 1))
                    }
                    if delay > 0 {
                        // The await is the point: the actor lets every other fetch in
                        // while this one waits, so the count is the system's concurrency
                        // rather than ours.
                        try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                    }
                    try sink.finish()
                    let after = try await transport.lstat(path)
                    if before.size == after.size, before.mtime == after.mtime { return after }
                    if range != nil { return after }
                    Log.agent.notice(
                        "\(self.location.id, privacy: .public): file moved under a fetch: \(path.description, privacy: .public) (attempt \(attempt, privacy: .public))"
                    )
                    // Once, then give up: a still-moving file fails as serverUnreachable
                    // so the system retries later rather than keeping a torn copy.
                    if attempt >= 2 { throw SFTPError.connectionLost }
                }
            }

            var updated = try makeRow(
                path: path,
                attributes: after,
                parent: try index.item(identifier: row.parent ?? IndexWriter.rootIdentifier)
                    ?? index.ensureRoot(),
                existing: row)
            updated.lastFetch = Date().timeIntervalSince1970
            try index.upsert(updated)
            return LocationRuntime.snapshot(from: updated)
        } catch let error as SFTPError {
            throw LocationRuntime.mapped(error)
        } catch is CancellationError {
            // The transfer's own Task was cancelled. Reported as the transport's
            // `.cancelled` rather than Swift's error, so the extension maps it like any other.
            throw LocationRuntime.mapped(.cancelled)
        }
    }

    /// Cancelling the extension's `Progress`, or its connection invalidating (section
    /// 5.2). A queued transfer is dropped; a running one's Task is cancelled, and every
    /// SFTP request it has not sent yet throws `.cancelled`.
    public func cancel(transferID: String) async {
        await scheduler.cancel(transferID: transferID)
    }

    public func schedulerStatistics() async -> TransferScheduler.Statistics {
        await scheduler.stats()
    }

    // MARK: Writing

    /// What a mutation produced, and whether the agent still owes the system an eviction.
    /// The system **believes whatever version a `modifyItem` reply carries** - it records
    /// it, never re-fetches and never re-offers (measured 2026-09-04) - so returning the
    /// remote item after a conflict copy would leave the replica holding the *local* bytes
    /// under the *remote* version for ever. The eviction is what makes the next open
    /// download the remote content, and it has to happen after the reply has gone, which
    /// is why it travels back to the caller rather than being done here.
    public struct MutationResult {
        public var snapshot: SSHDriveItemSnapshot
        public var evictAfterReply = false
    }

    /// What a `createItem` produced (docs/design/writes.md#a-name-the-server-already-holds).
    public struct CreateResult {
        /// Nil for a dataless reimported file the agent refuses (`ReimportMatch.refuse`):
        /// the system then removes it from disk.
        public var snapshot: SSHDriveItemSnapshot?
        /// The disk holds content that is not the answered item's, and the system is to
        /// fetch the item's own.
        public var shouldFetchContent = false
        /// A conflict copy was written, and its folder may hold an item the system has not
        /// been given: the copy beside the item answered, or the server's item beside the
        /// copy that is the answer. The folder has been listed already, so the anchor
        /// needs a working-set signal.
        public var madeConflictCopy = false
        /// What happened, for the call journal.
        public var outcome = "created"
    }

    /// An ordinary create, answered with the item alone, as `debug` and the scenarios
    /// make one.
    public func createItem(
        parentIdentifier: String,
        filename: String,
        isDirectory: Bool,
        symlinkTarget: String?,
        fileSystemFlags: UInt64? = nil,
        modificationDate: Int64? = nil,
        extendedAttributes: [String: Data]? = nil,
        tagData: Data? = nil,
        contents: FileHandle?,
        transferID: String = UUID().uuidString,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws -> SSHDriveItemSnapshot {
        let result = try await createItem(
            parentIdentifier: parentIdentifier, filename: filename, isDirectory: isDirectory,
            symlinkTarget: symlinkTarget, fileSystemFlags: fileSystemFlags,
            modificationDate: modificationDate, extendedAttributes: extendedAttributes,
            tagData: tagData, mayAlreadyExist: false, contents: contents,
            transferID: transferID, progress: progress)
        // Only a reimported file is ever dataless, so an ordinary create always has an
        // item to answer with.
        guard let snapshot = result.snapshot else {
            throw LocationRuntime.mapped(SFTPError.failure("No item was created for \(filename)."))
        }
        return snapshot
    }

    /// `mkdir`, `symlink`, `.DS_Store`, or an upload: bytes into
    /// `.sshdrive-upload-<mac8>-<uuid>` beside the destination and then a plain,
    /// non-overwriting `rename` into place, with the mode and the modification date set
    /// back afterwards and the row built from the `lstat` that follows.
    ///
    /// A name the server already holds is settled by `settleCreate` rather than answered
    /// `.filenameCollision`, which the system retries for ever. An ordinary create
    /// learns of it from its own refusal. One offered with `mayAlreadyExist` - every
    /// item the system finds on disk after `reimportItems(below:)`, and the children of
    /// two directories it merges - `lstat`s the path first, since a dataless file has
    /// nothing to create (docs/design/writes.md#reimported-items).
    public func createItem(
        parentIdentifier: String,
        filename: String,
        isDirectory: Bool,
        symlinkTarget: String?,
        fileSystemFlags: UInt64? = nil,
        modificationDate: Int64? = nil,
        extendedAttributes: [String: Data]? = nil,
        tagData: Data? = nil,
        mayAlreadyExist: Bool,
        contents: FileHandle?,
        transferID: String = UUID().uuidString,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws -> CreateResult {
        let (path, parentRow) = try prepareCreate(
            parentIdentifier: parentIdentifier, filename: filename)
        let local = LocalAttributes(xattrs: extendedAttributes ?? [:], tagData: tagData)

        // A `.DS_Store` succeeds locally and is never uploaded. Finder keeps working, the
        // server stays clean.
        if NameVisibility.isDSStore(Data(filename.utf8)) {
            return CreateResult(
                snapshot: try swallowLocalOnly(
                    at: path, parent: parentRow, contents: contents, localAttributes: local),
                outcome: "kept on this Mac")
        }

        do {
            if !mayAlreadyExist {
                do {
                    return CreateResult(
                        snapshot: try await createOnServer(
                            at: path, parent: parentRow, isDirectory: isDirectory,
                            symlinkTarget: symlinkTarget, fileSystemFlags: fileSystemFlags,
                            modificationDate: modificationDate, localAttributes: local,
                            contents: contents, transferID: transferID, progress: progress))
                } catch RemoteWriteError.filenameCollision {
                    // The upload read the contents to the end, and the conflict copy
                    // reads them again from the beginning.
                    try contents?.seek(toOffset: 0)
                }
            }
            return try await settleCreate(
                at: path, parent: parentRow, isDirectory: isDirectory,
                symlinkTarget: symlinkTarget, fileSystemFlags: fileSystemFlags,
                modificationDate: modificationDate, localAttributes: local,
                attributesOffered: extendedAttributes != nil || tagData != nil,
                reimported: mayAlreadyExist, contents: contents, transferID: transferID,
                progress: progress)
        } catch let error as RemoteWriteError {
            throw LocationRuntime.mapped(error)
        } catch let error as SFTPError {
            throw LocationRuntime.mapped(error)
        } catch is CancellationError {
            // The transfer's own Task was cancelled. Reported as the transport's
            // `.cancelled` rather than Swift's error, so the extension maps it like any other.
            throw LocationRuntime.mapped(.cancelled)
        }
    }

    /// A create at a name the server may hold already: the path is `lstat`ed and
    /// `ReimportMatch` decides. The server's item is the answer where the Mac's could be
    /// a copy of it; the Mac's item is written beside it under the conflict copy's name
    /// where it could be the user's own, and nothing on the server is renamed or replaced
    /// (docs/design/writes.md#a-name-the-server-already-holds).
    private func settleCreate(
        at path: RelativePath,
        parent parentRow: IndexItem,
        isDirectory: Bool,
        symlinkTarget: String?,
        fileSystemFlags: UInt64?,
        modificationDate: Int64?,
        localAttributes local: LocalAttributes,
        attributesOffered: Bool,
        reimported: Bool,
        contents: FileHandle?,
        transferID: String,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> CreateResult {
        let server: SFTPFileAttributes?
        do {
            server = try await writer.stat(path)
        } catch SFTPError.noSuchFile {
            server = nil
        }
        // A row that waits for its path after a server move is no item of this server's,
        // and what it recorded is the old server's.
        let existing = try index.item(path: path.bytes)
            .flatMap { $0.hidden == RowBuilder.hiddenAwaitingPath ? nil : $0 }
        // The server's row, built before anything is decided: a link's target is
        // compared in the form the Mac was given it, and the row says whether the Mac is
        // shown the item at all.
        let serverRow = try server.map {
            try makeRow(path: path, attributes: $0, parent: parentRow, existing: existing)
        }
        // The server's item as the answer. The disk's Finder tags and xattrs go with it
        // where the disk's item is the server's - adopted, or reimported and kept beside
        // it as a copy - and with the copy alone otherwise.
        func serverAnswer(takingTheDisksAttributes: Bool) throws -> IndexItem {
            guard let server, let serverRow else { throw SFTPError.noSuchFile }
            guard takingTheDisksAttributes, attributesOffered else { return serverRow }
            return try makeRow(
                path: path, attributes: server, parent: parentRow, existing: existing,
                localAttributes: local)
        }
        // The disk's size is read off the descriptor the system passed; the read that
        // uploads it starts from the beginning again. A new file with no contents is an
        // empty one: only a reimported file is ever dataless.
        var size = try contents.map { handle -> Int64 in
            let end = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
            return Int64(end)
        }
        if size == nil, !reimported, !isDirectory, symlinkTarget == nil { size = 0 }
        let offered = ReimportMatch.Offered(
            type: isDirectory ? .directory : (symlinkTarget != nil ? .symlink : .file),
            size: size, mtime: modificationDate, symlinkTarget: symlinkTarget)
        // The row is the version the disk was last given only for an item the system had
        // on disk already; a new item has none.
        let match = ReimportMatch.decide(
            offered: offered, server: server,
            serverTarget: serverRow?.linkTarget.map { String(decoding: $0, as: UTF8.self) },
            serverHidden: (serverRow?.hidden ?? 0) != 0,
            recorded: reimported
                ? existing.map { ReimportMatch.Recorded(size: $0.size, mtime: $0.mtime) } : nil)
        Log.agent.notice(
            "\(self.location.id, privacy: .public): createItem \(path.description, privacy: .public) \(reimported ? "mayAlreadyExist" : "met a taken name", privacy: .public): \(String(describing: match), privacy: .public)"
        )

        switch match {
        case .create:
            // A reimported item with a row still at the path is the item the server lost
            // before a listing saw it go, and the disk's copy is that item: it keeps the
            // identifier. A new item, and one at a name the Mac was not shown, gets an
            // identifier of its own.
            let replacing = reimported && existing?.hidden == 0 ? existing : nil
            return CreateResult(
                snapshot: try await createOnServer(
                    at: path, parent: parentRow, isDirectory: isDirectory,
                    symlinkTarget: symlinkTarget, fileSystemFlags: fileSystemFlags,
                    modificationDate: modificationDate, localAttributes: local,
                    contents: contents, replacingRow: replacing, transferID: transferID,
                    progress: progress))
        case .refuse:
            return CreateResult(
                snapshot: nil,
                outcome: server == nil
                    ? "refused: nothing on the server" : "refused: dataless, and the name is taken")
        case let .adopt(fetch):
            let answer = try serverAnswer(takingTheDisksAttributes: true)
            try takeWaitingPath(path)
            return CreateResult(
                snapshot: try adopt(answer, existing: existing),
                shouldFetchContent: fetch,
                outcome: fetch ? "adopted the server's newer item" : "adopted")
        case .conflictCopy:
            let answer = try serverAnswer(takingTheDisksAttributes: reimported)
            let copy = try await writeConflictCopy(
                beside: path, parent: parentRow, isDirectory: false,
                symlinkTarget: symlinkTarget, fileSystemFlags: fileSystemFlags,
                modificationDate: modificationDate, localAttributes: local, contents: contents,
                transferID: transferID, progress: progress)
            Log.agent.error(
                "\(self.location.id, privacy: .public): \(path.description, privacy: .public) was offered unlike the server's item at the name; the Mac's copy is in \(String(decoding: copy.path, as: UTF8.self), privacy: .public) and the server's item was returned"
            )
            try takeWaitingPath(path)
            return CreateResult(
                snapshot: try adopt(answer, existing: existing),
                shouldFetchContent: symlinkTarget == nil, madeConflictCopy: true,
                outcome: "conflict copy")
        case .divert:
            guard let serverRow else { throw SFTPError.noSuchFile }
            let copy = try await writeConflictCopy(
                beside: path, parent: parentRow, isDirectory: isDirectory,
                symlinkTarget: symlinkTarget, fileSystemFlags: fileSystemFlags,
                modificationDate: modificationDate, localAttributes: local, contents: contents,
                transferID: transferID, progress: progress)
            // The server's item keeps its name. One the Mac is shown is reported beside
            // the copy; one it is not shown stays as it was.
            if serverRow.hidden == 0 {
                try takeWaitingPath(path)
                _ = try adopt(serverRow, existing: existing)
            }
            Log.agent.error(
                "\(self.location.id, privacy: .public): \(path.description, privacy: .public) is held on the server by \(serverRow.hidden == 0 ? "another kind of item" : "an item the Mac is not shown", privacy: .public); the Mac's item is in \(String(decoding: copy.path, as: UTF8.self), privacy: .public) and was returned"
            )
            return CreateResult(
                snapshot: LocationRuntime.snapshot(from: copy), madeConflictCopy: true,
                outcome: "conflict copy: the name is taken")
        }
    }

    /// The Mac's item, written beside `path` under the conflict copy's name, and its row,
    /// with an anchor.
    private func writeConflictCopy(
        beside path: RelativePath,
        parent parentRow: IndexItem,
        isDirectory: Bool,
        symlinkTarget: String?,
        fileSystemFlags: UInt64?,
        modificationDate: Int64?,
        localAttributes local: LocalAttributes,
        contents: FileHandle?,
        transferID: String,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> IndexItem {
        let copy: RelativePath
        let attributes: SFTPFileAttributes
        if isDirectory {
            (copy, attributes) = try await writer.makeDirectoryConflictCopy(
                beside: path, mode: 0o755)
        } else if let symlinkTarget {
            (copy, attributes) = try await writer.symlinkConflictCopy(
                target: symlinkTarget, beside: path, roots: symlinkRoots)
        } else {
            let mode = LocationRuntime.uploadMode(fileSystemFlags: fileSystemFlags)
            let source = contents.map { HandleSource(handle: $0) }
            (copy, attributes) = try await scheduler.run(
                transferID: transferID, kind: .foreground
            ) { [writer] window in
                try await writer.uploadConflictCopy(
                    beside: path, mode: mode, modificationDate: modificationDate,
                    window: window, source: { try source?.next() ?? Data() }
                ) { written in progress(written, max(written, 1)) }
            }
        }
        return try await recordConflictCopy(
            copy, attributes: attributes, parentIdentifier: parentRow.identifier,
            localAttributes: local)
    }

    /// The checks every create makes before it touches the server, and the path it is for.
    private func prepareCreate(
        parentIdentifier: String, filename: String
    ) throws -> (path: RelativePath, parent: IndexItem) {
        try refuseWhileReconciling()
        try failWritesIfFaulted()
        if createsCollide {
            Log.agent.notice(
                "\(self.location.id, privacy: .public): debug fault --collisions: refusing createItem \(filename, privacy: .public) with .filenameCollision"
            )
            throw SSHDriveAgentError.filenameCollision.asNSError(
                "debug fault --collisions on: the name is already taken on the server.")
        }
        let parentRow = try index.item(identifier: parentIdentifier) ?? index.ensureRoot()
        let parentPath = try RelativePath.fromIndexBytes(parentRow.path)
        // Filenames arriving from the system pass through the RelativePath constructor
        // before anything else sees them.
        let path = try parentPath.appending(component: filename)
        return (path, parentRow)
    }

    /// The server's item as the answer to a `createItem`: its row is written, and given
    /// an anchor, only when it is new or has changed.
    private func adopt(_ row: IndexItem, existing: IndexItem?) throws -> SSHDriveItemSnapshot {
        if existing?.metadataVersion != row.metadataVersion {
            try index.upsert(row)
            try index.appendAnchor(identifier: row.identifier, kind: .modified)
        }
        return LocationRuntime.snapshot(from: row)
    }

    /// A conflict copy's row, written the way a create writes one, with a working-set
    /// anchor so that Finder shows the new sibling at once. `RemoteWriter` placed the
    /// copy with its path in the in-flight set, so a listing, a sweep or a helper event
    /// that reached the name meanwhile skipped it and the row here is the only one
    /// written for it; the path leaves the set once the row is written, or once writing
    /// it has failed. A row the index held at the name before the copy was placed is a
    /// file the server has lost, and the copy takes its identifier.
    @discardableResult
    private func recordConflictCopy(
        _ copy: RelativePath, attributes: SFTPFileAttributes, parentIdentifier: String,
        localAttributes: LocalAttributes? = nil
    ) async throws -> IndexItem {
        let recorded = Result { () throws -> IndexItem in
            let parentRow = try index.item(identifier: parentIdentifier) ?? index.ensureRoot()
            var copyRow = try makeRow(
                path: copy, attributes: attributes, parent: parentRow,
                existing: try index.item(path: copy.bytes), localAttributes: localAttributes)
            // As after every upload of ours: the inode and ns-mtime the rename gave the
            // path cannot be read back over SFTP.
            copyRow.inode = nil
            copyRow.mtimeNanoseconds = nil
            try index.upsert(copyRow)
            try index.appendAnchor(identifier: copyRow.identifier, kind: .modified)
            return copyRow
        }
        await writer.releaseConflictCopy(copy)
        return try recorded.get()
    }

    /// The create itself: `mkdir`, `symlink`, or an upload through a temp file and a
    /// non-overwriting `rename`. `replacingRow` is a row the index still holds at the
    /// path, whose identifier the new item takes; without one the item gets a new
    /// identifier. A taken name is `RemoteWriteError.filenameCollision`, which the caller
    /// settles; every error reaches the caller unmapped.
    private func createOnServer(
        at path: RelativePath,
        parent parentRow: IndexItem,
        isDirectory: Bool,
        symlinkTarget: String?,
        fileSystemFlags: UInt64?,
        modificationDate: Int64?,
        localAttributes local: LocalAttributes,
        contents: FileHandle?,
        replacingRow: IndexItem? = nil,
        transferID: String,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> SSHDriveItemSnapshot {
        let attributes: SFTPFileAttributes
        if isDirectory {
            try await writer.makeDirectory(path, mode: 0o755)
            attributes = try await writer.stat(path)
        } else if let symlinkTarget {
            // `ln -s` inside the mount arrives here, and an absolute or escaping
            // target is refused: the link would be hidden the moment it was created.
            _ = try await writer.makeSymlink(
                target: symlinkTarget, at: path, roots: symlinkRoots)
            attributes = try await writer.stat(path)
        } else {
            // 0644 for an ordinary file, 0755 when the local one is executable, as
            // `sftp put` does; the server's umask still applies, which is why the mode
            // is set back after the rename.
            let mode = LocationRuntime.uploadMode(fileSystemFlags: fileSystemFlags)
            // A create with no contents is an empty file, which is what Finder's
            // "New Document" and a shell `touch` both send.
            let source = contents.map { HandleSource(handle: $0) }
            let outcome = try await scheduler.run(
                transferID: transferID, kind: .foreground
            ) { [writer] window in
                try await writer.upload(
                    to: path, mode: mode, modificationDate: modificationDate,
                    replacingExisting: false, base: nil, currentGeneration: 0,
                    window: window, source: { try source?.next() ?? Data() }
                ) { written in progress(written, max(written, 1)) }
            }
            guard case let .landed(landed) = outcome else {
                // A create has no base version, so the conflict branch is unreachable.
                throw SFTPError.failure("Unexpected conflict on a create")
            }
            attributes = landed
        }
        var row = try makeRow(
            path: path, attributes: attributes, parent: parentRow, existing: replacingRow,
            localAttributes: local)
        // The inode and ns-mtime a rename gave the path cannot be read back over
        // SFTP, so they are reset to null after every upload of ours and the next
        // helper event or GNU sweep records whatever it finds.
        row.inode = nil
        row.mtimeNanoseconds = nil
        // A row waiting for its path after a server move goes with its marker
        // (`takeWaitingPath`). Any other hidden row still at the path held a name the
        // server has since given up, as the create taking it shows, and goes as a
        // listing would take it.
        try takeWaitingPath(path)
        if let stale = try index.item(path: path.bytes), stale.hidden != 0,
            stale.identifier != row.identifier
        {
            try index.delete(identifier: stale.identifier)
        }
        try index.upsert(row)
        try index.appendAnchor(identifier: row.identifier, kind: .modified)
        return LocationRuntime.snapshot(from: row)
    }

    /// 0644 for an ordinary file, 0755 when the local file is executable.
    public static func uploadMode(fileSystemFlags: UInt64?) -> UInt32 {
        guard let fileSystemFlags else { return 0o644 }
        let flags = ProviderFileSystemFlags(rawValue: UInt(truncatingIfNeeded: fileSystemFlags))
        return flags.contains(.userExecutable) ? 0o755 : 0o644
    }

    /// A `.DS_Store`: a row the agent records as local-only (`hidden = 3`) and never
    /// uploads, with its bytes in `local_content` so that a `fetchContents` for one -
    /// after Finder's "Remove Download", or a system-side eviction - returns what Finder
    /// wrote rather than an empty file that would reset the folder's view settings.
    private func swallowLocalOnly(
        at path: RelativePath, parent: IndexItem, contents: FileHandle?,
        localAttributes: LocalAttributes
    ) throws -> SSHDriveItemSnapshot {
        let bytes = (try? contents?.readToEnd()) ?? nil ?? Data()
        try takeWaitingPath(path)
        let existing = try index.item(path: path.bytes)
        let now = Int64(Date().timeIntervalSince1970)
        let attributes = SFTPFileAttributes(
            type: .file, size: Int64(bytes.count), mtime: now, mode: 0o644,
            uid: UInt32(truncatingIfNeeded: parent.uid ?? 0),
            gid: UInt32(truncatingIfNeeded: parent.gid ?? 0),
            mtimeNanoseconds: nil, inode: nil, symlinkTarget: nil)
        var row = try makeRow(
            path: path, attributes: attributes, parent: parent, existing: existing,
            hidden: RowBuilder.hiddenLocalOnly, localAttributes: localAttributes)
        row.localContent = bytes
        try index.upsert(row)
        try index.appendAnchor(identifier: row.identifier, kind: .modified)
        Log.agent.notice(
            "\(self.location.id, privacy: .public): kept \(path.description, privacy: .public) on this Mac only (\(bytes.count, privacy: .public) bytes); nothing was uploaded"
        )
        return LocationRuntime.snapshot(from: row)
    }

    /// Rename/move, content, mode, extended attributes and Finder tags.
    ///
    /// The content path is the write protocol end to end: the bytes go to a temp file
    /// beside the destination, the destination is `lstat`ed immediately before the rename,
    /// and a size, mtime or generation that moved since the `baseVersion` the system
    /// passed us makes the temp file - which already holds the local content - a conflict
    /// copy instead.
    public func modifyItem(
        identifier: String,
        changedFields: ProviderItemFields,
        baseVersion: String? = nil,
        newParentIdentifier: String?,
        newFilename: String?,
        newFileSystemFlags: UInt64? = nil,
        newModificationDate: Int64? = nil,
        newExtendedAttributes: [String: Data]?,
        newTagData: Data? = nil,
        newSymlinkTarget: String? = nil,
        contents: FileHandle?,
        transferID: String = UUID().uuidString,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws -> MutationResult {
        try refuseWhileReconciling()
        try failWritesIfFaulted()
        guard var row = try index.item(identifier: identifier) else {
            throw SSHDriveAgentError.noSuchItem.asNSError("No row for \(identifier).")
        }
        var path = try RelativePath.fromIndexBytes(row.path)
        Log.agent.notice(
            """
            \(self.location.id, privacy: .public): modifyItem \(path.description, privacy: .public) \
            changedFields=0x\(String(changedFields.rawValue, radix: 16), privacy: .public) \
            xattrKeys=\(newExtendedAttributes?.keys.sorted().joined(separator: ",") ?? "-", privacy: .public) \
            tagData=\(newTagData.map { "\($0.count) bytes" } ?? "-", privacy: .public)
            """)

        // The local half first: it is the only half a local-only item has.
        var local = LocalAttributes.decode(row.xattrs)
        if changedFields.contains(.extendedAttributes), let newExtendedAttributes {
            local.xattrs = newExtendedAttributes
        }
        if changedFields.contains(.tagData) {
            // Tags reach a provider as `tagData`, not as an xattr, and the system rebuilds
            // the tags xattr from it on every update. Storing nil when the user clears
            // every tag is the difference between "no tags" and "we forgot".
            local.tagData = newTagData
        }

        if row.hidden == RowBuilder.hiddenLocalOnly {
            return MutationResult(
                snapshot: try modifyLocalOnly(
                    row: row, path: path, contents: contents, localAttributes: local))
        }

        // Every content change comes with its contents, a file emptied to nothing as an
        // empty one (measured on macOS 27.2, 2026-12-09). One that arrives without them
        // is refused before anything reaches the server, a rename made with it
        // included: uploaded as it stands, it would replace the server's file, or a
        // link, with an empty file. The system offers the change again
        // (docs/design/writes.md).
        if changedFields.contains(.contents), contents == nil {
            Log.agent.error(
                "\(self.location.id, privacy: .public): modifyItem \(path.description, privacy: .public): a content change came with no contents; refusing it rather than upload an empty file"
            )
            throw SSHDriveAgentError.serverUnreachable.asNSError(
                "The change to \(path.description) came without its contents; nothing was uploaded.")
        }

        do {
            var evictAfterReply = false

            if changedFields.contains(.parentItemIdentifier) || changedFields.contains(.filename) {
                let parentRow =
                    try index.item(identifier: newParentIdentifier ?? row.parent ?? "")
                    ?? index.ensureRoot()
                let parentPath = try RelativePath.fromIndexBytes(parentRow.path)
                let name = newFilename ?? row.filename
                let destination = try parentPath.appending(component: name)
                try refuseHiddenName(at: destination)
                // A link's target is re-checked from the destination directory before the
                // move. Allowing the move and then hiding the result would be a way to
                // plant an escaping link on the server through the mount.
                if row.type == "symlink" {
                    let target = try await writer.stat(path).symlinkTarget ?? ""
                    do {
                        _ = try SymlinkPolicy.targetForMove(
                            target, to: destination.parent ?? .root, roots: symlinkRoots)
                    } catch {
                        throw RemoteWriteError.escapingSymlinkTarget
                    }
                }
                // A plain, non-overwriting rename, with the case-only exception
                // `RemoteWriter.move` makes.
                try await writer.move(path, to: destination)
                try takeWaitingPaths(movedFrom: path, to: destination)
                try index.rewritePaths(from: path.bytes, to: destination.bytes)
                row.parent = parentRow.identifier
                try index.upsert(row)
                path = destination
            }

            if changedFields.contains(.contents) {
                let mode = UInt32(row.mode ?? 0o644)
                let source = contents.map { HandleSource(handle: $0) }
                let base = baseVersion.flatMap { RemoteWriter.BaseVersion(contentVersion: $0) }
                let generation = row.generation
                let outcome = try await scheduler.run(
                    transferID: transferID, kind: .foreground
                ) { [writer, path] window in
                    try await writer.upload(
                        to: path, mode: mode, modificationDate: newModificationDate,
                        replacingExisting: true, base: base, currentGeneration: generation,
                        window: window, source: { try source?.next() ?? Data() }
                    ) { written in progress(written, max(written, 1)) }
                }
                if case let .conflicted(copy, copyAttributes, _) = outcome {
                    try await recordConflictCopy(
                        copy, attributes: copyAttributes,
                        parentIdentifier: row.parent ?? IndexWriter.rootIdentifier)
                    evictAfterReply = true
                    Log.agent.error(
                        "\(self.location.id, privacy: .public): \(path.description, privacy: .public) changed on the server; the local content is in \(copy.description, privacy: .public) and the remote item was returned"
                    )
                }
            }

            // A `modifyItem` whose changedFields carries `.fileSystemFlags` - a
            // `chmod +x` inside the mount - sets or clears the execute bits and re-records
            // the mode. The read and write bits are never changed that way.
            if changedFields.contains(.fileSystemFlags), let newFileSystemFlags,
                row.type != "symlink"
            {
                let flags = ProviderFileSystemFlags(
                    rawValue: UInt(truncatingIfNeeded: newFileSystemFlags))
                let mode = RemoteWriter.modeAfterExecutableChange(
                    current: UInt32(row.mode ?? 0o644),
                    userExecutable: flags.contains(.userExecutable))
                if mode != UInt32(row.mode ?? 0o644) {
                    _ = try await writer.setMode(path, mode: mode)
                }
            }

            let attributes = try await writer.stat(path)
            let parentRow =
                try index.item(identifier: row.parent ?? IndexWriter.rootIdentifier)
                ?? index.ensureRoot()
            var updated = try makeRow(
                path: path, attributes: attributes, parent: parentRow, existing: row,
                localAttributes: local)
            if changedFields.contains(.contents) {
                // Reset after every upload of ours, conflict or not: the rename gave the
                // path a new inode either way.
                updated.inode = nil
                updated.mtimeNanoseconds = nil
            }
            try index.upsert(updated)
            try index.appendAnchor(identifier: updated.identifier, kind: .modified)
            if frozenMetadata {
                // Reply with the metadata version the item had before the change. The
                // xattr hash in the metadata version exists so this never happens by
                // accident; the fault is how to see what it costs.
                var frozen = updated
                frozen.metadataVersion = row.metadataVersion
                Log.agent.notice(
                    "\(self.location.id, privacy: .public): debug fault --frozen-metadata: replying with the old metadata version \(row.metadataVersion, privacy: .public)"
                )
                return MutationResult(snapshot: LocationRuntime.snapshot(from: frozen))
            }
            if versionMismatch {
                var lying = updated
                lying.contentVersion = updated.contentVersion + "-fault"
                lying.metadataVersion = updated.metadataVersion + "-fault"
                Log.agent.notice(
                    "\(self.location.id, privacy: .public): debug fault --version-mismatch: replying with \(lying.contentVersion, privacy: .public) instead of \(updated.contentVersion, privacy: .public)"
                )
                return MutationResult(snapshot: LocationRuntime.snapshot(from: lying))
            }
            return MutationResult(
                snapshot: LocationRuntime.snapshot(from: updated),
                evictAfterReply: evictAfterReply)
        } catch let error as RemoteWriteError {
            throw LocationRuntime.mapped(error)
        } catch let error as SFTPError {
            throw LocationRuntime.mapped(error)
        } catch is CancellationError {
            // The transfer's own Task was cancelled. Reported as the transport's
            // `.cancelled` rather than Swift's error, so the extension maps it like any other.
            throw LocationRuntime.mapped(.cancelled)
        }
    }

    /// A `.DS_Store` that Finder rewrote. Nothing reaches the server; only the row's
    /// bytes and its versions move.
    private func modifyLocalOnly(
        row: IndexItem, path: RelativePath, contents: FileHandle?,
        localAttributes: LocalAttributes
    ) throws -> SSHDriveItemSnapshot {
        var updated = row
        if let contents, let bytes = try? contents.readToEnd() {
            updated.localContent = bytes
            updated.size = Int64(bytes.count)
            updated.mtime = Int64(Date().timeIntervalSince1970)
            updated.contentVersion = IndexItem.contentVersion(
                size: updated.size, mtime: updated.mtime, generation: updated.generation)
        }
        updated.xattrs = localAttributes.encoded()
        RowBuilder.restamp(&updated)
        try index.upsert(updated)
        try index.appendAnchor(identifier: updated.identifier, kind: .modified)
        return LocationRuntime.snapshot(from: updated)
    }

    /// Hidden names hold their slot: a rename to one of them fails with
    /// `.filenameCollision`. Without this the rename would succeed on the server and the
    /// next listing would hide one of the two names again, which reads to the user as a
    /// file that saved and then vanished. A create there is settled as any taken name is
    /// (docs/design/writes.md#a-name-the-server-already-holds).
    ///
    /// A row that waits for its path after a server move (`hidden = 4`) holds no slot:
    /// this server was never seen to have the path. It stays until the server has made
    /// the create or the move, and `takeWaitingPath` then takes it.
    private func refuseHiddenName(at path: RelativePath) throws {
        guard let existing = try index.item(path: path.bytes), existing.hidden != 0,
            existing.hidden != RowBuilder.hiddenAwaitingPath
        else { return }
        throw SSHDriveAgentError.filenameCollision.asNSError(
            hiddenReasons[path.bytes]
                ?? "That name already exists on the server under a spelling macOS cannot tell apart.")
    }

    /// What the Mac created or moved to `path` takes the place of a row there that waits
    /// for its path after a server move: what is there is a new item, so the row goes,
    /// with its marker and every waiting row beneath it, as a deletion takes a marker
    /// (docs/design/pinning.md). Callers run it once the server has made the create or
    /// the move, so one the server refuses leaves the marker waiting.
    private func takeWaitingPath(_ path: RelativePath) throws {
        guard let own = try index.item(path: path.bytes),
            own.hidden == RowBuilder.hiddenAwaitingPath
        else { return }
        for gone in try index.dropAwaitingRows(at: path.bytes, includingPath: true) {
            Log.agent.notice(
                "\(self.location.id, privacy: .public): the pin marker waiting for \(String(decoding: gone, as: UTF8.self), privacy: .public) went: an item was created or moved to \(path.description, privacy: .public)"
            )
        }
        writePinsSidecar()
    }

    /// `takeWaitingPath` for every path a move from the Mac lands a row on: the
    /// destination, and each descendant's new path. A row waiting at a descendant's new
    /// path would meet the moved row there, and `rewritePaths` cannot write two rows at
    /// one path.
    private func takeWaitingPaths(movedFrom source: RelativePath, to destination: RelativePath)
        throws
    {
        try takeWaitingPath(destination)
        let waiting = Set(
            try index.items(under: destination.bytes)
                .filter { $0.hidden == RowBuilder.hiddenAwaitingPath }.map(\.path))
        guard !waiting.isEmpty else { return }
        for row in try index.items(under: source.bytes) {
            let landing = destination.bytes + row.path.dropFirst(source.bytes.count)
            if waiting.contains(landing) {
                try takeWaitingPath(try RelativePath.fromIndexBytes(landing))
            }
        }
    }

    /// The hidden names `sshdrive status` lists under "not shown", with the reason, so
    /// the user can rename them server-side.
    ///
    /// `status` itself reads the same rows through `statusIndex`, off this actor; this is
    /// for `debug` and any caller that already holds the runtime. The sentence is the same
    /// either way, because both derive it with `StatusIndexReader.derivedHiddenReason`.
    public func notShown() throws -> [(path: String, reason: String)] {
        try index.allItems().filter { $0.hidden != 0 }.map { row in
            (
                path: String(decoding: row.path, as: UTF8.self),
                reason: hiddenReasons[row.path]
                    ?? StatusIndexReader.derivedHiddenReason(row.hidden)
            )
        }
    }

    /// Everything one `status` row takes from the *live* runtime, in one entry.
    ///
    /// The rest of the row comes from `statusIndex`, which is off this actor entirely. This
    /// is what is left: the channel budget, the probe's identity, the transfer scheduler's
    /// counters, the last error, the hidden-name sentences the row builder recorded, the
    /// last change-detection cycle, the pin re-assert counter, and what the start and the
    /// walk did to the index. None of it touches the index and none of it touches the wire.
    ///
    /// One call rather than eight because each is a hop onto this actor, and this actor is
    /// where a directory listing's synchronous write transaction runs: eighteen hops per
    /// location would be eighteen chances to queue behind a listing of a large folder.
    public struct StatusFacts {
        public var channels: [String: Any] = [:]
        public var identity: [String: Any]?
        public var transfers: [String: Any] = [:]
        public var lastError: String?
        public var hiddenReasons: [Data: String] = [:]
        public var lastWatchCycle: [String: Any] = [:]
        public var keptEvictedOutside = 0
        /// What the capability report would otherwise come back for: the probe the live
        /// connection made, the free-space sentence out of `capabilities.json`, and what
        /// the server let us hold at once.
        public var probe: (probe: ServerProbe.Result, extensions: SFTPServerExtensions)?
        public var freeSpace = ServerFreeSpace.unknownSentence
        public var channelBudget: ChannelBudget = .unrestricted
        /// The paths the last cycle found awaiting an upload (`pendingPaths`).
        public var pendingPaths: Set<Data> = []
        /// The `pins.json` write that is failing (`pinsSidecarFailure`).
        public var pinsSidecarFailure: (error: String, since: Double)?
        /// What this start did to the index and the walk after it, as a sentence and as
        /// `recoveryReport`; nil after a start that found the index sound and owed no walk.
        public var recoveryLine: String?
        public var recovery: [String: Any] = [:]

        public init() {}
    }

    public func statusFacts() async -> StatusFacts {
        var facts = StatusFacts()
        facts.channels = channelBudget.asJSON
        facts.identity = identityReport()
        facts.probe = await serverProbe()
        facts.freeSpace = freeSpaceDescription()
        facts.channelBudget = channelBudget
        let statistics = await scheduler.stats()
        facts.transfers = [
            "running": statistics.running,
            "waiting": statistics.waitingForeground + statistics.waitingBackground,
            "admitted": statistics.admitted,
        ]
        facts.lastError = await lastErrorText()
        facts.hiddenReasons = hiddenReasons
        facts.lastWatchCycle = lastWatchCycle
        facts.keptEvictedOutside = keptEvictedOutside
        facts.pendingPaths = pendingPaths
        facts.pinsSidecarFailure = pinsSidecarFailure
        facts.recoveryLine = IndexReconcile.statusLine(start: startRecovery, walk: walkRecovery)
        if facts.recoveryLine != nil { facts.recovery = recoveryReport }
        return facts
    }

    /// What the server let us hold at once, and what it cost. `status` shows the note.
    public func channelReport() -> [String: Any] { channelBudget.asJSON }

    public func channelBudgetValue() -> ChannelBudget { channelBudget }

    /// The capability probe as the live connection found it, plus the SFTP `extensions`
    /// list from the init reply. Nil for a fake location, which has no server to probe.
    public func serverProbe() async -> (probe: ServerProbe.Result, extensions: SFTPServerExtensions)? {
        if let ssh = await liveConnection() { return (ssh.probe, await ssh.extensions) }
        guard isRemoteBacked, let cached = serverProbeResult else { return nil }
        // The recorded set from the last connection, never an empty default: an empty one
        // reads as "this server advertises nothing" and takes four lines of the report
        // down with it.
        let extensions = environment.capabilityCache.probe(locationID: location.id)?.extensions
        return (cached, extensions ?? [])
    }

    /// `status --probe` re-runs the server probe instead of using the cached result. The
    /// channel budget's own cache is left alone - that is what `debug transport reprobe`
    /// invalidates, and it has rules of its own.
    public func reprobeServer() async {
        guard let ssh = await liveConnection() else { return }
        // `--probe` is the one command allowed to ask the server for something, so it is
        // also what refreshes the free-space figure the report prints.
        // It is SFTP, not a shell, so it is asked before the exec channel is: an
        // SFTP-only account has no `id` to re-read and still has a disk.
        await refreshFreeSpace()
        await rerunServerProbe(on: ssh)
    }

    /// The server probe again on `connection`: from `status --probe`, and from the
    /// re-check of a connection whose own probe went unanswered. True when the server
    /// answered - "no shell access" included - and the answer is now the one in force; an
    /// unanswered run changes nothing but the SFTP extensions on record.
    @discardableResult
    public func rerunServerProbe(on connection: any LiveConnection) async -> Bool {
        guard let master = connection.execMaster, channelBudget.allowsExecChannel else {
            return false
        }
        let probe = await ServerProbe.run(
            locationID: location.id, master: master,
            checksHelperDirectory: HelperCleanup.runsHelper(location), clock: environment.clock)
        if probe.sessionRefused {
            environment.capabilityCache.markChannelBudgetSuspect(locationID: location.id)
        }
        environment.capabilityCache.storeProbe(
            probe, extensions: await connection.extensions,
            advertised: await connection.extensionNames, locationID: location.id)
        guard !probe.unanswered else { return false }
        (connection as? SSHBackedTransport)?.adopt(probe: probe)
        if probe.identity.isKnown, location.permissions == .mode {
            identity = probe.identity
            rows = RowBuilder(
                permissions: location.permissions, identity: identity, roots: symlinkRoots)
        }
        serverProbeResult = probe
        return true
    }

    /// `-O check` on our own child. False for a location whose master has gone, which is
    /// what `list` and `status` print as "offline".
    public func isConnected() async -> Bool {
        guard isRemoteBacked else { return true }
        guard let ssh = await liveConnection() else { return false }
        return await ssh.isMasterAlive()
    }

    /// The last error this location saw, for `show` and `status`'s "last error" line, and
    /// the input to the advice a host-key stop earns (`HostKeyAdvice`).
    ///
    /// `ssh`'s own stderr comes first when there is any: a changed host key, a refused
    /// password and a dead key agent are all reported there and nowhere else, and the
    /// exit classifier has already read it. A location with no connection has no master
    /// to ask, so the gate's account of the last failed attempt comes next - which, for a
    /// refusal that followed a prompt answered empty, names the secret that is not stored
    /// and the `sshdrive auth` that stores it (`ConnectionGate.lastFailureSentence`).
    public func lastErrorText() async -> String? {
        if let master = await liveConnection()?.execMaster {
            let stderr = await master.lastStderr
            if !stderr.isEmpty { return stderr }
        }
        if let reconnecting = transport as? ReconnectingTransport,
            let failure = await reconnecting.gate.lastFailureSentence()
        {
            return failure
        }
        return nil
    }

    /// Uploads the agent has in flight. `remove` and a domain-recreating `set` refuse
    /// while this is non-zero unless `--force`.
    public func pendingUploadCount() async -> Int {
        await scheduler.stats().running
    }

    /// `statvfs@openssh.com`, shown in `status` as "server free space". Not a capability
    /// level: Finder has no way to display it for a third-party domain.
    ///
    /// **Taken at probe time, never by `status`.** A `transport.statvfs` per report would
    /// go through the `ReconnectingTransport`: on a location whose connection is in
    /// progress the call waits behind the breaker's attempt for up to the 60 s
    /// authentication deadline, and on a location with no attempt at all it *starts* one,
    /// dialling a server the user has not touched. The round trip is spent here instead,
    /// on the connection the probe already has, and `status` reads the cache.
    ///
    /// Runs against the live connection rather than through the gate, so a connection
    /// that went away between the probe and here fails the call rather than opening one.
    public func refreshFreeSpace() async {
        guard isRemoteBacked, let connection = await liveConnection() else { return }
        guard let stats = try? await connection.statvfs(.root) else { return }
        guard let space = ServerFreeSpace.from(
            availableBlocks: stats.availableBlocks, blockSize: stats.blockSize,
            totalBlocks: stats.totalBlocks, at: environment.clock.now())
        else { return }
        environment.capabilityCache.storeFreeSpace(space, locationID: location.id)
    }

    /// What the last probe measured, with its age when it is old enough to matter, and
    /// `unknown` when no probe has ever run. No wire call: see `refreshFreeSpace`.
    public func freeSpaceDescription() -> String {
        guard let space = environment.capabilityCache.freeSpace(locationID: location.id) else {
            return ServerFreeSpace.unknownSentence
        }
        return space.sentence(now: environment.clock.now())
    }

    /// The identity modes are mapped against, and how it was found. Nil for a fake
    /// location, which has no server to ask.
    public func identityReport() -> [String: Any]? {
        guard isRemoteBacked, let probe = serverProbeResult else { return nil }
        return [
            "known": probe.identity.isKnown,
            "description": probe.description,
            "failure": probe.failure,
            "shellPrefix": probe.shellPrefix,
            "permissionsSetting": location.permissions.rawValue,
        ]
    }

    /// Deletes. A non-empty directory is refused with `.deletionRejected` unless the
    /// system passed the recursive option; a delete of something already gone succeeds;
    /// and the recursive walk comes from the server rather than the index, because folders
    /// Finder never opened have no rows.
    public func deleteItem(identifier: String, recursive: Bool) async throws {
        try refuseWhileReconciling()
        guard let row = try index.item(identifier: identifier) else { return }
        let path = try RelativePath.fromIndexBytes(row.path)
        // A pin on the item, or on anything under it, goes with it.
        defer { noteDeletedMarkers() }

        // A local-only item (`hidden = 3`) has no remote content: the row and its bytes
        // are the whole item.
        if row.hidden == RowBuilder.hiddenLocalOnly {
            try index.delete(identifier: identifier)
            return
        }

        do {
            try await writer.delete(
                path, isDirectory: row.type == "directory", recursive: recursive)
        } catch let error as RemoteWriteError {
            throw LocationRuntime.mapped(error)
        } catch let error as SFTPError {
            throw LocationRuntime.mapped(error)
        } catch is CancellationError {
            // The transfer's own Task was cancelled. Reported as the transport's
            // `.cancelled` rather than Swift's error, so the extension maps it like any other.
            throw LocationRuntime.mapped(.cancelled)
        }

        // Deleted rows are deleted, and so is everything beneath them: no tombstones.
        // Each `delete` writes its own deletion anchor in the same transaction as the row,
        // and the whole subtree is one outer transaction.
        try index.batch {
            for descendant in try index.allItems()
            where descendant.path != path.bytes
                && (try? RelativePath.fromIndexBytes(descendant.path))?.isUnder(path) == true
            {
                try index.delete(identifier: descendant.identifier)
            }
            try index.delete(identifier: identifier)
        }
    }

    // MARK: Signals and maintenance

    public func currentSequence() throws -> Int64 { try index.currentSequence() }

    /// The working-set change stream, answered from the agent's own connection.
    ///
    /// This is the extension's fallback when its read-only reader cannot answer, and it
    /// runs the same `IndexChangeStream` query the reader does, so the two can never
    /// disagree about what changed since an anchor. A reconcile refuses it, exactly as it
    /// refuses every other enumeration.
    public func workingSetChanges(since anchor: Int64, limit: Int = 500) throws
        -> (items: [SSHDriveItemSnapshot], deleted: [String], newAnchor: Int64, hasMore: Bool)
    {
        try refuseWhileReconciling()
        let page = try index.changes(since: anchor, limit: limit)
        var items: [SSHDriveItemSnapshot] = []
        var deleted: [String] = []
        for entry in page.entries {
            switch entry.kind {
            case .deleted:
                deleted.append(entry.identifier)
            case .modified:
                // An anchor whose identifier no longer has a row is reported as a
                // deletion: only a deletion removes a row.
                if let row = try index.item(identifier: entry.identifier) {
                    items.append(row.snapshot)
                } else {
                    deleted.append(entry.identifier)
                }
            }
        }
        return (items, deleted, page.newAnchor, page.hasMore)
    }

    /// The reconcile against the system's replica, run after the domain exists so
    /// `getUserVisibleURL` and `getIdentifierForUserVisibleFile(at:)` can answer. It
    /// clears `meta.reconciling`, which is what lifts the extension's stall.
    ///
    /// The flag is the debt: a walk is owed for as long as it is set. A walk that could
    /// not finish - the mount could not be resolved, or the flag could not be cleared -
    /// leaves it set, and the next call runs the walk again. Nil when no walk is owed, and
    /// while one is running, when `markReconciling` owes none either: two walks at once
    /// would each clear the flag at their own end, and the first to finish would let
    /// requests and change detection back in beside the other.
    @discardableResult
    public func finishReconcileIfOwed() async -> [String: Any]? {
        guard index.isReconciling, !walking else { return nil }
        walking = true
        defer { walking = false }
        let report = await IndexReconcile.reconcileAgainstReplica(
            locationID: location.id, writer: index,
            permissions: location.permissions, identity: identity,
            replica: environment.replica, container: environment.container,
            now: environment.clock.now())
        walkRecovery = report
        // The walk is what brought a restored or rebuilt index up to the replica, so the
        // backup that follows it is the one worth restoring next time.
        await backupIndex(reason: "reconcile")
        return report.asJSON
    }

    /// `meta.reconciling`: the walk is owed or under way. Change detection is held while
    /// it is set (`ChangeDetector.holdForReconcile`).
    public var isReconciling: Bool { index.isReconciling }

    /// Whether a reconcile walk is running now (`finishReconcileIfOwed`).
    public var isWalking: Bool { walking }

    /// `sshdrive debug reconcile --force`: sets the flag so the whole recovery path can
    /// be exercised on a healthy index. False, with nothing set, while a walk is running:
    /// that walk clears the flag at its end, and a walk owed beside it would be left with
    /// the flag down and nothing to run it.
    @discardableResult
    public func markReconciling() throws -> Bool {
        guard !walking else { return false }
        try index.setReconciling(true)
        return true
    }

    /// While a reconcile runs, every enumeration and fetch for that domain is answered
    /// with `.serverUnreachable` by the agent. Reading a directory the system considers
    /// stale triggers `enumerateItems`, and an agent with a half-built index would mint
    /// fresh identifiers for everything in it before the walk arrived.
    public func refuseWhileReconciling() throws {
        guard index.isReconciling else { return }
        throw SSHDriveAgentError.serverUnreachable.asNSError(
            "SSH Drive is rebuilding this location's index. It will be back in a moment.")
    }

    /// The agent treats handing out a fresh working-set anchor exactly as it treats a
    /// reconnect: one full sweep of the root set at once, every difference becoming an
    /// anchor after the fresh one. It lists what a full tier 0 cycle lists
    /// (`tier0Paths`): every root with the rotation suspended, and every known directory
    /// under a pin root, which the root set leaves to the pin root's recursive watch.
    /// Every path is read as the directory it is and one the server no longer has through
    /// its nearest surviving ancestor, the same way a tier 0 cycle reads them
    /// (`listingDirectory`, `reconcileNearest`), and in the same order: parents before
    /// their children.
    ///
    /// A listing the connection failed ends the walk, told apart from a directory's own
    /// failure as a cycle's listings are (`isConnectionFailure`): a lost connection, no
    /// connection and a missed request deadline map to `.serverUnreachable` (`mapped`),
    /// an account that could not authenticate is `.notAuthenticated`, and every listing
    /// after either would meet the same. What the walk did not reach is the full sweep's,
    /// which the expiry asks the detector for before the walk starts and a reconnect asks
    /// for again. Any other failure - permission denied, a failure status, an index
    /// error - is the one directory's: it is logged and the walk goes on. The count
    /// includes the changes made before the walk ended, so the caller signals the working
    /// set for them.
    public func runCatchUpSweep() async throws -> Int {
        guard catchUpSweepEnabled else {
            Log.agent.notice(
                "\(self.location.id, privacy: .public): catch-up sweep is disabled by a debug hook; skipping")
            return 0
        }
        var changes = 0
        var directories: Set<Data> = [Data()]
        for path in try tier0Paths(fullSweep: true) {
            if let directory = listingDirectory(for: path) { directories.insert(directory) }
        }
        let ordered = directories.sorted {
            $0.count == $1.count ? $0.lexicographicallyPrecedes($1) : $0.count < $1.count
        }
        var read: Set<Data> = []
        for (position, pathBytes) in ordered.enumerated() {
            let name = pathBytes.isEmpty
                ? "the location root" : String(decoding: pathBytes, as: UTF8.self)
            do {
                let result = try await reconcileNearest(pathBytes, read: &read)
                changes += result.changed.count + result.deleted.count
            } catch let error where LocationRuntime.isConnectionFailure(error) {
                Log.agent.notice(
                    "\(self.location.id, privacy: .public): catch-up sweep stopped at \(name, privacy: .public) with \(ordered.count - position - 1) of \(ordered.count) directories left to the full sweep: \(error, privacy: .public)"
                )
                break
            } catch {
                Log.agent.notice(
                    "\(self.location.id, privacy: .public): catch-up sweep could not list \(name, privacy: .public); going on: \(error, privacy: .public)"
                )
            }
        }
        return changes
    }

    public func expireAnchors() throws {
        try index.expireAnchors()
    }

    /// An anchor for every row the system holds, after the fresh anchor an expiry handed
    /// out (`IndexWriter.anchorEveryRow`): every visible row and every local-only one. A
    /// link that leaves the share and the loser of a name collision are hidden names the
    /// system never holds, and stay out. Answers how many anchors it wrote.
    @discardableResult
    public func anchorEveryRow() throws -> Int {
        try index.anchorEveryRow(shownHidden: [0, RowBuilder.hiddenLocalOnly])
    }

    /// After the re-anchor: every item the system holds in the mount and the index does
    /// not is anchored, so the working set reports it deleted. A deletion whose anchor was
    /// pruned before the system read it reaches the system no other way
    /// (`IndexReconcile.anchorItemsWithoutRows`). Answers how many it anchored.
    public func anchorItemsWithoutRows() async -> Int {
        let report = await IndexReconcile.anchorItemsWithoutRows(
            locationID: location.id, writer: index, replica: environment.replica)
        let errors = report.errors.isEmpty ? "" : "; " + report.errors.joined(separator: "; ")
        let limit = report.hitLimit.map { "; stopped at its \($0)" } ?? ""
        Log.agent.notice(
            "\(self.location.id, privacy: .public): the walk of the mount after an anchor expiry visited \(report.walked, privacy: .public) entries and anchored \(report.anchored, privacy: .public) item(s) the index no longer holds, leaving \(report.pending, privacy: .public) pending item(s) alone, in \(Int(report.seconds), privacy: .public) s\(limit, privacy: .public)\(errors, privacy: .public)"
        )
        return report.anchored
    }

    public func setCatchUpSweep(enabled: Bool) {
        catchUpSweepEnabled = enabled
    }

    /// Walks the chain to `path`, listing each directory whose child is missing, so every
    /// ancestor has a row before the pinned one is signalled (docs/design/pinning.md).
    /// Returns the paths of the rows this call created.
    @discardableResult
    public func materializeAncestors(of path: RelativePath) async throws -> [String] {
        var created: [String] = []
        var current = RelativePath.root
        var containerRow = try index.ensureRoot()
        for component in path.components {
            let child = try current.appending(component: component)
            // A row that waits for its path is listed for as a missing one is: the listing
            // takes it back when this server has the path.
            if try index.item(path: child.bytes)
                .map({ $0.hidden == RowBuilder.hiddenAwaitingPath }) ?? true
            {
                let result = try await reconcile(directory: current, containerRow: containerRow)
                created.append(
                    contentsOf: result.changed.map {
                        String(decoding: $0.pathBytes, as: UTF8.self)
                    })
            }
            guard let childRow = try index.item(path: child.bytes) else {
                throw SSHDriveAgentError.noSuchItem.asNSError(
                    "\(child.description) is not on the server.")
            }
            guard childRow.hidden != RowBuilder.hiddenAwaitingPath else {
                throw SSHDriveAgentError.noSuchItem.asNSError(
                    "\(child.description) is not on the server; its pin marker is waiting for it.")
            }
            current = child
            containerRow = childRow
        }
        return created
    }

    // MARK: Debug hooks

    /// The identifier the system knows an item by, given its path. Every File Provider
    /// call a debug hook makes (`evictItem`, `getUserVisibleURL`) needs one.
    public func identifier(forPath pathString: String) throws -> (identifier: String, row: IndexItem) {
        let path = try RelativePath(string: pathString)
        guard let row = try index.item(path: path.bytes) else {
            throw SSHDriveAgentError.noSuchItem.asNSError("No row for \(pathString).")
        }
        return (row.identifier, row)
    }

    public func row(identifier: String) throws -> IndexItem? { try index.item(identifier: identifier) }

    /// The xattrs the index serves for a row, for comparing against what `xattr -l` shows
    /// in the mount before and after an eviction.
    public func servedExtendedAttributes(pathString: String) throws -> [String: String] {
        let (_, row) = try identifier(forPath: pathString)
        var out: [String: String] = [:]
        for (key, value) in row.snapshot.extendedAttributes {
            let text = String(data: value, encoding: .utf8)
            out[key] = text ?? value.map { String(format: "%02x", $0) }.joined()
        }
        return out
    }

    public func setFault(
        writes: Bool?, fetchDelayMilliseconds delay: Int?, versionMismatch mismatch: Bool?,
        collisions: Bool?, uploadDelayMilliseconds uploadDelay: Int? = nil,
        frozenMetadata frozen: Bool? = nil, fetchError: String? = nil
    ) async {
        if let fetchError { self.fetchError = fetchError == "none" ? nil : fetchError }
        if let writes { writesFail = writes }
        if let delay { fetchDelayMilliseconds = delay }
        if let mismatch { versionMismatch = mismatch }
        if let collisions { createsCollide = collisions }
        if let frozen { frozenMetadata = frozen }
        if let uploadDelay {
            uploadDelayMilliseconds = uploadDelay
            await writer.setOptions(
                RemoteWriter.Options(
                    macID: macID,
                    localHostName: LocationRuntime.localHostName,
                    createCheck: location.createCheck,
                    conflictWindowHoldMilliseconds: uploadDelay))
        }
    }

    private func failWritesIfFaulted() throws {
        guard writesFail else { return }
        throw SSHDriveAgentError.serverUnreachable.asNSError(
            "debug fault --writes on: the agent is refusing every upload.")
    }

    /// Whether a download or an upload is running on this location now. Dropping the
    /// connection under one loses it: the system never re-issues a failed
    /// `fetchContents`, and an upload's source cannot be replayed.
    public func hasTransferInFlight() async -> Bool {
        if concurrentFetches > 0 { return true }
        return !(await writer.inFlightPaths()).isEmpty
    }

    private func noteFetchStarted(path: String) -> Int {
        concurrentFetches += 1
        totalFetches += 1
        peakConcurrentFetches = max(peakConcurrentFetches, concurrentFetches)
        fetchTimeline.append((path: path, start: BootClocks.uptime(), end: 0))
        return fetchTimeline.count - 1
    }

    private func noteFetchFinished(_ slot: Int) {
        concurrentFetches -= 1
        if fetchTimeline.indices.contains(slot) {
            fetchTimeline[slot].end = BootClocks.uptime()
        }
    }

    /// How many `fetchContents` calls the system keeps open at once, which bounds the
    /// transfer scheduler's backlog.
    public func transferStats(reset: Bool) -> [String: Any] {
        let origin = fetchTimeline.first?.start ?? 0
        let report: [String: Any] = [
            "writesFail": writesFail,
            "fetchDelayMilliseconds": fetchDelayMilliseconds,
            "versionMismatch": versionMismatch,
            "createsCollide": createsCollide,
            "uploadDelayMilliseconds": uploadDelayMilliseconds,
            "frozenMetadata": frozenMetadata,
            "inFlight": concurrentFetches,
            "peakConcurrent": peakConcurrentFetches,
            "total": totalFetches,
            "timeline": fetchTimeline.suffix(200).map {
                [
                    "path": $0.path,
                    "start": ($0.start - origin).rounded(toPlaces: 3),
                    "end": $0.end == 0 ? -1 : ($0.end - origin).rounded(toPlaces: 3),
                ] as [String: Any]
            },
        ]
        if reset {
            peakConcurrentFetches = concurrentFetches
            totalFetches = 0
            fetchTimeline.removeAll()
        }
        return report
    }

    /// Two ways to lie to the system about a row. `forget` deletes it with its deletion
    /// anchor, which is exactly what the extension reports through the working set when a
    /// listing says an item has gone (no tombstones); `contentVersion` gives the row a
    /// version the system cannot match, which is what the reconcile walk produces for an
    /// item with a pending local edit. Neither touches the server: the point is what the
    /// **system** does with a pending edit when the index says one of those two things.
    public func rewriteRowForDebug(pathString: String, forget: Bool, contentVersion: String?) async throws
        -> [String: Any]
    {
        let path = try RelativePath(string: pathString)
        guard var row = try index.item(path: path.bytes) else {
            throw SSHDriveAgentError.noSuchItem.asNSError("No row for \(pathString).")
        }
        var report: [String: Any] = ["path": pathString, "identifier": row.identifier]
        if forget {
            try index.batch {
                for descendant in try index.allItems()
                where descendant.path != path.bytes
                    && (try? RelativePath.fromIndexBytes(descendant.path))?.isUnder(path) == true
                {
                    try index.delete(identifier: descendant.identifier)
                }
                try index.delete(identifier: row.identifier)
            }
            noteDeletedMarkers()
            report["forgotten"] = true
        } else if let contentVersion {
            row.contentVersion = contentVersion
            row.metadataVersion = contentVersion + "-debug"
            try index.upsert(row)
            _ = try index.appendAnchor(identifier: row.identifier, kind: .modified)
            report["contentVersion"] = contentVersion
        }
        report["sequence"] = try index.currentSequence()
        return report
    }

    /// `IndexWriter.observeStatements`, reachable from a scenario: the only way to assert
    /// from outside SQLite that a listing is one transaction and that the transaction
    /// wraps the writes alone.
    public func observeStatements(_ observer: (@Sendable (_ sql: String, _ depth: Int) -> Void)?) {
        index.observeStatements(observer)
    }

    /// `IndexWriter.observeCompilations`, reachable from a scenario: how
    /// `aLargeListingCompilesAConstantNumberOfStatements` asserts that a listing compiles
    /// a constant number of statements whatever its size.
    public func observeCompilations(_ observer: (@Sendable (_ sql: String, _ depth: Int) -> Void)?) {
        index.observeCompilations(observer)
    }

    public func dumpIndex() throws -> [IndexItem] { try index.allItems() }
    public func dumpAnchors(limit: Int) throws -> [IndexAnchorEntry] { try index.anchors(limit: limit) }
    public func dumpRoots() throws -> [IndexWriter.RootRow] { try index.roots() }

    /// Applies a change to the fake tree as if it had happened on the server, then runs
    /// the sweep so the change reaches the system through the working set, exactly as a
    /// real remote change would.
    public func applyFakeMutation(_ mutation: FakeMutation) async throws -> Int {
        guard let fake = transport as? FakeTransport else {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "This location does not run on the fake backend.")
        }
        do {
            try await fake.apply(mutation)
        } catch let error as SFTPError {
            throw LocationRuntime.mapped(error)
        } catch is CancellationError {
            // The transfer's own Task was cancelled. Reported as the transport's
            // `.cancelled` rather than Swift's error, so the extension maps it like any other.
            throw LocationRuntime.mapped(.cancelled)
        }
        return try await runCatchUpSweep()
    }

    public func dumpFakeTree() async throws -> [(path: String, type: String, size: Int64, mode: UInt32)] {
        guard let fake = transport as? FakeTransport else {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "This location does not run on the fake backend.")
        }
        return try await fake.dump().map {
            (path: $0.path.description, type: $0.attributes.type.rawValue,
             size: $0.attributes.size, mode: $0.attributes.mode)
        }
    }

    public func seedFakeTree(fileCount: Int) async throws {
        guard let fake = transport as? FakeTransport else { return }
        try await fake.seedSample(fileCount: fileCount)
    }

    // MARK: Mapping

    /// Every SFTP failure classified as network-related becomes serverUnreachable so the
    /// system queues and retries.
    public static func mapped(_ error: SFTPError) -> NSError {
        switch error {
        case .noSuchFile:
            return SSHDriveAgentError.noSuchItem.asNSError("No such file.")
        case .permissionDenied:
            return SSHDriveAgentError.permissionDenied.asNSError("Permission denied.")
        case .noConnection, .connectionLost, .deadlineExceeded, .eof:
            return SSHDriveAgentError.serverUnreachable.asNSError("The server is unreachable.")
        case .cancelled:
            // The system cancelled its own `Progress`, so nothing is wrong with the
            // server; anything but a retryable error here would show the user an alert
            // for a transfer they abandoned themselves.
            return SSHDriveAgentError.serverUnreachable.asNSError("The transfer was cancelled.")
        case .operationUnsupported:
            return SSHDriveAgentError.notImplemented.asNSError("The server does not support that.")
        case .badMessage:
            return SSHDriveAgentError.cannotSynchronize.asNSError("Bad message.")
        case let .failure(message):
            // The wire carries no errno: a collision is confirmed with an lstat and a
            // full disk with statvfs, both by the caller.
            return SSHDriveAgentError.cannotSynchronize.asNSError(message)
        }
    }

    /// The writer's own refusals. None of these came off the wire: each is the answer to
    /// a second question the writer asked.
    public static func mapped(_ error: RemoteWriteError) -> NSError {
        switch error {
        case let .filenameCollision(name):
            return SSHDriveAgentError.filenameCollision.asNSError(
                "\"\(name)\" already exists on the server.")
        case let .deletionRejected(name):
            return SSHDriveAgentError.deletionRejected.asNSError(
                "\"\(name)\" is not empty. Delete what is inside it first.")
        case .escapingSymlinkTarget:
            return SSHDriveAgentError.permissionDenied.asNSError(
                SymlinkPolicy.escapingTargetMessage)
        }
    }

    public static func snapshot(from row: IndexItem) -> SSHDriveItemSnapshot {
        // The conversion lives on IndexItem so the agent and the extension's own reader
        // cannot drift apart.
        row.snapshot
    }
}

extension Double {
    /// Timeline entries are printed as JSON and read by a person; three decimals is
    /// plenty and keeps the output readable.
    public func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (self * factor).rounded() / factor
    }
}
