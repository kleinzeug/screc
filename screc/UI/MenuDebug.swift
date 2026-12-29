#if DEBUG
import AppKit
import SwiftUI

/// Pictures of the menu and the settings window without opening them.
extension AgentController {
    /// `submenu`: the title of one instead of the menu itself.
    func renderMenu(submenu: String?, isDark: Bool) -> AgentHTTPResponse {
        guard var menu = debugStatusItem?.debugMenu else { return .text(500, "no item") }
        if let submenu {
            guard let found = menu.items.first(where: { $0.title.hasPrefix(submenu) })?.submenu
            else { return .text(404, "no such submenu") }
            menu = found
        }
        let items = menu.items.filter { !$0.isAlternate }
        let view = VStack(alignment: .leading, spacing: 0) {
            ForEach(items, id: \.self) { item in
                if item.isSeparatorItem {
                    Divider().padding(.horizontal, 12).padding(.vertical, 5)
                } else if item.isSectionHeader {
                    Text(item.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.leading, 14).padding(.top, 5).padding(.bottom, 2)
                } else {
                    HStack(spacing: 0) {
                        Text(item.state == .on ? "✓" : "").frame(width: 24)
                        MenuTitle(title: item.attributedTitle ?? NSAttributedString(
                            string: item.title, attributes: [
                                .font: NSFont.menuFont(ofSize: 0),
                                .foregroundColor: item.isEnabled ? NSColor.labelColor : .tertiaryLabelColor,
                            ])).fixedSize()
                        Spacer(minLength: 24)
                        if item.submenu != nil { Image(systemName: "chevron.right").font(.system(size: 10)) }
                        if !item.keyEquivalent.isEmpty {
                            Text("⌘" + item.keyEquivalent.uppercased()).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.trailing, 12).padding(.vertical, 3)
                }
            }
        }
        .padding(.vertical, 6)
        let size = NSHostingView(rootView: view.fixedSize()).fittingSize
        return png(view, size: CGSize(width: max(size.width, 280), height: size.height), isDark: isDark)
    }

    func renderSettingsWindow(tab: SettingsTab, isDark: Bool) -> AgentHTTPResponse {
        let tabs = SettingsTabs(fixed: tab)
        let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(
            permissions: PermissionManager(), tabs: tabs, onClose: {})
            .environmentObject(self).environmentObject(debugStatusItem!.live!)))
        window.title = "screc Settings"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        tabs.attach(to: window)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        guard let frame = window.contentView?.superview,
              let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
        else { return .text(500, "no bitmap") }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        return .init(status: 200, headers: ["Content-Type": "image/png"],
                     body: .data(bitmap.representation(using: .png, properties: [:]) ?? Data()))
    }

    private struct MenuTitle: NSViewRepresentable {
        let title: NSAttributedString
        func makeNSView(context: Context) -> NSTextField { NSTextField(labelWithAttributedString: title) }
        func updateNSView(_ view: NSTextField, context: Context) { view.attributedStringValue = title }
    }
}
#endif
