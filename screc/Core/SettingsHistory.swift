import Foundation

/// The output configurations that were actually used, most recent first.
///
/// Switching between, say, Medium MP4 and a GIF preset otherwise means a
/// round trip through the settings window — picking the preset, checking the
/// numbers, hitting Apply. This keeps the last few within one click of the
/// menu bar. Entries are whole configs rather than preset ids, so a tweaked
/// "Custom" is just as recallable as a named preset.
enum SettingsHistory {
    /// Five is what stays skimmable in a menu; beyond that you are reading a
    /// list rather than recognising an entry.
    static let limit = 5

    static func entries() -> [RecordingConfig] {
        guard let data = UserDefaults.standard.data(forKey: DefaultsKey.settingsHistory),
              let list = try? JSONDecoder().decode([RecordingConfig].self, from: data)
        else { return [] }
        return Array(list.prefix(limit))
    }

    /// What the menu lists. The current configuration is always among them,
    /// so the list is never empty and always has one entry to check — even
    /// before anything was ever applied or recorded.
    static func menuEntries(_ history: [RecordingConfig],
                            current: RecordingConfig) -> [RecordingConfig] {
        history.contains(current) ? history : merged(history, adding: current)
    }

    /// Posted when `recall` replaces the current configuration, so an open
    /// Settings window can follow instead of later applying a stale draft.
    static let didRecall = Notification.Name("screc.settingsRecalled")

    /// Makes an entry from the menu current. A recording already running keeps
    /// the configuration it was started with.
    @MainActor
    static func recall(_ config: RecordingConfig) {
        PresetLibrary.setCurrent(config)
        remember(config)
        NotificationCenter.default.post(name: didRecall, object: nil)
    }

    /// Called when Apply lands, when a recording has started, and when an
    /// entry is recalled from the menu: the config bubbles to the front either way, so the two you alternate
    /// between stay at the top instead of sinking past the ones you don't.
    static func remember(_ config: RecordingConfig) {
        persist(merged(entries(), adding: config))
    }

    /// Pure, so the ordering rules are testable without touching defaults:
    /// an equal config moves to the front rather than duplicating, and the
    /// tail falls off the end.
    static func merged(_ existing: [RecordingConfig],
                       adding config: RecordingConfig) -> [RecordingConfig] {
        var list = existing.filter { $0 != config }
        list.insert(config, at: 0)
        return Array(list.prefix(limit))
    }

    /// The preset this config still matches, or "Custom". Resolved on every
    /// read rather than stored alongside the entry, so renaming or deleting a
    /// custom preset is reflected instead of leaving a stale label behind.
    static func name(for config: RecordingConfig) -> String {
        let presets = PresetLibrary.builtins + PresetLibrary.customPresets()
        return PresetLibrary.match(for: config, in: presets)?.name ?? "Custom"
    }

    /// The fields that actually differ between configs people alternate
    /// between — "H.264 · 1920 px · 30 fps · 3000 kbps". Deliberately short:
    /// it rides under the name in a small grey font.
    static func summary(for config: RecordingConfig) -> String {
        var parts = [config.format.shortLabel, resolution(for: config), "\(config.maxFPS) fps"]
        // Bitrate is meaningless for GIF — the palette and frame count decide
        // the size there.
        if config.format != .gif {
            parts.append("\(config.videoBitrateKbps) kbps")
        }
        if config.ringSeconds > 0 {
            parts.append("last \(RecordingConfig.ringLabel(config.ringSeconds))")
        }
        return parts.joined(separator: " · ")
    }

    private static func resolution(for config: RecordingConfig) -> String {
        switch (config.maxWidth, config.maxHeight) {
        case (nil, nil):
            return "native"
        case let (width?, height?) where width == height:
            // The linked case, which is a long-edge cap rather than a frame
            // size — one number says it without implying an aspect.
            return "\(width) px"
        case let (width?, height?):
            return "\(width)×\(height)"
        case let (width?, nil):
            return "\(width) px wide"
        case let (nil, height?):
            return "\(height) px tall"
        }
    }

    private static func persist(_ list: [RecordingConfig]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: DefaultsKey.settingsHistory)
    }
}
