import Foundation
import AgentCore
import Config
import Index
import Logging
import XPCProtocols

/// The TTL cache-eviction loop and the timer that drives it (docs/design/eviction.md).
///
/// One per location, beside the change detector and for the same reason: it makes File
/// Provider calls that can take seconds (the materialized enumerator, a `getUserVisibleURL`
/// and an `evictItem` per file) and none of them may sit in front of an `item(for:)`
/// fallback or a fetch. It asks `LocationRuntime` only for rows and gives it back only the
/// identifiers it evicted; `EvictionPlan` makes every decision in between.
///
/// The whole loop is: every five minutes, for each mounted domain whose `cacheTTL` is not
/// `never`, walk `enumeratorForMaterializedItems()`, `lstat` each replica file **before**
/// deciding (an eviction moves atime), and `evictItem` anything whose last use is older
/// than the TTL. Kept items are skipped by us; pending uploads are refused by the system,
/// so they need no check of ours.
public actor CacheEvictor {
    /// Every 5 minutes.
    public static let interval: TimeInterval = 300

    public let locationID: String
    private let runtime: LocationRuntime
    private let environment: AgentEnvironment
    private var ttl: CacheTTL
    private var loop: Task<Void, Never>?
    /// When the last pass ended, on the clock that counts sleep: the five minutes are time,
    /// asleep or not, and no step of the wall clock moves them. The TTL itself is measured
    /// on the times the index stores, which are the wall clock's (docs/design/eviction.md).
    private var lastRun: Double = 0
    private var running = false
    /// What the last pass did, for `status` and for the runbook.
    public private(set) var lastPass: [String: Any] = [:]
    /// `sshdrive debug ttl <name> --seconds N`: the TTL in seconds, overriding the
    /// location's `cacheTTL` for this process only.
    ///
    /// The shortest real value is `15m`, and a runbook that had to wait a quarter of an
    /// hour per assertion would be run once and never again. The override changes the
    /// number the rule is applied to and nothing else - the pass, the `stat`s, the
    /// `evictItem`s and every skip are the ordinary ones - which is the same bargain
    /// `debug watch --clock-skew` makes for the sweep window.
    private var ttlOverrideSeconds: Double?

    public init(
        locationID: String, runtime: LocationRuntime, ttl: CacheTTL,
        environment: AgentEnvironment = .unconfigured
    ) {
        self.locationID = locationID
        self.runtime = runtime
        self.ttl = ttl
        self.environment = environment
    }

    // MARK: Lifecycle

    public func start() {
        guard loop == nil else { return }
        // The first pass is one interval away, not at startup: a location that has just
        // mounted has just been listed, and the agent has no atime for anything yet.
        let clock = environment.clock
        lastRun = clock.continuousTime()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let wait = await self.secondsUntilNextPass()
                if wait > 0 {
                    await clock.sleep(seconds: min(wait, 30))
                    continue
                }
                _ = await self.runPass(reason: "timer")
            }
        }
        Log.agent.notice(
            "\(self.locationID, privacy: .public): the cache eviction loop is running, TTL \(self.ttl.rawValue, privacy: .public)"
        )
    }

    /// Cancels the loop and returns when the pass it was running has finished, for the
    /// same reason `ChangeDetector.stop()` does: the caller's next move is to shut the
    /// transport down, and a pass that outlives the call evicts against it.
    public func stop() async {
        let running = loop
        loop = nil
        running?.cancel()
        await running?.value
    }

    /// `sshdrive set <name> cache-ttl <value>` takes effect at once rather than at the next
    /// restart: the loop reads it on every pass.
    public func setTTL(_ value: CacheTTL) {
        ttl = value
        Log.agent.notice(
            "\(self.locationID, privacy: .public): cache TTL is now \(value.rawValue, privacy: .public)"
        )
    }

    public func setTTLOverride(seconds: Double?) {
        ttlOverrideSeconds = seconds
        Log.agent.notice(
            "\(self.locationID, privacy: .public): TTL override \(seconds.map { "\($0)s" } ?? "off", privacy: .public)"
        )
    }

    /// The seconds the rule is applied to: the override when a debug hook set one, and the
    /// location's `cacheTTL` otherwise. `never` is nil and evicts nothing.
    private var effectiveTTLSeconds: TimeInterval? {
        if let ttlOverrideSeconds { return ttlOverrideSeconds }
        return ttl.seconds
    }

    /// How long until the timer's next pass, for the loop and for `status`.
    public func secondsUntilNextPass() -> Double {
        max(0, lastRun + CacheEvictor.interval - environment.clock.continuousTime())
    }

    // MARK: One pass

    /// One walk of the materialized set: the timer's pass, and the one `sshdrive evict
    /// <name>` triggers on demand. `sshdrive evict <name> <path>` is `evictPath`.
    ///
    /// `now` is the wall-clock time the TTL is measured against, because the times it is
    /// measured from - the last fetch the index stores, the replica's mtime - are the wall
    /// clock's.
    @discardableResult
    public func runPass(
        reason: String, now: Double? = nil
    ) async -> [String: Any] {
        guard !running else { return ["skipped": "a pass is already running"] }
        running = true
        let clock = environment.clock
        defer { running = false; lastRun = clock.continuousTime() }
        let now = now ?? clock.now()
        // A `pins.json` write that failed is tried again on every pass until one
        // succeeds (docs/design/pinning.md).
        await runtime.retryPinsSidecar()

        let started = clock.uptime()
        guard let identifiers = await environment.replica.materializedIdentifiers(
            locationID: locationID)
        else {
            // No manager for the domain: it is being added or removed. "No news", never
            // "the user evicted everything".
            return ["skipped": "the system has no domain for this location"]
        }
        runtime.materialized.record(identifiers, at: clock.continuousTime())
        let candidates = await withTimes(await rows(for: identifiers))
        let decisions = EvictionPlan.decide(candidates, ttl: effectiveTTLSeconds, now: now)
        let wanted = decisions.filter(\.evict).sorted { $0.lastUse < $1.lastUse }

        var evicted: [String] = []
        var refused: [[String: Any]] = []
        for decision in wanted {
            let report = await environment.replica.evict(
                locationID: locationID, identifier: decision.candidate.identifier)
            if report["evicted"] as? Bool == true {
                evicted.append(decision.candidate.identifier)
                Log.agent.notice(
                    "\(self.locationID, privacy: .public): evicted \(decision.candidate.path, privacy: .public), unused for \(Int(decision.ageSeconds), privacy: .public)s (atime \(Int(now - (decision.candidate.atime ?? 0)), privacy: .public)s ago, not decided on)"
                )
            } else {
                // Ignore the refusal, log and move on: the code says nothing about why,
                // and the pass comes round again in five minutes.
                var entry: [String: Any] = ["path": decision.candidate.path]
                entry["error"] = report["errorDescription"] as? String ?? "refused"
                entry["code"] = report["errorCode"] as? Int ?? 0
                refused.append(entry)
                Log.agent.debug(
                    "\(self.locationID, privacy: .public): \(decision.candidate.path, privacy: .public) refused eviction: \(entry["error"] as? String ?? "", privacy: .public)"
                )
            }
        }
        if !evicted.isEmpty { try? await runtime.noteEvicted(identifiers: evicted) }

        let totals = EvictionPlan.totals(candidates)
        let pass: [String: Any] = [
            "reason": reason,
            "at": clock.now(),
            "seconds": (clock.uptime() - started).rounded(toPlaces: 3),
            "ttl": ttlOverrideSeconds.map { "\(Int($0))s (debug override)" } ?? ttl.rawValue,
            "materializedFiles": totals.files,
            "materializedBytes": totals.bytes,
            "keptFiles": totals.keptFiles,
            "keptBytes": totals.keptBytes,
            "considered": candidates.count,
            "evicted": evicted.count,
            "refused": refused,
            "skippedKept": decisions.filter { $0.skip == .kept }.count,
        ]
        lastPass = pass
        return pass
    }

    /// `sshdrive evict <name> <path>`: this item now, whatever the TTL says.
    ///
    /// A kept item is refused with a sentence rather than left to fail opaquely: the eager
    /// policy would refuse the call anyway, and "unpin it first" is the answer. So is a
    /// link, which the system never evicts and which holds nothing to drop. The retry
    /// with the doubling backoff is the conflict path's, reused, because a user who has
    /// just unpinned is racing the same still-finishing modification that path races.
    public func evictPath(_ pathString: String) async throws -> [String: Any] {
        let (identifier, row) = try await runtime.identifier(forPath: pathString)
        if row.kept {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "\(pathString) is kept downloaded. Run `sshdrive unpin` on it first, or "
                    + "`sshdrive evict --all --unpin-all` to drop every pin.")
        }
        guard row.type != "symlink" else {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "\(pathString) is a symbolic link. It holds no downloaded content to evict.")
        }
        var report = await environment.replica.evictWithRetry(
            locationID: locationID, identifier: identifier, attempts: 5, subject: pathString,
            sleeper: environment.clock)
        if report["evicted"] as? Bool == true {
            try? await runtime.noteEvicted(identifiers: [identifier])
        }
        report["path"] = pathString
        report["identifier"] = identifier
        return report
    }

    /// `sshdrive evict <name> --all`.
    ///
    /// With nothing pinned this is **one** `evictItem` on the root container: it evicts
    /// the children recursively and then the container itself (measured 2026-09-04), so a
    /// walk would only be slower. With pins in place the same call would meet a kept child
    /// and fail as a whole, so the unkept files are evicted one by one instead: `evict
    /// --all` skips kept items unless `--unpin-all` is passed, which removes every pin
    /// first.
    public func evictAll(unpinAll: Bool) async throws -> [String: Any] {
        var report: [String: Any] = [:]
        var pinsRemoved = 0
        if unpinAll {
            let markers = try await runtime.pinMarkers()
            for pin in markers.pinRoots.reversed() {
                let path = String(decoding: pin, as: UTF8.self)
                _ = try? await runtime.applyPin(pathString: path, request: .dontKeep)
                pinsRemoved += 1
            }
            // Any exclusion left has nothing above it any more; clear those too, so the
            // location really is unpinned.
            for exclusion in try await runtime.pinMarkers().exclusions {
                _ = try? await runtime.setPinState(
                    pathString: String(decoding: exclusion, as: UTF8.self), marker: 0)
            }
            await environment.replica.signalWorkingSet(locationID: locationID)
        }
        report["pinsRemoved"] = pinsRemoved

        // The one call on the root container evicts the children recursively and then
        // the container itself, which is why it is preferred to a walk. It is used
        // only when nothing is or has just been pinned: with a pin still in place it meets
        // a kept child and fails as a whole, and straight after an `--unpin-all` it fails
        // too - as `NSCocoaErrorDomain` "The file couldn't be opened", which names no
        // reason - because the system has not yet re-read the rows whose policy just
        // changed (measured 2026-09-05; a single file becomes evictable 5-10 s after the
        // unpin, and the container did not within a minute).
        let markers = try await runtime.pinMarkers()
        if markers.pinRoots.isEmpty && pinsRemoved == 0 {
            let root = await environment.replica.evictWithRetry(
                locationID: locationID, identifier: IndexWriter.rootIdentifier,
                attempts: 3, subject: "the location root", sleeper: environment.clock)
            if root["evicted"] as? Bool == true {
                report["mode"] = "root container"
                report.merge(root) { new, _ in new }
                let identifiers =
                    await environment.replica.materializedIdentifiers(locationID: locationID) ?? []
                report["stillMaterialized"] = identifiers.count
                return report
            }
            // The one call is an optimisation, not the contract: if the system will not
            // take the whole container, `--all` still has to drop what it can.
            report["rootContainerError"] = root["errorDescription"] as? String ?? "refused"
            report["mode"] = "file by file (the root container was refused)"
            // Logged and **not interpreted**: the two measured refusals - a kept child
            // under the container, and a policy the system has not re-read since an
            // unpin - arrive as different domains and different codes and neither names
            // a reason, so the code below them is identical in both cases.
            Log.agent.notice(
                "\(self.locationID, privacy: .public): the root container refused eviction (\(report["rootContainerError"] as? String ?? "refused", privacy: .public)); walking the materialized set instead. The error names no reason and nothing is read from it."
            )
        } else if pinsRemoved > 0 {
            report["mode"] = "file by file (the pins were just removed)"
            Log.agent.notice(
                "\(self.locationID, privacy: .public): \(pinsRemoved, privacy: .public) pin(s) were just removed, so the one call on the root container is not attempted; it fails for 5-10 s after an unpin and names no reason."
            )
        } else {
            report["mode"] = "file by file (pins are in place)"
            Log.agent.notice(
                "\(self.locationID, privacy: .public): a pin is in place, so the one call on the root container is not attempted; it meets a kept child and fails as a whole."
            )
        }

        let identifiers =
            await environment.replica.materializedIdentifiers(locationID: locationID) ?? []
        let candidates = await rows(for: identifiers)
        var evicted: [String] = []
        var keptSkipped = 0
        var refused = 0
        for candidate in candidates {
            // A directory and a link hold no content and a local-only row has nothing on
            // the server to fetch back; none is counted as "kept and left alone".
            if !candidate.hasEvictableContent { continue }
            if candidate.kept { keptSkipped += 1; continue }
            // Each file gets the doubling backoff too: after an `--unpin-all` the system
            // is still finishing the metadata changes for the whole subtree.
            let outcome = await environment.replica.evictWithRetry(
                locationID: locationID, identifier: candidate.identifier,
                attempts: pinsRemoved > 0 ? 5 : 2, subject: candidate.path,
                sleeper: environment.clock)
            if outcome["evicted"] as? Bool == true {
                evicted.append(candidate.identifier)
            } else {
                refused += 1
            }
        }
        if !evicted.isEmpty { try? await runtime.noteEvicted(identifiers: evicted) }
        report["evicted"] = evicted.count
        report["keptSkipped"] = keptSkipped
        report["refusedCount"] = refused
        return report
    }

    // MARK: The two halves of a candidate

    private func rows(for identifiers: [String]) async -> [EvictionPlan.Candidate] {
        (try? await runtime.evictionRows(identifiers: identifiers)) ?? []
    }

    /// The replica's atime and mtime, read **before** anything is evicted, since an
    /// eviction moves atime (measured 2026-09-04).
    ///
    /// The mtime matters: a save in the mount moves the replica's before the upload
    /// finishes, and the row's only afterwards, so the later of the two is the save the
    /// TTL means. The atime is recorded for the log and decided on by nobody
    /// (`EvictionPlan`).
    ///
    /// **There is deliberately no TCC guard here**. The `getUserVisibleURL` and the `lstat`
    /// below reach our *own* domain's mount under `~/Library/CloudStorage`, which `tccd`
    /// evaluates as `kTCCServiceFileProviderDomain` with our domain as the indirect object
    /// and allows silently - no prompt, no `EPERM` (measured on macOS 26.4, 2026-09-04, and
    /// not yet on 14 or 15) - so a pre-flight check, a permission prompt or a fallback path
    /// would all be code defending against something that does not happen, and
    /// `sshdrive doctor` carries no line for it either. A `stat` that does fail for any
    /// reason is simply absent: the candidate keeps the index's own `last_fetch` and mtime
    /// and the TTL is decided from those, which is the same answer the loop gives for a
    /// file the system has not yet written to disk.
    private func withTimes(_ candidates: [EvictionPlan.Candidate]) async
        -> [EvictionPlan.Candidate]
    {
        var out: [EvictionPlan.Candidate] = []
        out.reserveCapacity(candidates.count)
        for var candidate in candidates {
            // Only for the files that could actually be evicted: a directory, a link, a
            // kept item and a local-only row are all decided without a `stat`.
            if candidate.kept || !candidate.hasEvictableContent {
                out.append(candidate)
                continue
            }
            if let url = try? await environment.replica.userVisibleURL(
                locationID: locationID, identifier: candidate.identifier),
                let times = environment.replica.replicaTimes(url: url)
            {
                candidate.atime = times.atime
                // The replica's mtime is the one the user's saves move; the row's is the
                // server's. The later of the two is the one the TTL rule wants.
                candidate.mtime = max(candidate.mtime, times.mtime)
            }
            out.append(candidate)
        }
        return out
    }
}
