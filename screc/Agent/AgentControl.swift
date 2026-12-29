import CoreGraphics
import Foundation

/// The commands of paired tools, on their way to `AppState.perform`.
@MainActor
final class AgentControl {
    typealias Answer = Result<AgentJSON, AgentCallError>

    private let state: AppState
    /// Holds the running call, not just its answer: clients do send a call
    /// again while the first is still being worked on.
    private var repeats = RepeatGuard<Task<Answer, Never>>()

    init(state: AppState) { self.state = state }

    // MARK: - Start

    /// The task is not the caller's: a client that hangs up has still started
    /// a recording, and gets the same answer when it asks again.
    func start(_ request: AgentStartRequest, from tool: AgentTool) -> Task<Answer, Never> {
        once(request.requestID, "start_recording", from: tool) { [self] in
            let target: AppState.StartRequest
            switch resolve(request.mode) {
            case .success(let resolved): target = resolved
            case .failure(let error): return Task { .failure(error) }
            }
            let result = state.perform(.start(target), origin: .agent(tool))
            // Taken now: the property is cleared when the start is through.
            let startup = state.startup
            return Task {
                switch result {
                case .failure(let error):
                    return .failure(callError(error))
                case .success(let started):
                    var outcome = started.outcome.agentName
                    if started.outcome == .starting {
                        if let failure = await startup?.value {
                            return .failure(startError(failure))
                        }
                        outcome = "recording"
                    }
                    return .success(.fields(["outcome": .string(outcome),
                                             "recording_id": started.recordingID.map { .string($0) }]))
                }
            }
        }
    }

    /// Checks a target that was named, so that a wrong ID is an error at once
    /// instead of after a countdown.
    private func resolve(_ mode: AgentStartRequest.Mode)
        -> Result<AppState.StartRequest, AgentCallError> {
        switch mode {
        case .last: return .success(.last)
        case .focusedWindow: return .success(.capture(.focusedWindow))
        case .display(let id):
            return display(id).map { .capture(.display($0.id)) }
        case .region(_, nil): return .success(.pickRegion)
        case .region(let id, let rect?):
            return display(id).flatMap { display in
                guard CGRect(origin: .zero, size: display.size).contains(rect) else {
                    return .failure(.init(
                        code: .invalidArguments,
                        message: "`region` must lie within the display, which is "
                            + "\(Int(display.size.width)) by \(Int(display.size.height)) points."))
                }
                return .success(.capture(.region(display.id, rect)))
            }
        case .window(nil): return .success(.pickWindow)
        case .window(let id?):
            guard let window = AgentTargets.windows().first(where: { $0.id == id }) else {
                return .failure(callError(.targetNotFound))
            }
            return .success(.capture(.pinnedWindow(PinnedSelection(
                windowID: window.id, ownerName: window.app, title: window.title,
                frame: window.frame, normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1)))))
        }
    }

    private func display(_ id: CGDirectDisplayID?)
        -> Result<(id: CGDirectDisplayID, size: CGSize), AgentCallError> {
        let id = id ?? CGMainDisplayID()
        guard let size = AgentTargets.size(ofDisplay: id) else {
            return .failure(callError(.targetNotFound))
        }
        return .success((id, size))
    }

    // MARK: - Control

    func control(_ action: String, recordingID: String, requestID: String?,
                 from tool: AgentTool) -> Task<Answer, Never> {
        // The same ID with another action or recording is another request.
        once(requestID, "control_recording \(action) \(recordingID)", from: tool) { [self] in
            let command: AppState.Command = switch action {
            case "pause": .pause(recordingID)
            case "resume": .resume(recordingID)
            case "save_clip": .save(recordingID)
            default: .stop(recordingID)
            }
            let answer: Answer = state.perform(command, origin: .agent(tool))
                .map { ["outcome": .string($0.outcome.agentName)] }
                .mapError(callError)
            return Task { answer }
        }
    }

    private func once(_ requestID: String?, _ command: String, from tool: AgentTool,
                      _ make: () -> Task<Answer, Never>) -> Task<Answer, Never> {
        guard let requestID else { return make() }
        let key = RepeatGuard<Task<Answer, Never>>.Key(
            origin: .agent(tool), command: command, requestID: requestID)
        var isNew = false
        let task = repeats.value(for: key) {
            isNew = true
            return make()
        }
        if isNew {
            Task {
                if case .failure = await task.value { repeats.forget(key) }
            }
        }
        return task
    }

    // MARK: - Settings

    func change(_ arguments: AgentArguments) throws -> AgentJSON {
        let config = try AgentSettingsChange.apply(
            arguments, to: PresetLibrary.currentConfig, presets: AgentStatus.presets)
        SettingsHistory.recall(config)
        return ["settings": AgentStatus.settings(config), "applies_to": "next_recording"]
    }

    // MARK: - Errors

    private func callError(_ error: CommandError) -> AgentCallError {
        let status = AgentStatus.json(state)
        return switch error {
        case .busy:
            .init(code: .busy, message: "screc is busy; nothing was started or queued.",
                  status: status)
        case .notRecording:
            .init(code: .notRecording, message: "That recording is not running.", status: status)
        case .unknownRecording:
            .init(code: .unknownRecording,
                  message: "There has been no recording with this ID since screc was started.",
                  status: status)
        case .targetNotFound:
            .init(code: .targetNotFound, message: "There is no such display or window now. "
                + "list_targets has the current ones.")
        case .permissionMissing:
            .init(code: .permissionMissing, message: "macOS does not let screc record the "
                + "screen. Only the user can allow it, in System Settings, Privacy & Security.")
        case .failed(let message):
            .init(code: .internal, message: message)
        }
    }

    private func startError(_ failure: RecordingEvent.StartFailure) -> AgentCallError {
        switch failure {
        case .targetNotFound: callError(.targetNotFound)
        case .permissionMissing: callError(.permissionMissing)
        case .cancelledByUser, .cancelledByAgent:
            .init(code: .notRecording, message: "The recording was stopped before it began.")
        case .error: .init(code: .internal, message: "The recording could not be started. "
            + "The recording.start_failed event has the reason.")
        }
    }
}

extension CommandResult.Outcome {
    fileprivate var agentName: String {
        switch self {
        case .starting: "recording"
        case .countdown: "countdown"
        case .awaitingUser: "awaiting_user"
        case .done: "done"
        case .already: "already"
        case .saving: "saving"
        }
    }
}
