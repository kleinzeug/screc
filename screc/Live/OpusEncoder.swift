import AVFoundation

/// macOS encodes Opus itself, so no library is needed. Not thread-safe.
final class OpusEncoder {
    struct Packet: Sendable {
        let data: Data
        /// Host time in 48 kHz samples of what is heard first when decoding this packet.
        let position: Int64
    }

    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let output: AVAudioCompressedBuffer
    /// Decoders put out the sound this many samples late.
    let lookahead: Int64

    /// Input is always stereo; with one channel the encoder mixes it down.
    init(channels: Int) throws {
        var description = AudioStreamBasicDescription(
            mSampleRate: LiveAudioMixer.sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(LiveAudioMixer.blockFrames),
            mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        guard let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                      sampleRate: LiveAudioMixer.sampleRate,
                                      channels: AVAudioChannelCount(channels), interleaved: true),
              let opus = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: pcm, to: opus),
              let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity:
                AVAudioFrameCount(LiveAudioMixer.blockFrames))
        else { throw ScrecError.writerFailed("Opus encoder") }
        converter.bitRate = Self.bitrate(channels: channels)
        self.converter = converter
        self.input = input
        output = AVAudioCompressedBuffer(format: opus, packetCapacity: 1,
                                         maximumPacketSize: max(converter.maximumOutputPacketSize, 1500))
        lookahead = Int64(converter.primeInfo.leadingFrames)
    }

    static func bitrate(channels: Int) -> Int { channels == 1 ? 64_000 : 128_000 }

    func encode(_ block: LiveAudioMixer.Block) -> Packet? {
        guard let target = input.floatChannelData?[0] else { return nil }
        input.frameLength = AVAudioFrameCount(LiveAudioMixer.blockFrames)
        if input.format.channelCount == 1 {
            for index in 0..<LiveAudioMixer.blockFrames {
                target[index] = (block.samples[2 * index] + block.samples[2 * index + 1]) / 2
            }
        } else {
            for (index, value) in block.samples.enumerated() { target[index] = value }
        }
        nonisolated(unsafe) var next: AVAudioPCMBuffer? = input
        let status = converter.convert(to: output, error: nil) { _, state in
            defer { next = nil }
            state.pointee = next == nil ? .noDataNow : .haveData
            return next
        }
        guard status != .error, output.byteLength > 0 else { return nil }
        return Packet(data: Data(bytes: output.data, count: Int(output.byteLength)),
                      position: block.position - lookahead)
    }
}
