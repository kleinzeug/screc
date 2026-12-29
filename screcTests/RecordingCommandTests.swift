import XCTest

final class RecordingCommandTests: XCTestCase {
    private typealias Rules = CommandRules
    private let origins: [CommandOrigin] = [.user, .agent(.claudeCode), .agent(.codex)]

    private func state(_ stage: Rules.Stage) -> Rules.State {
        .init(stage: stage, recordingID: stage == .idle ? nil : "now", endedIDs: ["old"])
    }

    /// Every command in every state, naming the current recording.
    func testEveryCommandInEveryState() {
        let busy = Rules.Decision.refuse(.busy), not = Rules.Decision.refuse(.notRecording)
        let expected: [Rules.Stage: [Rules.Command: Rules.Decision]] = [
            .idle: [.start: .proceed, .pause: not, .resume: not, .stop: not, .save: not],
            .selecting: [.start: busy, .pause: not, .resume: not, .stop: .cancelStart, .save: not],
            .countdown: [.start: busy, .pause: not, .resume: not, .stop: .cancelStart, .save: not],
            .starting: [.start: busy, .pause: not, .resume: not, .stop: .cancelStart, .save: not],
            .recording: [.start: busy, .pause: .proceed, .resume: .already, .stop: .proceed,
                         .save: .proceed],
            .paused: [.start: busy, .pause: .already, .resume: .proceed, .stop: .proceed,
                      .save: .proceed],
            .finishing: [.start: busy, .pause: not, .resume: not, .stop: .already, .save: not],
        ]
        for stage in Rules.Stage.allCases {
            for command in Rules.Command.allCases {
                for origin in origins {
                    let state = state(stage)
                    var wanted = expected[stage]?[command]
                    if stage == .starting, command == .stop, origin == .user { wanted = not }
                    // The user's controls name no recording; agents do.
                    let id = origin == .user ? nil : state.recordingID
                    XCTAssertEqual(Rules.decide(command, recordingID: id, origin: origin,
                                                state: state),
                                   wanted, "\(command) while \(stage) by \(origin.name)")
                }
            }
        }
    }

    func testCommandsForAnEarlierRecordingNeverReachTheCurrentOne() {
        for stage in Rules.Stage.allCases {
            let state = state(stage)
            for command in [Rules.Command.pause, .resume, .save] {
                XCTAssertEqual(Rules.decide(command, recordingID: "old", origin: .agent(.codex),
                                            state: state), .refuse(.notRecording))
            }
            XCTAssertEqual(Rules.decide(.stop, recordingID: "old", origin: .agent(.codex),
                                        state: state), .already)
        }
    }

    func testInventedIDsAreUnknown() {
        for stage in Rules.Stage.allCases {
            for command in Rules.Command.allCases where command != .start {
                XCTAssertEqual(Rules.decide(command, recordingID: "?", origin: .agent(.codex),
                                            state: state(stage)), .refuse(.unknownRecording))
            }
        }
    }

    func testAConversionIsNotARecording() {
        let state = Rules.State(stage: .finishing, recordingID: nil)
        XCTAssertEqual(Rules.decide(.stop, recordingID: nil, origin: .user, state: state),
                       .refuse(.notRecording))
        XCTAssertEqual(Rules.decide(.start, recordingID: nil, origin: .user, state: state),
                       .refuse(.busy))
    }

    func testRepeatedRequestsRunOnce() {
        var log = RepeatGuard<Int>()
        var runs = 0
        func ask(_ id: String, _ origin: CommandOrigin = .agent(.codex),
                 _ command: String = "start", after seconds: TimeInterval = 0) -> Int {
            log.value(for: .init(origin: origin, command: command, requestID: id),
                      now: Date(timeIntervalSince1970: seconds)) { runs += 1; return runs }
        }
        XCTAssertEqual(ask("a"), 1)
        XCTAssertEqual(ask("a", after: 599), 1)
        XCTAssertEqual(ask("b"), 2)
        XCTAssertEqual(ask("a", .agent(.claudeCode)), 3, "another tool's ID is another request")
        XCTAssertEqual(ask("a", .agent(.codex), "save_clip"), 4)
        XCTAssertEqual(ask("a", after: 601), 5, "forgotten after ten minutes")
        log.forget(.init(origin: .agent(.codex), command: "start", requestID: "a"))
        XCTAssertEqual(ask("a", after: 602), 6, "a refused command may be tried again")
    }
}
