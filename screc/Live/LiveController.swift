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
    /// Discord accounts that need not ask, by id, with their names.
    @Published private(set) var alwaysAllowed: [String: String] = [:]
    /// Leads to the permanent link, see `LiveController+Name`.
    @Published var broadcastName: String?

    /// The switch or the status is another now. For the status item.
    var onChange: (() -> Void)?

    private let state: AppState
    lazy var store = LiveStore()
    /// Tells the relays, one thing after the other.
    var nameTask: Task<Void, Never>?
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
        if isEnabled {
            alwaysAllowed = store.contents.alwaysAllowed
            broadcastName = store.contents.name?.name
        }
    }

    // MARK: The switch

    /// Takes effect at once, also during a recording.
    func setEnabled(_ isEnabled: Bool) {
        UserDefaults.standard.set(isEnabled, forKey: DefaultsKey.liveStreamingEnabled)
        self.isEnabled = isEnabled
        if isEnabled {
            alwaysAllowed = store.contents.alwaysAllowed
            broadcastName = store.contents.name?.name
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
        // Not as an argument: without a session it would not be evaluated.
        let new = store.resetLink()
        session?.resetPermanentLink(to: new)
        publishName()
    }

    /// Disconnects everybody. Returns the new link for this recording.
    func reset() -> String? { session?.reset() }

    func setPaused(_ isPaused: Bool) { session?.setPaused(isPaused) }
    func setPaused(_ isPaused: Bool, for visitor: LiveProtocol.Visitor) {
        session?.setPaused(isPaused, for: visitor)
    }

    // MARK: Viewers

    // Who need not ask is decided and saved here, at once. The session might be over before
    // it could report back, and the next one would let in somebody who was just kicked.

    /// `always`: also in future, if their account is verified.
    func allow(_ visitor: LiveProtocol.Visitor, always: Bool = false) {
        if always, let account = status?.waiting.first(where: { $0.visitor == visitor })?.account {
            changeAllowed { $0[account.id] = account.name }
        }
        session?.allow(visitor, always: always)
    }

    func deny(_ visitor: LiveProtocol.Visitor) { session?.deny(visitor) }

    /// `account`: theirs, if known. They may have left since.
    func kick(_ visitor: LiveProtocol.Visitor, account: LiveAccount?) {
        if let account {
            changeAllowed { $0[account.id] = nil }
        }
        session?.kick(visitor)
    }

    private func changeAllowed(_ change: (inout [String: String]) -> Void) {
        change(&alwaysAllowed)
        store.update { [alwaysAllowed] in $0.alwaysAllowed = alwaysAllowed }
    }

    /// Disconnects everyone. Nobody gets in again before the next recording, except
    /// through a new link for this one.
    func stopSharing() { session?.stopSharing() }

    /// The accounts that need not ask, by name.
    var allowedAccounts: [LiveAccount] {
        alwaysAllowed.map { LiveAccount(id: $0.key, name: $0.value) }
            .sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
    }

    /// They have to ask again next time.
    func forget(account: String) {
        changeAllowed { $0[account] = nil }
        session?.forget(account: account)
    }

    /// Whether a window that is shown now stays out of the recording.
    var ownWindowsExcluded: Bool? { state.ownWindowsExcluded }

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
            permanentLink: store.permanentLink(), alwaysAllowed: alwaysAllowed,
            viewerLimit: Prefs.liveViewerLimit,
            showsStills: { Prefs.liveShowsStills },
            format: .init(
                fps: config.maxFPS, bitrate: config.encodedVideoBitrate,
                gains: gains, audioChannels: config.audioChannels))
        if let discord = LiveDiscord.current {
            configuration.verify = { await discord.account(of: $0, visitor: $1, host: $2) }
        }
        if let turn = store.contents.turn {
            configuration.servers.turn = .init(host: turn.host, port: turn.port,
                                               user: turn.user, password: turn.password)
            configuration.sharesTURN = turn.isShared
        }
        #if DEBUG
        LiveDebug.adjust(&configuration)
        #endif
        // Relays may forget.
        publishName()
        let id = UUID()
        sessionID = id
        status = LiveStatus()
        session = LiveSession(
            source: engine, configuration: configuration,
            onRenamed: { [weak self] account in
                Task { @MainActor in
                    // Also when the recording is over.
                    guard let self, self.alwaysAllowed[account.id] != nil else { return }
                    self.changeAllowed { $0[account.id] = account.name }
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
    func debugAllow(_ accounts: [String: String]) { changeAllowed { $0 = accounts } }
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
