import AVFoundation
import XCTest

/// Records the synthetic screen with the real engine, which draws the clicks.
final class ClickRingTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("screc-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// The screen stops changing while the button is held, and the button is let go
    /// some time later.
    @MainActor
    func testAClickThatIsOverIsNotRepeatedOnAStillScreen() async throws {
        let rings = try await record(releaseAfter: 1.2)
        XCTAssertTrue(rings.contains { $0 > 100 }, "the click was not recorded: \(rings)")
        XCTAssertLessThan(try XCTUnwrap(rings.last), 20, "\(rings.suffix(8))")
    }

    /// The only picture that arrives has the ring, and the click is over before an idle
    /// screen is looked at for the first time.
    @MainActor
    func testAClickThatEndsWithTheLastPictureIsClearedToo() async throws {
        let rings = try await record(releaseAfter: nil)
        XCTAssertTrue(rings.contains { $0 > 100 }, "the click was not recorded: \(rings)")
        XCTAssertLessThan(try XCTUnwrap(rings.last), 20, "\(rings.suffix(8))")
    }

    /// The brightness of the ring in every frame of the file. Nil: released by the last
    /// picture itself, before the engine can look again.
    @MainActor
    private func record(releaseAfter delay: Double?) async throws -> [Int] {
        let source = InputOverlaySource()
        var state = InputVisualState()
        state.showsClicks = true
        // Where the picture is black.
        state.mouse = NSPoint(x: 320, y: 60)
        state.buttons = [0]
        source.publish(state)
        var released = state
        released.buttons = []

        var config = RecordingConfig()
        config.videoBitrateKbps = 4000
        let session = try FootageSession(storage: folder, manifest: .init(
            started: Date(), micGain: 1, audioBitrateKbps: 96, audioChannels: 2))
        let engine = ScreenRecorderEngine(
            target: .synthetic(CGSize(width: 640, height: 360)), config: config, session: session,
            overlay: source, overlayArea: CGRect(x: 0, y: 0, width: 640, height: 360))
        let frames = delay == nil ? 1 : 20
        engine.syntheticFrameLimit = frames
        let release = Release(after: frames) { [released] in source.publish(released) }
        if delay == nil { engine.attach(release) }
        try await engine.start()
        try await Task.sleep(for: .seconds(0.7 + (delay ?? 0)))
        source.publish(released)
        // Long enough for the repeats of an idle screen.
        try await Task.sleep(for: .seconds(2.5))
        let rest = try await engine.stop().rest
        let clip = try XCTUnwrap(rest)
        let movie = folder.appendingPathComponent("click.mp4")
        try await ClipJoiner.join(clip, to: movie)
        return try await Self.rings(in: movie)
    }

    /// Runs on the engine's queue right after a picture was drawn, so before anything
    /// else can happen there.
    private final class Release: CaptureTap, @unchecked Sendable {
        private var remaining: Int
        private let action: @Sendable () -> Void
        init(after frames: Int, _ action: @escaping @Sendable () -> Void) {
            remaining = frames
            self.action = action
        }
        func frame(_ pixels: CVPixelBuffer, capturedAt time: CMTime) {
            remaining -= 1
            if remaining == 0 { action() }
        }
        func audio(_ sample: CMSampleBuffer, track: FootageTrack, capturedAt time: CMTime) {}
        func paused() {}
        func resumed() {}
        func ended() {}
    }

    private static func rings(in movie: URL) async throws -> [Int] {
        let asset = AVURLAsset(url: movie)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: try await asset.loadTracks(withMediaType: .video)[0], outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var result: [Int] = []
        while let sample = output.copyNextSampleBuffer() {
            if let pixels = CMSampleBufferGetImageBuffer(sample) { result.append(ring(in: pixels)) }
        }
        return result
    }

    /// The brightest spot around the click.
    private static func ring(in pixels: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return -1 }
        var brightest = 0
        for y in height * 3 / 4..<height * 11 / 12 {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(pixels))
                .assumingMemoryBound(to: UInt8.self)
            for x in width * 9 / 20..<width * 11 / 20 {
                brightest = max(brightest, Int(row[x * 4]), Int(row[x * 4 + 1]), Int(row[x * 4 + 2]))
            }
        }
        return brightest
    }
}
