import Combine
import Foundation

/// Live streaming as a whole. While it is switched off nothing of it exists: no
/// connection, no link and no file. While it is on, a session runs along with every
/// recording, whoever started it.
@MainActor
final class LiveController: ObservableObject {
    @Published private(set) var isEnabled = Prefs.liveStreamingEnabled { didSet { onChange?() } }
    /// Of the recording in progress, nil without one.
    @Published private(set) var status: LiveStatus? { didSet { onChange?() } }
    /// Approved on the permanent link, by name.
    @Published private(set) var remembered: [VisitorKey: String] = [:]

    /// The switch or the status is another now. For the status item.
    var onChange: (() -> Void)?

    private let state: AppState
    private lazy var store = LiveStore()
    private var session: LiveSession?
    private var phaseObserver: AnyCancellable?

    init(state: AppState) {
        self.state = state
        state.observeEvents { [weak self] event in
            if case .started = event.kind { self?.begin() }
        }
        // `finished` comes once the files are complete. Viewers have to know at once.
        phaseObserver = state.$phase.sink { [weak self] phase in
            if phase != .recording { self?.end() }
        }
        if isEnabled { remembered = store.remembered }
    }

    // MARK: The switch

    /// Takes effect at once, also during a recording.
    func setEnabled(_ isEnabled: Bool) {
        UserDefaults.standard.set(isEnabled, forKey: DefaultsKey.liveStreamingEnabled)
        self.isEnabled = isEnabled
        if isEnabled {
            remembered = store.remembered
            begin()
        } else {
            end()
        }
    }

    // MARK: Links

    /// Works before a recording, too: a page opened early starts by itself. Nil while
    /// switched off.
    var permanentLink: String? { isEnabled ? store.permanentLink().link.url : nil }

    /// Ends with the recording. Nil without one.
    func recordingLink() -> String? { session?.recordingLink() }

    func resetPermanentLink() {
        guard isEnabled else { return }
        let new = store.resetLink()
        remembered = [:]
        session?.resetPermanentLink(to: new)
    }

    // MARK: Viewers

    // Who is approved is decided and saved here, at once. The session might be over before
    // it could report back, and the next one would let in somebody who was just kicked.

    func allow(_ visitor: LiveProtocol.Visitor) {
        if visitor.link == .permanent,
           let name = status?.waiting.first(where: { $0.visitor == visitor })?.name {
            remember { $0[visitor.key] = name }
        }
        session?.allow(visitor)
    }

    func deny(_ visitor: LiveProtocol.Visitor) { session?.deny(visitor) }

    func kick(_ visitor: LiveProtocol.Visitor) {
        if visitor.link == .permanent { remember { $0[visitor.key] = nil } }
        session?.kick(visitor)
    }

    private func remember(_ change: (inout [VisitorKey: String]) -> Void) {
        change(&remembered)
        store.remember(remembered)
    }

    /// Disconnects everyone. Nobody gets in again before the next recording, except
    /// through a new link for this one.
    func stopSharing() { session?.stopSharing() }

    /// Approved on the permanent link, by name, with the codes they see on their page.
    var rememberedVisitors: [(key: VisitorKey, name: String, code: String)] {
        guard !remembered.isEmpty else { return [] }
        let secrets = store.permanentLink().secrets
        return remembered.map { ($0.key, $0.value, secrets.code($0.key)) }
            .sorted { ($0.name.lowercased(), $0.code) < ($1.name.lowercased(), $1.code) }
    }

    /// They have to ask again next time.
    func forget(_ key: VisitorKey) {
        remember { $0[key] = nil }
        session?.forget(key)
    }

    func setViewerLimit(_ limit: Int) {
        UserDefaults.standard.set(limit, forKey: DefaultsKey.liveViewerLimit)
        session?.setViewerLimit(Prefs.liveViewerLimit)
    }

    // MARK: TURN

    var turn: LiveStore.TURN? { isEnabled ? store.contents.turn : nil }

    /// Applies from the next recording on.
    func setTURN(_ turn: LiveStore.TURN?) { store.update { $0.turn = turn } }

    // MARK: Session

    private func begin() {
        guard isEnabled, session == nil, state.phase == .recording,
              let engine = state.liveSource, let config = state.activeConfig else { return }
        // As in the file.
        var gains: [FootageTrack: Float] = [:]
        if engine.capturesSystemAudio { gains[.systemAudio] = 1 }
        if engine.capturesMic { gains[.microphone] = Float(Prefs.micGain) }
        var configuration = LiveSession.Configuration(
            permanentLink: store.permanentLink(), remembered: store.remembered,
            viewerLimit: Prefs.liveViewerLimit,
            startsInQuality: { Prefs.liveStartsInQuality },
            format: .init(
                fps: config.maxFPS, bitrate: config.encodedVideoBitrate,
                gains: gains, audioChannels: config.audioChannels))
        if let turn = store.contents.turn {
            configuration.servers.turn = .init(host: turn.host, port: turn.port,
                                               user: turn.user, password: turn.password)
            configuration.sharesTURN = turn.isShared
        }
        #if DEBUG
        LiveDebug.adjust(&configuration)
        #endif
        let id = UUID(), link = store.contents.link
        sessionID = id
        status = LiveStatus()
        session = LiveSession(
            source: engine, configuration: configuration,
            onRenamed: { [weak self] key, name in
                Task { @MainActor in
                    // Also when the recording is over, but not on another link.
                    guard let self, self.store.contents.link == link, self.remembered[key] != nil else { return }
                    self.remember { $0[key] = name }
                }
            },
            onStatus: { [weak self, latest = Latest<LiveStatus>()] status in
                // Only the latest matters. However fast they come, one at a time is on its way.
                guard latest.put(status) else { return }
                Task { @MainActor in
                    if let status = latest.take() { self?.report(from: id) { $0.status = status } }
                }
            })
    }

    /// What an ended session still reports must not appear to be the next one's.
    private func report(from id: UUID, _ change: (LiveController) -> Void) {
        if id == sessionID { change(self) }
    }

    private var sessionID: UUID?

    private func end() {
        guard let session else { return }
        session.end()
        self.session = nil
        sessionID = nil
        status = nil
    }

    #if DEBUG
    /// As if they had been let in.
    func debugRemember(_ visitors: [VisitorKey: String]) {
        remembered = visitors
        store.remember(visitors)
    }
    #endif
}

/// Holds one value on its way to another thread.
private final class Latest<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?

    /// False if an older one has not been taken yet, and is replaced.
    func put(_ new: Value) -> Bool {
        lock.withLock {
            defer { value = new }
            return value == nil
        }
    }

    func take() -> Value? {
        lock.withLock {
            defer { value = nil }
            return value
        }
    }
}
