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

    /// Far enough from the last hello not to be rate limited. As a page does, it answers
    /// if the Mac wants a proof.
    private func hello(_ visitor: Visitor, _ session: LiveToken = .random(),
                       name: String = "Zoë") -> [Effect] {
        let effects = greet(visitor, session, name: name)
        guard let proof = proof(effects, .prove) else { return effects }
        return greet(visitor, session, name: name, proof: proof)
    }

    /// One hello as it is, or somebody else's sent again.
    private func greet(_ visitor: Visitor, _ session: LiveToken, name: String = "Zoë",
                       proof: LiveToken? = nil) -> [Effect] {
        now += LiveProtocol.helloInterval
        return live.receive(.hello(session: session, name: name, proof: proof), from: visitor, at: now)
    }

    private enum Reply { case prove, wait }
    private func proof(_ effects: [Effect], _ reply: Reply) -> LiveToken? {
        for case .send(let message, _) in effects {
            switch (message, reply) {
            case (.prove(_, let proof), .prove), (.wait(_, let proof), .wait): return proof
            default: break
            }
        }
        return nil
    }

    /// Told to wait, whatever the proof.
    private func assertWaits(_ effects: [Effect], _ session: LiveToken, _ visitor: Visitor, _ message: String = "",
                             line: UInt = #line) {
        guard case .send(.wait(session, _), to: visitor) = effects.last else {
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

    private func remember(_ visitor: Visitor) {
        _ = hello(visitor)
        for case .createPeer(let peer, _) in live.allow(visitor, at: now) { live.peerGone(peer) }
        XCTAssertNotNil(live.remembered[visitor.key])
    }

    // MARK: Approval

    func testPermanentLinkNeedsApproval() {
        let ada = visitor(), session = LiveToken.random()
        assertWaits(hello(ada, session), session, ada)
        XCTAssertEqual(live.waiting.map(\.name), ["Zoë"])
        XCTAssertTrue(live.viewers.isEmpty)

        XCTAssertEqual(live.allow(ada, at: now), [.createPeer(1, for: ada)])
        XCTAssertTrue(live.waiting.isEmpty)
        XCTAssertEqual(live.remembered, [ada.key: "Zoë"])
        XCTAssertEqual(live.allow(ada, at: now), [], "a second click does nothing")
    }

    func testDenyLastsForTheRecording() {
        let ada = visitor(), session = LiveToken.random()
        _ = hello(ada, session)
        XCTAssertEqual(live.deny(ada), [.send(.denied(session: session), to: ada)])
        XCTAssertEqual(hello(ada, session), [.send(.denied(session: session), to: ada)],
                       "the reply may have been lost")
        let next = LiveToken.random()
        XCTAssertEqual(hello(ada, next), [.send(.denied(session: next), to: ada)])
        XCTAssertTrue(live.waiting.isEmpty)

        _ = live.recordingStarted()
        assertWaits(hello(ada, next), next, ada)
    }

    func testRememberedVisitorComesBackInALaterRecording() throws {
        let ada = visitor()
        remember(ada)
        XCTAssertEqual(live.recordingEnded(), [])
        XCTAssertEqual(hello(ada), [], "not recording")
        XCTAssertEqual(live.recordingStarted(), [.sendHint(.permanent)])
        try connect(ada)

        XCTAssertEqual(live.forget(ada.key), [])
        XCTAssertEqual(live.viewers.count, 1, "forgetting does not disconnect")
        let session = LiveToken.random()
        let effects = hello(ada, session)
        XCTAssertEqual(effects.first, .closePeer(2, .replaced))
        assertWaits(effects, session, ada)
    }

    func testRememberedNamesFollowTheVisitor() throws {
        let ada = visitor()
        remember(ada)
        let session = LiveToken.random()
        let peer = try XCTUnwrap(createdPeer(hello(ada, session, name: "Ada")))
        XCTAssertEqual(live.remembered[ada.key], "Zoë", "it may be an old hello")
        XCTAssertEqual(try answer(ada, session, peer), [.renamed(ada.key, "Ada")])
        XCTAssertEqual(live.remembered[ada.key], "Ada")
        XCTAssertEqual(live.rename(live.viewers[0].peer, to: "Ada\nL."), [.renamed(ada.key, "Ada L.")])
        XCTAssertEqual(live.remembered[ada.key], "Ada L.")
        XCTAssertEqual(live.viewers[0].name, "Ada L.")

        // Nobody loses their name by leaving the field empty.
        let next = LiveToken.random()
        let nextPeer = try XCTUnwrap(createdPeer(hello(ada, next, name: "")))
        XCTAssertEqual(try answer(ada, next, nextPeer), [.closePeer(peer, .replaced)])
        XCTAssertEqual(live.viewers.map(\.name), ["Ada L."])
    }

    func testRecordingLinkNeedsNoApproval() throws {
        try connect(visitor(.recording))
        XCTAssertTrue(live.remembered.isEmpty)
        XCTAssertTrue(live.waiting.isEmpty)
    }

    // MARK: Kicking

    func testKickBlocksForTheRecordingAndForgets() throws {
        let ada = visitor()
        remember(ada)
        let session = LiveToken.random()
        let peer = try connect(ada, session)
        XCTAssertEqual(live.kick(ada), [.closePeer(peer, .kicked)])
        XCTAssertTrue(live.viewers.isEmpty)
        XCTAssertNil(live.remembered[ada.key])
        XCTAssertEqual(hello(ada, session), [.send(.denied(session: session), to: ada)])
        let next = LiveToken.random()
        XCTAssertEqual(hello(ada, next), [.send(.denied(session: next), to: ada)])

        _ = live.recordingStarted()
        assertWaits(hello(ada, next), next, ada, "needs approval again")
    }

    func testFirstKickGuardsTheRecordingLink() throws {
        let ada = visitor(.recording), ben = visitor(.recording), eve = visitor(.recording)
        let evesOther = visitor(.recording)
        try connect(ada)
        let evesPeer = try connect(eve)
        live.peerGone(try connect(evesOther))
        let session = LiveToken.random()
        let bensPeer = try XCTUnwrap(createdPeer(hello(ben, session)))
        let nonce = try XCTUnwrap(nonce(live.offerReady(bensPeer, sdp: "offer", at: now)))
        XCTAssertEqual(live.kick(eve), [.closePeer(evesPeer, .kicked), .closePeer(bensPeer, .timedOut)])
        XCTAssertEqual(live.viewers.map(\.visitor), [ada], "who is watching stays")
        XCTAssertEqual(live.receive(.answer(session: session, nonce: nonce, sdp: "a"), from: ben, at: now), [],
                       "an offer from before the kick is void")

        // Whoever is watching may reload, also after leaving. Whoever was not has to ask.
        live.peerGone(try connect(ada))
        try connect(ada)
        XCTAssertEqual(live.viewers.count, 1)
        assertWaits(hello(ben, session), session, ben)
        let other = LiveToken.random()
        assertWaits(hello(evesOther, other), other, evesOther, "had left before the kick")
        let denied = LiveToken.random()
        XCTAssertEqual(hello(eve, denied), [.send(.denied(session: denied), to: eve)])

        // Approval counts for this recording and is not remembered.
        XCTAssertNotNil(createdPeer(live.allow(ben, at: now)))
        XCTAssertNotNil(createdPeer(hello(ben)))
        XCTAssertTrue(live.remembered.isEmpty)

        // Opening the open link again must not lift the guard. A new link has none.
        live.openRecordingLink()
        XCTAssertNil(createdPeer(hello(visitor(.recording))))
        _ = live.stopSharing()
        live.openRecordingLink()
        XCTAssertNotNil(createdPeer(hello(visitor(.recording))))
    }

    func testKickOnThePermanentLinkLeavesTheOtherOneOpen() throws {
        let ada = visitor()
        remember(ada)
        try connect(ada)
        _ = live.kick(ada)
        try connect(visitor(.recording))
    }

    /// The row in the menu may be about a connection that a reload has just replaced.
    func testKickCountsForTheVisitorNotTheConnection() throws {
        for link in [LiveLink.Kind.permanent, .recording] {
            setUp()
            let ada = visitor(link)
            if link == .permanent { remember(ada) }
            let old = try connect(ada), new = try XCTUnwrap(createdPeer(hello(ada)))
            XCTAssertEqual(live.kick(ada), [.closePeer(old, .kicked), .closePeer(new, .kicked)])
            _ = live.kick(ada)
            XCTAssertNil(createdPeer(hello(ada)), "\(link)")

            let ben = visitor(link)
            _ = hello(ben)
            _ = live.allow(ben, at: now)
            live.peerGone(try connect(ben))
            _ = live.kick(ben)
            XCTAssertNil(createdPeer(hello(ben)), "\(link): gone for the moment")
        }
    }

    // MARK: Limit

    func testViewerLimit() throws {
        live.viewerLimit = 2
        let ada = visitor(.recording)
        try connect(ada)
        let second = try connect(visitor(.recording))
        let ben = visitor(.recording), session = LiveToken.random()
        XCTAssertEqual(hello(ben, session), [.send(.full(session: session), to: ben)])
        try connect(ada)
        XCTAssertEqual(live.viewers.count, 2, "a reload needs no second place")

        live.peerGone(second)
        XCTAssertNotNil(createdPeer(hello(ben, session)), "the same session gets in later")
        live.viewerLimit = 1
        XCTAssertEqual(live.viewers.count, 2, "a lower limit disconnects nobody")
    }

    /// The user sees nobody, so nobody may be turned away.
    func testOffersNobodyAnswersTakeNoPlace() throws {
        live.viewerLimit = 1
        for _ in 0..<50 { _ = hello(visitor(.recording)) }
        XCTAssertEqual(live.viewers.count, LiveProtocol.maxConnecting)
        try connect(visitor(.recording))
        let late = visitor(.recording), session = LiveToken.random()
        XCTAssertEqual(hello(late, session), [.send(.full(session: session), to: late)])
    }

    func testTheLastPlaceGoesToWhoConnectsFirst() throws {
        live.viewerLimit = 1
        let people = (0..<3).map { _ in (visitor(.recording), LiveToken.random()) }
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
        let peer = try connect(visitor(.recording))
        let ada = visitor(), session = LiveToken.random()
        assertWaits(hello(ada, session), session, ada)
        XCTAssertEqual(live.allow(ada, at: now), [.send(.full(session: session), to: ada)])
        live.peerGone(peer)
        XCTAssertNotNil(createdPeer(hello(ada, session)))
    }

    func testWaitingListIsLimitedAndExpires() {
        for _ in 0..<LiveProtocol.maxWaiting {
            now += 2  // replies are paced
            _ = hello(visitor())
        }
        let ada = visitor(), session = LiveToken.random()
        XCTAssertEqual(hello(ada, session), [.send(.full(session: session), to: ada)])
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
        remember(ada)
        let one = try connect(ada), two = try connect(visitor(.recording))
        _ = hello(visitor())
        XCTAssertEqual(live.stopSharing(), [.closePeer(one, .ended), .closePeer(two, .ended)])
        XCTAssertTrue(live.viewers.isEmpty && live.waiting.isEmpty)
        XCTAssertEqual(hello(ada), [])
        XCTAssertEqual(hello(visitor(.recording)), [])

        live.openRecordingLink()
        XCTAssertNotNil(createdPeer(hello(visitor(.recording))))
        XCTAssertEqual(hello(ada), [], "the permanent link stays off for this recording")
        _ = live.recordingStarted()
        XCTAssertNotNil(createdPeer(hello(ada)), "and still remembers them for the next")
    }

    func testRecordingEndClosesEverything() throws {
        let peer = try connect(visitor(.recording))
        XCTAssertEqual(live.recordingEnded(), [.closePeer(peer, .ended)])
        XCTAssertEqual(hello(visitor(.recording)), [])
        XCTAssertEqual(live.recordingStarted(), [.sendHint(.permanent)])
        XCTAssertEqual(hello(visitor(.recording)), [], "the link was for the last recording")
    }

    func testResetForgetsEveryoneOnThePermanentLink() throws {
        let ada = visitor()
        remember(ada)
        let peer = try connect(ada), other = try connect(visitor(.recording))
        _ = hello(visitor())
        XCTAssertEqual(live.permanentLinkReset(), [.closePeer(peer, .ended)])
        XCTAssertTrue(live.remembered.isEmpty && live.waiting.isEmpty)
        XCTAssertEqual(live.viewers.map(\.peer), [other])
        XCTAssertNil(createdPeer(hello(ada)))
    }

    // MARK: Repeats, replays and timeouts

    func testRepeatedHelloResendsTheReply() throws {
        let ada = visitor(.recording), session = LiveToken.random()
        let peer = try XCTUnwrap(createdPeer(hello(ada, session)))
        XCTAssertEqual(hello(ada, session), [], "the offer is not ready yet")
        let offer = live.offerReady(peer, sdp: "offer", at: now)
        XCTAssertNotNil(nonce(offer))
        XCTAssertEqual(live.offerReady(peer, sdp: "offer", at: now), [], "only once")
        XCTAssertEqual(hello(ada, session), offer)
        XCTAssertEqual(hello(ada, session), offer)
        XCTAssertEqual(live.viewers.count, 1)

        let waiting = visitor()
        assertWaits(hello(waiting, session), session, waiting)
        assertWaits(hello(waiting, session), session, waiting)
        XCTAssertEqual(live.waiting.count, 1)
    }

    func testAReloadReplacesTheOldPeerOnceItIsConnected() throws {
        let ada = visitor(.recording), session = LiveToken.random()
        let peer = try connect(ada)
        XCTAssertEqual(hello(ada, session), [.createPeer(peer + 1, for: ada)])
        XCTAssertEqual(live.viewers.filter { $0.connectedSince != nil }.map(\.peer), [peer])
        XCTAssertEqual(try answer(ada, session, peer + 1), [.closePeer(peer, .replaced)])
        XCTAssertEqual(live.viewers.map(\.peer), [peer + 1])
    }

    /// Two tabs of one browser that say hello at the same time.
    func testOneVisitorIsNeverConnectedTwice() throws {
        live.viewerLimit = 1
        let ada = visitor(.recording), sessions = [LiveToken.random(), .random()]
        let peers = try sessions.map { try XCTUnwrap(createdPeer(hello(ada, $0))) }
        let nonce = try XCTUnwrap(nonce(live.offerReady(peers[0], sdp: "offer", at: now)))
        _ = live.receive(.answer(session: sessions[0], nonce: nonce, sdp: "a"), from: ada, at: now)
        XCTAssertEqual(try answer(ada, sessions[1], peers[1]), [.closePeer(peers[0], .replaced)])
        XCTAssertEqual(live.peerConnected(peers[0], at: now), [], "too late, it is closed")
        XCTAssertEqual(live.viewers.map(\.peer), [peers[1]])
    }

    /// Whoever has the link can store hellos and send them again, now or in a later recording.
    func testOldHellosDisturbNobodyWhoIsWatching() throws {
        let ada = visitor(), stored = (0..<40).map { _ in LiveToken.random() }
        remember(ada)
        _ = live.recordingStarted()
        let peer = try connect(ada)
        for session in stored {
            for effect in greet(ada, session, name: "Old") {
                switch effect {
                case .closePeer(let closed, let reason):
                    XCTAssertTrue(closed != peer && reason == .timedOut, "\(effect)")
                default: break
                }
            }
            _ = live.tick(at: now)
            XCTAssertEqual(live.viewers.filter { $0.connectedSince != nil }.map(\.peer), [peer])
        }
        XCTAssertEqual(live.remembered[ada.key], "Zoë")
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
        let waits = greet(ada, old, proof: oldProof)
        assertWaits(waits, old, ada)

        // The page was reloaded. Its first hello of all is worth nothing by now.
        assertWaits(hello(ada, new), new, ada)
        XCTAssertNotNil(proof(greet(ada, old), .prove))
        XCTAssertEqual(greet(ada, old, proof: oldProof), [])
        XCTAssertEqual(greet(ada, old, proof: proof(waits, .wait)), [])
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
        assertWaits(greet(ada, session, proof: good), session, ada)
        now += LiveProtocol.waitingTimeout
        _ = live.tick(at: now)
        XCTAssertNotNil(proof(greet(ada, session, proof: good), .prove), "too old")
        let next = try XCTUnwrap(proof(greet(ada, session), .prove))
        _ = live.recordingStarted()
        XCTAssertNotNil(proof(greet(ada, session, proof: next), .prove), "from the last recording")
        XCTAssertTrue(live.waiting.isEmpty)
    }

    func testAnswerCountsOnceAndOnlyForItsOffer() throws {
        let ada = visitor(.recording), session = LiveToken.random()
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
        live.viewerLimit = 1
        let ada = visitor(.recording), session = LiveToken.random()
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
        try connect(visitor(.recording))
        XCTAssertEqual(live.tick(at: now + 1000), [], "connected ones stay")
    }

    // MARK: Floods

    func testOneVisitorCannotFlood() {
        let ada = visitor()
        var effects: [Effect] = []
        let session = LiveToken.random()
        for step in 0..<1000 {
            effects += live.receive(.hello(session: session, name: "x", proof: nil), from: ada,
                                    at: now + Double(step) * 0.001)
        }
        XCTAssertEqual(effects.count, 2, "one request for a proof, one slowdown")
        effects = []
        remember(ada)
        now += 100
        for step in 0..<1000 {
            effects += live.receive(.hello(session: .random(), name: "x", proof: nil), from: ada,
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
                for effect in live.receive(.hello(session: .random(), name: "x", proof: nil),
                                           from: visitor(link), at: now + Double(step) * 0.002) {
                    switch effect {
                    case .send: replies += 1
                    case .createPeer: peers += 1
                    default: XCTFail("unexpected \(effect)")
                    }
                }
            }
            XCTAssertLessThanOrEqual(replies, Int(LiveProtocol.replyBurst) + 2, "\(link)")
            XCTAssertEqual(live.waiting.count, 0)
            XCTAssertEqual(peers, link == .permanent ? 0 : LiveProtocol.maxConnecting)
        }
    }

    /// 2000 strangers within one second fill the table that limits hellos.
    func testKnownVisitorsGetThroughAFlood() throws {
        let ada = visitor()
        remember(ada)
        now += 10
        for _ in 0..<2000 {
            _ = live.receive(.hello(session: .random(), name: "x", proof: nil), from: visitor(), at: now)
        }
        XCTAssertNotNil(createdPeer(live.receive(.hello(session: .random(), name: "Ada", proof: nil),
                                                 from: ada, at: now)))
    }

    // MARK: Messages

    func testParsesMessages() throws {
        let session = LiveToken.random(), nonce = LiveToken.random()
        func parse(_ json: String) -> VisitorMessage? { VisitorMessage(json: Data(json.utf8)) }
        XCTAssertEqual(parse(#"{"t":"hello","sid":"\#(session.text)","name":" A\u202e\nB ","v":1}   "#),
                       .hello(session: session, name: "A B", proof: nil))
        XCTAssertEqual(parse(#"{"t":"hello","sid":"\#(session.text)","hn":"\#(nonce.text)"}"#),
                       .hello(session: session, name: "", proof: nonce))
        XCTAssertEqual(
            parse(#"{"t":"answer","sid":"\#(session.text)","hn":"\#(nonce.text)","sdp":"v=0"}"#),
            .answer(session: session, nonce: nonce, sdp: "v=0"))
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
        XCTAssertEqual(try fields(.wait(session: session, proof: nonce)),
                       ["t": "wait", "sid": session.text, "hn": nonce.text])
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
