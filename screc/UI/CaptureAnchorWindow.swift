import AppKit
@preconcurrency import ScreenCaptureKit

/// One transparent, click-through point that is on screen while screc records.
///
/// Whole screens and regions are recorded with a filter that leaves out screc
/// as an application. ScreenCaptureKit only knows applications that have a
/// window on screen — a status item does not count (macOS 27.2) — and the
/// filter is built once, before the recording starts. Without this window,
/// anything screc opens later would be recorded.
///
/// `sharingType = .none` is no alternative: macOS ignores it.
final class CaptureAnchorWindow: NSPanel {
    @MainActor
    static func show() -> CaptureAnchorWindow {
        let origin = NSScreen.screens.first?.frame.origin ?? .zero
        let window = CaptureAnchorWindow(
            contentRect: NSRect(origin: origin, size: NSSize(width: 1, height: 1)),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary,
                                     .ignoresCycle]
        window.isReleasedWhenClosed = false
        window.setAccessibilityElement(false)
        window.orderFrontRegardless()
        return window
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// screc as ScreenCaptureKit sees it, for `excludingApplications`. Waits
    /// up to a second for the anchor to be noticed. `isComplete` is false if
    /// this process is still missing: what it shows would then be recorded.
    nonisolated static func ownApplications() async throws -> (apps: [SCRunningApplication], isComplete: Bool) {
        let me = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier
        var apps: [SCRunningApplication] = []
        for attempt in 0..<20 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(50)) }
            let content = try await SCShareableContent
                .excludingDesktopWindows(true, onScreenWindowsOnly: true)
            apps = content.applications.filter {
                $0.processID == me || (bundleID != nil && $0.bundleIdentifier == bundleID)
            }
            if apps.contains(where: { $0.processID == me }) { return (apps, true) }
        }
        return (apps, false)
    }
}
