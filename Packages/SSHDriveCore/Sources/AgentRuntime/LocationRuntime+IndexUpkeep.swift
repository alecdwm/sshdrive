import Foundation
import AgentCore
import Index
import Logging

/// The index's upkeep (docs/design/item-index.md): `anchors` is pruned when the location
/// starts and once a day after that, on the clock that counts sleep (`IndexUpkeep`).
///
/// The loop is the runtime's own, because everything it does is a write to the index this
/// actor is the only writer of; it sleeps off the actor and holds nothing between passes.
/// `DomainManager` starts it once the location is up and stops it with the location.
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

    /// Cancels the loop and returns once a pass it was running has finished, so nothing
    /// writes to the index after the location has gone.
    public func stopIndexUpkeep() async {
        let running = upkeepLoop
        upkeepLoop = nil
        running?.cancel()
        await running?.value
    }

    /// One pass: whatever is due, and then how long until the next thing is. Never less
    /// than a second, so a clock that does not move cannot spin the loop.
    func indexUpkeepPass() -> Double {
        let now = environment.clock.continuousTime()
        if IndexUpkeep.secondsUntilPrune(lastPrune: lastAnchorPrune, now: now) <= 0 {
            pruneAnchors()
            lastAnchorPrune = now
        }
        let wait = IndexUpkeep.secondsUntilPrune(
            lastPrune: lastAnchorPrune, now: environment.clock.continuousTime())
        return max(1, wait)
    }

    /// Prunes `anchors` to the newest 30 days and 1,000,000 rows (`IndexWriter.pruneAnchors`)
    /// and answers how many rows went. An anchor the system still holds below the oldest
    /// kept row is then answered `.syncAnchorExpired`, and the agent's answer to that is
    /// one full sweep (`DomainManager.workingSetAnchorExpired`).
    @discardableResult
    public func pruneAnchors() -> Int {
        do {
            let pruned = try index.pruneAnchors()
            if pruned > 0 {
                Log.agent.notice(
                    "\(self.location.id, privacy: .public): pruned \(pruned, privacy: .public) anchor(s) past 30 days or the newest 1,000,000"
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
}
