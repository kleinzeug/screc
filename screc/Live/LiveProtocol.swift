import CryptoKit
import Foundation

/// Who gets in: approval, kicking, limits and reconnects, for one recording at a
/// time. Pure: the caller passes the time in and carries out the returned effects.
///
/// Every message passed in was opened with the visitor's key, so a visitor can
/// only ever speak for themselves. It may still be a replay, or one of a thousand:
/// anybody who holds the link can store messages of others and send them again, also
/// during a later recording. So a hello alone changes nothing anybody can see. What
/// counts is an answer to an offer, or a message that carries a proof made just now.
///
/// Who has the link for this recording is let in without a question. With the permanent link
/// everybody has to ask. A visitor is first *at the door*: counted and shown
/// a blurred preview, but the user is not asked about them. Once they say who they are, they
/// *wait*. Being let in lasts for the recording, except for accounts on the user's list.
struct LiveProtocol: Sendable {
    /// A browser has another key for every link; the link decides which rules apply.
    struct Visitor: Hashable, Sendable {
        let link: LiveLink.Kind
        let key: VisitorKey
    }

    typealias PeerID = Int
    typealias LoginID = Int

    enum Effect: Equatable, Sendable {
        case send(HostMessage, to: Visitor)
        /// Tells pages that are already open to say hello.
        case sendHint(LiveLink.Kind)
        /// Create the peer, then report `offerReady`.
        case createPeer(PeerID, for: Visitor)
        case acceptAnswer(PeerID, sdp: String)
        case closePeer(PeerID, CloseReason)
        /// Find out whose login it is, then report `verified`. At most once for a login.
        case verify(LoginID, LiveLogin, for: Visitor)
        /// An account on the list goes by another name now.
        case renamed(LiveAccount)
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

    /// At the door.
    struct Knocking: Equatable, Sendable {
        let visitor: Visitor
        fileprivate(set) var session: LiveToken
        fileprivate var lastHello: TimeInterval
        fileprivate var provenAt: TimeInterval
    }

    struct Waiting: Equatable, Sendable {
        let visitor: Visitor
        /// The account's, if there is one.
        fileprivate(set) var name: String
        fileprivate(set) var account: LiveAccount?
        let since: TimeInterval
        fileprivate(set) var session: LiveToken
        fileprivate var lastHello: TimeInterval
        /// When the proof they showed last was made.
        fileprivate var provenAt: TimeInterval
    }

    struct Viewer: Equatable, Sendable {
        let peer: PeerID
        let visitor: Visitor
        fileprivate(set) var name: String
        let account: LiveAccount?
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
    /// The one who was quiet for longest makes room. They can still ask.
    static let maxKnocking = 50
    /// Pages at the door repeat their hello at least once a minute.
    static let knockingTimeout: TimeInterval = 90
    /// Every login costs a question to Discord. Four at once, then one every five seconds.
    static let loginBurst = 4.0
    static let loginsPerSecond = 0.2
    static let maxLoginsPerVisitor = 5
    static let loginTimeout: TimeInterval = 20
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
    /// What visitors at the door are told to expect.
    var showsStills = true

    // MARK: State the UI shows

    private(set) var knocking: [Knocking] = []
    private(set) var waiting: [Waiting] = []
    /// Includes those still connecting. A visitor can have several of those, and at most
    /// one that is connected.
    private(set) var viewers: [Viewer] = []
    /// Accounts that need not ask, on either link, with their latest names.
    private(set) var alwaysAllowed: [String: String]
    private(set) var openLinks: Set<LiveLink.Kind> = []

    // MARK: Everything else is about the current recording

    /// Let in by the user, with the names they had then.
    private var admitted: [Visitor: String] = [:]
    /// Kicked or denied.
    private var blocked: Set<VisitorKey> = []
    private var blockedAccounts: Set<String> = []
    private var accounts: [Visitor: LiveAccount] = [:]
    private var logins: [Visitor: Login] = [:]
    /// Has to be watched with `tick`, also if nobody else is there.
    var isLoggingIn: Bool { !logins.isEmpty }
    /// Codes are good for one use, and hellos get repeated.
    private var usedLogins: Set<String> = []
    private var loginCount: [Visitor: Int] = [:]
    private var lastLogin: LoginID = 0
    private var loginAllowance = loginBurst
    private var loginAllowanceUpdated: TimeInterval?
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
        /// Asking right after knocking is what a page does.
        let isAsking: Bool
    }
    private struct Login {
        let id: LoginID
        let login: LiveLogin
        var session: LiveToken
        var provenAt: TimeInterval
        let deadline: TimeInterval
    }

    init(viewerLimit: Int, alwaysAllowed: [String: String] = [:],
         makeNonce: @escaping @Sendable () -> LiveToken = LiveToken.random) {
        self.viewerLimit = viewerLimit
        self.alwaysAllowed = alwaysAllowed
        self.makeNonce = makeNonce
    }

    // MARK: Recording and links

    mutating func recordingStarted() -> [Effect] {
        let effects = recordingEnded()
        openLinks = [.permanent]
        return effects + [.sendHint(.permanent)]
    }

    /// The per-recording link was created. Its keys must be new.
    mutating func openRecordingLink() { openLinks.insert(.recording) }

    /// Disconnects everyone. The permanent link stays off until the next recording;
    /// a new per-recording link can be opened, on which everybody has to ask again.
    mutating func stopSharing() -> [Effect] {
        openLinks = []
        knocking = []
        waiting = []
        logins = [:]
        admitted = [:]
        accounts = [:]
        return closeAll { _ in true }
    }

    /// Everybody has to go, and the link of this recording is worthless; the caller makes a
    /// new one. The permanent link stays open, but whoever comes back has to ask again.
    mutating func reset() -> [Effect] {
        knocking = []
        waiting = []
        logins = [:]
        admitted = [:]
        accounts = [:]
        return closeAll(.kicked) { _ in true }
    }

    mutating func recordingEnded() -> [Effect] {
        let effects = stopSharing()
        blocked = []
        blockedAccounts = []
        usedLogins = []
        loginCount = [:]
        lastHello = [:]
        proofKey = SymmetricKey(size: .bits256)
        return effects
    }

    /// The permanent link got new keys: the old one admits nobody any more. Accounts on the
    /// list stay there, but need the new link.
    mutating func permanentLinkReset() -> [Effect] {
        knocking.removeAll { $0.visitor.link == .permanent }
        waiting.removeAll { $0.visitor.link == .permanent }
        logins = logins.filter { $0.key.link != .permanent }
        admitted = admitted.filter { $0.key.link != .permanent }
        accounts = accounts.filter { $0.key.link != .permanent }
        return closeAll { $0.visitor.link == .permanent }
    }

    // MARK: The user's decisions

    /// For this recording. `always` puts their account on the list, if they have one.
    mutating func allow(_ visitor: Visitor, always: Bool = false, at now: TimeInterval) -> [Effect] {
        guard let index = waiting.firstIndex(where: { $0.visitor == visitor }) else { return [] }
        let request = waiting.remove(at: index)
        admitted[visitor] = request.name
        if always, let account = request.account { alwaysAllowed[account.id] = account.name }
        return admit(visitor, session: request.session, isProven: true, at: now)
    }

    /// Lasts for this recording, like a kick. Otherwise they could ask again at once.
    mutating func deny(_ visitor: Visitor) -> [Effect] {
        guard let request = waiting.first(where: { $0.visitor == visitor }) else { return [] }
        return block(visitor, request.account)
    }

    /// Counts for the person, whichever connection they have by now, or none.
    mutating func kick(_ visitor: Visitor) -> [Effect] {
        let account = accounts[visitor]
        if let account { alwaysAllowed[account.id] = nil }
        var effects: [Effect] = []
        effects += closeAll(.kicked) {
            $0.visitor == visitor || (account != nil && $0.account?.id == account?.id)
        }
        return effects + block(visitor, account)
    }

    /// The account too, which could come back with another browser, and whoever waits with it.
    private mutating func block(_ visitor: Visitor, _ account: LiveAccount?) -> [Effect] {
        blocked.insert(visitor.key)
        if let account { blockedAccounts.insert(account.id) }
        admitted[visitor] = nil
        logins[visitor] = nil
        knocking.removeAll { $0.visitor == visitor }
        let affected = waiting.filter { isBlocked($0.visitor) }
        waiting = waiting.filter { !isBlocked($0.visitor) }
        return affected.map { .send(.denied(session: $0.session), to: $0.visitor) }
    }

    private func isBlocked(_ visitor: Visitor) -> Bool {
        blocked.contains(visitor.key) || accounts[visitor].map { blockedAccounts.contains($0.id) } == true
    }

    /// The account has to ask again next time. Does not disconnect anybody.
    mutating func forget(_ account: String) -> [Effect] {
        alwaysAllowed[account] = nil
        admitted = admitted.filter { accounts[$0.key]?.id != account }
        return closeAll(.timedOut) {
            $0.account?.id == account && $0.connectedSince == nil
        }
    }

    // MARK: Messages

    mutating func receive(_ message: VisitorMessage, from visitor: Visitor,
                          at now: TimeInterval) -> [Effect] {
        guard openLinks.contains(visitor.link) else { return [] }
        switch message {
        case .hello(let session, let proof):
            return hello(session, proof: proof, from: visitor, at: now)
        case .ask(let session, let proof, let introduction):
            return ask(session, proof: proof, as: introduction, from: visitor, at: now)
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

    private mutating func hello(_ session: LiveToken, proof: LiveToken?,
                                from visitor: Visitor, at now: TimeInterval) -> [Effect] {
        let provenAt = proof.flatMap { time(of: $0, session: session, visitor: visitor, at: now) }
        if let answer = answerAtOnce(session, from: visitor, isProven: provenAt != nil,
                                     isAsking: false, at: now) { return answer }
        // Counted and shown a preview are only those who are really there.
        guard let provenAt else { return prove(session, visitor, at: now) }
        // Asked before: the page says that it is still there, or was reloaded.
        if waiting.contains(where: { $0.visitor == visitor }) {
            return enqueue(visitor, session: session, name: nil, provenAt: provenAt, at: now)
        }
        guard let effects = knock(visitor, session: session, provenAt: provenAt, at: now)
        else { return [] }
        return effects + reply(.door(session: session, proof: makeProof(session: session, visitor: visitor, at: now),
                                     stills: showsStills), to: visitor, at: now)
    }

    private mutating func ask(_ session: LiveToken, proof: LiveToken?,
                              as introduction: VisitorMessage.Introduction,
                              from visitor: Visitor, at now: TimeInterval) -> [Effect] {
        let provenAt = proof.flatMap { time(of: $0, session: session, visitor: visitor, at: now) }
        if let answer = answerAtOnce(session, from: visitor, isProven: provenAt != nil,
                                     isAsking: true, at: now) { return answer }
        guard let provenAt else { return prove(session, visitor, at: now) }
        switch introduction {
        case .name(let name):
            return enqueue(visitor, session: session, name: name, provenAt: provenAt, at: now)
        case .discord(let login):
            // Known from before, so there is nothing to find out.
            guard accounts[visitor] == nil else {
                return enqueue(visitor, session: session, name: "", provenAt: provenAt, at: now)
            }
            return logIn(visitor, login, session: session, provenAt: provenAt, at: now)
        }
    }

    /// What is the same for a hello and for asking. Nil: they have to be asked about.
    private mutating func answerAtOnce(_ session: LiveToken, from visitor: Visitor, isProven: Bool,
                                       isAsking: Bool, at now: TimeInterval) -> [Effect]? {
        let attempt = Attempt(visitor: visitor, session: session, isProven: isProven, isAsking: isAsking)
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

        if isBlocked(visitor) {
            return reply(.denied(session: session), to: visitor, at: now)
        }
        // The same session again: a message got lost. Repeat ours, start nothing new.
        if let viewer = viewers.first(where: { $0.visitor == visitor && $0.session == session }) {
            guard case .offered(let offer, _) = viewer.stage else { return [] }
            return [.send(offer, to: visitor)]
        }
        guard mayEnter(visitor) else { return nil }
        return admit(visitor, session: session, isProven: isProven, at: now)
    }

    private func mayEnter(_ visitor: Visitor) -> Bool {
        visitor.link == .recording || admitted[visitor] != nil || accounts[visitor].map { alwaysAllowed[$0.id] != nil } == true
    }

    private func isKnown(_ visitor: Visitor) -> Bool {
        mayEnter(visitor) || waiting.contains { $0.visitor == visitor }
            || knocking.contains { $0.visitor == visitor } || viewers.contains { $0.visitor == visitor }
    }

    private mutating func prove(_ session: LiveToken, _ visitor: Visitor,
                                at now: TimeInterval) -> [Effect] {
        reply(.prove(session: session, proof: makeProof(session: session, visitor: visitor, at: now)),
              to: visitor, at: now)
    }

    /// Nil if it is from the page they had open before.
    private mutating func knock(_ visitor: Visitor, session: LiveToken, provenAt: TimeInterval,
                                at now: TimeInterval) -> [Effect]? {
        if let index = knocking.firstIndex(where: { $0.visitor == visitor }) {
            if knocking[index].session != session, knocking[index].provenAt >= provenAt { return nil }
            knocking[index].session = session
            knocking[index].lastHello = now
            knocking[index].provenAt = provenAt
        } else {
            if knocking.count >= Self.maxKnocking,
               let quiet = knocking.indices.min(by: { knocking[$0].lastHello < knocking[$1].lastHello }) {
                knocking.remove(at: quiet)
            }
            knocking.append(Knocking(visitor: visitor, session: session, lastHello: now, provenAt: provenAt))
        }
        return replaceOld(visitor)
    }

    /// Connected but no longer allowed in, having been forgotten: the reload ends the old
    /// connection like any other.
    private mutating func replaceOld(_ visitor: Visitor) -> [Effect] {
        closeAll(.replaced) { $0.visitor == visitor }
    }

    /// `name` is nil if they only said that they are still there.
    private mutating func enqueue(_ visitor: Visitor, session: LiveToken, name: String?,
                                  provenAt: TimeInterval, at now: TimeInterval) -> [Effect] {
        let account = accounts[visitor]
        let index = waiting.firstIndex { $0.visitor == visitor }
        // The page they had open before.
        if let index, waiting[index].session != session, waiting[index].provenAt >= provenAt { return [] }
        let effects = replaceOld(visitor)
        if let index {
            waiting[index].session = session
            if let name = account?.name ?? name { waiting[index].name = name }
            waiting[index].account = account
            waiting[index].lastHello = now
            waiting[index].provenAt = provenAt
        } else if waiting.count < Self.maxWaiting {
            waiting.append(Waiting(visitor: visitor, name: account?.name ?? name ?? "", account: account,
                                   since: now, session: session, lastHello: now, provenAt: provenAt))
        } else {
            return effects + reply(.full(session: session), to: visitor, at: now)
        }
        knocking.removeAll { $0.visitor == visitor }
        return effects + reply(.wait(session: session,
                                     proof: makeProof(session: session, visitor: visitor, at: now),
                                     name: account?.name), to: visitor, at: now)
    }

    // MARK: Logins

    private mutating func logIn(_ visitor: Visitor, _ login: LiveLogin, session: LiveToken,
                                provenAt: TimeInterval, at now: TimeInterval) -> [Effect] {
        if let pending = logins[visitor] {
            // The same again: the answer is on its way, to the page that asked last.
            guard pending.login == login, provenAt >= pending.provenAt else { return [] }
            logins[visitor]?.session = session
            logins[visitor]?.provenAt = provenAt
            return []
        }
        guard !usedLogins.contains(login.code), loginCount[visitor, default: 0] < Self.maxLoginsPerVisitor else {
            return loginFailed(visitor, session, at: now)
        }
        if let updated = loginAllowanceUpdated {
            loginAllowance = min(Self.loginBurst, loginAllowance + (now - updated) * Self.loginsPerSecond)
        }
        loginAllowanceUpdated = now
        // The code has not been used, so the page can ask again with it.
        guard loginAllowance >= 1 else { return reply(.slowdown(session: session), to: visitor, at: now) }
        loginAllowance -= 1
        usedLogins.insert(login.code)
        loginCount[visitor, default: 0] += 1
        lastLogin += 1
        logins[visitor] = Login(id: lastLogin, login: login, session: session, provenAt: provenAt,
                                deadline: now + Self.loginTimeout)
        return [.verify(lastLogin, login, for: visitor)]
    }

    private mutating func loginFailed(_ visitor: Visitor, _ session: LiveToken,
                                      at now: TimeInterval) -> [Effect] {
        reply(.login(session: session, proof: makeProof(session: session, visitor: visitor, at: now)),
              to: visitor, at: now)
    }

    /// Whose login it is. Nil: nobody's, or it could not be found out.
    mutating func verified(_ id: LoginID, _ account: LiveAccount?, at now: TimeInterval) -> [Effect] {
        guard let (visitor, login) = logins.first(where: { $0.value.id == id }) else { return [] }
        logins[visitor] = nil
        guard let account else { return loginFailed(visitor, login.session, at: now) }
        let known = LiveAccount(id: account.id, name: VisitorName.cleaned(account.name))
        accounts[visitor] = known
        if isBlocked(visitor) {
            _ = block(visitor, known)
            return reply(.denied(session: login.session), to: visitor, at: now)
        }
        guard let name = alwaysAllowed[known.id] else {
            return enqueue(visitor, session: login.session, name: nil, provenAt: login.provenAt, at: now)
        }
        var effects: [Effect] = []
        if name != known.name {
            alwaysAllowed[known.id] = known.name
            effects.append(.renamed(known))
        }
        waiting.removeAll { $0.visitor == visitor }
        return effects + admit(visitor, session: login.session, isProven: true, at: now)
    }

    /// Only those the user can see take a place.
    private func hasPlace(for visitor: Visitor) -> Bool {
        viewers.filter { $0.connectedSince != nil && $0.visitor != visitor }.count < viewerLimit
    }

    /// The visitor may enter; whether there is room is another matter. A connection they
    /// already have stays until the new one works: this may be a replay.
    private mutating func admit(_ visitor: Visitor, session: LiveToken,
                                isProven: Bool, at now: TimeInterval) -> [Effect] {
        knocking.removeAll { $0.visitor == visitor }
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
        let account = accounts[visitor]
        viewers.append(Viewer(peer: lastPeer, visitor: visitor,
                              name: account?.name ?? admitted[visitor] ?? "", account: account, session: session,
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
        let visitor = viewers[index].visitor
        guard mayEnter(visitor), !isBlocked(visitor) else { return [close(at: index, .timedOut)] }
        guard hasPlace(for: visitor) else { return [close(at: index, .full)] }
        viewers[index].connectedSince = now
        // What they had before, connected or not. A later one may be the next reload.
        return closeAll(.replaced) { $0.visitor == visitor && $0.peer < peer }
    }

    /// The peer failed or the viewer left. It is already closed.
    mutating func peerGone(_ peer: PeerID) {
        guard let index = viewers.firstIndex(where: { $0.peer == peer }) else { return }
        viewers.remove(at: index)
    }

    /// Verified names are not theirs to change.
    mutating func rename(_ peer: PeerID, to name: String) {
        guard let index = viewers.firstIndex(where: { $0.peer == peer }),
              viewers[index].account == nil else { return }
        viewers[index].name = VisitorName.cleaned(name)
        // For their next reload.
        let visitor = viewers[index].visitor
        if mayEnter(visitor) { admitted[visitor] = viewers[index].name }
    }

    /// Call about once a second while anybody is at the door, waiting or connecting.
    mutating func tick(at now: TimeInterval) -> [Effect] {
        knocking.removeAll { now - $0.lastHello >= Self.knockingTimeout }
        waiting.removeAll { now - $0.lastHello >= Self.waitingTimeout }
        let late = logins.values.filter { now >= $0.deadline }.map(\.id)
        return late.flatMap { verified($0, nil, at: now) }
            + closeAll(.timedOut) { $0.connectedSince == nil && now >= $0.deadline }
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
