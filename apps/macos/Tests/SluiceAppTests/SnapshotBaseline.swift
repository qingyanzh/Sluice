import AppKit
import Darwin
import SwiftUI
import XCTest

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
    @MainActor static func runIsolated(_ test: String, in testCase: AnyClass,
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
        process.arguments = ["xctest", "-AppleShowScrollBars", "WhenScrolling", "-XCTest", "SluiceAppTests.\(test)",
                             Bundle(for: testCase).bundleURL.path]
        var environment = ProcessInfo.processInfo.environment
        environment["SLUICE_SNAPSHOT_CHILD"] = "1"
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let deadline = Date().addingTimeInterval(120)
        while process.isRunning && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        if process.isRunning {
            process.terminate()
            let grace = Date().addingTimeInterval(1)
            while process.isRunning && Date() < grace { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            XCTFail("snapshot renderer timed out; see \(log.path)", file: file, line: line)
        } else {
            XCTAssertEqual(process.terminationStatus, 0, "snapshot renderer failed; see \(log.path)", file: file, line: line)
            XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains(marker),
                          "snapshot test was not selected; see \(log.path)", file: file, line: line)
        }
        return true
    }

    /// Install before the first AppKit control, including dialog-only test runs.
    @MainActor static func prepare() -> () -> Void {
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var values = previous
        values["AppleShowScrollBars"] = "WhenScrolling"
        defaults.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
        return { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
    }

    /// No animations: an image taken halfway through a fade or a move differs on every run.
    static func still(_ transaction: inout Transaction) {
        transaction.disablesAnimations = true
        transaction.animation = nil
    }

    /// Lays `view` out until its fitting size stays the same for two rounds (text views settle
    /// their height over a few run-loop turns), at most about three seconds.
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
        window.orderFrontRegardless()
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

    @MainActor static func settle(_ view: NSView) {
        // AppKit caches the preferred style when the first scroll view is created.
        // Another test may get there before this fixture's volatile defaults. Match
        // the app's overlay setting on these private views, never on system preferences.
        func overlays(_ node: NSView) {
            if let scroll = node as? NSScrollView { scroll.scrollerStyle = .overlay }
            node.subviews.forEach(overlays)
        }
        var last = NSSize.zero, steady = 0
        for _ in 0..<60 {
            overlays(view)
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let size = view.fittingSize
            steady = size == last ? steady + 1 : 0
            last = size
            if steady >= 2 { break }
        }
        view.layoutSubtreeIfNeeded()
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
        guard let data = try? Data(contentsOf: baseline), let expected = NSBitmapImageRep(data: data) else { return }
        let result = difference(expected, bitmap)
        guard result.share > tolerance else { return }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try png.write(to: out.appendingPathComponent("\(name)-actual.png"))
        if let diff = result.image?.representation(using: .png, properties: [:]) { try diff.write(to: out.appendingPathComponent("\(name)-diff.png")) }
        XCTFail(String(format: "snapshot %@ differs from its baseline: %.3f%% of pixels (allowed %.3f%%); see %@", name,
                       result.share * 100, tolerance * 100, out.path), file: file, line: line)
    }

    /// The share of pixels that differ, and an image marking them (nil when the sizes differ:
    /// every pixel counts as changed).
    static func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> (share: Double, image: NSBitmapImageRep?) {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh,
              let a = rgba(a), let b = rgba(b) else { return (1, nil) }
        let width = a.pixelsWide, height = a.pixelsHigh
        guard let marks = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: width * 4, bitsPerPixel: 32),
              let pa = a.bitmapData, let pb = b.bitmapData, let pm = marks.bitmapData else { return (1, nil) }
        var changed = 0
        for y in 0..<height {
            for x in 0..<width {
                let i = y * a.bytesPerRow + x * 4, j = y * b.bytesPerRow + x * 4, k = y * width * 4 + x * 4
                let differs = (0..<4).contains { abs(Int(pa[i + $0]) - Int(pb[j + $0])) > channelSlack }
                if differs { changed += 1 }
                pm[k] = differs ? 255 : pa[i] / 4; pm[k + 1] = differs ? 0 : pa[i + 1] / 4
                pm[k + 2] = differs ? 0 : pa[i + 2] / 4; pm[k + 3] = 255
            }
        }
        return (Double(changed) / Double(max(1, width * height)), marks)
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
