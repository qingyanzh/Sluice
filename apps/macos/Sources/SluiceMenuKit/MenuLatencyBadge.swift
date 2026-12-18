import AppKit

/// A node's latency in the status menu, as the released 2.1.8 drew it (2026-12-11, user decision):
/// a saturated fill of its verdict (green, orange, red) under a white figure, grey with dark text
/// before any reading. Drawn at draw time, so it follows light and dark.
public enum MenuLatencyBadge {
    /// Computed: `NSFont` is not `Sendable`, and the system keeps the font cached anyway.
    public static var font: NSFont { NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular) }
    static let height: CGFloat = 17

    /// How VoiceOver reads a badge: a pass without a round trip in words, not “bullet, dash”.
    public static func spoken(_ text: String, milliseconds: Int?) -> String {
        LatencyClassification(milliseconds: milliseconds) == .noRoundTrip ? MenuKitText.translate("测试通过，无往返延迟") : text
    }

    /// The tint and the ink for a reading.
    public static func colors(_ milliseconds: Int?) -> (fill: NSColor, ink: NSColor) {
        switch LatencyClassification(milliseconds: milliseconds) {
        case .untested, .noRoundTrip: (MenuPalette.latencyBackground, MenuPalette.latencyForeground)
        case .good: (MenuPalette.latencyGood, .white)
        case .ok: (MenuPalette.latencyMedium, .white)
        case .slow, .timeout: (MenuPalette.latencyPoor, .white)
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

    /// The widest badge a row can show (a running test, a four-digit reading), in either
    /// language; measured once.
    static let widestBadge: CGFloat = [MenuKitText.translate("正在测试…"), "正在测试…", "9999 ms"].map { size($0).width }.max() ?? 80
    /// The room a name has before the badge column of a row whose badge ends at `rightEdge`.
    static func nameRoom(rightEdge: CGFloat) -> CGFloat { rightEdge - widestBadge - 12 }

    /// `name` as a badge row shows it, cut in the middle to the room before the badge column,
    /// and whether it was cut (the row then keeps the full name in its hover help).
    public static func fittedName(_ name: String, rightEdge: CGFloat) -> (shown: String, cut: Bool) {
        let shown = fitted(name, width: nameRoom(rightEdge: rightEdge), font: NSFont.menuFont(ofSize: 0))
        return (shown, shown != name)
    }

    /// `name` cut in the middle (“美国 洛杉矶…测试 03”) to `width` points, whole when it fits.
    static func fitted(_ name: String, width: CGFloat, font: NSFont) -> String {
        let measure = { (text: String) in (text as NSString).size(withAttributes: [.font: font]).width }
        guard width > 20, measure(name) > width else { return name }
        let characters = Array(name)
        var keep = characters.count
        while keep > 2 {
            keep -= 1
            let head = keep / 2 + keep % 2, tail = keep / 2
            let candidate = String(characters.prefix(head)) + "…" + String(characters.suffix(tail))
            if measure(candidate) <= width { return candidate }
        }
        return String(characters.prefix(1)) + "…"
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
        // The name fits the room before the widest badge, cut in the middle: a long name no
        // longer pushes its own badge out of the column or widens the submenu, and its cut does
        // not change while a test runs (VM 12-12, a 60-node group).
        let shown = fittedName(name, rightEdge: rightEdge).shown
        let result = NSMutableAttributedString(string: shown + "\t", attributes: [.font: font, .paragraphStyle: paragraph])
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
