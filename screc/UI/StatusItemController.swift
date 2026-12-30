import AppKit
import KeyboardShortcuts

/// The menu-bar shell. A raw NSStatusItem (SwiftUI's MenuBarExtra cannot
/// distinguish click buttons nor render 9 pt stats text):
///  - LEFT-click  → options menu
///  - RIGHT-click → primary action (start with the remembered default mode /
///    stop / cancel selection)
///  - while recording the item expands with compact fixed-width live stats
///    placed LEFT of the icon (`imageTrailing`): status items grow leftward,
///    so the icon — the click target — never moves between start and stop.
///  - further left, zones with an action of their own (`StatusZones`)
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let state: AppState
    private let permissions: PermissionManager
    private let windowManager: WindowManager
    private let store: RecordingStore
    private let statusItem: NSStatusItem
    private var modeEntries: [ModeEntry] = []
    private var altTimer: Timer?
    private var altActive = false
    private var hasAppliedAlt = false
    /// The zones on screen now, and what assistive tools were told about them.
    private var zones = StatusZones()
    private var describedZones: ZoneDescription?
    private var toolTip: NSView.ToolTipTag?
    /// Where the mouse went down, by the layout of that moment. Zones can come
    /// and go before it is released.
    private var pressed: (zone: StatusZones.Zone, time: TimeInterval, window: Int)?
    /// Whose popover was open then.
    private var wasOpen: StatusZones.Zone?
    private var pressMonitor: Any?

    private(set) var agentPopover: AgentPopover?

    /// Whose watching and questions the item shows.
    var agents: AgentController? {
        didSet {
            agentPopover = agents.map(AgentPopover.init)
            agents?.onAttentionChange = { [weak self] in self?.updateAppearance() }
            updateAppearance()
        }
    }

    private(set) var liveItem: LiveItem?

    var live: LiveController? {
        didSet {
            liveItem = live.map(LiveItem.init)
            liveItem?.onChange = { [weak self] in self?.updateAppearance() }
            liveItem?.openSettings = { [weak self] in self?.windowManager.showSettings(tab: .broadcast) }
            updateAppearance()
        }
    }

    init(state: AppState, permissions: PermissionManager,
         windowManager: WindowManager, store: RecordingStore) {
        self.state = state
        self.permissions = permissions
        self.windowManager = windowManager
        self.store = store
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        pressMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                self?.notePress(event)
                return event
            }
        state.onChange = { [weak self] in self?.updateAppearance() }
        permissions.onChange = { [weak self] in self?.updateAppearance() }
        updateAppearance()
    }

    // MARK: - Appearance

    /// Everything the item's appearance depends on.
    struct Look {
        var phase = AppState.Phase.idle
        var stats = RecordingStats()
        var saveFeedback: AppState.SaveFeedback?
        var finishingLabel = "saving…"
        var isPermitted = true
        /// Only shown while recording.
        var zones = StatusZones()
        /// Agents that watch, by name.
        var watching: [String] = []
        var questions = 0
    }

    private var currentLook: Look {
        #if DEBUG
        if let debugLook { return debugLook }
        #endif
        var zones = StatusZones(agent: agentZone)
        liveItem?.addZones(to: &zones)
        return Look(phase: state.phase, stats: state.stats, saveFeedback: state.saveFeedback,
                    finishingLabel: state.finishingLabel, isPermitted: permissions.granted,
                    zones: zones,
                    watching: agents?.watching.map(\.label) ?? [],
                    questions: agents?.openQuestions ?? 0)
    }

    /// Watching is the more important thing to know.
    private var agentZone: StatusZones.Agent? {
        guard let agents else { return nil }
        if !agents.watching.isEmpty { return .watching }
        return agents.openQuestions > 0 ? .question : nil
    }

    #if DEBUG
    /// Instead of what screc is doing, for pictures.
    var debugLook: Look? { didSet { updateAppearance() } }
    var debugMenuTitles: [String] { buildMenu().items.map(\.title) }
    /// The recordings' part of the menu, and what a submenu holds.
    var debugMenu: NSMenu { buildMenu() }
    var debugButton: NSStatusBarButton? { statusItem.button }
    var debugZones: (zones: StatusZones, start: CGFloat) {
        (zones, statusItem.button.map(stripStart) ?? 0)
    }
    func debugToolTip(at x: CGFloat) -> String {
        guard let button = statusItem.button else { return "" }
        return button.toolTip ?? view(button, stringForToolTip: toolTip ?? 0,
                                      point: NSPoint(x: x, y: 5), userData: nil)
    }
    #endif

    private func updateAppearance() {
        guard let button = statusItem.button else { return }
        let look = currentLook
        zones = look.phase == .recording ? look.zones : StatusZones()
        defer {
            describeZones(look, on: button)
            // After the layout: their zones may have moved.
            agentPopover?.refresh()
        }
        if look.phase != .recording {
            closePopovers()
        }
        switch look.phase {
        case .recording:
            button.image = Icons.recordingStop
            button.imagePosition = .imageTrailing
            let stats = Self.statsTitle(look.stats)
            let title = look.saveFeedback.map {
                Self.feedbackTitle($0, width: stats.size().width)
            } ?? stats
            if let strip = zones.title {
                let whole = NSMutableAttributedString(attributedString: strip)
                whole.append(title)
                // Half a point more than usual: in the taller line the text would sink.
                whole.addAttribute(.baselineOffset, value: 1, range: NSRange(
                    location: strip.length, length: title.length))
                button.attributedTitle = whole
            } else {
                button.attributedTitle = title
            }
            // One tip for the whole item would cover the ones of the zones.
            button.toolTip = zones.width > 0 ? nil : Self.recordingToolTip
            button.setAccessibilityLabel(look.stats.isPaused
                ? "screc, recording paused, click to stop, option-click to resume, "
                    + "option-shift-click to save and continue"
                : "screc, recording, click to stop, option-click to pause, "
                    + "option-shift-click to save and continue")
        case .finishing:
            button.image = Icons.saving
            button.imagePosition = .imageTrailing
            button.attributedTitle = Self.smallTitle(look.finishingLabel + " ")
            button.toolTip = "screc — finalizing recording"
            button.setAccessibilityLabel("screc, \(look.finishingLabel)")
        case .selecting:
            button.image = Icons.selecting
            button.imagePosition = .imageOnly
            button.attributedTitle = NSAttributedString(string: "")
            button.toolTip = "screc — make a selection (Esc cancels)"
            button.setAccessibilityLabel("screc, choosing what to record")
        case .countdown:
            button.image = Icons.selecting
            button.imagePosition = .imageOnly
            button.attributedTitle = NSAttributedString(string: "")
            button.toolTip = "screc — recording starts shortly, click to cancel"
            button.setAccessibilityLabel("screc, countdown running, click to cancel")
        case .idle:
            button.image = look.isPermitted ? Icons.readyRedDot : Icons.recordNoPermission
            button.imagePosition = .imageOnly
            button.attributedTitle = NSAttributedString(string: "")
            button.toolTip = look.isPermitted
                ? "screc — right-click to record \(modeDescription), left-click for the menu"
                : "screc — screen-recording permission needed"
            button.setAccessibilityLabel(look.isPermitted
                ? "screc, ready to record"
                : "screc, screen-recording permission needed")
        }
    }

    // MARK: - Zones

    private struct ZoneDescription: Equatable {
        var zones: StatusZones
        var width: CGFloat
        var labels: [String]
    }

    /// Where the strip of zones begins: with the title, which fills the item up
    /// to the icon.
    private func stripStart(in button: NSStatusBarButton) -> CGFloat {
        button.cell?.titleRect(forBounds: button.bounds).minX ?? 0
    }

    private func notePress(_ event: NSEvent) {
        guard let button = statusItem.button, let window = event.window, isItem(window)
        else { return }
        // A copy has the layout of the original, so the place in its window is
        // the place in ours.
        let place = StatusZones.place(of: event.locationInWindow, pointer: NSEvent.mouseLocation,
                                      in: window.frame)
        pressed = (place.map { zone(at: $0, in: button) } ?? .main, event.timestamp,
                   window.windowNumber)
        // Whatever the click does; a second one on the zone only closes it.
        wasOpen = agentPopover?.wasShown(at: event) == true ? .agent
            : nil
        closePopovers()
    }

    /// The item's own window, or its copy in the menu bar of another display. Not
    /// documented is through which of them a click on a copy arrives.
    private func isItem(_ window: NSWindow) -> Bool {
        guard let own = statusItem.button?.window else { return false }
        return window === own || StatusZones.isCopy(window.frame, of: own.frame,
                                                    screens: NSScreen.screens.map(\.frame))
    }

    /// Only the horizontal position counts: the item's window is taller than its
    /// button, and people throw the pointer against the top of the screen.
    private func zone(at location: NSPoint, in button: NSStatusBarButton) -> StatusZones.Zone {
        let x = button.convert(location, from: nil).x
        // An event without a proper place must not land in the leftmost zone.
        guard location != .zero, x >= 0, x < button.bounds.maxX else { return .main }
        return zones.zone(at: x, start: stripStart(in: button))
    }

    /// The zone of the click that is being handled. Everything that is not
    /// clearly a click on another zone is one on the main zone, because that
    /// one has to stop the recording under all circumstances: key presses,
    /// assistive tools, and events that did not come through the monitor.
    /// Nil if the zone went away under the pointer: whoever aimed at it did not
    /// want to stop.
    private func clickedZone() -> StatusZones.Zone? {
        defer { pressed = nil }
        guard let pressed, pressed.zone != .main, let event = NSApp.currentEvent,
              event.type == .leftMouseUp || event.type == .rightMouseUp,
              event.window?.windowNumber == pressed.window, event.timestamp >= pressed.time
        else { return .main }
        return zones.strip.contains { $0.zone == pressed.zone } ? pressed.zone : nil
    }

    private func perform(_ zone: StatusZones.Zone, modifiers: NSEvent.ModifierFlags = []) {
        let wasOpen = wasOpen
        self.wasOpen = nil
        switch zone {
        case .main:
            switch RecordingClick.decide(modifiers) {
            case .stop: state.stopRecording()
            case .togglePause: state.togglePause()
            case .saveAndContinue: state.saveAndContinue()
            }
        case .agent:
            guard wasOpen != .agent, let rect = place(of: .agent) else { return closePopovers() }
            closePopovers()
            statusItem.button.map { agentPopover?.show(at: rect, of: $0) }
        case .broadcast:
            guard let rect = place(of: .broadcast), let window = statusItem.button?.window else { return }
            closePopovers()
            liveItem?.openMenu(at: NSPoint(x: window.frame.minX + rect.minX, y: window.frame.minY - 4))
        }
    }

    private func label(of zone: StatusZones.Zone, _ look: Look) -> String {
        switch zone {
        case .broadcast:
            var parts = [look.zones.viewers > 0 ? "\(look.zones.viewers) watching the broadcast" : "Broadcast, nobody is watching"]
            if look.zones.waiting > 0 {
                parts.append("\(look.zones.waiting) waiting to be let in")
            }
            if look.zones.atDoor > 0 { parts.append("\(look.zones.atDoor) at the door") }
            switch look.zones.broadcast {
            case .copied: parts = ["Link copied"]
            case .paused: parts.append("paused")
            case .unreachable: parts.append("nobody can join: no relay can be reached, check the internet connection")
            case .ready, nil: break
            }
            return parts.joined(separator: ", ")
        case .agent:
            var parts: [String] = []
            if !look.watching.isEmpty {
                parts.append(look.watching.formatted(.list(type: .and))
                    + (look.watching.count == 1 ? " is watching" : " are watching"))
            }
            if look.questions > 0 {
                parts.append(look.questions == 1 ? "1 agent question"
                    : "\(look.questions) agent questions")
            }
            return parts.joined(separator: ", ")
        case .main:
            return look.stats.isPaused ? "Stop recording, paused" : "Stop recording"
        }
    }

    /// Tooltips and accessibility, zone by zone. Without zones the item is one
    /// button, as it has always been.
    private func describeZones(_ look: Look, on button: NSStatusBarButton) {
        guard zones.width > 0 else {
            guard describedZones != nil else { return }
            describedZones = nil
            if let toolTip { button.removeToolTip(toolTip) }
            toolTip = nil
            button.setAccessibilityChildren(nil)
            return
        }
        button.layoutSubtreeIfNeeded()
        let all = zones.strip.map(\.zone) + [.main]
        let description = ZoneDescription(zones: zones, width: button.bounds.width,
                                          labels: all.map { label(of: $0, look) })
        button.setAccessibilityLabel((button.accessibilityLabel() ?? "screc")
            + ", " + description.labels.dropLast().joined(separator: ", "))
        guard description != describedZones else { return }
        describedZones = description

        if let toolTip { button.removeToolTip(toolTip) }
        toolTip = button.addToolTip(button.bounds, owner: self, userData: nil)

        var x: CGFloat = 0
        let start = stripStart(in: button)
        var end = start
        button.setAccessibilityChildren(all.enumerated().map { index, zone in
            end = zone == .main ? button.bounds.maxX : end + zones.strip[index].width
            defer { x = end }
            var menu: (@MainActor () -> Void)?
            if zone == .broadcast { menu = { [weak self] in self?.perform(zone) } }
            return StatusZoneElement(
                label: description.labels[index],
                help: zone == .main ? "Stops the recording" : "",
                frame: NSRect(x: x, y: 0, width: end - x, height: button.bounds.height),
                parent: button, menu: menu) { [weak self] in self?.perform(zone) }
        })
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                    userData: UnsafeMutableRawPointer?) -> String {
        guard let button = statusItem.button, let labels = describedZones?.labels else { return "" }
        // Like clicks, tooltips may be asked for at the centre of the item.
        let pointer = button.window.flatMap {
            StatusZones.pointer(NSEvent.mouseLocation, in: $0.frame)
        }
        let x = pointer.map { button.convert($0, from: nil).x } ?? point.x
        let zone = zones.zone(at: x, start: stripStart(in: button))
        guard zone != .main, let index = zones.strip.firstIndex(where: { $0.zone == zone }) else {
            return Self.recordingToolTip
        }
        return "screc — " + labels[index]
    }

    /// Nil if it is not shown.
    private func place(of wanted: StatusZones.Zone) -> NSRect? {
        guard let button = statusItem.button else { return nil }
        var x = stripStart(in: button)
        for (zone, width) in zones.strip {
            if zone == wanted {
                return NSRect(x: x, y: 0, width: width, height: button.bounds.height)
            }
            x += width
        }
        return nil
    }

    private func closePopovers() {
        agentPopover?.close()
        liveItem?.closeMenu()
    }

    @objc private func answerAgents() { agents?.focusQuestions() }

    private var modeDescription: String {
        switch state.defaultMode {
        case .window: "the focused window"
        case .display: "the full screen"
        case .region: "the last region"
        case .pinned: "the pinned window"
        }
    }

    private static let recordingToolTip = "screc — click to stop, ⌥-click to pause/resume, "
        + "⌥⇧-click to save and continue"

    /// Fixed-width stats: every numeric field is padded with figure spaces
    /// (digit-width in the monospaced-digit font), so the item's width never
    /// bounces while recording.
    private static func statsTitle(_ stats: RecordingStats) -> NSAttributedString {
        let megabytes = Double(stats.bytesWritten) / 1_048_576
        var time = pad(format(duration: stats.duration), to: 5)
        if stats.ringLength > 0 {
            // "3:12 / 5:00" — the maximum also sets the width.
            let limit = format(duration: stats.ringLength)
            time = pad(format(duration: stats.buffered), to: limit.count) + " / " + limit
        }
        var parts = [
            time,
            pad(String(format: "%.1f", megabytes), to: 5) + " MB",
            pad(stats.isPaused ? "paused" : pad("\(Int(stats.framesPerSecond))", to: 2) + "fps",
                to: 6),
        ]
        if stats.framesDropped > 0 {
            parts.append(pad("\(stats.framesDropped)", to: 3) + " drop")
        }
        return smallTitle(parts.joined(separator: " · ") + " ")
    }

    /// "✓ saved", right-aligned in the width of the stats it covers, so the
    /// item does not jump.
    private static func feedbackTitle(_ feedback: AppState.SaveFeedback,
                                      width: CGFloat) -> NSAttributedString {
        let text = feedback == .saved ? "✓ saved " : "⚠︎ not saved "
        // One space, kerned to take up what is left.
        let title = NSMutableAttributedString(attributedString: smallTitle("\u{2007}" + text))
        title.addAttribute(.kern, value: max(width - title.size().width, 0),
                           range: NSRange(location: 0, length: 1))
        return title
    }

    private static func pad(_ text: String, to width: Int) -> String {
        text.count >= width
            ? text
            : String(repeating: "\u{2007}", count: width - text.count) + text
    }

    private static func smallTitle(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
            .baselineOffset: 0.5,
        ])
    }

    private static func format(duration: TimeInterval) -> String {
        let total = Int(duration.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }

    @MainActor
    private enum Icons {
        /// Idle: the classic "● REC" badge (red dot only when operational;
        /// hollow dot while the screen-recording permission is missing).
        /// Recording: ring + monochrome stop square. Custom-drawn (a template
        /// image can't mix an adaptive label color with a fixed red dot);
        /// dynamic colors resolve at draw time, so light/dark menu bars work.
        static let readyRedDot = recBadge(hollowDot: false)
        static let recordNoPermission = recBadge(hollowDot: true)
        static let recordingStop = ringIcon(center: .stopSquare)

        private static func recBadge(hollowDot: Bool) -> NSImage {
            let font = NSFont.systemFont(ofSize: 11, weight: .heavy)
            let text = NSAttributedString(string: "REC", attributes: [
                .font: font,
                .foregroundColor: NSColor.labelColor,
                .kern: 0.6,
            ])
            let textSize = text.size()
            let dot: CGFloat = 8
            let gap: CGFloat = 4
            let size = NSSize(width: dot + gap + textSize.width.rounded(.up) + 2,
                              height: 18)
            let image = NSImage(size: size, flipped: false) { rect in
                let dotRect = NSRect(x: 1, y: (rect.height - dot) / 2,
                                     width: dot, height: dot)
                if hollowDot {
                    NSColor.labelColor.setStroke()
                    let ring = NSBezierPath(ovalIn: dotRect.insetBy(dx: 0.75, dy: 0.75))
                    ring.lineWidth = 1.5
                    ring.stroke()
                } else {
                    NSColor.systemRed.setFill()
                    NSBezierPath(ovalIn: dotRect).fill()
                }
                text.draw(at: NSPoint(x: 1 + dot + gap,
                                      y: (rect.height - textSize.height) / 2))
                return true
            }
            image.isTemplate = false
            return image
        }

        static let saving: NSImage = {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            let image = NSImage(systemSymbolName: "hourglass",
                                accessibilityDescription: "Saving")!
                .withSymbolConfiguration(config)!
            image.isTemplate = true
            return image
        }()

        /// In front of a recording while ⌥, ⌘ or ⇧ is held. Template images,
        /// so they follow light and dark mode and the highlight.
        static let trash = rowSymbol("trash", "Delete")
        static let magnifier = rowSymbol("magnifyingglass", "Reveal in Finder")

        static let frames = rowSymbol("film", "Edit Frames")
        /// No symbol says GIF, so this one is drawn: a small picture with the word in it.
        static let gif: NSImage? = {
            let image = NSImage(size: NSSize(width: 18, height: 13), flipped: false) { rect in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: "GIF", attributes: [
                    .font: NSFont.systemFont(ofSize: 7.5, weight: .heavy), .foregroundColor: NSColor.black]))
                let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                NSColor.black.setStroke()
                NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 2.5, yRadius: 2.5).stroke()
                context.textPosition = CGPoint(x: rect.midX - ink.midX, y: rect.midY - ink.midY)
                CTLineDraw(line, context)
                return true
            }
            image.isTemplate = true
            image.accessibilityDescription = "Convert to GIF"
            return image
        }()

        private static func rowSymbol(_ name: String, _ description: String) -> NSImage? {
            let image = NSImage(systemSymbolName: name, accessibilityDescription: description)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
            image?.isTemplate = true
            return image
        }

        static let selecting: NSImage = {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            let image = NSImage(systemSymbolName: "viewfinder",
                                accessibilityDescription: "Selecting")!
                .withSymbolConfiguration(config)!
            image.isTemplate = true
            return image
        }()

        private enum CenterGlyph { case stopSquare }

        private static func ringIcon(center glyph: CenterGlyph) -> NSImage {
            let image = NSImage(size: NSSize(width: 18, height: 18),
                                flipped: false) { rect in
                let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 1.75, dy: 1.75))
                ring.lineWidth = 1.5
                NSColor.labelColor.setStroke()
                ring.stroke()
                switch glyph {
                case .stopSquare:
                    NSColor.labelColor.setFill()
                    NSBezierPath(roundedRect: rect.insetBy(dx: 5.75, dy: 5.75),
                                 xRadius: 1.5, yRadius: 1.5).fill()
                }
                return true
            }
            image.isTemplate = false
            return image
        }
    }

    // MARK: - Click routing (left = menu, right = record; ANY click stops)

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if state.phase == .recording {
            if let zone = clickedZone() {
                let event = NSApp.currentEvent
                perform(zone, modifiers: event?.modifierFlags ?? [])
            }
            return
        }
        if state.phase == .countdown {
            state.cancelCountdown()
            return
        }
        if NSApp.currentEvent?.type == .rightMouseUp {
            primaryAction()
        } else {
            showMenu()
        }
    }

    private func primaryAction() {
        switch state.phase {
        case .recording:
            state.stopRecording()
        case .idle:
            if permissions.granted {
                state.recordDefault()
            } else {
                windowManager.showOnboarding()
            }
        case .selecting:
            state.cancelSelection()
        case .countdown:
            state.cancelCountdown()
        case .finishing:
            break
        }
    }

    // MARK: - Menu

    private func showMenu() {
        let menu = buildMenu()
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
    }

    func menuWillOpen(_ menu: NSMenu) {
        startAltTracking()
    }

    func menuDidClose(_ menu: NSMenu) {
        stopAltTracking()
        modeEntries.removeAll()
        statusItem.menu = nil
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        // While recording there is no menu; the agents' zone is the place then.
        if let questions = agents?.openQuestions, questions > 0 {
            menu.addItem(item("Agent Questions (\(questions))", action: #selector(answerAgents)))
            menu.addItem(.separator())
        }
        switch state.phase {
        case .recording:
            let stop = item("Stop Recording", action: #selector(stopFromMenu))
            stop.setShortcut(for: .stopRecording)
            menu.addItem(stop)
            // ⌥ swaps it for pause/resume — same in-place mechanism as the
            // mode entries (isAlternate would need a shared key equivalent).
            modeEntries.removeAll()
            modeEntries.append(ModeEntry(
                item: stop,
                plainTitle: "Stop Recording",
                configuredTitle: state.isUserPaused ? "Resume Recording" : "Pause Recording",
                pickerAction: #selector(stopFromMenu),
                instantAction: #selector(togglePauseFromMenu)))
            applyAlt(NSEvent.modifierFlags.contains(.option))
            let save = item(state.stats.ringLength > 0
                ? "Save Last \(RecordingConfig.ringLabel(Int(state.stats.ringLength))) and Continue"
                : "Save and Continue", action: #selector(saveFromMenu))
            save.setShortcut(for: .saveAndContinue)
            menu.addItem(save)
            if let error = state.lastSaveError {
                let row = item("Last save failed: \(error)", action: nil)
                row.isEnabled = false
                menu.addItem(row)
            }
        case .finishing:
            let saving = item(state.finishingLabel.capitalized, action: nil)
            saving.isEnabled = false
            menu.addItem(saving)
        case .selecting:
            menu.addItem(item("Cancel Selection", action: #selector(cancelSelection)))
        case .countdown:
            menu.addItem(item("Cancel Countdown", action: #selector(cancelCountdown)))
        case .idle:
            menu.addItem(NSMenuItem.sectionHeader(title: "Start Recording"))
            // Each mode gets a plain entry (ask me) and an ⌥ alternate that
            // reuses what the mode last recorded. The checkmark marks the
            // mode the primary click and the status item repeat.
            addModeItems(to: menu)
        }

        addRecordings(to: menu)

        menu.addItem(.separator())
        if !permissions.granted {
            menu.addItem(item("Grant Screen Recording Access…",
                              action: #selector(openOnboarding)))
        }
        addSettings(to: menu)
        #if SELF_UPDATE
        addUpdate(to: menu)
        #endif
        menu.addItem(item("About screc v\(BuildFlavor.versionAndBranch)…", action: #selector(openAbout)))
        menu.addItem(.separator())
        // Quitting mid-recording is safe (the app delegate finalizes the file
        // first) — the label just says so.
        menu.addItem(item(state.phase == .recording ? "Stop & Quit screc" : "Quit screc",
                          action: #selector(quit), key: "q"))
        return menu
    }

    /// So many recordings are directly in the menu.
    private static let recordingsLimit = 8
    /// Keep the submenu skimmable; overflow is a disabled "… and N more" row
    /// plus the Finder escape hatch.
    private static let otherMenuLimit = 25

    /// All recordings by age: the newest directly, the rest in a submenu.
    private func addRecordings(to menu: NSMenu) {
        store.validate()
        let all = store.allRecordings()
        guard !all.isEmpty else { return }
        menu.addItem(.separator())
        let outlook = RingOutlook()
        addGroups(of: all.prefix(Self.recordingsLimit), outlook, to: menu)

        let others = all.dropFirst(Self.recordingsLimit)
        if !others.isEmpty {
            let parent = item("Other Recordings (\(others.count))", action: nil)
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            addGroups(of: others.prefix(Self.otherMenuLimit), outlook, to: submenu)
            if others.count > Self.otherMenuLimit {
                let more = item("… and \(others.count - Self.otherMenuLimit) more", action: nil)
                more.isEnabled = false
                submenu.addItem(more)
            }
            submenu.addItem(.separator())
            let size = ByteCountFormatter.string(
                fromByteCount: others.reduce(0) { $0 + $1.bytes }, countStyle: .file)
            // Exactly those of this submenu: the ones above stay.
            let clear = item(Prefs.storageChoice == "tmp" ? "Clear These \(others.count) (frees \(size))"
                : "Clear These \(others.count) (\(size))…", action: #selector(clearOthers(_:)))
            clear.representedObject = others.map(\.url)
            submenu.addItem(clear)
            submenu.addItem(item("Open Folder in Finder", action: #selector(openStorageFolder)))
            parent.submenu = submenu
            menu.addItem(parent)
        }
        let size = ByteCountFormatter.string(
            fromByteCount: all.reduce(0) { $0 + $1.bytes }, countStyle: .file)
        // /tmp clears immediately (throwaway by design); permanent
        // locations confirm and go through the Trash — hence the ellipsis.
        menu.addItem(Prefs.storageChoice == "tmp"
            ? item("Clear All (frees \(size))", action: #selector(clearAll))
            : item("Clear All (\(size))…", action: #selector(clearAll)))
    }

    private func addGroups(of recordings: ArraySlice<RecordingStore.Listed>, _ outlook: RingOutlook,
                           to menu: NSMenu) {
        var group: RecordingGroup?
        for recording in recordings {
            let next = RecordingGroup(recording.date)
            if next != group {
                menu.addItem(NSMenuItem.sectionHeader(title: next.title))
                group = next
            }
            addRecordingRows(recording, ring: outlook.state(of: recording.url), to: menu)
        }
    }

    /// The four menu rows every listed recording gets: open, plus alternates with
    /// the same text and a symbol in front for ⌥ (delete), ⌘ (reveal in Finder) and
    /// ⇧ (convert to GIF, or edit the frames of one). The rows share an empty key
    /// equivalent, so AppKit pairs the alternates by modifier mask.
    /// All of them have two lines, so that nothing jumps under the pointer.
    private func addRecordingRows(_ recording: RecordingStore.Listed, ring: RingState?,
                                  to menu: NSMenu) {
        let (url, bytes) = (recording.url, recording.bytes)
        let date = RecordingDate.text(recording.date)
        let name = url.lastPathComponent
        let isGIF = url.pathExtension.lowercased() == "gif"
        func title(_ details: RecordingDetails, isEnabled: Bool = true) -> NSAttributedString {
            MenuRow.title(details.summary(isGIF: isGIF, bytes: bytes, isRecovered: recording.isRecovered,
                                          date: date), detail: name, isEnabled: isEnabled,
                          mark: isEnabled ? ring : nil)
        }
        let entry = item("", action: #selector(openRecording(_:)))
        entry.toolTip = switch ring {
        case .continues: "The next recording of this kind and size goes on with this one."
        case .closed: "With the current settings the next recording is a new one."
        case nil: nil
        }
        entry.representedObject = url
        entry.keyEquivalentModifierMask = []
        menu.addItem(entry)

        // The same row with a symbol in front. It is in the column of the
        // checkmarks: there the text stays where it is, and macOS 27 does not
        // show an item's `image` in a menu that has a checkmark.
        func variant(_ what: String, _ symbol: NSImage?, _ action: Selector) -> NSMenuItem {
            let row = item("", action: action)
            row.onStateImage = symbol
            row.state = .on
            row.toolTip = what
            row.setAccessibilityLabel("\(what): \(name)")
            return row
        }
        // ⌥ deletes. Permanent storage locations move the file to the Trash
        // rather than erasing it (RecordingStore.delete).
        let delete = variant("Delete", Icons.trash, #selector(deleteRecording(_:)))
        delete.representedObject = url
        delete.isAlternate = true
        delete.keyEquivalentModifierMask = [.option]
        menu.addItem(delete)

        // ⌘ reveals instead of opening.
        let reveal = variant("Reveal in Finder", Icons.magnifier, #selector(revealRecording(_:)))
        reveal.representedObject = url
        reveal.isAlternate = true
        reveal.keyEquivalentModifierMask = [.command]
        menu.addItem(reveal)

        // ⇧ carries the GIF actions. No converting while something is being recorded.
        let convert = isGIF ? variant("Edit Frames", Icons.frames, #selector(editRecording(_:)))
            : variant("Convert to GIF", Icons.gif, #selector(convertRecording(_:)))
        convert.representedObject = url
        convert.isAlternate = true
        convert.keyEquivalentModifierMask = [.shift]
        convert.isEnabled = isGIF || state.phase == .idle
        menu.addItem(convert)

        func show(_ details: RecordingDetails, in rows: [NSMenuItem?]) {
            for row in rows { row?.attributedTitle = title(details, isEnabled: row?.isEnabled ?? true) }
        }
        show(store.details(of: url, bytes: bytes), in: [entry, delete, reveal, convert])
        // Recordings of earlier versions, and those only the folder knows.
        store.measure(url, bytes: bytes) { [weak entry, weak delete, weak reveal, weak convert] in
            show($0, in: [entry, delete, reveal, convert])
        }
    }

    /// One entry per mode — never more. Normally each opens its picker;
    /// while ⌥ is held they switch to what that mode last recorded and start
    /// immediately.
    ///
    /// NSMenuItem.isAlternate is not usable here: it only pairs items that
    /// share a key equivalent, and these carry their own shortcuts. The ⌥
    /// state is polled instead (menu tracking runs its own event loop, so a
    /// timer in .common mode is what reliably sees the modifier).
    private struct ModeEntry {
        let item: NSMenuItem
        let plainTitle: String
        let configuredTitle: String?
        let pickerAction: Selector
        let instantAction: Selector
    }

    private func addModeItems(to menu: NSMenu) {
        modeEntries.removeAll()

        var isWindowDefault = false, isPinnedDefault = false
        var isRegionDefault = false, isDisplayDefault = false
        switch state.defaultMode {
        case .window: isWindowDefault = true
        case .pinned: isPinnedDefault = true
        case .region: isRegionDefault = true
        case .display: isDisplayDefault = true
        }

        func add(plain: String,
                 configured: String?,
                 pickerAction: Selector,
                 instantAction: Selector,
                 shortcut: KeyboardShortcuts.Name,
                 isDefault: Bool) {
            let entry = item(plain, action: pickerAction)
            entry.isEnabled = permissions.granted
            entry.state = isDefault ? .on : .off
            entry.setShortcut(for: shortcut)
            menu.addItem(entry)
            modeEntries.append(ModeEntry(item: entry,
                                         plainTitle: plain,
                                         configuredTitle: configured,
                                         pickerAction: pickerAction,
                                         instantAction: instantAction))
        }

        // Focused window is always "whatever is focused right now" — there is
        // nothing to remember and nothing to pick.
        add(plain: "Focused Window", configured: nil,
            pickerAction: #selector(recordFocused), instantAction: #selector(recordFocused),
            shortcut: .recordFocusedWindow, isDefault: isWindowDefault)

        add(plain: "Selected Window…",
            configured: ModeMemory.pinned.map { "Selected Window — \(Self.windowLabel(for: $0))" },
            pickerAction: #selector(recordPinned),
            instantAction: #selector(recordPinnedRemembered),
            shortcut: .recordSelectedWindow, isDefault: isPinnedDefault)

        add(plain: "Screen Region…",
            configured: ModeMemory.usableRegion().map { "Screen Region — \(Self.regionLabel(for: $0.1))" },
            pickerAction: #selector(recordRegion),
            instantAction: #selector(recordRegionRemembered),
            shortcut: .recordRegion, isDefault: isRegionDefault)

        add(plain: "Full Screen…",
            configured: ModeMemory.usableDisplay().map { "Full Screen — \(Self.screenLabel(for: $0))" },
            pickerAction: #selector(pickScreen),
            instantAction: #selector(recordFullScreenRemembered),
            shortcut: .recordFullScreen, isDefault: isDisplayDefault)

        applyAlt(NSEvent.modifierFlags.contains(.option))
    }

    /// Swap the four titles/actions in place as ⌥ goes down and up.
    private func applyAlt(_ alt: Bool) {
        guard altActive != alt || !hasAppliedAlt else {
            hasAppliedAlt = true
            return
        }
        altActive = alt
        hasAppliedAlt = true
        for entry in modeEntries {
            if alt, let configured = entry.configuredTitle {
                entry.item.title = configured
                entry.item.action = entry.instantAction
            } else {
                entry.item.title = entry.plainTitle
                entry.item.action = entry.pickerAction
            }
        }
    }

    private func startAltTracking() {
        stopAltTracking()
        hasAppliedAlt = false
        applyAlt(NSEvent.modifierFlags.contains(.option))
        let timer = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyAlt(NSEvent.modifierFlags.contains(.option))
            }
        }
        // .common so it keeps firing while the menu tracks events.
        RunLoop.current.add(timer, forMode: .common)
        altTimer = timer
    }

    private func stopAltTracking() {
        altTimer?.invalidate()
        altTimer = nil
    }

    /// Window titles can be arbitrarily long; keep the menu a sane width.
    private static func windowLabel(for pinned: ModeMemory.Pinned) -> String {
        let raw = pinned.title.trimmingCharacters(in: .whitespaces)
        let text = raw.isEmpty ? pinned.ownerName : raw
        let limit = 32
        guard text.count > limit else { return text }
        return text.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Display-local origin and size of the remembered region.
    private static func regionLabel(for rect: CGRect) -> String {
        "[\(Int(rect.minX)),\(Int(rect.minY))]×[\(Int(rect.width)),\(Int(rect.height))]"
    }

    private static func screenLabel(for displayID: CGDirectDisplayID) -> String {
        NSScreen.screens.first { $0.displayID == displayID }?.localizedName ?? "Display"
    }

    #if SELF_UPDATE
    var updater: Updater?

    private func addUpdate(to menu: NSMenu) {
        guard let updater else { return }
        let (title, action): (String, Selector?) = switch updater.state {
        case .checking: ("Checking for Update…", nil)
        case .building(let version): ("Updating screc to version \(version)…", nil)
        case .waiting(let version): ("Version \(version) starts when you are done", nil)
        case .idle: updater.available.map { ("Update screc to version \($0.name)", #selector(update)) }
            ?? ("Check for Update…", #selector(checkForUpdate))
        }
        let row = item(title, action: action)
        row.isEnabled = action != nil
        menu.addItem(row)
    }

    @objc private func checkForUpdate() { Task { await updater?.check(asked: true) } }

    @objc private func update() {
        guard let updater, let release = updater.available else { return }
        Task { await updater.update(to: release) }
    }
    #endif

    /// The last few output configurations, most recent first, so moving
    /// between (say) Medium MP4 and a GIF preset does not mean a round trip
    /// through the settings window.
    private func addSettings(to parent: NSMenu) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let settings = item("Settings", action: nil)
        settings.submenu = menu
        parent.addItem(settings)
        menu.addItem(item("Edit Settings…", action: #selector(openSettings), key: ","))
        menu.addItem(.separator())
        let current = PresetLibrary.currentConfig
        for config in SettingsHistory.menuEntries(SettingsHistory.entries(), current: current) {
            let row = item("", action: #selector(applyRecentSettings(_:)))
            // Enough to tell two GIF presets apart at a glance.
            row.attributedTitle = MenuRow.title(SettingsHistory.name(for: config),
                                                detail: SettingsHistory.summary(for: config))
            // The checkmark is what makes the list scannable: it says which
            // one you are on without reading any of the numbers.
            row.state = config == current ? .on : .off
            row.representedObject = config
            menu.addItem(row)
        }
    }

    private func item(_ title: String, action: Selector?, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    // MARK: - Actions

    @objc private func recordFocused() { state.record(.focusedWindow) }

    @objc private func recordPinned() { state.selectPinnedWindow() }

    @objc private func recordRegion() { state.selectRegion() }

    @objc private func pickScreen() { state.pickScreen() }
    @objc private func recordRegionRemembered() { state.recordRegionRemembered() }
    @objc private func recordPinnedRemembered() { state.recordSelectedWindowRemembered() }
    @objc private func recordFullScreenRemembered() { state.recordFullScreenRemembered() }

    /// Recalling an entry re-applies it and bubbles it to the front, so the
    /// pair you alternate between stays at the top of the list.
    @objc private func applyRecentSettings(_ sender: NSMenuItem) {
        guard let config = sender.representedObject as? RecordingConfig else { return }
        SettingsHistory.recall(config)
    }

    @objc private func cancelSelection() { state.cancelSelection() }

    @objc private func cancelCountdown() { state.cancelCountdown() }

    @objc private func stopFromMenu() { state.stopRecording() }

    @objc private func togglePauseFromMenu() { state.togglePause() }

    @objc private func saveFromMenu() { state.saveAndContinue() }

    @objc private func openRecording(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        if NSEvent.modifierFlags.contains(.command) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            RecordingOpener.open(url)
        }
    }

    @objc private func convertRecording(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        state.convertToGIF(url)
    }

    @objc private func revealRecording(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// No confirmation: on permanent storage the file goes to the Trash and is
    /// recoverable, and /tmp recordings are disposable by design. Clear All
    /// still confirms, because that one is not reversible per-file.
    @objc private func deleteRecording(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        store.delete(url)
    }

    @objc private func editRecording(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        windowManager.showGIFEditor(url: url)
    }

    @objc private func clearAll() { clear(nil) }
    @objc private func clearOthers(_ sender: NSMenuItem) {
        (sender.representedObject as? [URL]).map(clear)
    }

    /// Nil: all of them.
    private func clear(_ some: [URL]?) {
        // /tmp deletes immediately (throwaway by design); permanent storage
        // confirms, then Trashes (recoverable) rather than deletes. The
        // count/size are re-read at click time, not menu-build time.
        let toTrash = Prefs.storageChoice != "tmp"
        let affected = store.allRecordings().filter { some?.contains($0.url) ?? true }
        let count = affected.count
        let bytes = affected.reduce(0) { $0 + $1.bytes }
        if toTrash, count > 0 {
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            let alert = NSAlert.screc()
            alert.messageText = count == 1
                ? "Move 1 recording to the Trash?"
                : "Move \(count) recordings to the Trash?"
            alert.informativeText = some == nil
                ? "Every recording screc lists in \(RecordingStore.directory.path) "
                    + "— \(size) in total — will be moved to the Trash."
                : "Those under Other Recordings — \(size) in total — will be moved to the Trash. "
                    + "The \(Self.recordingsLimit) most recent ones stay."
            alert.addButton(withTitle: "Move to Trash")
            alert.addButton(withTitle: "Cancel")
            alert.buttons.first?.hasDestructiveAction = true
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        if let some { store.clear(some, toTrash: toTrash) } else { store.clearAll(toTrash: toTrash) }
    }

    @objc private func openStorageFolder() {
        NSWorkspace.shared.open(RecordingStore.directory)
    }
    @objc private func openOnboarding() { windowManager.showOnboarding() }
    @objc private func openSettings() { windowManager.showSettings() }
    @objc private func openAbout() { windowManager.showOnboarding() }
    @objc private func quit() { NSApp.terminate(nil) }
}
