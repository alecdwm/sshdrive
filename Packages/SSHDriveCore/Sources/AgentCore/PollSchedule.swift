import Foundation

/// The schedule for tiers 0 and 1 (docs/design/change-detection.md).
///
/// Every 60 s while the user has touched the domain in the last 10 minutes (a File
/// Provider request for it that was not a system request, or a CLI command naming it),
/// every 10 min otherwise, and immediately on network-up. The helper replaces the schedule
/// with events; a sweep still runs every 30 min as insurance against missed events.
///
/// What counts as a touch is the caller's classification - only it can see whether an
/// `NSFileProviderRequest` was a system request - and this type only ever takes the
/// timestamp of the last one.
///
/// Every time here is a reading of one monotonic clock, and the agent passes the one that
/// counts sleep (`AgentClock.continuousTime()`): a touch before a night's sleep is a
/// night old at the wake, a cycle that fell due while the Mac slept is due at the wake,
/// and a step of the wall clock moves none of it. `SweepTimeoutBackoff` is on the same
/// clock.
public struct PollSchedule: Sendable, Equatable {

    // Every rule here is a static answer about a schedule, so there is nothing to hold.
    // It stays a `struct` rather than an `enum` because that is what the agent's timer
    // wiring names.
    private init() {}

    /// The cycle while the domain is being used.
    public static let activeInterval: TimeInterval = 60
    /// The cycle while it is not.
    public static let idleInterval: TimeInterval = 600
    /// How long a touch keeps the domain active.
    public static let touchWindow: TimeInterval = 600
    /// The insurance full sweep, and the same 30 minutes at tiers 0 and 1.
    public static let insuranceInterval: TimeInterval = 1800

    /// True while the last touch is within the 10-minute window. A domain that has never
    /// been touched this session is idle: nothing is looking at it, and the insurance pass
    /// still covers it.
    ///
    /// The boundary is inclusive, so a touch exactly 10 minutes old still counts. The
    /// alternative buys nothing and makes the rule depend on which side of a float
    /// comparison a timer landed.
    public static func isActive(lastTouch: Double?, now: Double) -> Bool {
        guard let lastTouch else { return false }
        return now - lastTouch <= touchWindow
    }

    /// The largest multiple of its own duration a cycle may take of the interval before
    /// the schedule backs off: a cycle that runs for 57 s of a 60 s interval leaves the
    /// server sweeping almost continuously and the exec channel never free.
    public static let cycleShare: Double = 3
    /// The slowest the backoff may make it. A location still gets the insurance full
    /// sweep at its own cadence, so nothing goes unwatched for longer than that.
    public static let maximumInterval: TimeInterval = insuranceInterval

    /// The cycle length, backed off when the last one consumed most of it.
    ///
    /// Measured on macOS 26.6.2, 2026-09-05: a home directory whose sweep took 56.8 s
    /// against a 60 s interval, so the location swept without pause. The rule is that a
    /// cycle may have a third of its own interval, capped, and `sshdrive status` says when
    /// it is in force (docs/design/change-detection.md).
    public static func interval(
        lastTouch: Double?, now: Double, lastCycleSeconds: Double = 0
    ) -> TimeInterval {
        let base = isActive(lastTouch: lastTouch, now: now) ? activeInterval : idleInterval
        guard lastCycleSeconds > 0 else { return base }
        return min(max(base, lastCycleSeconds * cycleShare), maximumInterval)
    }

    /// Whether a finished cycle's own duration is allowed to pace the next interval.
    ///
    /// The rule - a cycle may take at most a third of its own interval - is evidence
    /// about how long the *server* takes to answer, so only a cycle that went to
    /// the server may produce it. At tier 2 an ordinary cycle refreshes the root set,
    /// pushes it to the helper's stdin and touches nothing on the wire; timing that and
    /// feeding it back into the schedule would pace a location on the cost of a local
    /// index read. A tier-2 cycle that *did* run the insurance sweep went to the server
    /// like any other and counts.
    ///
    /// Inferred, not measured: the 56.8 s figure above was measured at tier 1 (macOS
    /// 26.6.2, 2026-09-05), and no measurement of a tier-2 cycle's own duration exists.
    /// The rule lives here so it can be asserted rather than read out of a condition in
    /// the middle of a cycle (`H10`).
    public static func paces(handledByHelper: Bool, ranFullSweep: Bool) -> Bool {
        !handledByHelper || ranFullSweep
    }

    /// The sentence `status` prints when the backoff above is in force, or nil when the
    /// location is on its ordinary cadence.
    public static func backoffNote(
        lastTouch: Double?, now: Double, lastCycleSeconds: Double
    ) -> String? {
        let base = isActive(lastTouch: lastTouch, now: now) ? activeInterval : idleInterval
        let backed = interval(lastTouch: lastTouch, now: now, lastCycleSeconds: lastCycleSeconds)
        guard backed > base else { return nil }
        return String(
            format: "the last cycle took %.1fs, so the interval is %.0fs rather than %.0fs",
            lastCycleSeconds, backed, base)
    }

    /// The next cycle's due time, measured from the last cycle rather than from now, so a
    /// cycle that ran long does not push the schedule out by its own duration. A caller
    /// that is already late gets a time in the past, which means fire now.
    ///
    /// With no cycle run yet, `lastCycle` is nil and the first is due now. Zero is no
    /// stand-in for it: the clock the agent passes starts at boot, so a zero would hold
    /// the first cycle of an agent started at login until the boot was ten minutes old,
    /// and that cycle is the full sweep that catches up on what the server changed while
    /// the Mac was off.
    public static func nextFire(
        lastCycle: Double?, lastTouch: Double?, now: Double, lastCycleSeconds: Double = 0
    ) -> Double {
        guard let lastCycle else { return now }
        return lastCycle
            + interval(lastTouch: lastTouch, now: now, lastCycleSeconds: lastCycleSeconds)
    }

    /// True when the 30-minute insurance full sweep is due. It runs whatever the tier: at
    /// tier 2 it is what catches the changes no facility reported - a directory that is
    /// itself an NFS or FUSE mount on the server produces no events at all
    /// (docs/design/change-detection.md).
    public static func insuranceDue(lastFullSweep: Double, now: Double) -> Bool {
        now - lastFullSweep >= insuranceInterval
    }
}

/// The sweep's own backoff after timeouts (docs/design/change-detection.md).
///
/// A sweep that does not finish in time - a `find` stuck on a hung NFS mount below a root -
/// is a note on that cycle and never a tier verdict, but one that times out on every
/// cycle holds an exec channel and a `find` on the server for the whole of its deadline,
/// every interval, for as long as the mount stays hung. So consecutive timeouts skip the
/// sweep for a doubling interval - one paced interval after the first, capped at 30
/// minutes - and those cycles poll instead. The first sweep that completes ends it.
public struct SweepTimeoutBackoff: Sendable, Equatable {
    public static let capSeconds: TimeInterval = 1800

    public private(set) var consecutiveTimeouts = 0
    /// Until when cycles poll instead of sweeping. Nil while sweeps run.
    public private(set) var skipUntil: Double?

    public init() {}

    /// A sweep timed out at `now`; `interval` is the paced interval the next cycle is due
    /// on.
    public mutating func sweepTimedOut(now: Double, interval: TimeInterval) {
        consecutiveTimeouts += 1
        let length = min(
            interval * pow(2, Double(min(consecutiveTimeouts - 1, 20))), Self.capSeconds)
        skipUntil = now + length
    }

    public mutating func sweepCompleted() {
        consecutiveTimeouts = 0
        skipUntil = nil
    }

    /// Whether a cycle starting at `now` skips its sweep.
    public func skipsSweep(now: Double) -> Bool {
        guard let skipUntil else { return false }
        return now < skipUntil
    }
}
