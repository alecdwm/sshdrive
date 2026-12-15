import Foundation
import AgentCore
import Config
import Index
import SFTP
import XPCProtocols
import Logging
import ProviderCore

/// The pin half of the runtime (docs/design/pinning.md).
///
/// The index is the only authority for markers (`pin_state`), and the agent is its only
/// writer, so every pin change - from the CLI or from Finder's context menu - lands here.
/// `PinPolicy` decides *what* to write; this file writes it, rewrites the rows the change
/// moves, and does the two things that make the system act on it: the working-set anchors
/// and the replica lookup.
extension LocationRuntime {

    /// The `allowsEvicting` bit, which is the only part of `capabilities` the kept state
    /// decides (`ItemDerivation.capabilities`). Flipping it is therefore the whole
    /// re-derivation a pin change needs, and a rewrite of a subtree costs no `lstat`s.
    ///
    /// The bit is not what refuses an eviction - the eager `contentPolicy` is, and
    /// `allowsEvicting` is deprecated since macOS 13 and reported by the system from
    /// `isDownloaded` rather than from us (measured 2026-09-04). It is served
    /// truthfully anyway, because it costs nothing and the header still documents it.
    public static let evictingBit = Int64(ProviderCapabilities.allowsEvicting.rawValue)

    // MARK: Reading the markers

    /// Every explicit marker in this location, as the value `PinPolicy`'s rules are
    /// written against. `inForceOnly` leaves out the markers that wait for their path
    /// after a server move, which is the set the root set and the sweep's prunes read: a
    /// marker no listing has found on this server gives nothing to watch
    /// (docs/design/pinning.md).
    public func pinMarkers(inForceOnly: Bool = false) throws -> PinMarkerSet {
        PinMarkerSet(rows: try index.pinMarkerRows(inForceOnly: inForceOnly))
    }

    /// `sshdrive pins`: the marker tree with what each subtree costs.
    ///
    /// Exclusions are rendered indented under the pin they sit in, with the cached size
    /// and file count, so the user can see what they have signed up for.
    /// `materialized` is the system's own set; without it the report still shows what is on
    /// the server and says nothing about what is downloaded.
    public func pinsReport(materialized: Set<String>? = nil) throws -> [[String: Any]] {
        let markers = try pinMarkers()
        var out: [[String: Any]] = []
        for (path, marker) in markers.markers.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            var rows = try index.items(under: path)
            if let own = try index.item(path: path) { rows.append(own) }
            // One definition of what a pin row says, shared with the read-only reader
            // `status` uses: two copies would drift, and the numbers here are
            // what the user is told a subtree costs.
            out.append(
                StatusIndexReader.pinEntry(
                    path: path, marker: marker, rows: rows, markers: markers,
                    materialized: materialized))
        }
        return out
    }

    /// `sshdrive pins --export`: the markers as JSON, for anyone who rebuilds an index or
    /// moves to a new Mac.
    public func exportPins() throws -> [[String: Any]] {
        try index.pinMarkerRows().map {
            ["path": String(decoding: $0.path, as: UTF8.self), "state": $0.marker == 1 ? "pinned" : "excluded"]
        }
    }

    /// `pins.json` beside the index: "a write-only copy for recovery, never read while the
    /// index is healthy". Rewritten after every marker change, a marker that went with a
    /// deleted item included (`noteDeletedMarkers`), and every change arms the index
    /// backup that follows pin changes (`backupAfterPinChange`).
    public func writePinsSidecar() {
        backupAfterPinChange()
        writePinsFile()
    }

    /// The eviction pass's retry of a `pins.json` write that failed. Nothing while the
    /// reconcile walk runs: it is what reads the file, and the markers are not back in
    /// the index until it has. A retry is no marker change and arms no backup.
    public func retryPinsSidecar() {
        guard pinsSidecarFailure != nil, !index.isReconciling else { return }
        writePinsFile()
    }

    /// A write that fails leaves the copy an index restore would take its markers from
    /// older than the index, so it is not dropped: it is logged at error level, `status`
    /// shows it (`pinsSidecarFailure`), and the next marker change or eviction pass writes
    /// the whole list again. A failure that repeats the one before it is logged at debug
    /// level, so a pass every five minutes does not fill the log.
    private func writePinsFile() {
        do {
            let url = try environment.container.pinsURL(locationID: location.id)
            let payload: [String: Any] = [
                "location": location.id,
                "writtenAt": Date().timeIntervalSince1970,
                "pins": try exportPins(),
            ]
            let data = try JSONSerialization.data(
                withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
        } catch {
            let text = error.localizedDescription
            if pinsSidecarFailure?.error == text {
                Log.agent.debug(
                    "\(self.location.id, privacy: .public): pins.json still cannot be written: \(text, privacy: .public)"
                )
            } else {
                Log.agent.error(
                    "\(self.location.id, privacy: .public): pins.json cannot be written, so a restored index would take its pin markers from an older copy; the next pin change or eviction pass writes it again: \(text, privacy: .public)"
                )
            }
            pinsSidecarFailure = (text, pinsSidecarFailure?.since ?? environment.clock.now())
            return
        }
        if pinsSidecarFailure != nil {
            pinsSidecarFailure = nil
            Log.agent.notice(
                "\(self.location.id, privacy: .public): pins.json is written again")
        }
    }

    /// A deleted item takes its pin marker with it, whichever path deleted it: the
    /// extension's `deleteItem`, a listing that no longer has the name, a helper `delete`
    /// event, a deletion the guard held and then applied. The pin reasons of the root set
    /// are read from the markers, so the watch goes with it at once; what is left is
    /// `pins.json`, which is rewritten here so that a later restore of the index does not
    /// put the pin back on whatever is created at that path next.
    ///
    /// Called after each of those paths has finished writing. It costs nothing when no
    /// marker went.
    public func noteDeletedMarkers() {
        let candidates = index.takeDeletedMarkers()
        guard !candidates.isEmpty else { return }
        // A transaction that rolled back leaves its row, and its marker, in place.
        let gone = candidates.filter { ((try? index.item(path: $0))?.pinState ?? 0) == 0 }
        guard !gone.isEmpty else { return }
        for path in gone {
            Log.agent.notice(
                "\(self.location.id, privacy: .public): the pin marker on \(String(decoding: path, as: UTF8.self), privacy: .public) went with its deleted item"
            )
        }
        writePinsSidecar()
    }

    // MARK: The pin change itself

    /// One `pin` or `unpin`, on exactly the path named, never on an ancestor.
    ///
    /// What a pin change does, in order (docs/design/pinning.md, "How a pin takes effect"):
    ///
    /// 1. **Store the pin.** From Finder the row always exists. From the CLI the path may
    ///    never have been enumerated, so each missing ancestor is `readdir`ed into the
    ///    index from the nearest known one; a path that is not on the server, or is a
    ///    symlink, is refused: a link is never followed, so "keep the folder it points at"
    ///    is not a thing a pin can mean.
    /// 2. **Declare the policy.** The marker is written, every explicit state beneath it is
    ///    deleted, and the row *and every known descendant row* get their `kept`,
    ///    `capabilities` and metadata version rewritten in one transaction with an anchor
    ///    each. The descendants are not optional: `contentPolicy` is inherited by the
    ///    system, but `userInfo.kept`, the badge and the capabilities are per item and
    ///    cached until that item's own metadata version moves.
    /// 3. **Keep it current** is the root set, which reads the markers: a pinned directory
    ///    is watched recursively, the directory any pinned item sits in one level deep, and
    ///    both leave the set when the marker goes.
    /// 4. The working-set signal and the **replica lookup** are the caller's, because both
    ///    are File Provider calls and nothing that talks to the system should run while
    ///    this actor holds the index.
    public func applyPin(pathString: String, request: PinPolicy.Request) async throws -> [String: Any] {
        try refuseWhileReconciling()
        let path = try LocationRuntime.pinPath(pathString)

        // Step 1. A row we already have answers the "is it there, is it a link" question
        // without a round trip, which is also what lets a pin be changed while the server
        // is unreachable.
        var existing = try index.item(path: path.bytes)
        var createdAncestors: [String] = []
        if existing == nil {
            createdAncestors = try await materializeAncestors(of: path)
            existing = try index.item(path: path.bytes)
        }
        guard let row = existing else {
            throw SSHDriveAgentError.noSuchItem.asNSError(
                "\(path.description) is not in this location.")
        }
        guard row.type != "symlink" else {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "\(path.description) is a symbolic link. Links are never followed, so pin "
                    + "what the link points at instead.")
        }

        var markers = try pinMarkers()
        let change = markers.plan(request, at: path.bytes)
        var report: [String: Any] = [
            "path": path.description.isEmpty ? "/" : path.description,
            "identifier": row.identifier,
            "situation": change.situation.rawValue,
            "note": change.note,
            "kept": change.keptAfter,
            "changed": !change.isNoOp,
            "ancestorRowsCreated": createdAncestors.count,
            "isDirectory": row.type == "directory",
            // A marker that waits for its path after a server move is changed like any
            // other, and there is nothing in the replica to look up for it.
            "awaitingPath": row.hidden == RowBuilder.hiddenAwaitingPath,
        ]
        if let covering = markers.nearestAncestorMarker(of: path.bytes) {
            report["coveredBy"] = String(decoding: covering.path, as: UTF8.self)
        }
        guard !change.isNoOp, let marker = change.newMarker else {
            report["clearedPins"] = 0
            report["clearedExclusions"] = 0
            report["rowsRewritten"] = 0
            return report
        }

        let outcome = try commit(change, at: path.bytes, row: row, markers: &markers)
        let clearedPins = outcome.clearedPins
        let clearedExclusions = outcome.clearedExclusions
        let rewritten = outcome.rewritten

        report["clearedPins"] = clearedPins.count
        report["clearedExclusions"] = clearedExclusions.count
        report["rowsRewritten"] = rewritten
        report["marker"] = marker.rawValue
        Log.agent.notice(
            "\(self.location.id, privacy: .public): \(request.rawValue, privacy: .public) \(path.description, privacy: .public) -> \(change.note, privacy: .public); \(rewritten, privacy: .public) row(s) rewritten"
        )
        return report
    }

    /// The write half of a marker change, shared by `pin`/`unpin`, by Finder's two
    /// entries and by the `debug policy` hook.
    ///
    /// Clearing comes first: every explicit state beneath the path is deleted, which
    /// is what makes the rewrite below a single value rather than a per-row ancestor
    /// walk - after the clearing, every known descendant inherits exactly what the
    /// changed path says.
    private func commit(
        _ change: PinPolicy.Change, at pathBytes: Data, row: IndexItem,
        markers: inout PinMarkerSet
    ) throws -> (clearedPins: [Data], clearedExclusions: [Data], rewritten: Int) {
        guard let marker = change.newMarker else { return ([], [], 0) }
        let clearedPaths = markers.explicitStatesBelow(pathBytes)
        let clearedPins = clearedPaths.filter { markers.marker(at: $0) == .pinned }
        let clearedExclusions = clearedPaths.filter { markers.marker(at: $0) == .excluded }
        markers.apply(change, at: pathBytes)

        var rewritten = 0
        try index.batch {
            // A row that waits for its path after a server move holds its marker and
            // nothing else, and the system was never told of it: it takes the new marker
            // with no anchor, and goes when the marker does. A marker change clears
            // every marker beneath the path, so every waiting row beneath it goes too.
            try index.dropAwaitingRows(at: pathBytes, includingPath: false)
            var changed = row
            changed.pinState = marker.rawValue
            if changed.hidden == RowBuilder.hiddenAwaitingPath {
                if marker == .inherit {
                    try index.dropAwaitingRows(at: pathBytes, includingPath: true)
                } else {
                    changed.kept = change.keptAfter
                    try index.upsert(changed)
                }
            } else {
                try applyKept(&changed, kept: change.keptAfter)
            }
            rewritten += 1

            for var descendant in try index.items(under: pathBytes) {
                let hadMarker = descendant.pinState != 0
                descendant.pinState = 0
                if !hadMarker && descendant.kept == change.keptAfter { continue }
                try applyKept(&descendant, kept: change.keptAfter)
                rewritten += 1
            }
        }

        // The root set reads the markers just written, so nothing is added to it here.
        // What the refresh does is take the `viewed` and `materialized` reasons off the
        // directories a pinned directory's recursive watch now covers.
        _ = try? refreshRootSet(materializedIdentifiers: nil)
        writePinsSidecar()
        return (clearedPins, clearedExclusions, rewritten)
    }

    /// `sshdrive debug policy <name> <path> eager-keep|lazy|inherit`: the raw marker, for
    /// driving the content policy from a runbook. `pin` and `unpin` are the user-facing
    /// pair, writing the smallest marker change that gives the effect asked for; this
    /// writes whichever of the three states is named and then does exactly what they do
    /// to the subtree. It finds the row as they do: a row the index holds is used as it
    /// is, one that waits for its path after a server move included, and only a missing
    /// one is listed for.
    @discardableResult
    public func setPinState(pathString: String, marker rawMarker: Int64) async throws -> [String: Any] {
        let path = try LocationRuntime.pinPath(pathString)
        var existing = try index.item(path: path.bytes)
        var createdAncestors: [String] = []
        if existing == nil {
            createdAncestors = try await materializeAncestors(of: path)
            existing = try index.item(path: path.bytes)
        }
        guard let row = existing else {
            throw SSHDriveAgentError.noSuchItem.asNSError("No row for \(pathString).")
        }
        var markers = try pinMarkers()
        let marker = PinPolicy.Marker(rawMarker: rawMarker)
        var after = markers
        after.apply(
            PinPolicy.Change(
                situation: markers.situation(of: path.bytes), isNoOp: false, newMarker: marker,
                clearsDescendants: true, keptAfter: false, note: ""),
            at: path.bytes)
        let keptAfter = after.isKept(path.bytes)
        let change = PinPolicy.Change(
            situation: markers.situation(of: path.bytes), isNoOp: false, newMarker: marker,
            clearsDescendants: true, keptAfter: keptAfter, note: "debug policy")
        let outcome = try commit(change, at: path.bytes, row: row, markers: &markers)
        return [
            "identifier": row.identifier,
            "kept": keptAfter,
            "capabilities": (try index.item(path: path.bytes)?.capabilities) ?? 0,
            "metadataVersion": (try index.item(path: path.bytes)?.metadataVersion) ?? "",
            "ancestorRowsCreated": createdAncestors.count,
            "rowsRewritten": outcome.rewritten,
            "awaitingPath": row.hidden == RowBuilder.hiddenAwaitingPath,
        ]
    }

    /// The kept state and everything derived from it, on one row, with its anchor.
    ///
    /// Only `allowsEvicting` and the metadata version move: every other derived field is a
    /// function of the mode and the parent's mode, which a pin does not touch. The metadata
    /// version has to move or the system will not re-read the item at all.
    private func applyKept(_ row: inout IndexItem, kept: Bool) throws {
        row.kept = kept
        row.capabilities =
            kept
            ? row.capabilities & ~LocationRuntime.evictingBit
            : row.capabilities | LocationRuntime.evictingBit
        row.metadataVersion = ItemDerivation.metadataVersion(
            contentVersion: row.contentVersion,
            mode: row.mode, uid: row.uid, gid: row.gid,
            capabilities: row.capabilities, fileSystemFlags: row.fileSystemFlags,
            kept: row.kept, xattrs: row.xattrs)
        try index.upsert(row)
        try index.appendAnchor(identifier: row.identifier, kind: .modified)
    }

    /// `/` and `.` both name the location root; everything else is an ordinary relative
    /// path through the one chokepoint (docs/design/security.md).
    public static func pinPath(_ text: String) throws -> RelativePath {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" || trimmed == "." { return .root }
        return try RelativePath(string: trimmed)
    }

    // MARK: What the pin costs the watcher

    /// Every known directory inside a kept subtree, which is what tier 0 lists on top of
    /// the root set: a pinned root puts the whole location into the recursive part of the
    /// root set, and at tier 0 that is a `readdir` of every directory in the location per
    /// cycle. Excluded subtrees are skipped, since the recursive watch of a kept subtree
    /// skips them. A pinned file has nothing under it and adds nothing here: its parent
    /// is in the root set already.
    ///
    /// Tier 1 needs none of this: the pin roots go to `find` as recursive roots and the
    /// exclusions go with them as `-path ... -prune` globs.
    public func pinnedSubtreeDirectories() throws -> [Data] {
        let markers = try pinMarkers(inForceOnly: true)
        guard !markers.pinRoots.isEmpty else { return [] }
        var out: [Data] = []
        for pin in markers.pinRoots {
            for row in try index.items(under: pin)
            where row.type == "directory" && row.hidden != RowBuilder.hiddenAwaitingPath {
                if markers.isKept(row.path) { out.append(row.path) }
            }
        }
        return out
    }

    /// The `-path <glob> -prune` list one sweep takes: every exclusion that really sits
    /// inside a pinned subtree, spelled the way the sweep spells a root (`./name`).
    public func excludedSweepPaths() throws -> [String] {
        try pinMarkers(inForceOnly: true).prunedExclusions().compactMap(LocationRuntime.utf8Root)
    }

    // MARK: The safety net for kept items

    /// A kept file that turned dataless without our handler having run is **re-asserted**,
    /// not read as an unpin: the agent bumps its metadata version and signals the working
    /// set so the system re-applies the eager policy and fetches it again.
    ///
    /// "Turning" is the operative word. A freshly pinned tree is full of kept files that
    /// are dataless because their eager download has not reached them yet, so only a file
    /// the agent had *seen* materialized in an earlier pass counts - which is what
    /// `keptAndMaterialized` remembers.
    ///
    /// Returns the paths re-asserted, which `status` reports ("3 kept files were evicted
    /// outside SSH Drive and re-downloaded").
    @discardableResult
    public func reassertKeptItems(materializedIdentifiers: [String]?) throws -> [String] {
        guard let materializedIdentifiers else { return [] }
        let now = Set(materializedIdentifiers)
        let gone = keptAndMaterialized.subtracting(now)
        var reasserted: [String] = []
        if !gone.isEmpty {
            try index.batch {
                for identifier in gone.sorted() {
                    guard var row = try index.item(identifier: identifier), row.kept,
                        row.type != "directory"
                    else { continue }
                    // The version has to move for the system to re-read the item at all;
                    // the generation is untouched, since the *content* did not change.
                    try applyKept(&row, kept: true)
                    reasserted.append(String(decoding: row.path, as: UTF8.self))
                }
            }
        }
        // Remember only the kept ones: an unkept file going dataless is the TTL loop or
        // Finder's own "Remove Download" doing exactly what they should.
        var stillKept: Set<String> = []
        for identifier in now {
            if let row = try index.item(identifier: identifier), row.kept, row.type != "directory" {
                stillKept.insert(identifier)
            }
        }
        keptAndMaterialized = stillKept
        if !reasserted.isEmpty {
            keptEvictedOutside += reasserted.count
            Log.agent.error(
                "\(self.location.id, privacy: .public): \(reasserted.count, privacy: .public) kept file(s) were evicted outside SSH Drive; the pin was re-asserted and they will be downloaded again"
            )
        }
        return reasserted
    }

    // MARK: What the eviction loop reads

    /// The index's half of one TTL pass: the rows behind the identifiers the system says
    /// it holds content for. The replica `stat` and the `evictItem` are the loop's, made
    /// outside this actor, so a slow File Provider call never sits in front of an
    /// `item(for:)` fallback or a fetch.
    public func evictionRows(identifiers: [String]) throws -> [EvictionPlan.Candidate] {
        var out: [EvictionPlan.Candidate] = []
        for identifier in identifiers {
            guard let row = try index.item(identifier: identifier) else { continue }
            out.append(StatusIndexReader.candidate(row: row))
        }
        return out
    }

    /// After an eviction the row has no local content any more, so its `last_fetch` is a
    /// lie the next pass would trip over: cleared here, in the one place that knows the
    /// eviction succeeded.
    public func noteEvicted(identifiers: [String]) throws {
        try index.batch {
            for identifier in identifiers {
                guard var row = try index.item(identifier: identifier), row.lastFetch != nil
                else { continue }
                row.lastFetch = nil
                try index.upsert(row)
            }
        }
    }

    /// The Cache line of `status`, and what `evict --all` needs to know before it runs.
    public func cacheReport(candidates: [EvictionPlan.Candidate]) -> [String: Any] {
        let totals = EvictionPlan.totals(candidates)
        return [
            "files": totals.files,
            "bytes": totals.bytes,
            "keptFiles": totals.keptFiles,
            "keptBytes": totals.keptBytes,
            "ttl": location.cacheTTL.rawValue,
            "keptEvictedOutside": keptEvictedOutside,
        ]
    }
}
