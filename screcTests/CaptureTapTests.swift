import CoreMedia
import XCTest

final class CaptureTapTests: XCTestCase {
    /// Only ever called on the test's thread.
    private final class Log: CaptureTap, @unchecked Sendable {
        enum Entry: Equatable { case frame(Int, Double), audio(Double), paused, resumed, ended }
        var entries: [Entry] = []

        func frame(_ pixels: CVPixelBuffer, capturedAt time: CMTime) {
            entries.append(.frame(SyntheticSource.number(in: pixels), time.seconds))
        }
        func audio(_ sample: CMSampleBuffer, track: FootageTrack, capturedAt time: CMTime) {
            entries.append(.audio(time.seconds))
        }
        func paused() { entries.append(.paused) }
        func resumed() { entries.append(.resumed) }
        func ended() { entries.append(.ended) }
    }

    private var taps = CaptureTaps()
    private var pool: CVPixelBufferPool?

    private func picture(_ number: Int) -> CVPixelBuffer {
        SyntheticSource.makeFrame(number: number, width: 160, height: 90, pool: &pool)!
    }
    private func seconds(_ value: Double) -> CMTime { CMTime(seconds: value, preferredTimescale: 90_000) }
    private var tone: CMSampleBuffer {
        SyntheticSource.makeTone(frequency: 440, position: 0, count: 960, at: .zero)!
    }

    func testNothingToShowBeforeTheFirstFrame() {
        let log = Log()
        taps.attach(log, at: seconds(1))
        XCTAssertEqual(log.entries, [])
        XCTAssertNil(taps.currentFrame)
        taps.frame(picture(1), at: seconds(2))
        XCTAssertEqual(log.entries, [.frame(1, 2)])
    }

    func testAttachingShowsTheCurrentPicture() {
        taps.frame(picture(7), at: seconds(1))
        let log = Log()
        taps.attach(log, at: seconds(5))
        taps.attach(log, at: seconds(6))
        XCTAssertEqual(log.entries, [.frame(7, 5)])
    }

    /// The picture sent on attaching is stamped later than a frame still on its way.
    func testAFrameOvertakenByARepeatStillArrives() {
        taps.frame(picture(1), at: seconds(1))
        let log = Log(), other = Log()
        taps.attach(other, at: seconds(1.5))
        taps.attach(log, at: seconds(2))
        taps.frame(picture(2), at: seconds(1.9))
        XCTAssertEqual(log.entries, [.frame(1, 2), .frame(2, seconds(2).seconds + 1 / 90_000)])
        XCTAssertEqual(other.entries.last, .frame(2, 1.9))
    }

    func testPause() {
        let early = Log(), late = Log()
        taps.attach(early, at: .zero)
        taps.frame(picture(1), at: seconds(1))
        taps.pause()
        XCTAssertNil(taps.currentFrame)
        taps.attach(late, at: seconds(2))
        // Captured just before the pause, delivered during it.
        taps.frame(picture(2), at: seconds(1.1))
        taps.audio(tone, track: .systemAudio, at: seconds(1.1))
        taps.resume(at: seconds(3))
        taps.audio(tone, track: .systemAudio, at: seconds(3))
        XCTAssertEqual(early.entries, [.frame(1, 1), .paused, .resumed, .frame(2, 3), .audio(3)])
        XCTAssertEqual(late.entries, [.paused, .resumed, .frame(2, 3), .audio(3)])
    }

    func testCurrentFrameCountsChangesOnly() {
        taps.frame(picture(1), at: seconds(1))
        XCTAssertEqual(taps.currentFrame?.number, 1)
        taps.attach(Log(), at: seconds(2))
        taps.pause()
        taps.resume(at: seconds(3))
        XCTAssertEqual(taps.currentFrame?.number, 1)
        taps.frame(picture(2), at: seconds(4))
        XCTAssertEqual(taps.currentFrame?.number, 2)
    }

    func testEnd() {
        let log = Log(), late = Log()
        taps.attach(log, at: .zero)
        taps.frame(picture(1), at: seconds(1))
        taps.end()
        taps.end()
        taps.frame(picture(2), at: seconds(2))
        taps.attach(late, at: seconds(3))
        XCTAssertEqual(log.entries, [.frame(1, 1), .ended])
        XCTAssertEqual(late.entries, [.ended])
        XCTAssertNil(taps.currentFrame)
    }

    func testDetach() {
        let log = Log(), other = Log()
        taps.attach(log, at: .zero)
        taps.attach(other, at: .zero)
        taps.detach(log)
        taps.frame(picture(1), at: seconds(1))
        XCTAssertEqual(log.entries, [])
        XCTAssertEqual(other.entries, [.frame(1, 1)])
    }
}
