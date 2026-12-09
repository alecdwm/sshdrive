import Foundation
import XCTest
@testable import AgentCore

/// When the agent prunes a location's anchors (docs/design/item-index.md).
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
}
