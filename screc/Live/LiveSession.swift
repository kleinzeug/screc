import CoreMedia
import Foundation

/// Where a session gets its picture and sound: the engine, or a stand-in for tests.
protocol LiveSource: AnyObject, Sendable {
    func attach(_ tap: any CaptureTap)
    func detach(_ tap: any CaptureTap)
}

extension ScreenRecorderEngine: LiveSource {}

/// What the interface shows.
struct LiveStatus: Equatable, Sendable {
    struct Waiting: Equatable, Sendable {
        let visitor: LiveProtocol.Visitor
        let name: String
        let code: String
        var account: LiveAccount?
    }
    struct Viewer: Equatable, Sendable {
        let peer: LiveProtocol.PeerID
        let visitor: LiveProtocol.Visitor
        let name: String
        let code: String
        /// System uptime when they connected.
        let since: TimeInterval
        let tier: LiveRateController<LiveProtocol.PeerID>.Tier
        var account: LiveAccount?
        /// Counts those who have come during this recording, for whoever has no name.
        var number = 0
        /// Sees a pause screen, because of the user or because everybody does.
        var isPaused = false
        /// Only this one, by the user.
        var isHeld = false
        /// Picture and sound sent so far, and bits per second of late.
        var bytes = 0
        var bitrate = 0
        var address: String?
        /// Through a TURN server.
        var isRelayed = false
        /// As their page says.
        var delay: Double?
        var loss: Double?
    }
    /// How many are at the door: the page is open, and they have not said who they are.
    var knocking = 0
    var waiting: [Waiting] = []
    /// Connected ones only.
    var viewers: [Viewer] = []
    /// How many relays can be reached right now. None: nobody can join.
    var relays = 0
    /// Links that work. None after `stopSharing`; no relay is needed then.
    var openLinks: Set<LiveLink.Kind> = [.permanent]
    var isEncoding = false
    /// Bits per second the encoder is aiming for.
    var bitrate = 0
    /// Nobody gets anything, although the recording goes on.
    var isPaused = false
}

/// Everything live streaming does during one recording: listens on the relays, lets
/// visitors in, and sends them picture and sound. Before a viewer is connected nothing is
/// encoded, and nothing captured but the tiny pictures for people at the door.
///
/// Works on its own queue. Create one per recording and call `end` when it is over.
final class LiveSession: @unchecked Sendable {
    struct Configuration: Sendable {
        var permanentLink: LiveHostKeys
        /// Accounts that need not ask, by id, with their names.
        var alwaysAllowed: [String: String] = [:]
        var viewerLimit = 5
        /// Whose login it is, nil if nobody's. The visitor's key and the Mac's belong to the
        /// proof. Without it, every login fails.
        var verify: (@Sendable (LiveLogin, _ visitor: VisitorKey, _ host: LiveHostKeys) async -> LiveAccount?)?
        /// Whether people see a blurred preview before they are let in. Asked all the time.
        var showsStills: @Sendable () -> Bool = { true }
        var format: LiveFormat
        var servers = RTCPeer.Servers()
        /// Hands the TURN server's credentials to every viewer.
        var sharesTURN = false
        /// Asks the router to let viewers in.
        var opensRouter = true
        /// Instead of asking it. For tests.
        var routerSays: RouterPort.Answer?
        /// Instead of the built-in table. For tests.
        var relays: [String]?
        var relayTiming = RelayPool.Timing()
        var now: @Sendable () -> Date = { Date() }
    }

    /// Gathering addresses may never finish when a server does not answer.
    private static let gatheringTime = 2.0
    /// Routers that can open a port answer well within this.
    private static let routerTime = 1.5
    /// Encoder and tap outlive the last viewer by this, for a reload.
    private static let lingerTime = 5.0
    private static let slowKeyframeInterval = 5.0
    private static let slowNoticeTime = 10.0
    /// Viewers can go back from keyframe to keyframe. A bit less than the ten seconds that
    /// pages count on, because this is looked at once a second.
    private static let keyframeInterval = 8.5
    /// Chrome takes about 0.3 s to start its audio output. What arrives before that, it
    /// plays late, and needs four seconds to catch up with the picture.
    private static let soundDelay = 0.5
    /// Sound takes longer to be heard than a picture to be shown: it comes in buffers, and
    /// browsers play it with a delay. Chrome holds the picture back to match, but takes ten
    /// seconds to get there. Asking for this many milliseconds gets there at once.
    private static let pictureDelay = 100

    private let queue = DispatchQueue(label: "app.screc.live.session", qos: .userInitiated)
    private let source: any LiveSource
    private let onStatus: @Sendable (LiveStatus) -> Void
    private let onRenamed: @Sendable (LiveAccount) -> Void

    // MARK: Confined to `queue`

    private var configuration: Configuration
    private var rules: LiveProtocol
    private var keys: [LiveLink.Kind: LiveHostKeys] = [:]
    private var pool: RelayPool?
    private var peers: [LiveProtocol.PeerID: Peer] = [:]
    private var rates: LiveRateController<LiveProtocol.PeerID>
    private var media: LiveMedia?
    private var lastKeyframe = 0.0
    private var stills: LiveStills?
    private var stillSchedule = LiveStillSchedule()
    /// At the door or waiting, and counted in what the user sees.
    private var shown: [LiveProtocol.Visitor: LiveToken] = [:]
    /// Through which relay they were heard last.
    private var lastRelay: [LiveProtocol.Visitor: Int] = [:]
    private var bitrate: Int
    /// The recording.
    private var isPaused = false
    /// The broadcast, for everybody or for some.
    private var isHeld = false
    private var held: Set<LiveProtocol.Visitor> = []
    private var numbers: [LiveProtocol.Visitor: Int] = [:]
    /// It has refused during this recording, or not said anything: nobody waits for it again.
    private var isRouterDeaf = false
    private var isEnded = false
    private var relays = 0
    private var ticker: DispatchSourceTimer?
    private var status = LiveStatus()

    private final class Peer {
        let connection: RTCPeer
        let visitor: LiveProtocol.Visitor
        var hasOffered = false
        var isGathered = false
        /// Open for as long as the connection lasts.
        var router: RouterPort?
        var routerAnswer: RouterPort.Answer?
        /// For the log, should they never connect.
        var isConnected = false
        var ours = "", theirs = "no answer"
        /// The tracks can be used. That comes before the connection is complete, and a
        /// visitor's program could leave it at that.
        var hasTracks = false
        /// The user can see them, so they get pictures, from the next keyframe on.
        var isOpen = false
        /// Taken up once a second: every name costs work on the main thread.
        var newName: String?
        var openedAt = 0.0
        var needsKeyframe = true
        var lastKeyframe = 0.0
        var tier = LiveRateController<LiveProtocol.PeerID>.Tier.full
        var tierSince = 0.0
        /// The page says that the connection is too slow.
        var isToldSlow = false
        /// Video sent in the last moments, for the rate controller.
        var sent: [(time: Double, bytes: Int)] = []
        /// What the page was told last.
        var isToldPaused = false
        var hasChannel = false
        var bytes = 0
        /// `bytes` when the bitrate was last looked at.
        var counted: (bytes: Int, time: Double) = (0, 0)
        var bitrate = 0
        var address: String?
        var isRelayed = false
        var delay: Double?
        var loss: Double?

        init(_ connection: RTCPeer, _ visitor: LiveProtocol.Visitor) {
            self.connection = connection
            self.visitor = visitor
        }
    }

    /// The callbacks run on the session's queue. `onRenamed` is about `alwaysAllowed`.
    init(source: any LiveSource, configuration: Configuration,
         onRenamed: @escaping @Sendable (LiveAccount) -> Void,
         onStatus: @escaping @Sendable (LiveStatus) -> Void) {
        self.source = source
        self.configuration = configuration
        self.onStatus = onStatus
        self.onRenamed = onRenamed
        rules = LiveProtocol(viewerLimit: configuration.viewerLimit,
                             alwaysAllowed: configuration.alwaysAllowed)
        if configuration.sharesTURN, let turn = configuration.servers.turn {
            rules.sharedICEServers = [LiveICEServer(urls: "turn:\(turn.host):\(turn.port)",
                                                    username: turn.user, credential: turn.password)]
        }
        bitrate = configuration.format.bitrate
        rates = LiveRateController(maximum: Double(bitrate))
        status.bitrate = bitrate
        keys[.permanent] = configuration.permanentLink
        perform { $0.rules.recordingStarted() }
    }

    // MARK: The user's side, from any thread

    /// Makes the link on the first call. Nil once the recording is over.
    func recordingLink() -> String? {
        queue.sync {
            guard !isEnded else { return nil }
            if let existing = keys[.recording] { return existing.link.url }
            let new = LiveHostKeys(kind: .recording)
            keys[.recording] = new
            rules.openRecordingLink()
            listen()
            update()
            return new.link.url
        }
    }

    /// `always`: their account need not ask again.
    func allow(_ visitor: LiveProtocol.Visitor, always: Bool = false) {
        perform { $0.rules.allow(visitor, always: always, at: Self.uptime) }
    }
    func deny(_ visitor: LiveProtocol.Visitor) { perform { $0.rules.deny(visitor) } }
    func kick(_ visitor: LiveProtocol.Visitor) { perform { $0.rules.kick(visitor) } }
    func forget(account: String) { perform { $0.rules.forget(account) } }
    func setViewerLimit(_ limit: Int) {
        perform {
            $0.rules.viewerLimit = limit
            return []
        }
    }

    /// Disconnects everyone and makes both links useless, the permanent one until the
    /// next recording.
    func stopSharing() {
        perform {
            let effects = $0.rules.stopSharing()
            $0.keys = [:]
            return effects
        }
    }

    /// Everybody has to go. Returns the new link for this recording.
    func reset() -> String? {
        queue.sync {
            guard !isEnded else { return }
            run(rules.reset())
            held = []
            keys[.recording] = nil
            // After Stop Sharing the permanent one stays closed.
            if keys[.permanent] == nil { isHeld = false }
        }
        return recordingLink()
    }

    /// The pause screen for everybody, while the recording goes on.
    func setPaused(_ isPaused: Bool) {
        perform {
            $0.isHeld = isPaused
            $0.applyPauses()
            return []
        }
    }

    /// For one viewer, whichever connection they have.
    func setPaused(_ isPaused: Bool, for visitor: LiveProtocol.Visitor) {
        perform {
            if isPaused { $0.held.insert(visitor) } else { $0.held.remove(visitor) }
            $0.applyPauses()
            return []
        }
    }

    func resetPermanentLink(to new: LiveHostKeys) {
        perform {
            if $0.keys[.permanent] != nil { $0.keys[.permanent] = new }
            return $0.rules.permanentLinkReset()
        }
    }

    /// The recording is over. Nothing works afterwards.
    func end() {
        perform {
            let effects = $0.rules.recordingEnded()
            $0.keys = [:]
            $0.isEnded = true
            return effects
        }
    }

    // MARK: Rules

    private static var uptime: Double { ProcessInfo.processInfo.systemUptime }

    private func perform(_ change: @escaping @Sendable (LiveSession) -> [LiveProtocol.Effect]) {
        queue.async { [self] in
            guard !isEnded else { return }
            run(change(self))
            if isEnded {
                stopMedia()
                stopStills()
            }
            listen()
        }
    }

    private func run(_ effects: [LiveProtocol.Effect]) {
        for effect in effects {
            switch effect {
            case .send(let message, let visitor):
                guard let keys = keys[visitor.link], let json = try? message.json(),
                      let wire = try? keys.seal(json, to: visitor.key) else { continue }
                let isOffer = if case .offer = message { true } else { false }
                pool?.publish(topic: keys.secrets.down(visitor.key), content: wire, isFirst: isOffer)
            case .sendHint(let kind):
                listen()
                guard let keys = keys[kind], let wire = try? keys.sealHint() else { continue }
                pool?.publish(topic: keys.secrets.all, content: wire)
            case .createPeer(let id, let visitor):
                connect(id, visitor)
            case .acceptAnswer(let id, let sdp):
                peers[id]?.theirs = LiveCandidates.kinds(in: sdp)
                if peers[id]?.connection.accept(answer: sdp) == false { drop(id) }
            case .closePeer(let id, let reason):
                close(id, reason)
            case .verify(let id, let login, let visitor):
                verify(id, login, of: visitor)
            case .renamed(let account):
                onRenamed(account)
            }
        }
        update()
    }

    private func verify(_ id: LiveProtocol.LoginID, _ login: LiveLogin, of visitor: LiveProtocol.Visitor) {
        let done = { @Sendable (account: LiveAccount?) in
            self.perform { $0.rules.verified(id, account, at: Self.uptime) }
        }
        guard let verify = configuration.verify, let keys = keys[visitor.link] else { return done(nil) }
        Task { done(await verify(login, visitor.key, keys)) }
    }

    private func update() {
        updateTicker()
        updateStatus()
        // From here on the user sees them.
        shown = Dictionary(uniqueKeysWithValues: rules.waiting.map { ($0.visitor, $0.session) }
            + rules.knocking.map { ($0.visitor, $0.session) })
        lastRelay = lastRelay.filter { visitor, _ in
            shown[visitor] != nil || rules.viewers.contains { $0.visitor == visitor }
        }
        sendStill()
    }

    private func updateStatus() {
        var status = LiveStatus()
        status.waiting = rules.waiting.map {
            .init(visitor: $0.visitor, name: $0.name, code: code(of: $0.visitor), account: $0.account)
        }
        status.knocking = rules.knocking.count
        status.viewers = rules.viewers.compactMap { viewer in
            viewer.connectedSince.map {
                .init(peer: viewer.peer, visitor: viewer.visitor, name: viewer.name,
                      code: code(of: viewer.visitor), since: $0,
                      tier: peers[viewer.peer]?.tier ?? .full, account: viewer.account,
                      number: number(of: viewer.visitor),
                      isPaused: isHeld || held.contains(viewer.visitor), isHeld: held.contains(viewer.visitor),
                      bytes: peers[viewer.peer]?.bytes ?? 0, bitrate: peers[viewer.peer]?.bitrate ?? 0,
                      address: peers[viewer.peer]?.address, isRelayed: peers[viewer.peer]?.isRelayed ?? false,
                      delay: peers[viewer.peer]?.delay, loss: peers[viewer.peer]?.loss)
            }
        }
        status.relays = relays
        status.openLinks = Set(keys.keys)
        status.isEncoding = media != nil
        status.bitrate = bitrate
        status.isPaused = isHeld
        guard status != self.status else { return }
        if status.viewers.count != self.status.viewers.count {
            broadcast(.viewers(status.viewers.count))
        }
        self.status = status
        onStatus(status)
    }

    private func number(of visitor: LiveProtocol.Visitor) -> Int {
        if let number = numbers[visitor] { return number }
        numbers[visitor] = numbers.count + 1
        return numbers.count
    }

    private func code(of visitor: LiveProtocol.Visitor) -> String {
        keys[visitor.link]?.secrets.code(visitor.key) ?? ""
    }

    private func updateTicker() {
        guard !rules.viewers.isEmpty || !rules.waiting.isEmpty || !rules.knocking.isEmpty
                || rules.isLoggingIn else {
            ticker?.cancel()
            ticker = nil
            return
        }
        guard ticker == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        ticker = timer
    }

    private func tick() {
        let now = Self.uptime
        rates.tick(at: now)
        applyRates()
        if peers.values.contains(where: {
            $0.isOpen && $0.tier == .keyframes && now - $0.lastKeyframe >= Self.slowKeyframeInterval
        }) || (isWatched && !isPaused && now - lastKeyframe >= Self.keyframeInterval) {
            media?.requestKeyframe()
        }
        for (id, peer) in peers {
            takeName(of: peer, id)
            peer.bitrate = Int(Double(8 * (peer.bytes - peer.counted.bytes)) / max(now - peer.counted.time, 0.5))
            peer.counted = (peer.bytes, now)
        }
        run(rules.tick(at: now))
    }

    private func takeName(of peer: Peer, _ id: LiveProtocol.PeerID) {
        guard let name = peer.newName else { return }
        peer.newName = nil
        rules.rename(id, to: name)
    }

    // MARK: Relays

    /// Connects while a link is open, and not otherwise.
    private func listen() {
        guard !keys.isEmpty else {
            pool?.stop()
            pool = nil
            relays = 0
            update()
            return
        }
        if pool == nil {
            let urls = configuration.relays
                ?? configuration.permanentLink.link.relays.union(RelayTable.current).urls
            pool = RelayPool(
                urls: urls, queue: queue, timing: configuration.relayTiming, now: configuration.now,
                onMessage: { [weak self] in self?.received($1, on: $0, relay: $2) },
                onConnections: { [weak self] count in
                    self?.relays = count
                    self?.update()
                })
        }
        let topics = keys.values.map(\.secrets.up).sorted()
        guard topics != listeningTo || relays == 0 else { return }
        listeningTo = topics
        pool?.subscribe(to: topics)
    }

    private var listeningTo: [String] = []

    private func received(_ wire: String, on topic: String, relay: Int) {
        guard let (kind, keys) = keys.first(where: { $0.value.secrets.up == topic }),
              let (sender, json) = try? keys.open(wire),
              let message = VisitorMessage(json: json) else { return }
        let visitor = LiveProtocol.Visitor(link: kind, key: sender)
        lastRelay[visitor] = relay
        rules.showsStills = configuration.showsStills()
        run(rules.receive(message, from: visitor, at: Self.uptime))
    }

    // MARK: Peers

    private func connect(_ id: LiveProtocol.PeerID, _ visitor: LiveProtocol.Visitor) {
        let created = RTCPeer(
            servers: configuration.servers,
            videoHistory: RTCPeer.history(bitrate: configuration.format.bitrate),
            playoutDelay: configuration.format.gains.isEmpty ? 0 : Self.pictureDelay, queue: queue,
            onEvent: { [weak self] in self?.handle($0, from: id) })
        guard let created, created.start() else {
            Log.live.error("could not create a peer")
            rules.peerGone(id)
            return
        }
        peers[id] = Peer(created, visitor)
        queue.asyncAfter(deadline: .now() + Self.gatheringTime) { [weak self] in self?.offer(id) }
    }

    private func offer(_ id: LiveProtocol.PeerID) {
        guard let peer = peers[id], !peer.hasOffered, let offer = peer.connection.offer else { return }
        peer.hasOffered = true
        var sdp = offer
        if case .open(let address) = peer.routerAnswer { sdp = LiveCandidates.adding(address, to: offer) }
        peer.ours = LiveCandidates.kinds(in: offer)
        run(rules.offerReady(id, sdp: sdp, at: Self.uptime))
    }

    /// The offer goes out once, so it waits a moment for what the router says.
    private func openRouter(_ port: UInt16, for id: LiveProtocol.PeerID) {
        if let answer = configuration.routerSays { return routerSays(answer, id) }
        guard configuration.opensRouter, let peer = peers[id], peer.router == nil else { return }
        peer.router = RouterPort(port: port, queue: queue) { [weak self] in self?.routerSays($0, id) }
        if peer.router == nil { routerSays(.refused(0), id) }
        queue.asyncAfter(deadline: .now() + Self.routerTime) { [weak self] in
            guard let self, let peer = peers[id], peer.routerAnswer == nil else { return }
            isRouterDeaf = true
            if peer.isGathered { offer(id) }
        }
    }

    private func routerSays(_ answer: RouterPort.Answer, _ id: LiveProtocol.PeerID) {
        guard let peer = peers[id] else { return }
        if peer.routerAnswer != answer {
            switch answer {
            case .open: Log.live.info("the router opened a port")
            case .refused(let error): Log.live.info("the router opens no port (\(error, privacy: .public))")
            }
        }
        peer.routerAnswer = answer
        if case .open = answer { isRouterDeaf = false } else { isRouterDeaf = true }
        if peer.isGathered { offer(id) }
    }

    private func handle(_ event: RTCPeer.Event, from id: LiveProtocol.PeerID) {
        guard let peer = peers[id] else { return }
        let now = Self.uptime
        switch event {
        case .gathered:
            peer.isGathered = true
            if peer.router == nil || peer.routerAnswer != nil || isRouterDeaf { offer(id) }
        case .port(let port):
            openRouter(port, for: id)
        case .connected:
            peer.isConnected = true
            run(rules.peerConnected(id, at: now))
            peer.address = peer.connection.viewerAddress
            peer.isRelayed = peer.connection.route?.contains("relay") == true
            Log.live.info("viewer connected (\(peer.connection.route ?? "", privacy: .public))")
            openIfShown(id)
        case .videoOpen:
            peer.hasTracks = true
            openIfShown(id)
        case .channelOpen:
            peer.hasChannel = true
            tellPause(peer)
            peer.connection.send(HostNotice.viewers(status.viewers.count).json)
        case .keyframeRequest:
            peer.needsKeyframe = true
            media?.requestKeyframe()
        case .estimate(let bitrate):
            guard peer.isOpen else { return }
            rates.estimate(bitrate, sending: sending(to: peer, at: now), from: id, at: now)
            applyRates()
        case .loss(let share):
            rates.loss(share, from: id, at: now)
            applyRates()
        case .message(let text):
            switch ViewerNotice(json: text) {
            case .name(let name): peer.newName = name
            case .stats(let isCongested, let delay, let loss):
                peer.delay = delay
                peer.loss = loss
                guard isCongested else { break }
                rates.congested(id, at: now)
                applyRates()
            case .bye: drop(id)
            case nil: break
            }
        case .gone:
            drop(id)
        }
    }

    /// Nobody gets picture or sound whom the menu bar does not show.
    private func openIfShown(_ id: LiveProtocol.PeerID) {
        guard let peer = peers[id], peer.hasTracks, !peer.isOpen,
              status.viewers.contains(where: { $0.peer == id }) else { return }
        let now = Self.uptime
        peer.isOpen = true
        peer.openedAt = now
        rates.join(id, at: now)
        startMedia()
        media?.requestKeyframe()
        applyRates()
        update()
    }

    /// They left, or the connection broke.
    private func drop(_ id: LiveProtocol.PeerID) {
        guard let peer = remove(id) else { return }
        peer.connection.close()
        takeName(of: peer, id)
        rules.peerGone(id)
        run([])
    }

    private func close(_ id: LiveProtocol.PeerID, _ reason: LiveProtocol.CloseReason) {
        guard let peer = remove(id) else { return }
        let notice: HostNotice? = switch reason {
        case .kicked: .kicked
        case .ended: .ended
        case .replaced: .replaced
        case .full: .full
        case .timedOut: nil
        }
        let connection = peer.connection
        guard let notice else { return connection.close() }
        // Closing at once would overtake the message.
        if connection.send(notice.json) {
            queue.asyncAfter(deadline: .now() + 0.3) { connection.close() }
        } else if reason == .full {
            // The channel opens a moment after the connection.
            queue.asyncAfter(deadline: .now() + 0.3) { [queue] in
                connection.send(notice.json)
                queue.asyncAfter(deadline: .now() + 0.3) { connection.close() }
            }
        } else {
            connection.close()
        }
    }

    private func remove(_ id: LiveProtocol.PeerID) -> Peer? {
        guard let peer = peers.removeValue(forKey: id) else { return nil }
        if !peer.isConnected, peer.hasOffered {
            let router = switch peer.routerAnswer {
            case .open: "open"
            case .refused: "refuses"
            case nil: peer.router == nil ? "not asked" : "silent"
            }
            Log.live.notice("a viewer could not connect: this Mac \(peer.ours, privacy: .public); viewer \(peer.theirs, privacy: .public); router \(router, privacy: .public)")
        }
        rates.leave(id, at: Self.uptime)
        applyRates()
        stopMediaIfUnwatched()
        return peer
    }

    // MARK: Pausing

    private func getsNothing(_ peer: Peer) -> Bool { isHeld || held.contains(peer.visitor) }

    private func applyPauses() {
        for peer in peers.values { tellPause(peer) }
        sendStill()
    }

    /// Whether the recording is paused or the broadcast is the same to them.
    private func tellPause(_ peer: Peer) {
        let isPaused = isPaused || getsNothing(peer)
        guard peer.hasChannel, isPaused != peer.isToldPaused else { return }
        peer.isToldPaused = isPaused
        peer.connection.send((isPaused ? HostNotice.paused : .resumed).json)
        if !isPaused {
            peer.needsKeyframe = true
            media?.requestKeyframe()
        }
    }

    private func broadcast(_ notice: HostNotice) {
        for peer in peers.values { peer.connection.send(notice.json) }
    }

    // MARK: Stills

    /// Once a second, and as soon as somebody new is there.
    private func sendStill() {
        guard !shown.isEmpty, !isEnded, !isHeld, configuration.showsStills() else { return stopStills() }
        if stills == nil {
            let new = LiveStills(onEnd: { [weak self] in self?.end() })
            stills = new
            source.attach(new)
        }
        let now = Self.uptime
        // Those the user is asked about first.
        let visitors = rules.waiting.map(\.visitor) + rules.knocking.map(\.visitor)
        for visitor in visitors where stillSessions[visitor] != shown[visitor] {
            stillSchedule.startOver(visitor)
        }
        stillSessions = shown
        stillSchedule.send(to: visitors.filter { shown[$0] != nil }, at: now,
                           picture: { stills?.current }) { visitor, number, still in
            guard let session = shown[visitor], let keys = keys[visitor.link], let relay = lastRelay[visitor],
                  let json = try? HostMessage.still(session: session, number: number, still).json(),
                  let wire = try? keys.seal(json, to: visitor.key) else { return false }
            return pool?.publishIfIdle(topic: keys.secrets.down(visitor.key), content: wire, relay: relay) == true
        }
    }

    private var stillSessions: [LiveProtocol.Visitor: LiveToken] = [:]

    private func stopStills() {
        stillSessions = [:]
        guard let stills else { return }
        source.detach(stills)
        self.stills = nil
    }

    // MARK: Media

    private var isWatched: Bool { peers.values.contains(where: \.isOpen) }

    private func startMedia() {
        guard media == nil, !isEnded else { return }
        // Its outputs are only taken while it is the current one.
        let holder = Weak<LiveMedia>()
        let new = LiveMedia(format: configuration.format) { [weak self] output in
            guard let self else { return }
            queue.async {
                guard let media = self.media, media === holder.value else { return }
                self.handle(output)
            }
        }
        holder.value = new
        media = new
        lastKeyframe = Self.uptime
        new.setBitrate(bitrate)
        source.attach(new)
    }

    private func stopMediaIfUnwatched() {
        guard media != nil, !isWatched else { return }
        lastWatched = Self.uptime
        queue.asyncAfter(deadline: .now() + Self.lingerTime) { [weak self] in
            guard let self, media != nil, !isWatched,
                  Self.uptime - lastWatched >= Self.lingerTime - 0.1 else { return }
            stopMedia()
            update()
        }
    }

    private var lastWatched = 0.0

    private func stopMedia() {
        guard let media else { return }
        source.detach(media)
        media.stop()
        self.media = nil
        // The next one learns it from the engine again.
        isPaused = false
    }

    private func handle(_ output: LiveMedia.Output) {
        switch output {
        case .picture(let picture): send(picture)
        case .sound(let packet):
            // Encoded a moment before the pause: nobody is to hear it any more.
            guard !isPaused else { return }
            let now = Self.uptime
            for peer in peers.values where peer.isOpen && !getsNothing(peer) && now - peer.openedAt >= Self.soundDelay {
                peer.connection.send(packet)
                peer.bytes += packet.data.count
            }
        case .paused:
            isPaused = true
            applyPauses()
        case .resumed:
            isPaused = false
            // The first picture is one anyway.
            lastKeyframe = Self.uptime
            applyPauses()
        case .ended:
            end()
        case .failed(let reason):
            Log.live.error("cannot stream: \(reason, privacy: .public)")
            stopSharing()
        }
    }

    private func send(_ picture: LivePicture) {
        let now = Self.uptime
        if picture.isKeyframe { lastKeyframe = now }
        for peer in peers.values where peer.isOpen && !getsNothing(peer) {
            if peer.needsKeyframe, !picture.isKeyframe { continue }
            switch peer.tier {
            case .full: break
            case .half where picture.isDroppable: continue
            case .half: break
            case .keyframes:
                guard picture.isKeyframe,
                      now - peer.lastKeyframe >= Self.slowKeyframeInterval - 0.5 else { continue }
            }
            guard peer.connection.send(picture) else { continue }
            if picture.isKeyframe {
                peer.needsKeyframe = false
                peer.lastKeyframe = now
            }
            peer.bytes += picture.data.count
            peer.sent.append((now, picture.data.count))
            peer.sent.removeAll { now - $0.time > Self.rateWindow }
        }
    }

    // MARK: Bitrate

    private static let rateWindow = 0.3

    private func sending(to peer: Peer, at now: Double) -> Double {
        let bytes = peer.sent.filter { now - $0.time <= Self.rateWindow }.reduce(0) { $0 + $1.bytes }
        return Double(bytes * 8) / Self.rateWindow
    }

    private func applyRates() {
        let now = Self.uptime
        let target = Int(rates.target)
        // Small steps are not worth disturbing the encoder for.
        if abs(target - bitrate) * 50 > bitrate || (target != bitrate && target == configuration.format.bitrate) {
            bitrate = target
            media?.setBitrate(target)
        }
        for (id, peer) in peers where peer.isOpen {
            let tier = rates.tier(of: id)
            guard tier != peer.tier else { continue }
            // Skipped pictures it now needs; between full and half it has them all.
            if peer.tier == .keyframes || tier == .keyframes {
                peer.needsKeyframe = peer.tier == .keyframes
            }
            peer.tier = tier
            peer.tierSince = now
            if peer.needsKeyframe { media?.requestKeyframe() }
        }
        for peer in peers.values where peer.isOpen {
            let isSlow = peer.tier == .keyframes
            // Trying more pictures again often fails within seconds. The page says "too slow"
            // until it has worked for a while, not on and off.
            guard isSlow != peer.isToldSlow, isSlow || now - peer.tierSince >= Self.slowNoticeTime else { continue }
            peer.isToldSlow = isSlow
            peer.connection.send(HostNotice.slow(isSlow).json)
        }
    }
}

private final class Weak<Value: AnyObject>: @unchecked Sendable {
    /// Set once, before anybody else can read it.
    weak var value: Value?
}
