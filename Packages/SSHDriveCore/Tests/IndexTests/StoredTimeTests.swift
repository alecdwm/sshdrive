import Index
import XCTest

/// `StoredTime`: an interval inside one boot is on the clock that counts sleep, and one
/// across a reboot is on the wall clock (docs/design/item-index.md).
final class StoredTimeTests: XCTestCase {

    func testInsideOneBootTheClockThatCountsSleepDecides() {
        let earlier = StoredTime(wall: 1_000_000, continuous: 5000, boot: "a")
        // An hour back on the wall clock and five minutes on the clock that counts sleep.
        let now = StoredTime(wall: 1_000_000 - 3600 + 300, continuous: 5300, boot: "a")
        XCTAssertEqual(now.seconds(since: earlier), 300)
        XCTAssertEqual(now.wallClockTime(of: earlier), now.wall - 300)
    }

    func testAcrossARebootTheWallClockDecides() {
        let earlier = StoredTime(wall: 1_000_000, continuous: 5000, boot: "a")
        let now = StoredTime(wall: 1_000_420, continuous: 40, boot: "b")
        XCTAssertEqual(now.seconds(since: earlier), 420)
        XCTAssertEqual(now.wallClockTime(of: earlier), 1_000_000)
    }

    func testAReadingWithNoContinuousOrBootFallsBackToTheWallClock() {
        let earlier = StoredTime(wall: 1_000_000)
        let now = StoredTime(wall: 1_000_060, continuous: 5000, boot: "a")
        XCTAssertEqual(now.seconds(since: earlier), 60)
        let noBoot = StoredTime(wall: 1_000_000, continuous: 4000)
        XCTAssertEqual(now.seconds(since: noBoot), 60)
    }

    func testAWallClockStepBackAcrossARebootIsANegativeInterval() {
        let earlier = StoredTime(wall: 1_000_000, continuous: 5000, boot: "a")
        let now = StoredTime(wall: 999_000, continuous: 40, boot: "b")
        XCTAssertEqual(now.seconds(since: earlier), -1000)
    }
}
