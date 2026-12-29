import AppKit

/// What the status item shows to the left of the recording's numbers, and which
/// part of it a click means. Shared by live streaming and the agent interface.
///
/// Zones are only ever added on the left: status items grow to the left, so the
/// numbers and the stop icon stay where they are on screen.
struct StatusZones: Equatable {
    enum Zone: CaseIterable {
        /// The broadcast: who watches, who waits to be let in and who is at the door. There as
        /// long as broadcasting is on, also without anybody. Opens a menu.
        case broadcast
        /// Agents that watch, or have a question.
        case agent
        /// Everything else. Stops, pauses with ⌥ and saves with ⌥⇧.
        case main
    }

    enum Broadcast: Equatable { case ready, copied, unreachable, paused }
    enum Agent: Equatable { case watching, question }

    var viewers = 0
    var waiting = 0
    /// Not asked yet.
    var atDoor = 0
    var broadcast: Broadcast?
    var agent: Agent?

    /// From left to right, without gaps.
    var strip: [(zone: Zone, width: CGFloat)] {
        var strip: [(Zone, CGFloat)] = []
        if broadcast != nil {
            strip.append((.broadcast, (viewers > 1 ? Self.countWidth : 0) + Self.broadcastWidth
                + (waiting + atDoor > 0 ? Self.badgeWidth : 0)))
        }
        if agent != nil { strip.append((.agent, Self.symbolWidth)) }
        return strip
    }

    /// With the line that sets it off from the recording's numbers.
    var width: CGFloat {
        let width = strip.reduce(0) { $0 + $1.width }
        return width > 0 ? width + Self.lineWidth : 0
    }

    /// `start` is where the strip begins. What lies left of it belongs to the
    /// first zone, everything right of the strip to the main one.
    func zone(at x: CGFloat, start: CGFloat) -> Zone {
        var end = start
        for (zone, width) in strip {
            end += width
            if x < end { return zone }
        }
        return .main
    }

    /// Whether a window is the copy of the item in the menu bar of another
    /// display: as wide, and at the top there. The heights of menu bars differ.
    static func isCopy(_ window: NSRect, of item: NSRect, screens: [NSRect]) -> Bool {
        func home(of rect: NSRect) -> NSRect? {
            screens.first { $0.contains(NSPoint(x: rect.midX, y: rect.midY)) }
        }
        guard let there = home(of: window), let here = home(of: item), there != here
        else { return false }
        return abs(window.width - item.width) < 1 && abs(window.maxY - there.maxY) < 1
            && window.height < 60
    }

    /// Where in the item's window a click was. macOS 27 puts every click on the
    /// menu bar at the centre of the window, wherever the pointer is, so there
    /// only the pointer tells. Nil if that is not on the item either, as with a
    /// press by an assistive tool.
    static func place(of click: NSPoint, pointer: NSPoint, in window: NSRect) -> NSPoint? {
        let isCentre = abs(click.x - window.width / 2) < 0.01
            && abs(click.y - window.height / 2) < 0.01
        return isCentre ? Self.pointer(pointer, in: window) : click
    }

    /// From the screen to the window. With some room above and below: the window
    /// is not exactly as high as the menu bar.
    static func pointer(_ pointer: NSPoint, in window: NSRect) -> NSPoint? {
        guard pointer.x >= window.minX, pointer.x < window.maxX,
              pointer.y >= window.minY - 8, pointer.y <= window.maxY + 8 else { return nil }
        return NSPoint(x: pointer.x - window.minX, y: pointer.y - window.minY)
    }

    // MARK: Looks

    private static let symbolWidth: CGFloat = 22
    private static let broadcastWidth: CGFloat = 26
    private static let lineWidth: CGFloat = 9
    /// Two digits.
    private static let countWidth: CGFloat = 13
    private static let badgeWidth: CGFloat = 19
    private static let height: CGFloat = 18

    static func number(_ count: Int) -> String { String(min(max(count, 0), 99)) }

    /// To go in front of the item's title. Nil if there is nothing to show.
    var title: NSAttributedString? {
        guard width > 0 else { return nil }
        let attachment = NSTextAttachment()
        attachment.image = image
        // Centred on the digits of the title, so that those do not move.
        attachment.bounds = NSRect(x: 0, y: -5.5, width: width, height: Self.height)
        return NSAttributedString(attachment: attachment)
    }

    /// Colours are resolved while drawing, so it follows the menu bar.
    private var image: NSImage {
        let zones = self
        return NSImage(size: NSSize(width: width, height: Self.height), flipped: false) { _ in
            var x: CGFloat = 0
            for (zone, width) in zones.strip {
                let rect = NSRect(x: x, y: 0, width: width, height: Self.height)
                switch zone {
                case .broadcast: zones.drawBroadcast(in: rect)
                case .agent: zones.drawAgent(in: rect)
                case .main: break
                }
                x += width
            }
            NSColor.labelColor.withAlphaComponent(0.35).setFill()
            NSRect(x: x + 3, y: 3, width: 1, height: Self.height - 6).fill()
            return true
        }
    }

    /// The number of viewers, people in front of the waves, and who wants to be let in.
    private func drawBroadcast(in rect: NSRect) {
        var x = rect.minX
        if viewers > 1 {
            Self.draw(Self.number(viewers), size: 10, color: .labelColor,
                      in: NSRect(x: x, y: 0, width: Self.countWidth, height: rect.height))
            x += Self.countWidth
        }
        let place = NSRect(x: x, y: 0, width: Self.broadcastWidth, height: rect.height)
        x += Self.broadcastWidth
        let isDim = broadcast == .unreachable || broadcast == .paused
        let color = NSColor.labelColor.withAlphaComponent(isDim ? 0.4 : 1)
        if broadcast == .copied {
            Self.draw("checkmark", in: place)
        } else {
            Self.draw("dot.radiowaves.left.and.right", in: place, color: color, size: 13)
            if viewers > 0 {
                let people = viewers > 1 ? "person.2.fill" : "person.fill"
                let front = place.offsetBy(dx: 0, dy: -2.5)
                // A gap around them, or they would melt into the waves.
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                for (dx, dy) in [(-1.3, 0), (1.3, 0), (0, 1.3), (0, -1.3), (-1, 1), (1, 1)] as [(CGFloat, CGFloat)] {
                    Self.draw(people, in: front.offsetBy(dx: dx, dy: dy), color: .black, size: 10.5, operation: .destinationOut)
                }
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                Self.draw(people, in: front, color: color, size: 10.5)
            }
        }
        if waiting + atDoor > 0 {
            let badge = NSRect(x: x + 1.5, y: 1.5, width: 15, height: 15)
            // Orange only if there is something to decide.
            (waiting > 0 ? NSColor.systemOrange : .systemGray).setFill()
            NSBezierPath(ovalIn: badge).fill()
            Self.draw(Self.number(waiting + atDoor), size: 9, color: .black, in: badge)
        }
    }

    private func drawAgent(in rect: NSRect) {
        Self.draw(agent == .question ? "questionmark.bubble" : "sparkles", in: rect)
    }

    private static func draw(_ symbol: String, in rect: NSRect, color: NSColor = .labelColor,
                             size: CGFloat = 12, operation: NSCompositingOperation = .sourceOver) {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
            .applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return }
        image.draw(in: NSRect(x: rect.midX - image.size.width / 2,
                              y: rect.midY - image.size.height / 2,
                              width: image.size.width, height: image.size.height),
                   from: .zero, operation: operation, fraction: 1)
    }

    private static func draw(_ text: String, size: CGFloat, color: NSColor, in rect: NSRect) {
        let text = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold),
            .foregroundColor: color,
        ])
        let bounds = text.size()
        text.draw(at: NSPoint(x: rect.midX - bounds.width / 2, y: rect.midY - bounds.height / 2))
    }
}

/// One zone as VoiceOver and other assistive tools see it.
final class StatusZoneElement: NSAccessibilityElement {
    private let press: @MainActor () -> Void
    private let menu: (@MainActor () -> Void)?

    /// `menu` is what a right click does, if that is something else.
    init(label: String, help: String, frame: NSRect, parent: NSView,
         menu: (@MainActor () -> Void)? = nil, press: @escaping @MainActor () -> Void) {
        self.press = press
        self.menu = menu
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        setAccessibilityHelp(help)
        setAccessibilityFrameInParentSpace(frame)
        setAccessibilityParent(parent)
        setAccessibilityEnabled(true)
    }

    override func accessibilityPerformPress() -> Bool {
        let press = press
        MainActor.assumeIsolated { press() }
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu else { return false }
        MainActor.assumeIsolated { menu() }
        return true
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(accessibilityPerformShowMenu) { return menu != nil }
        return super.isAccessibilitySelectorAllowed(selector)
    }
}
