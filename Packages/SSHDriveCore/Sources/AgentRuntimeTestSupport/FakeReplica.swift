import AgentRuntime
import Foundation
import Logging
import ProviderCore

/// The system's side of every File Provider call the agent makes, in memory (the
/// `ReplicaControlling` seam, docs/design/testing.md).
///
/// It is deliberately not a fileproviderd: `SystemModel.FileProviderD` is that, and it
/// drives `ProviderCore`. This is the *agent's* view - the domain list, the two
/// enumerators, `evictItem`, the two identifier lookups, a domain's disconnect - recorded
/// so a scenario can assert what the agent asked for and in what order, and scriptable so
/// a refusal, a missing manager, a rename or a disconnect someone else left can be staged.
///
/// Everything is behind one lock and nothing sleeps: the calls are `async` because the
/// protocol is, not because they wait.
public final class FakeReplica: ReplicaControlling, @unchecked Sendable {

    /// One call, as the scenarios name them.
    public enum Call: Equatable, Sendable {
        case domains
        case addDomain(identifier: String, displayName: String, testingModes: [String])
        case removeDomain(identifier: String, mode: DomainRemovalMode)
        case disconnect(locationID: String, reason: String)
        case reconnect(locationID: String)
        case signalEnumerator(locationID: String, container: String)
        case signalErrorResolved(locationID: String)
        case signalCannotSynchronizeResolved(locationID: String)
        case materialized(locationID: String)
        case pending(locationID: String)
        case evict(locationID: String, identifier: String)
        case userVisibleURL(locationID: String, identifier: String)
        case identifierForFile(path: String)
        case stabilize(locationID: String)
        case testingOperations(locationID: String, run: Bool)
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    /// When each of `_calls` was made, on `clock`'s wall clock; empty without a clock.
    private var _callTimes: [Double] = []
    /// The same moments on `clock`'s monotonic clock, which a jump of the wall clock
    /// does not move.
    private var _callUptimes: [Double] = []
    private var _domains: [ReplicaDomain] = []
    /// The domains the system holds disconnected, each with the sentence Finder draws
    /// across the top of the mount's window: the one the domain was first disconnected
    /// with, which a later `disconnect` does not replace until a `reconnect()`.
    private var _disconnected: [String: String] = [:]
    private var _materialized: [String: [String]] = [:]
    private var _pending: [String: [PendingItem]] = [:]
    private var _times: [String: (atime: Double, mtime: Double)] = [:]
    private var _evictionRefusals: [String: [String: Any]] = [:]
    /// How many more times each staged refusal answers before the item becomes evictable.
    /// Nil is "for ever", which is what `refuseEviction` means. A finite count is the
    /// shape of two measured refusals (macOS 26.4, 2026-09-04 and 2026-09-05): the system
    /// is still finishing a modification (`-2008` straight after a `modifyItem` reply), or
    /// has not yet re-read a row whose policy just changed (5-10 s after an unpin), and
    /// the same call a moment later succeeds - which is what the doubling backoff is for.
    private var _refusalsRemaining: [String: Int] = [:]
    /// The agent reading its own mount without TCC, scripted the other way round.
    /// **Measured** on macOS 26.4, 2026-09-04: a launchd agent's `stat` and `open` under
    /// its *own* domain's mount draw no TCC prompt and no `EPERM`, because the access is
    /// evaluated as `kTCCServiceFileProviderDomain` with our domain as the indirect
    /// object. The rule in the model is therefore a **no-op**: nothing is gated, and
    /// `false` here is the measured world. `true` is the counterfactual - "TCC would deny
    /// it" - which no scenario may treat as measured behaviour (TCC is VM-only,
    /// docs/design/testing.md); it exists so a scenario can pin down what our code *does*
    /// if that rule ever changes, which is the thing we control.
    private var _tccDenied = false
    /// A hook on `pendingItems`; see `setOnPendingItems`.
    private var _onPending: (@Sendable (String) -> Void)?
    /// Operations that failed `.cannotSynchronize`, which the system holds until the
    /// provider signals the error resolved: per location, the item and the retry that
    /// replays the operation against the agent.
    private var _throttled: [String: [(identifier: String, retry: Retry)]] = [:]
    /// Every retry a `.cannotSynchronize` signal made, by item identifier, in order.
    private var _cannotSynchronizeRetries: [String] = []
    /// A hook on `materializedIdentifiers`; see `setOnMaterializedIdentifiers`.
    private var _onMaterialized: (@Sendable (String) async -> Void)?
    private var _evicted: [String] = []
    /// A domain the system has no manager for: every call for it answers "no news"
    /// (docs/design/root-set.md), which is never "the user evicted everything".
    private var _unmanaged: Set<String> = []
    /// What `add(domain)` throws, if anything - the 4099 that arrives *after* the call
    /// landed is staged by throwing while still recording the domain.
    private var _addFailure: (error: Error, landsAnyway: Bool)?
    /// The identifiers the system holds for files a scenario put in the mount
    /// (`placeInMount`), by absolute path.
    private var _mountIdentifiers: [String: String] = [:]
    private var _onUserVisibleURL: (@Sendable (String, String) async -> Void)?
    /// Where the mount lives, so `getUserVisibleURL` answers something a `stat` can be
    /// staged against.
    public var mountRoot: URL
    /// When set, every call is stamped with this clock's wall time, so a scenario can ask
    /// not only whether `signalErrorResolved` was sent but whether it came after the
    /// reconnect it belongs to.
    public var clock: (any AgentClock)?

    public init(mountRoot: URL = URL(fileURLWithPath: "/tmp/sshdrive-fake-replica")) {
        self.mountRoot = mountRoot
    }

    // MARK: What a scenario reads

    public var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return _calls
    }

    public func callsMatching(_ predicate: (Call) -> Bool) -> [Call] {
        calls.filter(predicate)
    }

    public var signalledContainers: [String] {
        calls.compactMap {
            if case let .signalEnumerator(_, container) = $0 { return container }
            return nil
        }
    }

    public var resolvedSignalCount: Int {
        calls.filter { if case .signalErrorResolved = $0 { return true } else { return false } }
            .count
    }

    /// How many times the agent signalled `.cannotSynchronize` resolved.
    public var cannotSynchronizeResolvedCount: Int {
        calls.filter {
            if case .signalCannotSynchronizeResolved = $0 { return true } else { return false }
        }.count
    }

    /// Every operation a `.cannotSynchronize` signal retried, by item identifier, in the
    /// order the retries ran.
    public var cannotSynchronizeRetries: [String] {
        lock.lock(); defer { lock.unlock() }
        return _cannotSynchronizeRetries
    }

    /// The items whose operations still wait for a `.cannotSynchronize` signal.
    public func throttledIdentifiers(locationID: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return (_throttled[locationID] ?? []).map(\.identifier)
    }

    public var evictedIdentifiers: [String] {
        lock.lock(); defer { lock.unlock() }
        return _evicted
    }

    public var domainList: [ReplicaDomain] {
        lock.lock(); defer { lock.unlock() }
        return domainsWithTheirState()
    }

    /// Whether the system holds the location's domain disconnected.
    public func isDisconnected(locationID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return _disconnected[locationID] != nil
    }

    /// The sentence Finder draws on the mount's window while the domain is disconnected;
    /// nil while it is connected.
    public func shownReason(locationID: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return _disconnected[locationID]
    }

    /// Every `disconnect` the agent made, and every `reconnect`, for one location, in
    /// order: a reason for a disconnect and nil for a reconnect.
    public func connectionCalls(locationID: String) -> [String?] {
        calls.compactMap {
            switch $0 {
            case let .disconnect(id, reason) where id == locationID: return .some(reason)
            case let .reconnect(id) where id == locationID: return .some(nil)
            default: return nil
            }
        }
    }

    /// Called with the lock held.
    private func domainsWithTheirState() -> [ReplicaDomain] {
        _domains.map {
            var domain = $0
            domain.isDisconnected = _disconnected[$0.identifier] != nil
            return domain
        }
    }

    public func resetCalls() {
        lock.lock(); _calls.removeAll(); _callTimes.removeAll(); _callUptimes.removeAll(); lock.unlock()
    }

    /// Every call with the wall time it was made at. Empty unless `clock` was set before
    /// the calls were made.
    public var timedCalls: [(at: Double, call: Call)] {
        lock.lock(); defer { lock.unlock() }
        guard _callTimes.count == _calls.count else { return [] }
        return zip(_callTimes, _calls).map { ($0, $1) }
    }

    /// Every call with the monotonic time it was made at, for an ordering that has to
    /// hold across a jump of the wall clock. Empty unless `clock` was set before the calls
    /// were made.
    public var monotonicCalls: [(uptime: Double, call: Call)] {
        lock.lock(); defer { lock.unlock() }
        guard _callUptimes.count == _calls.count else { return [] }
        return zip(_callUptimes, _calls).map { ($0, $1) }
    }

    /// Records one call. Called with the lock held.
    private func record(_ call: Call) {
        _calls.append(call)
        if let clock {
            _callTimes.append(clock.now())
            _callUptimes.append(clock.uptime())
        }
    }

    // MARK: What a scenario stages

    public func setMaterialized(_ identifiers: [String], locationID: String) {
        lock.lock(); _materialized[locationID] = identifiers; lock.unlock()
    }

    /// Changes the system has not uploaded, each one uploading and not downloading, as a
    /// failed upload waiting for its retry is.
    public func setPending(_ identifiers: [String], locationID: String) {
        setPendingItems(
            identifiers.map { PendingItem(identifier: $0, isUploading: true, isDownloading: false) },
            locationID: locationID)
    }

    /// The whole pending set, uploads and downloads alike: the system lists an item whose
    /// download has not finished as downloading and not uploading (measured on macOS
    /// 27.2, 2026-12-08).
    public func setPendingItems(_ items: [PendingItem], locationID: String) {
        lock.lock(); _pending[locationID] = items; lock.unlock()
    }

    /// What a retry of a throttled operation does: replays it against the agent - the
    /// `modifyItem` of a refused upload, the listing a pin's eager download asked for -
    /// and answers whether it succeeded.
    public typealias Retry = @Sendable () async -> Bool

    /// An operation that failed `.cannotSynchronize`, with the item it was for already in
    /// the pending set. The system holds it, `next:'never'`, until the provider calls
    /// `signalErrorResolved(.cannotSynchronize)`, which retries it once: a retry that
    /// succeeds takes the item out of the pending set, and one that fails leaves the
    /// operation held as it was.
    public func throttle(_ identifier: String, locationID: String, retry: @escaping Retry) {
        lock.lock()
        _throttled[locationID, default: []].append((identifier, retry))
        lock.unlock()
    }

    /// The replica's own atime and mtime for one item, which the TTL rule reads before
    /// deciding (docs/design/eviction.md; an eviction moves atime, so it is read first).
    public func setReplicaTimes(
        identifier: String, atime: Double, mtime: Double, locationID: String
    ) {
        lock.lock()
        _times[url(locationID: locationID, identifier: identifier).path] = (atime, mtime)
        lock.unlock()
    }

    /// Refuse an eviction, field by field, the way the system does. The code says
    /// nothing about why - `-2008` answers both a pending upload and a kept item
    /// (measured on macOS 26.4, 2026-09-04) - so this takes the whole dictionary.
    ///
    /// `times` is how many calls are refused before the item becomes evictable; nil, the
    /// default, refuses for ever. A finite count is what the eviction's doubling backoff
    /// is written against.
    public func refuseEviction(identifier: String, report: [String: Any], times: Int? = nil) {
        lock.lock()
        _evictionRefusals[identifier] = report
        if let times { _refusalsRemaining[identifier] = times }
        lock.unlock()
    }

    public func allowEviction(identifier: String) {
        lock.lock()
        _evictionRefusals.removeValue(forKey: identifier)
        _refusalsRemaining.removeValue(forKey: identifier)
        lock.unlock()
    }

    /// The agent reading its own mount without TCC, the other way round: the
    /// counterfactual in which TCC denies the agent its own domain's mount, so
    /// `getUserVisibleURL` and the `lstat` behind it fail with `EPERM`. **Never a
    /// measurement** - the measured answer is that the access is allowed silently
    /// (see `_tccDenied`) - only a way to ask what our code does with a denial it has
    /// never seen.
    public func setTCCDenial(_ value: Bool = true) {
        lock.lock(); _tccDenied = value; lock.unlock()
    }

    /// `EPERM` as a `stat` under a denied mount would report it.
    public static func tccDenial(path: String) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain, code: Int(EPERM),
            userInfo: [
                NSLocalizedDescriptionKey: "Operation not permitted",
                NSFilePathErrorKey: path,
            ])
    }

    /// A disconnect someone other than this agent left on the domain: the extension's when
    /// it could not reach the agent, or one an agent that has since exited made. The
    /// system holds it until a `reconnect()` or the next `add(domain)`.
    public func stageDisconnect(locationID: String, reason: String) {
        lock.lock(); _disconnected[locationID] = reason; lock.unlock()
    }

    /// A reconnect someone other than this agent made.
    public func stageReconnect(locationID: String) {
        lock.lock(); _disconnected[locationID] = nil; lock.unlock()
    }

    /// No manager for this domain: it is being added or removed.
    public func setUnmanaged(_ locationID: String, _ value: Bool = true) {
        lock.lock()
        if value { _unmanaged.insert(locationID) } else { _unmanaged.remove(locationID) }
        lock.unlock()
    }

    /// `add(domain)` may report `NSCocoaErrorDomain` 4099 *after* the call has landed.
    /// `landsAnyway` is that case; `false` is a domain that really is not there.
    public func failNextAdd(with error: Error, landsAnyway: Bool) {
        lock.lock(); _addFailure = (error, landsAnyway); lock.unlock()
    }

    /// Puts a file, or a directory, at `path` under the domain root of the mount, known to
    /// the system by `identifier`: an item the system has listed and still shows, which is
    /// what the reconcile walk reads (docs/design/item-index.md). The directories above it
    /// must have been placed first.
    public func placeInMount(
        _ path: String, identifier: String, locationID: String, isDirectory: Bool = false
    ) throws {
        let item = placedURL(path, locationID: locationID)
        try FileManager.default.createDirectory(
            at: isDirectory ? item : item.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        if !isDirectory { try Data("held in the replica\n".utf8).write(to: item) }
        lock.withLock { _mountIdentifiers[Self.spelling(of: item)] = identifier }
    }

    /// One spelling for every path to the same item: the directories above the last
    /// component resolved, the last never followed, since an item in the mount may be a
    /// link. The system answers for any spelling of a path, and on macOS a listing of a
    /// directory under `/var` or `/tmp` names its entries under `/private`.
    private static func spelling(of url: URL) -> String {
        url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent).path
    }

    /// Runs on every `userVisibleURL`, with the location and the identifier, before the
    /// answer is given, and is awaited: the domain root's URL is the reconcile walk's first
    /// question, so a scenario may hold the walk there. Nil clears it.
    public func setOnUserVisibleURL(_ body: (@Sendable (String, String) async -> Void)?) {
        lock.withLock { _onUserVisibleURL = body }
    }

    /// Where `placeInMount` puts `path`.
    public func placedURL(_ path: String, locationID: String) -> URL {
        url(locationID: locationID, identifier: ProviderItemIdentifier.rootContainer.rawValue)
            .appendingPathComponent(path)
    }

    private func url(locationID: String, identifier: String) -> URL {
        mountRoot.appendingPathComponent(locationID).appendingPathComponent(identifier)
    }

    // MARK: ReplicaControlling

    public func domains() async throws -> [ReplicaDomain] {
        lock.withLock {
            record(.domains)
            return domainsWithTheirState()
        }
    }

    /// The same identifier with a new display name **renames in place**. The replica's
    /// materialized set, its pending set and its atimes are untouched, which is exactly
    /// what `aNicknameRenamesTheDomainInPlace` asserts. It also lifts a `.temporary`
    /// disconnect, as `reconnect()` does (measured on macOS 27.2, 2026-12-09).
    public func addDomain(_ domain: ReplicaDomain, testingModes: [String]) async throws {
        let failure = lock.withLock { () -> (error: Error, landsAnyway: Bool)? in
            record(
                .addDomain(
                    identifier: domain.identifier, displayName: domain.displayName,
                    testingModes: testingModes))
            let failure = _addFailure
            _addFailure = nil
            var added = domain
            added.isDisconnected = false
            if let index = _domains.firstIndex(where: { $0.identifier == domain.identifier }) {
                _domains[index] = added
            } else {
                _domains.append(added)
            }
            _disconnected[domain.identifier] = nil
            if let failure, !failure.landsAnyway {
                _domains.removeAll { $0.identifier == domain.identifier }
            }
            return failure
        }
        if let failure { throw failure.error }
    }

    /// Where a removal under `.preserveDownloadedUserData` says it put a domain's files.
    /// The system chooses the real folder; this one only has to be predictable.
    public func preservedPath(for domain: ReplicaDomain) -> String {
        mountRoot.deletingLastPathComponent()
            .appendingPathComponent("Preserved \(domain.displayName)").path
    }

    /// The domain's replica goes with it, in either mode: its materialized set and every
    /// change it held for upload. A preserved copy is a folder outside the domain. This is
    /// what `remove`, and a `set` that re-creates the domain, cost (docs/design/cli.md).
    public func removeDomain(
        _ domain: ReplicaDomain, mode: DomainRemovalMode
    ) async throws -> String? {
        lock.withLock {
            record(.removeDomain(identifier: domain.identifier, mode: mode))
            _domains.removeAll { $0.identifier == domain.identifier }
            _materialized[domain.identifier] = nil
            _pending[domain.identifier] = nil
            _disconnected[domain.identifier] = nil
        }
        return mode == .preserveDownloadedUserData ? preservedPath(for: domain) : nil
    }

    /// The domain stays where it is, every request for it is answered by the system,
    /// and Finder draws the sentence it was first disconnected with. A second
    /// disconnect changes nothing Finder draws.
    public func disconnect(locationID: String, reason: String) async throws {
        try lock.withLock {
            record(.disconnect(locationID: locationID, reason: reason))
            guard !_unmanaged.contains(locationID),
                _domains.contains(where: { $0.identifier == locationID })
            else { throw SSHDriveFakeReplicaError.noDomain(locationID) }
            if _disconnected[locationID] == nil { _disconnected[locationID] = reason }
        }
    }

    public func reconnect(locationID: String) async throws {
        try lock.withLock {
            record(.reconnect(locationID: locationID))
            guard !_unmanaged.contains(locationID),
                _domains.contains(where: { $0.identifier == locationID })
            else { throw SSHDriveFakeReplicaError.noDomain(locationID) }
            _disconnected[locationID] = nil
        }
    }

    public func signalEnumerator(
        locationID: String, container: ProviderItemIdentifier
    ) async throws {
        lock.withLock {
            record(
                .signalEnumerator(locationID: locationID, container: container.rawValue))
        }
    }

    public func signalErrorResolved(locationID: String) async throws {
        lock.withLock { record(.signalErrorResolved(locationID: locationID)) }
    }

    /// Every operation in the domain that failed `.cannotSynchronize` is retried once, at
    /// once, and nothing else is.
    public func signalCannotSynchronizeResolved(locationID: String) async throws {
        let held = lock.withLock {
            record(.signalCannotSynchronizeResolved(locationID: locationID))
            return _throttled.removeValue(forKey: locationID) ?? []
        }
        var stillHeld: [(identifier: String, retry: Retry)] = []
        for operation in held {
            lock.withLock { _cannotSynchronizeRetries.append(operation.identifier) }
            if await operation.retry() {
                lock.withLock {
                    _pending[locationID]?.removeAll { $0.identifier == operation.identifier }
                }
            } else {
                stillHeld.append(operation)
            }
        }
        lock.withLock {
            _throttled[locationID] = stillHeld + (_throttled[locationID] ?? [])
        }
    }

    public func materializedIdentifiers(locationID: String) async -> [String]? {
        let (hook, unmanaged, answer) = lock.withLock {
            record(.materialized(locationID: locationID))
            return (
                _onMaterialized, _unmanaged.contains(locationID), _materialized[locationID] ?? [])
        }
        // Awaited with the lock down, exactly like `pendingItems`' hook. This is the one
        // File Provider call `status` can still make for a location whose materialized set
        // nothing has published recently, so it is where
        // `aStuckLocationPrintsANoteAndNotTheReport` parks a location to watch the
        // per-location deadline fire (docs/design/cli.md).
        await hook?(locationID)
        return unmanaged ? nil : answer
    }

    /// Runs on every `materializedIdentifiers`, before the answer is given, and is
    /// awaited - so a scenario may park the call there. Nil clears it.
    public func setOnMaterializedIdentifiers(_ body: (@Sendable (String) async -> Void)?) {
        lock.lock(); _onMaterialized = body; lock.unlock()
    }

    public func pendingItems(locationID: String) async -> [PendingItem]? {
        let (hook, unmanaged, answer) = lock.withLock {
            record(.pending(locationID: locationID))
            return (_onPending, _unmanaged.contains(locationID), _pending[locationID] ?? [])
        }
        // Called with the lock down, so a hook may call back in. This is the first thing
        // `ChangeDetector.runCycle` asks the replica for after it starts its own
        // stopwatch, which is where a scenario hangs the clock advance that makes a cycle
        // *take* time without taking it.
        hook?(locationID)
        return unmanaged ? nil : answer
    }

    /// Runs on every `pendingItems`, before the answer is given. Nil clears it.
    public func setOnPendingItems(_ body: (@Sendable (String) -> Void)?) {
        lock.lock(); _onPending = body; lock.unlock()
    }

    public func evict(locationID: String, identifier: String) async -> [String: Any] {
        lock.withLock { () -> [String: Any] in
            record(.evict(locationID: locationID, identifier: identifier))
            if let refusal = _evictionRefusals[identifier] {
                if let remaining = _refusalsRemaining[identifier] {
                    if remaining <= 1 {
                        _refusalsRemaining.removeValue(forKey: identifier)
                        _evictionRefusals.removeValue(forKey: identifier)
                    } else {
                        _refusalsRemaining[identifier] = remaining - 1
                    }
                }
                var report = refusal
                report["evicted"] = false
                return report
            }
            _evicted.append(identifier)
            _materialized[locationID]?.removeAll { $0 == identifier }
            return ["evicted": true]
        }
    }

    public func userVisibleURL(locationID: String, identifier: String) async throws -> URL {
        let hook = lock.withLock { _onUserVisibleURL }
        await hook?(locationID, identifier)
        return try lock.withLock { () throws -> URL in
            record(.userVisibleURL(locationID: locationID, identifier: identifier))
            if _unmanaged.contains(locationID) {
                throw SSHDriveFakeReplicaError.noDomain(locationID)
            }
            // The agent reading its own mount without TCC is a **no-op rule**: the
            // measured world has no gate here at all, so this returns the URL and the TTL
            // loop's `lstat` behind it just works. The throw is the scripted
            // counterfactual and nothing else.
            if _tccDenied {
                throw FakeReplica.tccDenial(
                    path: url(locationID: locationID, identifier: identifier).path)
            }
            return url(locationID: locationID, identifier: identifier)
        }
    }

    public func identifierForUserVisibleFile(at url: URL, locationID: String) async -> String? {
        let domain = mountRoot.appendingPathComponent(locationID)
        let spelled = (path: Self.spelling(of: url), domain: Self.spelling(of: domain))
        return lock.withLock { () -> String? in
            record(.identifierForFile(path: url.path))
            if let placed = _mountIdentifiers[spelled.path] { return placed }
            for (path, root) in [(url.path, domain.path), (spelled.path, spelled.domain)]
            where path.hasPrefix(root + "/") {
                return String(path.dropFirst(root.count + 1))
            }
            return nil
        }
    }

    public func replicaTimes(url: URL) -> (atime: Double, mtime: Double)? {
        lock.lock(); defer { lock.unlock() }
        // The `lstat` of our own mount is ungated; under the scripted denial it is the
        // `EPERM` a `stat` would return, which reaches the caller as "no times".
        if _tccDenied { return nil }
        return _times[url.path]
    }

    public func statReport(url: URL, readFirst: Bool) -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        if _tccDenied {
            return [
                "path": url.path, "read": readFirst,
                "error": FakeReplica.tccDenial(path: url.path).localizedDescription,
            ]
        }
        guard let times = _times[url.path] else { return ["path": url.path, "read": readFirst] }
        return [
            "path": url.path, "read": readFirst,
            "atime": Int(times.atime), "mtime": Int(times.mtime),
        ]
    }

    public func stabilize(locationID: String) async throws -> [String: Any] {
        lock.withLock { () -> [String: Any] in
            record(.stabilize(locationID: locationID))
            return ["stabilizeSeconds": 0, "waitForChangesSeconds": 0]
        }
    }

    public func testingOperations(locationID: String, run: Bool) async throws -> [String: Any] {
        lock.withLock { () -> [String: Any] in
            record(.testingOperations(locationID: locationID, run: run))
            return ["available": []]
        }
    }

    public func describe(error: Error) -> [String: Any] {
        let nsError = error as NSError
        return [
            "errorDomain": nsError.domain,
            "errorCode": nsError.code,
            "errorDescription": nsError.localizedDescription,
        ]
    }
}

public enum SSHDriveFakeReplicaError: Error, LocalizedError {
    case noDomain(String)

    public var errorDescription: String? {
        switch self {
        case .noDomain(let id): return "The system has no domain \(id)."
        }
    }
}
