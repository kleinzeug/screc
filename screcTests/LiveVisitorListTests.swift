import CryptoKit
import XCTest

final class LiveVisitorListTests: XCTestCase {
    private typealias Row = LiveVisitorList.Row
    private let zoe = LiveVisitorListTests.visitor(), max = LiveVisitorListTests.visitor()
    private let eve = LiveVisitorListTests.visitor()

    private static func visitor() -> LiveProtocol.Visitor {
        .init(link: .recording, key: VisitorKey(P256.KeyAgreement.PrivateKey().publicKey))
    }

    private func status(waiting: [LiveProtocol.Visitor] = [],
                        viewers: [LiveProtocol.Visitor] = []) -> LiveStatus {
        var status = LiveStatus()
        status.waiting = waiting.map { .init(visitor: $0, name: "Zoe", code: "AAAA") }
        status.viewers = viewers.enumerated().map {
            .init(peer: $0 + 1, visitor: $1, name: "Zoe", code: "BBBB", since: 5, tier: .full)
        }
        return status
    }

    private func states(_ list: LiveVisitorList) -> [Row.State] { list.rows.map(\.state) }

    func testWaitingComesFirst() {
        let list = LiveVisitorList(status(waiting: [zoe], viewers: [max]))
        XCTAssertEqual(list.rows.map(\.visitor), [zoe, max])
        XCTAssertEqual(states(list), [.waiting, .connected(1, since: 5)])
    }

    /// Whoever comes or goes, nobody else moves.
    func testRowsStayWhereTheyAre() {
        var list = LiveVisitorList(status(waiting: [zoe], viewers: [max]))
        list.update(status(waiting: [eve], viewers: [max]), at: 10)
        XCTAssertEqual(list.rows.map(\.visitor), [zoe, max, eve])
        XCTAssertEqual(states(list), [.left, .connected(1, since: 5), .waiting])
        list.update(status(waiting: [eve, zoe]), at: 11)
        XCTAssertEqual(list.rows.map(\.visitor), [zoe, max, eve])
        XCTAssertEqual(states(list), [.waiting, .left, .waiting])
    }

    func testAllowingSomebody() {
        var list = LiveVisitorList(status(waiting: [zoe]))
        XCTAssertTrue(list.allow(zoe, at: 10))
        XCTAssertFalse(list.allow(zoe, at: 11), "only once")
        // Not known to the session yet, then on the way, then there.
        list.update(status(waiting: [zoe]), at: 10.1)
        XCTAssertEqual(states(list), [.connecting])
        list.update(status(), at: 14)
        XCTAssertEqual(states(list), [.connecting])
        list.update(status(viewers: [zoe]), at: 15)
        XCTAssertEqual(states(list), [.connected(1, since: 5)])
    }

    func testWhoNeverConnectsIsGone() {
        var list = LiveVisitorList(status(waiting: [zoe]))
        XCTAssertTrue(list.allow(zoe, at: 10))
        list.update(status(), at: 40)
        XCTAssertEqual(states(list), [.left])
    }

    func testDenyAndKickLast() {
        var list = LiveVisitorList(status(waiting: [zoe], viewers: [max]))
        XCTAssertTrue(list.deny(zoe, at: 10))
        XCTAssertEqual(list.kick(max, at: 10), 1)
        list.update(status(waiting: [zoe], viewers: [max]), at: 10.1)
        XCTAssertEqual(states(list), [.denied, .kicked])
        list.update(status(), at: 60)
        XCTAssertEqual(states(list), [.denied, .kicked])
        XCTAssertNil(list.kick(max, at: 61))
    }

    /// The second click of a double click on Allow would hit Kick, and a newcomer's
    /// Allow can appear where another button was.
    func testClicksOnNewButtonsDoNotCountAtOnce() {
        var list = LiveVisitorList(status(waiting: [zoe]))
        XCTAssertTrue(list.allow(zoe, at: 10))
        list.update(status(waiting: [eve], viewers: [zoe]), at: 10.2)
        XCTAssertNil(list.kick(zoe, at: 10.5))
        XCTAssertFalse(list.allow(eve, at: 10.5))
        XCTAssertFalse(list.deny(eve, at: 10.5))
        XCTAssertEqual(list.kick(zoe, at: 11), 1)
        XCTAssertTrue(list.allow(eve, at: 11))
    }

    /// Allow would be where Deny was.
    func testAnotherButtonDoesNotCountAtOnce() {
        var list = LiveVisitorList(status(waiting: [zoe]))
        var verified = status()
        verified.waiting = [.init(visitor: zoe, name: "Zoe", code: "AAAA", account: .init(id: "1", name: "Zoe"))]
        list.update(verified, at: 10)
        XCTAssertEqual(list.rows.map(\.account?.id), ["1"])
        XCTAssertFalse(list.allow(zoe, at: 10.5))
        XCTAssertTrue(list.allow(zoe, at: 11))
    }

    func testANewNameChangesNothingElse() {
        var list = LiveVisitorList(status(waiting: [zoe]))
        var renamed = status()
        renamed.waiting = [.init(visitor: zoe, name: "Ümit", code: "AAAA")]
        list.update(renamed, at: 10)
        XCTAssertEqual(list.rows.map(\.name), ["Ümit"])
        XCTAssertTrue(list.allow(zoe, at: 10))
    }
}
