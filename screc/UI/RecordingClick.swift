import AppKit

/// What a click on the status item means while recording.
enum RecordingClick {
    case stop, togglePause, saveAndContinue

    static func decide(_ modifiers: NSEvent.ModifierFlags) -> RecordingClick {
        guard modifiers.contains(.option) else { return .stop }
        return modifiers.contains(.shift) ? .saveAndContinue : .togglePause
    }
}
