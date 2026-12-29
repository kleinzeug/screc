import XCTest

final class AgentCardsTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 0)
    private var cards = AgentCards()

    override func setUp() { cards = AgentCards() }

    @discardableResult
    private func show(_ json: String, from tool: AgentTool = .claudeCode, at time: Double = 0) throws -> String {
        let arguments = try AgentArguments(XCTUnwrap(AgentJSON(parsing: json).object),
                                           schema: AgentToolInfo.named(.showCard).inputSchema)
        return try cards.apply(.init(arguments), from: tool, now: start.addingTimeInterval(time))
    }

    private func refused(_ json: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try show(json), file: file, line: line) {
            XCTAssertTrue($0 is AgentArgumentError, "\($0)", file: file, line: line)
        }
    }

    private func tick(_ time: Double, held: Set<String> = [], listening: Bool = false,
                      lastCall: Double? = nil, visible: Set<String>? = nil) {
        _ = cards.tick(now: start.addingTimeInterval(time),
                       visible: visible ?? Set(cards.visible().map(\.id)), held: held,
                       isListening: { _ in listening },
                       lastCall: { _ in lastCall.map { self.start.addingTimeInterval($0) } })
    }

    func testQuestionsComeFirstThenTheNewest() throws {
        let question = try show(#"{"state":"question","title":"Q","buttons":["Yes"]}"#)
        let first = try show(#"{"state":"working","title":"1"}"#)
        let second = try show(#"{"state":"working","title":"2"}"#, from: .codex)
        let third = try show(#"{"state":"done","title":"3"}"#)
        XCTAssertEqual(cards.sorted.map(\.id), [question, third, second, first])
        XCTAssertEqual(cards.visible().map(\.id), [question, third, second])
        XCTAssertEqual(cards.visible(isExpanded: true).count, 4)
        try show(#"{"state":"working","card_id":"\#(first)","progress":0.5}"#)
        XCTAssertEqual(cards.sorted.last?.id, first, "an update does not move a card")
    }

    func testUpdatesKeepWhatIsNotGiven() throws {
        let id = try show(#"{"state":"working","title":"T","text":"X","progress":0.25}"#)
        try show(#"{"state":"working","card_id":"\#(id)","text":"Y"}"#)
        XCTAssertEqual(cards.open[0].title, "T")
        XCTAssertEqual(cards.open[0].text, "Y")
        XCTAssertEqual(cards.open[0].progress, 0.25)
        try show(#"{"state":"question","card_id":"\#(id)","buttons":["A","B"],"text_field":{"placeholder":"P"}}"#)
        XCTAssertNil(cards.open[0].progress)
        try show(#"{"state":"question","card_id":"\#(id)","title":"New"}"#)
        XCTAssertEqual(cards.open[0].buttons, ["A", "B"])
        XCTAssertEqual(cards.open[0].placeholder, "P")
        try show(#"{"state":"done","card_id":"\#(id)"}"#)
        XCTAssertEqual(cards.open[0].buttons, [])
        XCTAssertFalse(cards.open[0].hasTextField)
        try show(#"{"state":"closed","card_id":"\#(id)"}"#)
        XCTAssertEqual(cards.open, [])
        XCTAssertNoThrow(try show(#"{"state":"closed","card_id":"\#(id)"}"#), "already closed")
    }

    func testRefusals() throws {
        refused(#"{"state":"working"}"#)
        refused(#"{"state":"working","title":"  \n "}"#)
        refused(#"{"state":"question","title":"T"}"#)
        refused(#"{"state":"question","title":"T","buttons":[]}"#)
        refused(#"{"state":"question","title":"T","buttons":["A","A"]}"#)
        refused(#"{"state":"question","title":"T","buttons":[" "]}"#)
        refused(#"{"state":"question","title":"T","buttons":["1","2","3","4"]}"#)
        refused(#"{"state":"done","title":"T","buttons":["A"]}"#)
        refused(#"{"state":"done","title":"T","progress":1}"#)
        refused(#"{"state":"working","title":"T","progress":1.5}"#)
        refused(#"{"state":"closed"}"#)
        refused(#"{"state":"done","title":"T","card_id":"invented"}"#)
        let foreign = try show(#"{"state":"working","title":"T"}"#, from: .codex)
        refused(#"{"state":"closed","card_id":"\#(foreign)"}"#)
        XCTAssertEqual(cards.open.count, 1, "nothing refused left a trace")
    }

    func testFiveCardsPerTool() throws {
        var ids: [String] = []
        for _ in 0..<5 { ids.append(try show(#"{"state":"working","title":"T"}"#)) }
        XCTAssertThrowsError(try show(#"{"state":"working","title":"T"}"#)) {
            XCTAssertEqual(($0 as? AgentCallError)?.code, .tooManyCards)
        }
        XCTAssertNoThrow(try show(#"{"state":"done","card_id":"\#(ids[0])"}"#))
        XCTAssertNoThrow(try show(#"{"state":"working","title":"T"}"#, from: .codex))
        try show(#"{"state":"closed","card_id":"\#(ids[1])"}"#)
        XCTAssertNoThrow(try show(#"{"state":"working","title":"T"}"#))
    }

    func testFinishedCardsLeaveAfterTwelveSecondsInView() throws {
        let id = try show(#"{"state":"done","title":"T"}"#)
        tick(100, visible: [])
        tick(200)
        tick(211)
        XCTAssertEqual(cards.open.count, 1, "the time starts when it is seen")
        tick(211.5, held: [id])
        tick(215)
        XCTAssertEqual(cards.open.count, 1, "pointing at it holds it")
        tick(215.6)
        XCTAssertEqual(cards.open.count, 0)
        try show(#"{"state":"error","card_id":"\#(id)"}"#, at: 300)
        XCTAssertEqual(cards.open.first?.title, "T", "its ID still works")
    }

    func testWorkingCardsOfAQuietToolLeave() throws {
        try show(#"{"state":"working","title":"T"}"#)
        tick(599)
        XCTAssertFalse(cards.open[0].isStale)
        tick(601)
        XCTAssertTrue(cards.open[0].isStale)
        tick(659, lastCall: 602)
        XCTAssertFalse(cards.open[0].isStale, "it has called")
        tick(5000, listening: true)
        XCTAssertFalse(cards.open[0].isStale, "waiting is not being quiet")
        tick(1261, lastCall: 602)
        XCTAssertTrue(cards.open[0].isStale)
        tick(1262, lastCall: 602)
        XCTAssertEqual(cards.open.count, 0)
    }

    func testQuestionsStay() throws {
        try show(#"{"state":"question","title":"T","text_field":{}}"#)
        tick(100_000)
        XCTAssertEqual(cards.open.count, 1)
    }

    func testAnsweredAndDismissedCards() throws {
        let answered = try show(#"{"state":"question","title":"T","buttons":["A"]}"#)
        XCTAssertEqual(cards.take(answered, dismissed: false)?.id, answered)
        XCTAssertNil(cards.take(answered, dismissed: false), "only once")
        try show(#"{"state":"working","card_id":"\#(answered)"}"#)
        XCTAssertEqual(cards.open.map(\.id), [answered])

        XCTAssertNotNil(cards.take(answered, dismissed: true))
        try show(#"{"state":"working","card_id":"\#(answered)","progress":0.5}"#)
        XCTAssertEqual(cards.open, [], "progress does not bring back what the user closed")
        try show(#"{"state":"done","card_id":"\#(answered)"}"#)
        XCTAssertEqual(cards.open.map(\.id), [answered], "the result does")
    }

    func testDisconnectingRemovesEverythingOfThatTool() throws {
        let mine = try show(#"{"state":"working","title":"T"}"#)
        let theirs = try show(#"{"state":"working","title":"T"}"#, from: .codex)
        cards.removeAll(of: .claudeCode)
        XCTAssertEqual(cards.open.map(\.id), [theirs])
        refused(#"{"state":"done","card_id":"\#(mine)"}"#)
    }

    func testTextIsPlain() throws {
        XCTAssertEqual(AgentCards.clean("a\u{202E}b\u{200B}c\u{7}\n👩‍💻 "), "abc\n👩‍💻")
        try show(#"{"state":"done","title":" two\n lines "}"#)
        XCTAssertEqual(cards.open[0].title, "two lines")
    }
}
