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
        private let firstFrame: Int

        /// `number`: of the first frame. What is recorded goes on with `earlier`.
        init(_ config: RecordingConfig, in directory: URL, queue: DispatchQueue,
             microphone: Bool = false, continuing earlier: ParkedFootage.Taken? = nil,
             number: Int = 0) throws {
            frame = number
            firstFrame = number
            self.queue = queue
            self.microphone = microphone
            var tracks = [FootageRecorder.AudioTrack(track: .systemAudio, channels: 2,
                                                     bitrate: 96_000)]
            if microphone { tracks.append(.init(track: .microphone, channels: 1, bitrate: 96_000)) }
            recorder = try FootageRecorder(width: 640, height: 360, config: config, audio: tracks,
                                           directory: directory, queue: queue,
                                           continuing: earlier?.footage,
                                           onEarlierSpent: { earlier?.spend() },
                                           onFailure: { XCTFail("\($0)") })
        }

        var time: CMTime {
            CMTimeAdd(recorder.start, CMTime(
                value: CMTimeValue((frame - firstFrame) * 90_000 / fps), timescale: 90_000))
        }

        /// `every` > 1 leaves out frames, like an idle screen does.
        func record(frames: Int, every: Int = 1) {
            for _ in 0..<frames {
                queue.sync {
                    if frame % every == 0, let pixels = SyntheticSource.makeFrame(
                        number: frame, width: 640, height: 360, pool: &pool) {
                        XCTAssertTrue(recorder.appendFrame(pixels, at: time))
                    }
                    frame += 1
                    while audio + 960 <= (frame - firstFrame) * 48_000 / fps {
                        // The tone goes on where the earlier one ended.
                        let position = audio + Int((recorder.start.seconds * 48_000).rounded())
                        let at = CMTime(value: CMTimeValue(position), timescale: 48_000)
                        recorder.appendAudio(SyntheticSource.makeTone(
                            frequency: 440, position: position, count: 960, at: at)!,
                            at: at, track: .systemAudio)
                        if microphone {
                            recorder.appendAudio(SyntheticSource.makeTone(
                                frequency: 1000, position: position, count: 960, at: at)!,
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

// MARK: - Going on with an earlier ring recording

extension FootagePipelineTests {
    private struct Ended {
        var file: URL
        var folder: URL
        var clip: Clip
        var kind: RingKind
    }

    private func kind(_ config: RecordingConfig, mode: String = "region",
                      microphone: Bool = false, width: Int = 640) -> RingKind {
        RingKind(config: config, mode: mode, width: width, height: 360,
                 sound: microphone ? [1, 2] : [1])
    }

    private func newSession() throws -> FootageSession {
        try FootageSession(storage: directory, manifest: .init(
            started: Date(), micGain: 1, audioBitrateKbps: 96, audioChannels: 2))
    }

    /// Records like the app does, up to the parked footage. `frames` says how
    /// many, and the first one's number.
    @discardableResult
    private func record(_ config: RecordingConfig, _ frames: Range<Int>, every: Int = 1,
                        microphone: Bool = false, mode: String = "region") async throws -> Ended {
        let session = try newSession()
        let kind = kind(config, mode: mode, microphone: microphone)
        let earlier = ParkedFootage.take(kind, in: directory)
        let feed = try Feed(config, in: session.directory, queue: queue, microphone: microphone,
                            continuing: earlier, number: frames.lowerBound)
        XCTAssertEqual(feed.recorder.isContinuing, earlier != nil)
        feed.record(frames: frames.count, every: every)
        let clip = try XCTUnwrap(feed.finish())
        XCTAssertEqual(feed.recorder.isContinuing, earlier != nil, "the formats differ")
        let movie = try await ClipFinisher.movie(from: clip, number: 1, in: session,
                                                 keepsFootage: true)
        var file = directory.appendingPathComponent("\(UUID().uuidString).mp4")
        if let earlier {
            file = try XCTUnwrap(ParkedFootage.replace(earlier.manifest.file, with: movie.url))
            earlier.spend()
        } else {
            try FileManager.default.moveItem(at: movie.url, to: file)
        }
        try ParkedFootage.park(clip, of: session, kind: kind, file: file, source: "Region")
        session.abandon()
        earlier?.finish()
        return Ended(file: file, folder: session.directory, clip: clip, kind: kind)
    }

    /// The seam is where the two encoders meet; one packet there may be a mix
    /// of both.
    private func checkContinued(_ url: URL, frames: Range<Int>, seams: [(frame: Int, time: Double)],
                                start: Double, line: UInt = #line) async throws {
        let decoded = try await decode(url)
        XCTAssertEqual(decoded.frames.map(\.number), Array(frames), line: line)
        XCTAssertEqual(decoded.frames.first?.time, 0, line: line)
        for (number, time) in decoded.frames {
            let (first, base) = seams.last { $0.frame <= number } ?? (0, 0)
            XCTAssertEqual(time, base + Double(number - first) / 30 - start, accuracy: 0.001,
                           "frame \(number)", line: line)
        }
        let (first, base) = seams.last ?? (0, 0)
        XCTAssertEqual(decoded.duration, base + Double(frames.upperBound - first) / 30 - start,
                       accuracy: 0.001, line: line)
        XCTAssertFalse(decoded.audioTracks.isEmpty, line: line)
        for (index, channels) in decoded.audioTracks.enumerated() {
            for samples in channels {
                XCTAssertEqual(Double(samples.count) / 48_000, decoded.duration, accuracy: 0.05,
                               line: line)
                let faults = toneFaults(samples, frequency: index == 0 ? 440 : 1000,
                                        offset: Int((start * 48_000).rounded()))
                    .filter { fault in !seams.contains { abs($0.time - start - fault) < 0.06 } }
                XCTAssertEqual(faults, [], "sound \(index)", line: line)
            }
        }
    }

    private func end(_ ended: Ended) throws -> Double {
        let parked = try XCTUnwrap(ParkedFootage(ended.folder))
        return Double(try XCTUnwrap(parked.manifest.chunks.last).end) / 90_000
    }

    func testARingGoesOnWithTheOneBefore() async throws {
        for (format, bFrames) in [(RecordingConfig.Format.mp4, true), (.hevc, true), (.mp4, false)] {
            var config = config(format, ring: 60)
            config.allowBFrames = bFrames
            let first = try await record(config, 0..<70, microphone: true)
            let seam = try end(first)
            XCTAssertEqual(seam, 70.0 / 30, accuracy: 0.0215)
            XCTAssertGreaterThanOrEqual(seam, 70.0 / 30)
            let second = try await record(config, 70..<120, microphone: true)
            XCTAssertEqual(second.file, first.file)
            try await checkContinued(second.file, frames: 0..<120, seams: [(70, seam)], start: 0)
            // And once more.
            let next = try end(second)
            let third = try await record(config, 120..<171, microphone: true)
            try await checkContinued(third.file, frames: 0..<171,
                                     seams: [(70, seam), (120, next)], start: 0)
            XCTAssertEqual(FootageSession.directories(in: directory).map(\.lastPathComponent),
                           [third.folder.lastPathComponent])
            ParkedFootage.all(in: [directory]).forEach { $0.drop() }
        }
    }

    /// An idle screen delivers few frames, and the new encoder starts between
    /// decode times that are far apart.
    func testSparseFramesBeforeTheSeam() async throws {
        let config = config(ring: 60)
        let seam = try end(try await record(config, 0..<90, every: 15))
        let second = try await record(config, 90..<150, every: 15)
        let decoded = try await decode(second.file)
        XCTAssertEqual(decoded.frames.map(\.number), Array(stride(from: 0, to: 150, by: 15)))
        XCTAssertEqual(decoded.frames[6].time, seam, accuracy: 0.001)
    }

    func testTheRingLengthCountsBothTogether() async throws {
        let config = config(ring: 4)
        let first = try await record(config, 0..<100)
        let seam = try end(first)
        let second = try await record(config, 100..<200)
        let start = second.clip.start.seconds
        XCTAssertGreaterThanOrEqual(second.clip.duration, 4)
        XCTAssertLessThan(second.clip.duration, 5.1)
        XCTAssertEqual(second.clip.earlierCount, 2)
        XCTAssertEqual(start, 2, accuracy: 0.001)
        try await checkContinued(second.file, frames: 60..<200, seams: [(100, seam)], start: start)
        // The new one alone fills the ring.
        let third = try await record(config, 200..<350)
        XCTAssertEqual(third.clip.earlierCount, 0)
        XCTAssertEqual(third.file, first.file)
        let decoded = try await decode(third.file)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(decoded.frames.first).number, 200)
        XCTAssertGreaterThanOrEqual(decoded.duration, 4)
    }

    func testASaveIncludesTheEarlierFootage() async throws {
        let config = config(ring: 60)
        let first = try await record(config, 0..<70)
        let session = try newSession()
        let earlier = try XCTUnwrap(ParkedFootage.take(first.kind, in: directory))
        let feed = try Feed(config, in: session.directory, queue: queue, continuing: earlier,
                            number: 70)
        XCTAssertEqual(feed.recorder.buffered(at: feed.recorder.start), try end(first),
                       accuracy: 0.001)
        // Before there is a new frame there is nothing new to save.
        let nothing = feed.save()
        queue.sync { feed.recorder.cutNow(at: feed.recorder.start) }
        let none = await nothing.value
        XCTAssertNil(none)
        feed.record(frames: 20)
        let save = feed.save()
        feed.record(frames: 20)
        let saved = await save.value
        try await checkContinued(try await movie(saved, "saved"), frames: 0..<90,
                                 seams: [(70, try end(first))], start: 0)
        _ = feed.finish()
        earlier.finish()
        session.remove()
        // A start that came to nothing: all is as it was.
        XCTAssertNotNil(ParkedFootage.take(first.kind, in: directory))
    }

    func testAShortRecordingLeavesTheEarlierOneAsItWas() async throws {
        let config = config(ring: 3)
        let first = try await record(config, 0..<110)
        let before = try Data(contentsOf: first.file)
        for frames in [80, 100] {
            let session = try newSession()
            let earlier = try XCTUnwrap(ParkedFootage.take(first.kind, in: directory))
            // In use: neither another recording nor a clean-up gets it.
            XCTAssertNil(ParkedFootage.take(first.kind, in: directory))
            ParkedFootage.tidy(in: [directory])
            let feed = try Feed(config, in: session.directory, queue: queue, continuing: earlier)
            feed.record(frames: frames)
            _ = feed.finish()
            session.remove()
            // From three seconds on it is used up, as nothing is discarded then.
            XCTAssertEqual(earlier.isSpent, frames >= 90)
            earlier.finish()
            XCTAssertEqual(FileManager.default.fileExists(atPath: first.folder.path), frames < 90)
        }
        XCTAssertEqual(try Data(contentsOf: first.file), before)
    }

    func testForgettingTheEarlierRecording() async throws {
        let config = config(ring: 60)
        let first = try await record(config, 0..<70)
        let session = try newSession()
        let earlier = try XCTUnwrap(ParkedFootage.take(first.kind, in: directory))
        let feed = try Feed(config, in: session.directory, queue: queue, continuing: earlier,
                            number: 70)
        feed.record(frames: 40)
        queue.sync { feed.recorder.forgetEarlier() }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: first.folder.path)
            .contains { $0.hasSuffix("footage") })
        feed.record(frames: 40)
        let clip = try XCTUnwrap(feed.finish())
        XCTAssertEqual(clip.earlierCount, 0)
        let decoded = try await decode(try await movie(clip, "new"))
        XCTAssertEqual(decoded.frames.map(\.number), Array(70..<150))
        earlier.finish()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.folder.path))
    }

    func testTheNewPartAlone() async throws {
        let config = config(ring: 60)
        try await record(config, 0..<70)
        let session = try newSession()
        let earlier = try XCTUnwrap(ParkedFootage.take(kind(config), in: directory))
        let feed = try Feed(config, in: session.directory, queue: queue, continuing: earlier,
                            number: 70)
        feed.record(frames: 60)
        let clip = try XCTUnwrap(feed.finish())
        let decoded = try await decode(try await movie(clip.newPart, "part"))
        XCTAssertEqual(decoded.frames.map(\.number), Array(70..<130))
        XCTAssertEqual(decoded.frames.first?.time, 0)
        XCTAssertEqual(decoded.duration, 2, accuracy: 0.001)
        // Where it begins, a packet or two of silence may still sound along.
        XCTAssertEqual(toneFaults(decoded.audioTracks[0][0], frequency: 440,
                                  offset: Int((feed.recorder.start.seconds * 48_000).rounded()))
            .filter { $0 > 0.06 }, [])
    }

    /// Every difference in what is recorded, and every sign of damage.
    func testOtherKindsAndDamagedFootageStartAfresh() async throws {
        let config = config(ring: 60)
        let ended = try await record(config, 0..<70)
        var others = [kind(config, mode: "display"), kind(config, microphone: true),
                      kind(config, width: 642)]
        var byAgent = kind(config)
        byAgent.byAgent = true
        others.append(byAgent)
        for change in [{ $0.ringSeconds = 30 }, { $0.videoBitrateKbps = 900 },
                       { $0.audioChannels = 1 }] as [(inout RecordingConfig) -> Void] {
            var other = config
            change(&other)
            others.append(kind(other))
        }
        for other in others { XCTAssertNil(ParkedFootage.take(other, in: directory)) }
        XCTAssertNotNil(ParkedFootage(ended.folder))

        let chunk = ChunkFile.url(in: ended.folder, id: 1)
        let file = ended.file
        let elsewhere = directory.appendingPathComponent("elsewhere.mp4")
        let files = FileManager.default
        for (index, damage) in ([
            { try files.removeItem(at: chunk) },
            { try Data([1, 2, 3]).write(to: chunk) },
            { try files.removeItem(at: file) },
            { try files.moveItem(at: file, to: elsewhere) },
            { try Data("mine".utf8).write(to: file) },
            { try Data("mine".utf8).write(to: file, options: .atomic) },
        ] as [() throws -> Void]).enumerated() {
            let copy = directory.appendingPathComponent("copy")
            let movie = directory.appendingPathComponent("movie")
            try files.copyItem(at: ended.folder, to: copy)
            try files.copyItem(at: file, to: movie)
            try damage()
            XCTAssertNil(ParkedFootage.take(ended.kind, in: directory), "\(index)")
            XCTAssertFalse(files.fileExists(atPath: ended.folder.path), "\(index)")
            // As it was before; a copy keeps the dates.
            try files.createDirectory(at: ended.folder.deletingLastPathComponent(),
                                      withIntermediateDirectories: true)
            try? files.removeItem(at: file)
            try files.moveItem(at: movie, to: file)
            try files.moveItem(at: copy, to: ended.folder)
        }
        let earlier = ParkedFootage.take(ended.kind, in: directory)
        XCTAssertNotNil(earlier)
    }

    func testAnotherPictureFormatStartsAfresh() async throws {
        let session = try newSession()
        let ended = try await record(config(ring: 60), 0..<70)
        let earlier = try XCTUnwrap(ParkedFootage.take(ended.kind, in: directory))
        var other = config(ring: 60)
        other.h264Profile = "main"
        let feed = try Feed(other, in: session.directory, queue: queue, continuing: earlier)
        XCTAssertTrue(feed.recorder.isContinuing)
        feed.record(frames: 45)
        XCTAssertFalse(feed.recorder.isContinuing)
        let clip = try XCTUnwrap(feed.finish())
        XCTAssertEqual(clip.earlierCount, 0)
        let decoded = try await decode(try await movie(clip, "main"))
        XCTAssertEqual(decoded.frames.map(\.number), Array(0..<45))
    }

    func testOnlyThreeKindsStayAndGoWithTheirFiles() async throws {
        var ended: [Ended] = []
        for ring in [30, 31, 32, 33] { ended.append(try await record(config(ring: ring), 0..<35)) }
        ParkedFootage.tidy(in: [directory])
        let exists = { (folder: URL) in FileManager.default.fileExists(atPath: folder.path) }
        XCTAssertEqual(ended.map { exists($0.folder) }, [false, true, true, true])
        try FileManager.default.removeItem(at: ended[2].file)
        ParkedFootage.tidy(in: [directory])
        XCTAssertEqual(ended.map { exists($0.folder) }, [false, true, false, true])
        // Space for a new recording comes from the oldest.
        var free: Int64 = 10
        XCTAssertTrue(ParkedFootage.makeRoom(for: 20, in: directory) {
            defer { free += 10 }
            return free
        })
        XCTAssertEqual(ended.map { exists($0.folder) }, [false, false, false, true])
        XCTAssertFalse(ParkedFootage.makeRoom(for: 20, in: directory) { 100 })
    }

    func testReplacingTheFile() async throws {
        let files = FileManager.default
        func file(_ name: String, _ text: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }
        let old = try file("a.mp4", "old")
        let saved = try XCTUnwrap(ParkedFootage.SavedFile(old))
        XCTAssertEqual(try ParkedFootage.replace(saved, with: file("new.mp4", "new")), old)
        XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "new")
        XCTAssertNotEqual(ParkedFootage.SavedFile(old)?.created, saved.created)
        // Not the file it was any more.
        let next = try file("next.mp4", "next")
        XCTAssertNil(try ParkedFootage.replace(saved, with: next))
        XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "new")
        XCTAssertTrue(files.fileExists(atPath: next.path))
        // A movie in place of a GIF.
        let gif = try file("b.gif", "gif")
        let url = try ParkedFootage.replace(try XCTUnwrap(ParkedFootage.SavedFile(gif)), with: next)
        XCTAssertEqual(url?.lastPathComponent, "b.mp4")
        XCTAssertFalse(files.fileExists(atPath: gif.path))
        // Unless something else has that name.
        let other = try file("a.gif", "gif")
        XCTAssertNil(try ParkedFootage.replace(try XCTUnwrap(ParkedFootage.SavedFile(other)),
                                               with: try file("c.mp4", "c")))
        // The new one is missing: the old one stays.
        let now = try XCTUnwrap(ParkedFootage.SavedFile(old))
        XCTAssertThrowsError(try ParkedFootage.replace(
            now, with: directory.appendingPathComponent("none.mp4")))
        XCTAssertTrue(now.isUnchanged)
    }

    /// What `FootageRecovery` made, by the numbers of the frames.
    private func recover() async throws -> [[Int]] {
        let movies = await Self.recover(in: directory)
        var numbers: [[Int]] = []
        for movie in movies {
            numbers.append(try await decode(movie).frames.map(\.number))
            try FileManager.default.removeItem(at: movie)
        }
        return numbers
    }

    @MainActor
    private static func recover(in directory: URL) async -> [URL] {
        var movies: [URL] = []
        await FootageRecovery.run(FootageSession.directories(in: directory)) { movie, _ in
            let url = directory.appendingPathComponent("recovered-\(movies.count).mp4")
            try FileManager.default.moveItem(at: movie.url, to: url)
            movies.append(url)
        }
        return movies
    }

    func testACrashWhileGoingOn() async throws {
        let config = config(ring: 60)
        let ended = try await record(config, 0..<70)
        let before = try XCTUnwrap(ParkedFootage.SavedFile(ended.file))
        // Parked footage is nothing to recover.
        var recovered = try await recover()
        XCTAssertEqual(recovered, [])
        XCTAssertNotNil(ParkedFootage(ended.folder))

        let session = try newSession()
        let earlier = try XCTUnwrap(ParkedFootage.take(ended.kind, in: directory))
        let feed = try Feed(config, in: session.directory, queue: queue, continuing: earlier,
                            number: 70)
        feed.record(frames: 100)
        queue.sync { feed.recorder.requestClip { _ in }; feed.recorder.cutNow(at: feed.time) }
        session.abandon()
        earlier.finishAsInACrash()
        recovered = try await recover()
        // The new part; the old one is in its file, which nobody touched.
        XCTAssertEqual(recovered, [Array(70..<170)])
        XCTAssertTrue(before.isUnchanged)
        let old = try await decode(ended.file)
        XCTAssertEqual(old.frames.map(\.number), Array(0..<70))
        ParkedFootage.tidy(in: [directory])
        XCTAssertEqual(FootageSession.directories(in: directory), [])
    }

    /// A finished movie that has not found its place, next to its footage.
    func testACrashBeforeTheMovieWasInPlace() async throws {
        let config = config(ring: 60)
        let ended = try await record(config, 0..<70)
        let session = try newSession()
        let earlier = try XCTUnwrap(ParkedFootage.take(ended.kind, in: directory))
        let feed = try Feed(config, in: session.directory, queue: queue, continuing: earlier,
                            number: 70)
        feed.record(frames: 60)
        let clip = try XCTUnwrap(feed.finish())
        _ = try await ClipFinisher.movie(from: clip, number: 1, in: session, keepsFootage: true)
        XCTAssertTrue(session.hasFootage)
        session.abandon()
        earlier.finishAsInACrash()
        let recovered = try await recover()
        XCTAssertEqual(recovered, [Array(0..<130)])
    }
}
