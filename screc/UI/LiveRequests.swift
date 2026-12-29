import Foundation

/// The people on the card that asks whether to let them in. Anybody with a link can appear
/// here at any moment, so it shows a few at a time, stays away for a while when it was
/// closed, and never takes a click that was meant for what was there before.
struct LiveRequests: Equatable {
    struct Request: Identifiable, Equatable {
        let visitor: LiveProtocol.Visitor
        var name: String
        let code: String
        var account: LiveAccount?
        /// Since when its buttons are where they are.
        fileprivate(set) var placed: TimeInterval
        var id: LiveProtocol.Visitor { visitor }
    }

    static let maxVisible = 3
    static let guardTime = LiveVisitorList.guardTime
    /// Closed means not now. Whoever comes later may be more welcome, but not at once.
    static let quietTime = 60.0
    /// The status takes a moment to agree with what was clicked.
    private static let settleTime = 2.0

    private(set) var visible: [Request] = []
    /// Not on the card, for want of space.
    private(set) var more = 0

    private var decided: [LiveProtocol.Visitor: TimeInterval] = [:]
    private var dismissed: Set<LiveProtocol.Visitor> = []
    private var quietUntil = -Double.infinity

    /// `isHidden`: the card may not be seen now. Returns who is new on it.
    @discardableResult
    mutating func update(_ waiting: [LiveStatus.Waiting], isHidden: Bool = false,
                         at now: TimeInterval) -> [Request] {
        let present = Set(waiting.map(\.visitor))
        dismissed.formIntersection(present)
        decided = decided.filter { now - $0.value < Self.settleTime }
        let open = waiting.filter { decided[$0.visitor] == nil && !dismissed.contains($0.visitor) }
        guard !isHidden, now >= quietUntil else {
            visible = []
            more = 0
            return []
        }
        let old = visible
        var new: [Request] = []
        // In the order in which they came. Whoever moves counts as new for clicks.
        visible = open.prefix(Self.maxVisible).enumerated().map { index, person in
            var request = Request(visitor: person.visitor, name: person.name, code: person.code,
                                  account: person.account, placed: now)
            if let before = old.firstIndex(where: { $0.visitor == person.visitor }) {
                // An account brings another button, and another name may be another decision.
                let isSame = before == index && old[before].name == person.name
                    && (old[before].account == nil) == (person.account == nil)
                if isSame { request.placed = old[before].placed }
            } else {
                new.append(request)
            }
            return request
        }
        more = open.count - visible.count
        return new
    }

    /// The whole card is somewhere else now, under a pointer that was meant for what was there.
    mutating func moved(at now: TimeInterval) {
        for index in visible.indices { visible[index].placed = now }
    }

    /// Allow or Deny. False: it does not count.
    mutating func decide(_ visitor: LiveProtocol.Visitor, at now: TimeInterval) -> Bool {
        guard let request = visible.first(where: { $0.visitor == visitor }),
              decided[visitor] == nil, now - request.placed >= Self.guardTime else { return false }
        decided[visitor] = now
        return true
    }

    /// They keep waiting, and are still in the menu bar.
    mutating func dismiss(_ waiting: [LiveStatus.Waiting], at now: TimeInterval) {
        dismissed.formUnion(waiting.map(\.visitor))
        quietUntil = now + Self.quietTime
        visible = []
        more = 0
    }
}
