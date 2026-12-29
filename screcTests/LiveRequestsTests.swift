import CryptoKit
import XCTest

final class LiveRequestsTests: XCTestCase {
    private var requests = LiveRequests()

    private func people(_ count: Int) -> [LiveStatus.Waiting] {
        (0..<count).map {
            let key = VisitorKey(P256.KeyAgreement.PrivateKey().publicKey)
            return .init(visitor: .init(link: .recording, key: key), name: "Guest \($0)", code: "AAAA")
        }
    }

    private var names: [String] { requests.visible.map(\.name) }

    func testAFewAtATimeInTheOrderTheyCame() {
        let people = people(5)
        XCTAssertEqual(requests.update(Array(people.prefix(1)), at: 0).count, 1)
        XCTAssertEqual(requests.update(people, at: 1).map(\.name), ["Guest 1", "Guest 2"])
        XCTAssertEqual(names, ["Guest 0", "Guest 1", "Guest 2"])
        XCTAssertEqual(requests.more, 2)
        XCTAssertEqual(requests.update(people, at: 2), [], "nobody is announced twice")
    }

    func testAFreshButtonDoesNotCount() {
        let people = people(2)
        requests.update(people, at: 10)
        XCTAssertFalse(requests.decide(people[0].visitor, at: 10.5))
        XCTAssertTrue(requests.decide(people[0].visitor, at: 10.8))
        // The status still has both. The second moves to where the first was.
        requests.update(people, at: 10.8)
        XCTAssertEqual(names, ["Guest 1"])
        XCTAssertFalse(requests.decide(people[1].visitor, at: 11), "the second click of a double click")
        XCTAssertTrue(requests.decide(people[1].visitor, at: 11.6))
        XCTAssertFalse(requests.decide(people[1].visitor, at: 12.5), "only once")
    }

    func testAClickThatHadNoEffectCanBeRepeated() {
        let people = people(1)
        requests.update(people, at: 0)
        XCTAssertTrue(requests.decide(people[0].visitor, at: 1))
        requests.update(people, at: 2)
        XCTAssertEqual(names, [])
        requests.update(people, at: 3.1)
        XCTAssertEqual(names, ["Guest 0"])
    }

    func testACardThatMovedDoesNotTakeAClickAtOnce() {
        let people = people(1)
        requests.update(people, at: 0)
        requests.moved(at: 5)
        XCTAssertFalse(requests.decide(people[0].visitor, at: 5.5))
        requests.update(people, isHidden: true, at: 6)
        requests.update(people, at: 7)
        XCTAssertFalse(requests.decide(people[0].visitor, at: 7.5), "back from being hidden")
        XCTAssertTrue(requests.decide(people[0].visitor, at: 8))
    }

    func testAnAccountBringsAButton() {
        var people = people(1)
        requests.update(people, at: 0)
        people[0].account = .init(id: "1", name: "Ada")
        requests.update(people, at: 5)
        XCTAssertFalse(requests.decide(people[0].visitor, at: 5.5))
        XCTAssertTrue(requests.decide(people[0].visitor, at: 6))
    }

    func testClosingItKeepsItAwayForAWhile() {
        let people = people(3)
        requests.update(Array(people.prefix(2)), at: 0)
        requests.dismiss(Array(people.prefix(2)), at: 1)
        XCTAssertEqual(requests.update(people, at: 2), [])
        XCTAssertEqual(names, [])
        XCTAssertEqual(requests.update(people, at: 1 + LiveRequests.quietTime).map(\.name), ["Guest 2"])
        XCTAssertEqual(names, ["Guest 2"], "the others were seen")
        requests.update(people, isHidden: true, at: 65)
        XCTAssertEqual(names, [])
        requests.update(people, at: 66)
        XCTAssertEqual(names, ["Guest 2"], "also after the card was hidden")
        // Whoever left and asks again is new.
        requests.update([people[2]], at: 70)
        requests.update(people, at: 71)
        XCTAssertEqual(names, ["Guest 0", "Guest 1", "Guest 2"])
    }
}
