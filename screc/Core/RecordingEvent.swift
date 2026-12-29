import Foundation

/// Something that happened to a recording. Unlike `AppState.onChange`, which
/// says "look again", each of these is one occurrence and is reported once.
/// A run ends with exactly one `startFailed` or `finished`.
struct RecordingEvent: Sendable {
    enum StartFailure: String, Error, Sendable {
        case cancelledByUser = "cancelled_by_user"
        case cancelledByAgent = "cancelled_by_agent"
        case permissionMissing = "permission_missing"
        case targetNotFound = "target_not_found"
        case error
    }

    enum PauseReason: String, Sendable {
        case user, agent
        case windowGone = "window_gone"
    }

    /// A finished file.
    struct File: Sendable, Equatable {
        var fileID: String
        var recordingID: String?
        var url: URL
    }

    enum Ending: Sendable {
        case saved(File)
        /// Under three seconds, see `Prefs.discardShortRecordings`.
        case discarded
        /// Everything had already been saved as clips.
        case nothingNew
        case failed(String)
    }

    enum Kind: Sendable {
        case started(mode: String)
        case startFailed(StartFailure, message: String?)
        case paused(PauseReason)
        case resumed(PauseReason)
        case clipSaved(File)
        /// Nil: nothing had been recorded since the last save.
        case clipFailed(String?)
        /// Sent once the files are complete. `note` is what the user would
        /// have been told or asked.
        case finished(Ending, note: String?)
    }

    var recordingID: String
    var by: CommandOrigin
    var kind: Kind
}
