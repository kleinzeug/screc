import AppKit
import AVFoundation
import Combine
@preconcurrency import ScreenCaptureKit

struct RecordingStats: Equatable {
    var duration: TimeInterval = 0
    var bytesWritten: Int64 = 0
    var framesPerSecond: Double = 0
    var framesDropped: Int = 0
    /// Pinned mode: target window currently closed/minimized — waiting.
    var isPaused = false
    /// Ring mode: how much of `ringLength` is filled. Zero length otherwise.
    var buffered: TimeInterval = 0
    var ringLength: TimeInterval = 0
}

/// Single source of truth for the app's lifecycle. Every UI surface (status
/// item, overlay windows, floating panel, menus) derives from `phase`.
@MainActor
final class AppState: ObservableObject {
    enum Phase: Equatable {
        case idle
        /// Region drag-select or window-pick overlay is up.
        case selecting
        /// The 3-2-1 overlay is running; any status-item click or the stop
        /// hotkey cancels.
        case countdown
        case recording
        /// Finalizing the file / converting.
        case finishing
    }

    enum CaptureRequest {
        case focusedWindow
        case display(CGDirectDisplayID)
        /// Rect is display-local, top-left origin, points (sourceRect convention).
        case region(CGDirectDisplayID, CGRect)
        case pinnedWindow(PinnedSelection)
    }

    /// The primary click repeats the last-used capture mode (persisted).
    enum DefaultCaptureMode: Equatable {
        case window
        case display(CGDirectDisplayID)
        case region(CGDirectDisplayID, CGRect)
        case pinned(ownerName: String, title: String, normalizedRect: CGRect)
    }

    @Published private(set) var phase: Phase = .idle {
        didSet {
            onChange?()
            if phase == .idle, let hook = onReturnToIdle {
                onReturnToIdle = nil
                hook()
            }
        }
    }
    @Published private(set) var stats = RecordingStats() {
        didSet { onChange?() }
    }
    /// Shown in the status item during `.finishing` ("saving…" / "converting…").
    @Published private(set) var finishingLabel = "saving…" {
        didSet { onChange?() }
    }
    private(set) var defaultMode: DefaultCaptureMode = .window {
        didSet {
            persistDefaultMode()
            onChange?()
        }
    }

    /// AppKit-side observer hook (the status item). SwiftUI views observe the
    /// `@Published` properties instead.
    var onChange: (() -> Void)?
    /// One-shot: fires when the phase next returns to `.idle`. The app
    /// delegate uses it to hold termination until the recording's files are
    /// written.
    var onReturnToIdle: (() -> Void)?

    private let store: RecordingStore
    private var engine: ScreenRecorderEngine?
    private var isStarting = false
    /// User-controlled pause (⌥-click on the status item, menu, hotkey) —
    /// independent of pinned mode's automatic window-gone pause. The engine
    /// runs only when NEITHER reason is active.
    private(set) var isUserPaused = false
    private var pinnedWindowGone = false
    /// Configuration the running recording was started with (drives GIF
    /// auto-convert).
    private var activeConfig: RecordingConfig?

    // MARK: Save and continue

    enum SaveFeedback: Equatable { case saved, failed }

    /// Shown briefly in the status item after a save during a recording.
    @Published private(set) var saveFeedback: SaveFeedback? {
        didSet { onChange?() }
    }
    /// Why the last save during this recording failed, for the menu.
    private(set) var lastSaveError: String?
    private var feedbackTimer: Timer?
    private var session: FootageSession?
    /// Numbers the clips of a session, in the order they were cut.
    private var clipCount = 0
    /// When the part being recorded began — what its file is named after.
    private var partStarted = Date()
    /// Tails of two serial queues: joining (which frees the chunks, so it must
    /// not wait for a GIF), and everything after it. Both keep the order in
    /// which the clips were cut.
    private var joining: Task<Void, Never>?
    private var finishing: Task<Void, Never>?
    /// Parts of a normal recording that could not be saved yet. Their footage
    /// is still there; stopping tries again.
    private var failedParts: [(clip: Clip, date: Date)] = []

    // Pinned-mode bookkeeping.
    private var currentPinned: PinnedSelection?
    private var currentPinnedDisplayID: CGDirectDisplayID = 0
    // The tracker ticks at 30 Hz; the passe-partout follows every tick, but
    // stream reconfigurations are coalesced to ~10 Hz (trailing edge wins).
    private var pendingPinnedSourceRect: CGRect?
    private var pinnedGeometryTimer: Timer?

    // Owned by the AppDelegate.
    weak var regionSelector: RegionSelectionController?
    weak var windowPicker: WindowPickController?
    weak var screenPicker: ScreenPickController?
    weak var passepartout: PassepartoutController?
    weak var windowTracker: FocusedWindowTracker?
    weak var pinnedTracker: PinnedWindowTracker?
    weak var countdown: CountdownController?
    weak var inputOverlay: InputOverlayController?

    init(store: RecordingStore) {
        self.store = store
        self.defaultMode = Self.loadDefaultMode()
    }

    // MARK: - Recording

    /// Primary click on the status item: repeat the last-used capture mode.
    func recordDefault() {
        switch defaultMode {
        case .window: record(.focusedWindow)
        case .display: recordFullScreenRemembered()
        case .region: recordRegionRemembered()
        case .pinned: recordSelectedWindowRemembered()
        }
    }

    func record(_ request: CaptureRequest) {
        guard phase == .idle, !isStarting else { return }
        // Optional 3-2-1 before any capture mode starts. The target is
        // resolved AFTER the count — "focused window" means the window
        // focused when recording begins, not when it was requested.
        if Prefs.countdownEnabled, let countdown {
            phase = .countdown
            countdown.begin(on: Self.targetScreen(for: request)) { [weak self] finished in
                guard let self else { return }
                self.phase = .idle
                if finished { self.startRecording(request) }
            }
            return
        }
        startRecording(request)
    }

    func cancelCountdown() {
        guard phase == .countdown else { return }
        countdown?.cancel() // fires the completion with finished = false
    }

    /// The global rect a request will capture — the mapping the engine draws
    /// the input visualization through. Window modes update it as the window
    /// moves; it is exactly the area the passe-partout cuts out.
    private static func captureArea(for request: CaptureRequest) -> CGRect {
        switch request {
        case .display(let id):
            return NSScreen.screens.first { $0.displayID == id }?.frame ?? .zero
        case .region(let id, let rect):
            return globalRect(displayID: id, localTopLeft: rect) ?? .zero
        case .pinnedWindow(let selection):
            return pinnedHole(windowFrame: selection.frame, norm: selection.normalizedRect)
        case .focusedWindow:
            return FocusedWindowTracker.focusedWindowInfo()?.frame ?? .zero
        }
    }

    /// The screen a request will record on — where the countdown belongs.
    private static func targetScreen(for request: CaptureRequest) -> NSScreen {
        let fallback = NSScreen.main ?? NSScreen.screens[0]
        switch request {
        case .display(let id), .region(let id, _):
            return NSScreen.screens.first { $0.displayID == id } ?? fallback
        case .pinnedWindow(let selection):
            return screenContaining(selection.frame) ?? fallback
        case .focusedWindow:
            guard let frame = FocusedWindowTracker.focusedWindowInfo()?.frame else {
                return fallback
            }
            return screenContaining(frame) ?? fallback
        }
    }

    private func startRecording(_ request: CaptureRequest) {
        guard phase == .idle, !isStarting else { return }
        isStarting = true
        Task {
            defer { isStarting = false }
            do {
                let target: CaptureTarget
                switch request {
                case _ where Prefs.debugMode:
                    // Debug mode never touches ScreenCaptureKit (which would
                    // demand the permission we are pretending to have).
                    target = .synthetic(Self.syntheticSize(for: request))
                case .focusedWindow:
                    target = .window(try await FocusedWindow.find())
                case .display(let displayID):
                    target = .display(try await Self.display(withID: displayID))
                case .region(let displayID, let rect):
                    target = .region(try await Self.display(withID: displayID), rect)
                case .pinnedWindow(let selection):
                    target = try await Self.pinnedTarget(for: selection)
                    currentPinned = selection
                    currentPinnedDisplayID = Self.screenContaining(selection.frame)?.displayID ?? 0
                }
                try await begin(target: target, request: request)
                // Only a start that actually succeeded becomes the remembered
                // default and mode memory — a failed one must not overwrite
                // the last working configuration.
                defaultMode = Self.mode(for: request)
                if let activeConfig { SettingsHistory.remember(activeConfig) }
                switch request {
                case .region(let id, let rect):
                    ModeMemory.rememberRegion(display: id, rect: rect)
                case .pinnedWindow(let sel):
                    ModeMemory.rememberPinned(sel)
                case .display(let id):
                    ModeMemory.rememberDisplay(id)
                case .focusedWindow:
                    break
                }
            } catch {
                currentPinned = nil
                session?.remove()
                session = nil
                inputOverlay?.stop()
                presentError(error)
            }
        }
    }

    /// ⌥-click on the status item, the ⌥ menu entry, or the pause hotkey.
    /// PTS retiming in the engine turns the pause into a clean cut.
    func togglePause() {
        guard phase == .recording, let engine else { return }
        isUserPaused.toggle()
        if isUserPaused {
            engine.pause()
        } else if !pinnedWindowGone {
            engine.resume()
        }
        // Instant feedback; the engine's 1 Hz stats tick confirms right after.
        stats.isPaused = isUserPaused || pinnedWindowGone
    }

    /// Writes a clip while the recording goes on: the last stretch in ring
    /// mode, otherwise everything since the previous save. Nothing on this
    /// path may take the focus or ask a question.
    func saveAndContinue() {
        guard phase == .recording, let engine, let session else { return }
        let ring = (activeConfig?.ringSeconds ?? 0) > 0
        let now = Date()
        engine.requestClip { [weak self] clip in
            // Nil: nothing recorded since the last save.
            guard let self, let clip else { return }
            let date = ring ? now : self.partStarted
            self.partStarted = now
            self.save(clip, date: date, session: session, ring: ring)
        }
    }

    private func save(_ clip: Clip, date: Date, session: FootageSession, ring: Bool) {
        guard let config = activeConfig else { return }
        clipCount += 1
        let number = clipCount
        let previousJoin = joining, previousFinish = finishing
        let joined = Task {
            await previousJoin?.value
            return try await ClipFinisher.movie(from: clip, number: number, in: session)
        }
        joining = Task { _ = await joined.result }
        finishing = Task {
            await previousFinish?.value
            do {
                let movie = try await joined.value
                do {
                    try await self.mixMicrophone(into: movie, config: config)
                } catch {
                    // Still fully playable, with the voice on a second track.
                    Log.engine.error("mic mix-down failed: \(error.localizedDescription)")
                }
                let file = await Self.convertIfSmall(movie.url, duration: clip.duration,
                                                     config: config)
                store.add(try store.place(file, in: session.storage, date: date))
                lastSaveError = nil
                showSaveFeedback(.saved)
            } catch {
                Log.engine.error("save failed: \(error.localizedDescription)")
                if ring {
                    // The footage is still in the ring; the next save has it.
                    clip.release()
                } else {
                    failedParts.append((clip, date))
                }
                lastSaveError = error.localizedDescription
                showSaveFeedback(.failed)
            }
        }
    }

    /// GIF configs: a clip short enough to convert without asking becomes a
    /// GIF, anything longer stays an MP4.
    private static func convertIfSmall(_ movie: URL, duration: TimeInterval,
                                       config: RecordingConfig) async -> URL {
        guard config.format == .gif,
              gifFrames(duration, config) <= gifFrameWarningThreshold
        else { return movie }
        let gif = movie.deletingPathExtension().appendingPathExtension("gif")
        do {
            try await convert(movie, to: gif, config: config)
            try? FileManager.default.removeItem(at: movie)
            return gif
        } catch {
            Log.gif.error("clip stays an MP4: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: gif)
            return movie
        }
    }

    private static func convert(_ movie: URL, to gif: URL, config: RecordingConfig,
                                onProgress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await GIFConverter.convert(movie: movie, to: gif,
                                       maxWidth: config.maxWidth ?? 640,
                                       fps: config.maxFPS,
                                       loopForever: config.gifLoopForever,
                                       dither: config.gifDitherIntensity,
                                       onProgress: onProgress)
    }

    private static func gifFrames(_ duration: TimeInterval, _ config: RecordingConfig) -> Int {
        Int(duration * Double(config.maxFPS))
    }

    private func showSaveFeedback(_ feedback: SaveFeedback) {
        // Once the recording has been stopped the status item has other news.
        guard phase == .recording else { return }
        saveFeedback = feedback
        feedbackTimer?.invalidate()
        feedbackTimer = Timer.scheduledTimer(withTimeInterval: feedback == .saved ? 1.5 : 4,
                                             repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveFeedback = nil }
        }
    }

    func stopRecording() {
        guard phase == .recording, let engine, let session else { return }
        windowTracker?.stop()
        pinnedTracker?.stop()
        passepartout?.hide()
        inputOverlay?.stop()
        currentPinned = nil
        pinnedGeometryTimer?.invalidate()
        pinnedGeometryTimer = nil
        pendingPinnedSourceRect = nil
        isUserPaused = false
        pinnedWindowGone = false
        feedbackTimer?.invalidate()
        saveFeedback = nil
        phase = .finishing
        finishingLabel = "saving…"
        Task {
            var keepsFootage = false
            do {
                let result = try await engine.stop()
                // Saves still being written come first, in order.
                await finishing?.value
                let hasSaves = clipCount > 0
                // A part whose save failed gets a second chance, now that the
                // recording is over.
                for part in failedParts {
                    do {
                        try await finish(part.clip, date: part.date, session: session,
                                         notifies: false)
                    } catch {
                        keepsFootage = true
                        Log.engine.error("part not saved: \(error.localizedDescription)")
                    }
                }
                if let rest = result.rest {
                    // Accidental start-stop — not worth keeping. Once
                    // something was saved it was no accident, however short
                    // the rest is.
                    let tooShort = Prefs.discardShortRecordings && !hasSaves
                        && result.duration < 3
                    if !tooShort {
                        let ring = (activeConfig?.ringSeconds ?? 0) > 0
                        do {
                            try await finish(rest, date: ring ? Date() : partStarted,
                                             session: session, notifies: true)
                        } catch {
                            keepsFootage = true
                            throw error
                        }
                    }
                }
                if keepsFootage {
                    throw ScrecError.writerFailed("a part of the recording could not be written")
                }
            } catch {
                presentError(error, title: keepsFootage
                    ? "The recording couldn't be saved" : "screc couldn't record",
                    detail: keepsFootage
                        ? "The footage is kept. screc tries again the next time it starts — "
                            + "if the disk is full, free some space first."
                        : nil)
            }
            if keepsFootage { session.abandon() } else { session.remove() }
            self.engine = nil
            self.session = nil
            self.activeConfig = nil
            self.joining = nil
            self.finishing = nil
            self.failedParts = []
            self.stats = RecordingStats()
            self.phase = .idle
        }
    }

    /// The end of a recording: like `save`, but with the status item showing
    /// progress and with questions and alerts allowed.
    private func finish(_ clip: Clip, date: Date, session: FootageSession,
                        notifies: Bool) async throws {
        guard let config = activeConfig else { return }
        clipCount += 1
        finishingLabel = "saving…"
        let movie = try await ClipFinisher.movie(from: clip, number: clipCount, in: session)
        if movie.tracks.contains(.microphone) {
            finishingLabel = "mixing…"
            do {
                try await mixMicrophone(into: movie, config: config)
            } catch {
                presentMixdownFailure(error)
            }
        }
        var file = movie.url
        var gifError: Error?
        if config.format == .gif,
           confirmLargeGIF(frameEstimate: Self.gifFrames(clip.duration, config),
                           cancelTitle: "Keep as MP4") {
            finishingLabel = "converting…"
            let gif = movie.url.deletingPathExtension().appendingPathExtension("gif")
            do {
                try await Self.convert(movie.url, to: gif, config: config,
                                       onProgress: progressSink())
                try? FileManager.default.removeItem(at: movie.url)
                file = gif
            } catch {
                // The recording itself succeeded — keep the MP4 and say what
                // failed.
                gifError = error
            }
        }
        let url = try store.place(file, in: session.storage, date: date)
        store.add(url)
        if notifies { Notifier.recordingFinished(url: url) }
        if let gifError { presentError(gifError, title: "GIF conversion failed") }
    }

    private func mixMicrophone(into movie: ClipFinisher.Movie,
                               config: RecordingConfig) async throws {
        try await ClipFinisher.mixMicrophone(into: movie, gain: Prefs.micGain,
                                             audioBitrateKbps: config.audioBitrateKbps,
                                             channels: config.audioChannels)
    }

    /// "Convert to GIF" on a recent MP4 (⌥-click its recents entry). Uses the
    /// current config's GIF parameters when it is a GIF config, else defaults.
    func convertToGIF(_ movieURL: URL) {
        guard phase == .idle else { return }
        phase = .finishing
        finishingLabel = "converting…"
        let current = PresetLibrary.currentConfig
        let params = current.format == .gif
            ? (width: current.maxWidth ?? 640, fps: current.maxFPS,
               loop: current.gifLoopForever, dither: current.gifDitherIntensity)
            : (width: 640, fps: 12, loop: true, dither: 0)
        Task {
            let duration = (try? await AVURLAsset(url: movieURL).load(.duration).seconds) ?? 0
            guard confirmLargeGIF(frameEstimate: Int(duration * Double(params.fps)),
                                  cancelTitle: "Cancel") else {
                self.phase = .idle
                return
            }
            let gifURL = Self.gifURL(for: movieURL)
            store.activeRecordingURL = gifURL
            do {
                try await GIFConverter.convert(movie: movieURL, to: gifURL,
                                               maxWidth: params.width,
                                               fps: params.fps,
                                               loopForever: params.loop,
                                               dither: params.dither,
                                               onProgress: progressSink())
                store.add(gifURL)
            } catch {
                presentError(error, title: "GIF conversion failed")
            }
            store.activeRecordingURL = nil
            self.phase = .idle
        }
    }

    private static func gifURL(for movieURL: URL) -> URL {
        let base = movieURL.deletingPathExtension()
        var url = base.appendingPathExtension("gif")
        if FileManager.default.fileExists(atPath: url.path) {
            let stamp = Int(Date().timeIntervalSince1970)
            url = movieURL.deletingLastPathComponent()
                .appendingPathComponent("\(base.lastPathComponent)-\(stamp).gif")
        }
        return url
    }

    // MARK: - Remembered starts
    //
    // Used by the primary click, the per-mode hotkeys and the ⌥ menu entries:
    // reuse what the mode last recorded, and only ask when that is gone.

    /// The last region, if its display still exists and still contains it.
    func recordRegionRemembered() {
        if let (displayID, rect) = ModeMemory.usableRegion() {
            record(.region(displayID, rect))
        } else {
            selectRegion()
        }
    }

    /// The previously selected window, re-located by app + title; falls back
    /// to the picker when it is not on screen.
    func recordSelectedWindowRemembered() {
        if let selection = ModeMemory.usablePinned() {
            record(.pinnedWindow(selection))
        } else {
            selectPinnedWindow()
        }
    }

    /// The last display, but only while the screen arrangement is unchanged —
    /// otherwise the stored id may now mean a different physical screen.
    func recordFullScreenRemembered() {
        if let displayID = ModeMemory.usableDisplay() {
            record(.display(displayID))
        } else {
            pickScreen()
        }
    }

    func pickScreen() {
        guard phase == .idle, !isStarting, let screenPicker else { return }
        phase = .selecting
        screenPicker.begin(
            onCommit: { [weak self] displayID in
                guard let self else { return }
                self.phase = .idle
                self.record(.display(displayID))
            },
            onCancel: { [weak self] in
                self?.phase = .idle
            })
    }

    // MARK: - Selection flows

    func selectRegion() {
        guard phase == .idle, !isStarting, let regionSelector else { return }
        phase = .selecting
        regionSelector.begin(
            preload: ModeMemory.usableRegion(),
            onRegionChanged: { displayID, rect in
                // Remember as soon as it is drawn: cancelling the pick still
                // leaves the region configured for next time.
                ModeMemory.rememberRegion(display: displayID, rect: rect)
            },
            onCommit: { [weak self] displayID, rect in
                guard let self else { return }
                self.phase = .idle
                self.record(.region(displayID, rect))
            },
            onCancel: { [weak self] in
                self?.phase = .idle
            })
    }

    func selectPinnedWindow() {
        guard phase == .idle, !isStarting, let windowPicker else { return }
        phase = .selecting
        windowPicker.begin(
            onCommit: { [weak self] selection in
                guard let self else { return }
                self.phase = .idle
                self.record(.pinnedWindow(selection))
            },
            onCancel: { [weak self] in
                self?.phase = .idle
            })
    }

    func cancelSelection() {
        guard phase == .selecting else { return }
        regionSelector?.dismiss()
        windowPicker?.dismiss()
        screenPicker?.dismiss()
        phase = .idle
    }

    // MARK: - Internals

    private func begin(target: CaptureTarget, request: CaptureRequest) async throws {
        let config = PresetLibrary.currentConfig
        activeConfig = config
        // Input visualization is drawn into the frames by the engine, so it
        // only needs to be observing before capture starts.
        let overlaySource = Prefs.needsInputOverlay ? inputOverlay?.start() : nil
        let session = try RecordingStore.makeFootageSession(manifest: .init(
            started: Date(), micGain: Prefs.micGain,
            audioBitrateKbps: config.audioBitrateKbps, audioChannels: config.audioChannels))
        self.session = session
        clipCount = 0
        lastSaveError = nil
        let engine = ScreenRecorderEngine(target: target, config: config, session: session,
                                          overlay: overlaySource,
                                          overlayArea: Self.captureArea(for: request))
        engine.onStatsUpdate = { [weak self] stats in
            self?.stats = stats
        }
        // System tore the stream down (window closed in follow-focus mode,
        // stop via the system's capture indicator): run the normal stop path,
        // which finalizes the already-stopped stream's file — then explain
        // the reason unless the user did it deliberately.
        engine.onAutoStop = { [weak self] error in
            guard let self else { return }
            // Already .finishing? The user stopped simultaneously — nothing
            // was interrupted, so nothing to explain.
            let wasRecording = self.phase == .recording
            self.stopRecording()
            guard wasRecording else { return }
            if let scError = error as? SCStreamError, scError.code == .userStopped {
                return // stopped via the system's capture indicator — normal
            }
            NSApp.activate()
            let alert = NSAlert()
            if case ScrecError.diskFull = error {
                alert.messageText = "Recording stopped: the disk is almost full"
                alert.informativeText = "What was recorded until then is kept."
                alert.runModal()
                return
            }
            alert.messageText = "Recording was ended by the system"
            alert.informativeText = error.localizedDescription
                + "\n\nThe footage captured so far has been saved."
            alert.runModal()
        }
        try await engine.start()
        partStarted = Date()
        self.engine = engine
        // So the status item has its final width from the start.
        stats = RecordingStats(ringLength: TimeInterval(config.ringSeconds))
        phase = .recording
        presentIndicators(for: request)
    }

    /// The recording passe-partout: strongly dim everything except what's
    /// captured. Window mode follows focus; pinned mode follows one window
    /// through moves, closes and reopens.
    /// Driven by the request rather than the resolved target, so the
    /// indicators behave identically in debug mode (where the target is a
    /// synthetic black-frame source with no window or display attached).
    private func presentIndicators(for request: CaptureRequest) {
        switch request {
        case .display:
            break // the whole screen is recorded; nothing to point out
        case .region(let displayID, let rect):
            if let hole = Self.globalRect(displayID: displayID, localTopLeft: rect) {
                passepartout?.show(hole: hole)
            }
        case .focusedWindow:
            let info = FocusedWindowTracker.focusedWindowInfo()
            passepartout?.show(hole: info?.frame)
            windowTracker?.start(
                initialWindowID: info?.id ?? 0,
                onFrame: { [weak self] frame in
                    self?.passepartout?.update(hole: frame)
                    self?.engine?.updateOverlayArea(frame)
                },
                onWindowChange: { [weak self] windowID in
                    self?.switchFocusRecording(to: windowID)
                })
        case .pinnedWindow(let selection):
            passepartout?.show(hole: Self.pinnedHole(windowFrame: selection.frame,
                                                     norm: selection.normalizedRect))
            pinnedTracker?.start(
                windowID: selection.windowID,
                identity: .init(ownerName: selection.ownerName, title: selection.title),
                onFrame: { [weak self] frame in
                    self?.pinnedFrameChanged(frame)
                },
                onGone: { [weak self] in
                    self?.pinnedWindowGone = true
                    self?.engine?.pause()
                    self?.stats.isPaused = true
                    self?.passepartout?.update(hole: nil)
                },
                onReturn: { [weak self] windowID, frame in
                    self?.pinnedWindowReturned(windowID: windowID, frame: frame)
                })
        }
    }

    // MARK: Follow-focus (window mode)

    private func switchFocusRecording(to windowID: CGWindowID) {
        guard phase == .recording, let engine else { return }
        Task {
            guard let content = try? await SCShareableContent
                    .excludingDesktopWindows(true, onScreenWindowsOnly: true),
                  let window = content.windows.first(where: { $0.windowID == windowID })
            else { return }
            engine.switchToWindow(window)
        }
    }

    // MARK: Pinned mode

    private func pinnedFrameChanged(_ frame: NSRect) {
        guard phase == .recording, engine != nil, let selection = currentPinned else { return }
        currentPinned?.frame = frame
        let norm = selection.normalizedRect
        let hole = Self.pinnedHole(windowFrame: frame, norm: norm)
        passepartout?.update(hole: hole)
        engine?.updateOverlayArea(hole)
        guard let screen = Self.screenContaining(frame) else { return }
        let sourceRect = Self.pinnedSourceRect(windowFrame: frame, norm: norm, screen: screen)
        if screen.displayID == currentPinnedDisplayID {
            schedulePinnedGeometry(sourceRect)
        } else {
            currentPinnedDisplayID = screen.displayID
            retargetPinned(sourceRect: sourceRect, resume: false)
        }
    }

    private func schedulePinnedGeometry(_ sourceRect: CGRect) {
        pendingPinnedSourceRect = sourceRect
        guard pinnedGeometryTimer == nil else { return }
        pinnedGeometryTimer = Timer.scheduledTimer(withTimeInterval: 0.1,
                                                   repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pinnedGeometryTimer = nil
                if let rect = self.pendingPinnedSourceRect, self.phase == .recording {
                    self.pendingPinnedSourceRect = nil
                    self.engine?.updatePinnedGeometry(sourceRect: rect)
                }
            }
        }
    }

    private func pinnedWindowReturned(windowID: CGWindowID, frame: NSRect) {
        guard phase == .recording, let selection = currentPinned else { return }
        pinnedWindowGone = false
        currentPinned?.windowID = windowID
        currentPinned?.frame = frame
        guard let screen = Self.screenContaining(frame) else { return }
        currentPinnedDisplayID = screen.displayID
        let sourceRect = Self.pinnedSourceRect(windowFrame: frame,
                                               norm: selection.normalizedRect,
                                               screen: screen)
        passepartout?.update(hole: Self.pinnedHole(windowFrame: frame,
                                                   norm: selection.normalizedRect))
        // A user-initiated pause survives the window's return.
        retargetPinned(sourceRect: sourceRect, resume: !isUserPaused)
    }

    private func retargetPinned(sourceRect: CGRect, resume: Bool) {
        guard let engine, let selection = currentPinned else { return }
        let windowID = selection.windowID
        let displayID = currentPinnedDisplayID
        Task {
            guard let content = try? await SCShareableContent
                    .excludingDesktopWindows(true, onScreenWindowsOnly: true),
                  let window = content.windows.first(where: { $0.windowID == windowID }),
                  let display = content.displays.first(where: { $0.displayID == displayID })
            else { return }
            engine.retarget(window: window, display: display, sourceRect: sourceRect)
            if resume {
                engine.resume()
            }
        }
    }

    private static func pinnedTarget(for selection: PinnedSelection) async throws -> CaptureTarget {
        let content = try await SCShareableContent
            .excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.windowID == selection.windowID })
        else { throw ScrecError.noWindowToRecord }
        guard let screen = screenContaining(selection.frame),
              let display = content.displays.first(where: { $0.displayID == screen.displayID })
        else { throw ScrecError.displayNotFound }
        let sourceRect = pinnedSourceRect(windowFrame: selection.frame,
                                          norm: selection.normalizedRect,
                                          screen: screen)
        return .pinned(window, display, sourceRect)
    }

    // MARK: Geometry helpers

    private static func screenContaining(_ rect: NSRect) -> NSScreen? {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first { NSMouseInRect(center, $0.frame, false) }
            ?? NSScreen.screens.max { a, b in
                let ia = a.frame.intersection(rect)
                let ib = b.frame.intersection(rect)
                return ia.width * ia.height < ib.width * ib.height
            }
    }

    /// Sub-area (top-left-normalized within the window) → display-local
    /// top-left sourceRect.
    private static func pinnedSourceRect(windowFrame: NSRect, norm: CGRect,
                                         screen: NSScreen) -> CGRect {
        let windowTopLocal = screen.frame.maxY - windowFrame.maxY
        return CGRect(x: windowFrame.minX - screen.frame.minX + norm.minX * windowFrame.width,
                      y: windowTopLocal + norm.minY * windowFrame.height,
                      width: norm.width * windowFrame.width,
                      height: norm.height * windowFrame.height)
    }

    /// Sub-area → global AppKit rect (for the passe-partout hole).
    private static func pinnedHole(windowFrame: NSRect, norm: CGRect) -> NSRect {
        NSRect(x: windowFrame.minX + norm.minX * windowFrame.width,
               y: windowFrame.minY + (1 - norm.minY - norm.height) * windowFrame.height,
               width: norm.width * windowFrame.width,
               height: norm.height * windowFrame.height)
    }

    /// Point size the debug recorder should produce for a given request.
    private static func syntheticSize(for request: CaptureRequest) -> CGSize {
        switch request {
        case .region(_, let rect):
            return rect.size
        case .pinnedWindow(let selection):
            return CGSize(width: selection.frame.width * selection.normalizedRect.width,
                          height: selection.frame.height * selection.normalizedRect.height)
        case .display(let id):
            return NSScreen.screens.first { $0.displayID == id }?.frame.size
                ?? NSScreen.main?.frame.size ?? CGSize(width: 1280, height: 800)
        case .focusedWindow:
            return FocusedWindowTracker.focusedWindowInfo()?.frame.size
                ?? CGSize(width: 1280, height: 800)
        }
    }

    private static func display(withID id: CGDirectDisplayID) async throws -> SCDisplay {
        let content = try await SCShareableContent
            .excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == id })
        else { throw ScrecError.displayNotFound }
        return display
    }

    /// Inverse of the selection controller's commit conversion: display-local
    /// top-left rect → global AppKit (bottom-left) rect.
    private static func globalRect(displayID: CGDirectDisplayID,
                                   localTopLeft rect: CGRect) -> NSRect? {
        guard let screen = NSScreen.screens.first(where: { $0.displayID == displayID })
        else { return nil }
        return NSRect(x: screen.frame.minX + rect.minX,
                      y: screen.frame.minY + screen.frame.height - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    /// The two-track original is kept — still fully playable in QuickTime.
    private func presentMixdownFailure(_ error: Error) {
        Log.engine.error("mic mix-down failed: \(error.localizedDescription)")
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Microphone mix-down failed"
        alert.informativeText = error.localizedDescription
            + "\n\nThe recording was kept with the microphone on a second "
            + "audio track — QuickTime plays both; some web players only "
            + "play the first."
        alert.runModal()
    }

    /// Percentage shown in the status item while converting ("converting…
    /// 42%"). Capped at 99 — the frame estimate is an upper bound, so the
    /// fraction can finish below 1; finalization flips the phase anyway.
    private var lastConvertPercent = -1

    private func progressSink() -> @Sendable (Double) -> Void {
        lastConvertPercent = -1
        return { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.phase == .finishing else { return }
                let percent = min(Int(fraction * 100), 99)
                guard percent != self.lastConvertPercent else { return }
                self.lastConvertPercent = percent
                self.finishingLabel = "converting… \(percent)%"
            }
        }
    }

    /// GIF conversion holds every frame in memory until finalize — unbounded
    /// input balloons to gigabytes of RAM and a comically large file. Above
    /// this many estimated frames, ask first. The estimate (duration × target
    /// fps) is an upper bound: idle-heavy recordings convert to far fewer.
    private static let gifFrameWarningThreshold = 600

    private func confirmLargeGIF(frameEstimate: Int, cancelTitle: String) -> Bool {
        guard frameEstimate > Self.gifFrameWarningThreshold else { return true }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Convert a long recording to GIF?"
        alert.informativeText = "This is up to \(frameEstimate) GIF frames. The conversion "
            + "holds every frame in memory, can take a while, and the file will be "
            + "large — GIF works best for clips of a few seconds."
        alert.addButton(withTitle: "Convert Anyway")
        alert.addButton(withTitle: cancelTitle)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func presentError(_ error: Error, title: String = "screc couldn't record",
                              detail: String? = nil) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = [error.localizedDescription, detail]
            .compactMap { $0 }.joined(separator: "\n\n")
        alert.runModal()
    }

    // MARK: - Default-mode persistence

    private struct StoredMode: Codable {
        var kind: String
        var display: UInt32?
        var owner: String?
        var title: String?
        var x: Double?
        var y: Double?
        var width: Double?
        var height: Double?
    }

    private static func mode(for request: CaptureRequest) -> DefaultCaptureMode {
        switch request {
        case .focusedWindow: .window
        case .display(let id): .display(id)
        case .region(let id, let rect): .region(id, rect)
        case .pinnedWindow(let sel): .pinned(ownerName: sel.ownerName,
                                             title: sel.title,
                                             normalizedRect: sel.normalizedRect)
        }
    }

    private func persistDefaultMode() {
        let stored: StoredMode
        switch defaultMode {
        case .window:
            stored = StoredMode(kind: "window")
        case .display(let id):
            stored = StoredMode(kind: "display", display: id)
        case .region(let id, let rect):
            stored = StoredMode(kind: "region", display: id,
                                x: rect.minX, y: rect.minY,
                                width: rect.width, height: rect.height)
        case .pinned(let owner, let title, let rect):
            stored = StoredMode(kind: "pinned", owner: owner, title: title,
                                x: rect.minX, y: rect.minY,
                                width: rect.width, height: rect.height)
        }
        let data = (try? JSONEncoder().encode(stored)) ?? Data()
        UserDefaults.standard.set(data, forKey: DefaultsKey.defaultCaptureMode)
    }

    /// Before any mode has been picked, the hotkey and the primary click
    /// record the full main display — the one carrying the menu bar, i.e. the
    /// display the global origin sits on.
    static var initialDefaultMode: DefaultCaptureMode { .display(CGMainDisplayID()) }

    private static func loadDefaultMode() -> DefaultCaptureMode {
        guard let data = UserDefaults.standard.data(forKey: DefaultsKey.defaultCaptureMode),
              let stored = try? JSONDecoder().decode(StoredMode.self, from: data)
        else { return initialDefaultMode }
        switch stored.kind {
        case "display":
            return stored.display.map { .display($0) } ?? initialDefaultMode
        case "region":
            if let id = stored.display, let x = stored.x, let y = stored.y,
               let width = stored.width, let height = stored.height {
                return .region(id, CGRect(x: x, y: y, width: width, height: height))
            }
            return initialDefaultMode
        case "pinned":
            if let owner = stored.owner, let title = stored.title,
               let x = stored.x, let y = stored.y,
               let width = stored.width, let height = stored.height {
                return .pinned(ownerName: owner, title: title,
                               normalizedRect: CGRect(x: x, y: y, width: width, height: height))
            }
            return initialDefaultMode
        case "window":
            return .window
        default:
            return initialDefaultMode
        }
    }
}
