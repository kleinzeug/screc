import AppKit

extension NSAlert {
    /// With screc's icon as the mode is, light or dark. macOS goes by System Settings ›
    /// Appearance › Icon & widget style instead, and by default that is the light one, in dark
    /// mode, too. If a style has been chosen there, it counts.
    static func screc() -> NSAlert {
        let alert = NSAlert()
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        if isDark, UserDefaults.standard.string(forKey: "AppleIconAppearanceTheme") ?? "RegularLight" == "RegularLight",
           let icon = NSImage(named: "DarkIcon") {
            alert.icon = icon
        }
        return alert
    }
}
