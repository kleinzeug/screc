import CoreVideo
import ImageIO
import XCTest

final class AgentFramesTests: XCTestCase {
    func testNumbersNeverRepeatAcrossRecordings() {
        var numbers = AgentFrameNumbers()
        XCTAssertEqual(numbers.number(3, in: "a"), 3)
        XCTAssertEqual(numbers.number(3, in: "a"), 3)
        XCTAssertEqual(numbers.number(7, in: "a"), 7)
        XCTAssertEqual(numbers.number(1, in: "b"), 8)
        XCTAssertEqual(numbers.number(7, in: "b"), 14)
        XCTAssertEqual(numbers.number(1, in: "c"), 15)
    }

    func testOneLookIsVisibleForTenSeconds() {
        var watchers = AgentWatchers()
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(watchers.current(now: now), [])
        watchers.look(.codex, now: now)
        XCTAssertEqual(watchers.current(now: now.addingTimeInterval(9.9)), [.codex])
        XCTAssertEqual(watchers.current(now: now.addingTimeInterval(10)), [])
    }

    func testAStreamIsVisibleAsLongAsItIsOpen() {
        var watchers = AgentWatchers()
        let now = Date(timeIntervalSince1970: 1000), later = now.addingTimeInterval(3600)
        watchers.beginStream(.claudeCode)
        watchers.beginStream(.claudeCode)
        XCTAssertEqual(watchers.openStreams(of: .claudeCode), 2)
        watchers.endStream(.claudeCode, hasGlow: true, now: now)
        // Neither the end of the recording nor a disconnected tool hides one
        // that is still open.
        watchers.forgetLooks()
        watchers.forget(.claudeCode)
        XCTAssertEqual(watchers.current(now: later), [.claudeCode])
        watchers.endStream(.claudeCode, hasGlow: true, now: later)
        XCTAssertEqual(watchers.current(now: later.addingTimeInterval(9)), [.claudeCode])
        XCTAssertEqual(watchers.current(now: later.addingTimeInterval(11)), [])
    }

    func testNothingGlowsAfterTheRecordingOrADisconnect() {
        var watchers = AgentWatchers()
        watchers.beginStream(.codex)
        watchers.endStream(.codex, hasGlow: false)
        XCTAssertEqual(watchers.current(), [])
        watchers.endStream(.codex, hasGlow: false)
        XCTAssertEqual(watchers.openStreams(of: .codex), 0)
    }

    private func noise(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        arc4random_buf(CVPixelBufferGetBaseAddress(pixels),
                       CVPixelBufferGetBytesPerRow(pixels) * height)
        return pixels
    }

    private func size(_ jpeg: Data) throws -> [Int] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return [image.width, image.height]
    }

    /// The tests do not touch a buffer while the camera has it.
    private struct Loan: @unchecked Sendable { var pixels: CVPixelBuffer }

    private func shoot(_ pixels: CVPixelBuffer, maxEdge: Int) async throws -> CGImage {
        let loan = Loan(pixels: pixels)
        let result = await AgentCamera().shoot(maxEdge: maxEdge, from: { (loan.pixels, 1) },
                                               isKnown: { _ in false })
        guard case .picture(let image)? = result?.shot else { throw CocoaError(.fileNoSuchFile) }
        return image
    }

    /// Pure noise is the largest JPEG there is.
    func testTheLimitHoldsForTheWorstPicture() async throws {
        let image = try await shoot(noise(2560, 1440), maxEdge: 2576)
        let picture = try XCTUnwrap(AgentPicture.make(image, maxBytes: AgentPicture.maxBytes))
        XCTAssertLessThan(picture.jpeg.count, 700_000)
        XCTAssertLessThan(picture.width, 2560)
        XCTAssertEqual(try size(picture.jpeg), [picture.width, picture.height])
        XCTAssertEqual(Double(picture.width) / Double(picture.height), 16 / 9, accuracy: 0.01)
    }

    func testScaledDownButNeverUp() async throws {
        let pixels = try noise(400, 300)
        let same = try await shoot(pixels, maxEdge: 1568)
        XCTAssertEqual([same.width, same.height], [400, 300])
        let small = try await shoot(pixels, maxEdge: 64)
        XCTAssertEqual([small.width, small.height], [64, 48])
        XCTAssertEqual(try size(XCTUnwrap(AgentPicture.make(small)).jpeg), [64, 48])
        XCTAssertEqual(AgentPicture.size(3000, 2, edge: 64).height, 1)
    }

    /// The capture has five buffers and needs them back.
    func testTheCameraKeepsNoBuffer() async throws {
        weak var buffer: CVPixelBuffer?
        let image: CGImage
        do {
            let pixels = try noise(400, 300)
            buffer = pixels
            image = try await shoot(pixels, maxEdge: 400)
        }
        XCTAssertNil(buffer)
        XCTAssertNotNil(AgentPicture.make(image))
    }

    func testAKnownPictureIsNotCopied() async throws {
        let loan = Loan(pixels: try noise(400, 300))
        let result = await AgentCamera().shoot(maxEdge: 200, from: { (loan.pixels, 7) },
                                               isKnown: { $0 == 7 })
        guard case .unchanged(200, 150)? = result?.shot else { return XCTFail("copied") }
        XCTAssertEqual(result?.number, 7)
        let none = await AgentCamera().shoot(maxEdge: 200, from: { nil }, isKnown: { _ in false })
        XCTAssertNil(none)
    }
}
