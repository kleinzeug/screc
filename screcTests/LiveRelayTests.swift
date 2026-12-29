import XCTest

/// What relays and connected viewers say. The connections themselves are tested by
/// tools/live-e2e/run.mjs.
final class LiveRelayTests: XCTestCase {
    func testReadsRelayMessages() throws {
        let event = NostrEvent(topic: "topic", content: "sealed", at: Date(), key: NostrKey())
        let json = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        XCTAssertEqual(RelayMessage(#"["EVENT","s",\#(json)]"#), .event(event))
        XCTAssertEqual(RelayMessage(#"["OK","ab",false,"blocked: no"]"#),
                       .result(id: "ab", accepted: false, reason: "blocked: no"))
        XCTAssertEqual(RelayMessage(#"["OK","ab",true]"#), .result(id: "ab", accepted: true, reason: ""))
        XCTAssertEqual(RelayMessage(#"["CLOSED","s","rate-limited"]"#), .closed(reason: "rate-limited"))
    }

    func testIgnoresWhatItDoesNotKnow() {
        for text in ["", "{}", "[]", "[1]", #"["EOSE","s"]"#, #"["NOTICE","hello"]"#, #"["AUTH","x"]"#,
                     #"["EVENT","s",{"id":"x"}]"#, #"["OK"]"#, "[[[[", "null"] {
            XCTAssertNil(RelayMessage(text), text)
        }
    }

    func testRecognisesAWrongClock() {
        for reason in ["invalid: created_at too early", "ephemeral event expired", "event too much in the future",
                       "invalid: event is too old"] {
            XCTAssertTrue(RelayMessage.isAboutTime(reason), reason)
        }
        XCTAssertFalse(RelayMessage.isAboutTime("rate-limited: slow down"))
        XCTAssertFalse(RelayMessage.isAboutTime("blocked: kind not allowed"))
    }

    func testReadsTheTimeOfAWebServer() {
        XCTAssertEqual(RelayMessage.date("Sun, 06 Nov 1994 08:49:37 GMT"), Date(timeIntervalSince1970: 784_111_777))
        XCTAssertNil(RelayMessage.date("yesterday"))
    }

    // MARK: Answers

    func testNoNameInAnAnswerIsLookedUp() {
        let kept = ["v=0", "a=candidate:1 1 udp 2 192.0.2.1 5000 typ srflx raddr 0.0.0.0 rport 0",
                    "a=candidate:2 1 udp 2 2001:db8::1 5000 typ host", "a=end-of-candidates"]
        let dropped = ["a=candidate:3 1 udp 2 0b1c2d3e.local 5000 typ host", "a=candidate:4 1 udp 2 example.com 5000 typ host",
                       "A=candidate:5 1 udp 2 X.LOCAL 5000 typ host", "a=candidate:6",
                       // The library splits at any white space, and takes what comes after the prefix.
                       "a=candidate:7\t1\tudp\t2\texample.com\t5000\ttyp\thost a b c 192.0.2.1",
                       "a=candidate:7\u{B}1\u{C}udp 2 example.com 5000 typ host",
                       "a=candidate: 8 1 udp 192.0.2.1 example.com 5000 typ host",
                       "a=candidate:8 1 udp 2 192.0.2.1.example.com 5000 typ host",
                       "a=candidate:8 1 udp 2 127.1 5000 typ host", "candidate:9 1 udp 2 example.com 5000 typ host"]
        for separator in ["\r\n", "\n"] {
            XCTAssertEqual(RTCPeer.withoutNames((dropped + kept + dropped).joined(separator: separator)),
                           kept.map { $0 + "\r\n" }.joined())
        }
        XCTAssertEqual(RTCPeer.withoutNames("a=candidate:1\t1 udp\t2 192.0.2.1 5000 typ\thost"),
                       "a=candidate:1 1 udp 2 192.0.2.1 5000 typ host\r\n")
        XCTAssertEqual(RTCPeer.withoutNames("a=candidate:1 1 udp 2 fe80::1%example 5000 typ host"),
                       "a=candidate:1 1 udp 2 fe80::1 5000 typ host\r\n")
    }

    // MARK: Over the data channel

    func testReadsViewerNotices() {
        XCTAssertEqual(ViewerNotice(json: #"{"t":"name","name":" Zoe\n"}"#), .name("Zoe"))
        XCTAssertEqual(ViewerNotice(json: #"{"t":"stats","congested":true,"rtt":12}"#), .stats(isCongested: true))
        XCTAssertEqual(ViewerNotice(json: #"{"t":"stats"}"#), .stats(isCongested: false))
        XCTAssertEqual(ViewerNotice(json: #"{"t":"bye"}"#), .bye)
        for text in ["", "bye", #"{"t":"kick"}"#, #"{"t":3}"#, #"{"name":"x"}"#,
                     #"{"t":"name","name":"\#(String(repeating: "x", count: 5000))"}"#] {
            XCTAssertNil(ViewerNotice(json: text), String(text.prefix(40)))
        }
    }

    func testHostNoticesAreValidJSON() throws {
        let notices: [(HostNotice, String)] = [
            (.paused, "paused"), (.resumed, "resumed"), (.slow(true), "slow"), (.viewers(3), "viewers"),
            (.quality(true), "quality"),
            (.ended, "ended"), (.kicked, "kicked"), (.replaced, "replaced"), (.full, "full"),
        ]
        for (notice, type) in notices {
            let fields = try JSONSerialization.jsonObject(with: Data(notice.json.utf8)) as? [String: Any]
            XCTAssertEqual(fields?["t"] as? String, type)
        }
        XCTAssertEqual(HostNotice.viewers(3).json, #"{"t":"viewers","n":3}"#)
        XCTAssertEqual(HostNotice.quality(false).json, #"{"t":"quality","on":false}"#)
        XCTAssertEqual(HostNotice.slow(true).json, #"{"t":"slow","on":true}"#)
    }
}
