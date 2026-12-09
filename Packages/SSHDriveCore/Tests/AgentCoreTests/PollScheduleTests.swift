import Foundation
import XCTest
@testable import AgentCore

/// The schedule for tiers 0 and 1 (docs/design/change-detection.md).
final class PollScheduleTests: XCTestCase {

    func testSixtySecondsInsideTheTouchWindow() {
        // "Every 60 s while the user has touched the domain in the last 10 minutes."
        XCTAssertTrue(PollSchedule.isActive(lastTouch: 1000, now: 1000))
        XCTAssertTrue(PollSchedule.isActive(lastTouch: 1000, now: 1500))
        XCTAssertEqual(PollSchedule.interval(lastTouch: 1000, now: 1500), 60)
    }

    func testTenMinutesOutsideIt() {
        // "every 10 min otherwise".
        XCTAssertFalse(PollSchedule.isActive(lastTouch: 1000, now: 1601))
        XCTAssertEqual(PollSchedule.interval(lastTouch: 1000, now: 1601), 600)
    }

    func testTheWindowBoundaryIsInclusive() {
        XCTAssertTrue(PollSchedule.isActive(lastTouch: 1000, now: 1600))
        XCTAssertFalse(PollSchedule.isActive(lastTouch: 1000, now: 1600.001))
    }

    func testADomainNeverTouchedThisSessionIsIdle() {
        XCTAssertFalse(PollSchedule.isActive(lastTouch: nil, now: 10_000))
        XCTAssertEqual(PollSchedule.interval(lastTouch: nil, now: 10_000), 600)
    }

    func testTheNextFireIsMeasuredFromTheLastCycleAndNotFromNow() {
        // A cycle that ran long must not push the schedule out by its own duration.
        XCTAssertEqual(PollSchedule.nextFire(lastCycle: 1000, lastTouch: 990, now: 1005), 1060)
        XCTAssertEqual(PollSchedule.nextFire(lastCycle: 1000, lastTouch: nil, now: 1005), 1600)
        // A caller that is already late gets a time in the past, which means fire now.
        XCTAssertLessThan(PollSchedule.nextFire(lastCycle: 1000, lastTouch: 2000, now: 2000), 2000)
    }

    /// The clock the agent passes starts at boot, and an agent started at login runs on it
    /// from seconds after the boot. Its first cycle is due at once all the same, and it is
    /// the full sweep that catches up on what changed while the Mac was off.
    func testTheFirstCycleIsDueAtOnceHoweverLittleTheClockHasRun() {
        XCTAssertEqual(PollSchedule.nextFire(lastCycle: nil, lastTouch: nil, now: 30), 30)
        XCTAssertEqual(PollSchedule.nextFire(lastCycle: nil, lastTouch: 25, now: 30), 30)
        XCTAssertEqual(
            PollSchedule.nextFire(lastCycle: nil, lastTouch: nil, now: 30, lastCycleSeconds: 56.8),
            30)
    }

    func testTheInsurancePassIsDueAtThirtyMinutes() {
        // "a sweep still runs every 30 min as insurance against missed events".
        XCTAssertFalse(PollSchedule.insuranceDue(lastFullSweep: 0, now: 1799))
        XCTAssertTrue(PollSchedule.insuranceDue(lastFullSweep: 0, now: 1800))
        XCTAssertTrue(PollSchedule.insuranceDue(lastFullSweep: 0, now: 100_000))
    }

    /// Measured on a real install (2026-09-05): a sweep of a large home directory took
    /// 56.8 s of its own 60 s interval, so the location swept without pause and the exec
    /// channel was never free. A cycle may have a third of its interval
    /// (docs/design/change-detection.md).
    func testACycleThatConsumesItsIntervalBacksTheScheduleOff() {
        XCTAssertEqual(
            PollSchedule.interval(lastTouch: 990, now: 1000, lastCycleSeconds: 56.8),
            56.8 * 3, accuracy: 0.001)
        // A quick cycle changes nothing.
        XCTAssertEqual(
            PollSchedule.interval(lastTouch: 990, now: 1000, lastCycleSeconds: 1.2), 60)
        // And an idle location keeps its slower cadence rather than a faster backoff.
        XCTAssertEqual(
            PollSchedule.interval(lastTouch: nil, now: 10_000, lastCycleSeconds: 56.8), 600)
        // Capped, so nothing ever goes unwatched for longer than the insurance sweep.
        XCTAssertEqual(
            PollSchedule.interval(lastTouch: 990, now: 1000, lastCycleSeconds: 3600),
            PollSchedule.maximumInterval)
        // The backoff is what the next fire uses.
        XCTAssertEqual(
            PollSchedule.nextFire(
                lastCycle: 1000, lastTouch: 990, now: 1005, lastCycleSeconds: 56.8),
            1000 + 56.8 * 3, accuracy: 0.001)
    }

    /// `status` has to say when the cadence is not the documented one
    /// (docs/design/change-detection.md).
    func testTheBackoffIsReportedAndOnlyWhenItIsInForce() {
        XCTAssertNil(
            PollSchedule.backoffNote(lastTouch: 990, now: 1000, lastCycleSeconds: 1.2))
        let note = PollSchedule.backoffNote(lastTouch: 990, now: 1000, lastCycleSeconds: 56.8)
        XCTAssertNotNil(note)
        XCTAssertTrue(note!.contains("56.8s"), note ?? "")
        XCTAssertTrue(note!.contains("170s"), note ?? "")
    }

    func testTheConstantsAreTheDocumentedValues() {
        XCTAssertEqual(PollSchedule.activeInterval, 60)
        XCTAssertEqual(PollSchedule.idleInterval, 600)
        XCTAssertEqual(PollSchedule.touchWindow, 600)
        XCTAssertEqual(PollSchedule.insuranceInterval, 1800)
    }

    /// A sweep that keeps timing out backs off: one paced interval after the first
    /// timeout, doubling, never more than 30 minutes, and the first sweep that completes
    /// ends it.
    func testConsecutiveSweepTimeoutsSkipTheSweepForADoublingInterval() {
        var backoff = SweepTimeoutBackoff()
        XCTAssertFalse(backoff.skipsSweep(now: 0))
        backoff.sweepTimedOut(now: 300, interval: 900)
        XCTAssertTrue(backoff.skipsSweep(now: 900), "the next paced cycle polls")
        XCTAssertFalse(backoff.skipsSweep(now: 1200))
        backoff.sweepTimedOut(now: 1500, interval: 900)
        XCTAssertEqual(backoff.skipUntil, 3300)
        backoff.sweepTimedOut(now: 3600, interval: 900)
        XCTAssertEqual(backoff.skipUntil, 3600 + SweepTimeoutBackoff.capSeconds)
        backoff.sweepTimedOut(now: 6000, interval: 900)
        XCTAssertEqual(backoff.skipUntil, 6000 + 1800, "capped at 30 minutes")
        backoff.sweepCompleted()
        XCTAssertFalse(backoff.skipsSweep(now: 6001))
        XCTAssertEqual(backoff.consecutiveTimeouts, 0)
    }
}
