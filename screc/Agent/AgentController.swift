import Combine
import Foundation

/// The agent interface as a whole. It exists only while it is switched on:
/// otherwise there is no port, no server and no event log.
@MainActor
final class AgentController: ObservableObject {
    enum Status: Equatable {
        case off
        case starting
        case on
        case portInUse(UInt16)
        case failed(String)
    }

    @Published private(set) var status = Status.off
    @Published private(set) var isEnabled = Prefs.agentInterfaceEnabled
    /// Setups with their tokens, for as long as Settings offers to copy them
    /// again. Afterwards nobody can.
    @Published private(set) var setups: [AgentTool: String] = [:]
    /// Tools disconnected since Settings was opened.
    @Published private(set) var disconnected: Set<AgentTool> = []

    let pairings: AgentPairings
    let state: AppState
    private let store: RecordingStore
    private(set) var tools: AgentTools?
    #if DEBUG
    weak var debugStatusItem: StatusItemController?
    #endif
    private(set) var listener: AgentHTTPListener?
    private var server: AgentServer?
    /// Switching on and off, one after the other.
    private var transition: Task<Void, Never>?

    init(state: AppState, store: RecordingStore) {
        self.state = state
        self.store = store
        pairings = Self.loadPairings()
        state.observeEvents { [weak self] in self?.tools?.record($0) }
    }

    // MARK: - What the menu bar shows

    /// Told when `watching` or `openQuestions` has changed.
    var onAttentionChange: (() -> Void)?
    var watching: [AgentTool] { tools?.watching.current ?? [] }
    /// Questions the user can see and answer now.
    var openQuestions: Int { tools?.cards.questionCount ?? 0 }

    /// From the menu, so the panel may take the keyboard.
    func focusQuestions() { tools?.cards.focusQuestions() }

    /// Follows the setting. Also tries again after a failure.
    func applySetting() { setRunning(isEnabled) }

    func setEnabled(_ isEnabled: Bool) {
        UserDefaults.standard.set(isEnabled, forKey: DefaultsKey.agentInterfaceEnabled)
        self.isEnabled = isEnabled
        applySetting()
    }

    func changePort(to port: UInt16) {
        UserDefaults.standard.set(Int(port), forKey: DefaultsKey.agentPort)
        setRunning(false)
        applySetting()
    }

    // MARK: - Pairing

    /// The setup to paste into a terminal. A tool that was connected needs it
    /// again: its token changes.
    func connect(_ tool: AgentTool) -> String {
        // The old token first: until it is gone, more could come in with it.
        let token = pairings.pair(tool)
        endAccess(of: tool)
        disconnected.remove(tool)
        let setup = AgentSetupText(skill: AgentSetupText.bundledSkill, port: Prefs.agentPort)
            .setup(for: tool, token: token)
        setups[tool] = setup
        return setup
    }

    /// Before the tool has used it.
    func cancelSetup(of tool: AgentTool) {
        disconnect(tool)
        disconnected.remove(tool)
    }

    /// Settings has been closed.
    func forgetSetups() {
        setups = [:]
        disconnected = []
    }

    // MARK: - Running

    func setRunning(_ isRunning: Bool) {
        let previous = transition
        transition = Task {
            await previous?.value
            if isRunning { await start() } else { await stop() }
        }
    }

    /// Takes everything away from a tool at once: once this returns, it gets no
    /// answer, address or event any more, and no command of its is carried out.
    func disconnect(_ tool: AgentTool) {
        pairings.revoke(tool)
        setups[tool] = nil
        disconnected.insert(tool)
        endAccess(of: tool)
    }

    /// What was begun with a token that is no longer good.
    private func endAccess(of tool: AgentTool) {
        listener?.hangUp(on: tool)
        tools?.disconnect(tool)
    }

    private func start() async {
        guard listener == nil else { return }
        status = .starting
        let port = Prefs.agentPort
        do {
            let tools = AgentTools(state: state, store: store, pairings: pairings, port: port,
                                   lastCall: { [pairings] in pairings.pairing(of: $0)?.lastUsed })
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String ?? "0"
            let server = try await AgentServer(version: version) {
                try await tools.call($0, $1, from: $2, progress: $3)
            }
            self.tools = tools
            self.server = server
            tools.watching.onChange = { [weak self] in self?.onAttentionChange?() }
            tools.cards.onQuestionsChange = { [weak self] in self?.onAttentionChange?() }
            let router = makeRouter(port: port, server: server, tools: tools)
            listener = try await AgentHTTPListener(port: port, onFailure: { [weak self] error in
                Task { @MainActor in await self?.failed(error, port: port) }
            }, handler: router.handle)
            status = .on
            Log.agent.notice("agent interface listening on 127.0.0.1:\(port, privacy: .public)")
        } catch {
            await failed(error as? AgentHTTPListener.StartError
                ?? .failed(error.localizedDescription), port: port)
        }
    }

    private func makeRouter(port: UInt16, server: AgentServer,
                            tools: AgentTools) -> AgentRouter {
        #if DEBUG
        AgentRouter(port: port, pairings: pairings, mcp: server.handle,
                    files: tools.downloads.handle, live: tools.live,
                    debug: { [weak self] in await self?.debug($0, from: $1) })
        #else
        AgentRouter(port: port, pairings: pairings, mcp: server.handle,
                    files: tools.downloads.handle, live: tools.live)
        #endif
    }

    private func failed(_ error: AgentHTTPListener.StartError, port: UInt16) async {
        await stop()
        switch error {
        case .portInUse: status = .portInUse(port)
        case .failed(let message): status = .failed(message)
        }
        Log.agent.error("agent interface: \(String(describing: error), privacy: .public)")
    }

    private func stop() async {
        tools?.close()
        tools = nil
        onAttentionChange?()
        await listener?.stop()
        listener = nil
        await server?.stop()
        server = nil
        status = .off
    }

    #if DEBUG
    /// For pictures of what Settings shows when nothing can be reached.
    func debugPretend(_ status: Status, isEnabled: Bool, while body: () -> Void) {
        let real = (self.status, self.isEnabled)
        (self.status, self.isEnabled) = (status, isEnabled)
        body()
        (self.status, self.isEnabled) = real
    }
    #endif

    private static func loadPairings() -> AgentPairings {
        #if DEBUG
        // Two hashes, for Claude Code and Codex. Such pairings are not saved.
        if let hashes = UserDefaults.standard.string(forKey: "agentTestTokenHashes") {
            return AgentPairings(zip(AgentTool.allCases, hashes.split(separator: ",")).map {
                .init(tool: $0, tokenHash: String($1), created: Date())
            })
        }
        #endif
        let saved = UserDefaults.standard.data(forKey: DefaultsKey.agentPairings)
            .flatMap { try? JSONDecoder().decode([AgentPairings.Pairing].self, from: $0) }
        return AgentPairings(saved ?? []) { pairings in
            UserDefaults.standard.set(try? JSONEncoder().encode(pairings),
                                      forKey: DefaultsKey.agentPairings)
        }
    }
}
