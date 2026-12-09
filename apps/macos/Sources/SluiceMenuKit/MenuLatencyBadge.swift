import AppKit

/// A node's latency in the status menu: the reading on a soft tint of its verdict, the figure in
/// a deep shade of the same hue (2026-12-09: the released 2.1.8's saturated fills under white
/// text read as loud on the menu's glass). Drawn at draw time, so it follows light and dark.
public enum MenuLatencyBadge {
    public static let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    static let height: CGFloat = 16

    /// The tint and the ink for a reading.
    public static func colors(_ milliseconds: Int?) -> (fill: NSColor, ink: NSColor) {
        switch LatencyClassification(milliseconds: milliseconds) {
        case .untested: (MenuPalette.softNeutral, MenuPalette.softNeutralInk)
        case .good: (MenuPalette.softGood, MenuPalette.softGoodInk)
        case .ok: (MenuPalette.softMedium, MenuPalette.softMediumInk)
        case .slow, .timeout: (MenuPalette.softPoor, MenuPalette.softPoorInk)
        }
    }

    public static func size(_ text: String) -> NSSize {
        NSSize(width: ceil((text as NSString).size(withAttributes: [.font: font]).width) + 12, height: height)
    }

    /// The badge as an image that draws itself in the appearance it is shown in.
    public static func image(_ text: String, milliseconds: Int?) -> NSImage {
        let size = size(text)
        let image = NSImage(size: size, flipped: false) { rect in
            let (fill, ink) = colors(milliseconds)
            fill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4.5, yRadius: 4.5).fill()
            let value = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink])
            let measured = value.size()
            value.draw(at: NSPoint(x: floor(rect.midX - measured.width / 2), y: floor(rect.midY - measured.height / 2)))
            return true
        }
        image.accessibilityDescription = text
        return image
    }

    /// The row's name with the badge at a right tab stop `rightEdge` points from the title's start,
    /// so the badges of a submenu line up; the system still draws the check mark and selection.
    /// The one value the status menu writes at a tab stop (`testStatusMenuWritesNoValueIntoTitles`
    /// keeps it to this file): a node submenu has a fixed minimum width, so its badges end
    /// together; a name longer than that pushes only its own badge.
    public static func title(_ name: String, text: String, milliseconds: Int?, rightEdge: CGFloat) -> NSAttributedString {
        let font = NSFont.menuFont(ofSize: 0)
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: rightEdge)]
        paragraph.lineBreakMode = .byTruncatingMiddle
        let result = NSMutableAttributedString(string: name + "\t", attributes: [.font: font, .paragraphStyle: paragraph])
        let attachment = NSTextAttachment()
        let image = image(text, milliseconds: milliseconds)
        attachment.image = image
        attachment.bounds = NSRect(x: 0, y: floor((font.capHeight - image.size.height) / 2), width: image.size.width, height: image.size.height)
        let badge = NSMutableAttributedString(attachment: attachment)
        badge.addAttributes([.font: font, .paragraphStyle: paragraph], range: NSRange(location: 0, length: badge.length))
        result.append(badge)
        return result
    }
}
