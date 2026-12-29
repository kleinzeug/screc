import CryptoKit
import XCTest

final class LiveLinkTests: XCTestCase {
    private let link = LiveHostKeys(kind: .recording, relays: RelaySet(numbers: [0, 8])).link

    private func failure(_ fragment: String) -> LiveLink.Failure? {
        do throws(LiveLink.Failure) { _ = try LiveLink(fragment: fragment) } catch { return error }
        return nil
    }

    func testLayout() throws {
        let bytes = try XCTUnwrap(Base64URL.decode(link.fragment))
        XCTAssertEqual(link.fragment.count, 70)
        XCTAssertEqual(bytes.count, 52)
        XCTAssertEqual(Array(bytes.prefix(3)), [0x11, 0x01, 0x01])
        XCTAssertEqual(bytes[3..<19], link.secret)
        XCTAssertEqual(bytes[19..<52], link.hostKey.compressedRepresentation)
        XCTAssertTrue(link.url.hasPrefix("https://screc.app/live/#E"))
    }

    func testRoundTrip() throws {
        let read = try LiveLink(fragment: link.fragment)
        XCTAssertEqual(read.fragment, link.fragment)
        XCTAssertEqual(read.kind, .recording)
        XCTAssertEqual(read.relays, link.relays)
    }

    func testRejectsBrokenLinks() throws {
        let bytes = try XCTUnwrap(Base64URL.decode(link.fragment))
        func changed(_ index: Int, _ value: UInt8) -> String {
            var copy = bytes
            copy[index] = value
            return Base64URL.encode(copy)
        }
        XCTAssertEqual(failure(""), .malformed)
        XCTAssertEqual(failure("no link"), .malformed)
        for length in 1..<70 {
            XCTAssertEqual(failure(String(link.fragment.prefix(length))), .malformed, "\(length)")
        }
        XCTAssertEqual(failure(Base64URL.encode(bytes + [0])), .malformed)
        XCTAssertEqual(failure(changed(0, 0x21)), .unknownVersion)
        XCTAssertEqual(failure(changed(0, 0x01)), .unknownVersion)
        XCTAssertEqual(failure(changed(0, 0x12)), .malformed, "unknown kind")
        XCTAssertEqual(failure(changed(19, 0x04)), .malformed, "not a compressed point")
        // About half of all x coordinates have no point.
        XCTAssertTrue((0..<32).contains { failure(changed(51, $0)) == .malformed })
        // A later version may be of any length.
        XCTAssertEqual(failure(Base64URL.encode(Data([0x20, 1, 2]))), .unknownVersion)
    }

    /// 70 characters hold 4 bits more than 52 bytes. They must be zero.
    func testHasOneSpelling() {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let last = alphabet.firstIndex(of: link.fragment.last!)!
        XCTAssertEqual(failure(link.fragment.dropLast() + String(alphabet[last + 1])), .malformed)
        XCTAssertEqual(failure(link.fragment + "="), .malformed)
    }

    // MARK: Relays

    func testRelaySets() {
        XCTAssertEqual(RelaySet(numbers: [0, 2]).bits, 0b101)
        XCTAssertEqual(RelaySet(numbers: [2, 0]).urls,
                       ["wss://relay.primal.net", "wss://nos.lol"])
        XCTAssertEqual(RelaySet(numbers: [0, 15]).urls.count, 1, "unknown numbers are ignored")
        XCTAssertEqual(RelaySet(numbers: [0]).union(RelaySet(numbers: [1])).bits, 0b11)
        XCTAssertLessThanOrEqual(RelayTable.relays.count, 16, "a link has room for 16")
    }

    /// The page is read as text, so that this runs without a JavaScript engine.
    func testRelayTableMatchesThePage() throws {
        let page = try String(contentsOf: LiveVectors.repository.appending(path: "docs/live/relays.js"),
                              encoding: .utf8)
        let onPage = page.matches(of: /\{ url: '([^']+)', current: (true|false) \}/).map {
            RelayTable.Relay(url: String($0.1), isCurrent: $0.2 == "true")
        }
        XCTAssertEqual(onPage, RelayTable.relays)
    }

    /// A relay missing in the page's policy would silently never connect.
    func testPolicyOfThePageAllowsEveryRelay() throws {
        let page = try String(contentsOf: LiveVectors.repository.appending(path: "docs/live/index.html"),
                              encoding: .utf8)
        let policy = try XCTUnwrap(page.firstMatch(of: /connect-src 'self' ([^;]+);/)).1
        XCTAssertEqual(policy.split(separator: " ").map(String.init), RelayTable.relays.map(\.url))
    }

    // MARK: Nostr events

    func testEventsAreBoundToTheirContents() throws {
        let key = NostrKey()
        let event = NostrEvent(topic: "ab12", content: "aGk", at: Date(timeIntervalSince1970: 1000.9),
                               key: key)
        XCTAssertEqual(event.created_at, 1000)
        XCTAssertEqual(event.topic, "ab12")
        XCTAssertTrue(event.isGenuine)

        let json = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        func isGenuine(replacing old: String, with new: String) throws -> Bool {
            let changed = json.replacingOccurrences(of: old, with: new)
            XCTAssertNotEqual(changed, json)
            return try JSONDecoder().decode(NostrEvent.self, from: Data(changed.utf8)).isGenuine
        }
        XCTAssertFalse(try isGenuine(replacing: "aGk", with: "aGl"))
        XCTAssertFalse(try isGenuine(replacing: "ab12", with: "ab13"))
        XCTAssertFalse(try isGenuine(replacing: "1000", with: "1001"))
        XCTAssertFalse(try isGenuine(replacing: "24817", with: "1"))
        XCTAssertFalse(try isGenuine(replacing: "aGk", with: #"a\"]"#), "needs escaping")
    }

    func testNostrKeysMustBeValid() {
        XCTAssertNil(NostrKey(secret: [UInt8](repeating: 0, count: 32)))
        XCTAssertNil(NostrKey(secret: [UInt8](repeating: 0xFF, count: 32)))
        XCTAssertNil(NostrKey(secret: [1]))
        XCTAssertNotEqual(NostrKey().publicKey, NostrKey().publicKey)
    }
}
