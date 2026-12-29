import AVFoundation

/// PCM in, AAC packets out, for one audio track — from a single encoder that
/// runs for the whole recording. Sample N of what it encodes IS second
/// N / 48000 of the recording: gaps are filled with silence and overlaps
/// trimmed on the way in, so a packet's time follows from counting alone.
///
/// Confined to the caller's queue.
final class AudioLane {
    static let sampleRate = 48_000.0
    static let packetFrames = 1024
    private static let timescale = CMTimeScale(sampleRate)

    /// What Apple's AAC encoder puts in front of the sound.
    static let standardLeadIn = 2112

    /// The next moment at which a sound packet ends.
    static func packetEnd(notBefore time: CMTime) -> CMTime {
        let samples = Int((time.seconds * sampleRate).rounded(.up)) + standardLeadIn
        let packets = (samples + packetFrames - 1) / packetFrames
        return CMTime(value: CMTimeValue(packets * packetFrames - standardLeadIn),
                      timescale: timescale)
    }

    let track: FootageTrack
    let format: CMFormatDescription
    /// Everything before this has been encoded and handed out.
    private(set) var encodedEnd = CMTime.zero

    private let pcmFormat: AVAudioFormat
    private let encoder: AVAudioConverter
    private let compressedFormat: AVAudioFormat
    private let leadIn: Int
    var onPacket: (EncodedSample) -> Void
    private var normalizer: AVAudioConverter?
    /// PCM waiting for a full packet, per channel.
    private var pending: [[Float]]
    /// Samples accepted so far, i.e. the timeline position of the next one.
    private var position = 0
    private var packetCount = 0
    /// Packets before this belong to an earlier encoder.
    private var firstPacket = 0
    private var realign = true
    /// Sound that arrived but could not be read; silence takes its place.
    private(set) var skipped: TimeInterval = 0

    /// `start`: where on the timeline the sound of an earlier lane ended, which
    /// this one goes on with. Has to be where one of its packets ended.
    init(track: FootageTrack, channels: Int, bitrate: Int, startingAt start: CMTime = .zero,
         onPacket: @escaping (EncodedSample) -> Void = { _ in }) throws {
        self.track = track
        self.onPacket = onPacket
        var description = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(Self.packetFrames), mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        guard let pcm = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate,
                                      channels: AVAudioChannelCount(channels)),
              let aac = AVAudioFormat(streamDescription: &description),
              let encoder = AVAudioConverter(from: pcm, to: aac)
        else { throw ScrecError.writerFailed("audio settings rejected") }
        // The nearest rate the encoder offers for this channel count.
        let rates = (encoder.applicableEncodeBitRates ?? []).map(\.intValue)
        encoder.bitRate = rates.min { abs($0 - bitrate) < abs($1 - bitrate) } ?? bitrate
        self.pcmFormat = pcm
        self.compressedFormat = aac
        self.encoder = encoder
        self.pending = Array(repeating: [], count: channels)
        // Reported by the encoder; 2112 is what Apple's AAC always uses.
        let reported = Int(encoder.primeInfo.leadingFrames)
        self.leadIn = reported > 0 ? reported : Self.standardLeadIn

        let cookie = encoder.magicCookie ?? Data()
        var format: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes {
            CMAudioFormatDescriptionCreate(
                allocator: nil, asbd: &description, layoutSize: 0, layout: nil,
                magicCookieSize: cookie.count, magicCookie: $0.baseAddress,
                extensions: nil, formatDescriptionOut: &format)
        }
        guard status == noErr, let format else {
            throw ScrecError.writerFailed("audio format (\(status))")
        }
        self.format = format
        if start > .zero { try skip(to: start) }
    }

    /// The first packet to hand out is the one that starts at `start`. For it to
    /// be right the encoder needs to have been running; it hears silence until
    /// then.
    private func skip(to start: CMTime) throws {
        let offset = Int((start.seconds * Self.sampleRate).rounded())
        guard (offset + leadIn) % Self.packetFrames == 0 else {
            throw ScrecError.writerFailed("the sound cannot go on here")
        }
        firstPacket = (offset + leadIn) / Self.packetFrames
        packetCount = offset / Self.packetFrames
        position = packetCount * Self.packetFrames
        encodedEnd = start
        try fillSilence(offset - position)
    }

    /// The next buffer belongs exactly at its time, however small the
    /// mismatch — after a pause there is nothing to be smooth about.
    func markDiscontinuity() { realign = true }

    func append(_ sample: CMSampleBuffer, at time: CMTime) throws {
        guard sample.numSamples > 0 else { return }
        guard var channels = normalized(sample) else {
            if skipped == 0 { Log.engine.error("unreadable sound on track \(self.track.rawValue)") }
            skipped += sample.duration.isNumeric ? sample.duration.seconds : 0
            realign = true
            return
        }
        guard !channels[0].isEmpty else { return }
        let target = Int((time.seconds * Self.sampleRate).rounded())
        let error = target - position
        if realign || abs(error) > Int(Self.sampleRate / 10) {
            // A real hole or overlap, which may be longer than this buffer.
            realign = -error > channels[0].count
            if error > 0 {
                try fillSilence(error)
            } else if error < 0 {
                let overlap = min(-error, channels[0].count)
                for index in channels.indices { channels[index].removeFirst(overlap) }
            }
        } else if abs(error) > Int(Self.sampleRate / 200), channels[0].count > 1 {
            // The device clock drifts against the host clock by some parts per
            // million. One sample per buffer absorbs that inaudibly; left
            // alone it would add up to an audible lag over an hour.
            for index in channels.indices {
                if error > 0 {
                    channels[index].append(channels[index].last!)
                } else {
                    channels[index].removeLast()
                }
            }
        }
        try enqueue(channels)
    }

    /// Silence up to `time` for what the source has not delivered; if it still
    /// does, that comes too late. Not a sample further: in a pause, the next
    /// sound belongs right there. (So the encoder may hold back the last
    /// packets before `time`; the next chunk's lead-in has room for them.)
    func pad(to time: CMTime) throws {
        let target = Int((time.seconds * Self.sampleRate).rounded())
        guard target > position else { return }
        try fillSilence(target - position)
        realign = true
    }

    /// Encodes what is left, including what the encoder holds back.
    func finish() throws {
        guard position > 0 else { return }
        let odd = pending[0].count
        if odd > 0 {
            try encode((0..<pending.count).map {
                pending[$0] + Array(repeating: 0, count: Self.packetFrames - odd)
            })
            for index in pending.indices { pending[index].removeAll() }
        }
        try drain(input: nil, ending: true)
    }

    #if DEBUG
    /// The encoder fails from now on.
    var simulatesFailure = false
    #endif

    // MARK: - Internals

    private func fillSilence(_ count: Int) throws {
        var left = count
        while left > 0 {
            let step = min(left, Int(Self.sampleRate))
            try enqueue(Array(repeating: Array(repeating: 0, count: step), count: pending.count))
            left -= step
        }
    }

    private func enqueue(_ channels: [[Float]]) throws {
        position += channels[0].count
        for index in channels.indices { pending[index].append(contentsOf: channels[index]) }
        var offset = 0
        while pending[0].count - offset >= Self.packetFrames {
            let range = offset..<offset + Self.packetFrames
            try encode(pending.map { Array($0[range]) })
            offset += Self.packetFrames
        }
        if offset > 0 {
            for index in pending.indices { pending[index].removeFirst(offset) }
        }
    }

    private func encode(_ channels: [[Float]]) throws {
        let count = channels[0].count
        guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat,
                                            frameCapacity: AVAudioFrameCount(count))
        else { throw ScrecError.writerFailed("audio buffer") }
        buffer.frameLength = AVAudioFrameCount(count)
        for (index, samples) in channels.enumerated() {
            buffer.floatChannelData![index].update(from: samples, count: count)
        }
        try drain(input: buffer, ending: false)
    }

    private func drain(input: AVAudioPCMBuffer?, ending: Bool) throws {
        #if DEBUG
        if simulatesFailure { throw ScrecError.writerFailed("simulated") }
        #endif
        // `convert` runs its input block synchronously, on this thread.
        nonisolated(unsafe) var next = input
        while true {
            let output = AVAudioCompressedBuffer(
                format: compressedFormat, packetCapacity: 8,
                maximumPacketSize: max(encoder.maximumOutputPacketSize, 1))
            var error: NSError?
            let status = encoder.convert(to: output, error: &error) { _, state in
                if let buffer = next {
                    next = nil
                    state.pointee = .haveData
                    return buffer
                }
                state.pointee = ending ? .endOfStream : .noDataNow
                return nil
            }
            if status == .error {
                throw ScrecError.writerFailed(error?.localizedDescription ?? "audio encoder")
            }
            emit(output)
            if status != .haveData || output.packetCount == 0 { return }
        }
    }

    private func emit(_ buffer: AVAudioCompressedBuffer) {
        guard let descriptions = buffer.packetDescriptions else { return }
        for index in 0..<Int(buffer.packetCount) {
            let packet = descriptions[index]
            let pts = CMTime(value: CMTimeValue(packetCount * Self.packetFrames - leadIn),
                             timescale: Self.timescale)
            let sample = EncodedSample(
                track: track, pts: pts, dts: pts,
                duration: CMTime(value: CMTimeValue(Self.packetFrames), timescale: Self.timescale),
                isSync: true,
                data: Data(bytes: buffer.data + Int(packet.mStartOffset),
                           count: Int(packet.mDataByteSize)))
            packetCount += 1
            guard packetCount > firstPacket else { continue }
            encodedEnd = sample.end
            onPacket(sample)
        }
    }

    /// Whatever the source delivers, as 48 kHz float in this lane's channel
    /// count; nil if it cannot be read. The converter is rebuilt when the
    /// format changes, e.g. because the input device did.
    private func normalized(_ sample: CMSampleBuffer) -> [[Float]]? {
        let frames = AVAudioFrameCount(sample.numSamples)
        guard let source = sample.formatDescription.flatMap(Self.pcmFormat(of:)), frames > 0,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames)
        else { return nil }
        input.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sample, at: 0, frameCount: Int32(frames), into: input.mutableAudioBufferList) == noErr
        else { return nil }
        if source.commonFormat == .pcmFormatFloat32, !source.isInterleaved,
           source.sampleRate == Self.sampleRate {
            return mixed(input)
        }
        if normalizer?.inputFormat != source {
            // Only the sample format and rate; the converter would drop
            // channels rather than mix them.
            let target = source.channelLayout.map {
                AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate,
                              interleaved: false, channelLayout: $0)
            } ?? AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate,
                               channels: source.channelCount)
            normalizer = target.flatMap { AVAudioConverter(from: source, to: $0) }
            normalizer?.primeMethod = .none
        }
        guard let normalizer,
              let output = AVAudioPCMBuffer(
                pcmFormat: normalizer.outputFormat,
                frameCapacity: AVAudioFrameCount(
                    Double(frames) * Self.sampleRate / source.sampleRate) + 64)
        else { return nil }
        nonisolated(unsafe) var next: AVAudioPCMBuffer? = input
        let status = normalizer.convert(to: output, error: nil) { _, state in
            defer { next = nil }
            state.pointee = next == nil ? .noDataNow : .haveData
            return next
        }
        return status == .error ? nil : mixed(output)
    }

    private static func pcmFormat(of description: CMFormatDescription) -> AVAudioFormat? {
        guard var stream = description.audioStreamBasicDescription,
              stream.mFormatID == kAudioFormatLinearPCM, stream.mSampleRate > 0,
              stream.mChannelsPerFrame > 0 else { return nil }
        guard stream.mChannelsPerFrame > 2 else { return AVAudioFormat(streamDescription: &stream) }
        // Interfaces with more inputs do not say what each one is, and
        // without a layout there is no format.
        return AVAudioChannelLayout(
            layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | stream.mChannelsPerFrame)
            .flatMap { AVAudioFormat(streamDescription: &stream, channelLayout: $0) }
    }

    /// To this lane's channel count, at the levels AVAssetWriter gives: a
    /// voice on any one input of an interface is heard in full.
    private func mixed(_ buffer: AVAudioPCMBuffer) -> [[Float]] {
        let count = Int(buffer.frameLength)
        let channels = (0..<Int(buffer.format.channelCount)).map {
            Array(UnsafeBufferPointer(start: buffer.floatChannelData![$0], count: count))
        }
        if channels.count == pending.count { return channels }
        guard pending.count == 1 else {
            return pending.indices.map { channels[min($0, channels.count - 1)] }
        }
        let gain: Float = channels.count == 2 ? Float(0.5).squareRoot() : 1
        return [(0..<count).map { index in
            max(-1, min(1, channels.reduce(0) { $0 + $1[index] } * gain))
        }]
    }
}
