#if DEBUG
import AVFoundation

/// Stand-in for ScreenCaptureKit in debug mode, built so that a recording can
/// be checked by machine. Every frame carries its number as a row of black and
/// white blocks along the top (most significant bit first) above a band of
/// noise that keeps the encoder at its target bitrate. Each audio track is an
/// uninterrupted sine tone. A lost, repeated or shifted frame shows up in the
/// numbers, a lost audio packet as a phase jump.
///
/// Buffers look like the real thing: BGRA frames and 48 kHz non-interleaved
/// float audio, stamped with the host clock.
final class SyntheticSource: @unchecked Sendable {
    static let counterBits = 20

    private let width: Int, height: Int, fps: Int
    private let tones: [(track: FootageTrack, frequency: Double)]
    private let frameLimit: Int?
    private let queue: DispatchQueue
    private let onFrame: (CVPixelBuffer, CMTime) -> Void
    private let onAudio: (CMSampleBuffer, FootageTrack) -> Void
    /// Moves for so many frames, then stands still for so many, over and over: like a
    /// screen somebody works on.
    var rhythm: (moving: Int, still: Int)?
    private var ticker: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var origin = CMTime.zero
    private var frame = 0
    private var audioPosition = 0

    /// After `frameLimit` frames the picture stands still, which like a real screen
    /// means that no more arrive. The sound goes on.
    init(width: Int, height: Int, fps: Int,
         tones: [(FootageTrack, Double)], frameLimit: Int? = nil, queue: DispatchQueue,
         onFrame: @escaping (CVPixelBuffer, CMTime) -> Void,
         onAudio: @escaping (CMSampleBuffer, FootageTrack) -> Void) {
        self.width = width
        self.height = height
        self.fps = fps
        self.tones = tones
        self.frameLimit = frameLimit
        self.queue = queue
        self.onFrame = onFrame
        self.onAudio = onAudio
    }

    func start() {
        queue.async { [self] in
            origin = CMClockGetTime(CMClockGetHostTimeClock())
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 1.0 / Double(fps), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            ticker = timer
        }
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
    }

    private func tick() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let isStill = rhythm.map { frame % ($0.moving + $0.still) >= $0.moving } ?? false
        if !isStill, frame < frameLimit ?? .max,
           let pixels = Self.makeFrame(number: frame, width: width, height: height, pool: &pool) {
            onFrame(pixels, now)
        }
        frame += 1
        // 20 ms buffers, as many as are due.
        let elapsed = CMTimeSubtract(now, origin).seconds
        while Double(audioPosition + 960) / 48_000 <= elapsed {
            let time = CMTimeAdd(origin, CMTime(value: CMTimeValue(audioPosition), timescale: 48_000))
            for tone in tones {
                if let sample = Self.makeTone(frequency: tone.frequency, position: audioPosition,
                                              count: 960, at: time) {
                    onAudio(sample, tone.track)
                }
            }
            audioPosition += 960
        }
    }

    static func makeFrame(number: Int, width: Int, height: Int,
                          pool: inout CVPixelBufferPool?) -> CVPixelBuffer? {
        if pool == nil {
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ] as CFDictionary, &pool)
        }
        var buffer: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let buffer
        else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bottom = height / 2, noiseRows = height / 8
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            if y < height / 4 {
                for x in 0..<width {
                    let bit = counterBits - 1 - x * counterBits / width
                    row[x] = (number >> bit) & 1 == 1 ? 0xFFFF_FFFF : 0xFF00_0000
                }
            } else if y >= bottom, y < bottom + noiseRows {
                arc4random_buf(row, width * 4)
            } else {
                var black: UInt32 = 0xFF00_0000
                memset_pattern4(row, &black, width * 4)
            }
        }
        return buffer
    }

    /// Reads the number back, also from a decoded or scaled frame.
    static func number(in pixels: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let width = CVPixelBufferGetWidth(pixels), y = CVPixelBufferGetHeight(pixels) / 12
        let row = CVPixelBufferGetBaseAddress(pixels)!
            .advanced(by: y * CVPixelBufferGetBytesPerRow(pixels)).assumingMemoryBound(to: UInt8.self)
        return (0..<counterBits).reduce(0) { value, bit in
            value << 1 | (row[(bit * 2 + 1) * width / (counterBits * 2) * 4 + 1] > 127 ? 1 : 0)
        }
    }

    static func makeTone(frequency: Double, position: Int, count: Int, at time: CMTime,
                         sampleRate: Double = 48_000) -> CMSampleBuffer? {
        var samples = (0..<count).map {
            Float(0.4 * sin(2 * .pi * frequency * Double(position + $0) / sampleRate))
        }
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
                | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
            magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        guard let format, let block = CMBlockBuffer.copying(Data(bytes: &samples, count: count * 4))
        else { return nil }
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: count,
            presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &buffer)
        return buffer
    }
}
#endif
