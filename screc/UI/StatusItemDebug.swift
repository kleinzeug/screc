#if DEBUG
import AppKit
import CryptoKit
import SwiftUI

/// Pictures of the status item in any state, without that state.
extension AgentController {
    func renderItem(_ value: (String) -> String?, isDark: Bool) -> AgentHTTPResponse {
        guard let item = debugStatusItem, let button = item.debugButton else {
            return .text(500, "no item")
        }
        var look = StatusItemController.Look()
        look.stats = RecordingStats(
            duration: Double(value("t") ?? "") ?? 42, bytesWritten: Int64(value("bytes") ?? "") ?? 3_250_000,
            framesPerSecond: Double(value("fps") ?? "") ?? 30,
            isPaused: value("state") == "paused",
            buffered: Double(value("t") ?? "") ?? 42, ringLength: Double(value("ring") ?? "") ?? 0)
        look.phase = switch value("state") {
        case "recording", "paused", "saved": .recording
        case "finishing": .finishing
        case "selecting": .selecting
        case "countdown": .countdown
        default: .idle
        }
        look.saveFeedback = value("state") == "saved" ? .saved : nil
        look.zones = StatusZones(
            viewers: Int(value("viewers") ?? "") ?? 0, waiting: Int(value("waiting") ?? "") ?? 0,
            atDoor: Int(value("door") ?? "") ?? 0,
            link: value("link").flatMap { ["ready": .ready, "copied": .copied, "unreachable": .unreachable][$0] },
            agent: value("agent").flatMap { ["watching": .watching, "question": .question][$0] })
        if look.zones.agent == .watching { look.watching = ["Claude Code"] }
        look.questions = Int(value("questions") ?? "") ?? 0
        look.isPermitted = value("state") != "no-permission"
        item.debugLook = look
        let appearance = button.appearance
        button.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        defer {
            button.appearance = appearance
            item.debugLook = nil
        }
        if value("describe") != nil { return .text(200, itemState().text) }
        let size = button.intrinsicContentSize
        button.layoutSubtreeIfNeeded()
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(button.bounds.width * 2),
            pixelsHigh: Int(button.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
            bitsPerPixel: 0) else { return .text(500, "no bitmap") }
        bitmap.size = button.bounds.size
        button.cacheDisplay(in: button.bounds, to: bitmap)
        return .init(status: 200, headers: ["Content-Type": "image/png",
                                            "X-Title-Y": "\(button.cell?.titleRect(forBounds: button.bounds).midY ?? 0)",
                                            "X-Size": "\(button.bounds.width) \(size.width)"],
                     body: .data(bitmap.representation(using: .png, properties: [:]) ?? Data()))
    }

    func itemState() -> AgentJSON {
        guard let item = debugStatusItem, let button = item.debugButton else { return [:] }
        let (zones, start) = item.debugZones
        let children = (button.accessibilityChildren() ?? []).compactMap { $0 as? StatusZoneElement }
        var x = Double(start)
        var strip: [AgentJSON] = []
        for (zone, width) in zones.strip {
            strip.append(["name": .string("\(zone)"), "from": .double(x), "to": .double(x + Double(width)),
                          "tool_tip": .string(item.debugToolTip(at: x + Double(width) / 2))])
            x += Double(width)
        }
        var parts: [AgentJSON] = []
        for child in children {
            let frame = child.accessibilityFrameInParentSpace()
            parts.append(["label": .string(child.accessibilityLabel() ?? ""),
                          "role": .string(child.accessibilityRole()?.rawValue ?? ""),
                          "from": .double(frame.minX), "to": .double(frame.maxX)])
        }
        var fields: [String: AgentJSON] = [:]
        fields["zones"] = .array(strip)
        fields["children"] = .array(parts)
        fields["width"] = .double(button.bounds.width)
        fields["window_height"] = .double(Double(button.window?.frame.height ?? 0))
        fields["label"] = .string(button.accessibilityLabel() ?? "")
        fields["main_tool_tip"] = .string(item.debugToolTip(at: button.bounds.maxX - 5))
        fields["popover"] = .array((item.agentPopover?.debugRows ?? []).map { .string($0) })
        fields["viewers_popover"] = item.liveItem?.isPopoverShown != true ? nil
            : .array(item.liveItem?.debugRows.map { .string(Self.word($0.state)) } ?? [])
        fields["open_links"] = .array((item.liveItem?.debugOpenLinks ?? []).map { .string($0) })
        fields["menu"] = .array(item.debugMenuTitles.map { .string($0) })
        return .object(fields)
    }

    /// A click like one of the mouse, but only through this app's own queue.
    /// Returns at once: it may open a menu.
    func clickItem(_ value: (String) -> String?) -> AgentHTTPResponse {
        guard let item = debugStatusItem, let button = item.debugButton, let window = button.window
        else { return .text(500, "no item") }
        let x = Double(value("x") ?? "") ?? 0
        // From the top of the window.
        let y = window.frame.height - (Double(value("y") ?? "") ?? window.frame.height / 2)
        let place = NSPoint(x: button.convert(NSPoint(x: x, y: 0), to: nil).x, y: y)
        let copy = value("copy") == nil ? nil : ItemCopy(of: button)
        if value("copy") != nil, copy == nil { return .text(200, "one display") }
        let number = (copy ?? window).windowNumber
        var flags: NSEvent.ModifierFlags = []
        if value("alt") != nil { flags.insert(.option) }
        if value("shift") != nil { flags.insert(.shift) }
        let isRight = value("right") != nil
        func post(_ type: NSEvent.EventType) {
            guard let event = NSEvent.mouseEvent(
                with: type, location: place, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            NSApp.postEvent(event, atStart: false)
        }
        if value("only") != "up" { post(isRight ? .rightMouseDown : .leftMouseDown) }
        if value("only") != "down" { post(isRight ? .rightMouseUp : .leftMouseUp) }
        return .text(200, "ok")
    }

    /// Stands in for the item's copy on another display, as far as AppKit may
    /// use one: a window of its own, whose clicks run the action of the button.
    private final class ItemCopy: NSWindow {
        private static var last: ItemCopy?
        private let button: NSStatusBarButton

        init?(of button: NSStatusBarButton) {
            guard let own = button.window?.frame, let screen = NSScreen.screens.first(where: {
                !$0.frame.intersects(own) && $0.frame.width > own.width
            })?.frame else { return nil }
            self.button = button
            super.init(contentRect: NSRect(x: screen.minX, y: screen.maxY - own.height,
                                           width: own.width, height: own.height),
                       styleMask: .borderless, backing: .buffered, defer: false)
            isReleasedWhenClosed = false
            alphaValue = 0
            level = .statusBar
            orderFrontRegardless()
            Self.last?.close()
            Self.last = self
        }

        override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }

        override func sendEvent(_ event: NSEvent) {
            guard event.type == .leftMouseUp || event.type == .rightMouseUp else { return }
            NSApp.sendAction(button.action!, to: button.target, from: button)
        }
    }

    /// What assistive tools do.
    func pressItem(_ index: Int, isMenu: Bool = false) -> AgentHTTPResponse {
        let children = debugStatusItem?.debugButton?.accessibilityChildren() ?? []
        guard children.indices.contains(index), children[index] is StatusZoneElement
        else { return .text(400, "no such zone") }
        // Later: it may open a menu.
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                let children = self.debugStatusItem?.debugButton?.accessibilityChildren() ?? []
                let element = children[index] as? StatusZoneElement
                _ = isMenu ? element?.accessibilityPerformShowMenu() : element?.accessibilityPerformPress()
            }
        }
        return .text(200, "ok")
    }

    func chooseFromItem(_ value: (String) -> String?) -> AgentHTTPResponse {
        guard let popover = debugStatusItem?.agentPopover, popover.isShown
        else { return .text(400, "not open") }
        if let tool = value("disconnect").flatMap(AgentTool.init) {
            popover.disconnect(tool)
        } else {
            popover.answer()
        }
        return .text(200, "ok")
    }

    // MARK: Live streaming

    static func word(_ state: LiveVisitorList.Row.State) -> String {
        if case .connected = state { "connected" } else { "\(state)" }
    }

    /// Visitors that do not exist, the first of them with names that are hard to show.
    private static let visitors: [(LiveProtocol.Visitor, String, String)] = {
        let names = ["Zoe", "👩🏽‍💻 Ümit", String(repeating: "Wichtig ", count: 5), "", "مريم", "Zoe"]
        return (0..<40).map { index in
            let key = VisitorKey(P256.KeyAgreement.PrivateKey().publicKey)
            return (.init(link: .recording, key: key),
                    index < names.count ? names[index] : "Guest \(index)",
                    String("ABCDEFGHJKLMNPQRSTUV".dropFirst(index % 17).prefix(4)))
        }
    }()

    /// `waiting` and `viewers` are numbers of visitors, as in "0,3", or how many.
    private func pretend(_ value: (String) -> String?) -> LiveStatus {
        func chosen(_ name: String, from start: Int) -> [Int] {
            guard let text = value(name) else { return [] }
            if text.contains(",") { return text.split(separator: ",").compactMap { Int($0) } }
            return Array(start..<start + (Int(text) ?? 0))
        }
        var status = LiveStatus()
        status.relays = Int(value("relays") ?? "") ?? 1
        status.openLinks = value("stopped") != nil ? [] : [.permanent, .recording]
        status.knocking = Int(value("door") ?? "") ?? 0
        // Those named in `verified` have an account.
        let verified = Set(chosen("verified", from: 0))
        func account(_ index: Int) -> LiveAccount? {
            verified.contains(index) ? .init(id: "\(index)", name: Self.visitors[index].1) : nil
        }
        status.waiting = chosen("waiting", from: 0).map {
            .init(visitor: Self.visitors[$0].0, name: Self.visitors[$0].1, code: Self.visitors[$0].2,
                  account: account($0))
        }
        let now = ProcessInfo.processInfo.systemUptime
        status.viewers = chosen("viewers", from: status.waiting.count).map {
            .init(peer: $0, visitor: Self.visitors[$0].0, name: Self.visitors[$0].1,
                  code: Self.visitors[$0].2, since: now - 75 - Double($0) * 1300, tier: .full,
                  account: account($0))
        }
        return status
    }

    func renderViewers(_ value: (String) -> String?, isDark: Bool) -> AgentHTTPResponse {
        let status = pretend(value)
        var list = LiveVisitorList(status)
        if value("handled") != nil {
            // The first is let in, the second not, the third gets kicked, the last leaves.
            _ = list.allow(Self.visitors[0].0, at: 10)
            _ = list.deny(Self.visitors[1].0, at: 10)
            _ = list.kick(Self.visitors[2].0, at: 10)
            var later = status
            later.viewers.removeLast()
            list.update(later, at: 10.1)
        }
        let content = ViewersPopoverContent(
            rows: list.rows, atDoor: status.knocking,
            isPermanentLinkOpen: status.openLinks.contains(.permanent), isSharing: !status.openLinks.isEmpty, perform: { _ in })
        let size = NSHostingView(rootView: content).fittingSize
        return png(content, size: size, isDark: isDark)
    }

    /// The card that asks whether to let people in.
    func renderRequests(_ value: (String) -> String?, isDark: Bool) -> AgentHTTPResponse {
        var requests = LiveRequests()
        requests.update(pretend(value).waiting, at: 0)
        let content = LiveRequestCardContent(requests: requests.visible, more: requests.more, perform: { _ in })
        let size = NSHostingView(rootView: content).fittingSize
        return png(content, size: size, isDark: isDark)
    }

    /// The card as it is on screen.
    private func requestCard(_ card: LiveRequestCard) -> AgentJSON {
        let panel = card.debugPanel, requests = card.debugRequests
        let screen = NSScreen.screens.first?.visibleFrame ?? .zero
        let info = panel.flatMap {
            CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID($0.windowNumber)) as? [[String: Any]]
        }?.first
        var fields: [String: AgentJSON] = [:]
        fields["is_on_screen"] = .bool(info?[kCGWindowIsOnscreen as String] as? Bool ?? false)
        fields["is_key"] = .bool(panel?.isKeyWindow ?? false)
        fields["app_is_active"] = .bool(NSApp.isActive)
        fields["gap_right"] = .double(Double(screen.maxX - (panel?.frame.maxX ?? 0)))
        fields["gap_top"] = .double(Double(screen.maxY - (panel?.frame.maxY ?? 0)))
        fields["names"] = .array(requests.visible.map { .string($0.name) })
        fields["verified"] = .array(requests.visible.map { .bool($0.account != nil) })
        fields["more"] = .int(requests.more)
        return .object(fields)
    }

    /// The section in Settings, or the licences.
    func renderLive(_ value: (String) -> String?, isDark: Bool) -> AgentHTTPResponse {
        let height = Double(value("h") ?? "") ?? 400
        if let name = value("licence") {
            return png(AcknowledgementsView(selection: name), size: CGSize(width: 620, height: 460),
                       isDark: isDark)
        }
        guard let live = debugStatusItem?.live else { return .text(500, "no item") }
        let form = Form { LiveSettingsSection(showsEverything: value("all") != nil) }
            .formStyle(.grouped).environmentObject(live)
        return png(form, size: CGSize(width: 520, height: height), isDark: isDark)
    }

    func liveCommand(_ value: (String) -> String?) -> AgentHTTPResponse {
        guard let live = debugStatusItem?.liveItem else { return .text(500, "no item") }
        func visitor(_ name: String) -> LiveProtocol.Visitor? {
            value(name).flatMap { Int($0) }.flatMap { index in
                live.debugRows.indices.contains(index) ? live.debugRows[index].visitor : nil
            }
        }
        if value("clipboard") != nil {
            return Clipboard.debugContents.map { .text(200, $0) } ?? .text(500, "the user's")
        }
        if value("clear") != nil { Clipboard.copy("") }
        if let count = value("remember").flatMap({ Int($0) }) {
            debugStatusItem?.live?.debugAllow(Dictionary(uniqueKeysWithValues:
                Self.visitors.prefix(count).enumerated().map { ("\($0)", $1.1) }))
        }
        if value("remembered") != nil {
            return .text(200, (debugStatusItem?.live?.allowedAccounts ?? [])
                .map { $0.name }.joined(separator: "|"))
        }
        if value("forget") != nil {
            debugStatusItem?.live.map { live in live.allowedAccounts.first.map { live.forget(account: $0.id) } }
        }
        if let host = value("turn") {
            debugStatusItem?.live?.setTURN(host.isEmpty ? nil : .init(
                host: host, port: 80, user: "screc", password: "secret", isShared: true))
        }
        if value("reset") != nil { debugStatusItem?.live?.resetPermanentLink() }
        if value("limit") != nil { return .text(200, "\(Prefs.liveViewerLimit)") }
        if value("on") != nil { live.debugEnable(true) }
        if value("off") != nil { live.debugEnable(false) }
        if value("permanent") != nil { return .text(200, live.debugPermanentLink ?? "") }
        if value("pretend") != nil { live.debugStatus = pretend(value) }
        if value("real") != nil { live.debugStatus = nil }
        if let visitor = visitor("allow") { live.perform(.allow(visitor)) }
        if let visitor = visitor("allow-always") { live.perform(.allowAlways(visitor)) }
        if value("card") != nil { return .text(200, requestCard(live.debugCard).text) }
        for (name, decision) in [("card-allow", LiveRequestCard.Decision.allow), ("card-deny", .deny),
                                 ("card-always", .allowAlways)] {
            let visible = live.debugCard.debugRequests.visible
            if let index = value(name).flatMap({ Int($0) }), visible.indices.contains(index) {
                live.debugCard.perform(.decide(visible[index].visitor, decision))
            }
        }
        if value("card-dismiss") != nil { live.debugCard.perform(.dismiss) }
        if let visitor = visitor("deny") { live.perform(.deny(visitor)) }
        if let visitor = visitor("kick") { live.perform(.kick(visitor)) }
        switch value("copy") {
        case "recording": live.perform(.copyRecordingLink)
        case "permanent": live.perform(.copyPermanentLink)
        default: break
        }
        if value("stop-sharing") != nil { live.perform(.stopSharing) }
        return .text(200, "ok")
    }
}
#endif
