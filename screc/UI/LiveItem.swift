import AppKit

/// Live streaming's part of the status item: its symbol, its menu, and the panes about viewers.
@MainActor
final class LiveItem {
    /// The item has to be drawn again.
    var onChange: (() -> Void)?

    private let live: LiveController
    var openSettings: () -> Void = {}
    private lazy var menu = BroadcastMenu(
        status: { [weak self] in self?.status }, region: { [weak self] in self?.region(of: $0) },
        perform: { [weak self] in self?.perform($0) })
    private var panes: [LiveProtocol.Visitor: ViewerPane] = [:]
    /// Of addresses, once looked up.
    private var regions: [String: String] = [:]
    private lazy var card = LiveRequestCard(
        waiting: { [weak self] in self?.status?.waiting ?? [] },
        // The open menu shows them, too.
        isHidden: { [weak self, live] in
            self?.menu.isOpen != false || live.ownWindowsExcluded != true
        },
        decide: { [live] in
            switch $1 {
            case .allow: live.allow($0)
            case .allowAlways: live.allow($0, always: true)
            case .deny: live.deny($0)
            }
        })

    /// For a moment after a click.
    private var isCopied = false
    private var copied: Task<Void, Never>?
    /// Connecting takes a moment, so only a longer time without a relay counts.
    private var isUnreachable = false
    private var unreachable: Task<Void, Never>?
    private static let patience = 5.0

    init(live: LiveController) {
        self.live = live
        live.onChange = { [weak self] in self?.statusChanged() }
        statusChanged()
    }

    var isEnabled: Bool { live.isEnabled }
    /// Nil without a recording that is streamed.
    private var status: LiveStatus? {
        #if DEBUG
        if let debugStatus { return debugStatus }
        #endif
        return live.status
    }

    private func statusChanged() {
        if let status, status.relays == 0, !status.openLinks.isEmpty {
            if unreachable == nil {
                unreachable = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(Self.patience))
                    guard !Task.isCancelled, let self else { return }
                    isUnreachable = true
                    onChange?()
                }
            }
        } else {
            unreachable?.cancel()
            unreachable = nil
            isUnreachable = false
        }
        onChange?()
        card.refresh()
        menu.refresh()
        refreshPanes()
    }

    func addZones(to zones: inout StatusZones) {
        guard let status else { return }
        zones.viewers = status.viewers.count
        zones.waiting = status.waiting.count
        zones.atDoor = status.knocking
        zones.broadcast = isCopied ? .copied : status.isPaused ? .paused : isUnreachable ? .unreachable : .ready
    }

    // MARK: Links

    /// Of the recording in progress. After *Stop Sharing* this makes a new one.
    func copyRecordingLink() { copy(live.recordingLink()) }

    /// Of all recordings, now and in future.
    func copyPermanentLink() { copy(live.nameLink ?? live.permanentLink) }

    private func copy(_ link: String?) {
        guard let link else { return }
        Clipboard.copy(link)
        // Only shown in the zone, so not if there is none.
        guard status != nil else { return }
        isCopied = true
        copied?.cancel()
        copied = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            isCopied = false
            onChange?()
        }
        onChange?()
    }

    // MARK: Menu

    /// `point` is on the screen, below the symbol. Returns when the menu is closed.
    func openMenu(at point: NSPoint) {
        menu.open(at: point)
        card.refresh()
    }

    func closeMenu() { menu.close() }

    /// Nil until it is known, which it is a moment later.
    private func region(of address: String) -> String? {
        if let region = regions[address] { return region }
        Task { [weak self] in
            let region = await IPRegion.shared.name(of: address)
            guard let self, regions[address] == nil else { return }
            regions[address] = region
            menu.refresh()
            refreshPanes()
        }
        return nil
    }

    func perform(_ action: BroadcastMenu.Action) {
        switch action {
        case .copyOneTimeLink: copyRecordingLink()
        case .copyBroadcastLink: copyPermanentLink()
        case .openSettings: openSettings()
        case .setPaused(let isPaused): live.setPaused(isPaused)
        case .reset: copy(live.reset())
        case .allow(let visitor): live.allow(visitor)
        case .deny(let visitor): live.deny(visitor)
        case .showDetails(let visitor): showPane(of: visitor)
        case .disconnect(let visitor): disconnect(visitor)
        case .pause(let visitor, let isPaused): live.setPaused(isPaused, for: visitor)
        }
    }

    private func disconnect(_ visitor: LiveProtocol.Visitor) {
        live.kick(visitor, account: status?.viewers.first { $0.visitor == visitor }?.account)
    }

    // MARK: Panes

    private func showPane(of visitor: LiveProtocol.Visitor) {
        if let pane = panes[visitor] { return pane.show() }
        guard let viewer = status?.viewers.first(where: { $0.visitor == visitor }) else { return }
        panes[visitor] = ViewerPane(
            viewer, region: viewer.address.flatMap(region), index: panes.count,
            perform: { [weak self] action in
                guard let self else { return }
                switch action {
                case .dismiss: panes[visitor]?.close()
                case .setPaused(let isPaused): live.setPaused(isPaused, for: visitor)
                case .disconnect: disconnect(visitor)
                }
            },
            onClose: { [weak self] in self?.panes[visitor] = nil })
    }

    private func refreshPanes() {
        for (visitor, pane) in panes {
            let viewer = status?.viewers.first { $0.visitor == visitor }
            pane.update(viewer, region: viewer?.address.flatMap(region))
        }
    }

    #if DEBUG
    var debugCard: LiveRequestCard { card }
    /// Instead of the real one, for pictures and clicks without visitors.
    var debugStatus: LiveStatus? { didSet { statusChanged() } }
    var debugVisitors: [LiveProtocol.Visitor] { (status?.waiting.map(\.visitor) ?? []) + (status?.viewers.map(\.visitor) ?? []) }
    var isMenuOpen: Bool { menu.isOpen }
    func debugEnable(_ isEnabled: Bool) { live.setEnabled(isEnabled) }
    var debugPermanentLink: String? { live.permanentLink }
    var debugOpenLinks: [String] { (status?.openLinks ?? []).map { "\($0)" }.sorted() }
    #endif
}
