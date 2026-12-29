import AVFoundation

/// A finished stretch of a recording, waiting to be written as a movie. Its
/// chunks stay on disk until `release`.
final class Clip: @unchecked Sendable {
    let chunkURLs: [URL]
    let start: CMTime
    let end: CMTime
    /// The same as `chunkURLs`, in the books.
    let chunks: [ChunkLedger.Chunk]
    /// How many of them are from the recording this one goes on with.
    let earlierCount: Int
    private let onRelease: @Sendable () -> Void
    private let lock = NSLock()
    private var isReleased = false

    init(chunkURLs: [URL], start: CMTime, end: CMTime,
         chunks: [ChunkLedger.Chunk] = [], earlierCount: Int = 0,
         onRelease: @escaping @Sendable () -> Void = {}) {
        self.chunkURLs = chunkURLs
        self.start = start
        self.end = end
        self.chunks = chunks
        self.earlierCount = earlierCount
        self.onRelease = onRelease
    }

    var duration: TimeInterval { CMTimeSubtract(end, start).seconds }

    /// Without what is from the recording this one goes on with. Releasing it
    /// releases all.
    var newPart: Clip {
        guard earlierCount > 0, earlierCount < chunks.count else { return self }
        return Clip(chunkURLs: Array(chunkURLs[earlierCount...]), start: chunks[earlierCount].start,
                    end: end, chunks: Array(chunks[earlierCount...])) { [self] in release() }
    }

    /// The movie exists; the footage may go. Only the first call counts.
    func release() {
        let first = lock.withLock {
            defer { isReleased = true }
            return !isReleased
        }
        if first { onRelease() }
    }
}

/// What a new ring recording needs of the one it goes on with.
struct EarlierFootage {
    var directory: URL
    /// Ends where a sound packet ends.
    var chunks: [ChunkLedger.Chunk]
    /// As in the file, see `ChunkFile.Contents.formatData`.
    var formats: [FootageTrack: Data]
    /// The last packets, which lead in the first new chunk.
    var recentAudio: [EncodedSample]

    var end: CMTime { chunks.last?.end ?? .zero }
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
    /// How far a silent source may fall behind the picture before it is
    /// filled up with silence; twice this triggers it.
    private static let audioPadding = CMTime(value: 1, timescale: 1)
    /// Packets repeated ahead of a chunk's start: AAC decodes a packet
    /// correctly only after its predecessor.
    static let audioLeadIn = CMTime(value: 3 * 1024, timescale: 48_000)
    /// Until this much is recorded, nothing of the earlier recording is
    /// deleted: a start that was a slip of the hand leaves it as it was.
    static let earlierGrace = CMTime(value: 3, timescale: 1)

    typealias ClipHandler = @Sendable (Clip?) -> Void

    private let queue: DispatchQueue
    private let directory: URL
    private let keyframeInterval: CMTime
    private let onFailure: @Sendable (Error) -> Void

    private var video: VideoLane!
    private var audio: [FootageTrack: AudioLane] = [:]
    private var droppedTracks: Set<FootageTrack> = []
    private var ledger: ChunkLedger
    private var formats: [FootageTrack: CMFormatDescription] = [:]
    /// Recent packets, replayed into a new chunk so that it has its lead-in.
    private var recentAudio: [EncodedSample] = []

    private struct OpenFile {
        let id: Int
        let writer: ChunkFile.Writer
        let start: CMTime
        var end: CMTime?
        var hasPicture = false
        var hasKeyframe = false
        /// The encoder has handed out everything before `end`.
        var isPictureComplete = false
        /// The saves this chunk completes.
        var saves: [(clip: Clip?, handler: ClipHandler)] = []
    }
    private var earlier: EarlierFootage?
    /// Whether clips still reach back into the earlier recording's footage.
    private(set) var isContinuing: Bool
    /// Where on the timeline this recording begins.
    let start: CMTime
    /// Told before the first of the earlier chunks is deleted.
    private let onEarlierSpent: @Sendable () -> Void
    private var isEarlierSpent = false
    /// Earlier chunks that are to go once they are spent.
    private var heldBack: [Int] = []

    /// Closed chunks still collecting late audio, oldest first, then the one
    /// being recorded.
    private var files: [OpenFile] = []
    private var requests: [ClipHandler] = []
    /// Why nothing more is recorded.
    private(set) var failure: Error?
    private var failed: Bool { failure != nil }
    private(set) var lastFrameTime: CMTime?
    /// The next frame has to be a keyframe: the chunk does not have one yet,
    /// and nothing before one can be decoded.
    private var needsKeyframe = false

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
         continuing candidate: EarlierFootage? = nil,
         onEarlierSpent: @escaping @Sendable () -> Void = {},
         onFailure: @escaping @Sendable (Error) -> Void) throws {
        self.queue = queue
        self.directory = directory
        self.onFailure = onFailure
        self.onEarlierSpent = onEarlierSpent
        keyframeInterval = CMTime(value: CMTimeValue(max(config.keyframeSeconds, 1)), timescale: 1)
        let (lanes, earlier) = try Self.lanes(tracks, continuing: candidate)
        self.earlier = earlier
        isContinuing = earlier != nil
        start = earlier?.end ?? .zero
        ledger = earlier.map { ChunkLedger(ringSeconds: config.ringSeconds, continuing: $0.chunks) }
            ?? ChunkLedger(ringSeconds: config.ringSeconds)
        recentAudio = earlier?.recentAudio ?? []
        video = try VideoLane(
            width: width, height: height, config: config, queue: queue,
            onFormat: { [unowned self] in trackReady(.video, format: $0) },
            onFrame: { [unowned self] in append($0) },
            onLostKeyframe: { [unowned self] in needsKeyframe = true })
        for lane in lanes {
            lane.onPacket = { [unowned self] in append($0) }
            audio[lane.track] = lane
            formats[lane.track] = lane.format
        }
    }

    /// The sound of both recordings ends up on one track, which has one format.
    /// Without the earlier footage if that is not possible.
    private static func lanes(_ tracks: [AudioTrack], continuing earlier: EarlierFootage?)
        throws -> ([AudioLane], EarlierFootage?) {
        if let earlier {
            let lanes = tracks.compactMap {
                try? AudioLane(track: $0.track, channels: $0.channels, bitrate: $0.bitrate,
                               startingAt: earlier.end)
            }
            let formats = Dictionary(uniqueKeysWithValues: lanes.map {
                ($0.track, (try? ChunkFile.encode($0.format)) ?? Data())
            })
            if lanes.count == tracks.count,
               formats == earlier.formats.filter({ $0.key != .video }) { return (lanes, earlier) }
            Log.engine.notice("sound differs from the last recording's: starting afresh")
        }
        return (try tracks.map {
            try AudioLane(track: $0.track, channels: $0.channels, bitrate: $0.bitrate)
        }, nil)
    }

    /// From now on this is a recording of its own.
    func forgetEarlier() {
        guard isContinuing, let last = earlier?.chunks.last?.id else { return }
        isContinuing = false
        spendEarlier()
        delete(ledger.forget(upTo: last))
    }

    private func spendEarlier() {
        guard earlier != nil, !isEarlierSpent else { return }
        isEarlierSpent = true
        onEarlierSpent()
        delete(heldBack)
        heldBack = []
    }

    private func url(of id: Int) -> URL {
        let isEarlier = earlier?.chunks.last.map { id <= $0.id } ?? false
        return ChunkFile.url(in: isEarlier ? earlier!.directory : directory, id: id)
    }

    // MARK: - Input

    /// False if the frame was dropped. Times must increase.
    func appendFrame(_ pixels: CVPixelBuffer, at time: CMTime) -> Bool {
        guard !failed, lastFrameTime.map({ time > $0 }) ?? true else { return false }
        // Captured before the last cut but delivered after it: a pause was
        // saved in between. Its clip is closed, and the next chunk is not
        // where it belongs.
        if ledger.openChunk == nil, let end = ledger.closedEnd, time < end { return false }
        do {
            var time = time
            if let open = ledger.openChunk, time > open.start,
               !requests.isEmpty || isRingCutDue(at: time, since: open.start) {
                // The encoder still holds frames from before the cut. Waiting
                // for them would block capture for up to 0.3 s; the keyframe
                // this one becomes lets `append` tell them apart.
                if let error = video.error { throw error }
                closeChunk(at: time)
            }
            if ledger.openChunk == nil {
                try openChunk(at: time)
                // Exactly where the previous chunk ended, so nothing is lost
                // between them when the cut was made during a pause.
                time = ledger.openChunk!.start
                needsKeyframe = true
            }
            guard try video.encode(pixels, at: time, keyframe: needsKeyframe) else { return false }
            needsKeyframe = false
            let isFirst = lastFrameTime == nil
            lastFrameTime = time
            // Only now does the picture's format show, and with it whether this
            // can go on with the earlier recording. No clip may be cut before.
            if isFirst, isContinuing { video.flush() }
            if CMTimeSubtract(time, start) >= Self.earlierGrace { spendEarlier() }
            if let error = video.error { throw error }
            // A source that has gone quiet gets its silence bit by bit, not
            // all at once when it comes back.
            pad(to: CMTimeSubtract(time, Self.audioPadding), ifBehindBy: Self.audioPadding)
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
        } catch {
            drop(lane, because: error)
        }
        settle()
    }

    /// Tracks whose sound is missing from some point on, or for a noticeable
    /// while.
    var incompleteSound: Set<FootageTrack> {
        droppedTracks.union(audio.values.filter { $0.skipped >= 1 }.map(\.track))
    }

    /// Sound that cannot be encoded any more ends there; the picture and the
    /// other track go on.
    private func drop(_ lane: AudioLane, because error: Error) {
        Log.engine.error("sound track lost: \(error.localizedDescription)")
        audio[lane.track] = nil
        droppedTracks.insert(lane.track)
    }

    private func pad(to time: CMTime, ifBehindBy tolerance: CMTime = .zero) {
        for lane in audio.values where lane.encodedEnd < CMTimeSubtract(time, tolerance) {
            do {
                try lane.pad(to: time)
            } catch {
                drop(lane, because: error)
            }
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
                video.flush()
                if let error = video.error { throw error }
                closeChunk(at: time)
                completePictures()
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
    /// Whatever broke before or breaks here, footage on disk becomes a clip.
    func finish(at time: CMTime) -> Clip? {
        // The next recording may go on with a ring, so its sound has to be
        // complete to the last packet.
        if ledger.ringLength != nil, let last = lastFrameTime {
            pad(to: AudioLane.packetEnd(
                notBefore: CMTimeAdd(max(time, last), CMTime(value: 1, timescale: 30))))
        }
        for lane in audio.values {
            do {
                try lane.finish()
            } catch {
                drop(lane, because: error)
            }
        }
        video.flush()
        if let error = video.error { fail(error) }
        if let open = ledger.openChunk {
            if files.last?.hasPicture == true {
                var end = time
                if let last = lastFrameTime, last >= open.start, end <= last {
                    end = CMTimeAdd(last, CMTime(value: 1, timescale: 30))
                }
                closeChunk(at: end)
            } else {
                // Opened for a frame the encoder never returned.
                files.removeLast()
                ledger.discardOpenChunk()
            }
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

    /// After a flush: no closed chunk has any more frames to expect.
    private func completePictures() {
        for index in files.indices where files[index].end != nil {
            files[index].isPictureComplete = true
        }
        settle()
    }

    private func closeChunk(at time: CMTime) {
        guard !files.isEmpty else { return }
        // Never before its own last frame, so no chunk is ever empty.
        var time = time
        if let last = lastFrameTime, time <= last {
            time = CMTimeAdd(last, CMTime(value: 1, timescale: VideoClock.timescale))
        }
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
        // The earlier recording alone has been saved long ago.
        let earlierLast = earlier?.chunks.last?.id ?? -1
        guard let newest = ledger.chunks.last, newest.id > earlierLast else { return nil }
        let chunks = ledger.takeClip()
        guard let first = chunks.first, let end = chunks.last?.end else { return nil }
        let ids = chunks.map(\.id)
        return Clip(chunkURLs: ids.map(url), start: first.start, end: end, chunks: chunks,
                    earlierCount: ids.count { $0 <= earlierLast }) { [self] in
            queue.async { self.delete(self.ledger.release(ids)) }
        }
    }

    /// Finalizes closed chunks whose picture and sound are complete (or
    /// overdue).
    private func settle(upTo overdue: Int = -1, force: Bool = false) {
        while let file = files.first, let end = file.end {
            let isOverdue = force || file.id <= overdue
            guard file.isPictureComplete || isOverdue else { return }
            if !file.isPictureComplete, !failed { video.flush() }
            let complete = audio.values.allSatisfy { $0.encodedEnd >= end }
            guard complete || isOverdue else { return }
            // No sound came; without this the clip would have a hole.
            if !complete, !force { pad(to: end) }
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
            if !isEarlierSpent, let last = earlier?.chunks.last, id <= last.id {
                heldBack.append(id)
            } else {
                try? FileManager.default.removeItem(at: url(of: id))
            }
        }
    }

    /// Reported once. What is on disk stays usable; nothing more is added.
    private func fail(_ error: Error) {
        guard !failed else { return }
        failure = error
        Log.engine.error("footage: \(error.localizedDescription)")
        onFailure(error)
    }

    #if DEBUG
    func simulateVideoFailure() { video.simulateFailure() }
    func simulateAudioFailure(_ track: FootageTrack) { audio[track]?.simulatesFailure = true }
    func simulateSwallowedKeyframe() { video.swallowsNextKeyframe = true }
    #endif

    // MARK: - EncodedSampleSink

    func trackReady(_ track: FootageTrack, format: CMFormatDescription) {
        formats[track] = format
        if track == .video, isContinuing,
           (try? ChunkFile.encode(format)) != earlier?.formats[.video] {
            Log.engine.notice("picture differs from the last recording's: starting afresh")
            forgetEarlier()
        }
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
                // The first frame past a chunk's end is the next one's
                // keyframe, and nothing from before it follows.
                while let index = files.firstIndex(where: { !$0.isPictureComplete }),
                      index < files.count - 1, let end = files[index].end, sample.pts >= end {
                    files[index].isPictureComplete = true
                    queue.async { [weak self] in self?.settle() }
                }
                guard let index = files.firstIndex(where: { !$0.isPictureComplete })
                else { return }
                let file = files[index]
                ledger.addBytes(Int64(try file.writer.write(sample)), to: file.id)
                files[index].hasPicture = true
                if sample.isSync {
                    files[index].hasKeyframe = true
                } else if !file.hasKeyframe {
                    // Asked for one and got something else.
                    needsKeyframe = true
                }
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
