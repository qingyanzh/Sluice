import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import SluiceApp

/// Snapshot images compared with recorded baselines.
///
/// Baselines live in `Snapshots/macos-<major>/` beside this file: text and controls draw
/// differently on each macOS release, so a baseline is only compared on the release that
/// recorded it. With baselines for this release the snapshot tests render and compare on
/// every run; an image differs when more than `tolerance` of its pixels change by more than
/// a small amount (antialiasing), and the actual and difference images are written to a
/// temporary folder named in the failure.
///
/// - `SLUICE_RECORD_SNAPSHOTS=1`: (re)records this release's baselines.
/// - `SLUICE_ACTION_SNAPSHOTS=<folder>`: also writes every image there, as before.
/// - `SLUICE_RETINA_SNAPSHOTS=<folder>`: also writes them at the display's full resolution (`@2x`),
///   to review finish that one pixel per point flattens.
enum SnapshotBaseline {
    /// Share of pixels allowed to differ. The sample data is fixed, so two runs differ only
    /// where AppKit draws a text field's focus or its text a fraction of a point apart (up to
    /// about 0.08% at the 14 pt body size); one changed character in a sheet title is about 0.13%.
    static let tolerance = 0.001
    /// A channel difference at or below this is antialiasing, not a change.
    static let channelSlack = 24

    static var release: String { "macos-\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)" }
    static var directory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Snapshots/\(release)")
    }
    static var recording: Bool { ProcessInfo.processInfo.environment["SLUICE_RECORD_SNAPSHOTS"] == "1" }
    static var exportFolder: URL? {
        ProcessInfo.processInfo.environment["SLUICE_ACTION_SNAPSHOTS"].map { URL(fileURLWithPath: $0) }
    }
    /// `SLUICE_RETINA_SNAPSHOTS=<folder>`: also writes every image at full resolution, for review.
    static var retinaFolder: URL? {
        ProcessInfo.processInfo.environment["SLUICE_RETINA_SNAPSHOTS"].map { URL(fileURLWithPath: $0) }
    }
    /// Whether the snapshot tests should render at all.
    static var active: Bool {
        recording || exportFolder != nil || retinaFolder != nil || FileManager.default.fileExists(atPath: directory.path)
    }

    /// AppKit and SwiftUI cache scroll metrics on first use. Render in a fresh XCTest
    /// process so unrelated layout tests cannot choose a different adaptive grid width.
    @MainActor static func runIsolated(_ test: String, in testCase: AnyClass, scrollbars: String = "WhenScrolling",
                                       file: StaticString = #filePath, line: UInt = #line) throws -> Bool {
        let marker = "SLUICE_SNAPSHOT_RENDER \(test)"
        if ProcessInfo.processInfo.environment["SLUICE_SNAPSHOT_CHILD"] == "1" {
            print(marker)
            return false
        }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-snapshot-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        // The Mac's own clock setting is not the picture's: read once as the process starts, so
        // given at launch (with 24-hour time forced in System Settings, times read “09:31:00”
        // instead of the baselines' “9:31:00 AM”, 12-17).
        process.arguments = ["xctest", "-AppleShowScrollBars", scrollbars, "-AppleICUForce24HourTime", "NO", "-XCTest", "SluiceAppTests.\(test)",
                             Bundle(for: testCase).bundleURL.path]
        var environment = ProcessInfo.processInfo.environment
        environment["SLUICE_SNAPSHOT_CHILD"] = "1"
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        try process.run()
        // Every page in light and dark at two widths took 122 s on 12-17 (the 120 s limit cut a
        // passing run): room for the page list to grow, still a stop for a real hang.
        let deadline = Date().addingTimeInterval(240)
        while process.isRunning && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        if process.isRunning {
            process.terminate()
            let grace = Date().addingTimeInterval(1)
            while process.isRunning && Date() < grace { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            XCTFail("snapshot renderer timed out; see \(log.path)", file: file, line: line)
        } else {
            // The log lives on the machine that ran the test (a CI VM is deleted afterwards), so
            // the child's own failures go into the message.
            let errors = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
                .filter { $0.contains(": error: ") }.suffix(5).joined(separator: "\n")
            XCTAssertEqual(process.terminationStatus, 0, "snapshot renderer failed; see \(log.path)\n\(errors)", file: file, line: line)
            XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains(marker),
                          "snapshot test was not selected; see \(log.path)", file: file, line: line)
        }
        return true
    }

    /// Install before the first AppKit control, including dialog-only test runs.
    @MainActor static func prepare() -> () -> Void {
        FontLineHeights.pin
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var values = previous
        values["AppleShowScrollBars"] = "WhenScrolling"
        defaults.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
        // The log table's saved columns are the test process's own preferences: another test
        // that resized them would show in the picture.
        let savedColumns = NativeLogTable.savedColumns
        NativeLogTable.savedColumns = nil
        return {
            defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain)
            NativeLogTable.savedColumns = savedColumns
        }
    }

    /// No animations: an image taken halfway through a fade or a move differs on every run.
    static func still(_ transaction: inout Transaction) {
        transaction.disablesAnimations = true
        transaction.animation = nil
    }

    /// `SLUICE_LIVE_CAPTURE=<folder>`: also shows each window on screen and captures it with
    /// `screencapture`, the only way to see Liquid Glass: the window server composites the
    /// glass, so `cacheDisplay` draws it as nothing. Review only; never compared.
    static let liveFolder: URL? = ProcessInfo.processInfo.environment["SLUICE_LIVE_CAPTURE"].map { URL(fileURLWithPath: $0) }

    /// One window for every held capture: accessibility-based capture tools enumerate a test
    /// process's windows once, so in live mode every fixture is laid out in this same window.
    @MainActor private static var reviewWindow: NSWindow?

    /// The window a fixture is laid out in: a new one, or in live mode the shared review window.
    @MainActor static func window(width: CGFloat, height: CGFloat) -> NSWindow {
        let rect = NSRect(x: -10000, y: -10000, width: width, height: height)
        guard liveFolder != nil else { return NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false) }
        let review = reviewWindow ?? NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        review.isReleasedWhenClosed = false
        review.setContentSize(NSSize(width: width, height: height))
        reviewWindow = review
        return review
    }

    @MainActor static func liveCapture(_ window: NSWindow, name: String) {
        guard let folder = liveFolder, let screen = NSScreen.main else { return }
        window.title = name
        window.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.maxY - 40))
        // Active, as the user sees it: an inactive window draws the accent grey, which hid
        // solid-blue segments and toggles from every review until a user's screenshot showed them.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l\(window.windowNumber)", folder.appendingPathComponent("\(name).png").path]
        try? process.run()
        process.waitUntilExit()
        // Without Screen Recording permission screencapture writes nothing: hold the window
        // on screen, named in `current`, until a reviewer's capture tool writes `<name>.done`.
        if process.terminationStatus != 0 {
            try? "\(name) \(window.windowNumber)".write(to: folder.appendingPathComponent("current"), atomically: true, encoding: .utf8)
            let done = folder.appendingPathComponent("\(name).done")
            // Pump events while held, so a person can click the window to make it the active
            // one (accent and glass then show as in the running app), hover and press.
            NSApp.setActivationPolicy(.regular)
            NSApp.finishLaunching()
            let deadline = Date().addingTimeInterval(1800)
            while Date() < deadline, !FileManager.default.fileExists(atPath: done.path) {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.2), inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
            }
        }
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    }

    /// Lays `view` out and runs the main run loop until it has stopped changing: its fitting
    /// size, its own size (a fitted sheet resizes its window a turn after it measures its
    /// content) and the pixels it draws stay the same for two rounds in a row, and `ready`
    /// holds (work a fixture started, such as an IP lookup, has finished). A view that loads
    /// state in `.task` changes what it draws without changing its size: waiting on the size
    /// alone captured some fixtures before their first load had landed, and others after.
    /// At most five seconds by the wall clock (a round's drawing can take long on a busy
    /// machine, so a count of rounds could run far past it); a fixture that never settles is
    /// reported by name, not passed.
    @MainActor @discardableResult
    static func settle(_ view: NSView, fixture: String, until ready: () -> Bool = { true },
                       file: StaticString = #filePath, line: UInt = #line) -> Bool {
        // AppKit caches the preferred style when the first scroll view is created.
        // Another test may get there before this fixture's volatile defaults. Match
        // the app's overlay setting on these private views, never on system preferences.
        func overlays(_ node: NSView) {
            if let scroll = node as? NSScrollView { scroll.scrollerStyle = .overlay }
            node.subviews.forEach(overlays)
        }
        var last: Frame?, steady = 0
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            overlays(view)
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            view.layoutSubtreeIfNeeded()
            let frame = Frame(fitting: view.fittingSize, size: view.bounds.size, pixels: pixels(of: view))
            steady = frame == last && ready() ? steady + 1 : 0
            last = frame
            if steady >= 2 { return true }
        }
        XCTFail("snapshot fixture “\(fixture)” did not settle: it kept changing (or was still busy) for five seconds", file: file, line: line)
        return false
    }

    /// What one settling round saw.
    private struct Frame: Equatable {
        let fitting: NSSize
        let size: NSSize
        let pixels: Data?
    }

    /// The pixels `view` draws now.
    @MainActor private static func pixels(of view: NSView) -> Data? {
        guard view.bounds.width > 0, view.bounds.height > 0,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let bytes = bitmap.bitmapData else { return nil }
        return Data(bytes: bytes, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }

    /// Exports, records or compares one rendered image.
    static func check(_ rendered: NSBitmapImageRep, name: String, compare: Bool = true, file: StaticString = #filePath, line: UInt = #line) throws {
        // Kept and compared at one pixel per point: a Retina image would make each recording
        // add tens of megabytes to the repository, and layout or colour changes show at 1x too.
        let bitmap = try XCTUnwrap(pointSized(rendered), file: file, line: line)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]), file: file, line: line)
        if let folder = exportFolder { try png.write(to: folder.appendingPathComponent("\(name).png")) }
        // For reviewing finish (rims, sheens, shadows, glass), which one pixel per point flattens:
        // the image as rendered, at the display's full resolution. Never compared or recorded.
        if let folder = retinaFolder, let full = rendered.representation(using: .png, properties: [:]) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try full.write(to: folder.appendingPathComponent("\(name)@2x.png"))
        }
        // A whole-window review can contain live system state; only export it.
        guard compare else { return }
        let baseline = directory.appendingPathComponent("\(name).png")
        if recording {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: baseline)
            return
        }
        let out = reviewFolder
        guard let data = try? Data(contentsOf: baseline), let expected = NSBitmapImageRep(data: data) else {
            // No baseline yet: a new view. Not a failure, but listed for review (and `--accept`).
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            try png.write(to: out.appendingPathComponent("\(name)-actual.png"))
            try comparison(before: nil, after: rendered, box: nil)?.write(to: out.appendingPathComponent("\(name)-change.png"))
            try note("new\t\(name)\t1\t-", in: out)
            return
        }
        let result = difference(expected, bitmap)
        guard result.share > tolerance else { return }
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try png.write(to: out.appendingPathComponent("\(name)-actual.png"))
        if let diff = result.image?.representation(using: .png, properties: [:]) { try diff.write(to: out.appendingPathComponent("\(name)-diff.png")) }
        // Only the changed region, before and after, at the display's full resolution: what a
        // reviewer needs to look at, without re-reading the unchanged rest of the page.
        try comparison(before: expected, after: rendered, box: result.box)?.write(to: out.appendingPathComponent("\(name)-change.png"))
        let box = result.box.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height))" } ?? "size"
        try note(String(format: "changed\t%@\t%.5f\t%@", name, result.share, box), in: out)
        XCTFail(String(format: "snapshot %@ differs from its baseline: %.3f%% of pixels (allowed %.3f%%); see %@", name,
                       result.share * 100, tolerance * 100, out.path), file: file, line: line)
    }

    /// Where differing images and the review list go: `SLUICE_REVIEW_DIR`, else a temporary folder.
    static var reviewFolder: URL {
        ProcessInfo.processInfo.environment["SLUICE_REVIEW_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("sluice-snapshots", isDirectory: true)
    }

    /// One line of `changes.tsv` (kind, name, share, box in points), read by `scripts/ui/review.py`.
    /// Each renderer runs in its own process, so lines are appended, never rewritten.
    private static func note(_ line: String, in folder: URL) throws {
        let list = folder.appendingPathComponent("changes.tsv")
        if !FileManager.default.fileExists(atPath: list.path) { FileManager.default.createFile(atPath: list.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: list)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }

    /// The changed region of `before` (a one-pixel-per-point baseline, enlarged) beside the same
    /// region of `after` as rendered, with some surroundings for context; the whole images when
    /// `box` is nil. `before` nil: only `after`, for a view without a baseline.
    static func comparison(before: NSBitmapImageRep?, after: NSBitmapImageRep, box: NSRect?) -> Data? {
        let points = after.size
        guard points.width > 0, points.height > 0 else { return nil }
        let scale = CGFloat(after.pixelsWide) / points.width
        let margin: CGFloat = 32
        var region = NSRect(origin: .zero, size: points)
        if let box, before != nil {
            region = box.insetBy(dx: -margin, dy: -margin).intersection(NSRect(origin: .zero, size: points))
        }
        // Images are drawn bottom-up; the box was measured top-down.
        let source = NSRect(x: region.minX, y: points.height - region.maxY, width: region.width, height: region.height)
        let gap: CGFloat = 24, label: CGFloat = 28
        let panels = before == nil ? 1 : 2
        let width = Int(region.width * scale) * panels + Int(gap * scale) * (panels - 1)
        let height = Int((region.height + label) * scale)
        guard let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: width * 4, bitsPerPixel: 32),
              let context = NSGraphicsContext(bitmapImageRep: canvas) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        NSColor(white: 0.5, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13 * scale, weight: .semibold),
                                                         .foregroundColor: NSColor.white]
        let panelWidth = region.width * scale
        for (index, image) in [before, after].compactMap({ $0 }).enumerated() {
            let x = CGFloat(index) * (panelWidth + gap * scale)
            let imagePoints = image.size.width > 0 ? image.size : points
            // The baseline may be a different size when the layout changed: take what overlaps.
            let from = source.intersection(NSRect(origin: .zero, size: imagePoints))
            // `from` is in the image's points, whatever its pixel density.
            image.draw(in: NSRect(x: x, y: (region.height - from.height) * scale, width: from.width * scale, height: from.height * scale), from: from,
                       operation: .copy, fraction: 1, respectFlipped: false, hints: nil)
            let title = panels == 1 ? "新增（无基线）" : (index == 0 ? "之前" : "之后")
            (title as NSString).draw(at: NSPoint(x: x + 6 * scale, y: region.height * scale + 6 * scale), withAttributes: attributes)
        }
        NSGraphicsContext.restoreGraphicsState()
        canvas.size = NSSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)
        return canvas.representation(using: .png, properties: [:])
    }

    /// The share of pixels that differ, an image marking them and the box around them in points
    /// from the top left (image and box nil when the sizes differ: every pixel counts as changed).
    static func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> (share: Double, image: NSBitmapImageRep?, box: NSRect?) {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh,
              let a = rgba(a), let b = rgba(b) else { return (1, nil, nil) }
        let width = a.pixelsWide, height = a.pixelsHigh
        guard let marks = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: width * 4, bitsPerPixel: 32),
              let pa = a.bitmapData, let pb = b.bitmapData, let pm = marks.bitmapData else { return (1, nil, nil) }
        var changed = 0, minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width {
                let i = y * a.bytesPerRow + x * 4, j = y * b.bytesPerRow + x * 4, k = y * width * 4 + x * 4
                let differs = (0..<4).contains { abs(Int(pa[i + $0]) - Int(pb[j + $0])) > channelSlack }
                if differs {
                    changed += 1
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                }
                pm[k] = differs ? 255 : pa[i] / 4; pm[k + 1] = differs ? 0 : pa[i + 1] / 4
                pm[k + 2] = differs ? 0 : pa[i + 2] / 4; pm[k + 3] = 255
            }
        }
        let box = maxX < 0 ? nil : NSRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        return (Double(changed) / Double(max(1, width * height)), marks, box)
    }

    /// The image as 8-bit RGBA, whatever layout it was drawn in.
    private static func rgba(_ rep: NSBitmapImageRep) -> NSBitmapImageRep? {
        redrawn(rep, width: rep.pixelsWide, height: rep.pixelsHigh)
    }

    /// The image at one pixel per point.
    private static func pointSized(_ rep: NSBitmapImageRep) -> NSBitmapImageRep? {
        redrawn(rep, width: max(1, Int(rep.size.width.rounded())), height: max(1, Int(rep.size.height.rounded())))
    }

    private static func redrawn(_ rep: NSBitmapImageRep, width: Int, height: Int) -> NSBitmapImageRep? {
        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: width * 4, bitsPerPixel: 32),
              let context = NSGraphicsContext(bitmapImageRep: out) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        rep.draw(in: NSRect(x: 0, y: 0, width: width, height: height), from: .zero, operation: .copy, fraction: 1,
                 respectFlipped: false, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        out.size = NSSize(width: width, height: height)
        return out
    }
}

/// Keeps every font whose line height SwiftUI has looked up alive for the rest of the process.
///
/// SwiftUI sizes a text field from its font's line height (`VerticalTextField.updateLimits`:
/// lines × line height + the cell's inset), and remembers the last three answers in
/// `NSFont.Storage.cache`, an `InlineCache<3, ObjectIdentifier, CGFloat>`. The key is the font's
/// address, and the cache does not keep the font. The fonts it is asked about are transient: a
/// fixture's 13 pt body font is freed once later fixtures have pushed it out of SwiftUI's font
/// cache, and the next 12 pt code font can be allocated at the same address while the old entry
/// is still among the three. The code field then gets the 13 pt line height (16 instead of 15):
/// `sheet-batch-edit` one point taller, `sheet-add-node` four (four reserved lines), text
/// unchanged. Only fields whose font differs from the one freed before them can show it,
/// and only when the allocator reuses that address, so it came and went between runs.
///
/// The cache asks `NSLayoutManager.defaultLineHeight(for:)` on a miss, with the key font. Holding
/// that font means no key address is ever reused, so every answer belongs to its font.
private enum FontLineHeights {
    nonisolated(unsafe) static var fonts: [ObjectIdentifier: NSFont] = [:]

    static let pin: Void = {
        let selector = #selector(NSLayoutManager.defaultLineHeight(for:))
        guard let original = class_getInstanceMethod(NSLayoutManager.self, selector),
              let pinning = class_getInstanceMethod(NSLayoutManager.self, #selector(NSLayoutManager.snapshotPinnedLineHeight(for:)))
        else { return }
        method_exchangeImplementations(original, pinning)
    }()
}

extension NSLayoutManager {
    /// Exchanged with `defaultLineHeight(for:)` by `FontLineHeights.pin`; calls the original.
    @objc fileprivate func snapshotPinnedLineHeight(for font: NSFont) -> CGFloat {
        FontLineHeights.fonts[ObjectIdentifier(font)] = font
        return snapshotPinnedLineHeight(for: font)
    }
}
