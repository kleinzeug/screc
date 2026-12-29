import Foundation

/// The AI tools that can be paired with screc.
enum AgentTool: String, Codable, CaseIterable, Sendable {
    case claudeCode = "claude-code"
    case codex

    var label: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        }
    }
}

/// Who asked for something. Only `user` may be answered with a question, an
/// alert or a change of focus.
enum CommandOrigin: Hashable, Sendable {
    case user
    case agent(AgentTool)
    /// screc itself: the recorded window went away, the disk is full.
    case system

    var name: String {
        switch self {
        case .user: "user"
        case .agent(let tool): tool.rawValue
        case .system: "system"
        }
    }

    var isAgent: Bool {
        if case .agent = self { true } else { false }
    }
}

enum CommandError: Error, Equatable {
    /// Something else is running. Nothing is queued or interrupted.
    case busy
    case notRecording
    /// No recording of this launch has that ID.
    case unknownRecording
    case targetNotFound
    case permissionMissing
    case failed(String)
}

struct CommandResult: Equatable {
    enum Outcome: Equatable {
        /// Capture is being set up; `AppState.startup` has the result.
        case starting
        case countdown
        /// A picker is open.
        case awaitingUser
        case done
        /// Nothing had to change.
        case already
        /// The file arrives as an event.
        case saving
    }

    var outcome: Outcome
    var recordingID: String?
}

/// Which command does what in which state. Pure, so that every combination
/// can be tested; `AppState.perform` acts on the answer.
enum CommandRules {
    enum Command: CaseIterable {
        case start, pause, resume, stop, save
    }

    enum Stage: CaseIterable {
        case idle
        /// A picker is open.
        case selecting
        case countdown
        /// Capture is being set up. The user's controls still show "idle".
        case starting
        case recording
        /// Paused by a command. A pinned window that went away is not: the
        /// recording can additionally be paused and resumed by hand.
        case paused
        case finishing
    }

    struct State: Equatable {
        var stage: Stage
        /// The run in progress, from its start command to its last file.
        var recordingID: String?
        /// Runs of this launch that are over, including those that never
        /// got going.
        var endedIDs: Set<String> = []
    }

    enum Decision: Equatable {
        case proceed
        /// Stop a run that has not started recording yet.
        case cancelStart
        case already
        case refuse(CommandError)
    }

    /// `recordingID` is the run the command means; nil is whatever is running
    /// now, which is what the user's controls mean. Agents always name one, so
    /// a late command can never hit a newer recording.
    static func decide(_ command: Command, recordingID: String?, origin: CommandOrigin,
                       state: State) -> Decision {
        if command == .start {
            return state.stage == .idle ? .proceed : .refuse(.busy)
        }
        if let recordingID, recordingID != state.recordingID {
            guard state.endedIDs.contains(recordingID) else { return .refuse(.unknownRecording) }
            return command == .stop ? .already : .refuse(.notRecording)
        }
        switch (command, state.stage) {
        case (.start, _):
            return .refuse(.busy)
        case (_, .idle):
            return .refuse(.notRecording)
        case (.pause, .recording), (.resume, .paused),
             (.stop, .recording), (.stop, .paused),
             (.save, .recording), (.save, .paused):
            return .proceed
        case (.pause, .paused), (.resume, .recording):
            return .already
        case (.stop, .selecting), (.stop, .countdown):
            return .cancelStart
        case (.stop, .starting):
            // The user has nothing on screen to stop yet.
            return origin.isAgent ? .cancelStart : .refuse(.notRecording)
        case (.stop, .finishing):
            // Without a recording it is a GIF conversion.
            return state.recordingID == nil ? .refuse(.notRecording) : .already
        case (.pause, _), (.resume, _), (.save, _):
            return .refuse(.notRecording)
        }
    }
}

/// Makes commands safe to repeat: the same request ID within ten minutes gets
/// the first answer again. Clients do re-send calls that are still running, so
/// the value is typically a task.
struct RepeatGuard<Value> {
    struct Key: Hashable {
        var origin: CommandOrigin
        var command: String
        var requestID: String
    }

    static var lifetime: TimeInterval { 600 }
    private var entries: [Key: (date: Date, value: Value)] = [:]

    mutating func value(for key: Key, now: Date = Date(), make: () -> Value) -> Value {
        entries = entries.filter { now.timeIntervalSince($0.value.date) < Self.lifetime }
        if let entry = entries[key] { return entry.value }
        let value = make()
        entries[key] = (now, value)
        return value
    }

    /// A refused command had no effect, so repeating it should try again.
    mutating func forget(_ key: Key) { entries[key] = nil }
}
