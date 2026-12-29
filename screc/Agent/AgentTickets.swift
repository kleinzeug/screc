import Foundation
import Synchronization

/// Addresses that open one thing for a while without a token, because `curl`
/// and `ffmpeg` in an agent's shell do not have it.
final class AgentTickets: Sendable {
    enum Target: Equatable, Sendable {
        case file(URL)
        case live(Live)
    }

    /// What was asked for. Good for one recording.
    struct Live: Equatable, Sendable {
        var recordingID: String
        var maxEdge: Int
        var fps: Int
    }

    struct Ticket: Equatable, Sendable {
        var id: String
        var tool: AgentTool
        var target: Target
        var expires: Date
        fileprivate var revocations: Int
    }

    private struct State {
        var tickets: [String: Ticket] = [:]
        /// How often everything of a tool has been taken back.
        var revocations: [AgentTool: Int] = [:]
    }

    static let lifetime: TimeInterval = 30 * 60
    /// Per tool. Listing recordings over and over must not pile them up.
    static let maxTickets = 500

    private let state = Mutex(State())

    func issue(_ target: Target, to tool: AgentTool, now: Date = Date()) -> Ticket {
        state.withLock { state in
            let ticket = Ticket(id: AgentSecret.make(), tool: tool, target: target,
                                expires: now.addingTimeInterval(Self.lifetime),
                                revocations: state.revocations[tool, default: 0])
            state.tickets = state.tickets.filter { $0.value.expires > now }
            let own = state.tickets.values.filter { $0.tool == tool }
            if own.count >= Self.maxTickets,
               let oldest = own.min(by: { $0.expires < $1.expires }) {
                state.tickets[oldest.id] = nil
            }
            state.tickets[ticket.id] = ticket
            return ticket
        }
    }

    func ticket(_ id: String, now: Date = Date()) -> Ticket? {
        state.withLock { $0.tickets[id] }.flatMap { $0.expires > now ? $0 : nil }
    }

    /// Taken back, as opposed to run out. Also true long after it has run out:
    /// a stream can stay open for hours.
    func isRevoked(_ ticket: Ticket) -> Bool {
        state.withLock { $0.revocations[ticket.tool, default: 0] } != ticket.revocations
    }

    #if DEBUG
    func expireAll() {
        state.withLock { state in state.tickets = state.tickets.mapValues {
            var ticket = $0
            ticket.expires = .distantPast
            return ticket
        } }
    }
    #endif

    func revoke(_ tool: AgentTool? = nil) {
        state.withLock { state in
            for tool in tool.map({ [$0] }) ?? AgentTool.allCases {
                state.revocations[tool, default: 0] += 1
                state.tickets = state.tickets.filter { $0.value.tool != tool }
            }
        }
    }
}
