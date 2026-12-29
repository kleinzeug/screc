import AVFoundation
import XCTest

/// What happens to footage when something breaks. The rule: whatever reached
/// the disk ends up in a clip, or stays on the disk.
final class FootageFailureTests: XCTestCase {
    private var directory: URL!
    private let queue = DispatchQueue(label: "test.failure")
    private var pool: CVPixelBufferPool?
    private let failures = Failures()

    private final class Failures: @unchecked Sendable {
        private let lock = NSLock()
        private var errors: [Error] = []
        func add(_ error: Error) { lock.withLock { errors.append(error) } }
        var count: Int { lock.withLock { errors.count } }
    }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("screc-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func makeRecorder(ring: Int = 0, microphone: Bool = false) throws -> FootageRecorder {
        var config = RecordingConfig()
        config.ringSeconds = ring
        config.keyframeSeconds = 1
        var tracks = [FootageRecorder.AudioTrack(track: .systemAudio, channels: 2, bitrate: 96_000)]
        if microphone { tracks.append(.init(track: .microphone, channels: 1, bitrate: 96_000)) }
        let folder = directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try FootageRecorder(width: 320, height: 180, config: config, audio: tracks,
                                   directory: folder, queue: queue,
                                   onFailure: { [failures] in failures.add($0) })
    }

    private func time(_ frame: Int) -> CMTime { CMTime(value: CMTimeValue(frame), timescale: 30) }

    /// 30 fps with matching sound. `microphone` picks the frames during which
    /// the microphone delivers.
    @discardableResult
    private func feed(_ recorder: FootageRecorder, _ frames: Range<Int>,
                      microphone: (Int) -> Bool = { _ in false },
                      format: (channels: Int, active: Set<Int>, rate: Int)? = nil) -> Int {
        var accepted = 0
        for frame in frames {
            queue.sync {
                let pixels = SyntheticSource.makeFrame(number: frame, width: 320, height: 180,
                                                       pool: &pool)!
                if recorder.appendFrame(pixels, at: time(frame)) { accepted += 1 }
                let position = frame * 1600
                let at = CMTime(value: CMTimeValue(position), timescale: 48_000)
                recorder.appendAudio(SyntheticSource.makeTone(
                    frequency: 440, position: position, count: 1600, at: at)!,
                    at: at, track: .systemAudio)
                if microphone(frame) {
                    let sample = format.map {
                        Self.interleaved(channels: $0.channels, active: $0.active, rate: $0.rate,
                                         position: position, at: at)
                    } ?? SyntheticSource.makeTone(frequency: 1000, position: position,
                                                  count: 1600, at: at)!
                    recorder.appendAudio(sample, at: at, track: .microphone)
                }
            }
            usleep(3000)
        }
        return accepted
    }

    /// A 1000 Hz tone on some channels of an interface, described the way
    /// devices do: interleaved and without a channel layout.
    private static func interleaved(channels: Int, active: Set<Int>, rate: Int, position: Int,
                                    at time: CMTime) -> CMSampleBuffer {
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * channels), mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
            magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let (count, position) = (1600 * rate / 48_000, position * rate / 48_000)
        var samples = [Float](repeating: 0, count: count * channels)
        for index in 0..<count {
            for channel in active {
                samples[index * channels + channel] =
                    Float(0.4 * sin(2 * .pi * 1000 * Double(position + index) / Double(rate)))
            }
        }
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil,
            dataBuffer: CMBlockBuffer.copying(samples.withUnsafeBytes { Data($0) })!,
            formatDescription: format!, sampleCount: count, presentationTimeStamp: time,
            packetDescriptions: nil, sampleBufferOut: &buffer)
        return buffer!
    }

    private func save(_ recorder: FootageRecorder) -> Task<Clip?, Never> {
        let (stream, continuation) = AsyncStream<Clip?>.makeStream()
        queue.sync { recorder.requestClip { continuation.yield($0); continuation.finish() } }
        return Task {
            for await clip in stream { return clip }
            return nil
        }
    }

    private func finish(_ recorder: FootageRecorder, at frame: Int) -> Clip? {
        queue.sync { recorder.finish(at: time(frame)) }
    }

    private struct Movie {
        var duration = 0.0, frames = 0, firstFrame = -1.0
        /// Per audio track, its first channel.
        var sound: [[Float]] = []
    }

    private func movie(_ clip: Clip?) async throws -> Movie {
        let url = directory.appendingPathComponent("\(UUID().uuidString).mp4")
        try await ClipJoiner.join(try XCTUnwrap(clip, "no clip"), to: url)
        let asset = AVURLAsset(url: url)
        var movie = Movie(duration: try await asset.load(.duration).seconds)
        for track in try await asset.load(.tracks) {
            let reader = try AVAssetReader(asset: asset)
            let video = track.mediaType == .video
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: video
                ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                : [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
                   AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
                   AVLinearPCMIsBigEndianKey: false])
            reader.add(output)
            reader.startReading()
            var samples: [Float] = []
            while let buffer = output.copyNextSampleBuffer() {
                if video {
                    if movie.frames == 0 { movie.firstFrame = buffer.presentationTimeStamp.seconds }
                    movie.frames += 1
                } else if let data = try buffer.dataBuffer?.dataBytes() {
                    let channels = Int(buffer.formatDescription!
                        .audioStreamBasicDescription!.mChannelsPerFrame)
                    data.withUnsafeBytes {
                        let all = $0.bindMemory(to: Float.self)
                        samples += stride(from: 0, to: all.count, by: channels).map { all[$0] }
                    }
                }
            }
            XCTAssertEqual(reader.status, .completed)
            if !video { movie.sound.append(samples) }
        }
        return movie
    }

    private func peak(_ samples: [Float], _ seconds: ClosedRange<Double>) -> Float {
        let range = Int(seconds.lowerBound * 48_000)..<min(Int(seconds.upperBound * 48_000),
                                                           samples.count)
        return range.isEmpty ? -1 : samples[range].map(abs).max()!
    }

    func testEncoderFailureKeepsTheFootage() async throws {
        for ring in [0, 2] {
            let recorder = try makeRecorder(ring: ring)
            feed(recorder, 0..<75)
            queue.sync { recorder.simulateVideoFailure() }
            feed(recorder, 75..<80)
            XCTAssertEqual(failures.count, ring == 0 ? 1 : 2)
            let result = try await movie(finish(recorder, at: 80))
            XCTAssertGreaterThan(result.duration, 2)
            XCTAssertGreaterThan(result.frames, 55)
        }
    }

    func testAudioEncoderFailureAtTheEndKeepsTheFootage() async throws {
        let recorder = try makeRecorder(microphone: true)
        feed(recorder, 0..<60, microphone: { _ in true })
        queue.sync { recorder.simulateAudioFailure(.microphone) }
        let result = try await movie(finish(recorder, at: 60))
        XCTAssertEqual(result.duration, 2, accuracy: 0.01)
        XCTAssertEqual(result.frames, 60)
    }

    /// A frame captured before a pause arrives after the save made in it.
    func testLateFrameAfterASaveInAPause() async throws {
        let recorder = try makeRecorder()
        feed(recorder, 0..<30)
        let paused = CMTime(value: 30 * 3000 + 500, timescale: 90_000)
        let first = save(recorder)
        queue.sync { recorder.cutNow(at: paused) }
        // Late, from before the pause.
        queue.sync {
            let pixels = SyntheticSource.makeFrame(number: 30, width: 320, height: 180, pool: &pool)!
            _ = recorder.appendFrame(pixels, at: time(30))
        }
        let second = save(recorder)
        queue.sync { recorder.cutNow(at: paused) }
        // The first frame after resuming, captured at that very moment.
        queue.sync {
            let pixels = SyntheticSource.makeFrame(number: 31, width: 320, height: 180, pool: &pool)!
            _ = recorder.appendFrame(pixels, at: paused)
        }
        feed(recorder, 31..<60)
        let one = try await movie(await first.value)
        XCTAssertEqual(one.frames, 30)
        if let clip = await second.value { _ = try await movie(clip) }
        let rest = try await movie(finish(recorder, at: 60))
        XCTAssertGreaterThanOrEqual(rest.frames, 28)
        XCTAssertEqual(rest.firstFrame, 0, accuracy: 0.001)
    }

    func testSwallowedKeyframe() async throws {
        let recorder = try makeRecorder()
        feed(recorder, 0..<30)
        let first = save(recorder)
        queue.sync { recorder.simulateSwallowedKeyframe() }
        feed(recorder, 30..<90)
        _ = try await movie(await first.value)
        let rest = try await movie(finish(recorder, at: 90))
        XCTAssertGreaterThan(rest.frames, 50)
        XCTAssertGreaterThan(rest.duration, 1.8)
    }

    func testMicrophoneChannelsAreMixed() async throws {
        // The levels 1.0 produced for the same input (measured).
        for (channels, active, rate, level) in [
            (1, Set([0]), 44_100, 0.4), (2, Set([1]), 48_000, 0.283),
            (2, Set([0, 1]), 44_100, 0.566), (4, Set([2]), 48_000, 0.4),
            (8, Set([7]), 96_000, 0.4), (3, Set([0]), 44_100, 0.4)
        ] {
            let recorder = try makeRecorder(microphone: true)
            feed(recorder, 0..<45, microphone: { _ in true }, format: (channels, active, rate))
            let result = try await movie(finish(recorder, at: 45))
            XCTAssertEqual(result.frames, 45)
            XCTAssertEqual(result.sound.count, 2)
            guard result.sound.count == 2 else { continue }
            XCTAssertEqual(peak(result.sound[1], 0.3...1.2), Float(level), accuracy: 0.03,
                           "\(channels) channels, signal on \(active)")
        }
        XCTAssertEqual(failures.count, 0)
    }

    func testFailingMicrophoneDoesNotEndTheRecording() async throws {
        let recorder = try makeRecorder(microphone: true)
        feed(recorder, 0..<30, microphone: { _ in true })
        queue.sync { recorder.simulateAudioFailure(.microphone) }
        XCTAssertEqual(feed(recorder, 30..<90, microphone: { _ in true }), 60)
        XCTAssertEqual(failures.count, 0)
        let result = try await movie(finish(recorder, at: 90))
        XCTAssertEqual(recorder.incompleteSound, [.microphone])
        XCTAssertEqual(result.frames, 90)
        XCTAssertEqual(peak(result.sound[0], 2...2.8), 0.4, accuracy: 0.03)
    }

    /// In a ring, nothing of the microphone is left after a while.
    func testRingOutlivesAFailedMicrophone() async throws {
        let recorder = try makeRecorder(ring: 2, microphone: true)
        feed(recorder, 0..<30, microphone: { _ in true })
        queue.sync { recorder.simulateAudioFailure(.microphone) }
        feed(recorder, 30..<200, microphone: { _ in true })
        let saved = save(recorder)
        feed(recorder, 200..<230, microphone: { _ in true })
        for clip in [await saved.value, finish(recorder, at: 230)] {
            let url = directory.appendingPathComponent("\(UUID().uuidString).mp4")
            let tracks = try await ClipJoiner.join(try XCTUnwrap(clip), to: url)
            XCTAssertEqual(tracks, [.video, .systemAudio])
            let count = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).count
            XCTAssertEqual(count, 1)
        }
    }

    /// The microphone is silent from 1 s to 4 s; saves and ring cuts happen
    /// meanwhile, at real speed because the grace period is real time.
    func testMicrophoneReturnsAfterASilence() async throws {
        let recorder = try makeRecorder(ring: 10, microphone: true)
        let talks: (Int) -> Bool = { $0 < 30 || $0 >= 120 }
        for start in stride(from: 0, to: 150, by: 10) {
            feed(recorder, start..<start + 10, microphone: talks)
            try await Task.sleep(for: .milliseconds(290))
        }
        let clip = try XCTUnwrap(finish(recorder, at: 150))
        // No hole in the packets, chunk by chunk or as a whole.
        let packets = try clip.chunkURLs.map(ChunkFile.read).flatMap(\.samples)
            .filter { $0.track == .microphone }.map(\.pts).sorted()
        for (a, b) in zip(packets, packets.dropFirst()) {
            XCTAssertLessThan(CMTimeSubtract(b, a).seconds, 0.022, "after \(a.seconds)")
        }
        let result = try await movie(clip)
        XCTAssertEqual(peak(result.sound[1], 0.3...0.9), 0.4, accuracy: 0.03)
        XCTAssertLessThan(peak(result.sound[1], 1.1...3.9), 0.02)
        XCTAssertEqual(peak(result.sound[1], 4.1...4.8), 0.4, accuracy: 0.03)
    }

    func testReleasingTwiceIsHarmless() async throws {
        let recorder = try makeRecorder(ring: 2)
        feed(recorder, 0..<60)
        let first = save(recorder)
        feed(recorder, 60..<63)
        let one = await first.value
        one?.release()
        one?.release()
        let second = save(recorder)
        feed(recorder, 63..<66)
        let saved = await second.value
        let two = try XCTUnwrap(saved)
        // The second clip's chunks must outlive their eviction.
        feed(recorder, 66..<250)
        _ = try await movie(two)
        two.release()
        _ = finish(recorder, at: 250)
        XCTAssertLessThanOrEqual(try FileManager.default.subpathsOfDirectory(
            atPath: directory.path).filter { $0.hasSuffix("footage") }.count, 5)
    }
}
