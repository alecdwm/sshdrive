import AgentRuntime
import Foundation

/// A driven clock for the agent's seams: there is no real sleeping anywhere in the suite
/// (docs/design/testing.md).
///
/// `now()` is wall clock, `uptime()` monotonic time awake and `continuousTime()` monotonic
/// time awake or asleep, and they move only when a test says so: `advance` is time awake
/// and moves all three, `advanceAsleep` is a sleep and moves the wall clock and
/// `continuousTime()`, `jumpWallClock` is a step of the wall clock and moves it alone, and
/// `reboot` starts both monotonic clocks again under a new `bootIdentifier()`.
/// A `sleep` parks until uptime has passed its deadline, and `sleep(continuousSeconds:)`
/// until `continuousTime()` has, so the eviction loop's doubling backoff, the breaker's
/// reconnect backoff and the ladder's climb-back hold are all exercised at their real
/// numbers and none of them costs a second.
///
/// A sleep whose task is cancelled returns at once and leaves nothing parked, as
/// `SystemAgentClock`'s `try? await Task.sleep` does: `ChangeDetector.nudge()` and
/// `stop()` end the detector's sleep that way.
///
/// `autoAdvance` is the escape hatch for a scenario that cares about the *order* of
/// sleeps and not about their length: every sleep moves the clock to its own deadline and
/// returns. It is off by default, because a retry loop under it would run at the speed of
/// the CPU.
public final class VirtualAgentClock: AgentClock, @unchecked Sendable {
    private let lock = NSLock()
    private var wall: Double
    private var monotonic: Double
    private var continuous: Double
    private var boots = 1
    /// A parked sleep. Its deadline is on uptime, or on `continuousTime()` for a sleep
    /// that counts sleep.
    private struct Waiter {
        let id: Int
        var deadline: Double
        let countsSleep: Bool
        let continuation: CheckedContinuation<Void, Never>
    }
    private var waiters: [Waiter] = []
    private var nextID = 0
    private var _requestedSleeps: [Double] = []
    private var auto: Bool
    private var _activity = 0

    public init(
        startingAt wall: Double = 1_757_000_000, uptime: Double = 1000, autoAdvance: Bool = false
    ) {
        self.wall = wall
        self.monotonic = uptime
        self.continuous = uptime
        self.auto = autoAdvance
    }

    public func now() -> Double {
        lock.lock(); defer { lock.unlock() }
        return wall
    }

    public func uptime() -> Double {
        lock.lock(); defer { lock.unlock() }
        return monotonic
    }

    public func continuousTime() -> Double {
        lock.lock(); defer { lock.unlock() }
        return continuous
    }

    /// `virtual-boot-1` until the first `reboot`, then `virtual-boot-2`, and so on.
    public func bootIdentifier() -> String {
        lock.lock(); defer { lock.unlock() }
        return "virtual-boot-\(boots)"
    }

    public var autoAdvance: Bool {
        get { lock.lock(); defer { lock.unlock() }; return auto }
        set { lock.lock(); auto = newValue; lock.unlock() }
    }

    public func sleep(seconds: Double) async {
        guard seconds > 0 else { return }
        let (id, deadline, automatic) = lock.withLock { () -> (Int, Double, Bool) in
            _requestedSleeps.append(seconds)
            _activity += 1
            nextID += 1
            return (nextID, monotonic + seconds, auto)
        }
        if automatic {
            advanceNow(seconds)
            return
        }
        await park(id: id, deadline: deadline, countsSleep: false)
    }

    /// Parks until `continuousTime()` has moved `seconds` on. It is not recorded in
    /// `requestedSleeps` and `autoAdvance` never moves the clock for it: the agent's look at
    /// its clocks re-arms one of these for as long as it runs, and every read with a
    /// deadline arms one (`ReadDeadline`). No schedule a test asserts includes either, and
    /// under `autoAdvance` the first would run the clock at the speed of the CPU and the
    /// second would time out every read the far end does not answer at once.
    public func sleep(continuousSeconds seconds: Double) async {
        guard seconds > 0 else { return }
        let (id, deadline) = lock.withLock { () -> (Int, Double) in
            _activity += 1
            nextID += 1
            return (nextID, continuous + seconds)
        }
        await park(id: id, deadline: deadline, countsSleep: true)
    }

    private func park(id: Int, deadline: Double, countsSleep: Bool) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                let waiter = Waiter(
                    id: id, deadline: deadline, countsSleep: countsSleep,
                    continuation: continuation)
                // A task cancelled before it got here has already run its handler, which
                // found nothing to resume; checking under the lock closes that window.
                if isDue(waiter) || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(waiter)
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            guard let index = waiters.firstIndex(where: { $0.id == id }) else {
                lock.unlock()
                return
            }
            let waiter = waiters.remove(at: index)
            _activity += 1
            lock.unlock()
            waiter.continuation.resume()
        }
    }

    /// Time awake: moves every clock and releases whatever the schedulers owe. Returns
    /// after yielding so the tasks it woke have had a turn.
    public func advance(_ seconds: Double) { advanceNow(seconds) }

    private func advanceNow(_ seconds: Double) {
        lock.lock()
        wall += seconds
        monotonic += seconds
        continuous += seconds
        let due = waiters.filter { isDue($0) }
        waiters.removeAll { isDue($0) }
        _activity += due.count
        lock.unlock()
        for waiter in due { waiter.continuation.resume() }
    }

    /// Whether `waiter`'s clock has reached its deadline. Called with the lock held.
    private func isDue(_ waiter: Waiter) -> Bool {
        waiter.deadline <= (waiter.countsSleep ? continuous : monotonic)
    }

    /// `waiter`'s deadline on uptime, as the clocks stand. Called with the lock held. A
    /// sleep that counts sleep and whose deadline a sleep has passed is due now.
    private func uptimeDeadline(_ waiter: Waiter) -> Double {
        waiter.countsSleep ? waiter.deadline - (continuous - monotonic) : waiter.deadline
    }

    /// `advance`, then a handful of scheduler turns, which is what "and returns when
    /// everything queued has run" means for a suite with no real time in it.
    public func advanceAndSettle(_ seconds: Double, settleTurns: Int = 20) async {
        advanceNow(seconds)
        for _ in 0 ..< settleTurns { await Task.yield() }
    }

    /// A sleep of `seconds`: the wall clock and `continuousTime()` run on while uptime
    /// stops, as macOS's do. Nothing goes off while the Mac sleeps: a sleeper on uptime
    /// waits for time awake, and one on `continuousTime()` whose deadline the sleep passed
    /// goes off at the next `advance`, which is the wake.
    public func advanceAsleep(_ seconds: Double) {
        lock.lock()
        wall += seconds
        continuous += seconds
        _activity += 1
        lock.unlock()
    }

    /// Moves the wall clock alone, as NTP stepping it or the user setting the date does.
    /// Both monotonic clocks and every parked sleeper are untouched.
    public func jumpWallClock(by seconds: Double) {
        lock.lock(); wall += seconds; _activity += 1; lock.unlock()
    }

    /// The Mac restarts after being off for `downFor` seconds: the wall clock runs on by
    /// that much, and uptime and `continuousTime()` start again from `uptimeAtBoot` under
    /// a new `bootIdentifier()`, so a reading from before can no longer be subtracted from
    /// one after. Nothing goes off while the Mac is off. A sleeper parked across the
    /// reboot keeps the time it still had to wait: no process of the agent's survives a
    /// reboot, and what a harness parks across one is the server's side, which the Mac's
    /// reboot does not restart.
    public func reboot(downFor seconds: Double, uptimeAtBoot: Double = 30) {
        lock.lock()
        wall += seconds
        for index in waiters.indices {
            let origin = waiters[index].countsSleep ? continuous : monotonic
            waiters[index].deadline += uptimeAtBoot - origin
        }
        monotonic = uptimeAtBoot
        continuous = uptimeAtBoot
        boots += 1
        _activity += 1
        lock.unlock()
    }

    /// Bumped by every sleep asked for, every sleeper released and every cancellation, so
    /// a harness can tell whether anything has been scheduled since it last looked.
    public var activity: Int {
        lock.lock(); defer { lock.unlock() }
        return _activity
    }

    /// Every sleep on uptime asked for, in order, for a test that wants to assert the
    /// schedule rather than live through it.
    public var requestedSleeps: [Double] {
        lock.lock(); defer { lock.unlock() }
        return _requestedSleeps
    }

    /// How many sleepers are parked. A scenario asserts on this when what it is checking
    /// is that something *is* waiting rather than that it finished.
    public var sleeperCount: Int {
        lock.lock(); defer { lock.unlock() }
        return waiters.count
    }

    /// How many sleepers on uptime are parked until exactly `deadline`, for a scenario
    /// that has to know one particular timer is armed before it moves the clock past it.
    /// A cancelled sleep leaves the waiters, so a timer whose work finished first is not
    /// counted.
    public func sleeperCount(until deadline: Double) -> Int {
        lock.lock(); defer { lock.unlock() }
        return waiters.filter { !$0.countsSleep && $0.deadline == deadline }.count
    }

    /// The earliest parked sleeper's deadline, on the monotonic clock (`uptime()`), or nil
    /// when nothing is parked. A harness loops "advance to the next thing that is due"
    /// on this.
    public var nextDeadline: Double? {
        lock.lock(); defer { lock.unlock() }
        return waiters.map { uptimeDeadline($0) }.min()
    }

    /// Advances exactly to `nextDeadline` and settles. Returns false, and moves nothing,
    /// when nothing is parked.
    @discardableResult
    public func advanceToNextDeadline(settleTurns: Int = 20) async -> Bool {
        let (target, current) = lock.withLock {
            (waiters.map { uptimeDeadline($0) }.min(), monotonic)
        }
        guard let target else { return false }
        await advanceAndSettle(max(0, target - current), settleTurns: settleTurns)
        return true
    }
}
