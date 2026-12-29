import Foundation

/// What the engine reports about a recording in progress.
struct RecordingStats: Equatable {
    var duration: TimeInterval = 0
    var bytesWritten: Int64 = 0
    var framesPerSecond: Double = 0
    var framesDropped: Int = 0
    /// Pinned mode: target window currently closed/minimized — waiting.
    var isPaused = false
    /// Ring mode: how much of `ringLength` is filled. Zero length otherwise.
    var buffered: TimeInterval = 0
    var ringLength: TimeInterval = 0
}
