import XCTest

/// What happens while a window that came back is being looked up.
@MainActor
final class WindowReturnTests: XCTestCase {
    private let back = WindowReturn(retryDelay: .milliseconds(5))
    private var isPaused = false
    private var log: [String] = []
    private var lookups: [CheckedContinuation<Int?, Never>] = []

    private func start(wasGone: Bool = true) {
        back.start(wasGone: wasGone, find: {
            await withCheckedContinuation { self.lookups.append($0) }
        }, apply: { self.log.append("window \($0)") }, resume: {
            if !self.isPaused { self.log.append("resume") }
        })
    }

    /// Answers the lookup under way, and lets everything that follows happen.
    private func found(_ window: Int?) async throws {
        while lookups.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        lookups.removeFirst().resume(returning: window)
        try await Task.sleep(for: .milliseconds(2))
    }

    func testResumesOnceTheCaptureShowsTheWindow() async throws {
        start()
        XCTAssertTrue(back.isPending)
        try await found(1)
        XCTAssertEqual(log, ["window 1", "resume"])
        XCTAssertFalse(back.isPending)
    }

    func testAPauseDuringTheLookupStays() async throws {
        start()
        while lookups.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        isPaused = true
        try await found(1)
        XCTAssertEqual(log, ["window 1"])
        XCTAssertFalse(back.isPending, "from now on the user's own resume counts")
    }

    func testAFailedLookupIsRepeated() async throws {
        start()
        for _ in 0..<3 { try await found(nil) }
        XCTAssertEqual(log, [])
        XCTAssertTrue(back.isPending)
        try await found(1)
        XCTAssertEqual(log, ["window 1", "resume"])
    }

    func testGoneAgainDuringTheLookup() async throws {
        start()
        while lookups.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        back.cancel()
        try await found(1)
        XCTAssertEqual(log, [])
        XCTAssertFalse(back.isPending)
        start()
        try await found(2)
        XCTAssertEqual(log, ["window 2", "resume"])
    }

    /// Another display while the first lookup is under way.
    func testALaterLookupTakesOverTheResuming() async throws {
        start()
        while lookups.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        start(wasGone: false)
        try await found(1)
        XCTAssertEqual(log, [])
        try await found(2)
        XCTAssertEqual(log, ["window 2", "resume"])
        start(wasGone: false)
        try await found(3)
        XCTAssertEqual(log, ["window 2", "resume", "window 3"], "it was running all the time")
    }
}
