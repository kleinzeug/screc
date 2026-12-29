import ScreenCaptureKit
import XCTest

final class RecordingOutcomeTests: XCTestCase {
    private let system = NSError(domain: SCStreamErrorDomain,
                                 code: SCStreamError.Code.systemStoppedStream.rawValue)

    func testNothingToSay() {
        XCTAssertNil(RecordingOutcome(savedAtEnd: true).message(cause: nil))
        // A discarded short take is what the setting asks for.
        XCTAssertNil(RecordingOutcome().message(cause: nil))
    }

    func testOnlyClaimsWhatWasSaved() throws {
        let failure = ScrecError.writerFailed("no space")
        for cause in [system as Error, ScrecError.diskFull, failure] {
            for savedAtEnd in [false, true] {
                for savedBefore in [false, true] {
                    let lost = RecordingOutcome(savedAtEnd: savedAtEnd, savedBefore: savedBefore,
                                                keepsFootage: true, error: failure)
                    let text = try XCTUnwrap(lost.message(cause: cause)).text
                    XCTAssertFalse(text.contains("has been saved"), text)
                    XCTAssertFalse(text.contains("already been saved"), text)
                    XCTAssertTrue(text.contains("footage is kept"), text)
                }
            }
            XCTAssertTrue(try XCTUnwrap(RecordingOutcome(savedAtEnd: true)
                .message(cause: cause)).text.contains("has been saved"))
            let nothing = try XCTUnwrap(RecordingOutcome().message(cause: cause)).text
            XCTAssertTrue(nothing.contains("Nothing had been recorded"), nothing)
        }
    }

    func testMissingSoundIsMentioned() throws {
        let quiet = RecordingOutcome(savedAtEnd: true, incompleteSound: [.microphone])
        XCTAssertTrue(try XCTUnwrap(quiet.message(cause: nil)).text.contains("the microphone"))
        // Nothing was saved, so nothing is missing from it.
        XCTAssertNil(RecordingOutcome(incompleteSound: [.microphone]).message(cause: nil))
    }

    /// Agents get this text by itself.
    func testMissingSoundDoesNotClaimThatAFailedRecordingWasSaved() {
        let failure = ScrecError.writerFailed("no space")
        for savedBefore in [false, true] {
            XCTAssertNil(RecordingOutcome(savedBefore: savedBefore, keepsFootage: true,
                                          error: failure, incompleteSound: [.microphone]).missingSound)
        }
        XCTAssertNil(RecordingOutcome(incompleteSound: [.microphone]).missingSound)
        XCTAssertNotNil(RecordingOutcome(savedAtEnd: true, incompleteSound: [.microphone]).missingSound)
    }

    func testTitles() throws {
        let saved = RecordingOutcome(savedAtEnd: true)
        XCTAssertEqual(saved.message(cause: system)?.title, "Recording was ended by the system")
        XCTAssertEqual(saved.message(cause: ScrecError.writerFailed("x"))?.title,
                       "Recording stopped because of an error")
        XCTAssertEqual(RecordingOutcome(keepsFootage: true).message(cause: nil)?.title,
                       "The recording couldn't be saved")
    }
}
