import SSHProcess

/// The agent's own notice of a sleep, for the sleeps macOS does not announce
/// (docs/design/offline.md, "A sleep with no power message").
///
/// A dark wake, and the sleep that ends it, deliver no power message (measured on macOS
/// 27.2, 2026-12-04). Without one the wake path - the breaker's reset, the check of a
/// connection that survived, the full sweep - would wait for the next full wake, and a
/// connection brought up in one dark wake would be trusted, half-open, through the next.
/// So the agent also looks at its two monotonic clocks every `lookSeconds`, on a timer
/// that counts sleep and therefore goes off as soon as the Mac wakes, and a look that
/// finds a sleep the heartbeat wrapper may not have survived runs the wake path itself.
///
/// One sleep can then be noticed twice: a full wake delivers the did-wake message, and the
/// look goes off at the same wake, in either order. Each notice moves the reading the next
/// one measures from, so a look after the message finds no sleep. A message after a look
/// runs nothing when the wake path has run since the last will-sleep message and the
/// clocks show no sleep since it did; a message with a will-sleep still unanswered, or a
/// sleep since the last notice, runs it.
public struct WakeWatch: Sendable, Equatable {
    public let heartbeat: RemoteScript.HeartbeatSettings
    /// The clocks at the last look, notice or will-sleep message.
    public private(set) var last: ChangeDetectionLadder.ClockReading
    /// Whether the wake path has run since the last will-sleep message.
    public private(set) var answeredSinceWillSleep = false
    /// Looks that found a sleep, and did-wake messages that found the wake path already
    /// run for theirs, for `sshdrive debug power`.
    public private(set) var sleepsSeen = 0
    public private(set) var messagesAlreadyAnswered = 0

    public init(
        at reading: ChangeDetectionLadder.ClockReading,
        heartbeat: RemoteScript.HeartbeatSettings = .standard
    ) {
        self.heartbeat = heartbeat
        self.last = reading
    }

    /// How often to look: one heartbeat interval, a third of the shortest sleep that
    /// counts. A look's timer is re-armed as each look ends, so any sleep that long spans
    /// at least one deadline, and that look goes off at the wake.
    public var lookSeconds: Double { Double(heartbeat.intervalSeconds) }

    /// A look at the clocks. Answers how long the Mac slept since the last reading when
    /// that is long enough for the wrapper to have given up on the helper - the same bound
    /// that puts the helper's death down to the sleep - and nil otherwise.
    public mutating func look(at reading: ChangeDetectionLadder.ClockReading) -> Double? {
        let asleep = reading.secondsAsleep(since: last)
        last = reading
        guard
            ChangeDetectionLadder.sleepMayOutlastWrapper(
                secondsAsleep: asleep, heartbeat: heartbeat)
        else { return nil }
        answeredSinceWillSleep = true
        sleepsSeen += 1
        return asleep
    }

    /// The will-sleep message.
    public mutating func willSleep(at reading: ChangeDetectionLadder.ClockReading) {
        last = reading
        answeredSinceWillSleep = false
    }

    /// The did-wake message. Answers whether to run the wake path for it.
    public mutating func didWake(at reading: ChangeDetectionLadder.ClockReading) -> Bool {
        let asleep = reading.secondsAsleep(since: last)
        last = reading
        if answeredSinceWillSleep,
            !ChangeDetectionLadder.sleepMayOutlastWrapper(
                secondsAsleep: asleep, heartbeat: heartbeat)
        {
            messagesAlreadyAnswered += 1
            return false
        }
        answeredSinceWillSleep = true
        return true
    }

    /// The wake path ran for a reason of its own: a debug hook.
    public mutating func wakePathRan(at reading: ChangeDetectionLadder.ClockReading) {
        last = reading
        answeredSinceWillSleep = true
    }
}
