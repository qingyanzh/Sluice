// Draws the DMG window background: drag-to-install arrow and a first-open guide.
// Usage: swift make-dmg-background.swift <output.png> <output@2x.png>
// The window is 660×460 points; Sluice.app sits at (170, 170) and Applications at (490, 170)
// (icon centres, 128-point icons), matching scripts/build-dmg.sh.
import AppKit

let size = NSSize(width: 660, height: 460)

func render(scale: CGFloat, to path: String) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    // Flip so y grows downward like Finder's icon positions.
    ctx.translateBy(x: 0, y: size.height); ctx.scaleBy(x: 1, y: -1)

    // Page: a soft cool gradient.
    let page = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
        NSColor(srgbRed: 0.975, green: 0.98, blue: 0.99, alpha: 1).cgColor,
        NSColor(srgbRed: 0.93, green: 0.945, blue: 0.975, alpha: 1).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(page, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])

    // Title.
    func text(_ s: String, _ font: NSFont, _ color: NSColor, x: CGFloat, y: CGFloat, width: CGFloat, align: NSTextAlignment = .center) {
        let style = NSMutableParagraphStyle(); style.alignment = align; style.lineSpacing = 3
        let attributed = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        ctx.saveGState(); ctx.translateBy(x: 0, y: size.height); ctx.scaleBy(x: 1, y: -1)
        let h = attributed.boundingRect(with: NSSize(width: width, height: 400), options: [.usesLineFragmentOrigin]).height
        attributed.draw(with: NSRect(x: x, y: size.height - y - h, width: width, height: h), options: [.usesLineFragmentOrigin])
        ctx.restoreGState()
    }
    let ink = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 1)
    let ink2 = NSColor(srgbRed: 0.24, green: 0.27, blue: 0.33, alpha: 1)
    let accent = NSColor(srgbRed: 0.18, green: 0.36, blue: 0.83, alpha: 1)
    text("拖动 Sluice 到「应用程序」完成安装", .systemFont(ofSize: 17, weight: .semibold), ink, x: 0, y: 34, width: size.width)

    // Arrow between the two icons.
    ctx.setStrokeColor(accent.withAlphaComponent(0.85).cgColor)
    ctx.setLineWidth(3.5); ctx.setLineCap(.round); ctx.setLineJoin(.round)
    ctx.setLineDash(phase: 0, lengths: [1, 9])
    ctx.move(to: CGPoint(x: 262, y: 170)); ctx.addLine(to: CGPoint(x: 392, y: 170)); ctx.strokePath()
    ctx.setLineDash(phase: 0, lengths: [])
    ctx.move(to: CGPoint(x: 384, y: 160)); ctx.addLine(to: CGPoint(x: 398, y: 170)); ctx.addLine(to: CGPoint(x: 384, y: 180)); ctx.strokePath()

    // First-open guide card.
    let card = CGRect(x: 40, y: 300, width: size.width - 80, height: 128)
    ctx.addPath(CGPath(roundedRect: card, cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.92).cgColor); ctx.fillPath()
    ctx.addPath(CGPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.setStrokeColor(NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.08).cgColor); ctx.setLineWidth(1); ctx.strokePath()
    text("首次打开", .systemFont(ofSize: 13.5, weight: .semibold), accent, x: 64, y: 316, width: 200, align: .left)
    let steps = [
        "1  在「应用程序」中按住 Control 点按 Sluice，选择「打开」，再点「打开」。",
        "2  若提示无法打开：前往「系统设置 › 隐私与安全性」，在底部点「仍要打开」。",
        "3  打开后按提示登录账户，并安装代理辅助程序。之后正常双击即可打开。",
    ]
    for (i, step) in steps.enumerated() {
        text(step, .systemFont(ofSize: 12.5, weight: .regular), ink2, x: 64, y: 342 + CGFloat(i) * 25, width: size.width - 128, align: .left)
    }

    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

let args = CommandLine.arguments
guard args.count >= 3 else { fatalError("usage: make-dmg-background.swift <out.png> <out@2x.png>") }
render(scale: 1, to: args[1])
render(scale: 2, to: args[2])
