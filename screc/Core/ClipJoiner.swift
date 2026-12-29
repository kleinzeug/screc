import AVFoundation

/// Chunks → one ordinary MP4, starting at zero. Copies the encoded samples;
/// nothing is decoded or re-encoded.
enum ClipJoiner {
    /// `EncodedSample` times say when a packet is heard. A sample buffer of
    /// AAC is stamped this much later — CoreMedia subtracts the decoder's
    /// delay again (`outputPresentationTimeStamp`). Without it the sound ends
    /// up 44 ms late.
    private static let decoderDelay = CMTime(value: 2112, timescale: 48_000)

    /// Where on the writer's timeline a clip starts. Not zero: the audio
    /// lead-in comes before the start, and AVAssetWriter never returns from
    /// copying packets with negative times (macOS 27.2).
    private static let writerStart = CMTime(value: 10, timescale: 1)

    /// Returns the tracks the movie has, in order.
    @discardableResult
    static func join(_ clip: Clip, to output: URL) async throws -> [FootageTrack] {
        try await join(chunks: clip.chunkURLs.map(ChunkFile.read),
                       start: clip.start, end: clip.end, to: output)
    }

    /// `chunks` must follow each other without a gap, the first starting at
    /// `start`.
    @discardableResult
    static func join(chunks: [ChunkFile.Contents], start: CMTime, end: CMTime,
                     to output: URL) async throws -> [FootageTrack] {
        var (chunks, start) = (chunks, start)
        // A chunk opens with a keyframe. If the encoder failed to deliver it,
        // the clip starts with the first one there is; further in, such a
        // chunk simply continues the one before.
        if let first = chunks.first,
           first.samples.first(where: { $0.track == .video })?.isSync == false {
            let pictures = chunks.flatMap(\.samples).filter { $0.track == .video }
            guard let key = pictures.first(where: \.isSync) else {
                throw ScrecError.writerFailed("the footage has no keyframe")
            }
            for index in chunks.indices {
                chunks[index].samples.removeAll { $0.track == .video && $0.dts < key.dts }
            }
            start = key.pts
        }
        var formats: [FootageTrack: CMFormatDescription] = [:]
        for chunk in chunks { formats.merge(chunk.formats) { first, _ in first } }
        guard formats[.video] != nil else {
            throw ScrecError.writerFailed("the footage has no video")
        }

        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        // Fine enough for the edit list to cut audio to the sample; the
        // default of 600 is not.
        writer.movieTimeScale = 48_000
        var pumps: [Pump] = []
        var tracks: [FootageTrack] = []
        for track in FootageTrack.allCases {
            var samples = track == .video
                ? frames(chunks, end: end) : packets(chunks, track: track, end: end)
            let shift = CMTimeSubtract(writerStart, start)
            for index in samples.indices {
                samples[index].pts = CMTimeAdd(samples[index].pts, shift)
                samples[index].dts = CMTimeAdd(samples[index].dts, shift)
            }
            guard let format = formats[track], !samples.isEmpty else { continue }
            let input = AVAssetWriterInput(mediaType: track == .video ? .video : .audio,
                                           outputSettings: nil, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = false
            if track == .video { input.mediaTimeScale = VideoClock.timescale }
            guard writer.canAdd(input) else {
                throw ScrecError.writerFailed("track rejected")
            }
            writer.add(input)
            tracks.append(track)
            pumps.append(Pump(input: input, samples: samples, format: format))
        }
        guard writer.startWriting() else {
            throw writer.error ?? ScrecError.writerFailed("could not write the clip")
        }
        // What precedes the start is trimmed by the movie's edit list, so the
        // clip begins at zero on every track.
        writer.startSession(atSourceTime: writerStart)
        await withTaskGroup(of: Void.self) { group in
            for pump in pumps { group.addTask { await pump.run() } }
        }
        writer.endSession(atSourceTime: CMTimeAdd(writerStart, CMTimeSubtract(end, start)))
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: output)
            throw writer.error ?? ScrecError.writerFailed("could not write the clip")
        }
        return tracks
    }

    /// In decode order, each lasting until the next one is shown.
    private static func frames(_ chunks: [ChunkFile.Contents], end: CMTime) -> [EncodedSample] {
        var samples = chunks.flatMap { $0.samples.filter { $0.track == .video } }
        let shown = samples.indices.sorted { samples[$0].pts < samples[$1].pts }
        for (position, index) in shown.enumerated() {
            let next = position + 1 < shown.count ? samples[shown[position + 1]].pts : end
            samples[index].duration = CMTimeSubtract(next, samples[index].pts)
        }
        // Where a recording goes on with an earlier one, a new encoder begins,
        // which knows nothing of the decode times before. They have to rise.
        for index in samples.indices.dropLast().reversed()
        where samples[index].dts >= samples[index + 1].dts {
            samples[index].dts = CMTimeSubtract(
                samples[index + 1].dts, CMTime(value: 1, timescale: VideoClock.timescale))
        }
        return samples
    }

    /// Neighbouring chunks share the packets around their cut; keep one each.
    private static func packets(_ chunks: [ChunkFile.Contents], track: FootageTrack,
                                end: CMTime) -> [EncodedSample] {
        var last = CMTime.negativeInfinity
        return chunks.flatMap { chunk in
            // At the end of a recording there is some silence on top, in whose
            // place the sound of the next one comes.
            chunk.samples.filter {
                $0.track == track && $0.pts < min(chunk.end ?? end, end)
            }
        }
            .sorted { $0.pts < $1.pts }
            .filter { sample in
                defer { last = max(last, sample.pts) }
                return sample.pts > last
            }
    }

    /// @unchecked Sendable by discipline: the input is only touched from the
    /// pump's own serial queue once `run` has started.
    private final class Pump: @unchecked Sendable {
        private let input: AVAssetWriterInput
        private let samples: [EncodedSample]
        private let format: CMFormatDescription
        private var next = 0

        init(input: AVAssetWriterInput, samples: [EncodedSample], format: CMFormatDescription) {
            self.input = input
            self.samples = samples
            self.format = format
        }

        func run() async {
            let queue = DispatchQueue(label: "app.screc.join")
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                input.requestMediaDataWhenReady(on: queue) { [self] in
                    while input.isReadyForMoreMediaData {
                        // `append` returning false means the writer has failed,
                        // which the caller finds in its status.
                        guard next < samples.count,
                              let (buffer, count) = nextBuffer(),
                              input.append(buffer)
                        else {
                            input.markAsFinished()
                            done.resume()
                            return
                        }
                        next += count
                    }
                }
            }
        }

        private func nextBuffer() -> (CMSampleBuffer, Int)? {
            let sample = samples[next]
            if sample.track == .video {
                return Self.frame(sample, format).map { ($0, 1) }
            }
            guard next == 0, sample.pts < writerStart else {
                return Self.packets([sample], format).map { ($0, 1) }
            }
            // The lead-in goes in as one buffer that says how much of it to
            // discard. Unmarked, AVAssetWriter puts packets of its own in
            // front.
            let count = max(samples.firstIndex { $0.end > writerStart }.map { $0 + 1 } ?? 1, 1)
            guard let buffer = Self.packets(Array(samples[..<count]), format) else { return nil }
            if let marker = PrimingMarker.shared {
                CMPropagateAttachments(marker, destination: buffer)
            } else {
                Log.engine.error("no AAC priming marker: sound may be 44 ms late in some players")
            }
            CMSetAttachment(buffer, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart,
                            value: CMTimeCopyAsDictionary(CMTimeSubtract(writerStart, sample.pts),
                                                          allocator: nil),
                            attachmentMode: kCMAttachmentMode_ShouldPropagate)
            CMSampleBufferSetOutputPresentationTimeStamp(buffer, newValue: writerStart)
            return (buffer, count)
        }

        private static func frame(_ sample: EncodedSample,
                                  _ format: CMFormatDescription) -> CMSampleBuffer? {
            guard let block = CMBlockBuffer.copying(sample.data) else { return nil }
            var timing = CMSampleTimingInfo(duration: sample.duration,
                                            presentationTimeStamp: sample.pts,
                                            decodeTimeStamp: sample.dts)
            var size = sample.data.count
            var buffer: CMSampleBuffer?
            CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: block, formatDescription: format,
                sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer)
            if !sample.isSync, let buffer,
               let attachments = CMSampleBufferGetSampleAttachmentsArray(
                buffer, createIfNecessary: true) as? [NSMutableDictionary] {
                attachments.first?[kCMSampleAttachmentKey_NotSync] = true
            }
            return buffer
        }

        private static func packets(_ samples: [EncodedSample],
                                    _ format: CMFormatDescription) -> CMSampleBuffer? {
            var data = Data()
            var descriptions: [AudioStreamPacketDescription] = []
            for sample in samples {
                descriptions.append(AudioStreamPacketDescription(
                    mStartOffset: Int64(data.count), mVariableFramesInPacket: 0,
                    mDataByteSize: UInt32(sample.data.count)))
                data.append(sample.data)
            }
            guard let block = CMBlockBuffer.copying(data) else { return nil }
            var buffer: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil, dataBuffer: block, formatDescription: format,
                sampleCount: samples.count,
                presentationTimeStamp: CMTimeAdd(samples[0].pts, decoderDelay),
                packetDescriptions: &descriptions, sampleBufferOut: &buffer)
            if let buffer {
                CMSampleBufferSetOutputPresentationTimeStamp(buffer, newValue: samples[0].pts)
            }
            return buffer
        }
    }
}

/// The tick frame times are rounded to: fine enough for any display rate, and
/// what MP4 tools expect a video track to use.
enum VideoClock {
    static let timescale: CMTimeScale = 90_000
}

extension CMBlockBuffer {
    func dataBytes() throws -> Data {
        var data = Data(count: CMBlockBufferGetDataLength(self))
        let count = data.count
        let status = data.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(self, atOffset: 0, dataLength: count,
                                       destination: $0.baseAddress!)
        }
        guard status == noErr else { throw ScrecError.writerFailed("block buffer (\(status))") }
        return data
    }

    static func copying(_ data: Data) -> CMBlockBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: data.count,
                flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              data.withUnsafeBytes({
                  CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                offsetIntoDestination: 0, dataLength: data.count)
              }) == noErr
        else { return nil }
        return block
    }
}

/// The attachments that make AVAssetWriter record an AAC lead-in in the edit
/// list, as it does for sound it encodes itself. Without them only Apple's
/// players skip the lead-in; in others the sound is 44 ms late. Part of the
/// marker has no public name, so it is copied from the first buffer of a
/// short silent file AVAssetWriter encoded.
private enum PrimingMarker {
    /// Made on first use and only read after that.
    nonisolated(unsafe) static let shared: CMSampleBuffer? = make()

    private static func make() -> CMSampleBuffer? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("screc-priming-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try writeSilence(to: url)
            let asset = AVURLAsset(url: url)
            let reader = try AVAssetReader(asset: asset)
            guard let track = audioTrack(of: asset) else { return nil }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output)
            reader.startReading()
            let marker = output.copyNextSampleBuffer()
            // The silent file's own padding, which is not ours to trim.
            if let marker {
                CMRemoveAttachment(marker, key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd)
            }
            return marker
        } catch {
            Log.engine.error("priming marker: \(error.localizedDescription)")
            return nil
        }
    }

    /// Waits for the answer; joining happens on a queue of its own.
    private static func audioTrack(of asset: AVURLAsset) -> AVAssetTrack? {
        nonisolated(unsafe) var track: AVAssetTrack?
        let done = DispatchSemaphore(value: 0)
        asset.loadTracks(withMediaType: .audio) { tracks, _ in
            track = tracks?.first
            done.signal()
        }
        done.wait()
        return track
    }

    private static func writeSilence(to url: URL) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9600) else { return }
        silence.frameLength = 9600
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: format.formatDescription, sampleCount: 9600,
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &buffer)
        guard let buffer else { return }
        CMSampleBufferSetDataBufferFromAudioBufferList(
            buffer, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0,
            bufferList: silence.audioBufferList)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        input.append(buffer)
        input.markAsFinished()
        // Joining happens on a queue of its own, so waiting here is fine.
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
    }
}
