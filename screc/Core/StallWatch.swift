import Foundation

/// Tells slow work from work that hangs: only the latter shows no change for a
/// while.
struct StallWatch {
    let limit: TimeInterval
    private var last: (activity: String, since: TimeInterval)?

    init(limit: TimeInterval) { self.limit = limit }

    /// `activity` is anything that changes while the work gets on.
    mutating func isStalled(_ activity: String, at now: TimeInterval) -> Bool {
        guard let last, last.activity == activity else {
            last = (activity, now)
            return false
        }
        return now - last.since >= limit
    }
}
