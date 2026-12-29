import AVFoundation

/// Mixes system audio and microphone as they come in, by capture time, into 20 ms
/// blocks of 48 kHz stereo. A block is done as soon as every track has reached its end;
/// what has not arrived 60 ms later is silence.
///
/// Positions count samples on the host clock, so they double as RTP timestamps.
/// Not thread-safe; the caller passes the time in.
final class LiveAudioMixer {
    struct Block {
        /// Host time in samples of the first one.
        let position: Int64
        /// Interleaved left and right.
        let samples: [Float]
    }

    static let sampleRate = 48_000.0
    static let blockFrames = 960
    /// How long a block waits for a track that is late or delivers nothing.
    static let delay = 0.06
    /// Buffers this close to the previous one's end belong right behind it. Their
    /// times are rounded, and moving them by a sample or two would be heard.
    private static let joinTolerance: Int64 = 192
    private static let ringFrames = 48_000

    private struct Track {
        let gain: Float
        var end: Int64?
        var converter: AVAudioConverter?
    }

    private var tracks: [FootageTrack: Track]
    private var ring = [Float](repeating: 0, count: 2 * ringFrames)
    /// Everything before this has been handed out.
    private var position: Int64

    /// `gains` names the tracks to mix, as `AudioMixdown` does for the file.
    init(gains: [FootageTrack: Float], startingAt now: CMTime) {
        tracks = gains.mapValues { Track(gain: $0) }
        position = Self.position(of: now)
    }

    static func position(of time: CMTime) -> Int64 {
        CMTimeConvertScale(time, timescale: CMTimeScale(sampleRate),
                           method: .roundHalfAwayFromZero).value
    }

    func append(_ sample: CMSampleBuffer, track: FootageTrack, capturedAt time: CMTime) {
        guard var state = tracks[track], let buffer = Self.pcm(sample, converter: &state.converter),
              let channels = buffer.floatChannelData else { return }
        var start = Self.position(of: time)
        if let end = state.end, abs(end - start) <= Self.joinTolerance { start = end }
        // Never twice in the same place, not even if a device's clock jumps back.
        let first = max(start, state.end ?? position, position)
        let end = min(start + Int64(buffer.frameLength), position + Int64(Self.ringFrames))
        state.end = max(start + Int64(buffer.frameLength), state.end ?? .min)
        tracks[track] = state
        guard first < end else { return }
        let count = Int(buffer.format.channelCount)
        if count > 2 { Self.fold(channels, count: count, frames: Int(buffer.frameLength)) }
        let left = channels[0], right = channels[count == 2 ? 1 : 0]
        for index in first..<end {
            let slot = 2 * Int(index % Int64(Self.ringFrames)), source = Int(index - start)
            ring[slot] += left[source] * state.gain
            ring[slot + 1] += right[source] * state.gain
        }
    }

    /// The blocks that are complete or cannot wait any longer.
    func blocks(until now: CMTime) -> [Block] {
        let due = Self.position(of: now) - Int64(Self.delay * Self.sampleRate)
        // After sleep, for example. Nobody wants to hear the silence in between.
        if due - position > Int64(Self.ringFrames) {
            ring = [Float](repeating: 0, count: ring.count)
            position = due
        }
        var blocks: [Block] = []
        let complete = tracks.values.map { $0.end ?? .min }.min() ?? .min
        while position + Int64(Self.blockFrames) <= max(due, complete) {
            var samples = [Float](repeating: 0, count: 2 * Self.blockFrames)
            for index in 0..<Self.blockFrames {
                let slot = 2 * Int((position + Int64(index)) % Int64(Self.ringFrames))
                samples[2 * index] = min(max(ring[slot], -1), 1)
                samples[2 * index + 1] = min(max(ring[slot + 1], -1), 1)
                ring[slot] = 0
                ring[slot + 1] = 0
            }
            blocks.append(Block(position: position, samples: samples))
            position += Int64(Self.blockFrames)
        }
        return blocks
    }

    /// Nothing recorded before `now` may be heard any more.
    func restart(at now: CMTime) {
        ring = [Float](repeating: 0, count: ring.count)
        position = Self.position(of: now)
        for track in tracks.keys {
            tracks[track]?.end = nil
            tracks[track]?.converter = nil
        }
    }

    /// More than two channels are the inputs of an audio interface or an array of
    /// microphones. Which one somebody speaks into is unknown, so all are heard on both
    /// sides. The level is a compromise between one input in use and all of them.
    private static func fold(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        let gain = 1 / Float(count).squareRoot()
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<count { sum += channels[channel][frame] }
            channels[0][frame] = sum * gain
        }
    }

    /// `AVAudioFormat(cmAudioFormatDescription:)` returns nil, against its declaration, for
    /// more than two channels without a layout. Using that would crash.
    private static func format(of description: CMAudioFormatDescription) -> AVAudioFormat? {
        guard var stream = description.audioStreamBasicDescription,
              stream.mFormatID == kAudioFormatLinearPCM else { return nil }
        guard stream.mChannelsPerFrame > 2 else { return AVAudioFormat(streamDescription: &stream) }
        return layout(stream.mChannelsPerFrame).flatMap {
            AVAudioFormat(streamDescription: &stream, channelLayout: $0)
        }
    }

    /// Channels one by one, without a meaning.
    private static func layout(_ channels: UInt32) -> AVAudioChannelLayout? {
        AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels)
    }

    /// 48 kHz float, one buffer per channel, whatever the source delivers. Nil if that
    /// is impossible; the track is silent then, and the stream goes on.
    private static func pcm(_ sample: CMSampleBuffer,
                            converter: inout AVAudioConverter?) -> AVAudioPCMBuffer? {
        guard let source = sample.formatDescription.flatMap(format), source.sampleRate > 0,
              source.channelCount > 0 else { return nil }
        let frames = AVAudioFrameCount(sample.numSamples)
        guard frames > 0, let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames)
        else { return nil }
        input.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(frames), into: input.mutableAudioBufferList) == noErr
        else { return nil }
        if source.commonFormat == .pcmFormatFloat32, !source.isInterleaved,
           source.sampleRate == sampleRate { return input }

        if converter?.inputFormat != source {
            guard let target = source.channelCount > 2
                ? layout(source.channelCount).map({
                    AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: $0)
                }) : AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: source.channelCount)
            else { return nil }
            converter = AVAudioConverter(from: source, to: target)
            converter?.primeMethod = .none
        }
        guard let converter, let output = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat,
            frameCapacity: AVAudioFrameCount(Double(frames) * sampleRate / source.sampleRate) + 64)
        else { return nil }
        nonisolated(unsafe) var next: AVAudioPCMBuffer? = input
        let status = converter.convert(to: output, error: nil) { _, state in
            defer { next = nil }
            state.pointee = next == nil ? .noDataNow : .haveData
            return next
        }
        return status == .error ? nil : output
    }
}
