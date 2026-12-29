import Foundation

/// The engine reports these; the app's own definition sits in AppState.swift, which
/// the harness leaves out. Only has to compile.
struct RecordingStats: Equatable {
    var duration: TimeInterval = 0
    var bytesWritten: Int64 = 0
    var framesPerSecond: Double = 0
    var framesDropped: Int = 0
    var isPaused = false
    var buffered: TimeInterval = 0
    var ringLength: TimeInterval = 0
}
