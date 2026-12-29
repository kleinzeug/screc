import XCTest

final class RecordingDetailsTests: XCTestCase {
    func testSummary() {
        let size = ByteCountFormatter.string(fromByteCount: 54_800_000, countStyle: .file)
        var details = RecordingDetails(seconds: 151.2, width: 1280, height: 720, source: "Region")
        XCTAssertEqual(details.summary(isGIF: false, bytes: 54_800_000),
                       "2:31 · Region 1280 × 720 · \(size)")
        details.source = "Safari"
        details.ringSeconds = 300
        XCTAssertEqual(details.summary(isGIF: true, bytes: 54_800_000, isRecovered: true),
                       "2:31 · GIF · Safari 1280 × 720 · last 5 min · \(size) · recovered")
        // Nothing known yet.
        XCTAssertEqual(RecordingDetails().summary(isGIF: false, bytes: 54_800_000), size)
        XCTAssertFalse(RecordingDetails().isMeasured)
    }

    func testLength() {
        XCTAssertEqual([0, 0.4, 7, 59.6, 3599, 3723].map(RecordingDetails.length),
                       ["0:00", "0:00", "0:07", "1:00", "59:59", "1:02:03"])
    }

    func testAnUnreadableFileTellsNothing() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        let details = await RecordingDetails(source: "Region").measured(url)
        XCTAssertEqual(details, RecordingDetails(source: "Region"))
    }
}
