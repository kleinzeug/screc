import XCTest

final class AgentEventLogTests: XCTestCase {
    private func log(capacity: Int = 500) -> AgentEventLog {
        AgentEventLog(launchID: "now", capacity: capacity)
    }

    private func sequences(_ batch: AgentEventLog.Batch) -> [Int] { batch.events.map(\.sequence) }

    func testReadsWhatFollowsTheCursorAndCanRepeatIt() {
        let log = log()
        let start = log.cursor
        for _ in 0..<3 { log.append(type: "a", by: .user) }
        let first = log.read(after: start, tool: .codex)
        XCTAssertEqual(sequences(first), [1, 2, 3])
        XCTAssertEqual(first.events.last?.id, "now-3")
        XCTAssertEqual(first.cursor, "now-3")
        XCTAssertEqual(sequences(log.read(after: start, tool: .codex)), [1, 2, 3], "replay")
        XCTAssertEqual(sequences(log.read(after: "now-2", tool: .codex)), [3])
        XCTAssertEqual(sequences(log.read(after: first.cursor, tool: .codex)), [])
        XCTAssertEqual(sequences(log.read(after: nil, tool: .codex)), [], "only new ones")
        XCTAssertFalse(first.truncated)
    }

    func testForeignCursorsGiveWhatThereIs() {
        let log = log()
        log.append(type: "a", by: .user)
        for cursor in ["then-1", "now-7", "now", "", "now-x", "now--1"] {
            let batch = log.read(after: cursor, tool: .codex)
            XCTAssertTrue(batch.truncated, cursor)
            XCTAssertEqual(sequences(batch), [1], cursor)
            XCTAssertEqual(batch.cursor, "now-1")
        }
    }

    func testAnOverrunLogSaysSo() {
        let log = log(capacity: 3)
        for _ in 0..<5 { log.append(type: "a", by: .user) }
        XCTAssertTrue(log.read(after: "now-1", tool: .codex).truncated)
        XCTAssertEqual(sequences(log.read(after: "now-1", tool: .codex)), [3, 4, 5])
        XCTAssertFalse(log.read(after: "now-2", tool: .codex).truncated)
        XCTAssertEqual(sequences(log.read(after: "now-2", tool: .codex)), [3, 4, 5])
    }

    func testTheCursorPassesFilteredEvents() {
        let log = log()
        log.append(type: "a", by: .user)
        log.append(type: "b", by: .user)
        log.append(type: "c", by: .user)
        let batch = log.read(after: "now-0", types: ["b"], tool: .codex)
        XCTAssertEqual(sequences(batch), [2])
        XCTAssertEqual(batch.cursor, "now-3")
    }

    func testRepliesReachOnlyTheirTool() async throws {
        let log = log()
        log.append(type: "panel.reply", by: .user, audience: .claudeCode)
        XCTAssertEqual(sequences(log.read(after: "now-0", tool: .claudeCode)), [1])
        XCTAssertEqual(sequences(log.read(after: "now-0", tool: .codex)), [])
        let other = try await log.wait(after: "now-0", tool: .codex, timeout: .milliseconds(50))
        XCTAssertTrue(other.timedOut)
        XCTAssertTrue(other.events.isEmpty)
    }

    func testTwoWaitersBothGetTheEvent() async throws {
        let log = log()
        async let a = log.wait(after: log.cursor, tool: .claudeCode, timeout: .seconds(10))
        async let b = log.wait(after: nil, tool: .codex, timeout: .seconds(10))
        while log.openWaits < 2 { try await Task.sleep(for: .milliseconds(5)) }
        log.append(type: "a", by: .user)
        let batches = try await [a, b]
        XCTAssertEqual(batches.map(sequences), [[1], [1]])
        XCTAssertEqual(log.openWaits, 0)
    }

    func testAnEventBetweenTwoWaitsIsNotLost() async throws {
        let log = log()
        log.append(type: "a", by: .user)
        let first = try await log.wait(after: "now-0", tool: .codex, timeout: .seconds(1))
        log.append(type: "b", by: .user)
        let second = try await log.wait(after: first.cursor, tool: .codex, timeout: .seconds(1))
        XCTAssertEqual(second.events.map(\.type), ["b"])
    }

    func testManyEventsUnderLoadArriveOnceAndInOrder() async throws {
        let log = log(capacity: 5000)
        let start = log.cursor
        let writer = Task.detached {
            for index in 0..<2000 {
                log.append(type: "a", by: .user)
                if index % 50 == 0 { await Task.yield() }
            }
        }
        var seen: [Int] = [], cursor = start
        while seen.count < 2000 {
            let batch = try await log.wait(after: cursor, tool: .codex, timeout: .seconds(10))
            XCTAssertFalse(batch.timedOut)
            seen += sequences(batch)
            cursor = batch.cursor
        }
        await writer.value
        XCTAssertEqual(seen, Array(1...2000))
    }

    func testUnwantedEventsDoNotEndAWait() async throws {
        let log = log()
        async let waiting = log.wait(after: "now-0", types: ["b"], tool: .codex,
                                     timeout: .seconds(10))
        while log.openWaits < 1 { try await Task.sleep(for: .milliseconds(5)) }
        log.append(type: "a", by: .user)
        log.append(type: "b", by: .user)
        let batch = try await waiting
        XCTAssertEqual(batch.events.map(\.type), ["b"])
        XCTAssertEqual(batch.cursor, "now-2")
    }

    func testTimeout() async throws {
        let log = log()
        log.append(type: "a", by: .user)
        for timeout in [Duration.zero, .milliseconds(30)] {
            let batch = try await log.wait(after: log.cursor, tool: .codex, timeout: timeout)
            XCTAssertTrue(batch.timedOut)
            XCTAssertEqual(batch.cursor, "now-1")
        }
    }

    func testCancellationFreesTheWaiter() async throws {
        let log = log()
        let task = Task { try await log.wait(after: nil, tool: .codex, timeout: .seconds(60)) }
        while log.openWaits < 1 { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(log.openWaits, 0)
    }

    func testDisconnectingEndsOnlyThatToolsWaits() async throws {
        let log = log()
        let codex = Task { try await log.wait(after: nil, tool: .codex, timeout: .seconds(60)) }
        let claude = Task { try await log.wait(after: nil, tool: .claudeCode, timeout: .seconds(60)) }
        while log.openWaits < 2 { try await Task.sleep(for: .milliseconds(5)) }
        log.revokeWaits(of: .codex)
        let ended = await codex.result
        XCTAssertThrowsError(try ended.get()) {
            XCTAssertEqual($0 as? AgentEventLog.WaitError, .revoked)
        }
        log.append(type: "a", by: .user)
        let batch = try await claude.value
        XCTAssertEqual(batch.events.count, 1)
    }

    func testTheNinthWaitIsRefused() async throws {
        let log = log()
        let waits = (0..<AgentEventLog.maxWaits).map { _ in
            Task { try await log.wait(after: nil, tool: .codex, timeout: .seconds(60)) }
        }
        while log.openWaits < waits.count { try await Task.sleep(for: .milliseconds(5)) }
        do {
            _ = try await log.wait(after: nil, tool: .codex, timeout: .seconds(1))
            XCTFail("should have been refused")
        } catch {
            XCTAssertEqual(error as? AgentEventLog.WaitError, .tooMany)
        }
        let other = try await log.wait(after: nil, tool: .claudeCode, timeout: .zero)
        XCTAssertTrue(other.timedOut, "the other tool has its own limit")
        log.revokeWaits()
        for wait in waits { _ = await wait.result }
        XCTAssertEqual(log.openWaits, 0)
    }

    func testListening() async throws {
        let log = log()
        XCTAssertFalse(log.isListening(.codex))
        _ = try await log.wait(after: nil, tool: .codex, timeout: .zero)
        XCTAssertTrue(log.isListening(.codex))
        XCTAssertFalse(log.isListening(.claudeCode))
        XCTAssertFalse(log.isListening(.codex, now: Date().addingTimeInterval(91)))
    }
}

final class AgentAccessTests: XCTestCase {
    func testTokensAreStoredOnlyAsHashes() throws {
        let pairings = AgentPairings()
        let token = pairings.pair(.codex)
        XCTAssertTrue(token.hasPrefix("screc_"))
        XCTAssertGreaterThanOrEqual(token.count, 6 + 43)
        let stored = String(decoding: try JSONEncoder().encode(pairings.all), as: UTF8.self)
        XCTAssertFalse(stored.contains(token.dropFirst(6)))
        XCTAssertEqual(pairings.pairing(of: .codex)?.tokenHash, AgentSecret.hash(token))
        XCTAssertEqual(AgentSecret.hash("abc"),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testAuthentication() {
        let pairings = AgentPairings()
        let codex = pairings.pair(.codex), claude = pairings.pair(.claudeCode)
        XCTAssertNotEqual(codex, claude)
        XCTAssertEqual(pairings.authenticate(codex)?.tool, .codex)
        XCTAssertEqual(pairings.authenticate(claude)?.tool, .claudeCode)
        for wrong in ["", "screc_", codex + "x", String(codex.dropLast()), AgentSecret.hash(codex)] {
            XCTAssertNil(pairings.authenticate(wrong))
        }
    }

    func testRevocationAndANewSetupEndTheOldToken() {
        let pairings = AgentPairings()
        let first = pairings.pair(.codex), claude = pairings.pair(.claudeCode)
        let second = pairings.pair(.codex)
        XCTAssertNil(pairings.authenticate(first))
        XCTAssertEqual(pairings.authenticate(second)?.tool, .codex)
        pairings.revoke(.codex)
        XCTAssertNil(pairings.authenticate(second))
        XCTAssertEqual(pairings.authenticate(claude)?.tool, .claudeCode, "the other is unaffected")
    }

    func testLastUseIsSavedOncePerMinute() {
        final class Counter: @unchecked Sendable { var saves = 0 }
        let counter = Counter()
        let pairings = AgentPairings { _ in counter.saves += 1 }
        let start = Date(timeIntervalSince1970: 1000)
        let token = pairings.pair(.codex, now: start)
        XCTAssertNil(pairings.pairing(of: .codex)?.lastUsed)
        for second in 0..<59 {
            _ = pairings.authenticate(token, now: start.addingTimeInterval(Double(second)))
        }
        XCTAssertEqual(counter.saves, 2, "the pairing itself, then the first use")
        XCTAssertEqual(pairings.pairing(of: .codex)?.lastUsed, start)
        _ = pairings.authenticate(token, now: start.addingTimeInterval(60))
        XCTAssertEqual(counter.saves, 3)
    }

    /// The save of a call that got in just before Disconnect must not come last.
    func testARevokedTokenIsNotSavedAgain() {
        final class Disk: @unchecked Sendable {
            let lock = NSLock(), isSaving = DispatchSemaphore(value: 0)
            var saves = 0, last: [AgentPairings.Pairing] = []
            func save(_ pairings: [AgentPairings.Pairing]) {
                let number = lock.withLock { saves += 1; return saves }
                // The second is the one of `authenticate`: a slow one.
                if number == 2 {
                    isSaving.signal()
                    Thread.sleep(forTimeInterval: 0.3)
                }
                lock.withLock { last = pairings }
            }
        }
        let disk = Disk()
        let pairings = AgentPairings { disk.save($0) }
        let token = pairings.pair(.codex)
        let used = expectation(description: "used")
        Thread.detachNewThread {
            _ = pairings.authenticate(token)
            used.fulfill()
        }
        disk.isSaving.wait()
        pairings.revoke(.codex)
        XCTAssertEqual(disk.lock.withLock { disk.last }, [], "when revoke returns")
        wait(for: [used], timeout: 5)
        XCTAssertEqual(disk.last, [], "and afterwards")
    }

    func testBearerHeader() {
        XCTAssertEqual(AgentPairings.bearerToken("Bearer abc"), "abc")
        XCTAssertEqual(AgentPairings.bearerToken("bearer  abc "), "abc")
        XCTAssertNil(AgentPairings.bearerToken("Basic abc"))
        XCTAssertNil(AgentPairings.bearerToken("Bearer"))
        XCTAssertNil(AgentPairings.bearerToken(nil))
    }

    /// Both tools connected, and a call of each just let in.
    private func connected() throws -> (AgentPairings, codex: AgentCaller, claude: AgentCaller) {
        let pairings = AgentPairings()
        return (pairings, try XCTUnwrap(pairings.authenticate(pairings.pair(.codex))),
                try XCTUnwrap(pairings.authenticate(pairings.pair(.claudeCode))))
    }

    func testACallIsOverWhenItsToolIsDisconnectedOrSetUpAgain() throws {
        let (pairings, codex, claude) = try connected()
        XCTAssertTrue(pairings.isCurrent(codex))
        XCTAssertEqual(AgentCaller(header: codex.header), codex)
        for bad in ["", "codex", "codex x", "nobody 1", "codex 1 2"] {
            XCTAssertNil(AgentCaller(header: bad), bad)
        }
        let again = pairings.pair(.codex)
        XCTAssertFalse(pairings.isCurrent(codex))
        let new = try XCTUnwrap(pairings.authenticate(again))
        XCTAssertTrue(pairings.isCurrent(new))
        pairings.revoke(.codex)
        XCTAssertFalse(pairings.isCurrent(new))
        XCTAssertFalse(pairings.isCurrent(codex))
        XCTAssertTrue(pairings.isCurrent(claude), "the other is unaffected")
        pairings.endAccesses()
        XCTAssertFalse(pairings.isCurrent(claude))
        XCTAssertNotNil(pairings.pairing(of: .claudeCode), "still connected")
    }

    /// `list_recordings` goes on reading files while the user disconnects.
    func testATicketForACallThatIsOverOpensNothing() throws {
        let (pairings, codex, claude) = try connected()
        let tickets = AgentTickets(isCurrent: pairings.isCurrent)
        let file = AgentTickets.Target.file(URL(fileURLWithPath: "/tmp/a.mp4"))
        pairings.revoke(.codex)
        let late = tickets.issue(file, to: codex)
        XCTAssertNil(tickets.ticket(late.id))
        XCTAssertTrue(tickets.isRevoked(late))
        _ = pairings.authenticate(pairings.pair(.codex))
        XCTAssertNil(tickets.ticket(late.id), "nor when the tool is connected again")
        XCTAssertNotNil(tickets.ticket(tickets.issue(file, to: claude).id))
    }

    func testAWaitThatComesAfterDisconnectIsRefused() async throws {
        let (pairings, codex, _) = try connected()
        let log = AgentEventLog()
        pairings.revoke(.codex)
        log.revokeWaits(of: .codex)
        log.append(type: "a", by: .user)
        for cursor in [nil, "x-0"] {
            do {
                _ = try await log.wait(after: cursor, tool: .codex, timeout: .seconds(5),
                                       isCurrent: { pairings.isCurrent(codex) })
                XCTFail("it was let in")
            } catch {
                XCTAssertEqual(error as? AgentEventLog.WaitError, .revoked)
            }
        }
        XCTAssertEqual(log.openWaits, 0)
    }

    /// A stream can stay open longer than its address is good for.
    func testDisconnectingAlsoReachesWhatHasRunOut() throws {
        let (pairings, codexCall, claudeCall) = try connected()
        let tickets = AgentTickets(isCurrent: pairings.isCurrent)
        let long = Date(timeIntervalSinceNow: -7200)
        let live = AgentTickets.Target.live(.init(recordingID: "r", maxEdge: 1280, fps: 10))
        let codex = tickets.issue(live, to: codexCall, now: long)
        let claude = tickets.issue(live, to: claudeCall, now: long)
        XCTAssertNil(tickets.ticket(codex.id))
        // Clears away what has run out, which is not the same as taking it back.
        _ = tickets.issue(live, to: codexCall)
        XCTAssertFalse(tickets.isRevoked(codex))
        pairings.revoke(.codex)
        XCTAssertTrue(tickets.isRevoked(codex))
        XCTAssertFalse(tickets.isRevoked(claude))
        let again = try XCTUnwrap(pairings.authenticate(pairings.pair(.codex)))
        XCTAssertFalse(tickets.isRevoked(tickets.issue(live, to: again)))
    }

    func testTicketsExpireAndCanBeRevoked() throws {
        let (pairings, codexCall, claudeCall) = try connected()
        let tickets = AgentTickets(isCurrent: pairings.isCurrent)
        let now = Date(timeIntervalSince1970: 1000)
        let file = AgentTickets.Target.file(URL(fileURLWithPath: "/tmp/a.mp4"))
        let codex = tickets.issue(file, to: codexCall, now: now)
        let claude = tickets.issue(file, to: claudeCall, now: now)
        XCTAssertNotEqual(codex.id, claude.id)
        XCTAssertGreaterThanOrEqual(codex.id.count, 43)
        XCTAssertEqual(tickets.ticket(codex.id, now: now.addingTimeInterval(1799))?.target, file)
        XCTAssertNil(tickets.ticket(codex.id, now: now.addingTimeInterval(1800)))
        XCTAssertNil(tickets.ticket("invented", now: now))
        pairings.revoke(.codex)
        XCTAssertNil(tickets.ticket(codex.id, now: now))
        XCTAssertNotNil(tickets.ticket(claude.id, now: now))
        pairings.endAccesses()
        XCTAssertNil(tickets.ticket(claude.id, now: now))
    }
}

final class AgentHTTPParserTests: XCTestCase {
    private func parse(_ text: String) -> AgentHTTPParser.Progress {
        var parser = AgentHTTPParser()
        return parser.append(Data(text.utf8))
    }

    private let post = "POST /mcp?a=1 HTTP/1.1\r\nHost: localhost:1\r\nContent-Length: 4\r\n"
        + "X-Two: a\r\nX-Two: b:c\r\n\r\nbody"

    func testAnySplitGivesTheSameRequest() throws {
        guard case .request(let whole) = parse(post) else { return XCTFail("no request") }
        XCTAssertEqual(whole.method, "POST")
        XCTAssertEqual(whole.path, "/mcp")
        XCTAssertEqual(whole.target, "/mcp?a=1")
        XCTAssertEqual(whole.header("HOST"), "localhost:1")
        XCTAssertEqual(whole.headers.filter { $0.name == "x-two" }.map(\.value), ["a", "b:c"])
        XCTAssertEqual(whole.body, Data("body".utf8))
        let bytes = Data(post.utf8)
        for split in 1..<bytes.count {
            var parser = AgentHTTPParser()
            XCTAssertEqual(parser.append(bytes[..<split]), .needsMore, "split at \(split)")
            XCTAssertEqual(parser.append(bytes[split...]), .request(whole), "split at \(split)")
        }
        var parser = AgentHTTPParser()
        var last = AgentHTTPParser.Progress.needsMore
        for byte in bytes { last = parser.append(Data([byte])) }
        XCTAssertEqual(last, .request(whole))
    }

    func testNothingAfterTheBodyIsRead() {
        guard case .request(let request) = parse(post + "GET / HTTP/1.1\r\n\r\n") else {
            return XCTFail("no request")
        }
        XCTAssertEqual(request.body, Data("body".utf8))
    }

    func testLimits() {
        let long = String(repeating: "a", count: AgentHTTPParser.maxHeaderBytes)
        XCTAssertEqual(parse("GET / HTTP/1.1\r\nX: \(long)\r\n\r\n"), .refused(431))
        XCTAssertEqual(parse("GET / HTTP/1.1\r\nX: \(long)"), .refused(431), "without an end")
        let max = AgentHTTPParser.maxBodyBytes
        XCTAssertEqual(parse("POST / HTTP/1.1\r\nContent-Length: \(max)\r\n\r\n"), .needsMore)
        XCTAssertEqual(parse("POST / HTTP/1.1\r\nContent-Length: \(max + 1)\r\n\r\n"), .refused(413))
        XCTAssertEqual(parse("POST / HTTP/1.1\r\nContent-Length: 99999999999999999999\r\n\r\n"),
                       .refused(413))
    }

    func testAmbiguousRequestsAreRefused() {
        for name in ["Host", "Origin", "Authorization", "Content-Length"] {
            XCTAssertEqual(parse("GET / HTTP/1.1\r\n\(name): 1\r\n\(name.lowercased()): 1\r\n\r\n"),
                           .refused(400), name)
        }
        XCTAssertEqual(parse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"), .refused(501))
        for head in ["GET /", "GET  / HTTP/1.1", "GET http://x/ HTTP/1.1", "",
                     "GET / HTTP/1.1\r\nno colon", "GET / HTTP/1.1\r\nHost : x",
                     "GET / HTTP/1.1\r\nA: b\r\n folded", "GET / HTTP/1.1\r\n: x",
                     "GET / HTTP/1.1\r\nA: b\nHost: x",
                     "GET / HTTP/1.1\r\nContent-Length: -1", "GET / HTTP/1.1\r\nContent-Length: +1",
                     "GET / HTTP/1.1\r\nContent-Length: 1, 1", "GET / HTTP/1.1\r\nContent-Length:"] {
            XCTAssertEqual(parse(head + "\r\n\r\n"), .refused(400), head)
        }
        XCTAssertEqual(parse("GET / HTTP/2\r\n\r\n"), .refused(505))
    }

    func testByteRanges() {
        func range(_ header: String?, _ size: Int = 100) -> AgentByteRange {
            .parse(header, size: size)
        }
        XCTAssertEqual(range(nil), .whole)
        XCTAssertEqual(range("bytes=0-0"), .part(0..<1))
        XCTAssertEqual(range("bytes=10-19"), .part(10..<20))
        XCTAssertEqual(range("bytes=90-"), .part(90..<100))
        XCTAssertEqual(range("bytes=90-500"), .part(90..<100))
        XCTAssertEqual(range("bytes=-10"), .part(90..<100))
        XCTAssertEqual(range("bytes=-500"), .part(0..<100))
        XCTAssertEqual(range("bytes=100-"), .unsatisfiable)
        XCTAssertEqual(range("bytes=99999999999999999999-"), .unsatisfiable)
        XCTAssertEqual(range("bytes=-0"), .unsatisfiable)
        XCTAssertEqual(range("bytes=0-", 0), .unsatisfiable)
        // Not understood, so the whole file is sent.
        for header in ["bytes=5-2", "bytes=1-2,4-5", "items=0-1", "bytes=a-b", "bytes=-", "bytes="] {
            XCTAssertEqual(range(header), .whole, header)
        }
    }
}

final class AgentArgumentsTests: XCTestCase {
    private func arguments(_ tool: AgentToolInfo.Name, _ json: String) throws -> AgentArguments {
        try AgentArguments(try AgentJSON(parsing: json).object ?? [:],
                           schema: AgentToolInfo.named(tool).inputSchema)
    }

    private func refusal(_ tool: AgentToolInfo.Name, _ json: String,
                         file: StaticString = #filePath, line: UInt = #line) -> String {
        do {
            let arguments = try arguments(tool, json)
            switch tool {
            case .startRecording: _ = try AgentStartRequest(arguments)
            case .changeSettings: _ = try change(json)
            default: break
            }
            XCTFail("accepted \(json)", file: file, line: line)
            return ""
        } catch {
            return (error as? AgentArgumentError)?.message ?? "\(error)"
        }
    }

    func testEverySchemaParses() {
        XCTAssertEqual(AgentToolInfo.all.count, AgentToolInfo.Name.allCases.count)
        for tool in AgentToolInfo.all {
            XCTAssertEqual(tool.inputSchema["type"], "object", tool.name.rawValue)
            XCTAssertEqual(tool.inputSchema["additionalProperties"], false, tool.name.rawValue)
            XCTAssertEqual(AgentToolInfo.named(tool.name).name, tool.name)
        }
        XCTAssertLessThanOrEqual(AgentToolInfo.instructions.count, 512)
    }

    func testUnknownArgumentsAreRefusedEverywhere() {
        for tool in AgentToolInfo.Name.allCases {
            XCTAssertThrowsError(try AgentArguments(
                ["bogus": 1, "mode": "last", "action": "stop", "recording_id": "x", "fps": 30,
                 "state": "closed"]
                    .filter { key, _ in
                        key == "bogus" || AgentToolInfo.named(tool)
                            .inputSchema["properties"]?[key] != nil
                    }, schema: AgentToolInfo.named(tool).inputSchema)) {
                XCTAssertEqual(($0 as? AgentArgumentError)?.message,
                               "`bogus` is not an argument of this tool.")
            }
        }
    }

    // MARK: start_recording

    private func start(_ json: String) throws -> AgentStartRequest.Mode {
        try AgentStartRequest(arguments(.startRecording, json)).mode
    }

    func testStartModes() throws {
        XCTAssertEqual(try start(#"{"mode":"last"}"#), .last)
        XCTAssertEqual(try start(#"{"mode":"focused_window"}"#), .focusedWindow)
        XCTAssertEqual(try start(#"{"mode":"display"}"#), .display(nil))
        XCTAssertEqual(try start(#"{"mode":"display","display_id":3}"#), .display(3))
        XCTAssertEqual(try start(#"{"mode":"window"}"#), .window(nil))
        XCTAssertEqual(try start(#"{"mode":"window","window_id":77}"#), .window(77))
        XCTAssertEqual(try start(#"{"mode":"region"}"#), .region(nil, nil))
        XCTAssertEqual(
            try start(#"{"mode":"region","display_id":2,"region":{"x":1.5,"y":2,"width":8,"height":9}}"#),
            .region(2, CGRect(x: 1.5, y: 2, width: 8, height: 9)))
        XCTAssertEqual(try AgentStartRequest(arguments(
            .startRecording, #"{"mode":"last","request_id":"r"}"#)).requestID, "r")
    }

    func testStartRefusals() {
        let refuse = { self.refusal(.startRecording, $0) }
        XCTAssertEqual(refuse("{}"), "`mode` is required.")
        XCTAssertTrue(refuse(#"{"mode":"screen"}"#).contains("one of: last, focused_window"))
        XCTAssertTrue(refuse(#"{"mode":1}"#).contains("one of"))
        XCTAssertTrue(refuse(#"{"mode":"display","display_id":"1"}"#).contains("type integer"))
        XCTAssertTrue(refuse(#"{"mode":"display","display_id":1.5}"#).contains("type integer"))
        XCTAssertTrue(refuse(#"{"mode":"display","display_id":-1}"#).contains("not an ID"))
        XCTAssertTrue(refuse(#"{"mode":"window","window_id":4294967296}"#).contains("not an ID"))
        XCTAssertEqual(refuse(#"{"mode":"region","region":{"x":0,"y":0,"width":8}}"#),
                       "`region.height` is required.")
        XCTAssertTrue(refuse(#"{"mode":"region","region":{"x":0,"y":0,"width":7,"height":8}}"#)
            .contains("`region.width` must be at least 8"))
        XCTAssertTrue(refuse(#"{"mode":"region","region":{"x":0,"y":0,"width":8,"height":8,"z":1}}"#)
            .contains("`region.z` is not"))
        XCTAssertTrue(refuse(#"{"mode":"region","display_id":1}"#).contains("needs `region`"))
        XCTAssertTrue(refuse(#"{"mode":"last","window_id":1}"#).contains("does not go with"))
        XCTAssertTrue(refuse(#"{"mode":"window","display_id":1}"#).contains("does not go with"))
        XCTAssertTrue(refuse(#"{"mode":"focused_window","window_id":1}"#).contains("does not go with"))
        XCTAssertTrue(refuse(#"{"mode":"last","request_id":"\#(String(repeating: "x", count: 65))"}"#)
            .contains("at most 64"))
    }

    // MARK: control_recording, list_recordings, wait_for_event

    func testControl() throws {
        for action in ["pause", "resume", "stop", "save_clip"] {
            XCTAssertEqual(try arguments(.controlRecording,
                                         #"{"action":"\#(action)","recording_id":"a"}"#)
                .string("action"), action)
        }
        XCTAssertEqual(refusal(.controlRecording, #"{"action":"stop"}"#), "`recording_id` is required.")
        XCTAssertEqual(refusal(.controlRecording, #"{"recording_id":"a"}"#), "`action` is required.")
        XCTAssertTrue(refusal(.controlRecording, #"{"action":"delete","recording_id":"a"}"#)
            .contains("one of"))
    }

    func testListAndWait() throws {
        XCTAssertEqual(try arguments(.listRecordings, "{}").int("limit"), 10)
        XCTAssertEqual(try arguments(.listRecordings, #"{"limit":50}"#).int("limit"), 50)
        XCTAssertEqual(try arguments(.listRecordings, #"{"limit":2.0}"#).int("limit"), 2)
        XCTAssertTrue(refusal(.listRecordings, #"{"limit":0}"#).contains("at least 1"))
        XCTAssertTrue(refusal(.listRecordings, #"{"limit":51}"#).contains("at most 50"))
        XCTAssertTrue(refusal(.listRecordings, #"{"limit":null}"#).contains("type integer"))

        XCTAssertEqual(try arguments(.waitForEvent, "{}").int("timeout_s"), 1800)
        XCTAssertEqual(try arguments(.waitForEvent, #"{"types":["a","b"],"timeout_s":0}"#)
            .strings("types"), ["a", "b"])
        XCTAssertTrue(refusal(.waitForEvent, #"{"timeout_s":3301}"#).contains("at most 3300"))
        XCTAssertTrue(refusal(.waitForEvent, #"{"timeout_s":-1}"#).contains("at least 0"))
        XCTAssertTrue(refusal(.waitForEvent, #"{"types":["a",1]}"#).contains("`types[1]`"))
        XCTAssertTrue(refusal(.waitForEvent, #"{"cursor":5}"#).contains("type string"))
    }

    // MARK: change_settings

    private func change(_ json: String, from config: RecordingConfig = .smallMP4) throws
        -> RecordingConfig {
        try AgentSettingsChange.apply(arguments(.changeSettings, json), to: config,
                                      presets: PresetLibrary.builtins)
    }

    func testPresetsKeepTheRingLength() throws {
        var config = RecordingConfig.smallMP4
        config.ringSeconds = 60
        let changed = try change(#"{"preset":"gif SMALL"}"#, from: config)
        XCTAssertEqual(changed.withoutRing, .gifSmall)
        XCTAssertEqual(changed.ringSeconds, 60)
        let overridden = try change(#"{"preset":"Large MP4","fps":24,"ring_buffer_s":0}"#, from: config)
        XCTAssertEqual(overridden.maxFPS, 24)
        XCTAssertEqual(overridden.videoBitrateKbps, 6000)
        XCTAssertEqual(overridden.ringSeconds, 0)
        let message = refusal(.changeSettings, #"{"preset":"Huge"}"#)
        XCTAssertTrue(message.contains("`Huge`") && message.contains("Medium MP4"), message)
    }

    func testFrameRateFollowsTheFormat() throws {
        XCTAssertEqual(try change(#"{"format":"gif"}"#).maxFPS, 12)
        XCTAssertEqual(try change(#"{"format":"gif","fps":20}"#).maxFPS, 20)
        XCTAssertEqual(try change(#"{"format":"gif"}"#, from: .tinyMP4).maxFPS, 15, "already fits")
        XCTAssertEqual(try change(#"{"format":"mp4"}"#, from: .gif).maxFPS, 30)
        XCTAssertEqual(try change(#"{"format":"hevc"}"#).maxFPS, 30)
        var odd = RecordingConfig.smallMP4
        odd.maxFPS = 20
        XCTAssertEqual(try change(#"{"format":"hevc"}"#, from: odd).maxFPS, 20,
                       "a rate that was set stays between video formats")
    }

    /// What is stored has to come back equal, or it would not be recognised in
    /// the recent settings.
    func testSizesSurviveStorage() throws {
        for json in [#"{"max_width":800}"#, #"{"max_height":600}"#, #"{"max_width":null}"#,
                     #"{"max_height":null}"#, #"{"max_width":null,"max_height":null}"#,
                     #"{"max_width":640,"max_height":640}"#] {
            let config = try change(json)
            let stored = try JSONDecoder().decode(RecordingConfig.self,
                                                  from: JSONEncoder().encode(config))
            XCTAssertEqual(stored, config, json)
        }
        let config = try change(#"{"max_width":800,"max_height":null}"#)
        XCTAssertEqual(config.maxWidth, 800)
        XCTAssertNil(config.maxHeight)
    }

    func testSettingsRefusals() {
        let refuse = { self.refusal(.changeSettings, $0) }
        XCTAssertTrue(refuse("{}").contains("at least 1 of"))
        XCTAssertTrue(refuse(#"{"fps":4}"#).contains("at least 5"))
        XCTAssertTrue(refuse(#"{"fps":61}"#).contains("at most 60"))
        XCTAssertTrue(refuse(#"{"video_kbps":99}"#).contains("at least 100"))
        XCTAssertTrue(refuse(#"{"video_kbps":50001}"#).contains("at most 50000"))
        XCTAssertTrue(refuse(#"{"max_width":63}"#).contains("at least 64"))
        XCTAssertTrue(refuse(#"{"max_height":8193}"#).contains("at most 8192"))
        XCTAssertTrue(refuse(#"{"max_width":"800"}"#).contains("integer or null"))
        XCTAssertTrue(refuse(#"{"format":"webm"}"#).contains("one of"))
        XCTAssertTrue(refuse(#"{"ring_buffer_s":9}"#).contains("0 (off) or at least 10"))
        XCTAssertTrue(refuse(#"{"ring_buffer_s":7201}"#).contains("at most 7200"))
    }
}
