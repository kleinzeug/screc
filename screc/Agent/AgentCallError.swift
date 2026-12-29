import Foundation

/// A call that did not work, as the agent gets it.
struct AgentCallError: Error, Equatable {
    enum Code: String {
        case busy
        case paused
        case notRecording = "not_recording"
        case unknownRecording = "unknown_recording"
        case targetNotFound = "target_not_found"
        case permissionMissing = "permission_missing"
        case invalidArguments = "invalid_arguments"
        case tooManyWaits = "too_many_waits"
        case tooManyStreams = "too_many_streams"
        case tooManyCards = "too_many_cards"
        /// A card would be recorded.
        case unavailable
        case disconnected
        case `internal`
    }

    var code: Code
    var message: String
    /// What screc is doing, where that explains the error.
    var status: AgentJSON?

    var json: AgentJSON {
        ["error": .fields(["code": .string(code.rawValue), "message": .string(message),
                           "status": status])]
    }
}
