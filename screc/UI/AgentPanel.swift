import AppKit
import SwiftUI

/// The window of the agents' cards: top right, on every Space, above the
/// dimming and below the pickers. It never becomes key by itself; only a click
/// on a text field (or `takeKeyboard`) allows that, and the app in front stays in
/// front even then (although `NSApp.isActive` is true, on macOS 27.2).
final class AgentPanel: NSPanel {
    private var allowsKey = false

    init(title: String) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: AgentCardStack.width, height: 10),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        // The cards draw their own; the window's would not follow them.
        hasShadow = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        animationBehavior = .none
        self.title = title
    }

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    func takeKeyboard() {
        allowsKey = true
        makeKey()
    }

    /// Hands the keyboard back to the app that has been in front all along.
    /// Only leaving the screen makes the system do that.
    func releaseKeyboard() {
        guard isKeyWindow else { return }
        let wasVisible = isVisible
        allowsKey = false
        makeFirstResponder(nil)
        orderOut(nil)
        if wasVisible { orderFrontRegardless() }
    }

    override func resignKey() {
        super.resignKey()
        allowsKey = false
    }

    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func keyDown(with event: NSEvent) {
        // Without a text field nobody turns Esc into `cancelOperation`.
        if event.keyCode == 53 { onCancel?() } else { super.keyDown(with: event) }
    }
}

extension NSView {
    /// Depth first, in the order of the subviews.
    fileprivate func firstDescendant<View: NSView>(ofType type: View.Type) -> View? {
        for view in subviews {
            if let found = view as? View ?? view.firstDescendant(ofType: type) { return found }
        }
        return nil
    }
}

/// Without this the first click on a button would only be noticed, because the
/// panel is not key.
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Shows the cards and passes on what the user does with them.
@MainActor
final class AgentCardCenter: ObservableObject {
    /// `button` and `text` of an answer; both nil if the card was dismissed.
    typealias Deliver = (AgentCards.Card, _ button: String?, _ text: String?) -> Void

    @Published private(set) var cards: [AgentCards.Card] = []
    @Published private(set) var hiddenCount = 0
    @Published private(set) var listening: Set<AgentTool> = []
    @Published var isExpanded = false { didSet { refresh() } }
    /// The finished card the user is writing a reply to.
    @Published var replyingTo: String?
    @Published var drafts: [String: String] = [:]
    var hovered: Set<String> = []

    /// The card that has the keyboard: its text field was clicked, or the user
    /// came from the menu.
    @Published private(set) var typingIn: String?
    /// Questions on screen or behind "2 more".
    private(set) var questionCount = 0 {
        didSet { if questionCount != oldValue { onQuestionsChange?() } }
    }
    var onQuestionsChange: (() -> Void)?

    private var all = AgentCards()
    private var panel: AgentPanel?
    private var timer: Timer?
    private var screenObserver: (any NSObjectProtocol)?
    private var contentHeight: CGFloat = 0

    private let exclusion: () -> Bool?
    private let isListening: (AgentTool) -> Bool
    private let lastCall: (AgentTool) -> Date?
    private let deliver: Deliver
    #if DEBUG
    /// Pretends that screc's windows would be recorded.
    var debugExclusion: Bool?? { didSet { refresh() } }
    #endif

    /// `exclusion`: whether what screc shows now stays out of the recording;
    /// nil while that is not known yet.
    init(exclusion: @escaping () -> Bool?, isListening: @escaping (AgentTool) -> Bool,
         lastCall: @escaping (AgentTool) -> Date?, deliver: @escaping Deliver) {
        self.exclusion = exclusion
        self.isListening = isListening
        self.lastCall = lastCall
        self.deliver = deliver
    }

    private var isExcluded: Bool? {
        #if DEBUG
        if let debugExclusion { return debugExclusion }
        #endif
        return exclusion()
    }

    // MARK: From the agent

    func show(_ change: AgentCards.Change, from tool: AgentTool) throws -> String {
        // Closing and updating stay possible; the card comes back afterwards.
        if isExcluded == false, change.cardID == nil {
            throw AgentCallError(code: .unavailable, message: "The card would be visible in the "
                + "recording that is running, so it was not shown. Try again when it has finished.")
        }
        let before = all.open
        let id = try all.apply(change, from: tool)
        refresh()
        if let card = all.open.first(where: { $0.id == id }),
           before.first(where: { $0.id == id })?.state != card.state {
            announce(card)
        }
        return id
    }

    func removeAll(of tool: AgentTool) {
        all.removeAll(of: tool)
        refresh()
    }

    func close() {
        AgentTool.allCases.forEach { all.removeAll(of: $0) }
        refresh()
    }

    // MARK: From the user

    func answer(_ id: String, button: String? = nil) {
        let text = drafts[id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard button != nil || !text.isEmpty, let card = all.take(id, dismissed: false) else { return }
        deliver(card, button, text.isEmpty ? nil : text)
        finish(id)
    }

    func dismiss(_ id: String) {
        guard let card = all.take(id, dismissed: true) else { return }
        deliver(card, nil, nil)
        finish(id)
    }

    private func finish(_ id: String) {
        drafts[id] = nil
        hovered.remove(id)
        refresh()
    }

    /// A text field was clicked.
    func startTyping(in id: String) {
        typingIn = id
        panel?.takeKeyboard()
    }

    /// From the menu: the first question, without the pointer. Its buttons are
    /// ⌘1 to ⌘3 then.
    func focusQuestions() {
        guard let question = cards.first(where: { $0.state == .question }), let panel else { return }
        startTyping(in: question.id)
        if let field = panel.contentView?.firstDescendant(ofType: AgentTextField.Field.self) {
            panel.makeFirstResponder(field)
        } else {
            panel.makeFirstResponder(panel.contentView)
        }
    }

    /// Esc.
    func stopTyping() {
        replyingTo = nil
        typingIn = nil
        panel?.releaseKeyboard()
    }

    // MARK: On screen

    /// Also to be called when `exclusion` may have changed.
    func refresh() {
        tick()
        let isShown = isExcluded == true
        let visible = isShown ? all.visible(isExpanded: isExpanded) : []
        if cards != visible { cards = visible }
        let hidden = isShown ? all.open.count - visible.count : 0
        if hiddenCount != hidden { hiddenCount = hidden }
        if isExpanded, all.open.count <= AgentCards.maxVisible { isExpanded = false }
        if let replyingTo, !all.open.contains(where: { $0.id == replyingTo }) {
            self.replyingTo = nil
        }
        let known = Set(all.open.map(\.id))
        drafts = drafts.filter { known.contains($0.key) }

        // The field may be gone without the user having done anything, and the
        // panel would swallow what they type next.
        if let typingIn, !visible.contains(where: {
            $0.id == typingIn && ($0.state == .question || replyingTo == $0.id)
        }) {
            self.typingIn = nil
            panel?.releaseKeyboard()
        }

        questionCount = isShown ? all.open.count { $0.state == .question } : 0

        if visible.isEmpty {
            panel?.orderOut(nil)
        } else {
            showPanel()
        }
        if all.open.isEmpty {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    private func tick() {
        let now = Set(AgentTool.allCases.filter(isListening))
        if listening != now { listening = now }
        var held = hovered
        if let replyingTo { held.insert(replyingTo) }
        _ = all.tick(visible: Set(cards.map(\.id)), held: held, isListening: isListening,
                     lastCall: lastCall)
    }

    private func showPanel() {
        if panel == nil {
            let panel = AgentPanel(title: "screc: AI agents")
            panel.onCancel = { [weak self] in self?.stopTyping() }
            panel.contentView = FirstClickHostingView(rootView: AgentCardStack(center: self))
            self.panel = panel
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.place() }
                }
        }
        guard let panel, !panel.isVisible else { return }
        place()
        panel.orderFrontRegardless()
    }

    func contentChanged(height: CGFloat) {
        contentHeight = height
        place()
    }

    private func place() {
        // The screen with the menu bar, where the status item is.
        guard let panel, let area = NSScreen.screens.first?.visibleFrame else { return }
        let height = min(max(contentHeight, 1), area.height)
        panel.setFrame(NSRect(x: area.maxX - AgentCardStack.width, y: area.maxY - height,
                              width: AgentCardStack.width, height: height), display: true)
    }

    private func announce(_ card: AgentCards.Card) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "\(card.tool.label), \(card.state.spokenName): \(card.title)",
            .priority: (card.state == .question ? NSAccessibilityPriorityLevel.high : .low).rawValue,
        ])
    }

    #if DEBUG
    /// The window as the window server sees it.
    var debugWindowNumber: Int? { panel.flatMap { $0.isVisible ? $0.windowNumber : nil } }
    var debugFrame: NSRect { panel?.frame ?? .zero }
    var debugIsKey: Bool { panel?.isKeyWindow ?? false }
    #endif
}

extension AgentCards.State {
    var spokenName: String {
        switch self {
        case .working: "working"
        case .question: "question"
        case .done: "done"
        case .error: "problem"
        }
    }
}
