import AppKit

/// A menu row of two lines: what it is, and underneath, small and dimmed, the
/// details.
enum MenuRow {
    static func title(_ text: String, detail: String, isEnabled: Bool = true) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacingBefore = 1
        let title = NSMutableAttributedString(
            string: text,
            attributes: [.font: NSFont.menuFont(ofSize: 0),
                         // AppKit only dims titles without a colour of their own.
                         .foregroundColor: isEnabled
                             ? NSColor.labelColor : NSColor.tertiaryLabelColor])
        title.append(NSAttributedString(
            string: "\n" + detail,
            attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                         .foregroundColor: isEnabled
                             ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor,
                         .paragraphStyle: paragraph]))
        return title
    }
}
