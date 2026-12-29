import Foundation
import Synchronization

/// Who is calling: a tool, and which of its accesses it came in with. A call can
/// take long; before it brings or does anything, it has to be asked for again
/// with `AgentPairings.isCurrent`.
struct AgentCaller: Hashable, Sendable {
    var tool: AgentTool
    fileprivate(set) var access: Int

    /// For passing it through the MCP SDK.
    var header: String { "\(tool.rawValue) \(access)" }

    init?(header: String) {
        let parts = header.split(separator: " ")
        guard parts.count == 2, let tool = AgentTool(rawValue: String(parts[0])),
              let access = Int(parts[1]) else { return nil }
        self.init(tool: tool, access: access)
    }

    fileprivate init(tool: AgentTool, access: Int) {
        self.tool = tool
        self.access = access
    }
}

/// Which tools may connect. Only the hash of a token is kept; the token itself
/// exists in the setup the user copies and in the tool's own configuration.
final class AgentPairings: Sendable {
    struct Pairing: Codable, Equatable, Sendable {
        var tool: AgentTool
        var tokenHash: String
        var created: Date
        /// Nil until the tool has called for the first time.
        var lastUsed: Date?
    }

    static let tokenPrefix = "screc_"
    /// How exact `lastUsed` is on disk.
    private static let useInterval: TimeInterval = 60

    private struct State {
        var pairings: [Pairing]
        /// Counts up whenever what a tool has so far is taken back. Not saved:
        /// nothing that is under way survives a relaunch.
        var accesses: [AgentTool: Int] = [:]
        /// How many changes there have been.
        var version = 0
    }

    private let state: Mutex<State>
    private let save: @Sendable ([Pairing]) -> Void
    /// The version that was saved last.
    private let saved = Mutex(0)

    init(_ pairings: [Pairing] = [], save: @escaping @Sendable ([Pairing]) -> Void = { _ in }) {
        state = Mutex(State(pairings: pairings))
        self.save = save
    }

    var all: [Pairing] { state.withLock { $0.pairings } }

    func pairing(of tool: AgentTool) -> Pairing? { all.first { $0.tool == tool } }

    /// A new token for the tool. The one it had stops working, and so does what
    /// was begun with it.
    func pair(_ tool: AgentTool, now: Date = Date()) -> String {
        let token = Self.tokenPrefix + AgentSecret.make()
        change(tool) {
            $0.removeAll { $0.tool == tool }
            $0.append(Pairing(tool: tool, tokenHash: AgentSecret.hash(token), created: now))
        }
        return token
    }

    func revoke(_ tool: AgentTool) {
        change(tool) { $0.removeAll { $0.tool == tool } }
    }

    /// The tools stay connected, but what they have under way is over.
    func endAccesses() {
        state.withLock { state in
            for tool in AgentTool.allCases { state.accesses[tool, default: 0] += 1 }
        }
    }

    /// False once the tool was disconnected or set up again.
    func isCurrent(_ caller: AgentCaller) -> Bool {
        state.withLock { $0.accesses[caller.tool, default: 0] } == caller.access
    }

    /// Whose token it is, and notes that it was used.
    func authenticate(_ token: String, now: Date = Date()) -> AgentCaller? {
        let hash = AgentSecret.hash(token)
        var changed: (pairings: [Pairing], version: Int)?
        let caller = state.withLock { state -> AgentCaller? in
            var match: Int?
            for index in state.pairings.indices
            where AgentSecret.isEqual(state.pairings[index].tokenHash, hash) { match = index }
            guard let match else { return nil }
            if state.pairings[match].lastUsed.map({ now.timeIntervalSince($0) >= Self.useInterval })
                ?? true {
                state.pairings[match].lastUsed = now
                state.version += 1
                changed = (state.pairings, state.version)
            }
            let tool = state.pairings[match].tool
            return AgentCaller(tool: tool, access: state.accesses[tool, default: 0])
        }
        if let changed { save(changed.pairings, version: changed.version) }
        return caller
    }

    /// The value of an `Authorization` header → its token.
    static func bearerToken(_ header: String?) -> String? {
        guard let header, header.count > 7, header.prefix(7).lowercased() == "bearer "
        else { return nil }
        return header.dropFirst(7).trimmingCharacters(in: .whitespaces)
    }

    private func change(_ tool: AgentTool, _ body: (inout [Pairing]) -> Void) {
        let (pairings, version) = state.withLock { state in
            body(&state.pairings)
            state.accesses[tool, default: 0] += 1
            state.version += 1
            return (state.pairings, state.version)
        }
        save(pairings, version: version)
    }

    /// Never an older state over a newer one: a token that was taken back would
    /// work again after the next launch. Not under the lock of the state, which
    /// whoever hears of the change may want to read.
    private func save(_ pairings: [Pairing], version: Int) {
        saved.withLock { saved in
            guard version > saved else { return }
            save(pairings)
            saved = version
        }
    }
}
