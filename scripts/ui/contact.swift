// One overview sheet of many change images, for a first look at a broad change.
// swift scripts/ui/contact.swift <out.png> <image>...
import AppKit

let arguments = CommandLine.arguments.dropFirst()
guard let output = arguments.first else { exit(2) }
let images = arguments.dropFirst().compactMap { path -> (String, NSImage)? in
    NSImage(contentsOfFile: path).map { (URL(fileURLWithPath: path).lastPathComponent.replacingOccurrences(of: "-change.png", with: ""), $0) }
}
let cell = NSSize(width: 560, height: 300), label: CGFloat = 20, columns = 3
let rows = (images.count + columns - 1) / columns
let size = NSSize(width: cell.width * CGFloat(columns), height: (cell.height + label) * CGFloat(rows))
guard let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: canvas) else { exit(1) }
NSGraphicsContext.current = context
NSColor(white: 0.35, alpha: 1).setFill()
NSRect(origin: .zero, size: size).fill()
let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
for (index, (name, image)) in images.enumerated() {
    let column = index % columns, row = index / columns
    let origin = NSPoint(x: CGFloat(column) * cell.width, y: size.height - CGFloat(row + 1) * (cell.height + label))
    let fit = min((cell.width - 12) / image.size.width, (cell.height - 8) / image.size.height, 1)
    let drawn = NSSize(width: image.size.width * fit, height: image.size.height * fit)
    image.draw(in: NSRect(x: origin.x + 6, y: origin.y + cell.height - drawn.height, width: drawn.width, height: drawn.height))
    (name as NSString).draw(at: NSPoint(x: origin.x + 6, y: origin.y + cell.height + 3), withAttributes: attributes)
}
NSGraphicsContext.current = nil
try? canvas.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output))
