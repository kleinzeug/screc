import Foundation
import Synchronization

/// Addresses that open one thing for a while without a token, because `curl`
/// and `ffmpeg` in an agent's shell do not have it.
final class AgentTickets: Sendable {
    enum Target: Equatable, Sendable {
        case file(URL)
    }

    struct Ticket: Equatable, Sendable {
        var id: String
        var tool: AgentTool
        var target: Target
        var expires: Date
    }

    static let lifetime: TimeInterval = 30 * 60
    /// Per tool. Listing recordings over and over must not pile them up.
    static let maxTickets = 500

    private let tickets = Mutex<[String: Ticket]>([:])

    func issue(_ target: Target, to tool: AgentTool, now: Date = Date()) -> Ticket {
        let ticket = Ticket(id: AgentSecret.make(), tool: tool, target: target,
                            expires: now.addingTimeInterval(Self.lifetime))
        tickets.withLock { tickets in
            tickets = tickets.filter { $0.value.expires > now }
            let own = tickets.values.filter { $0.tool == tool }
            if own.count >= Self.maxTickets,
               let oldest = own.min(by: { $0.expires < $1.expires }) {
                tickets[oldest.id] = nil
            }
            tickets[ticket.id] = ticket
        }
        return ticket
    }

    func ticket(_ id: String, now: Date = Date()) -> Ticket? {
        tickets.withLock { $0[id] }.flatMap { $0.expires > now ? $0 : nil }
    }

    /// Taken back, as opposed to run out.
    func isRevoked(_ ticket: Ticket, now: Date = Date()) -> Bool {
        ticket.expires > now && tickets.withLock { $0[ticket.id] } == nil
    }

    #if DEBUG
    func expireAll() {
        tickets.withLock { tickets in tickets = tickets.mapValues {
            var ticket = $0
            ticket.expires = .distantPast
            return ticket
        } }
    }
    #endif

    func revoke(_ tool: AgentTool? = nil) {
        tickets.withLock { tickets in
            tickets = tool.map { tool in tickets.filter { $0.value.tool != tool } } ?? [:]
        }
    }
}
