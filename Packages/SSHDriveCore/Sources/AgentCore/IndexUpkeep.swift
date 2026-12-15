import Foundation
import Index

/// When the agent tends a location's index (docs/design/item-index.md): the anchors are
/// pruned when the location starts and once a day after that, and `index.sqlite.bak` is
/// written once a day, after a reconcile, and a minute after the first pin change since
/// the last one.
///
/// Every interval is on the clock that counts sleep, as is every interval the agent
/// decides on, never on the wall clock, which NTP and the user step: a step of the wall
/// clock neither brings a pass forward nor holds it back, and a day the Mac spent asleep
/// counts, so a pass that fell due during a sleep runs at the wake that ends it.
public enum IndexUpkeep {
    /// A day.
    public static let interval: TimeInterval = 86_400

    /// How long a backup that failed, or that a reconcile under way put off, waits before
    /// it is tried again. The reconcile takes a backup of its own when its walk is done.
    public static let backupRetry: TimeInterval = 3600

    /// How long after the first pin change since the last backup the next one is taken.
    /// Every pin change in that minute goes into the same backup, so a Finder multi-select
    /// that pins hundreds of items produces one.
    public static let pinBackupDelay: TimeInterval = 60

    /// Seconds until the anchors are next pruned: at once when this run of the agent has
    /// not pruned them yet, and a day after it last did. Both readings are of the clock
    /// that counts sleep, taken by this run of the agent.
    public static func secondsUntilPrune(lastPrune: Double?, now: Double) -> TimeInterval {
        guard let lastPrune else { return 0 }
        return max(0, lastPrune + interval - now)
    }

    /// Seconds until the daily backup: a day after the last one, measured as `StoredTime`
    /// measures, on the clock that counts sleep within one boot and on the wall clock
    /// across a reboot. At once when there has been none, and when the last one is ahead
    /// of now: only a wall clock set back across a reboot does that, and no interval can
    /// be measured from it.
    public static func secondsUntilBackup(lastBackup: StoredTime?, now: StoredTime)
        -> TimeInterval
    {
        guard let lastBackup else { return 0 }
        let elapsed = now.seconds(since: lastBackup)
        guard elapsed >= 0 else { return 0 }
        return max(0, interval - elapsed)
    }
}
