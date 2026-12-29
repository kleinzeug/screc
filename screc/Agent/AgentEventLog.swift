import Foundation
import Synchronization

/// Something agents can wait for.
struct AgentEvent: Sendable {
    var id: String
    var sequence: Int
    var date: Date
    var type: String
    var by: CommandOrigin
    var recordingID: String?
    /// Described only when the event is delivered: its download address is
    /// personal, and its details are read from the file.
    var file: RecordingEvent.File?
    var fields: [String: AgentJSON] = [:]
    /// Only this tool sees the event; nil means all do.
    var audience: AgentTool?
}

/// The last events, and who is waiting for the next one. Clients hold their own
/// position as a cursor, `<launch>-<sequence>`; nothing is kept here about what
/// anyone has read, so the same cursor always gives the same events.
///
/// Usable from any thread, and never needs the main one: a wait must not hold
/// up the app, nor an open alert the wait.
final class AgentEventLog: Sendable {
    struct Batch: Sendable {
        var events: [AgentEvent] = []
        var cursor: String
        /// The cursor was from an earlier launch, or older than the log.
        var truncated = false
        var timedOut = false
    }

    enum WaitError: Error, Equatable {
        /// The tool was disconnected, or screc's interface switched off.
        case revoked
        case tooMany
    }

    static let maxWaits = 8
    /// How long after a wait a tool still counts as listening: it is probably
    /// acting on what it got.
    static let listeningGrace: TimeInterval = 90

    private enum Wake { case look, revoked }

    private struct Waiter {
        var tool: AgentTool
        var types: Set<String>?
        var continuation: CheckedContinuation<Wake, Never>
    }

    private struct State {
        var events: [AgentEvent] = []
        var last = 0
        var waiters: [UUID: Waiter] = [:]
        /// Open waits, whether or not they are parked right now.
        var waits: [UUID: AgentTool] = [:]
        var lastWaitEnd: [AgentTool: Date] = [:]
    }

    let launchID: String
    private let capacity: Int
    private let state = Mutex(State())

    init(launchID: String = AgentEventLog.makeLaunchID(), capacity: Int = 500) {
        self.launchID = launchID
        self.capacity = capacity
    }

    static func makeLaunchID() -> String {
        String((0..<6).map { _ in "abcdefghijkmnpqrstuvwxyz23456789".randomElement() ?? "a" })
    }

    // MARK: Writing

    @discardableResult
    func append(type: String, by: CommandOrigin, recordingID: String? = nil,
                file: RecordingEvent.File? = nil, fields: [String: AgentJSON] = [:],
                audience: AgentTool? = nil, date: Date = Date()) -> AgentEvent {
        let (event, woken) = state.withLock { state in
            state.last += 1
            let event = AgentEvent(id: cursor(at: state.last), sequence: state.last, date: date,
                                   type: type, by: by, recordingID: recordingID, file: file,
                                   fields: fields, audience: audience)
            state.events.append(event)
            state.events.removeFirst(max(state.events.count - capacity, 0))
            let ids = state.waiters.filter {
                Self.matches(event, tool: $0.value.tool, types: $0.value.types)
            }.keys
            return (event, ids.compactMap { state.waiters.removeValue(forKey: $0)?.continuation })
        }
        woken.forEach { $0.resume(returning: .look) }
        return event
    }

    // MARK: Reading

    /// Behind the newest event.
    var cursor: String { state.withLock { cursor(at: $0.last) } }

    private func cursor(at sequence: Int) -> String { "\(launchID)-\(sequence)" }

    /// What followed the cursor, right now. No cursor means only new events.
    func read(after cursor: String?, types: Set<String>? = nil, tool: AgentTool) -> Batch {
        state.withLock { read(&$0, after: cursor, types: types, tool: tool) }
    }

    private func read(_ state: inout State, after cursor: String?, types: Set<String>?,
                      tool: AgentTool) -> Batch {
        var batch = Batch(cursor: self.cursor(at: state.last))
        guard let cursor else { return batch }
        let position = position(of: cursor, last: state.last)
        let oldest = state.last - state.events.count
        batch.truncated = position.map { $0 < oldest } ?? true
        let start = position ?? 0
        batch.events = state.events.filter {
            $0.sequence > start && Self.matches($0, tool: tool, types: types)
        }
        return batch
    }

    /// Nil if the cursor is not one of this launch.
    private func position(of cursor: String, last: Int) -> Int? {
        guard let dash = cursor.lastIndex(of: "-"), cursor[..<dash] == launchID,
              let sequence = Int(cursor[cursor.index(after: dash)...]), (0...last).contains(sequence)
        else { return nil }
        return sequence
    }

    private static func matches(_ event: AgentEvent, tool: AgentTool, types: Set<String>?) -> Bool {
        (event.audience == nil || event.audience == tool) && types?.contains(event.type) != false
    }

    // MARK: Waiting

    /// Returns as soon as there is something after the cursor. Throws
    /// `CancellationError` if the caller goes away and `WaitError.revoked` if
    /// the tool may no longer listen: `isCurrent` covers one whose call was let in
    /// before `revokeWaits` and got here after it.
    func wait(after cursor: String?, types: Set<String>? = nil, tool: AgentTool,
              timeout: Duration,
              isCurrent: @escaping @Sendable () -> Bool = { true }) async throws -> Batch {
        let id = UUID()
        // Without a cursor: from here on.
        let start = try state.withLock { state -> String in
            guard state.waits.values.filter({ $0 == tool }).count < Self.maxWaits else {
                throw WaitError.tooMany
            }
            state.waits[id] = tool
            return cursor ?? self.cursor(at: state.last)
        }
        defer {
            state.withLock {
                $0.waits[id] = nil
                $0.lastWaitEnd[tool] = Date()
            }
        }
        let deadline = ContinuousClock.now + timeout
        let timer = Task { [weak self] in
            try await Task.sleep(until: deadline, clock: .continuous)
            self?.wake(id)
        }
        defer { timer.cancel() }
        while true {
            let wake = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    // Looking and parking in one step, so that no event can
                    // fall in between.
                    let answer: Wake? = state.withLock { state in
                        guard state.waits[id] != nil, isCurrent() else { return .revoked }
                        let batch = read(&state, after: start, types: types, tool: tool)
                        if !batch.events.isEmpty || batch.truncated
                            || ContinuousClock.now >= deadline {
                            return .look
                        }
                        state.waiters[id] = Waiter(tool: tool, types: types,
                                                   continuation: continuation)
                        return nil
                    }
                    if let answer { continuation.resume(returning: answer) }
                    // Cancelled before there was a waiter to wake.
                    if Task.isCancelled { self.wake(id) }
                }
            } onCancel: {
                self.wake(id)
            }
            try Task.checkCancellation()
            guard wake == .look, isCurrent() else { throw WaitError.revoked }
            var batch = read(after: start, types: types, tool: tool)
            if !batch.events.isEmpty || batch.truncated { return batch }
            if ContinuousClock.now >= deadline {
                batch.timedOut = true
                return batch
            }
        }
    }

    private func wake(_ id: UUID, _ wake: Wake = .look) {
        state.withLock { $0.waiters.removeValue(forKey: id)?.continuation }?
            .resume(returning: wake)
    }

    /// Ends the open waits of a tool, or of all of them.
    func revokeWaits(of tool: AgentTool? = nil) {
        let woken = state.withLock { state in
            let ids = state.waits.filter { tool == nil || $0.value == tool }.keys
            return Array(ids).compactMap { id in
                state.waits[id] = nil
                return state.waiters.removeValue(forKey: id)?.continuation
            }
        }
        woken.forEach { $0.resume(returning: .revoked) }
    }

    var openWaits: Int { state.withLock { $0.waits.count } }

    /// Whether an event would reach an agent soon.
    func isListening(_ tool: AgentTool, now: Date = Date()) -> Bool {
        state.withLock { state in
            state.waits.values.contains(tool)
                || state.lastWaitEnd[tool].map {
                    now.timeIntervalSince($0) < Self.listeningGrace
                } ?? false
        }
    }
}
