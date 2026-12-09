import Foundation

/// A moment the agent stores in the index and later measures an interval from
/// (docs/design/item-index.md).
///
/// It is three readings taken together. The wall clock is what a time of day is shown
/// from, and what measures an interval that crosses a reboot. The clock that counts sleep
/// (`AgentClock.continuousTime()`), with the boot it was read in, measures one inside a
/// boot, where no step of the wall clock can move it: that clock is system-wide and
/// starts again only at boot, so a reading one run of the agent stores still means
/// something to the next run, and nothing to a run after a reboot.
public struct StoredTime: Equatable, Sendable {
    /// Seconds since 1970.
    public var wall: Double
    /// Seconds on the clock that counts sleep. Nil for a time stored before the index
    /// kept one, or by a writer that had no agent clock to read.
    public var continuous: Double?
    /// The boot `continuous` was read in (`AgentClock.bootIdentifier()`).
    public var boot: String?

    public init(wall: Double, continuous: Double? = nil, boot: String? = nil) {
        self.wall = wall
        self.continuous = continuous
        self.boot = boot
    }

    /// Seconds from `earlier` to this moment: on the clock that counts sleep when both
    /// were read in the same boot, on the wall clock otherwise. Negative when the wall
    /// clock decides and was stepped back past `earlier`.
    public func seconds(since earlier: StoredTime) -> Double {
        if let boot, boot == earlier.boot, let continuous, let then = earlier.continuous {
            return continuous - then
        }
        return wall - earlier.wall
    }

    /// `earlier` as a time of day on the wall clock as it reads at this moment: this
    /// moment's wall time less the seconds between the two. It moves with every step of
    /// the wall clock since `earlier` was stored, which is what keeps a time `status`
    /// prints the right distance from now.
    public func wallClockTime(of earlier: StoredTime) -> Double {
        wall - seconds(since: earlier)
    }
}
