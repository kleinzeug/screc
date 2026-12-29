import XCTest

final class StallWatchTests: XCTestCase {
    func testOnlyStandstillCounts() {
        var watch = StallWatch(limit: 30)
        // Ten minutes of slow progress.
        for second in stride(from: 0.0, to: 600, by: 20) {
            XCTAssertFalse(watch.isStalled("\(second)", at: second))
        }
        XCTAssertFalse(watch.isStalled("580.0", at: 609))
        XCTAssertTrue(watch.isStalled("580.0", at: 611))
        XCTAssertFalse(watch.isStalled("moving again", at: 612))
    }
}
