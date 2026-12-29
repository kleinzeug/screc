import AppKit
import SwiftUI

/// Region drag-select: one borderless overlay window per screen dims
/// everything; the user drags a rectangle, then can adjust it (edges,
/// corners, move; ⌥ mirror, ⇧ aspect lock) before confirming via the
/// floating REC panel or Enter. Esc cancels. Once a selection exists, on any
/// screen, only a ⇧-drag outside it starts a new one — see RegionPress. The
/// overlay intercepts all clicks until REC — only the recording passe-partout
/// that follows is click-through. None of it appears in a recording: the
/// capture filter excludes screc's own application.
///
/// The committed rect is display-local, top-left origin, in points — exactly
/// what `SCStreamConfiguration.sourceRect` expects (AppKit rects are
/// bottom-left origin, hence the Y flip on commit).
@MainActor
final class RegionSelectionController {
    private var windows: [SelectionWindow] = []
    private var recPanel: NSPanel?
    private var currentSelection: (screen: NSScreen, rect: NSRect)?
    private var onCommit: ((CGDirectDisplayID, CGRect) -> Void)?
    private var onCancel: (() -> Void)?
    /// Fired whenever the rect changes, so the region survives a cancelled
    /// pick — you drew it, so it is remembered either way.
    private var onRegionChanged: ((CGDirectDisplayID, CGRect) -> Void)?

    /// `preload` is a display-local, top-left-origin rect (sourceRect
    /// convention) to reopen with — the region the mode last recorded.
    func begin(preload: (CGDirectDisplayID, CGRect)? = nil,
               activates: Bool = true,
               onRegionChanged: @escaping (CGDirectDisplayID, CGRect) -> Void = { _, _ in },
               onCommit: @escaping (CGDirectDisplayID, CGRect) -> Void,
               onCancel: @escaping () -> Void) {
        dismiss()
        self.onCommit = onCommit
        self.onCancel = onCancel
        self.onRegionChanged = onRegionChanged

        let forcedAspect = PresetLibrary.currentConfig.aspectValue
        for screen in NSScreen.screens {
            let window = SelectionWindow(screen: screen)
            window.selectionView.forcedAspect = forcedAspect
            window.selectionView.onDragBegan = { [weak self] in
                self?.dragBegan(on: window)
            }
            window.selectionView.onDragAborted = { [weak self] in self?.dragAborted() }
            window.selectionView.selectionExists = { [weak self] in
                self?.currentSelection != nil
            }
            window.selectionView.onModifiersChanged = { [weak self] in
                self?.windows.forEach { $0.selectionView.refreshCursor() }
            }
            window.selectionView.onSelectionChanged = { [weak self] rect in
                self?.selectionChanged(on: screen, rect: rect)
            }
            window.selectionView.onCommit = { [weak self] in self?.commit() }
            window.selectionView.onCancel = { [weak self] in self?.cancel() }
            window.selectionView.isOverRecPanel = { [weak self] point in
                guard let panel = self?.recPanel else { return false }
                return NSMouseInRect(point, panel.frame, false)
            }
            // Reopen on the remembered rect (converted back to AppKit's
            // bottom-left origin) so it can simply be confirmed or nudged.
            if let preload, preload.0 == screen.displayID {
                let local = NSRect(x: preload.1.minX,
                                   y: screen.frame.height - preload.1.maxY,
                                   width: preload.1.width, height: preload.1.height)
                window.selectionView.setSelection(local)
                currentSelection = (screen, local)
            }
            windows.append(window)
        }
        // The overlay needs key status for Esc/Enter; accessory apps can
        // activate. Key goes to the screen under the mouse.
        if activates { NSApp.activate() }
        let mouse = NSEvent.mouseLocation
        for window in windows {
            if activates, NSMouseInRect(mouse, window.targetScreen.frame, false) {
                window.makeKeyAndOrderFront(nil)
            } else {
                window.orderFrontRegardless()
            }
        }
        if let (screen, rect) = currentSelection {
            showRecPanel(for: rect, on: screen)
        }
    }

    func dismiss() {
        recPanel?.close()
        recPanel = nil
        windows.forEach { $0.close() }
        windows = []
        currentSelection = nil
        onCommit = nil
        onCancel = nil
        onRegionChanged = nil
    }

    // MARK: - Selection flow

    private func dragBegan(on window: SelectionWindow) {
        recPanel?.close()
        recPanel = nil
        window.makeKeyAndOrderFront(nil)
        for other in windows where other !== window {
            other.selectionView.clearSelection()
        }
    }

    /// A new-selection drag that ended too small to be one: put back what it
    /// had cleared.
    private func dragAborted() {
        guard let (screen, rect) = currentSelection else { return }
        for window in windows {
            if window.targetScreen == screen {
                window.selectionView.setSelection(rect)
            } else {
                window.selectionView.clearSelection()
            }
        }
        showRecPanel(for: rect, on: screen)
    }

    /// Called on drag end — both after the initial placement and after every
    /// adjustment.
    private func selectionChanged(on screen: NSScreen, rect: NSRect) {
        currentSelection = (screen, rect)
        onRegionChanged?(screen.displayID, Self.displayLocal(rect, on: screen))
        showRecPanel(for: rect, on: screen)
        // The other screens now show the ⇧-drag hint and the arrow cursor.
        for window in windows {
            window.selectionView.selectionExistenceChanged()
        }
    }

    /// AppKit bottom-left origin → SCK top-left origin, display-local.
    private static func displayLocal(_ rect: NSRect, on screen: NSScreen) -> CGRect {
        CGRect(x: rect.minX, y: screen.frame.height - rect.maxY,
               width: rect.width, height: rect.height)
    }

    private func commit() {
        guard let (screen, rect) = currentSelection else { return }
        let displayID = screen.displayID
        // AppKit bottom-left origin → SCK top-left origin, display-local points.
        let local = CGRect(x: rect.minX,
                           y: screen.frame.height - rect.maxY,
                           width: rect.width,
                           height: rect.height)
        let handler = onCommit
        dismiss()
        handler?(displayID, local)
    }

    private func cancel() {
        let handler = onCancel
        dismiss()
        handler?()
    }

    // MARK: - REC panel

    private func showRecPanel(for rect: NSRect, on screen: NSScreen) {
        recPanel?.close()
        let panel = RecPanel.make(
            width: Int(rect.width), height: Int(rect.height),
            onRecord: { [weak self] in self?.commit() },
            onCancel: { [weak self] in self?.cancel() })
        let global = NSRect(x: screen.frame.minX + rect.minX,
                            y: screen.frame.minY + rect.minY,
                            width: rect.width, height: rect.height)
        RecPanel.position(panel, below: global, on: screen)
        recPanel = panel
    }
}

// MARK: - Overlay window

private final class SelectionWindow: NSWindow {
    let targetScreen: NSScreen
    let selectionView = SelectionView()

    init(screen: NSScreen) {
        self.targetScreen = screen
        super.init(contentRect: screen.frame, styleMask: [.borderless],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        contentView = selectionView
        makeFirstResponder(selectionView)
    }

    // Borderless windows refuse key status by default; Esc/Enter need it.
    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        selectionView.onCancel?()
    }
}

// MARK: - Overlay view

private final class SelectionView: NSView {
    var onDragBegan: (() -> Void)?
    /// A new-selection drag ended without producing a usable rect while an
    /// older selection existed; the controller restores that one.
    var onDragAborted: (() -> Void)?
    /// Is there a selection on ANY screen?
    var selectionExists: (() -> Bool)?
    /// ⇧ went down or up. Only the key window hears about it, while the mouse
    /// may be over another screen's overlay — so the controller fans it out.
    var onModifiersChanged: (() -> Void)?
    /// Fired on drag end with the final rect (placement or adjustment).
    var onSelectionChanged: ((NSRect) -> Void)?
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    /// "Force Aspect Ratio" setting: width ÷ height, or nil.
    var forcedAspect: Double?
    /// Does this screen point belong to the floating REC panel? The panel
    /// sits a window level above, so its clicks never reach this view — but
    /// if anything ever put the overlay on top again, a click aimed at REC
    /// would land here instead of on the button. RegionPress ignores those.
    var isOverRecPanel: ((NSPoint) -> Bool)?

    private var press = RegionPress.ignore
    private var pressPoint = NSPoint.zero
    private var creationStart: NSPoint?
    private var adjustDrag: RectDrag?
    private var lastDragPoint: NSPoint?
    private var selection: NSRect? {
        didSet { needsDisplay = true }
    }

    private var isDragging: Bool { creationStart != nil || adjustDrag != nil }
    private var anySelectionExists: Bool { selection != nil || selectionExists?() == true }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setSelection(_ rect: NSRect) {
        selection = rect
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    /// Cursor follows what a drag would do at this point: resize on the
    /// edges and corners, move inside, crosshair where a new selection can be
    /// drawn, arrow where nothing would happen.
    override func mouseMoved(with event: NSEvent) {
        guard !isDragging else { return }
        cursor(for: convert(event.locationInWindow, from: nil),
               shift: event.modifierFlags.contains(.shift)).set()
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        onModifiersChanged?()
    }

    /// Re-evaluates the cursor without a mouse event, if the mouse is here.
    func refreshCursor() {
        guard !isDragging, let window,
              NSMouseInRect(NSEvent.mouseLocation, window.frame, false),
              isOverRecPanel?(NSEvent.mouseLocation) != true
        else { return }
        let point = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        cursor(for: point, shift: NSEvent.modifierFlags.contains(.shift)).set()
    }

    func selectionExistenceChanged() {
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    private func cursor(for point: NSPoint, shift: Bool) -> NSCursor {
        switch RegionPress.decide(at: point, selection: selection,
                                  selectionExists: anySelectionExists,
                                  shift: shift, overPanel: false) {
        case .create:
            return .crosshair
        case .ignore:
            return .arrow
        case .adjust(.move):
            return .openHand
        case .adjust(.resize(let ex, let ey)):
            if ex != 0 && ey != 0 {
                return RegionCursors.corner(ex: ex, ey: ey)
            }
            return ex != 0 ? .resizeLeftRight : .resizeUpDown
        }
    }

    func clearSelection() {
        selection = nil
        press = .ignore
        creationStart = nil
        adjustDrag = nil
        lastDragPoint = nil
    }

    override func resetCursorRects() {
        if !anySelectionExists {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let overPanel = (window?.convertPoint(toScreen: event.locationInWindow))
            .map { isOverRecPanel?($0) == true } ?? false
        press = RegionPress.decide(at: point, selection: selection,
                                   selectionExists: anySelectionExists,
                                   shift: event.modifierFlags.contains(.shift),
                                   overPanel: overPanel)
        switch press {
        case .ignore:
            return
        case .adjust(let mode):
            guard let selection else { return }
            onDragBegan?()
            adjustDrag = RectDrag(mode: mode, startRect: selection, startPoint: point)
            if case .move = mode { NSCursor.closedHand.set() }
            lastDragPoint = point
            needsDisplay = true
        case .create:
            // Nothing is cleared yet: until the mouse has really moved this
            // is a click, and a click never touches an existing selection.
            break
        }
        pressPoint = point
    }

    override func mouseDragged(with event: NSEvent) {
        guard press != .ignore else { return }
        let point = convert(event.locationInWindow, from: nil)
        if press == .create, creationStart == nil {
            guard RegionPress.isDrag(from: pressPoint, to: point) else { return }
            onDragBegan?()
            creationStart = pressPoint
        }
        lastDragPoint = point
        if let drag = adjustDrag {
            // Forced aspect behaves like a permanently held ⇧ (the start rect
            // already carries the forced ratio from creation).
            let modifiers = forcedAspect != nil
                ? event.modifierFlags.union(.shift)
                : event.modifierFlags
            selection = drag.rect(at: point, modifiers: modifiers, bounds: bounds)
        } else if let start = creationStart {
            var width = abs(point.x - start.x)
            var height = abs(point.y - start.y)
            if let aspect = forcedAspect {
                // Dominant axis wins; anchor at the drag start.
                if width / aspect >= height {
                    height = width / aspect
                } else {
                    width = height * aspect
                }
            }
            selection = NSRect(x: point.x >= start.x ? start.x : start.x - width,
                               y: point.y >= start.y ? start.y : start.y - height,
                               width: width,
                               height: height).integral
        }
    }

    override func mouseUp(with event: NSEvent) {
        let finished = press
        press = .ignore
        guard finished != .ignore else { return }
        defer {
            creationStart = nil
            adjustDrag = nil
            lastDragPoint = nil
            needsDisplay = true
        }
        if adjustDrag != nil {
            if let rect = selection {
                onSelectionChanged?(rect)
            }
            return
        }
        let drawn = creationStart != nil ? selection : nil
        guard let rect = drawn,
              rect.width >= RegionPress.minimumSize, rect.height >= RegionPress.minimumSize
        else {
            // Asks the controller, not this view: `selection` is the rejected
            // scrap at this point.
            if selectionExists?() == true {
                // A ⇧-click, or a ⇧-drag that came to nothing: the selection
                // that was there stays.
                if creationStart != nil { onDragAborted?() }
                return
            }
            // A click rather than a drag: start from the whole screen, which
            // can then be resized down. With Force Aspect Ratio on, use the
            // largest centered rect of that ratio instead of the raw bounds.
            var whole = bounds.integral
            if let aspect = forcedAspect, aspect > 0 {
                var width = bounds.width
                var height = width / aspect
                if height > bounds.height {
                    height = bounds.height
                    width = height * aspect
                }
                whole = NSRect(x: bounds.midX - width / 2,
                               y: bounds.midY - height / 2,
                               width: width, height: height).integral
            }
            selection = whole
            onSelectionChanged?(whole)
            return
        }
        onSelectionChanged?(rect)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Esc (also covered by cancelOperation)
            onCancel?()
        case 36, 76: // Return / Enter confirm an existing selection
            guard !isDragging else { return }
            // Not gated on this view's own selection: it may be on another
            // screen while this overlay is key. Without one, commit is a no-op.
            onCommit?()
        default:
            super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.25).setFill()
        bounds.fill()

        guard let rect = selection else {
            if anySelectionExists {
                drawNewSelectionHint(avoiding: nil)
            } else {
                drawHint("Drag to select the region to record   ·   Esc cancels",
                         at: NSPoint(x: bounds.midX, y: bounds.midY), fontSize: 15)
            }
            return
        }
        // Punch the selection out of the dim layer, then lay an almost
        // invisible film back over it: a fully transparent pixel makes the
        // window pass clicks through to whatever is behind, so dragging
        // inside the region would hit the app underneath instead of moving
        // the region.
        NSColor.clear.setFill()
        rect.fill(using: .copy)
        NSColor.white.withAlphaComponent(0.005).setFill()
        rect.fill()

        NSColor.white.withAlphaComponent(0.9).setStroke()
        let border = NSBezierPath(rect: rect.insetBy(dx: -0.5, dy: -0.5))
        border.lineWidth = 1
        border.stroke()

        if !isDragging {
            AdjustChrome.drawHandles(for: rect)
            drawNewSelectionHint(avoiding: rect)
        }
        if isDragging, let mouse = lastDragPoint {
            AdjustChrome.drawSizeLabel(centeredIn: rect)
            let mode = adjustDrag?.mode ?? .resize(ex: 1, ey: 1)
            AdjustChrome.drawCoordChip(mode: adjustDrag != nil ? mode : .move,
                                       rect: adjustDrag != nil ? rect : NSRect(origin: mouse, size: .zero),
                                       container: bounds, mouse: mouse,
                                       viewBounds: bounds)
        }
    }

    /// Says how to start over, near the top of the screen — or the bottom if
    /// the selection is in the way. A selection filling the screen leaves no
    /// room for the hint, and no outside to drag in either.
    private func drawNewSelectionHint(avoiding rect: NSRect?) {
        for y in [bounds.maxY - 64, bounds.minY + 64] {
            let zone = NSRect(x: bounds.midX - 190, y: y - 20, width: 380, height: 40)
            if let rect, rect.intersects(zone) { continue }
            drawHint("⇧-drag outside the selection to draw a new one",
                     at: NSPoint(x: bounds.midX, y: y), fontSize: 13)
            return
        }
    }

    private func drawHint(_ text: String, at center: NSPoint, fontSize: CGFloat) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.8),
        ]
        let size = text.size(withAttributes: attributes)
        let origin = NSPoint(x: center.x - size.width / 2,
                             y: center.y - size.height / 2)
        let background = NSRect(x: origin.x - 14, y: origin.y - 8,
                                width: size.width + 28, height: size.height + 16)
        NSColor.black.withAlphaComponent(0.5).setFill()
        NSBezierPath(roundedRect: background, xRadius: 8, yRadius: 8).fill()
        text.draw(at: origin, withAttributes: attributes)
    }
}

// MARK: - Drawn cursors

/// AppKit ships no public corner-resize cursor, so draw L-shaped corner
/// brackets — one per corner, oriented like the corner it grabs.
@MainActor
enum RegionCursors {
    static let bottomLeft = corner(dx: -1, dy: -1)
    static let bottomRight = corner(dx: 1, dy: -1)
    static let topLeft = corner(dx: -1, dy: 1)
    static let topRight = corner(dx: 1, dy: 1)

    static func corner(ex: Int, ey: Int) -> NSCursor {
        switch (ex, ey) {
        case (-1, -1): return bottomLeft
        case (1, -1): return bottomRight
        case (-1, 1): return topLeft
        default: return topRight
        }
    }

    /// `dx`/`dy` point at the corner being grabbed, in AppKit's
    /// bottom-left-origin space; the bracket's arms run back inward.
    private static func corner(dx: CGFloat, dy: CGFloat) -> NSCursor {
        let side: CGFloat = 24
        let image = NSImage(size: NSSize(width: side, height: side),
                            flipped: false) { rect in
            let cx = rect.midX, cy = rect.midY
            let out: CGFloat = 6   // how far the vertex sits from centre
            let arm: CGFloat = 11  // arm length, running inward

            let vertex = NSPoint(x: cx + dx * out, y: cy + dy * out)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: vertex.x - dx * arm, y: vertex.y))
            path.line(to: vertex)
            path.line(to: NSPoint(x: vertex.x, y: vertex.y - dy * arm))
            path.lineCapStyle = .round
            path.lineJoinStyle = .round

            // White casing so it stays visible over any content.
            NSColor.white.setStroke()
            path.lineWidth = 6
            path.stroke()
            NSColor.black.setStroke()
            path.lineWidth = 2.6
            path.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: side / 2, y: side / 2))
    }
}
