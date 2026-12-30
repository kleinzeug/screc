import AppKit
import KeyboardShortcuts
@preconcurrency import UserNotifications

/// One shortcut per capture mode. Each ships with a default; rebinding in
/// Settings overrides it, and clearing the override restores the default.
extension KeyboardShortcuts.Name {
    static let recordSelectedWindow = Self("recordSelectedWindow",
                                           default: .init(.eight, modifiers: [.command, .shift]))
    static let recordFocusedWindow = Self("recordFocusedWindow",
                                          default: .init(.eight, modifiers: [.command, .option, .shift]))
    static let recordFullScreen = Self("recordFullScreen",
                                       default: .init(.nine, modifiers: [.command, .shift]))
    static let recordRegion = Self("recordRegion",
                                   default: .init(.nine, modifiers: [.command, .option, .shift]))
    /// Completes the row: 8 starts window modes, 9 area modes, 0 is the
    /// start/stop pair.
    static let stopRecording = Self("stopRecording",
                                    default: .init(.zero, modifiers: [.command, .shift]))
    /// The ⌥ variant of stop, matching the ⌥-click on the status item.
    static let pauseRecording = Self("pauseRecording",
                                     default: .init(.zero, modifiers: [.command, .option, .shift]))
    /// The right-click on the status item, as a hotkey: repeat the last
    /// capture with everything that mode remembered, no picker, no menu.
    static let recordLast = Self("recordLast",
                                 default: .init(.zero, modifiers: [.command, .option]))
    /// A second key for the same stop. ⌘⇧0 completes the 8/9/0 row, but Esc
    /// is where the hand goes for "get me out of this" — and neither is
    /// claimed by the system (macOS reserves ⌘⌥⎋ for Force Quit, not ⌘⎋).
    static let stopRecordingEscape = Self("stopRecordingEscape",
                                          default: .init(.escape, modifiers: [.command]))

    /// The ⌥⇧-click on the status item, as a hotkey. ⌘⌃⇧ rather than another
    /// ⌥ combination because those are taken by pause and repeat.
    static let saveAndContinue = Self("saveAndContinue",
                                      default: .init(.zero, modifiers: [.command, .control, .shift]))

    static let allRecordingShortcuts: [(name: Self, label: String)] = [
        (.recordFocusedWindow, "Focused Window"),
        (.recordSelectedWindow, "Selected Window"),
        (.recordRegion, "Screen Region"),
        (.recordFullScreen, "Full Screen"),
        (.recordLast, "Repeat Last Capture"),
        (.stopRecording, "Stop recording"),
        (.stopRecordingEscape, "Stop recording (alternate)"),
        (.pauseRecording, "Pause / Resume"),
        (.saveAndContinue, "Save and continue"),
    ]
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let permissions = PermissionManager()
    private var store: RecordingStore!
    private var state: AppState!
    private var windowManager: WindowManager!
    private var statusItemController: StatusItemController!
    private var regionController: RegionSelectionController!
    private var windowPicker: WindowPickController!
    private var screenPicker: ScreenPickController!
    private var passepartout: PassepartoutController!
    private var windowTracker: FocusedWindowTracker!
    private var pinnedTracker: PinnedWindowTracker!
    private var countdownController: CountdownController!
    private var inputOverlayController: InputOverlayController!
    private var agents: AgentController!
    private var live: LiveController!
    #if SELF_UPDATE
    private let updater = Updater()
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        permissions.refresh()
        store = RecordingStore()
        Task { [store] in await store!.recoverFootage() }
        state = AppState(store: store)
        regionController = RegionSelectionController()
        state.regionSelector = regionController
        windowPicker = WindowPickController()
        state.windowPicker = windowPicker
        screenPicker = ScreenPickController()
        state.screenPicker = screenPicker
        passepartout = PassepartoutController()
        state.passepartout = passepartout
        windowTracker = FocusedWindowTracker()
        state.windowTracker = windowTracker
        pinnedTracker = PinnedWindowTracker()
        state.pinnedTracker = pinnedTracker
        countdownController = CountdownController()
        state.countdown = countdownController
        inputOverlayController = InputOverlayController()
        state.inputOverlay = inputOverlayController
        agents = AgentController(state: state, store: store)
        live = LiveController(state: state)
        windowManager = WindowManager(state: state, permissions: permissions, store: store,
                                      agents: agents, live: live)
        statusItemController = StatusItemController(
            state: state,
            permissions: permissions,
            windowManager: windowManager,
            store: store
        )

        statusItemController.agents = agents
        statusItemController.live = live
        #if DEBUG
        agents.debugStatusItem = statusItemController
        #endif
        agents.applySetting()
        #if DEBUG
        LiveDebug.start(live, state: state)
        #endif

        UNUserNotificationCenter.current().delegate = self
        registerShortcuts()

        let onboarded = UserDefaults.standard.bool(forKey: DefaultsKey.hasCompletedOnboarding)
        if !onboarded || !permissions.granted {
            windowManager.showOnboarding()
        }
        #if SELF_UPDATE
        updater.isIdle = { [weak self] in self?.state.phase == .idle }
        statusItemController.updater = updater
        updater.start()
        #endif
    }

    #if SELF_UPDATE
    func applicationWillTerminate(_ notification: Notification) { updater.quit() }
    #endif

    /// While a recording runs, any of the four shortcuts stops it — the same
    /// toggle behavior as clicking the status item.
    private func registerShortcuts() {
        func bind(_ name: KeyboardShortcuts.Name, _ action: @escaping (AppState) -> Void) {
            KeyboardShortcuts.onKeyUp(for: name) { [weak self] in
                guard let self else { return }
                guard self.permissions.granted else {
                    // A silent no-op reads as "the hotkey is broken" — show
                    // what is actually missing instead.
                    self.windowManager.showOnboarding()
                    return
                }
                switch self.state.phase {
                case .recording: self.state.stopRecording()
                case .countdown: self.state.cancelCountdown() // toggle semantics
                case .idle: action(self.state)
                case .selecting, .finishing: break
                }
            }
        }
        bind(.recordFocusedWindow) { $0.record(.focusedWindow) }
        bind(.recordSelectedWindow) { $0.recordSelectedWindowRemembered() }
        bind(.recordRegion) { $0.recordRegionRemembered() }
        bind(.recordFullScreen) { $0.recordFullScreenRemembered() }
        // Same target as the primary (right-)click: whichever mode ran last,
        // started straight away. Inherits the toggle semantics above, so the
        // one key both starts and stops.
        bind(.recordLast) { $0.recordDefault() }

        KeyboardShortcuts.onKeyUp(for: .pauseRecording) { [weak self] in
            self?.state.togglePause()
        }
        KeyboardShortcuts.onKeyUp(for: .saveAndContinue) { [weak self] in
            self?.state.saveAndContinue()
        }

        // Stop is available regardless of how the recording was started, and
        // doubles as an escape from a picker or a countdown that is still
        // open. Two keys, one behavior — binding both here rather than
        // chaining them keeps either one working if the other is cleared.
        for name in [KeyboardShortcuts.Name.stopRecording, .stopRecordingEscape] {
            KeyboardShortcuts.onKeyUp(for: name) { [weak self] in
                guard let self else { return }
                switch self.state.phase {
                case .recording: self.state.stopRecording()
                case .selecting: self.state.cancelSelection()
                case .countdown: self.state.cancelCountdown()
                case .idle, .finishing: break
                }
            }
        }
    }

    /// A quit while recording (menu, ⌘Q, logout, shutdown) must never tear
    /// down the recording or a save still being written. Stop, wait for the
    /// files to land, then let go. (Footage a kill leaves behind is recovered
    /// at the next launch.)
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if state.phase == .countdown {
            state.cancelCountdown()
        }
        if state.phase == .recording {
            state.stopRecording()
        }
        guard state.phase == .finishing else { return .terminateNow }
        terminationReplyPending = true
        state.onReturnToIdle = { [weak self] in self?.replyToPendingTermination() }
        // Safety net: a hung finalization must not make the app unquittable.
        // A long recording may take its time, though.
        Task { [weak self] in
            var watch = StallWatch(limit: 30)
            while let self, self.terminationReplyPending,
                  !watch.isStalled(self.state.finishingActivity,
                                   at: ProcessInfo.processInfo.systemUptime) {
                try? await Task.sleep(for: .seconds(1))
            }
            self?.replyToPendingTermination()
        }
        return .terminateLater
    }

    private var terminationReplyPending = false

    private func replyToPendingTermination() {
        guard terminationReplyPending else { return }
        terminationReplyPending = false
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    // Clicking the "Recording saved" banner opens the file.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let path = response.notification.request.content.userInfo["path"] as? String
        Task { @MainActor in
            if let path {
                RecordingOpener.open(URL(fileURLWithPath: path))
            }
        }
        completionHandler()
    }

    // Show banners even while screc is the active app.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler:
                                                @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }
}
