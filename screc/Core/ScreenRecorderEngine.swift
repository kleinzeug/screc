import AVFoundation
import AppKit
import QuartzCore
@preconcurrency import ScreenCaptureKit

enum CaptureTarget {
    case window(SCWindow)
    case display(SCDisplay)
    /// Rect is display-local, top-left origin, in points — the
    /// `SCStreamConfiguration.sourceRect` convention.
    case region(SCDisplay, CGRect)
    /// "Record specific window": the window is composited ALONE onto its
    /// display (overlapping windows never appear) and `sourceRect` crops the
    /// remembered sub-area. A display-style filter is required because
    /// window-style filters ignore `sourceRect`, and it also survives the
    /// window closing (the stream keeps running; we pause appends instead).
    case pinned(SCWindow, SCDisplay, CGRect)
    /// Debug mode: no ScreenCaptureKit at all — generated frames and tones at
    /// this size, so the whole encode/stats/convert path can be exercised
    /// without the screen-recording permission. Size is in points.
    case synthetic(CGSize)
}

/// ScreenCaptureKit → live encoder. ScreenCaptureKit downscales on the GPU to
/// the preset's output size and VideoToolbox hardware-encodes at the preset's
/// bitrate while recording. The encoded footage goes into chunk files
/// (`FootageRecorder`); clips are cut out of those — while recording, or at
/// the end — by copying samples, never by re-encoding.
/// This class is the clock: it turns capture timestamps into the recording's
/// own timeline, on which pauses do not exist.
/// The preset resolution is a MAXIMUM: content whose native pixel size is
/// smaller records at exactly its native size (never upscaled).
///
/// Threading: SCK delivers samples on `sampleQueue`; the heartbeat and stats
/// timers run there too, so everything below the "sampleQueue-confined" marker
/// is queue-confined, including the `FootageRecorder`.
/// `@unchecked Sendable` is backed by that discipline.
final class ScreenRecorderEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {

    var onStatsUpdate: (@MainActor @Sendable (RecordingStats) -> Void)?
    /// Fired when the recording cannot go on: the system ended the stream
    /// (recorded window closed in window mode, user stopped via the system's
    /// capture indicator, display gone), the encoder failed, or the disk is
    /// about to be full.
    var onAutoStop: (@MainActor @Sendable (Error) -> Void)?

    private let target: CaptureTarget
    private let config: RecordingConfig
    private let session: FootageSession
    /// The kind of thing recorded; without one, a ring goes on with no other.
    private let mode: String?
    private let byAgent: Bool
    private let wantsAudio: Bool
    private let showsCursor: Bool
    /// Microphone rides the same SCStream (SCK captures it natively on
    /// macOS 15) and lands in a SEPARATE track; AppState mixes it down after
    /// stop. True only with the feature enabled AND the permission granted.
    let capturesMic: Bool
    private let micDeviceID: String
    /// Input visualization, drawn into each frame rather than onto the screen
    /// (an on-screen overlay would be visible to the user, and a hidden one
    /// would not be captured at all).
    private let overlay: InputOverlaySource?

    private var fps: Int { config.maxFPS }
    /// Whether a system-audio track is being written (mix-down needs to know
    /// which tracks exist and in what order).
    var capturesSystemAudio: Bool { wantsAudio }

    /// Pixel size of the recording; set before `start` returns.
    private(set) var outputSize: (width: Int, height: Int)?

    /// Whether windows screc opens during the recording stay out of it; set
    /// before `start` returns. The window modes record nothing but the window.
    private(set) var ownWindowsExcluded = true

    /// What later ring recordings must have in common with this one, and the
    /// earlier one this goes on with; set before `start` returns.
    private(set) var ringKind: RingKind?
    private(set) var earlier: ParkedFootage.Taken?

    private let sampleQueue = DispatchQueue(label: "com.holzschneider.screc.capture")

    private var stream: SCStream?
    private var streamConfig: SCStreamConfiguration?

    // MARK: sampleQueue-confined state
    private var recorder: FootageRecorder?
    /// Capture time of the first frame — zero on the recording's timeline.
    private var origin: CMTime?
    /// Set when the recording ends; nothing captured later counts.
    private var stoppedAt: CMTime?
    /// Total paused time, subtracted from every capture time so pauses become
    /// clean cuts instead of frozen segments.
    private var pauseOffset = CMTime.zero
    /// Where on the timeline this recording begins: behind the one it goes on
    /// with, or at zero.
    private var base = CMTime.zero
    private var pausedSince: CMTime?
    /// End of the last pause. Buffers captured during it can still arrive.
    private var resumedAt = CMTime.negativeInfinity
    /// The last frame as recorded, for idle gaps and for ending a clip while
    /// nothing on screen changes.
    private var lastFrame: CVPixelBuffer?
    private var lastArrivalTime: CFTimeInterval = 0
    private var framesSinceTick = 0
    private var framesDropped = 0
    private var heartbeat: DispatchSourceTimer?
    private var statsTicker: DispatchSourceTimer?
    /// Global AppKit rect the captured frame covers — the mapping the overlay
    /// is drawn through. Follows the window in the modes that track one.
    private var overlayArea: CGRect = .zero
    /// The last frame as delivered, BEFORE decorations were drawn on it.
    /// Idle frames are re-composited from this, so a click ring can appear
    /// (and fade) on a screen that is not otherwise changing.
    private var lastCleanBuffer: CVPixelBuffer?
    /// True while the previous frame still carried decorations, so the
    /// frame that clears them is emitted too rather than leaving them frozen.
    private var overlayWasDrawing = false
    /// Live streaming and agents looking on. Never affects the recording.
    private var taps = CaptureTaps()
    #if DEBUG
    private var synthetic: SyntheticSource?
    /// Debug mode's screen stops changing after this many frames. Set before `start`.
    var syntheticFrameLimit: Int?
    var syntheticRhythm: (moving: Int, still: Int)?
    #endif

    /// Space a recording leaves free on the disk beyond what turning its
    /// footage into a movie takes.
    static let diskReserve: Int64 = 64 * 1_048_576

    @MainActor
    init(target: CaptureTarget, config: RecordingConfig, session: FootageSession,
         mode: String? = nil, byAgent: Bool = false, overlay: InputOverlaySource? = nil, overlayArea: CGRect = .zero) {
        self.target = target
        self.config = config
        self.session = session
        self.mode = mode
        self.byAgent = byAgent
        self.overlay = overlay
        self.overlayArea = overlayArea
        let isSynthetic = if case .synthetic = target { true } else { false }
        let tracks = Self.soundTracks(for: config, isSynthetic: isSynthetic)
        self.wantsAudio = tracks.contains(.systemAudio)
        // With cursor doubling on, the overlay draws the (magnified) cursor;
        // letting SCK draw the real one too would show two pointers.
        self.showsCursor = Prefs.showsCursor && !Prefs.doubleCursorSize
        self.capturesMic = tracks.contains(.microphone)
        if config.format != .gif, Prefs.micEnabled, !capturesMic {
            Log.engine.notice("mic enabled but permission not granted — recording without it")
        }
        self.micDeviceID = Prefs.micDeviceID
        super.init()
    }

    // MARK: - Lifecycle

    func start() async throws {
        if case .synthetic(let points) = target {
            try startSynthetic(points: points)
            return
        }
        let filter = try await makeFilter()
        let contentPoints: CGSize
        switch target {
        case .region(_, let rect), .pinned(_, _, let rect):
            contentPoints = rect.size
        case .window, .display:
            contentPoints = filter.contentRect.size
        case .synthetic(let size):
            contentPoints = size
        }
        let (width, height) = Self.outputPixelSize(
            contentPoints: contentPoints,
            scale: CGFloat(filter.pointPixelScale),
            maxWidth: config.maxWidth,
            maxHeight: config.maxHeight)

        let streamConfig = SCStreamConfiguration()
        streamConfig.width = width
        streamConfig.height = height
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        streamConfig.queueDepth = 5
        streamConfig.showsCursor = showsCursor
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.scalesToFit = true
        switch target {
        case .window:
            streamConfig.ignoreShadowsSingleWindow = true
        case .region(_, let rect), .pinned(_, _, let rect):
            streamConfig.sourceRect = rect
        case .display, .synthetic:
            break
        }
        if wantsAudio {
            streamConfig.capturesAudio = true
            streamConfig.excludesCurrentProcessAudio = true
            streamConfig.sampleRate = 48_000
            // Match the writer's channel layout so no downmix is needed.
            streamConfig.channelCount = config.audioChannels == 1 ? 1 : 2
        }
        if capturesMic {
            streamConfig.captureMicrophone = true
            if !micDeviceID.isEmpty {
                streamConfig.microphoneCaptureDeviceID = micDeviceID
            }
        }

        try makeRecorder(width: width, height: height)

        self.streamConfig = streamConfig
        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        if wantsAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
        }
        if capturesMic {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: sampleQueue)
        }
        self.stream = stream
        try await stream.startCapture()
        startTimers()
    }

    private func makeRecorder(width: Int, height: Int) throws {
        ParkedFootage.makeRoom(for: Self.diskReserve * 2 + 2 * config.ringBytes, in: session.storage,
                               free: { [session] in Self.freeSpace(at: session.directory) })
        guard Self.freeSpace(at: session.directory) ?? .max > Self.diskReserve * 2 else {
            throw ScrecError.diskFull
        }
        var tracks: [FootageRecorder.AudioTrack] = []
        let channels = config.audioChannels == 1 ? 1 : 2
        if wantsAudio {
            tracks.append(.init(track: .systemAudio, channels: channels,
                                bitrate: config.audioBitrateKbps * 1000))
        }
        if capturesMic {
            // Intermediate voice track (mono AAC); the mix-down after the
            // clip is cut decodes it again, applies the gain slider, and
            // folds it into the system-audio track.
            tracks.append(.init(track: .microphone, channels: 1, bitrate: 96_000))
        }
        outputSize = (width, height)
        if config.ringSeconds > 0, let mode {
            let kind = RingKind(config: config, mode: mode, width: width, height: height,
                                sound: tracks.map(\.track.rawValue), byAgent: byAgent)
            ringKind = kind
            earlier = ParkedFootage.take(kind, in: session.storage)
        }
        let recorder = try FootageRecorder(
            width: width, height: height, config: config, audio: tracks,
            directory: session.directory, queue: sampleQueue,
            continuing: earlier?.footage, onEarlierSpent: { [earlier] in earlier?.spend() },
            onFailure: { [weak self] error in
                guard let self else { return }
                let full = (error as NSError).isDiskFull
                self.reportAutoStop(full ? ScrecError.diskFull : error)
            })
        sampleQueue.sync {
            self.recorder = recorder
            base = recorder.start
        }
        if !recorder.isContinuing, let unusable = earlier {
            unusable.spend()
            unusable.finish()
            earlier = nil
        }
    }

    struct Result {
        /// What no save has covered yet; nil if that is nothing.
        var rest: Clip?
        /// The rest goes on with the earlier recording, and takes its place.
        var isContinuing = false
        /// The whole recording's, pauses excluded, so callers can discard
        /// too-short takes.
        var duration: TimeInterval
        /// Set if encoding or writing broke off before the end.
        var failure: Error?
        /// Tracks that broke off or have a noticeable stretch missing.
        var incompleteSound: Set<FootageTrack> = []
    }

    /// Stops capture. Saves requested before this have been handed over when
    /// it returns.
    func stop() async throws -> Result {
        // The recording ends now, not once the stream has wound down — but
        // audio captured up to now is still on its way.
        sampleQueue.sync { endTimeline() }
        // Swallow "already stopped" — the auto-stop path arrives here after
        // the system has torn the stream down.
        if let stream {
            try? await stream.stopCapture()
        }
        let result: Result? = sampleQueue.sync {
            #if DEBUG
            synthetic?.stop()
            synthetic = nil
            #endif
            defer { recorder = nil }
            guard let recorder, recorder.lastFrameTime != nil, let end = timelineNow
            else { return nil }
            let rest = recorder.finish(at: end)
            return Result(rest: rest, isContinuing: recorder.isContinuing,
                          duration: CMTimeSubtract(end, base).seconds, failure: recorder.failure,
                          incompleteSound: recorder.incompleteSound)
        }
        // Saves are handed over through the main queue; let those land first.
        await withCheckedContinuation { done in
            DispatchQueue.main.async { done.resume() }
        }
        guard let result else { throw ScrecError.nothingCaptured }
        return result
    }

    /// Nothing captured from now on counts, whoever ended the recording and
    /// however long it takes until `stop` is called.
    private func endTimeline() {
        guard stoppedAt == nil else { return }
        stoppedAt = pausedSince ?? Self.hostNow
        taps.end()
        heartbeat?.cancel()
        heartbeat = nil
        statsTicker?.cancel()
        statsTicker = nil
    }

    /// Seconds of the earlier recording that are in the ring from the start.
    var bufferedAtStart: TimeInterval {
        min(earlier?.duration ?? 0, TimeInterval(config.ringSeconds))
    }

    /// The recording this one goes on with is gone, so its footage has to go too.
    func forgetEarlier() {
        sampleQueue.async { [self] in recorder?.forgetEarlier() }
    }

    // MARK: - Save and continue

    /// Cuts a clip that ends now, while recording goes on. `handler` runs on
    /// the main actor, in the order of the requests; nil means there was
    /// nothing (new) to save.
    @MainActor
    func requestClip(_ handler: @escaping @MainActor @Sendable (Clip?) -> Void) {
        let deliver: @Sendable (Clip?) -> Void = { clip in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { handler(clip) }
            }
        }
        sampleQueue.async { [self] in
            guard let recorder, stoppedAt == nil, let now = timelineNow else {
                deliver(nil)
                return
            }
            recorder.requestClip(deliver)
            if pausedSince != nil {
                recorder.cutNow(at: now)
            } else {
                // The clip ends where the next frame begins. If the screen is
                // idle there is none, so repeat the last one.
                sampleQueue.asyncAfter(deadline: .now() + 0.1) { [self] in
                    guard recorder.isWaitingForCut, stoppedAt == nil, let now = timelineNow
                    else { return }
                    if pausedSince != nil {
                        recorder.cutNow(at: now)
                    } else if let lastFrame {
                        _ = recorder.appendFrame(lastFrame, at: now)
                    }
                }
            }
        }
    }

    // MARK: - Live control (pinned mode & follow-focus)

    /// Follow-focus (window mode only): retarget the live stream to another
    /// window. Output size stays fixed; SCK letterboxes via `scalesToFit`.
    /// Called synchronously from the main actor; SCK synchronizes internally.
    func switchToWindow(_ window: SCWindow) {
        guard case .window = target, let stream else { return }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        stream.updateContentFilter(filter) { error in
            if let error {
                Log.engine.error("switchToWindow failed: \(error.localizedDescription)")
            }
        }
    }

    /// Pinned mode: the window moved/resized on the same display — track the
    /// sub-area by moving `sourceRect`.
    func updatePinnedGeometry(sourceRect: CGRect) {
        guard case .pinned = target, let stream, let config = streamConfig else { return }
        config.sourceRect = sourceRect
        stream.updateConfiguration(config) { error in
            if let error {
                Log.engine.error("sourceRect update failed: \(error.localizedDescription)")
            }
        }
    }

    /// Pinned mode: the window returned (possibly as a NEW window of a
    /// restarted process) or moved to another display.
    func retarget(window: SCWindow, display: SCDisplay, sourceRect: CGRect) {
        guard case .pinned = target, let stream, let config = streamConfig else { return }
        let filter = SCContentFilter(display: display, including: [window])
        stream.updateContentFilter(filter) { error in
            if let error {
                Log.engine.error("retarget filter failed: \(error.localizedDescription)")
            }
        }
        config.sourceRect = sourceRect
        stream.updateConfiguration(config) { error in
            if let error {
                Log.engine.error("retarget config failed: \(error.localizedDescription)")
            }
        }
    }

    /// Pinned mode: window vanished — halt appends. The stream keeps running;
    /// the pause becomes a clean cut on the timeline.
    func pause() {
        sampleQueue.async { [self] in
            guard pausedSince == nil, stoppedAt == nil else { return }
            pausedSince = Self.hostNow
            taps.pause()
        }
    }

    func resume() {
        sampleQueue.async { [self] in
            guard let since = pausedSince, stoppedAt == nil else { return }
            let now = Self.hostNow
            // Before the first frame there is no timeline to cut.
            if origin != nil {
                pauseOffset = CMTimeAdd(pauseOffset, CMTimeSubtract(now, since))
            }
            pausedSince = nil
            resumedAt = now
            recorder?.markDiscontinuity()
            taps.resume(at: now)
        }
    }

    // MARK: - Watching along

    /// `tap` gets the current picture at once, or on resuming if paused.
    func attach(_ tap: any CaptureTap) {
        sampleQueue.async { [self] in taps.attach(tap, at: Self.hostNow) }
    }

    /// Calls already on their way may still arrive.
    func detach(_ tap: any CaptureTap) {
        sampleQueue.async { [self] in taps.detach(tap) }
    }

    /// The picture as recorded right now, overlay included, with a number that rises
    /// with every change; nil while paused. Must not be modified. Not to be called by
    /// a tap from within its own callbacks.
    func currentFrame() -> (CVPixelBuffer, Int)? {
        sampleQueue.sync { taps.currentFrame.map { ($0.pixels, $0.number) } }
    }

    // MARK: - Timeline (sampleQueue)

    private static var hostNow: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    /// Capture time → the recording's timeline. ScreenCaptureKit stamps its
    /// buffers with the host clock.
    private func timeline(_ time: CMTime) -> CMTime? {
        origin.map { CMTimeAdd(CMTimeSubtract(CMTimeSubtract(time, $0), pauseOffset), base) }
    }

    /// Now, or where the recording is paused or was stopped.
    private var timelineNow: CMTime? {
        timeline(stoppedAt ?? pausedSince ?? Self.hostNow)
            .map { CMTimeConvertScale($0, timescale: VideoClock.timescale, method: .default) }
    }

    /// Was this captured while the recording was running? Buffers arrive
    /// late, so the time they carry decides, not the state right now.
    private func isRecorded(_ time: CMTime) -> Bool {
        if let limit = stoppedAt ?? pausedSince, time >= limit { return false }
        return time >= resumedAt
    }

    // MARK: - Synthetic capture (debug mode)

    /// Feeds generated frames and tones through the same path as a real
    /// stream, so everything downstream — timeline, encoding, cutting, live
    /// stats, GIF conversion — behaves exactly as in a real recording.
    private func startSynthetic(points: CGSize) throws {
        #if DEBUG
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let (width, height) = Self.outputPixelSize(
            contentPoints: points, scale: scale,
            maxWidth: config.maxWidth, maxHeight: config.maxHeight)
        try makeRecorder(width: width, height: height)
        let source = SyntheticSource(
            width: width, height: height, fps: fps,
            tones: (wantsAudio ? [(.systemAudio, 440)] : [])
                + (capturesMic ? [(.microphone, 1000)] : []),
            frameLimit: syntheticFrameLimit, queue: sampleQueue,
            onFrame: { [weak self] in self?.ingestFrame($0, capturedAt: $1) },
            onAudio: { [weak self] in self?.ingestAudio($0, track: $1) })
        source.rhythm = syntheticRhythm
        sampleQueue.sync { synthetic = source }
        source.start()
        startTimers()
        #else
        throw ScrecError.writerFailed("synthetic capture is a debug feature")
        #endif
    }

    // MARK: - Setup helpers

    private func makeFilter() async throws -> SCContentFilter {
        switch target {
        case .window(let window):
            // Follows the window across Spaces and displays.
            return SCContentFilter(desktopIndependentWindow: window)
        case .pinned(let window, let display, _):
            return SCContentFilter(display: display, including: [window])
        case .synthetic:
            throw ScrecError.writerFailed("synthetic target has no filter")
        case .display(let display), .region(let display, _):
            let own = try await CaptureAnchorWindow.ownApplications()
            ownWindowsExcluded = own.isComplete
            if !own.isComplete {
                Log.engine.error("screc is not listed: its own windows would be recorded")
            }
            return SCContentFilter(display: display,
                                   excludingApplications: own.apps,
                                   exceptingWindows: [])
        }
    }

    /// The captured area moved (window modes track their window).
    func updateOverlayArea(_ rect: CGRect) {
        sampleQueue.async { [self] in overlayArea = rect }
    }

    /// See OutputSizing.pixelSize — extracted so the unit tests can compile
    /// the math without the ScreenCaptureKit dependency chain.
    /// What a recording has with the settings as they are now.
    static func soundTracks(for config: RecordingConfig,
                            isSynthetic: Bool = Prefs.debugMode) -> [FootageTrack] {
        guard config.format != .gif else { return [] }
        var tracks: [FootageTrack] = []
        if config.audioBitrateKbps > 0, Prefs.captureSystemAudio { tracks.append(.systemAudio) }
        // Debug mode never opens the microphone; it generates a tone.
        if Prefs.micEnabled,
           isSynthetic || AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            tracks.append(.microphone)
        }
        return tracks
    }

    static func outputPixelSize(contentPoints: CGSize, scale: CGFloat,
                                maxWidth: Int?, maxHeight: Int?) -> (Int, Int) {
        OutputSizing.pixelSize(contentPoints: contentPoints, scale: scale,
                               maxWidth: maxWidth, maxHeight: maxHeight)
    }

    private func startTimers() {
        sampleQueue.async { [self] in
            let hb = DispatchSource.makeTimerSource(queue: sampleQueue)
            // With input visualization on, idle frames carry the animation, so
            // the heartbeat runs at the capture rate instead of once a second.
            let interval = overlay != nil ? 1.0 / Double(fps) : 1.0
            hb.schedule(deadline: .now() + interval, repeating: interval)
            hb.setEventHandler { [weak self] in self?.heartbeatTick() }
            hb.resume()
            heartbeat = hb

            let st = DispatchSource.makeTimerSource(queue: sampleQueue)
            st.schedule(deadline: .now() + 1, repeating: 1)
            st.setEventHandler { [weak self] in self?.statsTick() }
            st.resume()
            statsTicker = st
        }
    }

    // MARK: - Sample handling (sampleQueue)

    nonisolated func stream(_ stream: SCStream,
                            didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            // SCK marks idle/blank frames; only .complete carries new content.
            guard let attachments = (CMSampleBufferGetSampleAttachmentsArray(
                    sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let statusValue = attachments[.status] as? Int,
                  SCFrameStatus(rawValue: statusValue) == .complete,
                  let pixels = CMSampleBufferGetImageBuffer(sampleBuffer)
            else { return }
            ingestFrame(pixels, capturedAt: sampleBuffer.presentationTimeStamp)
        case .audio: ingestAudio(sampleBuffer, track: .systemAudio)
        case .microphone: ingestAudio(sampleBuffer, track: .microphone)
        default: break
        }
    }

    private func ingestFrame(_ pixels: CVPixelBuffer, capturedAt time: CMTime) {
        guard recorder != nil, isRecorded(time) else { return }
        if origin == nil { origin = time }
        if let overlay {
            // Keep a pristine copy first: idle frames re-composite from it, so
            // decorations can appear and fade on an otherwise static screen.
            retainCleanCopy(of: pixels)
            let state = overlay.snapshot()
            InputOverlayCompositor.composite(state, area: overlayArea, into: pixels)
            // A click can be over before the heartbeat ever sees it.
            overlayWasDrawing = state.hasContent
        }
        // Also when the frame is not recorded: one racing a just-appended
        // heartbeat copy can arrive marginally in the past, but it is still
        // the newest content for the next heartbeat.
        lastFrame = pixels
        lastArrivalTime = CACurrentMediaTime()
        taps.frame(pixels, at: time)
        record(pixels, capturedAt: time, isCaptured: true)
    }

    private func record(_ pixels: CVPixelBuffer, capturedAt time: CMTime, isCaptured: Bool) {
        guard let recorder, let time = timeline(time) else { return }
        let ticks = CMTimeConvertScale(time, timescale: VideoClock.timescale, method: .default)
        if let last = recorder.lastFrameTime, ticks <= last { return }
        let isRecorded = recorder.appendFrame(pixels, at: ticks)
        // Only what the screen delivered; repeats would hide a slow capture.
        guard isCaptured else { return }
        if isRecorded { framesSinceTick += 1 } else { framesDropped += 1 }
    }

    /// Shared by the system-audio and microphone tracks.
    private func ingestAudio(_ sample: CMSampleBuffer, track: FootageTrack) {
        // Audio before the first video frame precedes the recording.
        guard let recorder, let origin else { return }
        let start = sample.presentationTimeStamp
        guard isRecorded(start),
              CMTimeAdd(start, sample.duration) > origin,
              let time = timeline(start)
        else { return }
        taps.audio(sample, track: track, at: start)
        recorder.appendAudio(sample, at: time, track: track)
    }

    /// SCK is damage-driven: a static screen delivers no frames, which would
    /// make the footage end at the last change. Repeat the last frame during
    /// idle gaps so video duration tracks wall time.
    private func heartbeatTick() {
        guard origin != nil, pausedSince == nil, stoppedAt == nil, recorder != nil
        else { return }

        // Input visualization needs frames even when nothing on screen
        // changes — a click on a static desktop produces no damage, so
        // without this the ring would never be recorded. Re-composite the
        // last clean frame with the current state instead.
        if let overlay, let clean = lastCleanBuffer {
            let state = overlay.snapshot()
            if state.hasContent || overlayWasDrawing {
                overlayWasDrawing = state.hasContent
                guard let fresh = makePixelBuffer() else { return }
                Self.copyPixels(from: clean, to: fresh)
                InputOverlayCompositor.composite(state, area: overlayArea, into: fresh)
                // From now on this is what an idle screen repeats, not a picture with a
                // click that is over.
                lastFrame = fresh
                let now = Self.hostNow
                taps.frame(fresh, at: now)
                record(fresh, capturedAt: now, isCaptured: false)
                return
            }
        }

        guard let lastFrame, CACurrentMediaTime() - lastArrivalTime > 1.2 else { return }
        record(lastFrame, capturedAt: Self.hostNow, isCaptured: false)
    }

    private func makePixelBuffer() -> CVPixelBuffer? {
        guard let pool = recorder?.pixelBufferPool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess
        else { return nil }
        return buffer
    }

    /// Snapshots a delivered frame before decorations are drawn onto it.
    private func retainCleanCopy(of source: CVPixelBuffer) {
        guard let copy = makePixelBuffer() else { return }
        Self.copyPixels(from: source, to: copy)
        lastCleanBuffer = copy
    }

    private static func copyPixels(from source: CVPixelBuffer, to destination: CVPixelBuffer) {
        // Colour space and the like, or the copy would be encoded differently.
        CVBufferPropagateAttachments(source, destination)
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(destination, [])
        defer {
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
            CVPixelBufferUnlockBaseAddress(destination, [])
        }
        guard let from = CVPixelBufferGetBaseAddress(source),
              let to = CVPixelBufferGetBaseAddress(destination)
        else { return }
        let sourceStride = CVPixelBufferGetBytesPerRow(source)
        let destinationStride = CVPixelBufferGetBytesPerRow(destination)
        let rows = min(CVPixelBufferGetHeight(source), CVPixelBufferGetHeight(destination))
        if sourceStride == destinationStride {
            memcpy(to, from, sourceStride * rows)
        } else {
            let bytes = min(sourceStride, destinationStride)
            for row in 0..<rows {
                memcpy(to.advanced(by: row * destinationStride),
                       from.advanced(by: row * sourceStride), bytes)
            }
        }
    }

    private func statsTick() {
        guard let recorder else { return }
        var stats = RecordingStats()
        let now = timelineNow ?? base
        stats.duration = max(CMTimeSubtract(now, base).seconds, 0)
        stats.framesPerSecond = Double(framesSinceTick) // 1 s cadence
        stats.framesDropped = framesDropped
        stats.isPaused = pausedSince != nil
        stats.bytesWritten = recorder.bytes
        if config.ringSeconds > 0 {
            stats.ringLength = TimeInterval(config.ringSeconds)
            stats.buffered = min(recorder.buffered(at: now), TimeInterval(config.ringSeconds))
        }
        framesSinceTick = 0
        checkDiskSpace(footage: recorder.bytes)
        let snapshot = stats
        Task { @MainActor [onStatsUpdate] in
            onStatsUpdate?(snapshot)
        }
    }

    /// Stops while the footage can still be turned into a movie, which takes
    /// its own size again (twice that with a microphone to mix in). Running
    /// the disk to zero would leave no room to finish anything.
    private func checkDiskSpace(footage: Int64) {
        let needed = footage * (capturesMic ? 2 : 1) + Self.diskReserve
        // Asking takes 10 to 30 ms, as long as a frame or two.
        DispatchQueue.global(qos: .utility).async { [weak self, directory = session.directory] in
            guard let free = Self.freeSpace(at: directory), free < needed else { return }
            guard let self else { return }
            // What earlier recordings left goes before this one ends.
            if ParkedFootage.makeRoom(for: needed, in: session.storage,
                                      free: { Self.freeSpace(at: directory) }) { return }
            sampleQueue.async { self.reportAutoStop(ScrecError.diskFull) }
        }
    }

    private static func freeSpace(at url: URL) -> Int64? {
        // A fresh URL: resource values are cached per instance.
        let values = try? URL(fileURLWithPath: url.path).resourceValues(
            forKeys: [.volumeAvailableCapacityKey,
                      .volumeAvailableCapacityForImportantUsageKey])
        guard let plain = values?.volumeAvailableCapacity else { return nil }
        // Includes what the system would purge; 0 where that is unsupported.
        return max(Int64(plain), values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }

    /// Ends the recording on the spot — a ring would otherwise go on dropping
    /// real footage in favour of a frozen picture until the main actor gets
    /// round to `stop` — and then says so, once.
    private func reportAutoStop(_ error: Error) {
        guard stoppedAt == nil else { return }
        endTimeline()
        Task { @MainActor [onAutoStop] in
            onAutoStop?(error)
        }
    }

    // MARK: - SCStreamDelegate

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        sampleQueue.async { [self] in reportAutoStop(error) }
    }
}
