import Foundation

/// Points the capture at a window again after it came back or moved to another display.
/// Looking the window up takes a moment, and anything can happen meanwhile: the user
/// pauses, the window goes away again, the recording ends. So nothing is decided before
/// the answer is there. A lookup can also fail, just after the display was woken for
/// example, and is repeated then: the recording would stay paused without a reason.
@MainActor
final class WindowReturn {
    private var task: Task<Void, Never>?
    /// The window is back, but the capture must not run yet: it does not show it.
    private(set) var isPending = false
    private let retryDelay: Duration

    init(retryDelay: Duration = .milliseconds(500)) {
        self.retryDelay = retryDelay
    }

    /// Replaces a lookup still running. `resume` is called after `apply` if the capture
    /// has been waiting for this, and has to check whether somebody paused it.
    func start<Target>(wasGone: Bool, find: @escaping () async -> Target?,
                       apply: @escaping (Target) -> Void, resume: @escaping () -> Void) {
        task?.cancel()
        if wasGone { isPending = true }
        task = Task { [retryDelay] in
            while !Task.isCancelled {
                let target = await find()
                guard !Task.isCancelled else { return }
                if let target {
                    apply(target)
                    if isPending {
                        isPending = false
                        resume()
                    }
                    return
                }
                try? await Task.sleep(for: retryDelay)
            }
        }
    }

    /// The window is gone again, or the recording is over.
    func cancel() {
        task?.cancel()
        task = nil
        isPending = false
    }
}
