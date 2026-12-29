import AppKit
import SwiftUI

/// Everything about one viewer, in a small window that floats above the others.
@MainActor
final class ViewerPane: NSObject, NSWindowDelegate {
    enum Action { case dismiss, setPaused(Bool), disconnect }

    private let visitor: LiveProtocol.Visitor
    private let panel: NSPanel
    private let host: FirstClickHostingView<ViewerPaneContent>
    private let perform: (Action) -> Void
    private let onClose: () -> Void

    init(_ viewer: LiveStatus.Viewer, region: String?, index: Int,
         perform: @escaping (Action) -> Void, onClose: @escaping () -> Void) {
        visitor = viewer.visitor
        self.perform = perform
        self.onClose = onClose
        host = .init(rootView: .init(viewer: viewer, region: region, isGone: false, perform: perform))
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                        styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        super.init()
        panel.contentView = host
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        panel.title = BroadcastText(viewer, region: region).name
        if let area = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? .main)?.visibleFrame {
            let size = panel.frame.size, shift = CGFloat(index % 6) * 24
            let x = min(max(NSEvent.mouseLocation.x - size.width / 2, area.minX + 12), area.maxX - size.width - 12)
            panel.setFrameTopLeftPoint(NSPoint(x: x + shift, y: area.maxY - 12 - shift))
        }
        panel.orderFrontRegardless()
    }

    /// Nil: they are gone. What was known last stays readable.
    func update(_ viewer: LiveStatus.Viewer?, region: String?) {
        var content = host.rootView
        content.isGone = viewer == nil
        if let viewer {
            content.viewer = viewer
            content.region = region
            panel.title = BroadcastText(viewer, region: region).name
        }
        host.rootView = content
    }

    func show() { panel.orderFrontRegardless() }
    func close() { panel.close() }
    func windowWillClose(_ notification: Notification) { onClose() }
}

struct ViewerPaneContent: View {
    var viewer: LiveStatus.Viewer
    var region: String?
    var isGone: Bool
    var perform: (ViewerPane.Action) -> Void

    var body: some View {
        let text = BroadcastText(viewer, region: region)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: viewer.visitor.link == .recording ? "person.fill.questionmark" : "person.crop.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(isGone ? .secondary : .primary)
                    .frame(width: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: text.name).font(.headline).lineLimit(1)
                    Text(isGone ? "No longer watching" : viewer.isPaused ? "Sees the pause screen" : "Watching")
                        .font(.subheadline)
                        .foregroundStyle(isGone ? AnyShapeStyle(.secondary)
                            : AnyShapeStyle(viewer.isPaused ? Color.orange : .green))
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
                row("Came with", viewer.visitor.link == .recording ? "One-time link" : "Broadcast link")
                row("Time", text.duration)
                row("Region", text.region)
                row("Address", text.address)
                Divider()
                row("Quality", text.quality)
                row("Bandwidth", text.rate)
                row("Sent", text.volume)
                row("Delay", viewer.delay.map { $0 >= 1 ? String(format: "%.1f s", $0) : "\(Int($0 * 1000)) ms" } ?? "–")
                row("Lost packets", viewer.loss.map { String(format: "%.1f %%", $0 * 100) } ?? "–")
                row("Code", viewer.account != nil ? "Discord account"
                    : "\(viewer.code.prefix(4)) \(viewer.code.dropFirst(4))")
            }
            .font(.callout)
            HStack {
                Button("Dismiss") { perform(.dismiss) }
                Spacer()
                Button(viewer.isHeld ? "Resume" : "Pause") { perform(.setPaused(!viewer.isHeld)) }
                    .disabled(isGone)
                Button("Disconnect", role: .destructive) { perform(.disconnect) }
                    .disabled(isGone)
            }
        }
        .padding(16)
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value).monospacedDigit().textSelection(.enabled).lineLimit(1)
        }
    }
}
