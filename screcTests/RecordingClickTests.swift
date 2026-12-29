import AppKit
import XCTest

final class RecordingClickTests: XCTestCase {
    func testClicksWhileRecording() {
        XCTAssertEqual(RecordingClick.decide([]), .stop)
        XCTAssertEqual(RecordingClick.decide([.option]), .togglePause)
        XCTAssertEqual(RecordingClick.decide([.option, .shift]), .saveAndContinue)
        // Without ⌥ nothing but stopping, whatever else is held.
        XCTAssertEqual(RecordingClick.decide([.shift]), .stop)
        XCTAssertEqual(RecordingClick.decide([.command, .control]), .stop)
        XCTAssertEqual(RecordingClick.decide([.option, .capsLock]), .togglePause)
    }
}
