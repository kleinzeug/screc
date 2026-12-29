import AppKit

/// What a click on the broadcast symbol opens: links on top, below them who is watching.
/// A click on somebody opens the pane about them, with ⌥ they are thrown out at once, and
/// with ⌘ they are paused or not. Follows what happens while it is open.
@MainActor
final class BroadcastMenu: NSObject, NSMenuDelegate {
    enum Action {
        case copyOneTimeLink, copyBroadcastLink, openSettings, setPaused(Bool), reset
        case allow(LiveProtocol.Visitor), deny(LiveProtocol.Visitor)
        case showDetails(LiveProtocol.Visitor), disconnect(LiveProtocol.Visitor)
        case pause(LiveProtocol.Visitor, Bool)
    }

    private let status: () -> LiveStatus?
    /// Of an address, if known by now.
    private let region: (String) -> String?
    private let perform: (Action) -> Void
    private var menu: NSMenu?
    private var timer: Timer?
    /// Who the rows are about. With others the menu has to be made anew.
    private var shown: Shown?

    private struct Shown: Equatable {
        var waiting: [LiveProtocol.Visitor] = []
        var viewers: [LiveProtocol.Visitor] = []
        var atDoor = 0
        var isPaused = false
        var openLinks: Set<LiveLink.Kind> = []
    }

    init(status: @escaping () -> LiveStatus?, region: @escaping (String) -> String?,
         perform: @escaping (Action) -> Void) {
        self.status = status
        self.region = region
        self.perform = perform
    }

    var isOpen: Bool { menu != nil }

    /// Returns when it is closed. `point` is on the screen, below the symbol.
    func open(at point: NSPoint) {
        guard menu == nil, status() != nil else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        self.menu = menu
        fill()
        menu.popUp(positioning: nil, at: point, in: nil)
        close()
    }

    func close() {
        timer?.invalidate()
        timer = nil
        shown = nil
        let open = menu
        menu = nil
        open?.cancelTrackingWithoutAnimation()
    }

    func menuWillOpen(_ menu: NSMenu) {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Also whenever the status has changed.
    func refresh() {
        guard let menu else { return }
        guard let status = status() else { return close() }
        if Self.shown(status) != shown { return fill() }
        for item in menu.items {
            guard let row = item.representedObject as? Row,
                  let viewer = status.viewers.first(where: { $0.visitor == row.visitor }) else { continue }
            style(item, row, viewer)
        }
    }

    private static func shown(_ status: LiveStatus) -> Shown {
        Shown(waiting: status.waiting.map(\.visitor), viewers: status.viewers.map(\.visitor),
              atDoor: status.knocking, isPaused: status.isPaused, openLinks: status.openLinks)
    }

    // MARK: Rows

    private final class Row: NSObject {
        enum Kind { case details, disconnect, pause }
        let visitor: LiveProtocol.Visitor
        let kind: Kind
        init(_ visitor: LiveProtocol.Visitor, _ kind: Kind) {
            self.visitor = visitor
            self.kind = kind
        }
    }

    private final class Item: NSMenuItem {
        private var run: () -> Void = {}
        convenience init(_ title: String, symbol: String? = nil, run: @escaping () -> Void) {
            self.init(title: title, action: #selector(chosen), keyEquivalent: "")
            target = self
            self.run = run
            if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        }
        @objc private func chosen() { run() }
    }

    private func fill() {
        guard let menu, let status = status() else { return }
        shown = Self.shown(status)
        menu.removeAllItems()
        let perform = perform

        let oneTime = Item("Copy One-Time Link", symbol: "link") { perform(.copyOneTimeLink) }
        oneTime.toolTip = "For this recording. Whoever opens it watches at once, without a name or a question."
        menu.addItem(oneTime)
        if status.openLinks.contains(.permanent) {
            let broadcast = Item("Copy Broadcast Link", symbol: "person.badge.key") { perform(.copyBroadcastLink) }
            broadcast.toolTip = "Your own, from Settings. People who open it say who they are and ask to be let in."
            menu.addItem(broadcast)
        }
        menu.addItem(Item("Broadcast Settings…", symbol: "gearshape") { perform(.openSettings) })
        menu.addItem(.separator())

        if !status.waiting.isEmpty {
            menu.addItem(.sectionHeader(title: "Waiting to Be Let In"))
            for person in status.waiting {
                let name = person.name.isEmpty ? "No name" : person.name
                let code = person.account != nil ? "Discord account"
                    : "Code \(person.code.prefix(4)) \(person.code.dropFirst(4))"
                func row(_ title: String, _ detail: String, _ symbol: String, _ action: Action) -> NSMenuItem {
                    let row = Item("", symbol: symbol) { perform(action) }
                    row.attributedTitle = MenuRow.title(title, detail: detail)
                    return row
                }
                menu.addItem(row("Allow \(name)", "\(code) · hold ⌥ to deny", "hand.raised", .allow(person.visitor)))
                let deny = row("Deny \(name)", code, "hand.raised.slash", .deny(person.visitor))
                deny.isAlternate = true
                deny.keyEquivalentModifierMask = .option
                menu.addItem(deny)
            }
        }
        add(status.viewers.filter { $0.visitor.link == .recording }, title: "Anonymous Viewers")
        add(status.viewers.filter { $0.visitor.link == .permanent }, title: "Broadcast Link Viewers")
        if status.viewers.isEmpty, status.waiting.isEmpty {
            addNote("Nobody is watching")
        }
        if status.knocking > 0 {
            addNote(status.knocking == 1 ? "1 person has opened the broadcast link"
                : "\(status.knocking) people have opened the broadcast link")
        }

        menu.addItem(.separator())
        let isPaused = status.isPaused
        menu.addItem(Item(isPaused ? "Resume Broadcast" : "Pause Broadcast",
                          symbol: isPaused ? "play.fill" : "pause.fill") { perform(.setPaused(!isPaused)) })
        let reset = Item("Reset", symbol: "arrow.counterclockwise") { perform(.reset) }
        reset.toolTip = "Disconnects everybody, and copies a new one-time link. The old one stops working."
        menu.addItem(reset)
    }

    private func addNote(_ text: String) {
        let note = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        note.isEnabled = false
        menu?.addItem(note)
    }

    private func add(_ viewers: [LiveStatus.Viewer], title: String) {
        guard let menu, !viewers.isEmpty else { return }
        menu.addItem(.sectionHeader(title: "\(title) (\(viewers.count))"))
        for viewer in viewers {
            // They share a key equivalent, so AppKit takes the one whose modifiers are held.
            for (kind, modifiers) in [(Row.Kind.details, NSEvent.ModifierFlags()), (.disconnect, .option), (.pause, .command)] {
                let visitor = viewer.visitor
                let item = Item("") { [weak self] in
                    guard let self else { return }
                    switch kind {
                    case .details: perform(.showDetails(visitor))
                    case .disconnect: perform(.disconnect(visitor))
                    case .pause:
                        let isHeld = self.status()?.viewers.first { $0.visitor == visitor }?.isHeld ?? false
                        perform(.pause(visitor, !isHeld))
                    }
                }
                let row = Row(visitor, kind)
                item.representedObject = row
                item.keyEquivalentModifierMask = modifiers
                item.isAlternate = kind != .details
                style(item, row, viewer)
                menu.addItem(item)
            }
        }
    }

    private func style(_ item: NSMenuItem, _ row: Row, _ viewer: LiveStatus.Viewer) {
        let text = BroadcastText(viewer, region: viewer.address.flatMap(region))
        let title = switch row.kind {
        case .details: text.name
        case .disconnect: "Disconnect \(text.name)"
        case .pause: viewer.isHeld ? "Resume \(text.name)" : "Pause \(text.name)"
        }
        item.attributedTitle = MenuRow.title(title, detail: text.summary)
        // Whoever sees the recording has a checkmark.
        item.state = viewer.isPaused ? .off : .on
    }
}

/// A viewer in words.
struct BroadcastText {
    let name: String, duration: String, rate: String, volume: String, quality: String
    let address: String, region: String

    init(_ viewer: LiveStatus.Viewer, region: String?) {
        name = viewer.name.isEmpty ? "Viewer \(viewer.number)" : viewer.name
        let seconds = max(ProcessInfo.processInfo.systemUptime - viewer.since, 0)
        duration = RecordingDetails.length(seconds.rounded(.down))
        rate = viewer.bitrate >= 1_000_000 ? String(format: "%.1f Mbit/s", Double(viewer.bitrate) / 1e6)
            : "\(viewer.bitrate / 1000) kbit/s"
        volume = ByteCountFormatter.string(fromByteCount: Int64(viewer.bytes), countStyle: .file)
        let tier = switch viewer.tier {
        case .full: "Full quality"
        case .half: "Half the frames"
        case .keyframes: "Slow connection"
        }
        quality = viewer.isPaused ? "Paused" : tier
        address = viewer.isRelayed ? "TURN server" : viewer.address ?? "Unknown address"
        self.region = viewer.isRelayed ? "Unknown region" : region ?? "…"
    }

    var summary: String {
        [duration, quality, rate, volume, "\(address) (\(region))"].joined(separator: " · ")
    }
}
