import AppKit

/// A menu row of two lines: what it is, and underneath, small and dimmed, the
/// details.
enum MenuRow {
    static func title(_ text: String, detail: String, isEnabled: Bool = true,
                      mark: RingState? = nil) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacingBefore = 1
        let title = NSMutableAttributedString(
            string: text,
            attributes: [.font: NSFont.menuFont(ofSize: 0),
                         // AppKit only dims titles without a colour of their own.
                         .foregroundColor: isEnabled
                             ? NSColor.labelColor : NSColor.tertiaryLabelColor])
        if let mark { title.append(self.mark(mark)) }
        title.append(NSAttributedString(
            string: "\n" + detail,
            attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                         .foregroundColor: isEnabled
                             ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor,
                         .paragraphStyle: paragraph]))
        return title
    }

    /// "⟳ continues" or "closed", behind the text.
    private static func mark(_ state: RingState) -> NSAttributedString {
        let font = NSFont.menuFont(ofSize: 0)
        guard state == .continues else {
            return NSAttributedString(string: " · closed", attributes: [
                .font: font, .foregroundColor: NSColor.secondaryLabelColor])
        }
        let color = NSColor.controlAccentColor
        let result = NSMutableAttributedString(string: "   ", attributes: [.font: font])
        let symbol = NSImage(systemSymbolName: "arrow.trianglehead.2.clockwise", accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
        if let image = symbol?.withSymbolConfiguration(
            .init(pointSize: font.pointSize - 2, weight: .semibold).applying(.init(paletteColors: [color]))) {
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = NSRect(x: 0, y: (font.capHeight - image.size.height) / 2,
                                       width: image.size.width, height: image.size.height)
            result.append(NSAttributedString(attachment: attachment))
        }
        result.append(NSAttributedString(string: " continues", attributes: [
            .font: NSFont.systemFont(ofSize: font.pointSize, weight: .medium), .foregroundColor: color]))
        return result
    }
}
