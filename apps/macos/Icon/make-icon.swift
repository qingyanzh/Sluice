// Draws the Sluice app icon and writes an .iconset: a white trunk, a small gap, then a fork
// that opens into two routes — "-<", one stream dividing — on a midnight sapphire tile.
// Usage: swift make-icon.swift <out.iconset>
// Then: iconutil -c icns <out.iconset> -o Sluice.icns
import AppKit
import SwiftUI

let space = CGColorSpaceCreateDeviceRGB()
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(red: r, green: g, blue: b, alpha: a) }
func grad(_ c: [CGColor], _ l: [CGFloat]? = nil) -> CGGradient {
    CGGradient(colorsSpace: space, colors: c as CFArray, locations: l ?? (0..<c.count).map { CGFloat($0) / CGFloat(c.count - 1) })!
}
/// The macOS icon shape: a continuous-corner rounded rectangle, radius 185 on the 824 body.
/// The system draws a legacy icon inside a grey frame unless its outline matches this shape.
func squircle(_ r: CGRect) -> CGPath {
    RoundedRectangle(cornerRadius: r.width * 0.2248, style: .continuous).path(in: r).cgPath
}
var k: CGFloat = 1
func shadow(_ ctx: CGContext, _ dx: CGFloat, _ dy: CGFloat, _ blur: CGFloat, _ color: CGColor) {
    ctx.setShadow(offset: CGSize(width: dx * k, height: dy * k), blur: blur * k, color: color)
}
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = squircle(tile)

struct Palette {
    let name: String
    let top: CGColor, bottom: CGColor
    /// Light pooling in the upper right, and the hue of the glow behind the fork.
    let bloom: CGColor
    let shadow: CGColor
}
let sapphire = Palette(name: "sapphire", top: rgb(0.24, 0.51, 0.96), bottom: rgb(0.10, 0.22, 0.50),
                       bloom: rgb(0.40, 0.72, 1.00), shadow: rgb(0.00, 0.03, 0.20, 0.55))

// MARK: Geometry (1024 canvas, y up)


/// A stroke from `a` to `b` whose width changes from `wa` to `wb`, with round ends.
func taper(_ a: CGPoint, _ b: CGPoint, _ wa: CGFloat, _ wb: CGFloat) -> [CGPath] {
    let dx = b.x - a.x, dy = b.y - a.y, len = (dx * dx + dy * dy).squareRoot()
    let nx = -dy / len, ny = dx / len
    let body = CGMutablePath()
    body.move(to: CGPoint(x: a.x + nx * wa / 2, y: a.y + ny * wa / 2))
    body.addLine(to: CGPoint(x: b.x + nx * wb / 2, y: b.y + ny * wb / 2))
    body.addLine(to: CGPoint(x: b.x - nx * wb / 2, y: b.y - ny * wb / 2))
    body.addLine(to: CGPoint(x: a.x - nx * wa / 2, y: a.y - ny * wa / 2))
    body.closeSubpath()
    return [body,
            CGPath(ellipseIn: CGRect(x: a.x - wa / 2, y: a.y - wa / 2, width: wa, height: wa), transform: nil),
            CGPath(ellipseIn: CGRect(x: b.x - wb / 2, y: b.y - wb / 2, width: wb, height: wb), transform: nil)]
}

struct Glyph { let trunk: [CGPath]; let fork: [CGPath]; let split: CGPoint; let start: CGPoint }

/// A trunk, a small gap, then two branches from one point — all one even width.
func glyph(small: Bool) -> Glyph {
    let line: CGFloat = small ? 70 : 46
    let gap: CGFloat = small ? 32 : 28
    let reach = CGSize(width: 176, height: 152), trunkLength: CGFloat = 170
    let width = trunkLength + line + gap + reach.width
    let left = 512 - width / 2
    let start = CGPoint(x: left, y: 512)
    let trunkEnd = CGPoint(x: left + trunkLength, y: 512)
    let split = CGPoint(x: trunkEnd.x + line + gap, y: 512)
    let tipScale: CGFloat = 1
    let trunk = taper(start, trunkEnd, line, line)
    let fork = taper(split, CGPoint(x: split.x + reach.width, y: 512 + reach.height), line, line * tipScale)
        + taper(split, CGPoint(x: split.x + reach.width, y: 512 - reach.height), line, line * tipScale)
    return Glyph(trunk: trunk, fork: fork, split: split, start: start)
}

// MARK: Drawing

/// The pieces filled into a 1024 alpha mask: their union, whatever their winding.
func glyphMask(_ pieces: [CGPath]) -> CGImage {
    let px = max(64, Int(1024 * k))
    let m = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    m.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    m.setFillColor(gray: 0, alpha: 1); m.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    m.setFillColor(gray: 1, alpha: 1)
    for piece in pieces { m.addPath(piece); m.fillPath() }
    return m.makeImage()!
}

func drawIcon(_ ctx: CGContext, _ p: Palette, small: Bool) {
    // Tile and its drop shadow.
    ctx.saveGState(); shadow(ctx, 0, -12, 28, rgb(0, 0, 0, 0.30))
    ctx.addPath(shape); ctx.setFillColor(p.bottom); ctx.fillPath(); ctx.restoreGState()
    ctx.saveGState(); ctx.addPath(shape); ctx.clip()
    ctx.drawLinearGradient(grad([p.top, p.bottom]), start: CGPoint(x: 820, y: 924), end: CGPoint(x: 200, y: 100),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    // Light pooling in the upper right, a quiet shade in the lower left.
    ctx.drawRadialGradient(grad([p.bloom.copy(alpha: 0.42)!, p.bloom.copy(alpha: 0)!]), startCenter: CGPoint(x: 820, y: 860), startRadius: 0,
                           endCenter: CGPoint(x: 820, y: 860), endRadius: 560, options: [])
    ctx.drawRadialGradient(grad([rgb(0, 0, 0.05, 0.28), rgb(0, 0, 0.05, 0)]), startCenter: CGPoint(x: 160, y: 140), startRadius: 0,
                           endCenter: CGPoint(x: 160, y: 140), endRadius: 520, options: [])

    let g = glyph(small: small)
    // Glow where the stream divides.
    ctx.drawRadialGradient(grad([p.bloom.copy(alpha: 0.38)!, p.bloom.copy(alpha: 0)!]), startCenter: g.split, startRadius: 0,
                           endCenter: g.split, endRadius: 210, options: [])

    // Shadow from one transparency layer, so overlapping pieces cast a single shadow.
    ctx.saveGState(); shadow(ctx, 0, -8, 20, p.shadow); ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setFillColor(rgb(1, 1, 1)); for piece in g.trunk + g.fork { ctx.addPath(piece); ctx.fillPath() }
    ctx.endTransparencyLayer(); ctx.restoreGState()
    ctx.saveGState(); ctx.clip(to: CGRect(x: 0, y: 0, width: 1024, height: 1024), mask: glyphMask(g.trunk + g.fork))
    ctx.drawLinearGradient(grad([rgb(1, 1, 1), rgb(0.88, 0.93, 1)]), start: CGPoint(x: 0, y: 700), end: CGPoint(x: 0, y: 320), options: [])
    ctx.restoreGState()
    ctx.restoreGState()

    // Hairline rim: light on top, nearly gone at the bottom.
    ctx.saveGState(); ctx.addPath(shape); ctx.setLineWidth(3); ctx.replacePathWithStrokedPath(); ctx.clip()
    ctx.drawLinearGradient(grad([rgb(1, 1, 1, 0.40), rgb(1, 1, 1, 0.04)]), start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])
    ctx.restoreGState()
}

func render(_ px: Int, _ p: Palette) -> CGImage {
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    k = CGFloat(px) / 1024; ctx.scaleBy(x: k, y: k)
    drawIcon(ctx, p, small: px <= 64)
    return ctx.makeImage()!
}
func write(_ image: CGImage, _ path: String) {
    try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

// MARK: Output

let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        write(render(base * scale, sapphire), "\(out)/icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png")
    }
}
