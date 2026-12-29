import AppKit

/// Live streaming's part of the status item: its zones, its popover and its links.
@MainActor
final class LiveItem {
    /// The item has to be drawn again.
    var onChange: (() -> Void)?

    private let live: LiveController
    private let popover = StatusPopover<ViewersPopoverContent>()
    private var list: LiveVisitorList?
    private lazy var card = LiveRequestCard(
        waiting: { [weak self] in self?.status?.waiting ?? [] },
        // The open popover shows them, too.
        isHidden: { [weak self, live] in
            self?.popover.isShown != false || live.ownWindowsExcluded != true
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
    }

    func addZones(to zones: inout StatusZones) {
        guard let status else { return }
        zones.viewers = status.viewers.count
        zones.waiting = status.waiting.count
        zones.atDoor = status.knocking
        zones.link = isCopied ? .copied : isUnreachable ? .unreachable : .ready
    }

    // MARK: Links

    /// Of the recording in progress. After *Stop Sharing* this makes a new one.
    func copyRecordingLink() { copy(live.recordingLink()) }

    /// Of all recordings, now and in future.
    func copyPermanentLink() { copy(live.permanentLink) }

    private func copy(_ link: String?) {
        guard let link else { return }
        Clipboard.copy(link)
        popover.close()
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

    // MARK: Popover

    var isPopoverShown: Bool { popover.isShown }
    func wasPopoverShown(at click: NSEvent) -> Bool { popover.wasShown(at: click) }

    func showPopover(at rect: NSRect, of view: NSView) {
        guard let status else { return }
        list = LiveVisitorList(status)
        content.map { popover.show($0, at: rect, of: view) }
        card.refresh()
    }

    func closePopover() { popover.close() }

    /// `rect` is where its zone is now. Without a zone there is no stream any more.
    func refreshPopover(at rect: NSRect?) {
        guard popover.isShown else { return }
        guard let status, let rect else { return closePopover() }
        list?.update(status, at: Self.now)
        content.map { popover.update($0, at: rect) }
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private var content: ViewersPopoverContent? {
        guard let status, let list else { return nil }
        return ViewersPopoverContent(
            rows: list.rows, atDoor: status.knocking, isPermanentLinkOpen: status.openLinks.contains(.permanent),
            isSharing: !status.openLinks.isEmpty, perform: { [weak self] in self?.perform($0) })
    }

    func perform(_ action: ViewersPopoverContent.Action) {
        switch action {
        case .allow(let visitor):
            if list?.allow(visitor, at: Self.now) == true { live.allow(visitor) }
        case .allowAlways(let visitor):
            if list?.allow(visitor, at: Self.now) == true { live.allow(visitor, always: true) }
        case .deny(let visitor):
            if list?.deny(visitor, at: Self.now) == true { live.deny(visitor) }
        case .kick(let visitor):
            if list?.kick(visitor, at: Self.now) != nil {
                live.kick(visitor, account: list?.rows.first { $0.visitor == visitor }?.account)
            }
        case .copyRecordingLink: copyRecordingLink()
        case .copyPermanentLink: copyPermanentLink()
        case .stopSharing:
            live.stopSharing()
            closePopover()
        }
        content.map { popover.update($0) }
    }

    #if DEBUG
    var debugCard: LiveRequestCard { card }
    /// Instead of the real one, for pictures and clicks without visitors.
    var debugStatus: LiveStatus? { didSet { statusChanged() } }
    var debugRows: [LiveVisitorList.Row] { popover.isShown ? list?.rows ?? [] : [] }
    func debugEnable(_ isEnabled: Bool) { live.setEnabled(isEnabled) }
    var debugPermanentLink: String? { live.permanentLink }
    var debugOpenLinks: [String] { (status?.openLinks ?? []).map { "\($0)" }.sorted() }
    #endif
}
