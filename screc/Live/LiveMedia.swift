import CoreMedia
import Foundation

/// What a recording gives a stream to start from.
struct LiveFormat: Sendable {
    var fps: Int
    /// The recording's; the stream never goes above it.
    var bitrate: Int
    /// The recording's audio tracks with their level, empty for none.
    var gains: [FootageTrack: Float]
    var audioChannels: Int
}

/// Turns what the tap sees into encoded picture and sound. Exists only while
/// somebody watches.
///
/// The capture queue only drops things off here; the work happens on this object's
/// own queue and the encoder's.
final class LiveMedia: CaptureTap, @unchecked Sendable {
    enum Output: Sendable {
        case picture(LivePicture)
        case sound(OpusEncoder.Packet)
        case paused, resumed, ended
        /// The encoder could not be set up.
        case failed(String)
    }

    private let format: LiveFormat
    private let onOutput: @Sendable (Output) -> Void
    private let queue = DispatchQueue(label: "app.screc.live.media", qos: .userInteractive)

    private let lock = NSLock()
    /// The newest frame not yet passed on. Only ever one, however busy the queue is.
    private var latest: (pixels: CVPixelBuffer, time: CMTime)?

    // MARK: Confined to `queue`
    private var encoder: LiveVideoEncoder?
    private var bitrate: Int
    private var mixer: LiveAudioMixer?
    private var opus: OpusEncoder?
    private var soundTimer: DispatchSourceTimer?
    private var isPaused = false
    private var isStopped = false

    /// `onOutput` is called on several queues; pictures and sounds each stay in order.
    init(format: LiveFormat, onOutput: @escaping @Sendable (Output) -> Void) {
        self.format = format
        self.onOutput = onOutput
        bitrate = format.bitrate
        queue.async { [self] in startSound() }
    }

    // MARK: From the session

    func requestKeyframe() { queue.async { [self] in encoder?.requestKeyframe() } }

    func setBitrate(_ bitrate: Int) {
        queue.async { [self] in
            self.bitrate = bitrate
            encoder?.setBitrate(bitrate)
        }
    }

    func stop() {
        lock.withLock { latest = nil }
        queue.async { [self] in
            isStopped = true
            soundTimer?.cancel()
            soundTimer = nil
            encoder?.stop()
            encoder = nil
        }
    }

    // MARK: From the capture queue

    func frame(_ pixels: CVPixelBuffer, capturedAt time: CMTime) {
        lock.withLock { latest = (pixels, time) }
        queue.async { [self] in encodeLatest() }
    }

    func audio(_ sample: CMSampleBuffer, track: FootageTrack, capturedAt time: CMTime) {
        nonisolated(unsafe) let sample = sample
        queue.async { [self] in
            guard !isPaused else { return }
            mixer?.append(sample, track: track, capturedAt: time)
            sendSound()
        }
    }

    func paused() {
        lock.withLock { latest = nil }
        queue.async { [self] in
            isPaused = true
            encoder?.pause()
            onOutput(.paused)
        }
    }

    func resumed() {
        queue.async { [self] in
            isPaused = false
            mixer?.restart(at: Self.now)
            onOutput(.resumed)
        }
    }

    func ended() {
        stop()
        onOutput(.ended)
    }

    // MARK: On `queue`

    private static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    private func encodeLatest() {
        let frame = lock.withLock {
            defer { latest = nil }
            return latest
        }
        guard !isStopped, let frame else { return }
        if encoder == nil {
            do {
                encoder = try LiveVideoEncoder(
                    width: CVPixelBufferGetWidth(frame.pixels),
                    height: CVPixelBufferGetHeight(frame.pixels),
                    fps: format.fps, bitrate: bitrate,
                    onPicture: { [onOutput] in onOutput(.picture($0)) })
                encoder?.start()
            } catch {
                isStopped = true
                onOutput(.failed(error.localizedDescription))
                return
            }
        }
        encoder?.encode(frame.pixels, at: frame.time)
    }

    private func startSound() {
        guard !format.gains.isEmpty, !isStopped else { return }
        guard let opus = try? OpusEncoder(channels: format.audioChannels) else {
            Log.live.error("no Opus encoder: streaming without sound")
            return
        }
        self.opus = opus
        mixer = LiveAudioMixer(gains: format.gains, startingAt: Self.now)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.sendSound() }
        timer.resume()
        soundTimer = timer
    }

    private func sendSound() {
        guard !isPaused, let mixer, let opus else { return }
        for block in mixer.blocks(until: Self.now) {
            if let packet = opus.encode(block) { onOutput(.sound(packet)) }
        }
    }
}
