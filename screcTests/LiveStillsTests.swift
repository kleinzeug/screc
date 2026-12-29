import CoreMedia
import CoreVideo
import CryptoKit
import XCTest

final class LiveStillsTests: XCTestCase {
    /// `color`: blue, green and red at a place.
    private func picture(_ width: Int, _ height: Int, format: OSType = kCVPixelFormatType_32BGRA,
                         color: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, nil, &buffer)
        let picture = try XCTUnwrap(buffer)
        guard format == kCVPixelFormatType_32BGRA else { return picture }
        CVPixelBufferLockBaseAddress(picture, [])
        defer { CVPixelBufferUnlockBaseAddress(picture, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(picture)).assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let row = base + y * CVPixelBufferGetBytesPerRow(picture)
            for x in 0..<width { (row[4 * x], row[4 * x + 1], row[4 * x + 2]) = color(x, y) }
        }
        return picture
    }

    private func pixel(_ still: LiveStill, _ x: Int, _ y: Int) -> Int {
        let place = 2 * (y * LiveStill.columns + x)
        return Int(still.pixels[place]) << 8 | Int(still.pixels[place + 1])
    }

    func testColorsAndOrder() throws {
        // Red on the left, blue on the right, white below.
        let still = try XCTUnwrap(LiveStill(picture(1600, 900) { x, y in
            y >= 450 ? (255, 255, 255) : x < 800 ? (0, 0, 255) : (255, 0, 0)
        }))
        XCTAssertEqual([still.width, still.height, still.pixels.count], [1600, 900, 1152])
        XCTAssertEqual(pixel(still, 0, 0), 0xf800)
        XCTAssertEqual(pixel(still, 15, 8), 0xf800)
        XCTAssertEqual(pixel(still, 16, 0), 0x001f)
        XCTAssertEqual(pixel(still, 0, 9), 0xffff)
        XCTAssertEqual(pixel(still, 31, 17), 0xffff)
    }

    func testDetailsAreAveragedAway() throws {
        // Lines as fine as letters.
        let still = try XCTUnwrap(LiveStill(picture(1920, 1080) { x, _ in
            x % 4 < 2 ? (0, 0, 0) : (255, 255, 255)
        }))
        for x in 0..<32 {
            XCTAssertEqual(Double(pixel(still, x, 5) >> 5 & 63), 31.5, accuracy: 3)
        }
    }

    func testASmallRegionCannotBeReadEither() throws {
        // Twice as large as ordinary text on a Retina display, in regions of any size.
        for (width, height) in [(16, 16), (128, 72), (400, 224), (900, 500), (1500, 840)] {
            let still = try XCTUnwrap(LiveStill(picture(width, height) { x, _ in
                x % 12 < 6 ? (0, 0, 0) : (255, 255, 255)
            }))
            let levels = Set((0..<576).map { pixel(still, $0 % 32, $0 / 32) })
            XCTAssertLessThanOrEqual(levels.count, max(1, width / LiveStill.minBlock), "\(width)")
            for level in levels { XCTAssertEqual(Double(level >> 5 & 63), 31.5, accuracy: 11, "\(width)") }
        }
        let tiny = try XCTUnwrap(LiveStill(picture(95, 95) { x, _ in x < 40 ? (0, 0, 0) : (255, 255, 255) }))
        XCTAssertEqual(Set((0..<576).map { pixel(tiny, $0 % 32, $0 / 32) }).count, 1, "one colour")
    }

    func testAnyShape() throws {
        for (width, height) in [(1, 1), (31, 17), (300, 1200), (5120, 200)] {
            let still = try XCTUnwrap(LiveStill(picture(width, height) { _, _ in (0, 255, 0) }))
            XCTAssertEqual(still.pixels.count, LiveStill.byteCount)
            XCTAssertTrue((0..<576).allSatisfy { pixel(still, $0 % 32, $0 / 32) == 0x07e0 }, "\(width)x\(height)")
        }
        XCTAssertNil(LiveStill(try picture(64, 64, format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) { _, _ in (0, 0, 0) }))
    }

    func testNoneDuringAPauseAndAfterTheEnd() throws {
        let picture = try picture(64, 36) { _, _ in (0, 0, 0) }
        let ended = expectation(description: "ended")
        let stills = LiveStills { ended.fulfill() }
        XCTAssertNil(stills.current)
        stills.frame(picture, capturedAt: .zero)
        XCTAssertNotNil(stills.current)
        stills.paused()
        XCTAssertNil(stills.current)
        stills.resumed()
        stills.frame(picture, capturedAt: .zero)
        XCTAssertNotNil(stills.current)
        stills.ended()
        XCTAssertNil(stills.current)
        wait(for: [ended], timeout: 1)
    }

    // MARK: Who gets one when

    private func visitors(_ count: Int) -> [LiveProtocol.Visitor] {
        (0..<count).map { _ in
            .init(link: .recording, key: VisitorKey(P256.KeyAgreement.PrivateKey().publicKey))
        }
    }

    private func still(_ value: UInt8) -> LiveStill { .init(width: 1, height: 1, pixels: Data([value])) }

    /// Ten times a second for a while; the picture changes all the time, unless `value` says otherwise.
    private func send(_ schedule: inout LiveStillSchedule, to visitors: [LiveProtocol.Visitor],
                      from start: Double = 0, for seconds: Double,
                      value: (Int) -> UInt8 = { UInt8($0 % 250) }) -> [(Double, Int)] {
        var sent: [(Double, Int)] = []
        for step in 0..<Int(seconds * 10) {
            let now = start + Double(step) / 10
            schedule.send(to: visitors, at: now, picture: { still(value(step)) }) { visitor, _, _ in
                sent.append((now, visitors.firstIndex(of: visitor)!))
                return true
            }
        }
        return sent
    }

    func testOneASecondForAllAndOneInThreeForEach() {
        for count in [1, 2, 3, 10, 15] {
            var schedule = LiveStillSchedule()
            let sent = send(&schedule, to: visitors(count), for: 60)
            for (last, next) in zip(sent, sent.dropFirst()) {
                XCTAssertGreaterThanOrEqual(next.0 - last.0, 0.99, "\(count)")
            }
            for index in 0..<count {
                let times = sent.filter { $0.1 == index }.map(\.0)
                if index >= LiveStillSchedule.maxVisitors {
                    XCTAssertEqual(times, [])
                    continue
                }
                XCTAssertGreaterThanOrEqual(times.count, 60 / Swift.max(count, 3) - 4, "\(index) of \(count)")
                for (last, next) in zip(times, times.dropFirst()) { XCTAssertGreaterThanOrEqual(next - last, 2.99) }
            }
        }
    }

    func testAnUnchangedPictureIsSentOnce() {
        var schedule = LiveStillSchedule()
        let people = visitors(2)
        XCTAssertEqual(send(&schedule, to: people, for: 30) { _ in 1 }.map(\.1), [0, 1])
        XCTAssertEqual(schedule.number, 1)
        // A page that was loaded again has lost it.
        schedule.startOver(people[1])
        XCTAssertEqual(send(&schedule, to: people, from: 30, for: 10) { _ in 1 }.map(\.1), [1])
        XCTAssertEqual(send(&schedule, to: people, from: 40, for: 10) { _ in 2 }.map(\.1), [0, 1])
        XCTAssertEqual(schedule.number, 2)
    }

    func testWhatCouldNotBeSentIsStillDue() {
        var schedule = LiveStillSchedule()
        let people = visitors(1)
        for _ in 0..<3 {
            var tried: [Int] = []
            schedule.send(to: people, at: 1, picture: { still(1) }) { _, number, _ in
                tried.append(number)
                return false
            }
            XCTAssertEqual(tried, [1])
        }
        schedule.send(to: people, at: 1, picture: { nil }) { _, _, _ in XCTFail("a pause"); return true }
        schedule.send(to: [], at: 1, picture: { XCTFail("nobody to look for"); return nil }) { _, _, _ in true }
    }

    func testWhoCannotBeReachedKeepsNobodyWaiting() {
        var schedule = LiveStillSchedule()
        let people = visitors(2)
        var received = 0
        for step in 0..<30 {
            schedule.send(to: people, at: Double(step), picture: { still(UInt8(step)) }) { visitor, _, _ in
                guard visitor == people[1] else { return false }
                received += 1
                return true
            }
        }
        XCTAssertEqual(received, 10)
    }
}
