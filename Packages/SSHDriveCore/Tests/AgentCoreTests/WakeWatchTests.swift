import XCTest
import SSHProcess
@testable import AgentCore

/// The agent's own notice of a sleep with no power message, and how it shares one sleep
/// with the did-wake message (docs/design/offline.md, "A sleep with no power message").
final class WakeWatchTests: XCTestCase {

    private typealias Reading = ChangeDetectionLadder.ClockReading

    /// A look finds a sleep the wrapper may not have survived - its 60 s allowance less
    /// one 15 s interval - and nothing shorter, and looks once an interval.
    func testALookFindsASleepOfTheWrappersAllowanceLessOneInterval() {
        var watch = WakeWatch(at: Reading(continuous: 0, uptime: 0))
        XCTAssertEqual(watch.lookSeconds, 15)
        XCTAssertNil(watch.look(at: Reading(continuous: 15, uptime: 15)), "awake")
        XCTAssertNil(watch.look(at: Reading(continuous: 74, uptime: 30)), "44 s asleep")
        XCTAssertEqual(watch.look(at: Reading(continuous: 134, uptime: 45)), 45)
        XCTAssertEqual(watch.sleepsSeen, 1)
    }

    /// The look first, then the did-wake message for the same sleep: one run.
    func testALookThenTheMessageForTheSameSleepRunOnce() {
        var watch = WakeWatch(at: Reading(continuous: 0, uptime: 0))
        watch.willSleep(at: Reading(continuous: 10, uptime: 10))
        XCTAssertEqual(watch.look(at: Reading(continuous: 610, uptime: 10)), 600)
        XCTAssertFalse(watch.didWake(at: Reading(continuous: 612, uptime: 12)))
        XCTAssertEqual(watch.messagesAlreadyAnswered, 1)
    }

    /// The message first, then the look that goes off at the same wake: one run.
    func testTheMessageThenALookForTheSameSleepRunOnce() {
        var watch = WakeWatch(at: Reading(continuous: 0, uptime: 0))
        watch.willSleep(at: Reading(continuous: 10, uptime: 10))
        XCTAssertTrue(watch.didWake(at: Reading(continuous: 610, uptime: 10)))
        XCTAssertNil(watch.look(at: Reading(continuous: 611, uptime: 11)))
        XCTAssertEqual(watch.sleepsSeen, 0)
    }

    /// A sleep the system announced runs the wake path at its message however short it
    /// was: the will-sleep message dropped every master, and the clocks would not run it.
    func testAShortAnnouncedSleepRunsAtItsMessage() {
        var watch = WakeWatch(at: Reading(continuous: 0, uptime: 0))
        watch.willSleep(at: Reading(continuous: 10, uptime: 10))
        XCTAssertTrue(watch.didWake(at: Reading(continuous: 30, uptime: 10)))
        XCTAssertNil(watch.look(at: Reading(continuous: 31, uptime: 11)))
    }

    /// A sleep after the last notice is a sleep of its own: the message that ends it runs
    /// the wake path although the look before it ran it too.
    func testAMessageAfterAnotherSleepRuns() {
        var watch = WakeWatch(at: Reading(continuous: 0, uptime: 0))
        XCTAssertEqual(watch.look(at: Reading(continuous: 600, uptime: 0)), 600)
        XCTAssertTrue(watch.didWake(at: Reading(continuous: 1_260, uptime: 60)))
        XCTAssertNil(watch.look(at: Reading(continuous: 1_261, uptime: 61)))
    }

    /// A night of dark wakes (MQ-084): every sleep the clocks see runs the wake path, and
    /// the message of the full wake that ends the night, after the look of the same wake,
    /// runs nothing.
    func testEveryDarkWakeRunsTheWakePathAndTheFullWakeAddsNothing() {
        var continuous = 0.0
        var uptime = 0.0
        var watch = WakeWatch(at: Reading(continuous: continuous, uptime: uptime))
        watch.willSleep(at: Reading(continuous: continuous, uptime: uptime))
        for _ in 0 ..< 18 {
            continuous += 3_000
            XCTAssertEqual(watch.look(at: Reading(continuous: continuous, uptime: uptime)), 3_000)
            // A minute in the dark wake, looked at every interval.
            for _ in 0 ..< 4 {
                continuous += 15
                uptime += 15
                XCTAssertNil(watch.look(at: Reading(continuous: continuous, uptime: uptime)))
            }
        }
        XCTAssertFalse(watch.didWake(at: Reading(continuous: continuous + 1, uptime: uptime + 1)))
        XCTAssertEqual(watch.sleepsSeen, 18)
        XCTAssertEqual(watch.messagesAlreadyAnswered, 1)
    }

    /// The first message the agent sees runs, as it did before there were looks, and a
    /// second with no sleep and no will-sleep between does not.
    func testTheFirstMessageRuns() {
        var watch = WakeWatch(at: Reading(continuous: 0, uptime: 0))
        XCTAssertTrue(watch.didWake(at: Reading(continuous: 5, uptime: 5)))
        XCTAssertFalse(watch.didWake(at: Reading(continuous: 6, uptime: 6)))
    }

    /// A run by hand counts as the wake path having run: the message after it, for no new
    /// sleep, runs nothing.
    func testARunByHandAnswersTheNextMessage() {
        var watch = WakeWatch(at: Reading(continuous: 0, uptime: 0))
        watch.willSleep(at: Reading(continuous: 10, uptime: 10))
        watch.wakePathRan(at: Reading(continuous: 20, uptime: 20))
        XCTAssertFalse(watch.didWake(at: Reading(continuous: 21, uptime: 21)))
    }
}
