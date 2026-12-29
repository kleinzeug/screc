import Foundation
import ScreenCaptureKit

/// What became of a recording's footage, and what to tell the user about it.
/// Kept apart from the UI because the wording matters: it must never say that
/// something was saved that was not.
struct RecordingOutcome {
    /// Something was written when the recording ended.
    var savedAtEnd = false
    /// Something was saved while it ran.
    var savedBefore = false
    /// Footage that did not become a file is still on the disk; the next
    /// launch recovers it.
    var keepsFootage = false
    /// Why something was not saved.
    var error: Error?
    /// Sound of these is missing, although the picture is fine.
    var incompleteSound: Set<FootageTrack> = []

    struct Message: Equatable {
        var title: String
        var text: String
    }

    /// Nil if there is nothing to say. `cause` is why the recording ended,
    /// unless the user ended it.
    func message(cause: Error?) -> Message? {
        guard let cause else {
            guard keepsFootage || error != nil else {
                guard let sound = missingSound else { return nil }
                return Message(title: "Part of the sound is missing", text: sound)
            }
            return Message(title: keepsFootage
                ? "The recording couldn't be saved" : "screc couldn't record", text: status)
        }
        if case ScrecError.diskFull = cause {
            return Message(title: "Recording stopped: the disk is almost full", text: status)
        }
        return Message(title: cause is SCStreamError
                ? "Recording was ended by the system" : "Recording stopped because of an error",
            text: cause.localizedDescription + "\n\n" + status)
    }

    /// Says that the recording was saved, so only if all of it was.
    var missingSound: String? {
        guard savedAtEnd || savedBefore, !keepsFootage, error == nil else { return nil }
        let names = [(FootageTrack.microphone, "the microphone"),
                     (.systemAudio, "the system audio")]
            .filter { incompleteSound.contains($0.0) }.map(\.1)
        guard !names.isEmpty else { return nil }
        return "The recording was saved, but \(names.joined(separator: " and ")) "
            + "could not be recorded all the way through."
    }

    private var status: String {
        if keepsFootage {
            return [error?.localizedDescription,
                    "Not everything could be saved, but the footage is kept. screc tries "
                        + "again the next time it starts — if the disk is full, free some "
                        + "space first."].compactMap { $0 }.joined(separator: "\n\n")
        }
        if savedAtEnd { return "The footage captured until then has been saved." }
        if savedBefore { return "Everything recorded had already been saved." }
        return error?.localizedDescription ?? "Nothing had been recorded yet."
    }
}
