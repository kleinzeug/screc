import CryptoKit
import Foundation

/// Who gets in: approval, kicking, limits and reconnects, for one recording at a
/// time. Pure: the caller passes the time in and carries out the returned effects.
///
/// Every message passed in was opened with the visitor's key, so a visitor can
/// only ever speak for themselves. It may still be a replay, or one of a thousand:
/// anybody who holds the link can store messages of others and send them again, also
/// during a later recording. So a hello alone changes nothing anybody can see. What
/// counts is an answer to an offer, or a hello that carries a proof made just now.
struct LiveProtocol: Sendable {
    /// A browser has another key for every link; the link decides which rules apply.
    struct Visitor: Hashable, Sendable {
        let link: LiveLink.Kind
        let key: VisitorKey
    }

    typealias PeerID = Int

    enum Effect: Equatable, Sendable {
        case send(HostMessage, to: Visitor)
        /// Tells pages that are already open to say hello.
        case sendHint(LiveLink.Kind)
        /// Create the peer, then report `offerReady`.
        case createPeer(PeerID, for: Visitor)
        case acceptAnswer(PeerID, sdp: String)
        case closePeer(PeerID, CloseReason)
        /// Somebody remembered goes by another name now.
        case renamed(VisitorKey, String)
    }

    /// What the viewer is told over the data channel, if it is open.
    enum CloseReason: Equatable, Sendable {
        /// Kicked by the user.
        case kicked
        /// The recording ended, sharing was stopped or the link was reset.
        case ended
        /// The same browser connected again.
        case replaced
        /// All places were taken by the time they connected.
        case full
        /// Never connected, or had to make room before they did.
        case timedOut
    }

    struct Waiting: Equatable, Sendable {
        let visitor: Visitor
        fileprivate(set) var name: String
        let since: TimeInterval
        fileprivate var session: LiveToken
        fileprivate var lastHello: TimeInterval
        /// When the proof they showed last was made.
        fileprivate var provenAt: TimeInterval
    }

    struct Viewer: Equatable, Sendable {
        let peer: PeerID
        let visitor: Visitor
        fileprivate(set) var name: String
        /// Nil until the peer is connected. Before that nobody sees them, so they must
        /// not get anything either, nor take a place.
        fileprivate(set) var connectedSince: TimeInterval?
        fileprivate let session: LiveToken
        fileprivate var stage: Stage
        fileprivate var deadline: TimeInterval
    }

    fileprivate enum Stage: Equatable, Sendable {
        case preparing
        case offered(HostMessage, nonce: LiveToken)
        case answered
    }

    static let maxWaiting = 20
    static let helloInterval: TimeInterval = 3
    /// From the offer to the answer, which the page repeats after 5 s, and from there on.
    static let answerTimeout: TimeInterval = 15
    static let connectTimeout: TimeInterval = 20
    /// Pages say hello every 60 s, so this one is gone. Proofs are good for as long.
    static let waitingTimeout: TimeInterval = 150
    /// Offers without a connection, per link and per visitor. Whoever wants another one
    /// has to prove that they are there, and the oldest makes room.
    static let maxConnecting = 10
    static let maxConnectingPerVisitor = 3
    static let maxTrackedHellos = 1000
    /// Replies other than offers. Relays accept about one event per second.
    static let replyBurst = 20.0
    static let repliesPerSecond = 1.0

    // MARK: Settings

    /// Lowering it disconnects nobody.
    var viewerLimit: Int
    /// Handed to every viewer let in.
    var sharedICEServers: [LiveICEServer] = []

    // MARK: State the UI shows

    private(set) var waiting: [Waiting] = []
    /// Includes those still connecting. A visitor can have several of those, and at most
    /// one that is connected.
    private(set) var viewers: [Viewer] = []
    /// Approved on the permanent link, with their latest names.
    private(set) var remembered: [VisitorKey: String]
    private(set) var openLinks: Set<LiveLink.Kind> = []

    // MARK: Everything else is about the current recording

    private var isRecordingLinkGuarded = false
    /// May enter through the per-recording link although it is guarded: whoever was
    /// watching when that began, and whoever was allowed in since.
    private var admitted: Set<VisitorKey> = []
    /// Kicked or denied.
    private var blocked: Set<VisitorKey> = []
    private var lastHello: [Attempt: Hello] = [:]
    private var proofKey = SymmetricKey(size: .bits256)
    private var replyAllowance = replyBurst
    private var allowanceUpdated: TimeInterval?
    private var lastPeer: PeerID = 0
    private let makeNonce: @Sendable () -> LiveToken

    private struct Hello {
        var time: TimeInterval
        var warned = false
    }
    /// Limits hellos. By session, so that replays of old ones do not count against the
    /// visitor's own.
    private struct Attempt: Hashable {
        let visitor: Visitor
        let session: LiveToken
        let isProven: Bool
    }

    init(viewerLimit: Int, remembered: [VisitorKey: String] = [:],
         makeNonce: @escaping @Sendable () -> LiveToken = LiveToken.random) {
        self.viewerLimit = viewerLimit
        self.remembered = remembered
        self.makeNonce = makeNonce
    }

    // MARK: Recording and links

    mutating func recordingStarted() -> [Effect] {
        let effects = recordingEnded()
        openLinks = [.permanent]
        return effects + [.sendHint(.permanent)]
    }

    /// The per-recording link was created. Its keys must be new.
    mutating func openRecordingLink() {
        guard !openLinks.contains(.recording) else { return }
        openLinks.insert(.recording)
        isRecordingLinkGuarded = false
        admitted = []
    }

    /// Disconnects everyone. The permanent link stays off until the next recording;
    /// a new per-recording link can be opened.
    mutating func stopSharing() -> [Effect] {
        openLinks = []
        waiting = []
        return closeAll { _ in true }
    }

    mutating func recordingEnded() -> [Effect] {
        let effects = stopSharing()
        isRecordingLinkGuarded = false
        admitted = []
        blocked = []
        lastHello = [:]
        proofKey = SymmetricKey(size: .bits256)
        return effects
    }

    /// The permanent link got new keys: the old one admits nobody any more.
    mutating func permanentLinkReset() -> [Effect] {
        waiting.removeAll { $0.visitor.link == .permanent }
        remembered = [:]
        return closeAll { $0.visitor.link == .permanent }
    }

    // MARK: The user's decisions

    mutating func allow(_ visitor: Visitor, at now: TimeInterval) -> [Effect] {
        guard let index = waiting.firstIndex(where: { $0.visitor == visitor }) else { return [] }
        let request = waiting.remove(at: index)
        switch visitor.link {
        case .permanent: remembered[visitor.key] = request.name
        case .recording: admitted.insert(visitor.key)
        }
        return admit(visitor, session: request.session, name: request.name, isProven: true, at: now)
    }

    /// Lasts for this recording, like a kick. Otherwise they could ask again at once.
    mutating func deny(_ visitor: Visitor) -> [Effect] {
        guard let index = waiting.firstIndex(where: { $0.visitor == visitor }) else { return [] }
        let request = waiting.remove(at: index)
        blocked.insert(visitor.key)
        return [.send(.denied(session: request.session), to: visitor)]
    }

    /// Counts for the visitor, whichever connection they have by now, or none.
    mutating func kick(_ visitor: Visitor) -> [Effect] {
        var effects = closeAll(.kicked) { $0.visitor == visitor }
        waiting.removeAll { $0.visitor == visitor }
        blocked.insert(visitor.key)
        switch visitor.link {
        case .permanent: remembered[visitor.key] = nil
        case .recording:
            if !isRecordingLinkGuarded {
                isRecordingLinkGuarded = true
                // They may have come with a second browser, which left earlier or holds an
                // offer it has not answered. So only who is watching right now is safe.
                admitted = Set(viewers.filter { $0.visitor.link == .recording && $0.connectedSince != nil }
                    .map(\.visitor.key))
                effects += closeAll(.timedOut) {
                    $0.visitor.link == .recording && $0.connectedSince == nil
                }
            }
            admitted.remove(visitor.key)
        }
        return effects
    }

    /// They have to ask again next time. Does not disconnect them.
    mutating func forget(_ key: VisitorKey) -> [Effect] {
        remembered[key] = nil
        return closeAll(.timedOut) {
            $0.visitor == Visitor(link: .permanent, key: key) && $0.connectedSince == nil
        }
    }

    // MARK: Messages

    mutating func receive(_ message: VisitorMessage, from visitor: Visitor,
                          at now: TimeInterval) -> [Effect] {
        guard openLinks.contains(visitor.link) else { return [] }
        switch message {
        case .hello(let session, let name, let proof):
            return hello(session, name: name, proof: proof, from: visitor, at: now)
        case .answer(let session, let nonce, let sdp):
            guard let index = viewers.firstIndex(where: {
                guard case .offered(_, nonce) = $0.stage else { return false }
                return $0.visitor == visitor && $0.session == session
            }) else { return [] }
            guard hasPlace(for: visitor) else {
                return [close(at: index, .timedOut)] + reply(.full(session: session), to: visitor, at: now)
            }
            viewers[index].stage = .answered
            viewers[index].deadline = now + Self.connectTimeout
            return [.acceptAnswer(viewers[index].peer, sdp: sdp)]
        }
    }

    private mutating func hello(_ session: LiveToken, name: String, proof: LiveToken?,
                                from visitor: Visitor, at now: TimeInterval) -> [Effect] {
        let provenAt = proof.flatMap { time(of: $0, session: session, visitor: visitor, at: now) }
        let attempt = Attempt(visitor: visitor, session: session, isProven: provenAt != nil)
        if let last = lastHello[attempt], now - last.time < Self.helloInterval {
            guard !last.warned else { return [] }
            lastHello[attempt]?.warned = true
            return reply(.slowdown(session: session), to: visitor, at: now)
        }
        if lastHello.count >= Self.maxTrackedHellos {
            lastHello = lastHello.filter { now - $0.value.time < Self.helloInterval }
            // Hundreds of new keys per second are an attack; whoever is known gets through.
            guard lastHello.count < Self.maxTrackedHellos || isKnown(visitor) else { return [] }
        }
        if lastHello.count < Self.maxTrackedHellos { lastHello[attempt] = Hello(time: now) }

        if blocked.contains(visitor.key) {
            return reply(.denied(session: session), to: visitor, at: now)
        }
        // The same session again: a message got lost. Repeat ours, start nothing new.
        if let viewer = viewers.first(where: { $0.visitor == visitor && $0.session == session }) {
            guard case .offered(let offer, _) = viewer.stage else { return [] }
            return [.send(offer, to: visitor)]
        }
        guard mayEnter(visitor) else {
            return enqueue(visitor, session: session, name: name, provenAt: provenAt, at: now)
        }
        return admit(visitor, session: session, name: name, isProven: provenAt != nil, at: now)
    }

    private func mayEnter(_ visitor: Visitor) -> Bool {
        switch visitor.link {
        case .permanent: remembered[visitor.key] != nil
        case .recording: !isRecordingLinkGuarded || admitted.contains(visitor.key)
        }
    }

    private func isKnown(_ visitor: Visitor) -> Bool {
        remembered[visitor.key] != nil || admitted.contains(visitor.key) || waiting.contains { $0.visitor == visitor }
            || viewers.contains { $0.visitor == visitor }
    }

    private mutating func enqueue(_ visitor: Visitor, session: LiveToken, name: String,
                                  provenAt: TimeInterval?, at now: TimeInterval) -> [Effect] {
        let proof = makeProof(session: session, visitor: visitor, at: now)
        // Nobody is asked to let in a replay.
        guard let provenAt else {
            return reply(.prove(session: session, proof: proof), to: visitor, at: now)
        }
        let index = waiting.firstIndex { $0.visitor == visitor }
        // The page they had open before.
        if let index, waiting[index].session != session, waiting[index].provenAt >= provenAt { return [] }
        // Connected but no longer allowed in, having been forgotten: the reload ends
        // the old connection like any other.
        let effects = closeAll(.replaced) { $0.visitor == visitor }
        if let index {
            waiting[index].session = session
            waiting[index].name = name
            waiting[index].lastHello = now
            waiting[index].provenAt = provenAt
        } else if waiting.count < Self.maxWaiting {
            waiting.append(Waiting(visitor: visitor, name: name, since: now, session: session,
                                   lastHello: now, provenAt: provenAt))
        } else {
            return effects + reply(.full(session: session), to: visitor, at: now)
        }
        return effects + reply(.wait(session: session, proof: proof), to: visitor, at: now)
    }

    /// Only those the user can see take a place.
    private func hasPlace(for visitor: Visitor) -> Bool {
        viewers.filter { $0.connectedSince != nil && $0.visitor != visitor }.count < viewerLimit
    }

    /// The visitor may enter; whether there is room is another matter. A connection they
    /// already have stays until the new one works: this may be a replay.
    private mutating func admit(_ visitor: Visitor, session: LiveToken, name: String,
                                isProven: Bool, at now: TimeInterval) -> [Effect] {
        guard hasPlace(for: visitor) else {
            return reply(.full(session: session), to: visitor, at: now)
        }
        var effects: [Effect] = []
        let connecting = viewers.filter { $0.connectedSince == nil && $0.visitor.link == visitor.link }
        let own = connecting.filter { $0.visitor == visitor }
        let isOwnFull = own.count >= Self.maxConnectingPerVisitor
        if isOwnFull || connecting.count >= Self.maxConnecting {
            guard isProven else {
                let proof = makeProof(session: session, visitor: visitor, at: now)
                return reply(.prove(session: session, proof: proof), to: visitor, at: now)
            }
            let candidates = isOwnFull ? own : connecting
            let oldest = candidates.first { $0.stage != .answered } ?? candidates[0]
            effects += closeAll(.timedOut) { $0.peer == oldest.peer }
        }
        lastPeer += 1
        let known = visitor.link == .permanent ? remembered[visitor.key] : nil
        viewers.append(Viewer(peer: lastPeer, visitor: visitor,
                              name: name.isEmpty ? known ?? "" : name, session: session,
                              stage: .preparing, deadline: now + Self.answerTimeout))
        return effects + [.createPeer(lastPeer, for: visitor)]
    }

    // MARK: Peers

    mutating func offerReady(_ peer: PeerID, sdp: String, at now: TimeInterval) -> [Effect] {
        guard let index = viewers.firstIndex(where: { $0.peer == peer }),
              viewers[index].stage == .preparing else { return [] }
        let nonce = makeNonce()
        let offer = HostMessage.offer(session: viewers[index].session, nonce: nonce, sdp: sdp,
                                      ice: sharedICEServers)
        viewers[index].stage = .offered(offer, nonce: nonce)
        viewers[index].deadline = now + Self.answerTimeout
        return [.send(offer, to: viewers[index].visitor)]
    }

    /// Only now is it certain that the visitor is really there.
    mutating func peerConnected(_ peer: PeerID, at now: TimeInterval) -> [Effect] {
        guard let index = viewers.firstIndex(where: { $0.peer == peer }),
              viewers[index].connectedSince == nil else { return [] }
        let viewer = viewers[index], visitor = viewer.visitor
        guard mayEnter(visitor), !blocked.contains(visitor.key) else { return [close(at: index, .timedOut)] }
        guard hasPlace(for: visitor) else { return [close(at: index, .full)] }
        viewers[index].connectedSince = now
        // What they had before, connected or not. A later one may be the next reload.
        var effects = closeAll(.replaced) { $0.visitor == visitor && $0.peer < peer }
        if visitor.link == .permanent, remembered[visitor.key] != viewer.name, !viewer.name.isEmpty {
            remembered[visitor.key] = viewer.name
            effects.append(.renamed(visitor.key, viewer.name))
        }
        return effects
    }

    /// The peer failed or the viewer left. It is already closed.
    mutating func peerGone(_ peer: PeerID) {
        guard let index = viewers.firstIndex(where: { $0.peer == peer }) else { return }
        viewers.remove(at: index)
    }

    mutating func rename(_ peer: PeerID, to name: String) -> [Effect] {
        guard let index = viewers.firstIndex(where: { $0.peer == peer }) else { return [] }
        let name = VisitorName.cleaned(name)
        viewers[index].name = name
        let visitor = viewers[index].visitor
        guard visitor.link == .permanent, let old = remembered[visitor.key], old != name,
              !name.isEmpty else { return [] }
        remembered[visitor.key] = name
        return [.renamed(visitor.key, name)]
    }

    /// Call about once a second while anybody is waiting or connecting.
    mutating func tick(at now: TimeInterval) -> [Effect] {
        waiting.removeAll { now - $0.lastHello >= Self.waitingTimeout }
        return closeAll(.timedOut) { $0.connectedSince == nil && now >= $0.deadline }
    }

    private mutating func close(at index: Int, _ reason: CloseReason) -> Effect {
        .closePeer(viewers.remove(at: index).peer, reason)
    }

    private mutating func closeAll(_ reason: CloseReason = .ended,
                                   where condition: (Viewer) -> Bool) -> [Effect] {
        viewers.filter(condition).compactMap { viewer in
            viewers.firstIndex { $0.peer == viewer.peer }.map { close(at: $0, reason) }
        }
    }

    // MARK: Proofs

    /// Only the visitor can read it, and only by listening right now: the time, and a
    /// checksum that ties it to them and their session. Nothing has to be remembered.
    private func makeProof(session: LiveToken, visitor: Visitor, at now: TimeInterval) -> LiveToken {
        let time = withUnsafeBytes(of: UInt64(max(now, 0) * 1000).bigEndian) { Data($0) }
        return LiveToken(bytes: time + checksum(time, session, visitor))
    }

    /// When it was made. Nil if it was not made here, for somebody else or too long ago.
    private func time(of proof: LiveToken, session: LiveToken, visitor: Visitor,
                      at now: TimeInterval) -> TimeInterval? {
        guard let bytes = Base64URL.decode(proof.text), bytes.count == 16 else { return nil }
        let time = Data(bytes.prefix(8))
        guard zip(bytes.suffix(8), checksum(time, session, visitor)).reduce(0, { $0 | ($1.0 ^ $1.1) }) == 0
        else { return nil }
        let made = Double(time.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }) / 1000
        return now - made < Self.waitingTimeout ? made : nil
    }

    private func checksum(_ time: Data, _ session: LiveToken, _ visitor: Visitor) -> Data {
        let kind = Data([visitor.link == .permanent ? 0 : 1])
        let code = HMAC<SHA256>.authenticationCode(
            for: time + kind + visitor.key.bytes + Data(session.text.utf8), using: proofKey)
        return Data(code.prefix(8))
    }

    // MARK: Pacing

    /// Drops the reply once the allowance is used up. The page asks again within a
    /// minute, and offers must not queue behind replies to a flood.
    private mutating func reply(_ message: HostMessage, to visitor: Visitor,
                                at now: TimeInterval) -> [Effect] {
        if let updated = allowanceUpdated {
            replyAllowance = min(Self.replyBurst,
                                 replyAllowance + (now - updated) * Self.repliesPerSecond)
        }
        allowanceUpdated = now
        guard replyAllowance >= 1 else { return [] }
        replyAllowance -= 1
        return [.send(message, to: visitor)]
    }
}
