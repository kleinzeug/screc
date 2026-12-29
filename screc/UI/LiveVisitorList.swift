import Foundation

/// The people in the viewers' popover, while it is open. Names are chosen by strangers
/// and can be alike, so a click must never land on somebody else: rows stay where they
/// are, also of people who have gone, and new ones come last.
struct LiveVisitorList: Equatable {
    struct Row: Identifiable, Equatable {
        enum State: Equatable {
            case waiting
            /// Let in, not connected yet.
            case connecting
            case connected(LiveProtocol.PeerID, since: TimeInterval)
            case denied, kicked, left
        }
        let visitor: LiveProtocol.Visitor
        var name: String
        let code: String
        var account: LiveAccount?
        var state: State
        /// When it got the buttons it has now.
        var changed: TimeInterval
        var id: LiveProtocol.Visitor { visitor }
    }

    /// A click so soon after a row came or got other buttons was meant for something
    /// else: a double click on Allow would be a click on Kick.
    static let guardTime = 0.7
    /// The status takes a moment to agree with what was clicked.
    private static let settleTime = 2.0
    /// Longer than connecting may take.
    private static let connectTime = 20.0

    private(set) var rows: [Row] = []

    init(_ status: LiveStatus) {
        update(status, at: 0)
        // They were there before the popover.
        for index in rows.indices { rows[index].changed = -.infinity }
    }

    mutating func update(_ status: LiveStatus, at now: TimeInterval) {
        var found: [LiveProtocol.Visitor: (name: String, code: String, account: LiveAccount?, state: Row.State)] = [:]
        for waiting in status.waiting {
            found[waiting.visitor] = (waiting.name, waiting.code, waiting.account, .waiting)
        }
        for viewer in status.viewers {
            found[viewer.visitor] = (viewer.name, viewer.code, viewer.account,
                                     .connected(viewer.peer, since: viewer.since))
        }
        for index in rows.indices {
            let row = rows[index]
            let isSettling = now - row.changed < Self.settleTime
            guard let entry = found.removeValue(forKey: row.visitor) else {
                switch row.state {
                case .waiting, .connected: set(.left, index, at: now)
                case .connecting where now - row.changed > Self.connectTime:
                    set(.left, index, at: now)
                case .connecting, .denied, .kicked, .left: break
                }
                continue
            }
            rows[index].name = entry.name
            if (row.account == nil) != (entry.account == nil), entry.state == .waiting {
                // It has a button more or less.
                rows[index].changed = now
            }
            rows[index].account = entry.account
            switch (row.state, entry.state) {
            case (.connecting, .waiting), (.denied, .waiting), (.kicked, .connected):
                if !isSettling { set(entry.state, index, at: now) }
            default: set(entry.state, index, at: now)
            }
        }
        for visitor in status.waiting.map(\.visitor) + status.viewers.map(\.visitor) {
            guard let entry = found.removeValue(forKey: visitor) else { continue }
            rows.append(Row(visitor: visitor, name: entry.name, code: entry.code,
                            account: entry.account, state: entry.state, changed: now))
        }
    }

    private mutating func set(_ state: Row.State, _ index: Int, at now: TimeInterval) {
        guard rows[index].state != state else { return }
        rows[index].state = state
        rows[index].changed = now
    }

    // MARK: Clicks. Nil or false: it does not count.

    mutating func allow(_ visitor: LiveProtocol.Visitor, at now: TimeInterval) -> Bool {
        decide(visitor, .connecting, at: now)
    }

    mutating func deny(_ visitor: LiveProtocol.Visitor, at now: TimeInterval) -> Bool {
        decide(visitor, .denied, at: now)
    }

    mutating func kick(_ visitor: LiveProtocol.Visitor, at now: TimeInterval) -> LiveProtocol.PeerID? {
        guard let index = clickable(visitor, at: now),
              case .connected(let peer, _) = rows[index].state else { return nil }
        set(.kicked, index, at: now)
        return peer
    }

    private mutating func decide(_ visitor: LiveProtocol.Visitor, _ state: Row.State,
                                 at now: TimeInterval) -> Bool {
        guard let index = clickable(visitor, at: now), rows[index].state == .waiting else { return false }
        set(state, index, at: now)
        return true
    }

    private func clickable(_ visitor: LiveProtocol.Visitor, at now: TimeInterval) -> Int? {
        rows.firstIndex { $0.visitor == visitor && now - $0.changed >= Self.guardTime }
    }
}
