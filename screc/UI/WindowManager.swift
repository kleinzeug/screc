import AppKit
import SwiftUI

/// AppKit-owned windows hosting SwiftUI content. A menu-bar (accessory) app
/// cannot reliably present SwiftUI `Window`/`Settings` scenes, so windows are
/// managed here with the activation-policy dance: flip to .regular to show a
/// window, back to .accessory when the last one closes.
@MainActor
final class WindowManager: NSObject, NSWindowDelegate {
    private let state: AppState
    private let permissions: PermissionManager
    private let store: RecordingStore
    private let agents: AgentController
    private let live: LiveController
    private var onboardingWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private let settingsTabs = SettingsTabs()
    private var gifEditorWindow: NSWindow?

    init(state: AppState, permissions: PermissionManager, store: RecordingStore,
         agents: AgentController, live: LiveController) {
        self.state = state
        self.permissions = permissions
        self.store = store
        self.agents = agents
        self.live = live
        super.init()
    }

    func showOnboarding() {
        if onboardingWindow == nil {
            let root = OnboardingView(permissions: permissions) { [weak self] in
                UserDefaults.standard.set(true, forKey: DefaultsKey.hasCompletedOnboarding)
                self?.onboardingWindow?.close()
            }
            let window = makeWindow(title: "Welcome to screc",
                                    content: AnyView(root))
            // Modern translucent style: blur extends edge-to-edge with no
            // titlebar divider; traffic lights float over the content.
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            onboardingWindow = window
        }
        present(onboardingWindow!)
        permissions.startPolling()
    }

    /// `tab`: the page to open. Otherwise the last one.
    func showSettings(tab: SettingsTab? = nil) {
        if let tab { settingsTabs.current = tab }
        // Rebuilt every time on purpose: the view buffers its edits in @State
        // until Apply, so a reused window would reopen showing a draft the
        // user had cancelled.
        if let existing = settingsWindow, existing.isVisible {
            present(existing)
            return
        }
        settingsWindow?.close()
        let window = makeWindow(
            title: "screc Settings",
            content: AnyView(SettingsView(permissions: permissions, tabs: settingsTabs,
                                          onClose: { [weak self] in
                                              self?.settingsWindow?.close()
                                          })
                .environmentObject(agents)
                .environmentObject(live)))
        settingsTabs.attach(to: window)
        settingsWindow = window
        present(window)
    }

    func showGIFEditor(url: URL) {
        gifEditorWindow?.close()
        gifEditorWindow = nil
        // Loading thumbnail-decodes every frame — off the main thread, or a
        // large GIF beachballs the whole app.
        Task { [weak self] in
            do {
                let document = try await Task.detached(priority: .userInitiated) {
                    try GIFDocument.load(url: url)
                }.value
                self?.presentGIFEditor(document: document, url: url)
            } catch {
                NSApp.activate()
                let alert = NSAlert.screc()
                alert.messageText = "Couldn't open GIF"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    private func presentGIFEditor(document: GIFDocument, url: URL) {
        let view = GIFFrameEditorView(
            document: document,
            onSaved: { [weak self] savedURL in
                self?.store.updateBytes(for: savedURL)
            },
            onClose: { [weak self] in
                self?.gifEditorWindow?.close()
            })
        let window = makeWindow(title: "Edit GIF — \(url.lastPathComponent)",
                                content: AnyView(view))
        window.styleMask.insert(.resizable)
        gifEditorWindow = window
        present(window)
    }

    private func makeWindow(title: String, content: AnyView) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.title = title
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        // Deliberately left capturable. screc's own recordings exclude this
        // app through the capture filter, so these windows never show up in
        // them, and they have to stay visible to Screen Sharing, screenshots
        // and every other recorder.
        window.center()
        return window
    }

    private func present(_ window: NSWindow) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        // True center of the visible screen area — NSWindow.center() would
        // park it in the upper third.
        if !window.isVisible, let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let frame = window.frame
            window.setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2,
                                          y: visible.midY - frame.height / 2))
        }
        window.makeKeyAndOrderFront(nil)
        // Cooperative activation from a background app is flaky on
        // Sonoma/Sequoia; this forces the window frontmost regardless.
        window.orderFrontRegardless()
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing == onboardingWindow {
            permissions.stopPolling()
        }
        if closing == settingsWindow {
            // With it goes the last chance to copy a token.
            agents.forgetSetups()
        }
        // Retreat to the menu bar once no screc window remains visible.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let stillVisible = [self.onboardingWindow, self.settingsWindow, self.gifEditorWindow]
                .compactMap { $0 }
                .contains { $0 != closing && $0.isVisible }
            if !stillVisible {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }
}
