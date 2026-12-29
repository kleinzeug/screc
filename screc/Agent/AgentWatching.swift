import Foundation

/// Keeps the menu bar informed about who is watching. Nothing of the picture
/// leaves screc before it has been told.
@MainActor
final class AgentWatching {
    private(set) var current: [AgentTool] = [] {
        didSet { if current != oldValue { onChange?() } }
    }
    var onChange: (() -> Void)?

    private var watchers = AgentWatchers()
    private var timer: Timer?

    func look(_ tool: AgentTool) { update { $0.look(tool) } }
    func beginStream(_ tool: AgentTool) { update { $0.beginStream(tool) } }
    func endStream(_ tool: AgentTool, hasGlow: Bool) {
        update { $0.endStream(tool, hasGlow: hasGlow) }
    }
    func openStreams(of tool: AgentTool) -> Int { watchers.openStreams(of: tool) }
    func recordingEnded() { update { $0.forgetLooks() } }
    func disconnected(_ tool: AgentTool) { update { $0.forget(tool) } }

    private func update(_ change: (inout AgentWatchers) -> Void = { _ in }) {
        change(&watchers)
        current = watchers.current()
        if current.isEmpty {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }
}
