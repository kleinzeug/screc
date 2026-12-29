import XCTest

final class LiveSettingsInputTests: XCTestCase {
    func testUpload() {
        // The plan's example: five viewers at the default bitrate.
        let default5 = LiveUpload.needed(viewers: 5, video: 3_872_000, audio: 128_000)
        XCTAssertEqual(LiveUpload.text(default5), "21 Mbit/s")
        XCTAssertEqual(LiveUpload.needed(viewers: 1, video: 1_000_000, audio: 0), 1_050_000)
        XCTAssertEqual(LiveUpload.text(9_960_000), "10 Mbit/s")
        XCTAssertTrue(LiveUpload.text(1_394_400).hasSuffix("4 Mbit/s"))
    }

    private func address(_ text: String) -> String? {
        guard case .success(let address) = TURNInput.parse(text) else { return nil }
        return "\(address.host) \(address.port)"
    }

    private func problem(_ text: String) -> TURNInput.Problem? {
        var input = TURNInput()
        input.server = text
        return input.problem
    }

    func testAcceptedServers() {
        XCTAssertEqual(address("turn:turn.example.com:3478"), "turn.example.com 3478")
        XCTAssertEqual(address(" TURN:turn.example.com "), "turn.example.com 3478")
        XCTAssertEqual(address("turn:turn.example.com:80?transport=udp"), "turn.example.com 80")
        XCTAssertEqual(address("turn.example.com"), "turn.example.com 3478")
        XCTAssertEqual(address("192.0.2.1:5349"), "192.0.2.1 5349")
    }

    func testRejectedServersSayWhy() {
        XCTAssertEqual(problem("turns:turn.example.com:5349"), .tls)
        XCTAssertEqual(problem("turns:turn.example.com:443?transport=tcp"), .tls)
        XCTAssertEqual(problem("turn:turn.example.com:3478?transport=tcp"), .tcp)
        XCTAssertEqual(problem("stun:stun.example.com"), .stun)
        XCTAssertEqual(problem("[2001:db8::1]:3478"), .ipv6)
        XCTAssertEqual(problem("2001:db8::1"), .ipv6)
        for port in ["0", "65536", "", "x", "+80"] {
            XCTAssertEqual(problem("turn.example.com:\(port)"), .port, port)
        }
        for text in ["https://example.com", "user@example.com", "a b", "turn:", "example.com?x=1", "…"] {
            XCTAssertNotNil(problem(text), text)
        }
        XCTAssertNil(problem("  "), "nothing typed yet")
        XCTAssertTrue(TURNInput.Problem.tls.text.contains("turns:"))
        XCTAssertTrue(TURNInput.Problem.tcp.text.contains("TCP"))
    }

    func testOnlyACompleteServerCanBeSaved() {
        var input = TURNInput()
        XCTAssertNil(input.turn)
        input.server = "turn.example.com:80"
        input.user = "u"
        XCTAssertNil(input.turn)
        input.password = "p"
        input.isShared = true
        let turn = LiveStore.TURN(host: "turn.example.com", port: 80, user: "u", password: "p", isShared: true)
        XCTAssertEqual(input.turn, turn)
        XCTAssertEqual(TURNInput(turn), input, "comes back as it was typed")
        input.server = "turns:turn.example.com"
        XCTAssertNil(input.turn)
    }
}
