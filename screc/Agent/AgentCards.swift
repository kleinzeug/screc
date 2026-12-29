import Foundation

/// The notification cards of all tools: what is open, in which order, and when
/// it leaves. Pure; time comes in from outside.
struct AgentCards {
    enum State: String, Sendable {
        case working, question, done, error
        var isFinished: Bool { self == .done || self == .error }
    }

    struct Card: Identifiable, Equatable, Sendable {
        let id: String
        let tool: AgentTool
        var state: State
        var title: String
        var text = ""
        /// 0 to 1, only while working.
        var progress: Double?
        /// Only in a question, like the field.
        var buttons: [String] = []
        var hasTextField = false
        var placeholder: String?
        /// Its tool has gone quiet; the card leaves soon.
        var isStale = false

        fileprivate(set) var order = 0
        fileprivate(set) var changed: Date
        /// Runs only while the card can be seen.
        fileprivate(set) var leavesAt: Date?
    }

    /// What a call asks for. Fields left out stay as they are.
    struct Change: Equatable {
        var cardID: String?
        /// Nil closes the card.
        var state: State?
        var title: String?
        var text: String?
        var progress: Double?
        var buttons: [String]?
        var hasTextField = false
        var placeholder: String?
    }

    static let maxPerTool = 5
    static let maxVisible = 3
    static let finishedLifetime: TimeInterval = 12
    /// What is left at least when the pointer leaves a finished card.
    static let releaseLifetime: TimeInterval = 4
    static let quietLimit: TimeInterval = 600
    static let staleLifetime: TimeInterval = 60
    private static let maxRemembered = 100

    private(set) var open: [Card] = []
    /// Cards that are gone, so that their tool can go on using the ID.
    private var gone: [(card: Card, wasDismissed: Bool)] = []
    private var lastOrder = 0

    // MARK: From the agent

    /// The ID of the card.
    mutating func apply(_ change: Change, from tool: AgentTool, now: Date = Date()) throws -> String {
        let index = open.firstIndex { $0.id == change.cardID && $0.tool == tool }
        let goneIndex = gone.firstIndex { $0.card.id == change.cardID && $0.card.tool == tool }
        if let id = change.cardID, index == nil, goneIndex == nil {
            throw AgentArgumentError(message: "You have no card `\(id)`. Omit `card_id` for a new one.")
        }
        guard let state = change.state else {
            guard let id = change.cardID else {
                throw AgentArgumentError(message: "`card_id` is required to close a card.")
            }
            if let index { remember(open.remove(at: index)) }
            return id
        }

        let old = index.map { open[$0] } ?? goneIndex.map { gone[$0].card }
        guard let title = change.title.map(Self.line) ?? old?.title, !title.isEmpty else {
            throw AgentArgumentError(message: "`title` is required for a new card.")
        }
        var card = old ?? Card(id: Self.newID(), tool: tool, state: state, title: title, changed: now)
        card.state = state
        card.title = title
        if let text = change.text { card.text = Self.clean(text) }
        if state == .question {
            if let buttons = change.buttons { card.buttons = buttons.map(Self.line) }
            if change.hasTextField {
                card.hasTextField = true
                card.placeholder = change.placeholder.map(Self.line)
            }
            guard !card.buttons.isEmpty || card.hasTextField else {
                throw AgentArgumentError(message: "A question needs `buttons` or `text_field`.")
            }
            guard Set(card.buttons).count == card.buttons.count, !card.buttons.contains("") else {
                throw AgentArgumentError(message: "`buttons` must have different, visible labels.")
            }
        } else {
            guard change.buttons?.isEmpty != false, !change.hasTextField else {
                throw AgentArgumentError(
                    message: "`buttons` and `text_field` only go with state `question`.")
            }
            card.buttons = []
            card.hasTextField = false
            card.placeholder = nil
        }
        guard change.progress == nil || state == .working else {
            throw AgentArgumentError(message: "`progress` only goes with state `working`.")
        }
        card.progress = state == .working ? change.progress ?? card.progress : nil
        card.changed = now
        card.leavesAt = nil
        card.isStale = false

        if let index {
            open[index] = card
            return card.id
        }
        // The user has closed it. Progress alone does not bring it back.
        if let goneIndex, gone[goneIndex].wasDismissed, state == .working {
            gone[goneIndex].card = card
            return card.id
        }
        guard open.filter({ $0.tool == tool }).count < Self.maxPerTool else {
            throw AgentCallError(code: .tooManyCards, message: "At most \(Self.maxPerTool) cards "
                + "can be open at once. Update or close one of yours.")
        }
        if let goneIndex { gone.remove(at: goneIndex) }
        lastOrder += 1
        card.order = lastOrder
        open.append(card)
        return card.id
    }

    mutating func removeAll(of tool: AgentTool) {
        open.removeAll { $0.tool == tool }
        gone.removeAll { $0.card.tool == tool }
    }

    // MARK: From the user

    /// Answered or closed by the user.
    mutating func take(_ id: String, dismissed: Bool) -> Card? {
        guard let index = open.firstIndex(where: { $0.id == id }) else { return nil }
        let card = open.remove(at: index)
        remember(card, dismissed: dismissed)
        return card
    }

    // MARK: On screen

    /// Questions first, then the newest.
    var sorted: [Card] {
        open.sorted {
            ($0.state == .question ? 1 : 0, $0.order) > ($1.state == .question ? 1 : 0, $1.order)
        }
    }

    func visible(isExpanded: Bool = false) -> [Card] {
        isExpanded ? sorted : Array(sorted.prefix(Self.maxVisible))
    }

    /// Lets go of what has been up for long enough. `held` cards are being
    /// pointed at or typed into. Returns whether anything changed.
    mutating func tick(now: Date = Date(), visible: Set<String>, held: Set<String>,
                       isListening: (AgentTool) -> Bool,
                       lastCall: (AgentTool) -> Date?) -> Bool {
        let before = open
        open = open.compactMap { card in
            var card = card
            switch card.state {
            case .question:
                return card
            case .done, .error:
                guard visible.contains(card.id) else { return card }
                var leavesAt = card.leavesAt ?? now.addingTimeInterval(Self.finishedLifetime)
                if held.contains(card.id) {
                    leavesAt = max(leavesAt, now.addingTimeInterval(Self.releaseLifetime))
                }
                card.leavesAt = leavesAt
                return leavesAt > now ? card : nil
            case .working:
                let quiet = isListening(card.tool) ? 0
                    : now.timeIntervalSince(max(card.changed, lastCall(card.tool) ?? .distantPast))
                card.isStale = quiet >= Self.quietLimit
                return quiet < Self.quietLimit + Self.staleLifetime ? card : nil
            }
        }
        for card in before where !open.contains(where: { $0.id == card.id }) { remember(card) }
        return open != before
    }

    private mutating func remember(_ card: Card, dismissed: Bool = false) {
        gone.append((card, dismissed))
        gone.removeFirst(max(gone.count - Self.maxRemembered, 0))
    }

    private static func newID() -> String {
        String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8))
    }

    /// Without characters that cannot be seen but change how the rest reads.
    static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            switch $0.properties.generalCategory {
            case .control: $0 == "\n" || $0 == "\t"
            // Joins emoji; the rest here reorders or hides text.
            case .format: $0 == "\u{200D}"
            default: true
            }
        })).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func line(_ text: String) -> String {
        clean(text).components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

extension AgentCards.Change {
    init(_ arguments: AgentArguments) {
        self.init(cardID: arguments.string("card_id"),
                  state: arguments.string("state").flatMap(AgentCards.State.init),
                  title: arguments.string("title"), text: arguments.string("text"),
                  progress: arguments.number("progress"), buttons: arguments.strings("buttons"),
                  hasTextField: arguments.has("text_field"),
                  placeholder: arguments["text_field"]?["placeholder"]?.string)
    }
}
