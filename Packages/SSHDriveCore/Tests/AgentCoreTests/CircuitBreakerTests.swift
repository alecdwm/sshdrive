import XCTest
import SSHProcess
@testable import AgentCore

/// The breaker (docs/design/offline.md), rule by rule. The clock is an argument and the
/// jitter is injected, so every number here is exact and nothing sleeps.
final class CircuitBreakerTests: XCTestCase {

    private func breaker() -> CircuitBreaker { CircuitBreaker(jitter: { $0 }) }

    // MARK: No path at all

    func testNoNetworkPathFailsFastWithoutTouchingAnything() {
        var breaker = self.breaker()
        breaker.setNetworkPath(false)
        XCTAssertEqual(breaker.admit(now: 0), .failFast(.noNetworkPath))
        // And it stays that way; nothing about the path opens a connection.
        XCTAssertEqual(breaker.admit(now: 1000), .failFast(.noNetworkPath))
    }

    func testAPathComingBackResetsTheBackoff() {
        var breaker = self.breaker()
        XCTAssertEqual(breaker.admit(now: 0), .connect)
        breaker.attemptFailed(.transient, now: 0)
        XCTAssertEqual(breaker.admit(now: 1), .failFast(.backingOff(remaining: 1)))
        breaker.setNetworkPath(false)
        breaker.setNetworkPath(true)
        // A path change or wake from sleep resets the breaker
        // (docs/design/offline.md), so the next call connects rather than waiting out
        // the 2 s.
        XCTAssertEqual(breaker.admit(now: 1), .connect)
        XCTAssertEqual(breaker.consecutiveFailures, 0)
    }

    // MARK: The backoff

    func testBackoffDoublesFromTwoSecondsAndCapsAtSixty() {
        var breaker = self.breaker()
        var expected: [TimeInterval] = []
        var now: TimeInterval = 0
        for _ in 0..<10 {
            XCTAssertEqual(breaker.admit(now: now), .connect)
            breaker.attemptFailed(.transient, now: now)
            guard case let .backingOff(until) = breaker.state else {
                return XCTFail("expected a backoff")
            }
            expected.append(until - now)
            now = until
        }
        XCTAssertEqual(expected, [2, 4, 8, 16, 32, 60, 60, 60, 60, 60])
    }

    func testTheKeyAgentCapIsFiveMinutes() {
        var breaker = self.breaker()
        var now: TimeInterval = 0
        var last: TimeInterval = 0
        for _ in 0..<12 {
            XCTAssertEqual(breaker.admit(now: now), .connect)
            // A locked key agent stays locked for hours, so the cap is raised from 60 s
            // to 5 minutes for this one classification (docs/design/ssh.md).
            breaker.attemptFailed(.keyAgentNotReady, now: now)
            guard case let .backingOff(until) = breaker.state else {
                return XCTFail("expected a backoff")
            }
            last = until - now
            now = until
        }
        XCTAssertEqual(last, 300)
    }

    func testAnOpenBreakerFailsFastAndThenLetsOneProbeOut() {
        var breaker = self.breaker()
        XCTAssertEqual(breaker.admit(now: 0), .connect)
        breaker.attemptFailed(.transient, now: 0)
        XCTAssertEqual(breaker.admit(now: 0.5), .failFast(.backingOff(remaining: 1.5)))
        // Binary floating point: 2 - 1.9 is not exactly 0.1, so the remaining time is
        // checked with a tolerance rather than for equality.
        guard case let .failFast(.backingOff(remaining)) = breaker.admit(now: 1.9) else {
            return XCTFail("expected a fail-fast")
        }
        XCTAssertEqual(remaining, 0.1, accuracy: 0.0001)
        // Half open, at the boundary.
        XCTAssertEqual(breaker.admit(now: 2), .connect)
        // And that probe is the only one: everything else waits on it.
        guard case .wait = breaker.admit(now: 2) else { return XCTFail("expected a wait") }
    }

    func testJitterIsAppliedAndStaysWithinTwentyPercent() {
        for _ in 0..<200 {
            var breaker = CircuitBreaker()
            _ = breaker.admit(now: 0)
            breaker.attemptFailed(.transient, now: 0)
            guard case let .backingOff(until) = breaker.state else {
                return XCTFail("expected a backoff")
            }
            XCTAssertGreaterThanOrEqual(until, 1.6)
            XCTAssertLessThanOrEqual(until, 2.4)
        }
    }

    // MARK: The bounded wait for an attempt in progress

    func testCallsWaitForAnAttemptBoundedByItsOwnRemainingDeadline() {
        var breaker = self.breaker()
        XCTAssertEqual(breaker.admit(now: 100), .connect)
        // 60 s from the spawn, not 60 s from now: a call that arrives 50 s in waits 10.
        XCTAssertEqual(breaker.admit(now: 110), .wait(seconds: 50))
        XCTAssertEqual(breaker.admit(now: 150), .wait(seconds: 10))
        XCTAssertEqual(breaker.admit(now: 160), .wait(seconds: 0))
        XCTAssertEqual(breaker.admit(now: 200), .wait(seconds: 0))
    }

    func testWaitersProceedOnceTheAttemptSucceeds() {
        var breaker = self.breaker()
        XCTAssertEqual(breaker.admit(now: 0), .connect)
        guard case .wait = breaker.admit(now: 1) else { return XCTFail("expected a wait") }
        breaker.attemptSucceeded()
        XCTAssertEqual(breaker.admit(now: 1), .proceed)
    }

    func testWaitersAllFailAtOnceWhenTheAttemptFails() {
        var breaker = self.breaker()
        XCTAssertEqual(breaker.admit(now: 0), .connect)
        breaker.attemptFailed(.transient, now: 5)
        XCTAssertEqual(breaker.admit(now: 5), .failFast(.backingOff(remaining: 2)))
    }

    // MARK: A connection that was up and went

    func testALostConnectionReconnectsWithNoBackoffOwed() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptSucceeded()
        XCTAssertEqual(breaker.admit(now: 10), .proceed)
        breaker.connectionLost()
        // The connection worked a moment ago, so a fresh attempt is right and a 2 s wait
        // would only add latency to the first request after a lid opens.
        XCTAssertEqual(breaker.admit(now: 10), .connect)
    }

    func testASuccessClearsTheFailureCountAndTheCap() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.keyAgentNotReady, now: 0)
        XCTAssertEqual(breaker.consecutiveFailures, 1)
        XCTAssertEqual(breaker.backoffCapSeconds, 300)
        _ = breaker.admit(now: 100)
        breaker.attemptSucceeded()
        XCTAssertEqual(breaker.consecutiveFailures, 0)
        XCTAssertEqual(breaker.backoffCapSeconds, 60)
    }

    // MARK: Auth and host-key failures stop the backoff

    func testAuthAndHostKeyFailuresStopRatherThanBackOff() {
        for classification in [SSHExitClassification.authenticationFailed, .hostKeyFailed] {
            var breaker = self.breaker()
            _ = breaker.admit(now: 0)
            breaker.attemptFailed(classification, now: 0)
            XCTAssertEqual(breaker.admit(now: 0), .failFast(.stopped(classification)))
            // No backoff-sized retry: four minutes later it is still stopped.
            XCTAssertEqual(breaker.admit(now: 240), .failFast(.stopped(classification)))
            // Nor does a reset on its own lift it.
            breaker.reset()
            XCTAssertEqual(breaker.admit(now: 240), .failFast(.stopped(classification)))
            XCTAssertTrue(breaker.isStopped)
        }
    }

    /// The slow retry: 5 minutes, doubling to a 30-minute cap, and never faster. A home
    /// directory that is not mounted yet refuses every key in it, and a mount that needed
    /// `debug breaker --connect` to come back after that is a mount that is "always
    /// offline" to the person who owns it.
    func testARefusalIsRetriedSlowlyAndTheIntervalDoublesToThirtyMinutes() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.authenticationFailed, now: 0)
        var intervals: [TimeInterval] = []
        var failedAt: TimeInterval = 0
        for _ in 0..<6 {
            let due = try! XCTUnwrap(breaker.stopRetryAt)
            intervals.append(due - failedAt)
            XCTAssertEqual(breaker.admit(now: due - 1), .failFast(.stopped(.authenticationFailed)))
            XCTAssertEqual(breaker.admit(now: due), .connect)
            // Everything that arrives meanwhile waits on that one attempt.
            guard case .wait = breaker.admit(now: due) else { return XCTFail("expected a wait") }
            breaker.attemptFailed(.authenticationFailed, now: due + 1)
            failedAt = due + 1
        }
        XCTAssertEqual(intervals, [300, 600, 1200, 1800, 1800, 1800])
        XCTAssertTrue(breaker.description(now: failedAt).contains("next attempt in 30 min"))
    }

    /// Wake, a path change or an unlock let one attempt out at once, and do not push the
    /// next unattended one further away.
    func testRetryStopNowLetsOneAttemptOutWithoutRaisingTheInterval() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.hostKeyFailed, now: 0)
        XCTAssertEqual(breaker.retryStopNow(now: 70, trigger: .wake(screenLocked: false)), .attempt)
        XCTAssertEqual(breaker.admit(now: 70), .connect)
        breaker.attemptFailed(.hostKeyFailed, now: 71)
        XCTAssertEqual(breaker.stopRetryLevel, 0)
        XCTAssertEqual(breaker.stopRetryAt, 300, "the interval's own retry stays where it was")
        // A success clears it all.
        XCTAssertEqual(breaker.admit(now: 300), .connect)
        breaker.attemptSucceeded()
        XCTAssertNil(breaker.stopRetryAt)
        XCTAssertFalse(breaker.earlyRetryUsed)
        XCTAssertEqual(breaker.admit(now: 300), .proceed)
    }

    /// A lid opening is a wake, the network path and an unlock within seconds. The first
    /// is the attempt, and the other two make none.
    func testEarlyRetriesWithinTheDebounceAreMerged() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.authenticationFailed, now: 1)
        XCTAssertEqual(
            breaker.retryStopNow(now: 30, trigger: .wake(screenLocked: false)), .merged,
            "30 s after the refusal: merged into it")
        XCTAssertEqual(
            breaker.retryStopNow(now: 31, trigger: .screenUnlock), .merged,
            "an unlock is merged into an attempt made with the screen unlocked")
        XCTAssertFalse(breaker.earlyRetryUsed, "a merged event does not use the allowance")
        XCTAssertEqual(breaker.retryStopNow(now: 100, trigger: .wake(screenLocked: false)), .attempt)
        XCTAssertEqual(breaker.admit(now: 100), .connect)
        breaker.attemptFailed(.authenticationFailed, now: 101)
        XCTAssertEqual(
            breaker.retryStopNow(now: 103, trigger: .networkPath(screenLocked: false)),
            .allowanceSpent, "the path, 3 s after the wake")
        XCTAssertEqual(
            breaker.retryStopNow(now: 110, trigger: .screenUnlock), .allowanceSpent,
            "the unlock, 10 s after it")
        XCTAssertEqual(breaker.admit(now: 110), .failFast(.stopped(.authenticationFailed)))
    }

    /// A refusal, the lid closed seconds later, and the Mac opened ten minutes on with the
    /// user there. Uptime has moved five seconds, the clock that counts sleep six hundred
    /// and five: the wake is not part of the attempt made before the sleep and makes the
    /// interval's early attempt. The same wake with no sleep between is merged.
    func testAWakeIsNeverMergedIntoAnAttemptMadeBeforeTheSleep() {
        var slept = self.breaker()
        _ = slept.admit(now: 0, continuousNow: 0)
        slept.attemptFailed(.authenticationFailed, now: 1, continuousNow: 1)
        XCTAssertEqual(
            slept.retryStopNow(now: 5, trigger: .wake(screenLocked: false), continuousNow: 605),
            .attempt)
        XCTAssertEqual(slept.admit(now: 5, continuousNow: 605), .connect)

        var awake = self.breaker()
        _ = awake.admit(now: 0, continuousNow: 0)
        awake.attemptFailed(.authenticationFailed, now: 1, continuousNow: 1)
        XCTAssertEqual(
            awake.retryStopNow(now: 5, trigger: .wake(screenLocked: false), continuousNow: 5),
            .merged)
    }

    /// The four in ten minutes counts sleep, as the server's count of failed logins does:
    /// four refusals and then ten minutes asleep leave nothing in the window, though uptime
    /// has hardly moved.
    func testTheRefusalWindowCountsSleep() {
        var breaker = CircuitBreaker(jitter: { $0 * 0.8 })
        _ = breaker.admit(now: 0, continuousNow: 0)
        breaker.attemptFailed(.authenticationFailed, now: 0, continuousNow: 0)
        XCTAssertEqual(
            breaker.retryStopNow(now: 230, trigger: .wake(screenLocked: false), continuousNow: 230),
            .attempt)
        _ = breaker.admit(now: 230, continuousNow: 230)
        breaker.attemptFailed(.authenticationFailed, now: 230, continuousNow: 230)
        _ = breaker.admit(now: 290, screenLocked: true, continuousNow: 290)
        breaker.attemptFailed(.authenticationFailed, now: 290, continuousNow: 290)
        XCTAssertEqual(
            breaker.retryStopNow(now: 291, trigger: .screenUnlock, continuousNow: 291), .attempt)
        _ = breaker.admit(now: 291, continuousNow: 291)
        breaker.attemptFailed(.authenticationFailed, now: 291, continuousNow: 291)
        XCTAssertEqual(breaker.stopRetryAt, 770)
        _ = breaker.admit(now: 770, screenLocked: true, continuousNow: 770)
        breaker.attemptFailed(.authenticationFailed, now: 770, continuousNow: 770)
        XCTAssertEqual(breaker.refusals(inWindowEndingAt: 771), 4)
        XCTAssertEqual(
            breaker.retryStopNow(now: 771, trigger: .screenUnlock, continuousNow: 771), .overBudget)

        XCTAssertEqual(breaker.refusals(inWindowEndingAt: 771 + 600), 0)
        XCTAssertEqual(
            breaker.retryStopNow(now: 772, trigger: .wake(screenLocked: false), continuousNow: 1371),
            .attempt, "after ten minutes asleep")
    }

    /// One early attempt per stop interval: a second wake, path change or unlock in the
    /// same interval waits for the scheduled retry, and the scheduled retry opens a new
    /// interval with a new allowance.
    func testOneEarlyRetryPerStopInterval() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.authenticationFailed, now: 0)
        XCTAssertEqual(breaker.retryStopNow(now: 100, trigger: .wake(screenLocked: false)), .attempt)
        _ = breaker.admit(now: 100)
        breaker.attemptFailed(.authenticationFailed, now: 100)
        XCTAssertEqual(
            breaker.retryStopNow(now: 200, trigger: .screenUnlock), .allowanceSpent,
            "the allowance is spent")
        XCTAssertEqual(breaker.stopRetryAt, 300)
        XCTAssertEqual(breaker.admit(now: 300), .connect)
        breaker.attemptFailed(.authenticationFailed, now: 300)
        XCTAssertEqual(breaker.stopRetryAt, 900)
        XCTAssertEqual(
            breaker.retryStopNow(now: 330, trigger: .networkPath(screenLocked: false)), .merged,
            "debounced after the scheduled retry")
        XCTAssertEqual(
            breaker.retryStopNow(now: 400, trigger: .networkPath(screenLocked: false)), .attempt,
            "a new interval, a new allowance")
    }

    /// The worst case the slow schedule allows, every early retry taken as soon as the
    /// rules let it: never more than four attempts in any ten minutes, and ten in the
    /// first hour.
    func testTheWorstCaseOfTheSlowRetry() {
        var breaker = CircuitBreaker(jitter: { $0 * 0.8 })
        var attempts: [Double] = []
        _ = breaker.admit(now: 0)
        attempts.append(0)
        breaker.attemptFailed(.authenticationFailed, now: 0)
        var now = 0.0
        while now < 4 * 3600 {
            now += 1
            if breaker.retryStopNow(now: now, trigger: .wake(screenLocked: false)) == .attempt {
                XCTAssertEqual(breaker.admit(now: now), .connect)
                attempts.append(now)
                breaker.attemptFailed(.authenticationFailed, now: now)
            } else if case .connect = breaker.admit(now: now) {
                attempts.append(now)
                breaker.attemptFailed(.authenticationFailed, now: now)
            }
        }
        let busiestTenMinutes = attempts.map { start in
            attempts.filter { $0 >= start && $0 < start + 600 }.count
        }.max() ?? 0
        XCTAssertEqual(busiestTenMinutes, 4, "\(attempts)")
        XCTAssertEqual(attempts.filter { $0 < 3600 }.count, 10, "\(attempts)")
        let lateHour = attempts.filter { $0 >= 3 * 3600 && $0 < 4 * 3600 }.count
        XCTAssertLessThanOrEqual(lateHour, 6, "\(attempts)")
        let gaps = zip(attempts.dropFirst(), attempts).map { $0 - $1 }
        XCTAssertTrue(gaps.allSatisfy { $0 >= 60 }, "\(gaps)")
    }

    // MARK: A stopped backoff and the screen lock

    /// A wake or a path change behind a locked screen would meet whatever refused the
    /// last attempt, and spend the allowance the unlock needs. It makes no attempt and
    /// leaves the allowance where it is; the unlock makes the attempt.
    func testAWakeOrAPathChangeWhileLockedLeavesTheAttemptToTheUnlock() {
        for classification in [SSHExitClassification.authenticationFailed, .hostKeyFailed] {
            var breaker = self.breaker()
            _ = breaker.admit(now: 0)
            breaker.attemptFailed(classification, now: 0)
            XCTAssertEqual(
                breaker.retryStopNow(now: 120, trigger: .wake(screenLocked: true)),
                .deferredToUnlock)
            XCTAssertEqual(
                breaker.retryStopNow(now: 125, trigger: .networkPath(screenLocked: true)),
                .deferredToUnlock)
            XCTAssertFalse(breaker.earlyRetryUsed)
            XCTAssertEqual(breaker.admit(now: 125), .failFast(.stopped(classification)))
            XCTAssertEqual(breaker.retryStopNow(now: 135, trigger: .screenUnlock), .attempt)
            XCTAssertEqual(breaker.admit(now: 135), .connect)
            breaker.attemptFailed(classification, now: 136)
            XCTAssertEqual(breaker.stopRetryAt, 300, "the interval's own retry stays where it was")
            XCTAssertEqual(
                breaker.retryStopNow(now: 200, trigger: .wake(screenLocked: false)),
                .allowanceSpent)
        }
    }

    /// The slow timer attempts whether the screen is locked or not, and behind a locked
    /// screen it is refused like the attempt before it. The unlock seconds later is the
    /// first moment an attempt can work, and it is not merged into the locked one.
    func testAnUnlockIsNeverMergedIntoAnAttemptMadeWhileLocked() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.authenticationFailed, now: 0)
        XCTAssertEqual(breaker.admit(now: 300, screenLocked: true), .connect,
                       "the slow timer attempts whether the screen is locked or not")
        XCTAssertTrue(breaker.lastAttemptWhileLocked)
        breaker.attemptFailed(.authenticationFailed, now: 301)
        XCTAssertEqual(breaker.retryStopNow(now: 311, trigger: .screenUnlock), .attempt)
        XCTAssertEqual(breaker.admit(now: 311), .connect)
        XCTAssertFalse(breaker.lastAttemptWhileLocked)
        breaker.attemptSucceeded()
        XCTAssertEqual(breaker.admit(now: 312), .proceed)
    }

    /// Only the unlock is exempt from the debounce, and only after a locked attempt: a
    /// wake or a path change seconds after a locked attempt is still merged, whatever the
    /// screen says now.
    func testOnlyTheUnlockSkipsTheDebounceAfterALockedAttempt() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0, screenLocked: true)
        breaker.attemptFailed(.authenticationFailed, now: 1)
        XCTAssertEqual(
            breaker.retryStopNow(now: 20, trigger: .wake(screenLocked: false)), .merged)
        XCTAssertEqual(
            breaker.retryStopNow(now: 25, trigger: .networkPath(screenLocked: false)), .merged)
        XCTAssertEqual(breaker.retryStopNow(now: 30, trigger: .screenUnlock), .attempt)
    }

    /// The four in ten minutes is a rule of its own. An early attempt just before the
    /// scheduled retry pushes that retry out to the debounce after it; two scheduled
    /// retries made with the screen locked, each followed a second later by an unlock that
    /// is not merged into it, would then make five refused attempts in 541 s. The fifth
    /// waits until the first has left the window.
    func testTheRefusalBudgetHoldsTheUnlockThatWouldBeTheFifthInTenMinutes() {
        var breaker = CircuitBreaker(jitter: { $0 * 0.8 })
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.authenticationFailed, now: 0)
        XCTAssertEqual(breaker.stopRetryAt, 240)

        XCTAssertEqual(breaker.retryStopNow(now: 230, trigger: .wake(screenLocked: false)), .attempt)
        XCTAssertEqual(breaker.admit(now: 230), .connect)
        breaker.attemptFailed(.authenticationFailed, now: 230)
        XCTAssertEqual(breaker.stopRetryAt, 290)

        XCTAssertEqual(breaker.admit(now: 290, screenLocked: true), .connect)
        breaker.attemptFailed(.authenticationFailed, now: 290)
        XCTAssertEqual(breaker.retryStopNow(now: 291, trigger: .screenUnlock), .attempt)
        XCTAssertEqual(breaker.admit(now: 291), .connect)
        breaker.attemptFailed(.authenticationFailed, now: 291)
        XCTAssertEqual(breaker.stopRetryAt, 770)

        XCTAssertEqual(breaker.admit(now: 770, screenLocked: true), .connect)
        breaker.attemptFailed(.authenticationFailed, now: 770)
        XCTAssertEqual(breaker.refusals(inWindowEndingAt: 771), 4)
        XCTAssertEqual(breaker.retryStopNow(now: 771, trigger: .screenUnlock), .overBudget)
        XCTAssertFalse(breaker.earlyRetryUsed, "held back, not spent")
        XCTAssertEqual(breaker.admit(now: 771), .failFast(.stopped(.authenticationFailed)))
        XCTAssertEqual(breaker.retryStopNow(now: 829, trigger: .screenUnlock), .overBudget)
        XCTAssertEqual(breaker.retryStopNow(now: 830, trigger: .screenUnlock), .attempt)
    }

    /// Wake, path changes, locks and unlocks in any order against a server that refuses
    /// everything, every early attempt the rules allow taken at once, and the screen often
    /// locked just before the slow timer fires and unlocked seconds after it. Whatever the
    /// order, never more than four attempts in any ten minutes and ten in the first hour;
    /// and the sequences do reach the case the budget is there for.
    func testTheRefusalBudgetHoldsOverMixedTriggers() {
        var heldByTheBudget = 0
        for seed in UInt64(1)...60 {
            for factor in [0.8, 1.0, 1.2] {
                var random = SplitMix64(seed: seed)
                var breaker = CircuitBreaker(jitter: { $0 * factor })
                var locked = false
                var lockedAttemptAt: Double?
                var attempts: [Double] = [0]
                _ = breaker.admit(now: 0)
                breaker.attemptFailed(.authenticationFailed, now: 0)
                var now = 0.0
                while now < 2 * 3600 {
                    now += 1
                    var trigger: CircuitBreaker.EarlyRetryTrigger?
                    if locked, let at = lockedAttemptAt, now - at <= 5,
                        Int.random(in: 0..<3, using: &random) == 0
                    {
                        locked = false
                        trigger = .screenUnlock
                    } else if !locked, let due = breaker.stopRetryAt, due - now >= 0,
                        due - now < 3, Int.random(in: 0..<2, using: &random) == 0
                    {
                        locked = true
                    } else {
                        switch Int.random(in: 0..<1000, using: &random) {
                        case 0..<6: locked = true
                        case 6..<12 where locked:
                            locked = false
                            trigger = .screenUnlock
                        case 12..<16: trigger = .wake(screenLocked: locked)
                        case 16..<20: trigger = .networkPath(screenLocked: locked)
                        default: break
                        }
                    }
                    if let trigger {
                        let outcome = breaker.retryStopNow(now: now, trigger: trigger)
                        if outcome == .overBudget { heldByTheBudget += 1 }
                        if outcome == .attempt {
                            XCTAssertEqual(breaker.admit(now: now, screenLocked: locked), .connect)
                            attempts.append(now)
                            breaker.attemptFailed(.authenticationFailed, now: now)
                            continue
                        }
                    }
                    if case .connect = breaker.admit(now: now, screenLocked: locked) {
                        attempts.append(now)
                        if locked { lockedAttemptAt = now }
                        breaker.attemptFailed(.authenticationFailed, now: now)
                    }
                }
                let context = "seed \(seed), jitter \(factor): \(attempts)"
                let busiestTenMinutes = attempts.map { start in
                    attempts.filter { $0 >= start && $0 < start + 600 }.count
                }.max() ?? 0
                XCTAssertLessThanOrEqual(busiestTenMinutes, 4, context)
                XCTAssertLessThanOrEqual(attempts.filter { $0 < 3600 }.count, 10, context)
            }
        }
        XCTAssertGreaterThan(heldByTheBudget, 0, "no sequence reached the budget")
    }

    /// A refused password is retried by nothing: no slow timer, and no wake, path change
    /// or unlock. Only `clearStop` - `debug breaker --connect` - lets an attempt out.
    func testARefusedPasswordIsNeverRetriedOnItsOwn() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.passwordRefused, now: 0)
        XCTAssertTrue(breaker.isStopped)
        XCTAssertNil(breaker.stopRetryAt)
        for trigger in [
            CircuitBreaker.EarlyRetryTrigger.wake(screenLocked: false), .networkPath(screenLocked: false),
            .screenUnlock,
        ] {
            XCTAssertEqual(breaker.retryStopNow(now: 1000, trigger: trigger), .notRetriedEarly)
        }
        XCTAssertFalse(breaker.rearmOneAttempt())
        breaker.reset()
        breaker.setNetworkPath(false)
        breaker.setNetworkPath(true)
        XCTAssertEqual(breaker.admit(now: 100_000), .failFast(.stopped(.passwordRefused)))
        breaker.clearStop()
        XCTAssertEqual(breaker.admit(now: 100_001), .connect)
    }

    /// A deadline stop gets neither: no unattended timer, and wake, a path change or an
    /// unlock do not lift it on their own. Its triggers are the presence-gated re-arm's.
    func testADeadlineStopHasNoSlowRetry() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.authenticationDeadline, now: 0)
        XCTAssertNil(breaker.stopRetryAt)
        for trigger in [
            CircuitBreaker.EarlyRetryTrigger.wake(screenLocked: true), .wake(screenLocked: false),
            .networkPath(screenLocked: false), .screenUnlock,
        ] {
            XCTAssertEqual(breaker.retryStopNow(now: 1000, trigger: trigger), .notRetriedEarly)
        }
        XCTAssertEqual(breaker.admit(now: 100_000), .failFast(.stopped(.authenticationDeadline)))
    }

    func testOnlyADeadlineStopIsReArmable() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.authenticationFailed, now: 0)
        XCTAssertFalse(breaker.rearmOneAttempt())
        XCTAssertTrue(breaker.isStopped)

        var deadline = self.breaker()
        _ = deadline.admit(now: 0)
        deadline.attemptFailed(.authenticationDeadline, now: 0)
        XCTAssertTrue(deadline.isStopped)
        XCTAssertTrue(deadline.rearmOneAttempt())
        // Exactly one attempt: it connects once, and a second failure stops it again.
        XCTAssertEqual(deadline.admit(now: 1), .connect)
        deadline.attemptFailed(.authenticationDeadline, now: 2)
        XCTAssertEqual(deadline.admit(now: 2), .failFast(.stopped(.authenticationDeadline)))
    }

    func testClearStopIsWhatSshdriveTestDoes() {
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.authenticationFailed, now: 0)
        breaker.clearStop()
        XCTAssertEqual(breaker.admit(now: 0), .connect)
    }

    func testAChannelLimitIsTransientRatherThanAStop() {
        // A running location drops a channel rather than reconnecting
        // (docs/design/ssh.md), so `MaxSessions` must never stop the location.
        var breaker = self.breaker()
        _ = breaker.admit(now: 0)
        breaker.attemptFailed(.channelLimitReached, now: 0)
        XCTAssertFalse(breaker.isStopped)
    }

    /// SplitMix64, so a seed is the same sequence on every platform.
    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
