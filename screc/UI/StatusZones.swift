import AppKit

/// What the status item shows to the left of the recording's numbers, and which
/// part of it a click means. Shared by live streaming and the agent interface.
///
/// Zones are only ever added on the left: status items grow to the left, so the
/// numbers and the stop icon stay where they are on screen.
struct StatusZones: Equatable {
    enum Zone: CaseIterable {
        /// Who watches the live stream, who waits to be let in and who is at the door. There
        /// as long as there is a stream, also without anybody.
        case viewers
        /// Copies the live link.
        case link
        /// Agents that watch, or have a question.
        case agent
        /// Everything else. Stops, pauses with ⌥ and saves with ⌥⇧.
        case main
    }

    enum Link: Equatable { case ready, copied, unreachable }
    enum Agent: Equatable { case watching, question }

    var viewers = 0
    var waiting = 0
    /// Not asked yet.
    var atDoor = 0
    var link: Link?
    var agent: Agent?

    /// From left to right, without gaps. Widths do not depend on the numbers.
    var strip: [(zone: Zone, width: CGFloat)] {
        var strip: [(Zone, CGFloat)] = []
        if link != nil {
            strip.append((.viewers, Self.symbolWidth + (viewers > 0 ? Self.countWidth : 0)
                + (waiting + atDoor > 0 ? Self.badgeWidth : 0)))
            strip.append((.link, Self.symbolWidth))
        }
        if agent != nil { strip.append((.agent, Self.symbolWidth)) }
        return strip
    }

    var width: CGFloat { strip.reduce(0) { $0 + $1.width } }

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
                case .viewers: zones.drawViewers(in: rect)
                case .link: zones.drawLink(in: rect)
                case .agent: zones.drawAgent(in: rect)
                case .main: break
                }
                x += width
            }
            return true
        }
    }

    private func drawViewers(in rect: NSRect) {
        var x = rect.minX
        Self.draw("person.2", in: NSRect(x: x, y: 0, width: Self.symbolWidth, height: rect.height))
        x += Self.symbolWidth
        if viewers > 0 {
            Self.draw(Self.number(viewers), size: 10, color: .labelColor,
                      in: NSRect(x: x, y: 0, width: Self.countWidth, height: rect.height))
            x += Self.countWidth
        }
        if waiting + atDoor > 0 {
            let badge = NSRect(x: x + 1.5, y: 1.5, width: 15, height: 15)
            // Orange only if there is something to decide.
            (waiting > 0 ? NSColor.systemOrange : .systemGray).setFill()
            NSBezierPath(ovalIn: badge).fill()
            Self.draw(Self.number(waiting + atDoor), size: 9, color: .black, in: badge)
        }
    }

    private func drawLink(in rect: NSRect) {
        switch link {
        case .copied: Self.draw("checkmark", in: rect)
        case .unreachable: Self.draw("link", in: rect, color: .labelColor.withAlphaComponent(0.4))
        case .ready, nil: Self.draw("link", in: rect)
        }
    }

    private func drawAgent(in rect: NSRect) {
        Self.draw(agent == .question ? "questionmark.bubble" : "sparkles", in: rect)
    }

    private static func draw(_ symbol: String, in rect: NSRect, color: NSColor = .labelColor) {
        let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            .applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return }
        image.draw(in: NSRect(x: rect.midX - image.size.width / 2,
                              y: rect.midY - image.size.height / 2,
                              width: image.size.width, height: image.size.height))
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
