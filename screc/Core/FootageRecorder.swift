import AVFoundation

/// A finished stretch of a recording, waiting to be written as a movie. Its
/// chunks stay on disk until `release`.
final class Clip: @unchecked Sendable {
    let chunkURLs: [URL]
    let start: CMTime
    let end: CMTime
    private let onRelease: @Sendable () -> Void

    init(chunkURLs: [URL], start: CMTime, end: CMTime,
         onRelease: @escaping @Sendable () -> Void = {}) {
        self.chunkURLs = chunkURLs
        self.start = start
        self.end = end
        self.onRelease = onRelease
    }

    var duration: TimeInterval { CMTimeSubtract(end, start).seconds }

    /// The movie exists; the footage may go. Call once.
    func release() { onRelease() }
}

/// Encodes a recording into chunks and cuts clips out of it while it runs.
/// Works entirely on the recording's timeline — clocks, pauses and
/// ScreenCaptureKit are the engine's business.
///
/// Confined to `queue`.
final class FootageRecorder: EncodedSampleSink, @unchecked Sendable {
    struct AudioTrack {
        var track: FootageTrack
        var channels: Int
        var bitrate: Int
    }

    /// Audio trails the picture by the encoder's delay plus the capture
    /// latency. A chunk stays open for its own late audio this long at most —
    /// a device that went silent must not hold up a save.
    private static let audioGrace: TimeInterval = 1
    /// Packets repeated ahead of a chunk's start: AAC decodes a packet
    /// correctly only after its predecessor.
    private static let audioLeadIn = CMTime(value: 3 * 1024, timescale: 48_000)

    typealias ClipHandler = @Sendable (Clip?) -> Void

    private let queue: DispatchQueue
    private let directory: URL
    private let keyframeInterval: CMTime
    private let onFailure: @Sendable (Error) -> Void

    private var video: VideoLane!
    private var audio: [FootageTrack: AudioLane] = [:]
    private var ledger: ChunkLedger
    private var formats: [FootageTrack: CMFormatDescription] = [:]
    /// Recent packets, replayed into a new chunk so that it has its lead-in.
    private var recentAudio: [EncodedSample] = []

    private struct OpenFile {
        let id: Int
        let writer: ChunkFile.Writer
        let start: CMTime
        var end: CMTime?
        /// The saves this chunk completes.
        var saves: [(clip: Clip?, handler: ClipHandler)] = []
    }
    /// Closed chunks still collecting late audio, oldest first, then the one
    /// being recorded.
    private var files: [OpenFile] = []
    private var requests: [ClipHandler] = []
    private var failed = false
    private(set) var lastFrameTime: CMTime?

    var pixelBufferPool: CVPixelBufferPool? { video.pixelBufferPool }
    /// Footage on disk right now.
    var bytes: Int64 { ledger.bytes }
    /// A save is waiting for the frame that starts the next chunk.
    var isWaitingForCut: Bool { !requests.isEmpty }
    /// What the ring holds, up to `time`.
    func buffered(at time: CMTime) -> TimeInterval {
        guard let first = ledger.chunks.first(where: { $0.wanted }) else { return 0 }
        return max(CMTimeSubtract(time, first.start).seconds, 0)
    }

    init(width: Int, height: Int, config: RecordingConfig, audio tracks: [AudioTrack],
         directory: URL, queue: DispatchQueue,
         onFailure: @escaping @Sendable (Error) -> Void) throws {
        self.queue = queue
        self.directory = directory
        self.onFailure = onFailure
        ledger = ChunkLedger(ringSeconds: config.ringSeconds)
        keyframeInterval = CMTime(value: CMTimeValue(max(config.keyframeSeconds, 1)), timescale: 1)
        video = try VideoLane(
            width: width, height: height, config: config, queue: queue,
            onFormat: { [unowned self] in trackReady(.video, format: $0) },
            onFrame: { [unowned self] in append($0) })
        for spec in tracks {
            let lane = try AudioLane(track: spec.track, channels: spec.channels,
                                     bitrate: spec.bitrate) { [unowned self] in append($0) }
            audio[spec.track] = lane
            formats[spec.track] = lane.format
        }
    }

    // MARK: - Input

    /// False if the frame was dropped. Times must increase.
    func appendFrame(_ pixels: CVPixelBuffer, at time: CMTime) -> Bool {
        guard !failed else { return false }
        do {
            var time = time
            if let open = ledger.openChunk, time > open.start,
               !requests.isEmpty || isRingCutDue(at: time, since: open.start) {
                try cut(at: time)
            }
            var opensChunk = false
            if ledger.openChunk == nil {
                try openChunk(at: time)
                // Exactly where the previous chunk ended, so nothing is lost
                // between them when the cut was made during a pause.
                time = ledger.openChunk!.start
                opensChunk = true
            }
            guard lastFrameTime.map({ time > $0 }) ?? true else { return false }
            guard try video.encode(pixels, at: time, keyframe: opensChunk) else { return false }
            lastFrameTime = time
            if let error = video.error { throw error }
            return true
        } catch {
            fail(error)
            return false
        }
    }

    func appendAudio(_ sample: CMSampleBuffer, at time: CMTime, track: FootageTrack) {
        guard !failed, let lane = audio[track] else { return }
        do {
            try lane.append(sample, at: time)
            settle()
        } catch {
            fail(error)
        }
    }

    /// The timeline continues after a pause.
    func markDiscontinuity() { audio.values.forEach { $0.markDiscontinuity() } }

    // MARK: - Clips

    /// Asks for a clip ending with the next frame. Handlers run on the queue,
    /// in the order of the requests; nil means there was nothing to save.
    func requestClip(_ handler: @escaping ClipHandler) { requests.append(handler) }

    /// Serves waiting requests without a next frame, because none will come:
    /// the recording is paused at `time`.
    func cutNow(at time: CMTime) {
        guard !failed, !requests.isEmpty else { return }
        do {
            if ledger.openChunk != nil {
                try cut(at: time)
            } else {
                // Still paused at the previous cut. Behind the save made
                // there, if that is still waiting for its audio.
                let handler = requests.removeFirst()
                let clip = makeClip()
                if files.isEmpty {
                    handler(clip)
                } else {
                    files[files.count - 1].saves.append((clip, handler))
                }
            }
        } catch {
            fail(error)
        }
    }

    /// Ends the recording at `time` and returns what the last save has not
    /// covered: the rest of a normal recording, or the last stretch of a ring.
    func finish(at time: CMTime) -> Clip? {
        do {
            if !failed {
                for lane in audio.values { try lane.finish() }
            }
            if let open = ledger.openChunk {
                var end = time
                if let last = lastFrameTime, last >= open.start, end <= last {
                    end = CMTimeAdd(last, CMTime(value: 1, timescale: 30))
                }
                try cut(at: end)
            }
        } catch {
            fail(error)
        }
        settle(force: true)
        let handlers = requests
        requests = []
        handlers.forEach { $0(nil) }
        return makeClip()
    }

    // MARK: - Chunks

    private func isRingCutDue(at time: CMTime, since start: CMTime) -> Bool {
        ledger.ringLength != nil && CMTimeSubtract(time, start) >= keyframeInterval
    }

    private func openChunk(at time: CMTime) throws {
        let chunk = ledger.open(at: time)
        let writer: ChunkFile.Writer
        do {
            writer = try ChunkFile.Writer(url: ChunkFile.url(in: directory, id: chunk.id),
                                          start: chunk.start)
        } catch {
            ledger.discardOpenChunk()
            throw error
        }
        files.append(OpenFile(id: chunk.id, writer: writer, start: chunk.start))
        for (track, format) in formats {
            ledger.addBytes(Int64(try writer.write(format: format, for: track)), to: chunk.id)
        }
        let leadIn = CMTimeSubtract(chunk.start, Self.audioLeadIn)
        for packet in recentAudio where packet.end > leadIn {
            ledger.addBytes(Int64(try writer.write(packet)), to: chunk.id)
        }
    }

    private func cut(at time: CMTime) throws {
        // Everything before the cut belongs to the closing chunk, including
        // frames the encoder was still holding for reordering.
        video.flush()
        if let error = video.error { throw error }
        guard !files.isEmpty else { return }
        files[files.count - 1].end = time
        let expired = ledger.close(at: time)
        // One request per cut: a second save made before the first got its
        // frame is served by the frame after it.
        if !requests.isEmpty {
            files[files.count - 1].saves = [(makeClip(), requests.removeFirst())]
        }
        delete(expired)
        let id = files[files.count - 1].id
        queue.asyncAfter(deadline: .now() + Self.audioGrace) { [weak self] in
            self?.settle(upTo: id)
        }
        settle()
    }

    private func makeClip() -> Clip? {
        let chunks = ledger.takeClip()
        guard let first = chunks.first, let end = chunks.last?.end else { return nil }
        let ids = chunks.map(\.id)
        return Clip(chunkURLs: ids.map { ChunkFile.url(in: directory, id: $0) },
                    start: first.start, end: end) { [self] in
            queue.async { self.delete(self.ledger.release(ids)) }
        }
    }

    /// Finalizes closed chunks whose audio is complete (or overdue).
    private func settle(upTo overdue: Int = -1, force: Bool = false) {
        while let file = files.first, let end = file.end {
            let complete = audio.values.allSatisfy { $0.encodedEnd >= end }
            guard complete || force || file.id <= overdue else { return }
            files.removeFirst()
            do {
                try file.writer.close(end: end)
            } catch {
                Log.engine.error("closing chunk: \(error.localizedDescription)")
            }
            file.saves.forEach { $0.handler($0.clip) }
        }
    }

    private func delete(_ ids: [Int]) {
        for id in ids {
            try? FileManager.default.removeItem(at: ChunkFile.url(in: directory, id: id))
        }
    }

    /// Reported once. What is on disk stays usable; nothing more is added.
    private func fail(_ error: Error) {
        guard !failed else { return }
        failed = true
        Log.engine.error("footage: \(error.localizedDescription)")
        onFailure(error)
    }

    // MARK: - EncodedSampleSink

    func trackReady(_ track: FootageTrack, format: CMFormatDescription) {
        formats[track] = format
        guard !failed, let file = files.last else { return }
        do {
            ledger.addBytes(Int64(try file.writer.write(format: format, for: track)), to: file.id)
        } catch {
            fail(error)
        }
    }

    func append(_ sample: EncodedSample) {
        guard !failed else { return }
        do {
            if sample.track == .video {
                guard let file = files.last else { return }
                ledger.addBytes(Int64(try file.writer.write(sample)), to: file.id)
                return
            }
            recentAudio.append(sample)
            if recentAudio.count > 256 { recentAudio.removeFirst(128) }
            // Into every chunk it overlaps: at a cut that is the closing one,
            // which is still waiting for it, and the new one's lead-in.
            for file in files {
                let from = CMTimeSubtract(file.start, Self.audioLeadIn)
                guard sample.end > from, file.end.map({ sample.pts < $0 }) ?? true else { continue }
                ledger.addBytes(Int64(try file.writer.write(sample)), to: file.id)
            }
        } catch {
            fail(error)
        }
    }
}
