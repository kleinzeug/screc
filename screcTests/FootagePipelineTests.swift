import AVFoundation
import XCTest

/// Records generated footage with the real encoders, cuts it, joins it, and
/// checks the result the way a viewer would notice: frame numbers for the
/// picture, the phase of a sine tone for the sound.
final class FootagePipelineTests: XCTestCase {
    private static let fps = 30
    private var directory: URL!
    private let queue = DispatchQueue(label: "test.footage")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("screc-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func config(_ format: RecordingConfig.Format = .mp4, ring: Int = 0,
                        keyframe: Int = 1) -> RecordingConfig {
        var config = RecordingConfig()
        config.format = format
        config.ringSeconds = ring
        config.keyframeSeconds = keyframe
        config.videoBitrateKbps = 1000
        return config
    }

    /// Feeds a FootageRecorder like the engine does, a little faster than real
    /// time.
    private final class Feed: @unchecked Sendable {
        let recorder: FootageRecorder
        let queue: DispatchQueue
        let microphone: Bool
        private(set) var failure: Error?
        private var pool: CVPixelBufferPool?
        private(set) var frame = 0
        private var audio = 0

        init(_ config: RecordingConfig, in directory: URL, queue: DispatchQueue,
             microphone: Bool = false) throws {
            self.queue = queue
            self.microphone = microphone
            var tracks = [FootageRecorder.AudioTrack(track: .systemAudio, channels: 2,
                                                     bitrate: 96_000)]
            if microphone { tracks.append(.init(track: .microphone, channels: 1, bitrate: 96_000)) }
            recorder = try FootageRecorder(width: 640, height: 360, config: config, audio: tracks,
                                           directory: directory, queue: queue,
                                           onFailure: { XCTFail("\($0)") })
        }

        var time: CMTime { CMTime(value: CMTimeValue(frame * 90_000 / fps), timescale: 90_000) }

        /// `every` > 1 leaves out frames, like an idle screen does.
        func record(frames: Int, every: Int = 1) {
            for _ in 0..<frames {
                queue.sync {
                    if frame % every == 0, let pixels = SyntheticSource.makeFrame(
                        number: frame, width: 640, height: 360, pool: &pool) {
                        XCTAssertTrue(recorder.appendFrame(pixels, at: time))
                    }
                    frame += 1
                    while audio + 960 <= frame * 48_000 / fps {
                        let at = CMTime(value: CMTimeValue(audio), timescale: 48_000)
                        recorder.appendAudio(SyntheticSource.makeTone(
                            frequency: 440, position: audio, count: 960, at: at)!,
                            at: at, track: .systemAudio)
                        if microphone {
                            recorder.appendAudio(SyntheticSource.makeTone(
                                frequency: 1000, position: audio, count: 960, at: at)!,
                                at: at, track: .microphone)
                        }
                        audio += 960
                    }
                }
                usleep(4000)
            }
        }

        func save() -> Task<Clip?, Never> {
            let (stream, continuation) = AsyncStream<Clip?>.makeStream()
            queue.sync { recorder.requestClip { continuation.yield($0); continuation.finish() } }
            return Task {
                for await clip in stream { return clip }
                return nil
            }
        }

        func finish() -> Clip? { queue.sync { recorder.finish(at: time) } }
    }

    private struct Decoded {
        var frames: [(number: Int, time: Double)] = []
        var duration = 0.0
        var audioTracks: [[[Float]]] = []
    }

    private func movie(_ clip: Clip?, _ name: String) async throws -> URL {
        let url = directory.appendingPathComponent("\(name).mp4")
        try await ClipJoiner.join(try XCTUnwrap(clip), to: url)
        return url
    }

    private func decode(_ url: URL) async throws -> Decoded {
        let asset = AVURLAsset(url: url)
        var result = Decoded(duration: try await asset.load(.duration).seconds)
        for track in try await asset.load(.tracks) {
            let reader = try AVAssetReader(asset: asset)
            let video = track.mediaType == .video
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: video
                ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                : [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
                   AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
                   AVLinearPCMIsBigEndianKey: false])
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            var samples: [Float] = []
            var channels = 1
            while let buffer = output.copyNextSampleBuffer() {
                if video, let pixels = CMSampleBufferGetImageBuffer(buffer) {
                    result.frames.append((SyntheticSource.number(in: pixels), buffer.presentationTimeStamp.seconds))
                } else if let data = try buffer.dataBuffer?.dataBytes() {
                    channels = Int(buffer.formatDescription?
                        .audioStreamBasicDescription?.mChannelsPerFrame ?? 1)
                    data.withUnsafeBytes { samples += Array($0.bindMemory(to: Float.self)) }
                }
            }
            XCTAssertEqual(reader.status, .completed)
            // Not mixed down: that would change the level.
            if !video {
                result.audioTracks.append((0..<channels).map { channel in
                    stride(from: channel, to: samples.count, by: channels).map { samples[$0] }
                })
            }
        }
        return result
    }

    /// Where the tone's phase or level is off, in seconds. `offset` is the
    /// sample of the original tone the clip starts with, so this also proves
    /// the sound is in sync, not merely unbroken.
    private func toneFaults(_ samples: [Float], frequency: Double, offset: Int) -> [Double] {
        let window = 1200
        // The encoder's own fade at the very end is not a fault.
        return stride(from: 0, to: samples.count - window - 4096, by: window).compactMap { start in
            var c = 0.0, s = 0.0
            for index in start..<start + window {
                let angle = 2 * .pi * frequency * Double(index + offset) / 48_000
                c += Double(samples[index]) * cos(angle)
                s += Double(samples[index]) * sin(angle)
            }
            let level = 2 * hypot(c, s) / Double(window)
            return abs(level - 0.4) > 0.04 || abs(atan2(c, s)) > 0.1 ? Double(start) / 48_000 : nil
        }
    }

    private func check(_ clip: Clip?, _ name: String, frames: Range<Int>,
                       file: StaticString = #filePath, line: UInt = #line) async throws {
        let decoded = try await decode(try await movie(clip, name))
        XCTAssertEqual(decoded.frames.map(\.number), Array(frames), name, file: file, line: line)
        XCTAssertEqual(decoded.frames.first?.time, 0, name, file: file, line: line)
        XCTAssertEqual(decoded.duration, Double(frames.count) / Double(Self.fps), accuracy: 0.001,
                       name, file: file, line: line)
        for pair in zip(decoded.frames, decoded.frames.dropFirst()) {
            XCTAssertEqual(pair.1.time - pair.0.time, 1 / Double(Self.fps), accuracy: 0.001)
        }
        for (index, channels) in decoded.audioTracks.enumerated() {
            for samples in channels {
                XCTAssertEqual(Double(samples.count) / 48_000, decoded.duration, accuracy: 0.05,
                               name, file: file, line: line)
                XCTAssertEqual(toneFaults(samples, frequency: index == 0 ? 440 : 1000,
                                          offset: frames.lowerBound * 1600), [],
                               "\(name), audio \(index)", file: file, line: line)
            }
        }
    }

    /// H.264 and HEVC, both with frame reordering on.
    func testPartsAreConsecutiveAndSeamless() async throws {
        for format in [RecordingConfig.Format.mp4, .hevc] {
            let folder = directory.appendingPathComponent(format.rawValue)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let feed = try Feed(config(format), in: folder, queue: queue, microphone: true)
            feed.record(frames: 70)
            let first = feed.save()
            feed.record(frames: 41)
            let second = feed.save()
            feed.record(frames: 50)
            let rest = feed.finish()
            try await check(await first.value, "\(format)-1", frames: 0..<70)
            try await check(await second.value, "\(format)-2", frames: 70..<111)
            try await check(rest, "\(format)-3", frames: 111..<161)
        }
    }

    /// A ring clip starts mid-recording, crosses chunk boundaries, and the
    /// next one overlaps it.
    func testRingClips() async throws {
        for format in [RecordingConfig.Format.mp4, .hevc] {
            let folder = directory.appendingPathComponent("ring-\(format.rawValue)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let feed = try Feed(config(format, ring: 3), in: folder, queue: queue)
            feed.record(frames: 200)
            let first = feed.save()
            feed.record(frames: 10)
            let second = feed.save()
            feed.record(frames: 25)
            let rest = feed.finish()
            // Cuts fall on every full second; a save adds one at its own frame,
            // and the chunks after it count from there.
            try await check(await first.value, "ring-\(format)-1", frames: 90..<200)
            try await check(await second.value, "ring-\(format)-2", frames: 120..<210)
            try await check(rest, "ring-\(format)-3", frames: 120..<235)
        }
    }

    func testSaveBeforeTheRingIsFull() async throws {
        let feed = try Feed(config(ring: 60), in: directory, queue: queue)
        feed.record(frames: 45)
        let clip = feed.save()
        feed.record(frames: 5)
        _ = feed.finish()
        try await check(await clip.value, "early", frames: 0..<45)
    }

    /// Saving during a pause must not wait for the pause to end, and what
    /// follows continues exactly there.
    func testSaveDuringAPause() async throws {
        let feed = try Feed(config(), in: directory, queue: queue)
        feed.record(frames: 40)
        let paused = feed.save()
        queue.sync { feed.recorder.cutNow(at: feed.time) }
        let again = feed.save()
        queue.sync { feed.recorder.cutNow(at: feed.time) }
        let clip = await paused.value
        let nothing = await again.value
        XCTAssertNil(nothing)
        XCTAssertEqual(clip?.duration ?? 0, 40.0 / 30, accuracy: 0.001)
        queue.sync { feed.recorder.markDiscontinuity() }
        feed.record(frames: 40)
        let rest = feed.finish()
        try await check(rest, "after-pause", frames: 40..<80)
        let decoded = try await decode(try await movie(clip, "paused"))
        XCTAssertEqual(decoded.frames.map(\.number), Array(0..<40))
    }

    func testStopRightAfterASaveLeavesNothing() async throws {
        let feed = try Feed(config(), in: directory, queue: queue)
        feed.record(frames: 40)
        let clip = feed.save()
        let rest = feed.finish()
        XCTAssertNil(rest)
        try await check(await clip.value, "last", frames: 0..<40)
    }

    /// An idle screen delivers a frame a second; durations must still add up.
    func testSparseFrames() async throws {
        let feed = try Feed(config(ring: 3, keyframe: 2), in: directory, queue: queue)
        feed.record(frames: 300, every: 30)
        let rest = try XCTUnwrap(feed.finish())
        XCTAssertEqual(rest.end.seconds, 10, accuracy: 0.001)
        let decoded = try await decode(try await movie(rest, "sparse"))
        XCTAssertEqual(decoded.duration, rest.duration, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(decoded.duration, 3)
        XCTAssertEqual(decoded.frames.first?.time, 0)
        XCTAssertEqual(toneFaults(decoded.audioTracks[0][0], frequency: 440,
                                  offset: Int(rest.start.seconds * 48_000)), [])
    }

    /// Colour tags of the capture end up in the movie, and sound that starts
    /// 200 ms late stays where it belongs.
    func testColorTagsAndLateAudio() async throws {
        let queue = self.queue
        let recorder = try FootageRecorder(
            width: 320, height: 180, config: config(),
            audio: [.init(track: .systemAudio, channels: 2, bitrate: 96_000)],
            directory: directory, queue: queue, onFailure: { XCTFail("\($0)") })
        var pool: CVPixelBufferPool?
        for number in 0..<60 {
            let frame = try XCTUnwrap(SyntheticSource.makeFrame(
                number: number, width: 320, height: 180, pool: &pool))
            for (key, value) in [
                (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
                (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
                (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
            ] {
                CVBufferSetAttachment(frame, key, value, .shouldPropagate)
            }
            let time = CMTime(value: CMTimeValue(number), timescale: 30)
            nonisolated(unsafe) let pixels = frame
            XCTAssertTrue(queue.sync { recorder.appendFrame(pixels, at: time) })
            guard number >= 6 else { continue }
            let position = number * 1600
            let at = CMTime(value: CMTimeValue(position), timescale: 48_000)
            nonisolated(unsafe) let tone = try XCTUnwrap(SyntheticSource.makeTone(
                frequency: 440, position: position, count: 1600, at: at))
            queue.sync { recorder.appendAudio(tone, at: at, track: .systemAudio) }
        }
        let clip = queue.sync { recorder.finish(at: CMTime(value: 2, timescale: 1)) }
        let url = try await movie(clip, "tagged")

        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0]
        let format = try await track.load(.formatDescriptions)[0]
        for key in [kCMFormatDescriptionExtension_ColorPrimaries,
                    kCMFormatDescriptionExtension_TransferFunction,
                    kCMFormatDescriptionExtension_YCbCrMatrix] {
            XCTAssertEqual(CMFormatDescriptionGetExtension(format, extensionKey: key) as? String,
                           "ITU_R_709_2")
        }
        let samples = try await decode(url).audioTracks[0][0]
        XCTAssertLessThan(samples[..<9000].map(abs).max() ?? 1, 0.02)
        XCTAssertEqual(toneFaults(Array(samples[12_000...]), frequency: 440, offset: 12_000), [])
    }

    func testRingStaysBoundedOnDisk() async throws {
        let feed = try Feed(config(ring: 2), in: directory, queue: queue)
        for _ in 0..<12 {
            feed.record(frames: 30)
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            XCTAssertLessThanOrEqual(files.count, 4)
        }
        _ = feed.finish()
    }

    // MARK: - Audio input

    private func encodeTone(count: Int, sampleRate: Double = 48_000,
                            time: (Int) -> Double) throws -> [EncodedSample] {
        var packets: [EncodedSample] = []
        let lane = try AudioLane(track: .systemAudio, channels: 1, bitrate: 96_000) {
            packets.append($0)
        }
        let size = Int(sampleRate / 50)
        for index in 0..<count {
            let at = CMTime(seconds: time(index), preferredTimescale: 1_000_000_000)
            try lane.append(SyntheticSource.makeTone(frequency: 440, position: index * size,
                                                     count: size, at: at, sampleRate: sampleRate)!,
                            at: at)
        }
        try lane.finish()
        return packets
    }

    private func audioEnd(_ packets: [EncodedSample]) -> Double { packets.last?.end.seconds ?? 0 }

    /// A device clock 200 ppm fast must not make the sound drift away.
    func testClockDriftIsAbsorbed() throws {
        let packets = try encodeTone(count: 5000) { Double($0) * 0.02 * 1.0002 }
        XCTAssertEqual(audioEnd(packets), 100.02, accuracy: 0.05)
    }

    func testJitterChangesNothing() throws {
        let packets = try encodeTone(count: 500) { Double($0) * 0.02 + ($0 % 2 == 0 ? 0.002 : 0) }
        XCTAssertEqual(audioEnd(packets), 10, accuracy: 0.05)
    }

    func testGapsBecomeSilence() throws {
        let packets = try encodeTone(count: 100) { Double($0) * 0.02 + ($0 >= 50 ? 1.5 : 0) }
        XCTAssertEqual(audioEnd(packets), 3.5, accuracy: 0.05)
    }

    func testOtherSampleRatesAreConverted() throws {
        let packets = try encodeTone(count: 200, sampleRate: 44_100) { Double($0) * 0.02 }
        XCTAssertEqual(audioEnd(packets), 4, accuracy: 0.05)
    }

    // MARK: - Leftovers

    /// A crash loses the frames behind the tear and nothing else. With B-frames that can
    /// leave a gap: frames are stored in decode order, so of 53, 51, 50, 52 the last ones
    /// are missing although 53 is there. The one before is shown for longer then.
    func testATruncatedChunkIsReadableUpToTheTear() async throws {
        let feed = try Feed(config(), in: directory, queue: queue)
        feed.record(frames: 60)
        // As a crash would leave it. The encoder still delivers, on this queue.
        let source = ChunkFile.url(in: directory, id: 0)
        let written = try queue.sync { try Data(contentsOf: source) }
        let snapshot = directory.appendingPathComponent("snapshot.footage")
        try written.write(to: snapshot)
        let whole = try ChunkFile.read(snapshot)
        XCTAssertNil(whole.end)
        func number(_ frame: EncodedSample) -> Int { Int((frame.pts.seconds * 30).rounded()) }
        let frames = whole.samples.filter { $0.track == .video }
        XCTAssertGreaterThan(frames.count, 50)

        // In the middle of each of the last frames, so in every place a group of
        // B-frames can be torn.
        for index in frames.indices.suffix(9) {
            let data = frames[index].data
            let torn = directory.appendingPathComponent("torn.footage")
            try written.prefix(data.startIndex + data.count / 2).write(to: torn)
            let contents = try ChunkFile.read(torn)
            let kept = contents.samples.filter { $0.track == .video }
            XCTAssertEqual(kept.map(number), frames[..<index].map(number))
            let url = directory.appendingPathComponent("torn.mp4")
            try await ClipJoiner.join(chunks: [contents], start: contents.start,
                                      end: contents.effectiveEnd, to: url)
            let decoded = try await decode(url).frames
            XCTAssertEqual(decoded.map(\.number), kept.map(number).sorted())
            for frame in decoded {
                XCTAssertEqual(frame.time, Double(frame.number) / 30, accuracy: 0.001)
            }
        }
        _ = feed.finish()
    }

    func testGarbageIsRejected() throws {
        let url = directory.appendingPathComponent("garbage.footage")
        try Data(repeating: 7, count: 500).write(to: url)
        // Told apart from a chunk nothing was written to, which may go.
        XCTAssertThrowsError(try ChunkFile.read(url)) {
            guard case ChunkFile.Failure.unreadable = $0 else { return XCTFail("\($0)") }
        }
        try Data().write(to: url)
        XCTAssertThrowsError(try ChunkFile.read(url)) {
            guard case ChunkFile.Failure.empty = $0 else { return XCTFail("\($0)") }
        }
    }

    /// Killed right after a cut, with the first frame still in the encoder.
    func testAChunkWithoutAPictureCountsAsEmpty() throws {
        let feed = try Feed(config(), in: directory, queue: queue)
        feed.record(frames: 30)
        let whole = try ChunkFile.read(ChunkFile.url(in: directory, id: 0))
        _ = feed.finish()
        let url = directory.appendingPathComponent("sound.footage")
        let writer = try ChunkFile.Writer(url: url, start: whole.start)
        _ = try writer.write(format: try XCTUnwrap(whole.formats[.systemAudio]), for: .systemAudio)
        for packet in whole.samples.filter({ $0.track == .systemAudio }).prefix(8) {
            _ = try writer.write(packet)
        }
        XCTAssertThrowsError(try ChunkFile.read(url)) {
            guard case ChunkFile.Failure.empty = $0 else { return XCTFail("\($0)") }
        }
        // Damaged is something else: what is lost may have been a picture.
        try Data(contentsOf: url).dropLast(5).write(to: url)
        XCTAssertThrowsError(try ChunkFile.read(url)) {
            guard case ChunkFile.Failure.unreadable = $0 else { return XCTFail("\($0)") }
        }
    }

    func testASessionInUseIsNotAbandoned() throws {
        let manifest = FootageSession.Manifest(started: Date(), micGain: 1,
                                               audioBitrateKbps: 96, audioChannels: 2)
        let session = try FootageSession(storage: directory, manifest: manifest)
        XCTAssertEqual(FootageSession.directories(in: directory).count, 1)
        XCTAssertNil(FootageSession(abandoned: session.directory))
        session.abandon()
        XCTAssertNotNil(FootageSession(abandoned: session.directory))
        session.remove()
        XCTAssertTrue(FootageSession.directories(in: directory).isEmpty)
    }
}
