import Foundation
import AgentCore
import Index
import Logging

/// The index's upkeep (docs/design/item-index.md): `anchors` is pruned when the location
/// starts and once a day after that, and `index.sqlite.bak` is written once a day, after a
/// reconcile, and a minute after the first pin change since the last one, all on the clock
/// that counts sleep (`IndexUpkeep`).
///
/// The loop is the runtime's own, because what it does belongs to the index this actor is
/// the only writer of: the prune and the backup's moment are writes to it, and the backup
/// is a copy of it. It sleeps off the actor and holds nothing between passes, and the
/// backup file is written off the actor too. `DomainManager` starts it once the location
/// is up and stops it with the location.
extension LocationRuntime {

    /// Starts the loop. Its first pass runs at once.
    public func startIndexUpkeep() {
        guard upkeepLoop == nil else { return }
        let clock = environment.clock
        upkeepLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let wait = await self?.indexUpkeepPass() else { return }
                guard !Task.isCancelled else { return }
                await clock.sleep(continuousSeconds: wait)
            }
        }
    }

    /// Cancels the loop and a pin backup still waiting for its minute, and returns once a
    /// pass or a backup already running has finished, so nothing writes to the index after
    /// the location has gone.
    public func stopIndexUpkeep() async {
        let running = upkeepLoop
        let pending = pinBackup
        upkeepLoop = nil
        pinBackup = nil
        running?.cancel()
        pending?.cancel()
        await running?.value
        await pending?.value
        _ = await backupWrite?.value
    }

    /// One pass: whatever is due, and then how long until the next thing is. Never less
    /// than a second, so a clock that does not move cannot spin the loop, and never more
    /// than the hour a failed backup waits: the backups after a reconcile and after pin
    /// changes are taken outside this loop, and one of them can fail while it sleeps.
    func indexUpkeepPass() async -> Double {
        let now = environment.clock.continuousTime()
        if IndexUpkeep.secondsUntilPrune(lastPrune: lastAnchorPrune, now: now) <= 0 {
            pruneAnchors()
            lastAnchorPrune = now
        }
        let due = nextBackup()
        if due.seconds <= 0 { await backupIndex(reason: due.reason) }
        let untilPrune = IndexUpkeep.secondsUntilPrune(
            lastPrune: lastAnchorPrune, now: environment.clock.continuousTime())
        return max(1, min(untilPrune, nextBackup().seconds, IndexUpkeep.backupRetry))
    }

    /// Prunes `anchors` to the newest 30 days and the newest `maximumRows` rows beyond the
    /// newest re-anchor's (`IndexWriter.pruneAnchors`) and answers how many rows went. An
    /// anchor the system still holds below the oldest kept row is then answered
    /// `.syncAnchorExpired`, and the agent's answer to that is one full sweep and a
    /// re-anchor (`DomainManager.workingSetAnchorExpired`).
    @discardableResult
    public func pruneAnchors(maximumRows: Int64 = IndexWriter.anchorRowCap) -> Int {
        do {
            let pruned = try index.pruneAnchors(maximumRows: maximumRows)
            if pruned > 0 {
                Log.agent.notice(
                    "\(self.location.id, privacy: .public): pruned \(pruned, privacy: .public) anchor(s) past 30 days or the row cap"
                )
            }
            return pruned
        } catch {
            Log.agent.error(
                "\(self.location.id, privacy: .public): pruning the anchors failed: \(error.localizedDescription, privacy: .public)"
            )
            return 0
        }
    }

    // MARK: The backup

    /// The next backup the upkeep loop takes, and what it is for: a backup that failed or
    /// was put off, an hour after it, and otherwise the daily one, a day after the last
    /// backup this index records, or at once when it records none or the file is missing.
    func nextBackup() -> (seconds: Double, reason: String) {
        if let retry = backupRetry {
            return (max(0, retry.at - environment.clock.continuousTime()), retry.reason)
        }
        guard FileManager.default.fileExists(atPath: backupURL.path) else { return (0, "daily") }
        let wait = IndexUpkeep.secondsUntilBackup(
            lastBackup: lastBackup(), now: environment.clock.storedTime())
        return (wait, "daily")
    }

    /// When `index.sqlite.bak` was last written, by this run of the agent or an earlier
    /// one, or nil when the index records none.
    public func lastBackup() -> StoredTime? {
        func stored(_ key: String) -> String? { (try? index.meta(key)).flatMap { $0 } }
        guard let wall = stored(IndexSchema.MetaKey.lastBackupWall).flatMap(Double.init)
        else { return nil }
        return StoredTime(
            wall: wall,
            continuous: stored(IndexSchema.MetaKey.lastBackupContinuous).flatMap(Double.init),
            boot: stored(IndexSchema.MetaKey.lastBackupBoot))
    }

    /// A pin marker changed (`writePinsSidecar`). The first change since the last pin
    /// backup arms one a minute later, on the clock that counts sleep, and every change in
    /// that minute goes into it. Nothing is armed while the upkeep is not running: a
    /// location that stops within the minute takes no backup, and `pins.json` holds the
    /// markers until the next one.
    func backupAfterPinChange() {
        guard upkeepLoop != nil, pinBackup == nil else { return }
        let clock = environment.clock
        pinBackup = Task { [weak self] in
            await clock.sleep(continuousSeconds: IndexUpkeep.pinBackupDelay)
            guard !Task.isCancelled else { return }
            await self?.takePinBackup()
        }
    }

    /// Disarms the pin backup before writing it, so a change made while it is
    /// written arms the next one.
    private func takePinBackup() async {
        pinBackup = nil
        await backupIndex(reason: "pin changes")
    }

    /// Writes `index.sqlite.bak` now and records the moment in `meta`, which the daily
    /// backup counts from. Nothing is written while a reconcile is under way: the index is
    /// half walked, and the walk takes a backup of its own when it is done. A backup that
    /// fails or is put off is tried again an hour later, by the upkeep loop. Answers whether
    /// a backup was written.
    ///
    /// The file is written off the actor, on a utility queue, through a read-only
    /// connection of its own (`IndexWriter.backup(databaseAt:to:observer:)`), which copies
    /// the last commit before it began. `VACUUM INTO` and the flush take time in proportion
    /// to the index, and requests, change detection and the eviction pass go on meanwhile.
    /// One backup is written at a time: a second waits for the one being written and then
    /// writes its own, so a change made while the first was under way is in the second.
    @discardableResult
    public func backupIndex(reason: String) async -> Bool {
        let previous = backupWrite
        let write = Task { () -> Bool in
            _ = await previous?.value
            return await self.writeBackup(reason: reason)
        }
        backupWrite = write
        let written = await write.value
        if backupWrite == write { backupWrite = nil }
        return written
    }

    private func writeBackup(reason: String) async -> Bool {
        let clock = environment.clock
        guard !index.isReconciling else {
            backupRetry = (reason, clock.continuousTime() + IndexUpkeep.backupRetry)
            Log.agent.notice(
                "\(self.location.id, privacy: .public): the index backup (\(reason, privacy: .public)) waits for the reconcile under way"
            )
            return false
        }
        let began = clock.uptime()
        let source = index.path
        let destination = backupURL
        let observer = index.statementObserver
        let failure: (any Error)? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    try IndexWriter.backup(databaseAt: source, to: destination, observer: observer)
                    continuation.resume(returning: nil)
                } catch {
                    continuation.resume(returning: error)
                }
            }
        }
        do {
            if let failure { throw failure }
            let moment = clock.storedTime()
            try index.setMeta(IndexSchema.MetaKey.lastBackupWall, String(moment.wall))
            try index.setMeta(
                IndexSchema.MetaKey.lastBackupContinuous, moment.continuous.map { String($0) } ?? "")
            try index.setMeta(IndexSchema.MetaKey.lastBackupBoot, moment.boot ?? "")
            backupRetry = nil
            backupsTaken[reason, default: 0] += 1
            Log.agent.notice(
                "\(self.location.id, privacy: .public): backed up the index (\(reason, privacy: .public)) in \(String(format: "%.2f", clock.uptime() - began), privacy: .public) s"
            )
            return true
        } catch {
            backupRetry = (reason, clock.continuousTime() + IndexUpkeep.backupRetry)
            Log.agent.error(
                "\(self.location.id, privacy: .public): backing up the index (\(reason, privacy: .public)) failed; the next try is in an hour: \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }
}
