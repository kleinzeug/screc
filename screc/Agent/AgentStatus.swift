import Foundation

/// What screc is doing and how it is set up, in the words of the agent
/// interface.
enum AgentStatus {
    static var presets: [RecordingPresetDef] {
        PresetLibrary.builtins + PresetLibrary.customPresets()
    }

    @MainActor
    static func json(_ state: AppState) -> AgentJSON {
        let isPaused = state.isUserPaused || state.pinnedWindowGone
        let name = switch state.phase {
        // Capture is being set up. Like a countdown, it can still be stopped,
        // and nothing else can start.
        case .idle: state.run == nil ? "idle" : "countdown"
        case .selecting: "selecting"
        case .countdown: "countdown"
        case .recording: isPaused ? "paused" : "recording"
        case .finishing: "finishing"
        }
        let stats = state.stats
        return .fields([
            "state": .string(name),
            "recording": recording(state, isPaused: isPaused),
            "ring_buffer": state.phase == .recording && stats.ringLength > 0
                ? ["filled_s": .rounded(stats.buffered), "capacity_s": .rounded(stats.ringLength)]
                : nil,
            "settings": settings(PresetLibrary.currentConfig),
        ])
    }

    @MainActor
    private static func recording(_ state: AppState, isPaused: Bool) -> AgentJSON? {
        guard state.phase == .recording, let run = state.run else { return nil }
        let pausedBy: String? = if !isPaused {
            nil
        } else if let origin = state.pausedBy {
            origin.isAgent ? "agent" : "user"
        } else {
            "window_gone"
        }
        return .fields([
            "recording_id": .string(run.id),
            "mode": .string(run.mode),
            "started_by": .string(run.origin.name),
            "duration_s": .rounded(state.stats.duration),
            "bytes": .int(Int(state.stats.bytesWritten)),
            "fps": state.activeConfig.map { .int($0.maxFPS) },
            "width": state.outputSize.map { .int($0.width) },
            "height": state.outputSize.map { .int($0.height) },
            "paused_by": pausedBy.map { .string($0) },
        ])
    }

    static func settings(_ config: RecordingConfig) -> AgentJSON {
        [
            "preset": .optional(PresetLibrary.match(for: config, in: presets)?.name),
            "format": .string(config.format.rawValue),
            "max_width": .optional(config.maxWidth),
            "max_height": .optional(config.maxHeight),
            "fps": .int(config.maxFPS),
            "video_kbps": .int(config.videoBitrateKbps),
            "ring_buffer_s": .int(config.ringSeconds),
        ]
    }
}
