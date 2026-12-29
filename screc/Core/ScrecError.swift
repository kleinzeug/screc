import Foundation

enum ScrecError: LocalizedError {
    case noWindowToRecord
    case displayNotFound
    case nothingCaptured
    case writerFailed(String)
    case gifFailed(String)
    case diskFull

    var errorDescription: String? {
        switch self {
        case .noWindowToRecord:
            "No recordable window found. Focus the window you want to capture and try again."
        case .displayNotFound:
            "That display is no longer available."
        case .nothingCaptured:
            "Recording stopped before any frames were captured — nothing was saved."
        case .writerFailed(let reason):
            "The video encoder failed: \(reason)"
        case .gifFailed(let reason):
            "GIF conversion failed: \(reason)"
        case .diskFull:
            "The disk is almost full."
        }
    }
}

extension NSError {
    /// "No space left", at whatever level it was reported.
    var isDiskFull: Bool {
        if domain == NSPOSIXErrorDomain, code == Int(ENOSPC) { return true }
        if domain == NSCocoaErrorDomain, code == NSFileWriteOutOfSpaceError { return true }
        if domain == "AVFoundationErrorDomain", code == -11807 { return true }
        return (userInfo[NSUnderlyingErrorKey] as? NSError)?.isDiskFull ?? false
    }
}
