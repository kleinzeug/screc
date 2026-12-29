import AVFoundation
import XCTest

final class LiveAudioTests: XCTestCase {
    private func time(_ position: Int) -> CMTime { CMTime(value: CMTimeValue(position), timescale: 48_000) }

    /// Feeds 20 ms buffers of a tone from `start` up to `end`, in samples.
    private func tone(_ frequency: Double, from start: Int, to end: Int, track: FootageTrack,
                      into mixer: LiveAudioMixer, jitter: Int = 0, rate: Double = 48_000) {
        let count = Int(rate / 50)
        for (index, position) in stride(from: start, to: end, by: 960).enumerated() {
            let sample = SyntheticSource.makeTone(
                frequency: frequency, position: index * count, count: count,
                at: time(position + (index % 2 == 0 ? jitter : -jitter)), sampleRate: rate)!
            mixer.append(sample, track: track, capturedAt: sample.presentationTimeStamp)
        }
    }

    /// Left channel, contiguous from `first`.
    private func mix(_ mixer: LiveAudioMixer, until end: Int) -> (first: Int, left: [Float]) {
        let blocks = mixer.blocks(until: time(end + 2880))
        for (block, next) in zip(blocks, blocks.dropFirst()) {
            XCTAssertEqual(next.position, block.position + 960)
        }
        return (Int(blocks[0].position),
                blocks.flatMap { block in stride(from: 0, to: 1920, by: 2).map { block.samples[$0] } })
    }

    /// Level of a frequency in a stretch of 100 ms.
    private func level(_ samples: ArraySlice<Float>, _ frequency: Double) -> Double {
        var c = 0.0, s = 0.0
        for (index, value) in samples.enumerated() {
            let angle = 2 * .pi * frequency * Double(index) / 48_000
            c += Double(value) * cos(angle)
            s += Double(value) * sin(angle)
        }
        return 2 * (c * c + s * s).squareRoot() / Double(samples.count)
    }

    func testBothTracksAppearOnTimeWithTheirGain() {
        let mixer = LiveAudioMixer(gains: [.systemAudio: 1, .microphone: 0.5], startingAt: time(48_000))
        tone(440, from: 52_800, to: 96_000, track: .systemAudio, into: mixer)
        tone(1000, from: 72_010, to: 96_000, track: .microphone, into: mixer)
        let (first, left) = mix(mixer, until: 96_000)
        XCTAssertEqual(first, 48_000)
        // The tones start at zero, so the first sample is silent.
        XCTAssertEqual(left.firstIndex { $0 != 0 }, 52_801 - 48_000)
        XCTAssertEqual(level(left[5000..<9800], 440), 0.4, accuracy: 0.005)
        XCTAssertEqual(level(left[5000..<9800], 1000), 0, accuracy: 0.005)
        XCTAssertEqual(level(left[30_000..<34_800], 440), 0.4, accuracy: 0.005)
        XCTAssertEqual(level(left[30_000..<34_800], 1000), 0.2, accuracy: 0.005)
        // Taking the first tone away leaves the second one, from exactly its start.
        // In small steps: older compilers give up on one long expression.
        let rest = left.enumerated().map { (index: Int, value: Float) -> Float in
            guard index >= 4800 else { return value }
            let angle: Double = 2 * Double.pi * 440 * Double(index - 4800) / 48_000
            return value - Float(0.4 * sin(angle))
        }
        XCTAssertEqual(rest.firstIndex { abs($0) > 0.002 }.map(Double.init) ?? 0, 24_010, accuracy: 5)
    }

    func testAGapIsSilent() {
        let mixer = LiveAudioMixer(gains: [.systemAudio: 1], startingAt: time(0))
        tone(440, from: 0, to: 9600, track: .systemAudio, into: mixer)
        tone(440, from: 19_200, to: 28_800, track: .systemAudio, into: mixer)
        let (_, left) = mix(mixer, until: 28_800)
        XCTAssertTrue(left[9600...19_200].allSatisfy { $0 == 0 })
        XCTAssertEqual(level(left[2400..<7200], 440), 0.4, accuracy: 0.005)
        XCTAssertEqual(level(left[21_600..<26_400], 440), 0.4, accuracy: 0.005)
    }

    func testRoundedTimesLeaveNoClicks() {
        let mixer = LiveAudioMixer(gains: [.systemAudio: 1], startingAt: time(0))
        tone(440, from: 9600, to: 38_400, track: .systemAudio, into: mixer, jitter: 3)
        let (_, left) = mix(mixer, until: 38_400)
        let steps = zip(left[9700...], left[9701..<38_000]).map { abs($1 - $0) }
        XCTAssertLessThan(steps.max()!, 0.4 * 2 * .pi * 440 / 48_000 * 1.05)
    }

    func testOvershootIsClamped() {
        let mixer = LiveAudioMixer(gains: [.systemAudio: 2, .microphone: 2], startingAt: time(0))
        tone(440, from: 0, to: 9600, track: .systemAudio, into: mixer)
        tone(440, from: 0, to: 9600, track: .microphone, into: mixer)
        let (_, left) = mix(mixer, until: 9600)
        XCTAssertEqual(left.max(), 1)
        XCTAssertEqual(left.min(), -1)
    }

    func testOtherSampleRates() {
        let mixer = LiveAudioMixer(gains: [.microphone: 1], startingAt: time(0))
        tone(440, from: 4800, to: 48_000, track: .microphone, into: mixer, rate: 16_000)
        let (_, left) = mix(mixer, until: 48_000)
        XCTAssertEqual(Double(left.firstIndex { abs($0) > 0.02 }!), 4800, accuracy: 240)
        XCTAssertEqual(level(left[9600..<43_200], 440), 0.4, accuracy: 0.01)
    }

    /// The loudest sample on each side after a tone on one of several channels.
    private func peaks(channels: Int, on active: Int, interleaved: Bool, rate: Double) -> [Float] {
        let mixer = LiveAudioMixer(gains: [.microphone: 1], startingAt: time(0)), count = Int(rate / 50)
        for index in 0..<10 {
            var data = [Float](repeating: 0, count: count * channels)
            for frame in 0..<count {
                data[interleaved ? frame * channels + active : active * count + frame] =
                    Float(0.4 * sin(2 * .pi * 440 * Double(index * count + frame) / rate))
            }
            let bytes = UInt32(interleaved ? 4 * channels : 4)
            let sample = data.withUnsafeBytes {
                Self.sample(Data($0), count: count, at: time(index * 960), format: .init(
                    mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
                        | (interleaved ? 0 : kAudioFormatFlagIsNonInterleaved),
                    mBytesPerPacket: bytes, mFramesPerPacket: 1, mBytesPerFrame: bytes,
                    mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0))
            }
            mixer.append(sample, track: .microphone, capturedAt: time(index * 960))
        }
        let samples = mixer.blocks(until: time(9600 + 2880)).flatMap(\.samples)
        return [0, 1].map { side in stride(from: side, to: samples.count, by: 2).map { samples[$0] }.max() ?? 0 }
    }

    /// Without a channel layout, as devices deliver it.
    private static func sample(_ data: Data, count: Int, at time: CMTime,
                               format: AudioStreamBasicDescription) -> CMSampleBuffer {
        var format = format, description: CMAudioFormatDescription?, sample: CMSampleBuffer?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &format, layoutSize: 0, layout: nil, magicCookieSize: 0,
            magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: CMBlockBuffer.copying(data)!, formatDescription: description!,
            sampleCount: count, presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &sample)
        return sample!
    }

    func testEveryChannelOfAMicrophoneIsHeard() {
        for interleaved in [true, false] {
            for rate in [48_000.0, 44_100] {
                let right = peaks(channels: 2, on: 1, interleaved: interleaved, rate: rate)
                XCTAssertLessThan(right[0], 0.01, "stereo stays stereo")
                XCTAssertEqual(right[1], 0.4, accuracy: 0.02)
                for channels in [3, 4, 8] {
                    for active in 0..<channels {
                        let both = peaks(channels: channels, on: active, interleaved: interleaved, rate: rate)
                        let expected = 0.4 / Float(channels).squareRoot()
                        XCTAssertEqual(both[0], expected, accuracy: 0.02, "\(channels), \(active), \(rate)")
                        XCTAssertEqual(both[0], both[1])
                    }
                }
            }
        }
    }

    /// With one channel for viewers the right side counts as much as the left.
    func testMonoContainsBothSides() throws {
        let encoder = try OpusEncoder(channels: 1)
        var blocks: [LiveAudioMixer.Block] = []
        for index in 0..<10 {
            var samples = [Float](repeating: 0, count: 1920)
            for frame in 0..<960 {
                let angle = 2 * Double.pi * 440 * Double(index * 960 + frame) / 48_000
                samples[2 * frame + 1] = Float(0.4 * sin(angle))
            }
            blocks.append(.init(position: Int64(index * 960), samples: samples))
        }
        let (decoded, _) = try decode(blocks.compactMap(encoder.encode).map(\.data), channels: 1)
        XCTAssertEqual(level(decoded[4800..<9000], 440), 0.2, accuracy: 0.03)
    }

    func testWhatCannotBeConvertedIsSilence() {
        let mixer = LiveAudioMixer(gains: [.systemAudio: 1, .microphone: 1], startingAt: time(0))
        tone(440, from: 0, to: 9600, track: .systemAudio, into: mixer)
        for (id, channels, rate) in [(kAudioFormatLinearPCM, 2, 0.0), (kAudioFormatMPEG4AAC, 2, 48_000),
                                     (kAudioFormatLinearPCM, 0, 48_000), (kAudioFormatLinearPCM, 300, 48_000)] {
            var description: CMAudioFormatDescription?, sample: CMSampleBuffer?
            var format = AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: id, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
                mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
            CMAudioFormatDescriptionCreate(
                allocator: nil, asbd: &format, layoutSize: 0, layout: nil, magicCookieSize: 0,
                magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
            guard let description else { continue }
            CMSampleBufferCreate(
                allocator: nil, dataBuffer: CMBlockBuffer.copying(Data(count: max(4 * channels, 4) * 960)), dataReady: true,
                makeDataReadyCallback: nil, refcon: nil, formatDescription: description, sampleCount: 960,
                sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 0, sampleSizeArray: nil,
                sampleBufferOut: &sample)
            if let sample { mixer.append(sample, track: .microphone, capturedAt: time(0)) }
        }
        XCTAssertEqual(level(mix(mixer, until: 9600).left[2400..<7200], 440), 0.4, accuracy: 0.005)
    }

    func testLateAndEarlyBlocks() {
        let mixer = LiveAudioMixer(gains: [.systemAudio: 1], startingAt: time(0))
        // Due 60 ms after their end, not before.
        XCTAssertTrue(mixer.blocks(until: time(960 + 2879)).isEmpty)
        XCTAssertEqual(mixer.blocks(until: time(960 + 2880)).map(\.position), [0])
        // Too late for the first block; must not end up a round later in the ring.
        tone(440, from: 0, to: 960, track: .systemAudio, into: mixer)
        XCTAssertTrue(mix(mixer, until: 40_000).left.allSatisfy { $0 == 0 })
        XCTAssertTrue(mix(mixer, until: 80_000).left.allSatisfy { $0 == 0 })
        // After a long sleep it carries on from now.
        XCTAssertTrue(mixer.blocks(until: time(9_600_000)).isEmpty)
        let positions: [Int64] = mixer.blocks(until: time(9_600_960)).map { Int64($0.position) }
        XCTAssertEqual(positions, [9_597_120])
    }

    func testABlockWaitsOnlyForMissingTracks() {
        let mixer = LiveAudioMixer(gains: [.systemAudio: 1, .microphone: 1], startingAt: time(0))
        tone(440, from: 0, to: 1920, track: .systemAudio, into: mixer)
        XCTAssertTrue(mixer.blocks(until: time(1920)).isEmpty, "the microphone may still come")
        tone(440, from: 0, to: 960, track: .microphone, into: mixer)
        XCTAssertEqual(mixer.blocks(until: time(1920)).map(\.position), [0])
        XCTAssertEqual(mixer.blocks(until: time(1920 + 2880)).map(\.position), [960], "it did not")
    }

    func testNothingSurvivesARestart() {
        let mixer = LiveAudioMixer(gains: [.systemAudio: 1], startingAt: time(0))
        tone(440, from: 0, to: 9600, track: .systemAudio, into: mixer)
        mixer.restart(at: time(4800))
        let (first, left) = mix(mixer, until: 14_400)
        XCTAssertEqual(first, 4800)
        XCTAssertTrue(left.allSatisfy { $0 == 0 })
    }

    /// Encodes a tone that sets in at a known time, and looks where it comes out.
    func testOpusTimestampsNameWhatIsHeard() throws {
        for channels in [1, 2] {
            let mixer = LiveAudioMixer(gains: [.systemAudio: 1], startingAt: time(0))
            tone(1000, from: 24_000, to: 48_000, track: .systemAudio, into: mixer)
            let encoder = try OpusEncoder(channels: channels)
            let packets = mixer.blocks(until: time(48_000 + 2880)).compactMap(encoder.encode)
            XCTAssertEqual(packets.count, 50)
            let (decoded, trimmed) = try decode(packets.map(\.data), channels: channels)
            // 60 ms on, it has settled.
            XCTAssertEqual(level(decoded[28_800..<33_600], 1000), 0.4, accuracy: 0.03)
            let onset = decoded.firstIndex { abs($0) > 0.1 }! + trimmed + Int(packets[0].position)
            XCTAssertEqual(Double(onset), 24_000, accuracy: 240, "\(channels) channels")
            let bitrate = Double(packets.dropFirst(26).reduce(0) { $0 + $1.data.count } * 8) / 0.48
            XCTAssertLessThan(bitrate, Double(OpusEncoder.bitrate(channels: channels)) * 1.2)
        }
    }

    /// A browser plays 20 ms for every packet. This decoder cuts a little off the first one.
    private func decode(_ packets: [Data], channels: Int) throws -> ([Float], trimmed: Int) {
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0, mReserved: 0)
        let opus = AVAudioFormat(streamDescription: &description)!
        let pcm = AVAudioFormat(standardFormatWithSampleRate: 48_000,
                                channels: AVAudioChannelCount(channels))!
        let converter = AVAudioConverter(from: opus, to: pcm)!
        var result: [Float] = [], trimmed = 0
        for (index, packet) in packets.enumerated() {
            let input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: 1500)
            packet.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
            input.byteLength = UInt32(packet.count)
            input.packetCount = 1
            input.packetDescriptions![0] = AudioStreamPacketDescription(
                mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
            let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 5760)!
            nonisolated(unsafe) var next: AVAudioCompressedBuffer? = input
            converter.convert(to: output, error: nil) { _, state in
                defer { next = nil }
                state.pointee = next == nil ? .noDataNow : .haveData
                return next
            }
            result += UnsafeBufferPointer(start: output.floatChannelData![0],
                                          count: Int(output.frameLength))
            if index == 0 { trimmed = 960 - result.count }
        }
        XCTAssertEqual(result.count + trimmed, packets.count * 960)
        return (result, trimmed)
    }
}
