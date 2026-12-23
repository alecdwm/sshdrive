import Foundation
import ProviderCore

/// What an `evictItem` answered. This is a value and not a boolean because `-2008`
/// comes back for a pending upload and for a kept item alike, so the caller cannot read
/// a reason out of it, and the parent of a pending item fails with a different error
/// again (measured on macOS 26.4, 2026-09-04).
public enum EvictionOutcome: Equatable, Sendable {
    case evicted(count: Int)
    case refused(domain: String, code: Int, message: String)

    public var didEvict: Bool {
        if case .evicted = self { return true }
        return false
    }

    public var code: Int? {
        if case .refused(_, let code, _) = self { return code }
        return nil
    }
}

extension ModelDomain {

    // MARK: Fetching content

    /// One `fetchContents`.
    ///
    /// A foreground open is admitted whatever else is in flight - eight files opened at
    /// once from a shell arrived as eight simultaneous calls (measured on macOS 26.4,
    /// 2026-09-04). The ceiling of six concurrent fetches is the *eager* pass's and is
    /// applied in `runEagerPass` below.
    ///
    /// The system **never re-issues** a failed fetch (measured on macOS 26.4,
    /// 2026-09-04). There is no interval to model and no timer to advance; a second
    /// read produces a second call and nothing else does.
    public func fetchContents(
        _ identifier: ProviderItemIdentifier, foreground: Bool = true,
        completion: (() -> Void)? = nil
    ) {
        let service = liveProvider()
        calls.append(.fetchContents(identifier: identifier.rawValue, foreground: foreground))
        fetchesIssued.append(identifier)
        fetchesInFlight += 1
        peakFetchesInFlight = max(peakFetchesInFlight, fetchesInFlight)
        let sink = FileHandle(forWritingAtPath: "/dev/null")
        service.fetchContents(
            identifier: identifier, requestedVersion: nil, isFileViewerRequest: foreground,
            isSystemRequest: !foreground, into: sink ?? FileHandle.nullDevice,
            transferID: "f-\(identifier.rawValue)"
        ) { [weak self] result in
            guard let self else { return }
            self.fetchesInFlight -= 1
            switch result {
            case .success(let view):
                self.materialize(view)
            case .failure:
                self.fetchFailures.append(identifier)
            }
            completion?()
        }
        clock.drain()
    }

    /// The bytes landed. This is the one place tags are rebuilt, and the one place they
    /// are lost.
    ///
    /// The system rebuilds the tags xattr from the item's own `tagData` on every
    /// re-download, so an item that returns none comes back **without the user's tags**;
    /// ordinary extended attributes are metadata, not content, and survive (both measured
    /// on macOS 26.4, 2026-09-04).
    private func materialize(_ view: ItemView) {
        replica.ingest(view)
        replica.mutate(view.identifier) { item in
            item.isDownloaded = true
            item.lastFetch = self.clock.now()
            item.tagData = view.tagData
            if let tagData = view.tagData {
                item.extendedAttributes[Self.tagsXattrName] = tagData
            } else {
                item.extendedAttributes.removeValue(forKey: Self.tagsXattrName)
            }
        }
        // Something in the system advances a materialized file's atime minutes after the
        // fetch, with no read of ours near it (measured on macOS 26.4, 2026-09-05). The
        // one measurement is a file fetched 280 s earlier whose atime was 23 s old, so
        // the model schedules exactly one deferred advance at that gap. confidence: one
        // file, one reading.
        let deferral = quirks.duration(.atimeIsAdvancedDeferred)
        let identifier = view.identifier
        clock.schedule(after: deferral) { [weak self] in
            guard let self else { return }
            // atime follows the `relatime` rule on APFS and its write is deferred, so the
            // advance only happens while the file is still there and still materialized.
            guard self.replica.item(identifier)?.isDownloaded == true else { return }
            self.replica.mutate(identifier) { $0.atime = self.clock.now() }
        }
    }

    /// The xattr name Finder tags live under in the replica. They never reach the
    /// extension as one.
    public static let tagsXattrName = "com.apple.metadata:_kMDItemUserTags"

    // MARK: The eager pass

    /// The background-download scheduler doing what an eager `contentPolicy` asks for.
    ///
    /// It pulls a whole subtree **including subfolders nothing has ever listed** - a
    /// folder with no index row at all was asked for and its eight files came down in the
    /// same pass - so the model enumerates an unvisited eager directory rather than
    /// skipping it. The root container is not a special case: an eager policy on it
    /// downloads the whole location. An explicit `.downloadLazily` beats an eager
    /// ancestor, which `Replica.effectivePolicy` resolves by nearness. All three measured
    /// on macOS 26.4, 2026-09-04.
    ///
    /// Latency is deliberately not modelled: the scheduler took 8-90 s to start an eager
    /// fetch on an idle headless Mac (measured on macOS 26.4, 2026-09-04), and a latency
    /// claim needs a Mac somebody is using.
    public func runEagerPass() {
        var progressed = true
        var rounds = 0
        while progressed, rounds < 64 {
            rounds += 1
            progressed = false
            for item in eagerCandidates() {
                guard replica.effectivePolicy(of: item.identifier)
                    == .downloadEagerlyAndKeepDownloaded
                else { continue }
                if item.isDirectory, !enumeratedContainers.contains(item.identifier) {
                    openFolder(item.identifier)
                    progressed = true
                }
            }
            if drainEagerQueue() { progressed = true }
        }
    }

    private func eagerCandidates() -> [ReplicaItem] {
        var targets = replica.descendants(of: .rootContainer)
        if let root = replica.item(.rootContainer) { targets.insert(root, at: 0) }
        return targets
    }

    /// Everything eager and not yet downloaded, fetched in **strict batches of six**:
    /// six go out, and the seventh only after one of them comes back (measured on
    /// macOS 26.4, 2026-09-04, over 38 transfers).
    private func drainEagerQueue() -> Bool {
        let ceiling = quirks.int(.concurrentFetchCeiling)
        let wanted = eagerCandidates()
            .filter {
                !$0.isDirectory && !$0.isDownloaded && !fetchFailures.contains($0.identifier)
                    && replica.effectivePolicy(of: $0.identifier) == .downloadEagerlyAndKeepDownloaded
            }
            .map(\.identifier)
        guard !wanted.isEmpty else { return false }
        var remaining = wanted
        while !remaining.isEmpty {
            let batch = Array(remaining.prefix(ceiling))
            remaining.removeFirst(batch.count)
            fetchBatchSizes.append(batch.count)
            var outstanding = batch.count
            for identifier in batch {
                fetchContents(identifier, foreground: false) { outstanding -= 1 }
            }
            // Whatever the agent's own delay is, the batch is not exceeded: the model
            // never has more than `ceiling` of them open, which is the assertion.
            while outstanding > 0, clock.runNextDue() {}
            if outstanding > 0 { break }
        }
        return true
    }

    // MARK: The replica lookup

    /// `getUserVisibleURL` plus one `lstat` of the replica - the *only* thing that starts
    /// an unseen ancestor chain (measured on macOS 26.4, 2026-09-04). Reporting the same
    /// ancestors through the working set ingests nothing, because the system has nowhere
    /// to put an item whose parent it does not hold; `Replica.droppedForUnknownParent`
    /// counts those.
    public func userVisibleURL(of identifier: ProviderItemIdentifier) -> String? {
        guard let path = replica.path(of: identifier) else { return nil }
        return "/Users/model/Library/CloudStorage/\(mountDirectoryName)/\(path)"
    }

    /// The `lstat` the agent does after `getUserVisibleURL`. It instantiates the item and
    /// every ancestor of it in the replica, asking the extension for each one, which is
    /// what makes the eager policy on a never-listed path take effect at all.
    @discardableResult
    public func lstatUserVisible(_ identifier: ProviderItemIdentifier) -> ReplicaItem? {
        var chain: [ItemView] = []
        var cursor = identifier
        var guardCount = 0
        while !replica.contains(cursor), guardCount < 64 {
            guardCount += 1
            guard case .success(let view) = item(for: cursor) else { return nil }
            chain.append(view)
            if view.parentIdentifier == cursor { break }
            cursor = view.parentIdentifier
        }
        // Top down, so every parent is in place before its child - which is exactly the
        // condition `Replica.ingest` refuses to work without.
        for view in chain.reversed() { replica.ingest(view) }
        return replica.item(identifier)
    }

    // MARK: Eviction

    /// `NSFileProviderManager.evictItem`.
    ///
    /// The order of the refusals is the order they were measured in, and each one says
    /// the behaviour it models. Nothing here interprets a code, because the same `-2008`
    /// answers a pending upload and a kept item, so a code cannot be interpreted.
    @discardableResult
    public func evictItem(_ identifier: ProviderItemIdentifier) -> EvictionOutcome {
        calls.append(.evictItem(identifier: identifier.rawValue))
        let outcome = evictionOutcome(for: identifier)
        evictionAttempts.append((identifier, outcome))
        if case .evicted = outcome { applyEviction(to: identifier) }
        return outcome
    }

    private func evictionOutcome(for identifier: ProviderItemIdentifier) -> EvictionOutcome {
        let subtree = [identifier] + replica.descendants(of: identifier).map(\.identifier)

        // An eviction issued straight after a `modifyItem` reply is refused -2008 - the
        // system is still finishing the modification (measured on macOS 26.4,
        // 2026-09-04). The same call seconds later succeeds, and the first retry has
        // always been enough, so the model refuses exactly the first attempt after a
        // reply. confidence: the window was never measured, only its effect.
        if settlingAfterModify.contains(identifier) {
            settlingAfterModify.remove(identifier)
            return .refused(
                domain: "NSFileProviderErrorDomain", code: -2008,
                message: "The item is still being modified.")
        }

        // For 5-10 s after an unpin the system has not re-read the rows whose policy
        // changed, and the eviction fails naming no reason. The root container did not
        // become evictable within the minute that was measured (measured on macOS
        // 26.4, 2026-09-05).
        if let unpinned = lastUnpinAt {
            let window =
                identifier == .rootContainer
                ? quirks.duration(.unpinSettleWindowForTheRoot)
                : quirks.duration(.unpinSettleWindow)
            if clock.now() - unpinned < window {
                return .refused(
                    domain: "NSCocoaErrorDomain", code: 256,
                    message: "The file couldn't be opened.")
            }
        }

        // A pending upload refuses -2008. On the *parent directory* of one it is a
        // different error entirely: NSCocoaErrorDomain 4101 with an underlying
        // contentVersionMismatch, not the -2006 the header promises (measured on macOS
        // 26.4, 2026-09-04).
        let pending = Set(queued.map(\.identifier))
        if pending.contains(identifier) {
            return .refused(
                domain: "NSFileProviderErrorDomain", code: -2008,
                message: "The item has unsynced edits.")
        }
        if subtree.dropFirst().contains(where: { pending.contains($0) }) {
            return .refused(
                domain: "NSCocoaErrorDomain", code: quirks.int(.parentOfAPendingItemFailsOpaquely),
                message:
                    "Couldn't communicate with a helper application. "
                    + "(libfssync.VFSFileTree.ItemNotFoundReason 5 contentVersionMismatch)")
        }

        // A link stays in the materialized set and refuses its own eviction with the same
        // -2008 (measured on macOS 27.3, 2026-12-23). confidence: only a call naming the
        // link was seen, so one on a directory above it is left to the rules below.
        if replica.item(identifier)?.isSymlink == true, quirks.bool(.aLinkIsNeverEvicted) {
            return .refused(
                domain: "NSFileProviderErrorDomain", code: -2008,
                message: "The item could not be evicted.")
        }

        // The item's **effective** content policy, inherited from an eager ancestor, is
        // what refuses it - not `allowsEvicting`, which the system puts back anyway. The
        // code is the same -2008 as a pending upload, so the loop cannot tell a pin from
        // a queued write (measured on macOS 26.4, 2026-09-04).
        if replica.effectivePolicy(of: identifier) == .downloadEagerlyAndKeepDownloaded {
            return .refused(
                domain: "NSFileProviderErrorDomain", code: -2008,
                message: "The item is kept downloaded.")
        }
        // On the root container the call fails **as a whole** the moment it
        // meets a kept child; it does not evict the rest (measured on macOS
        // 26.4, 2026-09-05).
        if identifier == .rootContainer || replica.item(identifier)?.isDirectory == true {
            if subtree.dropFirst().contains(where: {
                replica.effectivePolicy(of: $0) == .downloadEagerlyAndKeepDownloaded
            }) {
                return .refused(
                    domain: "NSFileProviderErrorDomain", code: -2008,
                    message: "A child of the container is kept downloaded.")
            }
        }

        // Otherwise it evicts, and it evicts a **directory recursively** - 11
        // materialized items to 0 from one call - and works on the root container
        // (measured on macOS 26.4, 2026-09-04).
        let evicted = subtree.filter { replica.item($0)?.isDownloaded == true }
        return .evicted(count: evicted.count)
    }

    private func applyEviction(to identifier: ProviderItemIdentifier) {
        for target in [identifier] + replica.descendants(of: identifier).map(\.identifier) {
            replica.mutate(target) { item in
                guard item.isDownloaded else { return }
                item.isDownloaded = false
                // An eviction moves atime, which is why the TTL loop has to read it
                // *before* it evicts.
                item.atime = self.clock.now()
                // Extended attributes are metadata, not content, and are preserved on
                // the dataless file.
            }
        }
    }

    /// The agent's retried eviction (docs/design/writes.md): a doubling backoff from
    /// 0.25 s, given up after seven attempts. It is the agent's loop, not the system's,
    /// and it lives here so a scenario can drive it against the model's refusals - the
    /// shipping copy is `AgentRuntime`'s.
    @discardableResult
    public func evictWithBackoff(
        _ identifier: ProviderItemIdentifier, attempts: Int = 7, firstDelay: Double = 0.25
    ) -> (outcome: EvictionOutcome, tries: Int) {
        var delay = firstDelay
        var outcome = evictItem(identifier)
        var tries = 1
        while !outcome.didEvict, tries < attempts {
            clock.advance(delay)
            delay *= 2
            outcome = evictItem(identifier)
            tries += 1
        }
        return (outcome, tries)
    }
}
