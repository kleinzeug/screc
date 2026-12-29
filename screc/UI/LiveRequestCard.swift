import AppKit
import SwiftUI

/// Asks whether to let people in to the live stream, next to where the agents' cards
/// are. Never takes the keyboard. Only shown while screc's windows stay out of the
/// recording, like those: names of strangers do not belong into it.
@MainActor
final class LiveRequestCard {
    enum Decision { case allow, allowAlways, deny }

    /// Empty without a stream.
    private let waiting: () -> [LiveStatus.Waiting]
    /// They are shown elsewhere, or the card would be recorded.
    private let isHidden: () -> Bool
    private let decide: (LiveProtocol.Visitor, Decision) -> Void
    private var requests = LiveRequests()
    private var panel: AgentPanel?
    private var host: FirstClickHostingView<LiveRequestCardContent>?
    private var timer: Timer?

    init(waiting: @escaping () -> [LiveStatus.Waiting], isHidden: @escaping () -> Bool,
         decide: @escaping (LiveProtocol.Visitor, Decision) -> Void) {
        self.waiting = waiting
        self.isHidden = isHidden
        self.decide = decide
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Whenever the status has changed, and twice a second while anybody waits.
    func refresh() {
        let waiting = waiting()
        if waiting.isEmpty {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        let new = requests.update(waiting, isHidden: isHidden(), at: Self.now)
        show()
        if let first = new.first { announce(first) }
    }

    func perform(_ action: LiveRequestCardContent.Action) {
        switch action {
        case .decide(let visitor, let decision):
            guard requests.decide(visitor, at: Self.now) else { return }
            decide(visitor, decision)
        case .dismiss:
            requests.dismiss(waiting(), at: Self.now)
        }
        refresh()
    }

    private func show() {
        guard !requests.visible.isEmpty else {
            panel?.orderOut(nil)
            return
        }
        let content = LiveRequestCardContent(requests: requests.visible, more: requests.more,
                                             perform: { [weak self] in self?.perform($0) })
        let panel = panel ?? makePanel(content)
        if host?.rootView != content { host?.rootView = content }
        place(panel)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func makePanel(_ content: LiveRequestCardContent) -> AgentPanel {
        let new = AgentPanel(title: "screc: Live streaming")
        let view = FirstClickHostingView(rootView: content)
        new.contentView = view
        panel = new
        host = view
        return new
    }

    /// Below the menu bar on the right, or left of the agents' cards.
    private func place(_ panel: AgentPanel) {
        guard let host, let area = NSScreen.screens.first?.visibleFrame else { return }
        let size = host.fittingSize
        let isTaken = NSApp.windows.contains { $0 is AgentPanel && $0 !== panel && $0.isVisible }
        let right = area.maxX - (isTaken ? AgentCardStack.width : 0)
        let frame = NSRect(x: right - size.width, y: area.maxY - size.height,
                           width: size.width, height: size.height)
        if panel.frame.minX != frame.minX { requests.moved(at: Self.now) }
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private func announce(_ request: LiveRequests.Request) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "\(LiveRequestCardContent.name(request)) wants to watch the live stream",
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    #if DEBUG
    var debugRequests: LiveRequests { requests }
    var debugPanel: NSPanel? { panel.flatMap { $0.isVisible ? $0 : nil } }
    #endif
}

struct LiveRequestCardContent: View, Equatable {
    enum Action {
        case decide(LiveProtocol.Visitor, LiveRequestCard.Decision), dismiss
    }

    var requests: [LiveRequests.Request]
    var more: Int
    var perform: (Action) -> Void

    nonisolated static func == (left: Self, right: Self) -> Bool {
        left.requests == right.requests && left.more == right.more
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.fill").foregroundStyle(.red)
                Text("Live streaming · screc")
                    .foregroundStyle(.secondary)
                Spacer()
                Button { perform(.dismiss) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Not now. They keep waiting; the people symbol in the menu bar shows them.")
                .accessibilityLabel("Not now")
            }
            .font(.system(size: 11))
            ForEach(requests) { row($0) }
            if more > 0 { note(more == 1 ? "1 more is waiting" : "\(more) more are waiting") }
            if requests.contains(where: { $0.account == nil }) {
                note("People type these names themselves. If in doubt, ask for the code: they see it on their page.")
            }
        }
        .padding(12)
        .background {
            shape.fill(.regularMaterial)
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        }
        .overlay(shape.strokeBorder(.separator))
        .padding(12)
        .frame(width: AgentCardStack.width)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }

    static func name(_ request: LiveRequests.Request) -> String {
        request.name.isEmpty ? "Somebody without a name" : request.name
    }

    private func row(_ request: LiveRequests.Request) -> some View {
        let name = Self.name(request)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .help(Text(verbatim: name))
                LiveIdentity(code: request.code, account: request.account)
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Text("wants to watch")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Spacer(minLength: 0)
                Button("Deny") { perform(.decide(request.visitor, .deny)) }
                    .accessibilityLabel("Deny \(name)")
                    .help("They cannot ask again during this recording")
                if request.account != nil {
                    Button("Always Allow") { perform(.decide(request.visitor, .allowAlways)) }
                        .accessibilityLabel("Always allow \(name)")
                        .help("This Discord account need not ask in future recordings either")
                }
                Button("Allow") { perform(.decide(request.visitor, .allow)) }
                    .accessibilityLabel("Allow \(name)")
                    .help("For this recording")
            }
            .controlSize(.small)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// What tells people apart whose names are alike: Discord's word, or a code.
struct LiveIdentity: View {
    let code: String
    let account: LiveAccount?

    var body: some View {
        if account != nil {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(.blue)
                .help("Logged in with Discord, so this is their name there")
                .accessibilityLabel("Discord account")
        } else {
            Text(verbatim: code.prefix(4) + " " + code.dropFirst(4))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize()
                .accessibilityLabel("Code \(code.map(String.init).joined(separator: " "))")
        }
    }
}
