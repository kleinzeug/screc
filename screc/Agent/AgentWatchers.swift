import Foundation

/// Which tools are looking at the recording, for the symbol in the menu bar. A
/// single look counts for a while, so that it can be noticed.
struct AgentWatchers: Equatable {
    static let afterglow: TimeInterval = 10

    private var streams: [AgentTool: Int] = [:]
    private var lastLook: [AgentTool: Date] = [:]

    mutating func look(_ tool: AgentTool, now: Date = Date()) { lastLook[tool] = now }

    mutating func beginStream(_ tool: AgentTool) { streams[tool, default: 0] += 1 }

    /// `hasGlow` is false if there is nothing left to notice: the recording is
    /// over, or the tool was disconnected.
    mutating func endStream(_ tool: AgentTool, hasGlow: Bool, now: Date = Date()) {
        streams[tool] = max((streams[tool] ?? 0) - 1, 0)
        if hasGlow { look(tool, now: now) }
    }

    func openStreams(of tool: AgentTool) -> Int { streams[tool] ?? 0 }

    func current(now: Date = Date()) -> [AgentTool] {
        AgentTool.allCases.filter { tool in
            openStreams(of: tool) > 0
                || lastLook[tool].map { now.timeIntervalSince($0) < Self.afterglow } ?? false
        }
    }

    /// The recording is over; nobody has seen anything of the next one yet.
    mutating func forgetLooks() { lastLook = [:] }
    mutating func forget(_ tool: AgentTool) { lastLook[tool] = nil }
}
