import Foundation

/// When the agent tends a location's index (docs/design/item-index.md): the anchors are
/// pruned when the location starts and once a day after that.
///
/// The day is on the clock that counts sleep, as gotcha 125 puts every interval the agent
/// decides on: a step of the wall clock neither brings the next pass forward nor holds it
/// back, and a day the Mac spent asleep counts, so the pass runs at the wake that ends it.
public enum IndexUpkeep {
    /// A day.
    public static let interval: TimeInterval = 86_400

    /// Seconds until the anchors are next pruned: at once when this run of the agent has
    /// not pruned them yet, and a day after it last did. Both readings are of the clock
    /// that counts sleep, taken by this run of the agent.
    public static func secondsUntilPrune(lastPrune: Double?, now: Double) -> TimeInterval {
        guard let lastPrune else { return 0 }
        return max(0, lastPrune + interval - now)
    }
}
