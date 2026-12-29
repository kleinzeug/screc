import CryptoKit
import XCTest

final class LiveProtocolTests: XCTestCase {
    private typealias Visitor = LiveProtocol.Visitor
    private typealias Effect = LiveProtocol.Effect

    private var live = LiveProtocol(viewerLimit: 5)
    private var now: TimeInterval = 1000

    override func setUp() {
        live = LiveProtocol(viewerLimit: 5)
        now = 1000
        _ = live.recordingStarted()
        live.openRecordingLink()
    }

    // MARK: Helpers

    private func visitor(_ link: LiveLink.Kind = .permanent) -> Visitor {
        Visitor(link: link, key: VisitorKey(P256.KeyAgreement.PrivateKey().publicKey))
    }

    /// Knocks, far enough from the last time not to be rate limited. As a page does, it
    /// answers if the Mac wants a proof.
    private func hello(_ visitor: Visitor, _ session: LiveToken = .random()) -> [Effect] {
        let effects = greet(visitor, session)
        guard let proof = proof(effects, .prove) else { return effects }
        return greet(visitor, session, proof: proof)
    }

    /// One hello as it is, or somebody else's sent again.
    private func greet(_ visitor: Visitor, _ session: LiveToken, proof: LiveToken? = nil) -> [Effect] {
        now += LiveProtocol.helloInterval
        return live.receive(.hello(session: session, proof: proof), from: visitor, at: now)
    }

    /// Knocks, and says who they are if they are not let in at once.
    private func ask(_ visitor: Visitor, _ session: LiveToken = .random(), name: String = "Zoë") -> [Effect] {
        ask(visitor, session, as: .name(name))
    }

    private func ask(_ visitor: Visitor, _ session: LiveToken = .random(),
                     as introduction: VisitorMessage.Introduction) -> [Effect] {
        let effects = hello(visitor, session)
        guard let proof = proof(effects, .door) ?? proof(effects, .wait) else { return effects }
        return live.receive(.ask(session: session, proof: proof, as: introduction), from: visitor, at: now)
    }

    private func login(_ code: String) -> LiveLogin { LiveLogin(code: code, salt: "salt")! }

    /// Logs in with a new code. The answer is what follows from the account.
    private func logIn(_ visitor: Visitor, _ session: LiveToken = .random(), as account: LiveAccount?)
        -> [Effect] {
        now += 5  // logins are paced
        codes += 1
        let effects = ask(visitor, session, as: .discord(login("code\(codes)")))
        for case .verify(let id, _, visitor) in effects { return live.verified(id, account, at: now) }
        return effects
    }
    private var codes = 0
    private let ada = LiveAccount(id: "1", name: "Ada")

    private enum Reply { case prove, door, wait, login }
    private func proof(_ effects: [Effect], _ reply: Reply) -> LiveToken? {
        for case .send(let message, _) in effects {
            switch (message, reply) {
            case (.prove(_, let proof), .prove), (.wait(_, let proof, _), .wait),
                 (.door(_, let proof, _), .door), (.login(_, let proof), .login): return proof
            default: break
            }
        }
        return nil
    }

    private func assertAtDoor(_ effects: [Effect], _ session: LiveToken, _ visitor: Visitor, _ message: String = "",
                              line: UInt = #line) {
        guard case .send(.door(session, _, _), to: visitor) = effects.last else {
            return XCTFail("not at the door but \(effects) \(message)", line: line)
        }
    }

    /// Told to wait, whatever the proof.
    private func assertWaits(_ effects: [Effect], _ session: LiveToken, _ visitor: Visitor, _ message: String = "",
                             line: UInt = #line) {
        guard case .send(.wait(session, _, _), to: visitor) = effects.last else {
            return XCTFail("not told to wait but \(effects) \(message)", line: line)
        }
    }

    private func createdPeer(_ effects: [Effect]) -> LiveProtocol.PeerID? {
        for case .createPeer(let peer, _) in effects { return peer }
        return nil
    }

    private func nonce(_ effects: [Effect]) -> LiveToken? {
        for case .send(.offer(_, let nonce, _, _), _) in effects { return nonce }
        return nil
    }

    /// Lets in whoever is not yet. For the tests about everything after that.
    @discardableResult
    private func admit(_ visitor: Visitor) -> Visitor {
        _ = ask(visitor)
        for case .createPeer(let peer, _) in live.allow(visitor, at: now) { live.peerGone(peer) }
        return visitor
    }

    /// Somebody new, let in before.
    private func friend(_ link: LiveLink.Kind = .recording) -> Visitor { admit(visitor(link)) }

    /// From hello to a connected peer.
    @discardableResult
    private func connect(_ visitor: Visitor, _ session: LiveToken = .random(),
                         file: StaticString = #filePath, line: UInt = #line) throws
        -> LiveProtocol.PeerID {
        let peer = try XCTUnwrap(createdPeer(hello(visitor, session)), file: file, line: line)
        _ = try answer(visitor, session, peer, file: file, line: line)
        return peer
    }

    private func answer(_ visitor: Visitor, _ session: LiveToken, _ peer: LiveProtocol.PeerID,
                        file: StaticString = #filePath, line: UInt = #line) throws -> [Effect] {
        let nonce = try XCTUnwrap(nonce(live.offerReady(peer, sdp: "offer", at: now)),
                                  file: file, line: line)
        XCTAssertEqual(live.receive(.answer(session: session, nonce: nonce, sdp: "answer"),
                                    from: visitor, at: now),
                       [.acceptAnswer(peer, sdp: "answer")], file: file, line: line)
        return live.peerConnected(peer, at: now)
    }

    // MARK: Asking

    func testEverybodyHasToAskOnBothLinks() {
        for link in [LiveLink.Kind.permanent, .recording] {
            setUp()
            let zoe = visitor(link), session = LiveToken.random()
            assertAtDoor(hello(zoe, session), session, zoe)
            XCTAssertEqual(live.knocking.map(\.visitor), [zoe])
            XCTAssertTrue(live.waiting.isEmpty, "the user is not asked about those who only knock")
            XCTAssertEqual(live.allow(zoe, at: now), [], "nor can they be let in")

            assertWaits(ask(zoe, session), session, zoe)
            XCTAssertEqual(live.waiting.map(\.name), ["Zoë"])
            XCTAssertTrue(live.knocking.isEmpty && live.viewers.isEmpty)
            assertWaits(hello(zoe, session), session, zoe, "still there")
            XCTAssertEqual(live.waiting.map(\.name), ["Zoë"], "a hello has no name")

            XCTAssertEqual(live.allow(zoe, at: now), [.createPeer(1, for: zoe)])
            XCTAssertTrue(live.waiting.isEmpty)
            XCTAssertEqual(live.allow(zoe, at: now), [], "a second click does nothing")
        }
    }

    func testAllowLastsForTheRecordingAndTheLink() throws {
        for link in [LiveLink.Kind.permanent, .recording] {
            setUp()
            let zoe = friend(link), other = Visitor(link: link == .permanent ? .recording : .permanent, key: zoe.key)
            live.peerGone(try connect(zoe))
            try connect(zoe)
            XCTAssertEqual(live.viewers.map(\.name), ["Zoë"], "\(link): a reload does not ask again")
            let session = LiveToken.random()
            assertAtDoor(hello(other, session), session, other, "somebody else had the other link")

            _ = live.recordingStarted()
            live.openRecordingLink()
            assertAtDoor(hello(zoe, session), session, zoe)
        }
    }

    func testDenyLastsForTheRecording() {
        let zoe = visitor(), session = LiveToken.random()
        _ = ask(zoe, session)
        XCTAssertEqual(live.deny(zoe), [.send(.denied(session: session), to: zoe)])
        XCTAssertEqual(hello(zoe, session), [.send(.denied(session: session), to: zoe)],
                       "the reply may have been lost")
        let next = LiveToken.random()
        XCTAssertEqual(hello(zoe, next), [.send(.denied(session: next), to: zoe)])
        XCTAssertTrue(live.waiting.isEmpty && live.knocking.isEmpty)

        _ = live.recordingStarted()
        assertWaits(ask(zoe, next), next, zoe)
    }

    func testAskingNeedsAProof() throws {
        let zoe = visitor(), session = LiveToken.random()
        func ask(_ proof: LiveToken?) -> [Effect] {
            now += LiveProtocol.helloInterval
            return live.receive(.ask(session: session, proof: proof, as: .name("Zoë")), from: zoe, at: now)
        }
        let given = try XCTUnwrap(proof(ask(nil), .prove))
        XCTAssertNotNil(proof(ask(.random()), .prove))
        XCTAssertTrue(live.waiting.isEmpty && live.knocking.isEmpty)
        assertWaits(ask(given), session, zoe, "the door is not a step that has to be taken")
        XCTAssertEqual(live.waiting.count, 1)
    }

    /// A page asks right after it was told that it is at the door.
    func testAskingAndKnockingHaveLimitsOfTheirOwn() throws {
        let zoe = visitor(), session = LiveToken.random()
        let given = try XCTUnwrap(proof(hello(zoe, session), .door))
        let message = VisitorMessage.ask(session: session, proof: given, as: .name("Zoë"))
        assertWaits(live.receive(message, from: zoe, at: now), session, zoe)
        XCTAssertEqual(live.receive(message, from: zoe, at: now), [.send(.slowdown(session: session), to: zoe)])
        XCTAssertEqual(live.receive(message, from: zoe, at: now), [])
    }

    func testTheDoorIsLimitedAndForgets() {
        let first = visitor()
        _ = hello(first)
        for _ in 1..<LiveProtocol.maxKnocking { _ = knockAtOnce(visitor()) }
        XCTAssertEqual(live.knocking.count, LiveProtocol.maxKnocking)
        _ = knockAtOnce(first)
        _ = knockAtOnce(visitor())
        XCTAssertEqual(live.knocking.count, LiveProtocol.maxKnocking)
        XCTAssertTrue(live.knocking.contains { $0.visitor == first }, "the quietest makes room")
        now += LiveProtocol.knockingTimeout - 1
        _ = hello(first)
        _ = live.tick(at: now)
        XCTAssertEqual(live.knocking.map(\.visitor), [first])
    }

    /// Within a second or so, so that nobody times out.
    private func knockAtOnce(_ visitor: Visitor) -> [Effect] {
        let session = LiveToken.random()
        now += 1
        guard let proof = proof(live.receive(.hello(session: session, proof: nil), from: visitor, at: now), .prove)
        else { return [] }
        return live.receive(.hello(session: session, proof: proof), from: visitor, at: now)
    }

    func testStillsAreAnnounced() {
        for shows in [true, false] {
            live.showsStills = shows
            guard case .send(.door(_, _, shows), _) = hello(visitor()).last else { return XCTFail("\(shows)") }
        }
    }

    func testNamesOfViewers() throws {
        let zoe = friend(), peer = try connect(zoe)
        XCTAssertEqual(live.viewers[0].name, "Zoë")
        live.rename(peer, to: "Zoë\nL.")
        XCTAssertEqual(live.viewers[0].name, "Zoë L.")
        try connect(zoe)
        XCTAssertEqual(live.viewers.map(\.name), ["Zoë L."], "kept when they reload")
    }

    // MARK: Accounts

    func testALoginGivesTheirNameToWhoAsks() throws {
        let zoe = visitor(), session = LiveToken.random()
        guard case .verify(let id, login("a"), for: zoe) = ask(zoe, session, as: .discord(login("a"))).last
        else { return XCTFail("not verified") }
        XCTAssertTrue(live.waiting.isEmpty, "nobody to ask about yet")
        let effects = live.verified(id, .init(id: "1", name: "Ada\n L."), at: now)
        guard case .send(.wait(session, _, "Ada L."), to: zoe) = effects.last else { return XCTFail("\(effects)") }
        XCTAssertEqual(live.waiting.map(\.name), ["Ada L."])
        XCTAssertEqual(live.waiting.map(\.account), [LiveAccount(id: "1", name: "Ada L.")])
        XCTAssertEqual(live.verified(id, ada, at: now), [], "only once")

        // After a reload the Mac still knows, and needs no new code.
        let next = LiveToken.random()
        assertWaits(ask(zoe, next, as: .discord(login("b"))), next, zoe)
        XCTAssertEqual(live.waiting.map(\.name), ["Ada L."])
        _ = live.allow(zoe, at: now)
        XCTAssertTrue(live.alwaysAllowed.isEmpty)
        let peer = try connect(zoe)
        live.rename(peer, to: "Bill Gates")
        XCTAssertEqual(live.viewers[0].name, "Ada L.", "a verified name is not theirs to change")
        XCTAssertEqual(live.viewers[0].account?.id, "1")
    }

    func testAFailedLoginAsksAgain() throws {
        let zoe = visitor(), session = LiveToken.random()
        let effects = logIn(zoe, session, as: nil)
        guard case .send(.login(session, let proof), to: zoe) = effects.last else { return XCTFail("\(effects)") }
        XCTAssertTrue(live.waiting.isEmpty)
        now += LiveProtocol.helloInterval
        assertWaits(live.receive(.ask(session: session, proof: proof, as: .name("Zoë")), from: zoe, at: now),
                    session, zoe, "with a typed name instead")
    }

    func testACodeIsRedeemedOnce() throws {
        let zoe = visitor(), session = LiveToken.random(), code = VisitorMessage.Introduction.discord(login("a"))
        guard case .verify(let id, _, _) = ask(zoe, session, as: code).last else { return XCTFail() }
        XCTAssertNil(verification(ask(zoe, session, as: code)), "on its way")
        XCTAssertNil(verification(ask(zoe, session, as: .discord(login("b")))), "one at a time")
        XCTAssertNotNil(proof(live.verified(id, nil, at: now), .login))
        XCTAssertNotNil(proof(ask(zoe, session, as: code), .login), "used")
        XCTAssertNotNil(proof(ask(visitor(), as: code), .login), "used by somebody else")
    }

    private func verification(_ effects: [Effect]) -> LiveProtocol.LoginID? {
        for case .verify(let id, _, _) in effects { return id }
        return nil
    }

    func testALoginNeedsAProofAndIsLimited() {
        let session = LiveToken.random()
        XCTAssertNil(verification(live.receive(
            .ask(session: session, proof: nil, as: .discord(login("x"))), from: visitor(), at: now)))
        let zoe = visitor()
        for _ in 0..<LiveProtocol.maxLoginsPerVisitor { XCTAssertNotNil(proof(logIn(zoe, as: nil), .login)) }
        now += 60
        XCTAssertNil(verification(ask(zoe, as: .discord(login("y")))), "no guessing")
        now += 60
        var count = 0, refused: [Effect] = []
        let people = (0..<20).map { _ in (visitor(), LiveToken.random()) }
        let proofs = people.map { person -> LiveToken? in
            now += 2
            let first = live.receive(.hello(session: person.1, proof: nil), from: person.0, at: now)
            return proof(first, .prove)
        }
        for (index, person) in people.enumerated() {
            let effects = live.receive(.ask(session: person.1, proof: proofs[index],
                                            as: .discord(login("many\(index)"))), from: person.0, at: now)
            if verification(effects) != nil { count += 1 } else { refused += effects }
        }
        XCTAssertEqual(count, Int(LiveProtocol.loginBurst))
        XCTAssertTrue(refused.contains { if case .send(.slowdown, _) = $0 { true } else { false } })
    }

    func testALoginThatTakesTooLong() throws {
        let zoe = visitor()
        let id = try XCTUnwrap(verification(ask(zoe, as: .discord(login("a")))))
        XCTAssertNil(proof(live.tick(at: now + LiveProtocol.loginTimeout - 1), .login))
        XCTAssertNotNil(proof(live.tick(at: now + LiveProtocol.loginTimeout), .login))
        XCTAssertEqual(live.verified(id, ada, at: now), [], "too late")
        now += 60
        let next = try XCTUnwrap(verification(ask(zoe, as: .discord(login("b")))))
        _ = live.stopSharing()
        XCTAssertEqual(live.verified(next, ada, at: now), [])
        XCTAssertTrue(live.waiting.isEmpty)
    }

    func testAlwaysAllowedAccounts() throws {
        let zoe = visitor()
        _ = logIn(zoe, as: ada)
        XCTAssertNotNil(createdPeer(live.allow(zoe, always: true, at: now)))
        XCTAssertEqual(live.alwaysAllowed, ["1": "Ada"])

        // In the next recording with another browser, on the other link, by another name.
        _ = live.recordingStarted()
        live.openRecordingLink()
        let other = visitor(.recording), session = LiveToken.random()
        let renamed = LiveAccount(id: "1", name: "Ada L.")
        let effects = logIn(other, session, as: renamed)
        XCTAssertEqual(effects.first, .renamed(renamed))
        let peer = try XCTUnwrap(createdPeer(effects), "\(effects)")
        _ = try answer(other, session, peer)
        XCTAssertEqual(live.viewers.map(\.name), ["Ada L."])
        XCTAssertNotNil(createdPeer(hello(other)), "a reload needs no login")

        XCTAssertEqual(live.forget("1"), [.closePeer(peer + 1, .timedOut)])
        XCTAssertEqual(live.viewers.count, 1, "forgetting does not disconnect")
        let next = LiveToken.random()
        assertAtDoor(hello(other, next), next, other)
        XCTAssertTrue(live.alwaysAllowed.isEmpty)
    }

    func testTypedNamesCannotBeAllowedForGood() {
        let zoe = visitor()
        _ = ask(zoe, name: "Ada")
        _ = live.allow(zoe, always: true, at: now)
        XCTAssertTrue(live.alwaysAllowed.isEmpty)
    }

    func testABlockedAccountStaysOutWithAnotherBrowser() throws {
        for isKicked in [true, false] {
            setUp()
            let zoe = visitor(), waiting = visitor(.recording), other = visitor(), session = LiveToken.random()
            _ = logIn(zoe, as: ada)
            _ = logIn(waiting, session, as: ada)
            if isKicked {
                _ = live.allow(zoe, always: true, at: now)
                let peer = try connect(zoe)
                XCTAssertEqual(live.kick(zoe).prefix(1), [.closePeer(peer, .kicked)])
                XCTAssertTrue(live.alwaysAllowed.isEmpty)
            } else {
                XCTAssertTrue(live.deny(zoe).contains(.send(.denied(session: session), to: waiting)))
            }
            XCTAssertTrue(live.waiting.isEmpty && live.viewers.isEmpty)
            let next = LiveToken.random()
            XCTAssertEqual(logIn(other, next, as: ada), [.send(.denied(session: next), to: other)])
            XCTAssertEqual(hello(other, next), [.send(.denied(session: next), to: other)])
            _ = live.recordingStarted()
            assertWaits(logIn(other, next, as: ada), next, other)
        }
    }

    // MARK: Kicking

    func testKickBlocksForTheRecording() throws {
        for link in [LiveLink.Kind.permanent, .recording] {
            setUp()
            let zoe = friend(link), session = LiveToken.random()
            let peer = try connect(zoe, session)
            XCTAssertEqual(live.kick(zoe), [.closePeer(peer, .kicked)])
            XCTAssertTrue(live.viewers.isEmpty)
            XCTAssertEqual(hello(zoe, session), [.send(.denied(session: session), to: zoe)])
            let next = LiveToken.random()
            XCTAssertEqual(hello(zoe, next), [.send(.denied(session: next), to: zoe)])

            _ = live.recordingStarted()
            live.openRecordingLink()
            assertWaits(ask(zoe, next), next, zoe, "has to ask again")
        }
    }

    func testAKickIsAboutNobodyElse() throws {
        let zoe = friend(), ben = friend(), eve = friend()
        try connect(zoe)
        try connect(eve)
        let session = LiveToken.random(), bensPeer = try XCTUnwrap(createdPeer(hello(ben, session)))
        _ = live.kick(eve)
        XCTAssertEqual(live.viewers.map(\.visitor), [zoe, ben])
        XCTAssertEqual(try answer(ben, session, bensPeer), [])
        assertAtDoor(hello(visitor(.recording), session), session, live.knocking.last!.visitor)
    }

    /// The row in the menu may be about a connection that a reload has just replaced.
    func testKickCountsForTheVisitorNotTheConnection() throws {
        for link in [LiveLink.Kind.permanent, .recording] {
            setUp()
            let zoe = friend(link)
            let old = try connect(zoe), new = try XCTUnwrap(createdPeer(hello(zoe)))
            XCTAssertEqual(live.kick(zoe), [.closePeer(old, .kicked), .closePeer(new, .kicked)])
            _ = live.kick(zoe)
            XCTAssertNil(createdPeer(hello(zoe)), "\(link)")

            let ben = friend(link)
            live.peerGone(try connect(ben))
            _ = live.kick(ben)
            XCTAssertNil(createdPeer(hello(ben)), "\(link): gone for the moment")
        }
    }

    // MARK: Limit

    func testViewerLimit() throws {
        live.viewerLimit = 2
        let ada = friend(), second = friend(), ben = friend(), session = LiveToken.random()
        try connect(ada)
        let secondPeer = try connect(second)
        XCTAssertEqual(hello(ben, session), [.send(.full(session: session), to: ben)])
        try connect(ada)
        XCTAssertEqual(live.viewers.count, 2, "a reload needs no second place")

        live.peerGone(secondPeer)
        XCTAssertNotNil(createdPeer(hello(ben, session)), "the same session gets in later")
        live.viewerLimit = 1
        XCTAssertEqual(live.viewers.count, 2, "a lower limit disconnects nobody")
    }

    /// The user sees nobody, so nobody may be turned away.
    func testOffersNobodyAnswersTakeNoPlace() throws {
        let people = (0..<50).map { _ in friend() }, zoe = friend(), late = friend()
        live.viewerLimit = 1
        for person in people { _ = hello(person) }
        XCTAssertEqual(live.viewers.count, LiveProtocol.maxConnecting)
        try connect(zoe)
        let session = LiveToken.random()
        XCTAssertEqual(hello(late, session), [.send(.full(session: session), to: late)])
    }

    func testTheLastPlaceGoesToWhoConnectsFirst() throws {
        let people = (0..<3).map { _ in (friend(), LiveToken.random()) }
        live.viewerLimit = 1
        let peers = try people.map { try XCTUnwrap(createdPeer(hello($0, $1))) }
        let nonces = try peers.map { try XCTUnwrap(nonce(live.offerReady($0, sdp: "offer", at: now))) }
        for index in 0..<2 {
            XCTAssertEqual(live.receive(.answer(session: people[index].1, nonce: nonces[index], sdp: "a"),
                                        from: people[index].0, at: now), [.acceptAnswer(peers[index], sdp: "a")])
        }
        XCTAssertEqual(live.peerConnected(peers[1], at: now), [])
        XCTAssertEqual(live.peerConnected(peers[0], at: now), [.closePeer(peers[0], .full)])
        XCTAssertEqual(live.receive(.answer(session: people[2].1, nonce: nonces[2], sdp: "a"),
                                    from: people[2].0, at: now),
                       [.closePeer(peers[2], .timedOut), .send(.full(session: people[2].1), to: people[2].0)])
        XCTAssertEqual(live.viewers.map(\.peer), [peers[1]])
    }

    func testApprovalWhileFullIsKept() throws {
        live.viewerLimit = 1
        let peer = try connect(friend())
        let ada = visitor(), session = LiveToken.random()
        assertWaits(ask(ada, session), session, ada)
        XCTAssertEqual(live.allow(ada, at: now), [.send(.full(session: session), to: ada)])
        live.peerGone(peer)
        XCTAssertNotNil(createdPeer(hello(ada, session)))
    }

    func testWaitingListIsLimitedAndExpires() {
        for _ in 0..<LiveProtocol.maxWaiting {
            now += 2  // replies are paced
            _ = ask(visitor())
        }
        let ada = visitor(), session = LiveToken.random()
        XCTAssertEqual(ask(ada, session), [.send(.full(session: session), to: ada)])
        XCTAssertEqual(live.waiting.count, LiveProtocol.maxWaiting)

        let first = live.waiting[0].visitor
        _ = hello(first)
        XCTAssertEqual(live.waiting.count, LiveProtocol.maxWaiting, "still the same visitor")
        now += LiveProtocol.waitingTimeout - 1
        _ = live.tick(at: now)
        XCTAssertEqual(live.waiting.map(\.visitor), [first], "the others stopped asking")
    }

    // MARK: Ending

    func testStopSharing() throws {
        let ada = visitor()
        _ = logIn(ada, as: self.ada)
        _ = live.allow(ada, always: true, at: now)
        let one = try connect(ada), other = friend(), two = try connect(other)
        _ = ask(visitor())
        _ = hello(visitor())
        XCTAssertEqual(live.stopSharing(), [.closePeer(one, .ended), .closePeer(two, .ended)])
        XCTAssertTrue(live.viewers.isEmpty && live.waiting.isEmpty && live.knocking.isEmpty)
        XCTAssertEqual(hello(ada), [])
        XCTAssertEqual(hello(other), [])

        live.openRecordingLink()
        XCTAssertNil(createdPeer(hello(other)), "a new link, so they have to ask again")
        XCTAssertNotNil(proof(ask(other), .wait))
        XCTAssertEqual(hello(ada), [], "the permanent link stays off for this recording")
        _ = live.recordingStarted()
        XCTAssertNotNil(createdPeer(logIn(ada, as: self.ada)), "and their account is on the list for the next")
    }

    func testRecordingEndClosesEverything() throws {
        let peer = try connect(friend())
        XCTAssertEqual(live.recordingEnded(), [.closePeer(peer, .ended)])
        XCTAssertEqual(hello(visitor(.recording)), [])
        XCTAssertEqual(live.recordingStarted(), [.sendHint(.permanent)])
        XCTAssertEqual(hello(visitor(.recording)), [], "the link was for the last recording")
    }

    func testResetClosesThePermanentLink() throws {
        let ada = friend(.permanent), account = visitor()
        let peer = try connect(ada), other = try connect(friend())
        _ = logIn(account, as: self.ada)
        _ = live.allow(account, always: true, at: now).map { effect in
            if case .createPeer(let peer, _) = effect { live.peerGone(peer) }
        }
        _ = ask(visitor())
        _ = hello(visitor())
        XCTAssertEqual(live.permanentLinkReset(), [.closePeer(peer, .ended)])
        XCTAssertTrue(live.knocking.isEmpty && live.waiting.isEmpty)
        XCTAssertEqual(live.alwaysAllowed, ["1": "Ada"])
        XCTAssertEqual(live.viewers.map(\.peer), [other])
        XCTAssertNil(createdPeer(hello(ada)))
    }

    // MARK: Repeats, replays and timeouts

    func testRepeatedHelloResendsTheReply() throws {
        let ada = friend(), session = LiveToken.random()
        let peer = try XCTUnwrap(createdPeer(hello(ada, session)))
        XCTAssertEqual(hello(ada, session), [], "the offer is not ready yet")
        let offer = live.offerReady(peer, sdp: "offer", at: now)
        XCTAssertNotNil(nonce(offer))
        XCTAssertEqual(live.offerReady(peer, sdp: "offer", at: now), [], "only once")
        XCTAssertEqual(hello(ada, session), offer)
        XCTAssertEqual(hello(ada, session), offer)
        XCTAssertEqual(live.viewers.count, 1)

        let waiting = visitor()
        assertAtDoor(hello(waiting, session), session, waiting)
        assertAtDoor(hello(waiting, session), session, waiting)
        XCTAssertEqual(live.knocking.count, 1)
        assertWaits(ask(waiting, session), session, waiting)
        assertWaits(ask(waiting, session), session, waiting)
        XCTAssertEqual(live.waiting.count, 1)
    }

    func testAReloadReplacesTheOldPeerOnceItIsConnected() throws {
        let ada = friend(), session = LiveToken.random()
        let peer = try connect(ada)
        XCTAssertEqual(hello(ada, session), [.createPeer(peer + 1, for: ada)])
        XCTAssertEqual(live.viewers.filter { $0.connectedSince != nil }.map(\.peer), [peer])
        XCTAssertEqual(try answer(ada, session, peer + 1), [.closePeer(peer, .replaced)])
        XCTAssertEqual(live.viewers.map(\.peer), [peer + 1])
    }

    /// Two tabs of one browser that say hello at the same time.
    func testOneVisitorIsNeverConnectedTwice() throws {
        live.viewerLimit = 1
        let ada = friend(), sessions = [LiveToken.random(), .random()]
        let peers = try sessions.map { try XCTUnwrap(createdPeer(hello(ada, $0))) }
        let nonce = try XCTUnwrap(nonce(live.offerReady(peers[0], sdp: "offer", at: now)))
        _ = live.receive(.answer(session: sessions[0], nonce: nonce, sdp: "a"), from: ada, at: now)
        XCTAssertEqual(try answer(ada, sessions[1], peers[1]), [.closePeer(peers[0], .replaced)])
        XCTAssertEqual(live.peerConnected(peers[0], at: now), [], "too late, it is closed")
        XCTAssertEqual(live.viewers.map(\.peer), [peers[1]])
    }

    /// Whoever has the link can store hellos and send them again, now or in a later recording.
    func testOldHellosDisturbNobodyWhoIsWatching() throws {
        let ada = friend(.permanent), stored = (0..<40).map { _ in LiveToken.random() }
        let peer = try connect(ada)
        for session in stored {
            for effect in greet(ada, session) {
                switch effect {
                case .closePeer(let closed, let reason):
                    XCTAssertTrue(closed != peer && reason == .timedOut, "\(effect)")
                default: break
                }
            }
            _ = live.tick(at: now)
            XCTAssertEqual(live.viewers.filter { $0.connectedSince != nil }.map(\.peer), [peer])
        }
        XCTAssertLessThanOrEqual(live.viewers.count, 1 + LiveProtocol.maxConnectingPerVisitor)
        // And their own reload gets through at once.
        let next = LiveToken.random()
        let nextPeer = try XCTUnwrap(createdPeer(hello(ada, next)))
        XCTAssertTrue(try answer(ada, next, nextPeer).contains(.closePeer(peer, .replaced)))
    }

    func testOldHellosDisturbNobodyWhoIsWaiting() throws {
        let ada = visitor(), old = LiveToken.random(), new = LiveToken.random()
        let oldProof = try XCTUnwrap(proof(greet(ada, old), .prove))
        XCTAssertTrue(live.waiting.isEmpty, "nobody is asked to let in a replay")
        func ask(_ session: LiveToken, _ proof: LiveToken?) -> [Effect] {
            now += LiveProtocol.helloInterval
            return live.receive(.ask(session: session, proof: proof, as: .name("Zoë")), from: ada, at: now)
        }
        assertAtDoor(greet(ada, old, proof: oldProof), old, ada)
        let waits = ask(old, oldProof)
        assertWaits(waits, old, ada)

        // The page was reloaded. Its first hello of all is worth nothing by now.
        assertWaits(hello(ada, new), new, ada)
        XCTAssertNotNil(proof(greet(ada, old), .prove))
        for proof in [oldProof, proof(waits, .wait)] {
            XCTAssertEqual(greet(ada, old, proof: proof), [])
            XCTAssertEqual(ask(old, proof), [])
        }
        XCTAssertEqual(live.allow(ada, at: now), [.createPeer(1, for: ada)])
        XCTAssertEqual(live.offerReady(1, sdp: "offer", at: now).first.map {
            if case .send(.offer(new, _, _, _), to: ada) = $0 { true } else { false }
        }, true, "the offer is for the page that is open")
    }

    func testAProofIsForOneSessionAndForAWhile() throws {
        let ada = visitor(), session = LiveToken.random()
        let good = try XCTUnwrap(proof(greet(ada, session), .prove))
        XCTAssertNotNil(proof(greet(ada, .random(), proof: good), .prove), "another session")
        XCTAssertNotNil(proof(greet(visitor(), session, proof: good), .prove), "somebody else")
        XCTAssertNotNil(proof(greet(ada, session, proof: .random()), .prove), "made up")
        assertAtDoor(greet(ada, session, proof: good), session, ada)
        now += LiveProtocol.waitingTimeout
        _ = live.tick(at: now)
        XCTAssertNotNil(proof(greet(ada, session, proof: good), .prove), "too old")
        let next = try XCTUnwrap(proof(greet(ada, session), .prove))
        _ = live.recordingStarted()
        XCTAssertNotNil(proof(greet(ada, session, proof: next), .prove), "from the last recording")
        XCTAssertTrue(live.knocking.isEmpty)
    }

    func testAnswerCountsOnceAndOnlyForItsOffer() throws {
        let ada = friend(), session = LiveToken.random()
        let peer = try XCTUnwrap(createdPeer(hello(ada, session)))
        func answer(_ nonce: LiveToken, _ session: LiveToken, from visitor: Visitor) -> [Effect] {
            live.receive(.answer(session: session, nonce: nonce, sdp: "answer"), from: visitor,
                         at: now)
        }
        XCTAssertEqual(answer(.random(), session, from: ada), [], "before the offer")
        let nonce = try XCTUnwrap(nonce(live.offerReady(peer, sdp: "offer", at: now)))
        XCTAssertEqual(answer(.random(), session, from: ada), [], "another nonce")
        XCTAssertEqual(answer(nonce, .random(), from: ada), [], "another session")
        XCTAssertEqual(answer(nonce, session, from: visitor(.recording)), [], "somebody else")
        XCTAssertEqual(answer(nonce, session, from: Visitor(link: .permanent, key: ada.key)), [],
                       "through the other link")
        XCTAssertEqual(answer(nonce, session, from: ada), [.acceptAnswer(peer, sdp: "answer")])
        XCTAssertEqual(answer(nonce, session, from: ada), [], "a replay")

        // After a reload the old answer is worthless.
        let next = LiveToken.random()
        let nextPeer = try XCTUnwrap(createdPeer(hello(ada, next)))
        _ = live.offerReady(nextPeer, sdp: "offer", at: now)
        XCTAssertEqual(answer(nonce, session, from: ada), [])
        XCTAssertEqual(answer(nonce, next, from: ada), [])
    }

    func testUnconnectedPeerFreesItsPlace() throws {
        let ada = friend(), ben = friend(), session = LiveToken.random()
        live.viewerLimit = 1
        let peer = try XCTUnwrap(createdPeer(hello(ada, session)))
        now += 5
        _ = live.offerReady(peer, sdp: "offer", at: now)
        XCTAssertEqual(live.tick(at: now + 14.9), [])
        XCTAssertEqual(live.tick(at: now + 15), [.closePeer(peer, .timedOut)])
        now += 15
        let again = try XCTUnwrap(createdPeer(hello(ada, session)), "the page may still be asking")
        let nonce = try XCTUnwrap(nonce(live.offerReady(again, sdp: "offer", at: now)))
        _ = live.receive(.answer(session: session, nonce: nonce, sdp: "answer"), from: ada, at: now)
        XCTAssertEqual(live.tick(at: now + 19.9), [])
        XCTAssertEqual(live.tick(at: now + 20), [.closePeer(again, .timedOut)])
        try connect(ben)
        XCTAssertEqual(live.tick(at: now + 1000), [], "connected ones stay")
    }

    // MARK: Floods

    func testOneVisitorCannotFlood() {
        let ada = visitor()
        var effects: [Effect] = []
        let session = LiveToken.random()
        for step in 0..<1000 {
            effects += live.receive(.hello(session: session, proof: nil), from: ada,
                                    at: now + Double(step) * 0.001)
        }
        XCTAssertEqual(effects.count, 2, "one request for a proof, one slowdown")
        effects = []
        admit(ada)
        now += 100
        for step in 0..<1000 {
            effects += live.receive(.hello(session: .random(), proof: nil), from: ada,
                                    at: now + Double(step) * 0.001)
        }
        XCTAssertEqual(effects.filter { createdPeer([$0]) != nil }.count, LiveProtocol.maxConnectingPerVisitor)
        XCTAssertLessThanOrEqual(effects.count, 3 + Int(LiveProtocol.replyBurst) + 1)
    }

    func testAThousandVisitorsStayWithinTheLimits() {
        for link in [LiveLink.Kind.permanent, .recording] {
            setUp()
            var replies = 0, peers = 0
            for step in 0..<1000 {
                for effect in live.receive(.hello(session: .random(), proof: nil),
                                           from: visitor(link), at: now + Double(step) * 0.002) {
                    switch effect {
                    case .send: replies += 1
                    case .createPeer: peers += 1
                    default: XCTFail("unexpected \(effect)")
                    }
                }
            }
            XCTAssertLessThanOrEqual(replies, Int(LiveProtocol.replyBurst) + 2, "\(link)")
            XCTAssertEqual(live.waiting.count + live.knocking.count, 0)
            XCTAssertEqual(peers, 0)
        }
    }

    /// 2000 strangers within one second fill the table that limits hellos.
    func testKnownVisitorsGetThroughAFlood() throws {
        let ada = visitor()
        admit(ada)
        now += 10
        for _ in 0..<2000 {
            _ = live.receive(.hello(session: .random(), proof: nil), from: visitor(), at: now)
        }
        XCTAssertNotNil(createdPeer(live.receive(.hello(session: .random(), proof: nil),
                                                 from: ada, at: now)))
    }

    // MARK: Messages

    func testParsesMessages() throws {
        let session = LiveToken.random(), nonce = LiveToken.random()
        func parse(_ json: String) -> VisitorMessage? { VisitorMessage(json: Data(json.utf8)) }
        XCTAssertEqual(parse(#"{"t":"hello","sid":"\#(session.text)","name":" A\u202e\nB ","v":1}   "#),
                       .hello(session: session, proof: nil))
        XCTAssertEqual(parse(#"{"t":"hello","sid":"\#(session.text)","hn":"\#(nonce.text)"}"#),
                       .hello(session: session, proof: nonce))
        let ask = #"{"t":"ask","sid":"\#(session.text)","hn":"\#(nonce.text)","#
        XCTAssertEqual(parse(ask + #""name":" A\u202e\nB "}"#),
                       .ask(session: session, proof: nonce, as: .name("A B")))
        XCTAssertEqual(parse(ask + #""name":""}"#), .ask(session: session, proof: nonce, as: .name("")))
        XCTAssertEqual(parse(ask + #""name":"A","discord":{"code":"a-B_9","salt":"s"}}"#),
                       .ask(session: session, proof: nonce, as: .discord(LiveLogin(code: "a-B_9", salt: "s")!)))
        XCTAssertEqual(
            parse(#"{"t":"answer","sid":"\#(session.text)","hn":"\#(nonce.text)","sdp":"v=0"}"#),
            .answer(session: session, nonce: nonce, sdp: "v=0"))
        for bad in [ask + #""v":1}"#, ask + #""discord":{"code":"a"}}"#, ask + #""discord":{"code":"","salt":"s"}}"#,
                    ask + #""discord":{"code":"a&b=c","salt":"s"}}"#,
                    ask + #""discord":{"code":""# + String(repeating: "a", count: 257) + #"","salt":"s"}}"#] {
            XCTAssertNil(parse(bad), String(bad.suffix(40)))
        }
        for bad in ["", "[]", "{}", #"{"t":"hello"}"#, #"{"t":"hello","sid":"short"}"#,
                    #"{"t":"offer","sid":"\#(session.text)"}"#,
                    #"{"t":"answer","sid":"\#(session.text)","sdp":"v=0"}"#,
                    #"{"t":"answer","sid":"\#(session.text)","hn":"\#(nonce.text)","sdp":""#
                        + String(repeating: "a", count: 16 * 1024 + 1) + #""}"#] {
            XCTAssertNil(parse(bad), String(bad.prefix(60)))
        }
    }

    func testWritesMessages() throws {
        let session = LiveToken.random(), nonce = LiveToken.random()
        func fields(_ message: HostMessage) throws -> NSDictionary {
            try XCTUnwrap(JSONSerialization.jsonObject(with: message.json()) as? NSDictionary)
        }
        XCTAssertEqual(try fields(.wait(session: session, proof: nonce, name: nil)),
                       ["t": "wait", "sid": session.text, "hn": nonce.text])
        XCTAssertEqual(try fields(.wait(session: session, proof: nonce, name: "Ada")),
                       ["t": "wait", "sid": session.text, "hn": nonce.text, "name": "Ada"])
        XCTAssertEqual(try fields(.login(session: session, proof: nonce)),
                       ["t": "login", "sid": session.text, "hn": nonce.text])
        XCTAssertEqual(try fields(.door(session: session, proof: nonce, stills: false)),
                       ["t": "door", "sid": session.text, "hn": nonce.text, "stills": false])
        let still = LiveStill(width: 3024, height: 1964, pixels: Data([0xfb, 0xff, 0x00]))
        XCTAssertEqual(try fields(.still(session: session, number: 7, still)),
                       ["t": "still", "sid": session.text, "n": 7, "w": 3024, "h": 1964, "p": "-_8A"])
        XCTAssertEqual(try fields(.prove(session: session, proof: nonce)),
                       ["t": "prove", "sid": session.text, "hn": nonce.text])
        XCTAssertEqual(try fields(.offer(session: session, nonce: nonce, sdp: "v=0", ice: [])),
                       ["t": "offer", "sid": session.text, "hn": nonce.text, "sdp": "v=0"])
        let server = LiveICEServer(urls: "turn:example.org:3478", username: "u", credential: "c")
        XCTAssertEqual(
            try fields(.offer(session: session, nonce: nonce, sdp: "v=0", ice: [server])),
            ["t": "offer", "sid": session.text, "hn": nonce.text, "sdp": "v=0",
             "ice": [["urls": "turn:example.org:3478", "username": "u", "credential": "c"]]])
    }

    func testNamesAreCleaned() {
        XCTAssertEqual(VisitorName.cleaned("  Ada \t Lovelace\u{0} "), "Ada Lovelace")
        XCTAssertEqual(VisitorName.cleaned("\u{202E}evil\u{2066}"), "evil")
        XCTAssertEqual(VisitorName.cleaned("👩‍💻 Zoë"), "👩‍💻 Zoë")
        XCTAssertEqual(VisitorName.cleaned("\u{200D}\u{200B}\u{3164}\u{301}"), "", "nothing to see")
        XCTAssertEqual(VisitorName.cleaned(String(repeating: "a", count: 100)).count, 40)
        let stacked = "ab" + String(repeating: "\u{301}", count: 5000)
        XCTAssertEqual(VisitorName.cleaned(stacked), "a")
    }
}
