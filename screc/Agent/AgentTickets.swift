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
        var caller: AgentCaller
        var target: Target
        var expires: Date
        var tool: AgentTool { caller.tool }
    }

    static let lifetime: TimeInterval = 30 * 60
    /// Per tool. Listing recordings over and over must not pile them up.
    static let maxTickets = 500

    private let tickets = Mutex<[String: Ticket]>([:])
    private let isCurrent: @Sendable (AgentCaller) -> Bool

    /// `isCurrent`: whether what a tool was given is still good. Asked at every
    /// use, so a ticket made for a call that Disconnect has overtaken opens
    /// nothing.
    init(isCurrent: @escaping @Sendable (AgentCaller) -> Bool) { self.isCurrent = isCurrent }

    func issue(_ target: Target, to caller: AgentCaller, now: Date = Date()) -> Ticket {
        tickets.withLock { tickets in
            let ticket = Ticket(id: AgentSecret.make(), caller: caller, target: target,
                                expires: now.addingTimeInterval(Self.lifetime))
            tickets = tickets.filter { $0.value.expires > now && isCurrent($0.value.caller) }
            let own = tickets.values.filter { $0.tool == caller.tool }
            if own.count >= Self.maxTickets,
               let oldest = own.min(by: { $0.expires < $1.expires }) {
                tickets[oldest.id] = nil
            }
            tickets[ticket.id] = ticket
            return ticket
        }
    }

    func ticket(_ id: String, now: Date = Date()) -> Ticket? {
        tickets.withLock { $0[id] }.flatMap { $0.expires > now && isCurrent($0.caller) ? $0 : nil }
    }

    /// Taken back, as opposed to run out. Also true long after it has run out:
    /// a stream can stay open for hours.
    func isRevoked(_ ticket: Ticket) -> Bool { !isCurrent(ticket.caller) }

    #if DEBUG
    func expireAll() {
        tickets.withLock { $0 = $0.mapValues {
            var ticket = $0
            ticket.expires = .distantPast
            return ticket
        } }
    }
    #endif
}
