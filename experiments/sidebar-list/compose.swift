// Crops the sidebar out of window screenshots and lays images side by side with captions.
// usage: swift compose.swift out.png [height] -- label=path[@cropWidthPx] ...
// A crop takes the left `cropWidthPx` pixels (the sidebar) of a 2x window screenshot and halves it
// to points, so it matches the 1x snapshot of Sluice's sidebar.
import AppKit

var args = Array(CommandLine.arguments.dropFirst())
let out = args.removeFirst()
var targetHeight: CGFloat = 0
if let h = args.first, let v = Double(h) { targetHeight = CGFloat(v); args.removeFirst() }
if args.first == "--" { args.removeFirst() }

struct Item { let label: String; let image: NSImage }
var items: [Item] = []
for a in args {
    let parts = a.split(separator: "=", maxSplits: 1).map(String.init)
    var path = parts[1]
    var crop: CGFloat? = nil
    if let at = path.lastIndex(of: "@") { crop = CGFloat(Double(path[path.index(after: at)...])!); path = String(path[..<at]) }
    guard let rep = NSImageRep(contentsOfFile: path) as? NSBitmapImageRep, let cg = rep.cgImage else { fatalError("cannot read \(path)") }
    var img = cg
    var scale: CGFloat = 1
    if let crop {
        img = cg.cropping(to: CGRect(x: 0, y: 0, width: crop, height: CGFloat(cg.height)))!
        scale = 0.5
    }
    let ns = NSImage(cgImage: img, size: NSSize(width: CGFloat(img.width) * scale, height: CGFloat(img.height) * scale))
    items.append(Item(label: parts[0], image: ns))
}

let gap: CGFloat = 16, captionH: CGFloat = 28
let h = targetHeight > 0 ? targetHeight : items.map(\.image.size.height).max()!
let widths = items.map { $0.image.size.width * min(1, h / $0.image.size.height) }
let W = widths.reduce(0, +) + gap * CGFloat(items.count + 1)
let H = h + captionH + gap
let scaleOut: CGFloat = 2
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * scaleOut), pixelsHigh: Int(H * scaleOut), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: W, height: H)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor(white: 0.5, alpha: 1).setFill()
NSRect(x: 0, y: 0, width: W, height: H).fill()
var x = gap
for (i, it) in items.enumerated() {
    let w = widths[i]
    let ih = it.image.size.height * min(1, h / it.image.size.height)
    it.image.draw(in: NSRect(x: x, y: H - captionH - ih, width: w, height: ih))
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
    (it.label as NSString).draw(in: NSRect(x: x, y: H - captionH + 6, width: w + gap, height: 18), withAttributes: attrs)
    x += w + gap
}
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out) \(Int(W))x\(Int(H)) pt")
