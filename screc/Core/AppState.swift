import AppKit
import AVFoundation
import Combine
@preconcurrency import ScreenCaptureKit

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

    /// What a start command can name.
    enum StartRequest {
        case capture(CaptureRequest)
        /// Whatever was recorded last, in any mode.
        case last
        /// What the mode last recorded; the picker if that is gone.
        case rememberedRegion, rememberedWindow, rememberedDisplay
        case pickRegion, pickWindow, pickDisplay
    }

    /// Without an ID, the recording in progress is meant.
    enum Command {
        case start(StartRequest)
        case pause(String? = nil)
        case resume(String? = nil)
        case stop(String? = nil)
        case save(String? = nil)
    }

    /// One run, from the start command to the last file.
    struct Run {
        let id: String
        let origin: CommandOrigin
        var mode = ""
        /// Set by a stop that arrives while capture is being set up.
        var cancelledBy: CommandOrigin?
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
    /// Changes as long as finishing gets on: the label, or a file growing.
    var finishingActivity: String { finishingLabel + (session?.activity ?? "") }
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
    private(set) var engine: ScreenRecorderEngine?
    private var isStarting = false
    /// Setting up capture, once a start got that far. Its value is the reason
    /// if it failed.
    private(set) var startup: Task<RecordingEvent.StartFailure?, Never>?
    /// The run in progress.
    private(set) var run: Run?
    private var endedRuns: [String] = []
    /// Told about every event, in order, on the main actor.
    private var eventObservers: [(RecordingEvent) -> Void] = []
    /// Pause by command (⌥-click on the status item, menu, hotkey, an agent) —
    /// independent of pinned mode's automatic window-gone pause. The engine
    /// runs only when NEITHER reason is active.
    var isUserPaused: Bool { pausedBy != nil }
    private(set) var pausedBy: CommandOrigin?
    private(set) var pinnedWindowGone = false
    private let windowReturn = WindowReturn()
    /// Configuration the running recording was started with (drives GIF
    /// auto-convert).
    private(set) var activeConfig: RecordingConfig?
    /// Pixel size of the running recording.
    var outputSize: (width: Int, height: Int)? { engine?.outputSize }

    /// What live streaming watches, while a recording runs.
    var liveSource: ScreenRecorderEngine? { engine }

    /// True unless something screc shows now would end up in the recording.
    /// Nil while a capture of whole screens is being set up and that is not
    /// known yet.
    var ownWindowsExcluded: Bool? {
        if let engine { return engine.ownWindowsExcluded }
        return captureAnchor == nil || !recordsWholeScreen ? true : nil
    }
    /// Told when `ownWindowsExcluded` may have changed.
    var onExclusionChange: (() -> Void)?
    private var recordsWholeScreen: Bool { run?.mode == "display" || run?.mode == "region" }
    /// Up from before the capture filter is built until the capture has ended.
    private var captureAnchor: CaptureAnchorWindow? {
        didSet {
            oldValue?.close()
            onExclusionChange?()
        }
    }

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
    /// What is being recorded, as the list of recordings calls it.
    private var source: String?
    /// Numbers the clips of a session, in the order they were cut.
    private var clipCount = 0
    /// When the part being recorded began — what its file is named after.
    private var partStarted = Date()
    /// Tails of two serial queues: joining (which frees the chunks, so it must
    /// not wait for a GIF), and everything after it. Both keep the order in
    /// which the clips were cut.
    private var joining: Task<Void, Never>?
    private var finishing: Task<Void, Never>?
    /// Clips that could not be saved yet. Their footage is still there, held
    /// by the clip or already joined; stopping tries again.
    private struct FailedSave {
        var clip: Clip
        var movie: ClipFinisher.Movie?
        var date: Date
        /// Who asked for it.
        var by: CommandOrigin
    }
    private var failedSaves: [FailedSave] = []
    /// The recording ended by itself before `begin` was through.
    private var earlyStop: Error?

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
        store.onFilesChange = { [weak self] in
            // Deleted is deleted, also if the recording in progress goes on
            // with it.
            guard let self, phase == .recording, let engine, let earlier = engine.earlier,
                  !earlier.manifest.file.isUnchanged else { return }
            engine.forgetEarlier()
        }
    }

    // MARK: - Recording

    /// Every start, pause, stop and save goes through here, whoever asks for
    /// it, one after the other on the main actor: the first wins, later ones
    /// see the new state. For anyone but the user nothing below opens an alert
    /// or takes the focus; what they would have been told is in the event.
    @discardableResult
    func perform(_ command: Command, origin: CommandOrigin) -> Result<CommandResult, CommandError> {
        let (kind, recordingID) = command.rule
        let current = run?.id
        switch CommandRules.decide(kind, recordingID: recordingID, origin: origin,
                                   state: commandState) {
        case .refuse(let error):
            return .failure(error)
        case .already:
            return .success(.init(outcome: .already, recordingID: recordingID ?? current))
        case .cancelStart:
            cancelStart(by: origin)
            return .success(.init(outcome: .done, recordingID: current))
        case .proceed:
            break
        }
        switch command {
        case .start(let request):
            return start(request, origin: origin)
        case .pause:
            setPause { $0.pausedBy = origin }
        case .resume:
            setPause(by: origin) { $0.pausedBy = nil }
        case .stop:
            finishRecording(by: origin)
        case .save:
            saveClip(by: origin)
            return .success(.init(outcome: .saving, recordingID: current))
        }
        return .success(.init(outcome: .done, recordingID: current))
    }

    private var commandState: CommandRules.State {
        let stage: CommandRules.Stage = switch phase {
        case .idle: isStarting ? .starting : .idle
        case .selecting: .selecting
        case .countdown: .countdown
        case .recording: isUserPaused ? .paused : .recording
        case .finishing: .finishing
        }
        return .init(stage: stage, recordingID: run?.id, endedIDs: Set(endedRuns))
    }

    func observeEvents(_ observer: @escaping (RecordingEvent) -> Void) {
        eventObservers.append(observer)
    }

    private func emit(_ kind: RecordingEvent.Kind, by origin: CommandOrigin, run id: String) {
        let event = RecordingEvent(recordingID: id, by: origin, kind: kind)
        eventObservers.forEach { $0(event) }
    }

    /// The run is over; later commands naming it find it here.
    private func endRun() {
        guard let run else { return }
        endedRuns.append(run.id)
        endedRuns.removeFirst(max(endedRuns.count - 200, 0))
        self.run = nil
    }

    private func failStart(_ reason: RecordingEvent.StartFailure, message: String? = nil,
                           by origin: CommandOrigin? = nil) {
        guard let run else { return }
        endRun()
        emit(.startFailed(reason, message: message), by: origin ?? run.origin, run: run.id)
    }

    // The user's controls.

    /// Primary click on the status item: repeat the last-used capture mode.
    func recordDefault() { perform(.start(.last), origin: .user) }

    func record(_ request: CaptureRequest) { perform(.start(.capture(request)), origin: .user) }

    private func start(_ request: StartRequest,
                       origin: CommandOrigin) -> Result<CommandResult, CommandError> {
        // The user's controls lead to the onboarding window instead.
        if origin.isAgent, !Prefs.debugMode, !CGPreflightScreenCaptureAccess() {
            return .failure(.permissionMissing)
        }
        let run = Run(id: Self.newID(), origin: origin)
        self.run = run
        let opened: Bool
        switch resolve(request) {
        case .capture(let capture): return .success(launch(capture))
        case .pickRegion: opened = selectRegion(for: origin)
        case .pickWindow: opened = selectPinnedWindow(for: origin)
        default: opened = pickScreen(for: origin)
        }
        guard opened else {
            self.run = nil
            return .failure(.failed("The picker is not available."))
        }
        return .success(.init(outcome: .awaitingUser, recordingID: run.id))
    }

    private static func newID() -> String {
        String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12))
    }

    /// Remembered targets → what they stand for now: a capture, or the picker
    /// if they are gone.
    private func resolve(_ request: StartRequest) -> StartRequest {
        switch request {
        case .capture, .pickRegion, .pickWindow, .pickDisplay:
            return request
        case .last:
            return switch defaultMode {
            case .window: .capture(.focusedWindow)
            case .display: resolve(.rememberedDisplay)
            case .region: resolve(.rememberedRegion)
            case .pinned: resolve(.rememberedWindow)
            }
        case .rememberedRegion:
            return ModeMemory.usableRegion().map { .capture(.region($0.0, $0.1)) } ?? .pickRegion
        case .rememberedWindow:
            return ModeMemory.usablePinned().map { .capture(.pinnedWindow($0)) } ?? .pickWindow
        case .rememberedDisplay:
            return ModeMemory.usableDisplay().map { .capture(.display($0)) } ?? .pickDisplay
        }
    }

    /// The target of the current run is known. Optional 3-2-1 before any
    /// capture mode starts. The target is resolved AFTER the count — "focused
    /// window" means the window focused when recording begins, not when it was
    /// requested.
    @discardableResult
    private func launch(_ request: CaptureRequest) -> CommandResult {
        run?.mode = request.modeName
        if Prefs.countdownEnabled, let countdown {
            phase = .countdown
            countdown.begin(on: Self.targetScreen(for: request)) { [weak self] finished in
                guard let self else { return }
                self.phase = .idle
                if finished {
                    self.startRecording(request)
                } else {
                    self.startCancelled()
                }
            }
            return .init(outcome: .countdown, recordingID: run?.id)
        }
        startRecording(request)
        return .init(outcome: .starting, recordingID: run?.id)
    }

    func cancelCountdown() {
        guard phase == .countdown else { return }
        perform(.stop(), origin: .user)
    }

    private func cancelStart(by origin: CommandOrigin) {
        run?.cancelledBy = origin
        switch phase {
        case .countdown:
            countdown?.cancel() // fires the completion with finished = false
        case .selecting:
            regionSelector?.dismiss()
            windowPicker?.dismiss()
            screenPicker?.dismiss()
            phase = .idle
            startCancelled()
        default:
            break // `begin` looks at the flag
        }
    }

    private func startCancelled() {
        let origin = run?.cancelledBy ?? .user
        failStart(origin.isAgent ? .cancelledByAgent : .cancelledByUser, by: origin)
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
        guard phase == .idle, !isStarting, let run else { return }
        isStarting = true
        source = nil
        startup = Task {
            defer { startup = nil }
            do {
                let target: CaptureTarget
                switch request {
                case _ where Prefs.debugMode:
                    // Debug mode never touches ScreenCaptureKit (which would
                    // demand the permission we are pretending to have).
                    target = .synthetic(Self.syntheticSize(for: request))
                case .focusedWindow:
                    let window = try await FocusedWindow.find()
                    source = window.owningApplication?.applicationName
                    target = .window(window)
                case .display(let displayID):
                    target = .display(try await Self.display(withID: displayID))
                case .region(let displayID, let rect):
                    target = .region(try await Self.display(withID: displayID), rect)
                case .pinnedWindow(let selection):
                    target = try await Self.pinnedTarget(for: selection)
                    currentPinned = selection
                    source = selection.ownerName.isEmpty ? nil : selection.ownerName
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
                isStarting = false
                emit(.started(mode: request.modeName), by: run.origin, run: run.id)
                return nil
            } catch {
                currentPinned = nil
                session?.remove()
                session = nil
                activeConfig = nil
                captureAnchor = nil
                inputOverlay?.stop()
                if error is CancellationError {
                    isStarting = false
                    startCancelled()
                    return .cancelledByAgent
                }
                let reason = Self.startFailure(error)
                if run.origin == .user {
                    // Still "starting" until the alert is gone.
                    failStart(reason, message: error.localizedDescription)
                    presentError(error)
                    isStarting = false
                } else {
                    isStarting = false
                    failStart(reason, message: error.localizedDescription)
                }
                return reason
            }
        }
    }

    private static func startFailure(_ error: Error) -> RecordingEvent.StartFailure {
        switch error {
        case ScrecError.noWindowToRecord, ScrecError.displayNotFound: .targetNotFound
        case let error as SCStreamError where error.code == .userDeclined: .permissionMissing
        default: .error
        }
    }

    /// ⌥-click on the status item, the ⌥ menu entry, or the pause hotkey.
    func togglePause() {
        perform(isUserPaused ? .resume() : .pause(), origin: .user)
    }

    /// Changes one of the two reasons to pause and tells the engine and the
    /// observers if that makes a difference. PTS retiming in the engine turns
    /// the pause into a clean cut.
    /// `by` is who lifted a pause; who paused is in the state itself.
    private func setPause(by origin: CommandOrigin = .system,
                          _ change: (AppState) -> Void) {
        guard phase == .recording, let engine, let run else { return }
        let wasPaused = isUserPaused || pinnedWindowGone
        change(self)
        let isPaused = isUserPaused || pinnedWindowGone
        guard isPaused != wasPaused else { return }
        if isPaused {
            engine.pause()
        } else {
            engine.resume()
        }
        // Instant feedback; the engine's 1 Hz stats tick confirms right after.
        stats.isPaused = isPaused
        let cause = isPaused ? pausedBy ?? .system : origin
        let reason: RecordingEvent.PauseReason = switch cause {
        case .user: .user
        case .agent: .agent
        case .system: .windowGone
        }
        emit(isPaused ? .paused(reason) : .resumed(reason), by: cause, run: run.id)
    }

    func saveAndContinue() { perform(.save(), origin: .user) }

    /// Writes a clip while the recording goes on: the last stretch in ring
    /// mode, otherwise everything since the previous save. Nothing on this
    /// path may take the focus or ask a question.
    private func saveClip(by origin: CommandOrigin) {
        guard phase == .recording, let engine, let session, let run else { return }
        let ring = (activeConfig?.ringSeconds ?? 0) > 0
        let now = Date()
        engine.requestClip { [weak self] clip in
            guard let self else { return }
            guard let clip else {
                // Nothing recorded since the last save.
                self.emit(.clipFailed(nil), by: origin, run: run.id)
                return
            }
            let date = ring ? now : self.partStarted
            self.partStarted = now
            self.save(clip, date: date, session: session, run: run.id, by: origin)
        }
    }

    private func save(_ clip: Clip, date: Date, session: FootageSession, run: String,
                      by origin: CommandOrigin) {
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
            var failed = FailedSave(clip: clip, date: date, by: origin)
            do {
                var movie = try await joined.value
                defer { failed.movie = movie }
                do {
                    try await self.mixMicrophone(into: &movie, config: config)
                } catch {
                    // Still fully playable, with the voice on a second track.
                    Log.engine.error("mic mix-down failed: \(error.localizedDescription)")
                }
                let file = await Self.convertIfSmall(movie.url, duration: clip.duration,
                                                     config: config)
                let details = await self.details(
                    of: file, config: config, source: self.source ?? Self.sourceName(run: self.run?.mode))
                let saved = store.add(try store.place(file, in: session.storage, date: date),
                                      recordingID: run, details: details)
                if file != movie.url { try? FileManager.default.removeItem(at: movie.url) }
                lastSaveError = nil
                showSaveFeedback(.saved)
                emit(.clipSaved(saved), by: origin, run: run)
            } catch {
                Log.engine.error("save failed: \(error.localizedDescription)")
                // In a ring, too: it moves on, and this stretch would be gone.
                failedSaves.append(failed)
                lastSaveError = error.localizedDescription
                showSaveFeedback(.failed)
                emit(.clipFailed(error.localizedDescription), by: origin, run: run)
            }
        }
    }

    /// GIF configs: a clip short enough to convert without asking becomes a
    /// GIF, anything longer stays an MP4. The MP4 is left for the caller to
    /// delete once the GIF is in place.
    private static func convertIfSmall(_ movie: URL, duration: TimeInterval,
                                       config: RecordingConfig) async -> URL {
        guard config.format == .gif,
              gifFrames(duration, config) <= gifFrameWarningThreshold
        else { return movie }
        let gif = movie.deletingPathExtension().appendingPathExtension("gif")
        do {
            try await convert(movie, to: gif, config: config)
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
        guard phase == .recording else { return }
        perform(.stop(), origin: .user)
    }

    /// `cause`: why the recording ended without anyone asking for it.
    private func finishRecording(by origin: CommandOrigin, because cause: Error? = nil) {
        guard phase == .recording, let engine, let session, let run else { return }
        // Someone is there to answer questions, and a recording of a second
        // was a slip of their hand.
        let interactive = origin == .user || (origin == .system && run.origin == .user)
        windowTracker?.stop()
        pinnedTracker?.stop()
        windowReturn.cancel()
        passepartout?.hide()
        inputOverlay?.stop()
        currentPinned = nil
        pinnedGeometryTimer?.invalidate()
        pinnedGeometryTimer = nil
        pendingPinnedSourceRect = nil
        pausedBy = nil
        pinnedWindowGone = false
        feedbackTimer?.invalidate()
        saveFeedback = nil
        phase = .finishing
        finishingLabel = "saving…"
        Task {
            let end = await finishFootage(of: engine, session: session, run: run.id,
                                          interactive: interactive, cutShort: cause != nil)
            if end.outcome.keepsFootage || end.isParked {
                session.abandon()
            } else {
                session.remove()
            }
            engine.earlier?.finish()
            self.engine = nil
            self.captureAnchor = nil
            self.session = nil
            self.activeConfig = nil
            self.joining = nil
            self.finishing = nil
            self.failedSaves = []
            self.stats = RecordingStats()
            endRun()
            self.phase = .idle
            // Once idle, so that whoever reacts to it can start again at once.
            let notes = [cause.map { "Stopped early: \($0.localizedDescription)" }]
                .compactMap { $0 } + end.notes
            emit(.finished(end.ending, note: notes.isEmpty ? nil : notes.joined(separator: " ")),
                 by: origin, run: run.id)
            // Last, because an alert holds up everything behind it.
            guard interactive else { return }
            if let message = end.outcome.message(cause: cause) { present(message) }
            for error in end.gifErrors {
                presentError(error, title: "GIF conversion failed")
            }
        }
    }

    private struct RecordingEnd {
        var outcome = RecordingOutcome()
        var ending = RecordingEvent.Ending.nothingNew
        /// What someone who could not be asked or alerted should know.
        var notes: [String] = []
        /// The recordings themselves succeeded; the MP4s were kept.
        var gifErrors: [Error] = []
        /// The footage stays for the next recording of this kind.
        var isParked = false
    }

    /// Turns everything not saved yet into files. What cannot be is left
    /// where it is, and the outcome says so.
    private func finishFootage(of engine: ScreenRecorderEngine, session: FootageSession,
                               run: String, interactive: Bool,
                               cutShort: Bool) async -> RecordingEnd {
        var end = RecordingEnd()
        let result: ScreenRecorderEngine.Result
        do {
            result = try await engine.stop()
        } catch {
            // Not a single frame arrived.
            end.outcome.error = error
            end.ending = .failed(error.localizedDescription)
            return end
        }
        end.outcome.incompleteSound = result.incompleteSound
        // Saves still being written come first, in order.
        await finishing?.value
        let hasSaves = clipCount > 0
        end.outcome.savedBefore = clipCount > failedSaves.count
        // A save that failed gets a second chance, now that the recording is
        // over.
        for failed in failedSaves {
            do {
                let done = try await finish(failed.clip, movie: failed.movie, date: failed.date,
                                            session: session, run: run,
                                            interactive: interactive, notifies: false)
                emit(.clipSaved(done.file), by: failed.by, run: run)
                end.outcome.savedAtEnd = true
                if let error = done.gifError { end.gifErrors.append(error) }
            } catch {
                Log.engine.error("part not saved: \(error.localizedDescription)")
                end.outcome.keepsFootage = true
                end.outcome.error = error
            }
        }
        if let rest = result.rest {
            // Accidental start-stop — not worth keeping. Once something was
            // saved it was no accident, however short the rest is; nor if the
            // recording ended by itself.
            if Prefs.discardShortRecordings, interactive, !hasSaves, !cutShort,
               result.failure == nil, result.duration < 3 {
                end.ending = .discarded
                return end
            }
            let ring = (activeConfig?.ringSeconds ?? 0) > 0
            do {
                let done = try await finish(rest, date: ring ? Date() : partStarted,
                                            session: session, run: run,
                                            interactive: interactive, notifies: true,
                                            continuing: result.isContinuing ? engine.earlier : nil,
                                            keepsFootage: ring)
                // From here on its content is in the new file, or the user
                // has done something else with it.
                engine.earlier?.spend()
                if let kind = engine.ringKind, !end.outcome.keepsFootage {
                    end.isParked = await park(done, of: session, kind: kind)
                }
                if ring, !end.isParked { done.clip.release() }
                end.ending = .saved(done.file)
                end.notes += done.notes
                end.outcome.savedAtEnd = true
                if let error = done.gifError { end.gifErrors.append(error) }
            } catch {
                end.outcome.keepsFootage = true
                end.outcome.error = error
            }
        } else if let failure = result.failure, session.hasFootage {
            // Without a failure, no rest means there was nothing new.
            end.outcome.keepsFootage = true
            end.outcome.error = failure
        }
        if let sound = end.outcome.missingSound { end.notes.append(sound) }
        if end.outcome.keepsFootage {
            if case .saved = end.ending {
                end.notes.append("An earlier part could not be written. "
                    + "screc tries again the next time it starts.")
            } else {
                end.ending = .failed(end.outcome.error?.localizedDescription
                    ?? "a part of the recording could not be written")
                end.notes.append("The footage is kept. screc tries again the next time it starts.")
            }
        }
        return end
    }

    /// Keeps the footage of a ring recording that was just saved, for the next
    /// one of its kind to go on with.
    private func park(_ done: Finished, of session: FootageSession, kind: RingKind) async -> Bool {
        let (clip, url, source) = (done.clip, done.file.url, done.source)
        let isParked = await Task.detached {
            do {
                try ParkedFootage.park(clip, of: session, kind: kind, file: url, source: source)
                return true
            } catch {
                Log.store.notice("""
                    the next recording starts afresh: \
                    \(error.localizedDescription, privacy: .public)
                    """)
                return false
            }
        }.value
        let locations = RecordingStore.footageLocations()
        ParkedFootage.drop(kind, in: locations, except: isParked ? session.directory : nil)
        ParkedFootage.tidy(in: locations)
        return isParked
    }

    /// `source` is more exact than the kind of target only if everything in the
    /// file is from there.
    private func details(of file: URL, config: RecordingConfig,
                         source: String?) async -> RecordingDetails {
        let details = RecordingDetails(source: source,
                                       ringSeconds: config.ringSeconds > 0 ? config.ringSeconds : nil)
        return await Task.detached { await details.measured(file) }.value
    }

    private struct Finished {
        var file: RecordingEvent.File
        /// What is in it.
        var clip: Clip
        var source: String?
        /// What someone who could not be asked or alerted should know.
        var notes: [String] = []
        /// The recording itself succeeded; the MP4 was kept.
        var gifError: Error?
    }

    /// The end of a recording: like `save`, but with the status item showing
    /// progress and, if the user is there, with questions and alerts allowed.
    /// `movie` is the clip if an earlier attempt got as far as joining it.
    /// With `continuing`, the file takes the place of that recording's.
    private func finish(_ clip: Clip, movie joined: ClipFinisher.Movie? = nil, date: Date,
                        session: FootageSession, run: String, interactive: Bool,
                        notifies: Bool, continuing earlier: ParkedFootage.Taken? = nil,
                        keepsFootage: Bool = false) async throws -> Finished {
        guard let config = activeConfig else { throw CancellationError() }
        if let earlier, !earlier.manifest.file.isUnchanged {
            // Deleted, renamed or edited: that is the user's now.
            return try await finish(clip.newPart, date: date, session: session, run: run,
                                    interactive: interactive, notifies: notifies,
                                    keepsFootage: keepsFootage)
        }
        finishingLabel = "saving…"
        var notes: [String] = []
        var movie: ClipFinisher.Movie
        if let joined {
            movie = joined
        } else {
            clipCount += 1
            do {
                movie = try await ClipFinisher.movie(from: clip, number: clipCount, in: session,
                                                     keepsFootage: keepsFootage)
            } catch where clip.earlierCount > 0 {
                // What there was before has been saved, so it is not needed.
                Log.engine.error("not joined with the last one: \(error.localizedDescription)")
                return try await finish(clip.newPart, date: date, session: session, run: run,
                                        interactive: interactive, notifies: notifies,
                                        keepsFootage: keepsFootage)
            }
        }
        if movie.tracks.contains(.microphone) {
            finishingLabel = "mixing…"
            do {
                try await mixMicrophone(into: &movie, config: config)
            } catch {
                Log.engine.error("mic mix-down failed: \(error.localizedDescription)")
                notes.append("The microphone could not be mixed in; "
                    + "it is on a second audio track.")
                if interactive { presentMixdownFailure(error) }
            }
        }
        var file = movie.url
        var gifError: Error?
        if config.format == .gif {
            let frames = Self.gifFrames(clip.duration, config)
            let converts = interactive
                ? confirmLargeGIF(frameEstimate: frames, cancelTitle: "Keep as MP4")
                : frames <= Self.gifFrameWarningThreshold
            if converts {
                finishingLabel = "converting…"
                let gif = movie.url.deletingPathExtension().appendingPathExtension("gif")
                do {
                    try await Self.convert(movie.url, to: gif, config: config,
                                           onProgress: progressSink())
                    file = gif
                } catch {
                    // The recording itself succeeded — keep the MP4 and say
                    // what failed.
                    gifError = error
                    notes.append("Kept as MP4: the GIF conversion failed "
                        + "(\(error.localizedDescription)).")
                }
            } else {
                notes.append("Kept as MP4: more than \(Self.gifFrameWarningThreshold) GIF frames.")
            }
        }
        var source = source
        if clip.earlierCount > 0, let earlier, earlier.manifest.source != source { source = nil }
        let details = await details(of: file, config: config,
                                    source: source ?? Self.sourceName(run: self.run?.mode))
        var url: URL?
        // A movie that should have become a GIF does not replace one.
        if let earlier, gifError == nil {
            url = try ParkedFootage.replace(earlier.manifest.file, with: file)
            if url == nil, clip.earlierCount > 0 {
                // Something happened to the file just now.
                for leftover in Set([file, movie.url]) {
                    try? FileManager.default.removeItem(at: leftover)
                }
                return try await finish(clip.newPart, date: date, session: session, run: run,
                                        interactive: interactive, notifies: notifies,
                                        keepsFootage: keepsFootage)
            }
        }
        let replaced = url == nil ? nil : earlier?.manifest.file.url
        let place = try url ?? store.place(file, in: session.storage, date: date)
        // Only now: until then the MP4 is what a failure would leave.
        if file != movie.url { try? FileManager.default.removeItem(at: movie.url) }
        let saved = store.add(place, recordingID: run, replacing: replaced, details: details)
        if notifies { Notifier.recordingFinished(url: place, mayAsk: interactive) }
        return Finished(file: saved, clip: clip, source: source, notes: notes, gifError: gifError)
    }

    private func mixMicrophone(into movie: inout ClipFinisher.Movie,
                               config: RecordingConfig) async throws {
        try await ClipFinisher.mixMicrophone(into: &movie, gain: Prefs.micGain,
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
                let entry = store.recordings.first { $0.path == movieURL.path }?.details
                let details = await Task.detached {
                    await RecordingDetails(source: entry?.source, ringSeconds: entry?.ringSeconds)
                        .measured(gifURL)
                }.value
                store.add(gifURL, convertedFrom: movieURL, details: details)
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
    func recordRegionRemembered() { perform(.start(.rememberedRegion), origin: .user) }

    /// The previously selected window, re-located by app + title; falls back
    /// to the picker when it is not on screen.
    func recordSelectedWindowRemembered() { perform(.start(.rememberedWindow), origin: .user) }

    /// The last display, but only while the screen arrangement is unchanged —
    /// otherwise the stored id may now mean a different physical screen.
    func recordFullScreenRemembered() { perform(.start(.rememberedDisplay), origin: .user) }

    // MARK: - Selection flows

    func pickScreen() { perform(.start(.pickDisplay), origin: .user) }
    func selectRegion() { perform(.start(.pickRegion), origin: .user) }
    func selectPinnedWindow() { perform(.start(.pickWindow), origin: .user) }

    func cancelSelection() {
        guard phase == .selecting else { return }
        perform(.stop(), origin: .user)
    }

    // The pickers answer once: with a target, or with a cancellation. Only for
    // the user does opening one take the focus.

    private func pickScreen(for origin: CommandOrigin) -> Bool {
        guard let screenPicker else { return false }
        phase = .selecting
        screenPicker.begin(
            activates: origin == .user,
            onCommit: { [weak self] in self?.picked(.display($0)) },
            onCancel: { [weak self] in self?.pickCancelled() })
        return true
    }

    private func selectRegion(for origin: CommandOrigin) -> Bool {
        guard let regionSelector else { return false }
        phase = .selecting
        regionSelector.begin(
            preload: ModeMemory.usableRegion(),
            activates: origin == .user,
            onRegionChanged: { displayID, rect in
                // Remember as soon as it is drawn: cancelling the pick still
                // leaves the region configured for next time.
                ModeMemory.rememberRegion(display: displayID, rect: rect)
            },
            onCommit: { [weak self] in self?.picked(.region($0, $1)) },
            onCancel: { [weak self] in self?.pickCancelled() })
        return true
    }

    private func selectPinnedWindow(for origin: CommandOrigin) -> Bool {
        guard let windowPicker else { return false }
        phase = .selecting
        windowPicker.begin(
            activates: origin == .user,
            onCommit: { [weak self] in self?.picked(.pinnedWindow($0)) },
            onCancel: { [weak self] in self?.pickCancelled() })
        return true
    }

    private func picked(_ request: CaptureRequest) {
        phase = .idle
        launch(request)
    }

    private func pickCancelled() {
        phase = .idle
        startCancelled()
    }

    // MARK: - Internals

    private static func sourceName(run mode: String?) -> String? {
        switch mode {
        case "focused_window": "Focused Window"
        case "window": "Selected Window"
        case "region": "Region"
        case "display": "Display"
        default: nil
        }
    }

    private func begin(target: CaptureTarget, request: CaptureRequest) async throws {
        let config = PresetLibrary.currentConfig
        activeConfig = config
        // Input visualization is drawn into the frames by the engine, so it
        // only needs to be observing before capture starts.
        let overlaySource = Prefs.needsInputOverlay ? inputOverlay?.start() : nil
        let session = try RecordingStore.makeFootageSession(manifest: .init(
            started: Date(), micGain: Prefs.micGain,
            audioBitrateKbps: config.audioBitrateKbps, audioChannels: config.audioChannels,
            source: source ?? Self.sourceName(run: request.modeName),
            ringSeconds: config.ringSeconds > 0 ? config.ringSeconds : nil))
        self.session = session
        clipCount = 0
        lastSaveError = nil
        let engine = ScreenRecorderEngine(target: target, config: config, session: session,
                                          mode: request.modeName,
                                          byAgent: run?.origin.isAgent == true, overlay: overlaySource,
                                          overlayArea: Self.captureArea(for: request))
        engine.onStatsUpdate = { [weak self] stats in
            self?.stats = stats
        }
        // System tore the stream down (window closed in follow-focus mode,
        // stop via the system's capture indicator): run the normal stop path,
        // which finalizes the already-stopped stream's file — then explain
        // the reason unless the user did it deliberately.
        earlyStop = nil
        engine.onAutoStop = { [weak self, weak session] error in
            guard let self, let session, self.session === session else { return }
            if self.phase == .recording {
                self.endedByItself(error)
            } else if self.engine == nil {
                // Still starting; `begin` picks it up.
                self.earlyStop = error
            }
            // Otherwise the user stopped at the same moment — nothing was
            // interrupted, so nothing to explain.
        }
        #if DEBUG
        let frameLimit = UserDefaults.standard.integer(forKey: "debugFrameLimit")
        if frameLimit > 0 { engine.syntheticFrameLimit = frameLimit }
        #endif
        captureAnchor = CaptureAnchorWindow.show()
        do {
            try await engine.start()
            if run?.cancelledBy != nil {
                _ = try? await engine.stop()
                throw CancellationError()
            }
        } catch {
            engine.earlier?.finish()
            throw error
        }
        partStarted = Date()
        self.engine = engine
        onExclusionChange?()
        // So the status item has its final width from the start.
        stats = RecordingStats(buffered: engine.bufferedAtStart,
                               ringLength: TimeInterval(config.ringSeconds))
        phase = .recording
        presentIndicators(for: request)
        if let earlyStop { endedByItself(earlyStop) }
    }

    /// The system tore the stream down (window closed in follow-focus mode,
    /// stop via the system's capture indicator), the encoder broke or the disk
    /// is about to be full: run the normal stop path, which explains the
    /// reason at the end — unless the user did it deliberately.
    private func endedByItself(_ error: Error) {
        if (error as? SCStreamError)?.code == .userStopped {
            finishRecording(by: .user)
        } else {
            finishRecording(by: .system, because: error)
        }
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
                    self?.windowReturn.cancel()
                    self?.setPause { $0.pinnedWindowGone = true }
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
            // More than one app: its name would say too little.
            if let name = source, window.owningApplication?.applicationName != name { source = nil }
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
            retargetPinned(wasGone: false)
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
        currentPinned?.windowID = windowID
        currentPinned?.frame = frame
        currentPinnedDisplayID = Self.screenContaining(frame)?.displayID ?? currentPinnedDisplayID
        passepartout?.update(hole: Self.pinnedHole(windowFrame: frame,
                                                   norm: selection.normalizedRect))
        // Until the engine has been pointed at the window the recording is paused, and
        // says so.
        retargetPinned(wasGone: true)
    }

    private func retargetPinned(wasGone: Bool) {
        guard let engine else { return }
        windowReturn.start(wasGone: wasGone, find: { [weak self] in
            guard let content = try? await SCShareableContent
                    .excludingDesktopWindows(true, onScreenWindowsOnly: true),
                  let self, let selection = self.currentPinned,
                  let screen = Self.screenContaining(selection.frame),
                  let window = content.windows.first(where: { $0.windowID == selection.windowID }),
                  let display = content.displays.first(where: { $0.displayID == screen.displayID })
            else { return nil as PinnedTarget? }
            return PinnedTarget(window: window, display: display, sourceRect: Self.pinnedSourceRect(
                windowFrame: selection.frame, norm: selection.normalizedRect, screen: screen))
        }, apply: { [weak self] target in
            guard self?.engine === engine, self?.phase == .recording else { return }
            engine.retarget(window: target.window, display: target.display, sourceRect: target.sourceRect)
        }, resume: { [weak self] in
            // A pause by command survives this.
            guard let self, self.engine === engine else { return }
            setPause { $0.pinnedWindowGone = false }
        })
    }

    private struct PinnedTarget {
        let window: SCWindow, display: SCDisplay, sourceRect: CGRect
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
        NSApp.activate()
        let alert = NSAlert.screc()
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
        let alert = NSAlert.screc()
        alert.messageText = "Convert a long recording to GIF?"
        alert.informativeText = "This is up to \(frameEstimate) GIF frames. The conversion "
            + "holds every frame in memory, can take a while, and the file will be "
            + "large — GIF works best for clips of a few seconds."
        alert.addButton(withTitle: "Convert Anyway")
        alert.addButton(withTitle: cancelTitle)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func presentError(_ error: Error, title: String = "screc couldn't record") {
        present(.init(title: title, text: error.localizedDescription))
    }

    private func present(_ message: RecordingOutcome.Message) {
        NSApp.activate()
        let alert = NSAlert.screc()
        alert.messageText = message.title
        alert.informativeText = message.text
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

extension AppState.Command {
    fileprivate var rule: (kind: CommandRules.Command, recordingID: String?) {
        switch self {
        case .start: (.start, nil)
        case .pause(let id): (.pause, id)
        case .resume(let id): (.resume, id)
        case .stop(let id): (.stop, id)
        case .save(let id): (.save, id)
        }
    }
}

extension AppState.CaptureRequest {
    /// As agents know it.
    var modeName: String {
        switch self {
        case .focusedWindow: "focused_window"
        case .display: "display"
        case .region: "region"
        case .pinnedWindow: "window"
        }
    }
}
