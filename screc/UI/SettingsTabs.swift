import AppKit
import SwiftUI

/// The pages of the settings window.
enum SettingsTab: String, CaseIterable {
    case general, video, input, hotkeys, broadcast, agents, about

    var label: String {
        switch self {
        case .general: "General"
        case .video: "Video"
        case .input: "Sound & Input"
        case .hotkeys: "Hotkeys"
        case .broadcast: "Broadcast"
        case .agents: "AI Agents"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .video: "video"
        case .input: "mic"
        case .hotkeys: "command"
        case .broadcast: "dot.radiowaves.left.and.right"
        case .agents: "sparkles"
        case .about: "info.circle"
        }
    }
}

/// Which page is open. The bar at the top is a toolbar like the one of other settings
/// windows; the view only follows, so edits on other pages stay until Apply or Cancel.
@MainActor
final class SettingsTabs: NSObject, ObservableObject, NSToolbarDelegate {
    @Published var current: SettingsTab {
        didSet {
            toolbar?.selectedItemIdentifier = .init(current.rawValue)
            if isRemembered { UserDefaults.standard.set(current.rawValue, forKey: DefaultsKey.settingsTab) }
        }
    }
    private let isRemembered: Bool
    private weak var toolbar: NSToolbar?

    /// Without `fixed` it begins with the page that was open last.
    init(fixed: SettingsTab? = nil) {
        isRemembered = fixed == nil
        current = fixed ?? UserDefaults.standard.string(forKey: DefaultsKey.settingsTab)
            .flatMap(SettingsTab.init) ?? .general
    }

    func attach(to window: NSWindow) {
        let toolbar = NSToolbar(identifier: "settings")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.selectedItemIdentifier = .init(current.rawValue)
        window.toolbarStyle = .preference
        window.toolbar = toolbar
        self.toolbar = toolbar
    }

    private static let identifiers = SettingsTab.allCases.map { NSToolbarItem.Identifier($0.rawValue) }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.identifiers }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.identifiers }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.identifiers }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = SettingsTab(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = tab.label
        item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.label)
        item.target = self
        item.action = #selector(choose(_:))
        return item
    }

    @objc private func choose(_ item: NSToolbarItem) {
        if let tab = SettingsTab(rawValue: item.itemIdentifier.rawValue) { current = tab }
    }
}
