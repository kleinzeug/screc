#if DEBUG
import AppKit
import SwiftUI

/// What `tools/agent-smoke.py` needs to play the user. Not in any build that
/// is given to anyone, and behind the same token as everything else.
extension AgentController {
    func debug(_ request: AgentHTTPRequest, from tool: AgentTool) async -> AgentHTTPResponse {
        let query = URLComponents(string: request.target)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        switch request.path.dropFirst(7) {
        case "off-and-on":
            // After this answer has been sent; there is nobody to ask for the
            // second half.
            let pause = Double(value("s") ?? "0") ?? 0
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                setRunning(false)
                try? await Task.sleep(for: .seconds(pause))
                setRunning(true)
            }
        case "revoke":
            guard let tool = value("tool").flatMap(AgentTool.init) else { return .text(400, "tool") }
            disconnect(tool)
        case "user-record": state.record(.display(CGMainDisplayID()))
        case "user-stop": state.stopRecording()
        case "user-pause": state.togglePause()
        case "user-save": state.saveAndContinue()
        case "user-cancel":
            state.cancelSelection()
            state.cancelCountdown()
        case "panel":
            return .text(200, panelState().text)
        case "answer-card":
            guard let cards = tools?.cards, let id = value("card_id") else { return .text(400, "card_id") }
            if value("dismiss") != nil {
                cards.dismiss(id)
            } else {
                if let text = value("text") { cards.drafts[id] = text }
                cards.answer(id, button: value("button"))
            }
        case "exclusion":
            tools?.cards.debugExclusion = switch value("is") {
            case "yes": .some(true)
            case "no": .some(false)
            case "unknown": .some(nil)
            default: nil
            }
        case "render-cards":
            guard let cards = tools?.cards else { return .text(400, "off") }
            return png(AgentCardStack(center: cards), size: CGSize(
                width: AgentCardStack.width, height: Double(value("h") ?? "") ?? 700),
                isDark: value("dark") != nil)
        case "setup":
            // Returned instead of copied: the clipboard is the user's.
            guard let tool = value("tool").flatMap(AgentTool.init) else { return .text(400, "tool") }
            return .text(200, value("remove") != nil ? AgentSetupText.removal(of: tool)
                : value("skill") != nil ? AgentSetupText.bundledSkill : connect(tool))
        case "forget-setups": forgetSetups()
        case "render-settings":
            let isDark = value("dark") != nil
            if value("whole") != nil {
                // Connects while the window is open, to see whether that counts
                // as a change.
                return png(SettingsView(permissions: PermissionManager(), onClose: {})
                    .environmentObject(self), size: CGSize(width: 520, height: 600), isDark: isDark) {
                        _ = self.connect(.codex)
                    }
            }
            let size = CGSize(width: 520, height: Double(value("h") ?? "") ?? 420)
            let view = Form { AgentSettingsSection() }.formStyle(.grouped).environmentObject(self)
            if value("as") == "disconnected" {
                // Rows vanish while the section is open.
                return png(view, size: size, isDark: isDark) {
                    AgentTool.allCases.forEach { self.disconnect($0) }
                }
            }
            guard let pretended = value("as") else { return png(view, size: size, isDark: isDark) }
            var picture: AgentHTTPResponse?
            debugPretend(pretended == "off" ? .off : .portInUse(Prefs.defaultAgentPort),
                         isEnabled: pretended != "off") {
                picture = png(view, size: size, isDark: isDark)
            }
            return picture ?? .text(500, "no picture")
        case "expire-tickets": tools?.tickets.expireAll()
        case "history":
            return .text(200, AgentJSON.array(SettingsHistory.entries().map(AgentStatus.settings)).text)
        case "block":
            // As an open alert does.
            let seconds = Double(value("s") ?? "0") ?? 0
            Task {
                try? await Task.sleep(for: .milliseconds(100))
                Self.block(for: seconds)
            }
        case "counters":
            return .text(200, AgentJSON.object([
                "waits": .int(tools?.log.openWaits ?? 0),
                "connections": .int(listener?.openConnections ?? 0),
            ]).text)
        default:
            return .text(404, "Unknown")
        }
        return .text(200, "ok")
    }

    private func panelState() -> AgentJSON {
        let number = tools?.cards.debugWindowNumber
        let info = number.flatMap {
            CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID($0)) as? [[String: Any]]
        }?.first
        // Not the window server's bounds: a locked screen scales all windows.
        let frame = tools?.cards.debugFrame ?? .zero
        let screen = NSScreen.screens.first?.visibleFrame ?? .zero
        return .fields([
            "is_on_screen": .bool(info?[kCGWindowIsOnscreen as String] as? Bool ?? false),
            "level": (info?[kCGWindowLayer as String] as? Int).map { .int($0) },
            "status_bar_level": .int(NSWindow.Level.statusBar.rawValue),
            "gap_right": .rounded(screen.maxX - frame.maxX), "gap_top": .rounded(screen.maxY - frame.maxY),
            "height": .rounded(frame.height),
            "is_key": .bool(tools?.cards.debugIsKey ?? false),
            "app_is_active": .bool(NSApp.isActive),
            "frontmost": .int(Int(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)),
            "cards": .array((tools?.cards.cards ?? []).map { .string($0.id) }),
            "more": .int(tools?.cards.hiddenCount ?? 0),
        ])
    }

    /// A picture of a view, without showing it.
    func png(_ view: some View, size: CGSize, isDark: Bool,
             whileOpen action: () -> Void = {}) -> AgentHTTPResponse {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height,
                                                      alignment: .top)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        action()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return .text(500, "no bitmap")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return .init(status: 200, headers: ["Content-Type": "image/png"],
                     body: .data(bitmap.representation(using: .png, properties: [:]) ?? Data()))
    }

    private static func block(for seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
}
#endif
