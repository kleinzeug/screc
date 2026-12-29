import AppKit
import SwiftUI

/// What a click on a zone of the status item opens. Not a menu: while one is open,
/// a click elsewhere on the item only closes it, and there a click has to stop the
/// recording at all times.
@MainActor
final class StatusPopover<Content: View> {
    private var popover: NSPopover?
    private var host: FirstClickHostingView<Content>?
    private var monitors: [Any] = []

    var isShown: Bool { popover != nil }

    /// The click that closed it, if that was one in screc itself.
    private var closingClick: TimeInterval?

    /// Whether it was open when this click came. One on the item's copy in the
    /// menu bar of another display has closed it before the item hears of it.
    func wasShown(at click: NSEvent) -> Bool { isShown || closingClick == click.timestamp }

    func show(_ content: Content, at rect: NSRect, of view: NSView) {
        close()
        let host = FirstClickHostingView(rootView: content)
        let controller = NSViewController()
        controller.view = host
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.contentSize = host.fittingSize
        // Closed from here. By itself it would not notice clicks in other apps
        // while screc is not the active one, which is nearly always.
        popover.behavior = .applicationDefined
        popover.animates = false
        self.host = host
        self.popover = popover
        popover.show(relativeTo: rect, of: view, preferredEdge: .minY)

        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in self?.close() },
            // The item handles its own clicks.
            NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self, weak view] event in
                if let self, event.window !== view?.window, event.window !== self.host?.window {
                    closingClick = event.timestamp
                    close()
                }
                return event
            },
        ].compactMap { $0 }
    }

    /// `rect`, if the zone may have moved.
    func update(_ content: Content, at rect: NSRect? = nil) {
        guard let popover, let host else { return }
        host.rootView = content
        let size = host.fittingSize
        if popover.contentSize != size { popover.contentSize = size }
        if let rect, popover.positioningRect != rect { popover.positioningRect = rect }
    }

    func close() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        popover?.close()
        popover = nil
        host = nil
    }
}
