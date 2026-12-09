import Foundation
import Index
import XCTest
@testable import AgentCore

/// When the agent prunes a location's anchors and backs up its index
/// (docs/design/item-index.md).
final class IndexUpkeepTests: XCTestCase {

    func testTheFirstPassOfARunPrunesAtOnce() {
        XCTAssertEqual(IndexUpkeep.secondsUntilPrune(lastPrune: nil, now: 30), 0)
    }

    func testTheNextPassIsADayAfterTheLast() {
        XCTAssertEqual(IndexUpkeep.secondsUntilPrune(lastPrune: 1000, now: 1000), 86_400)
        XCTAssertEqual(IndexUpkeep.secondsUntilPrune(lastPrune: 1000, now: 4600), 82_800)
        XCTAssertEqual(IndexUpkeep.secondsUntilPrune(lastPrune: 1000, now: 87_400), 0)
    }

    /// Both readings are of the clock that counts sleep, so a day spent asleep is a day,
    /// and a pass that fell due during a sleep is due at the wake, not owed a day more.
    func testAPassThatFellDueDuringASleepIsDueNow() {
        XCTAssertEqual(
            IndexUpkeep.secondsUntilPrune(lastPrune: 1000, now: 1000 + 31 * 86_400), 0)
    }

    // MARK: The daily backup

    private func moment(wall: Double, continuous: Double, boot: String = "a") -> StoredTime {
        StoredTime(wall: wall, continuous: continuous, boot: boot)
    }

    func testAnIndexWithNoBackupIsBackedUpAtOnce() {
        XCTAssertEqual(
            IndexUpkeep.secondsUntilBackup(lastBackup: nil, now: moment(wall: 5, continuous: 5)),
            0)
    }

    /// Within one boot the day is on the clock that counts sleep: a step of the wall clock
    /// neither brings the backup forward nor puts it off, and a day asleep is a day.
    func testWithinABootTheDayCountsSleepAndIgnoresTheWallClock() {
        let last = moment(wall: 1_000_000, continuous: 500)
        XCTAssertEqual(
            IndexUpkeep.secondsUntilBackup(
                lastBackup: last, now: moment(wall: 1_000_000 + 3 * 86_400, continuous: 4100)),
            82_800, "three days forward on the wall clock")
        XCTAssertEqual(
            IndexUpkeep.secondsUntilBackup(
                lastBackup: last, now: moment(wall: 1_000_000 - 86_400, continuous: 500 + 86_400)),
            0, "a day back on the wall clock, a day on the clock that counts sleep")
    }

    /// The clock that counts sleep starts again at boot, so across a reboot the wall clock
    /// measures the day, and a wall clock set back past the last backup leaves nothing to
    /// measure from: the backup is taken at once.
    func testAcrossARebootTheWallClockMeasuresTheDay() {
        let last = moment(wall: 1_000_000, continuous: 900_000, boot: "a")
        XCTAssertEqual(
            IndexUpkeep.secondsUntilBackup(
                lastBackup: last, now: moment(wall: 1_003_600, continuous: 30, boot: "b")),
            82_800)
        XCTAssertEqual(
            IndexUpkeep.secondsUntilBackup(
                lastBackup: last, now: moment(wall: 1_090_000, continuous: 30, boot: "b")),
            0)
        XCTAssertEqual(
            IndexUpkeep.secondsUntilBackup(
                lastBackup: last, now: moment(wall: 999_000, continuous: 30, boot: "b")),
            0, "a wall clock behind the last backup")
    }
}
