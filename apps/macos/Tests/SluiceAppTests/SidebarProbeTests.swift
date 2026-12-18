import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp
import SluiceMenuKit

/// Review only: the system's own sidebar next to Sluice's, in the same kind of window, so the
/// two can be compared on the macOS this runs on. Runs when SLUICE_SIDEBAR_PROBE names a folder;
/// writes vanilla.png and sluice.png (and -dark) there and prints the views under each sidebar column.
@MainActor final class SidebarProbeTests: XCTestCase {
    @MainActor func testSystemSidebarNextToSluices() throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_SIDEBAR_PROBE"].map({ URL(fileURLWithPath: $0) }) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        NSApplication.shared.setActivationPolicy(.regular)
        let vanilla = AnyView(VanillaSplit())
        let sluice = AnyView(MainView().themeRoot().defaultAppStorage(defaults).environment(core)
            .environment(\.locale, Locale(identifier: "zh_Hans_CN")))
        let appearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = appearance }
        for (name, root, dark) in [("vanilla", vanilla, false), ("sluice", sluice, false), ("vanilla-dark", vanilla, true), ("sluice-dark", sluice, true)] {
            NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defaults.set(dark ? "dark" : "light", forKey: "appearance")
            let controller = NSHostingController(rootView: root)
            controller.sceneBridgingOptions = [.toolbars, .title]
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 1100, height: 700))
            if let screen = NSScreen.screens.first {
                window.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.maxY - 40))
            }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(2.5))
            func views(_ v: NSView, depth: Int) -> [String] {
                guard depth < 9 else { return [] }
                let f = v.convert(v.bounds, to: nil)
                let line = String(repeating: "  ", count: depth) + "\(type(of: v)) x\(Int(f.minX)) y\(Int(f.minY)) w\(Int(f.width)) h\(Int(f.height))"
                return [line] + v.subviews.flatMap { views($0, depth: depth + 1) }
            }
            if let split = window.contentView.flatMap({ @MainActor v -> NSSplitView? in
                @MainActor func find(_ v: NSView) -> NSSplitView? { if let split = v as? NSSplitView { return split }; return v.subviews.lazy.compactMap(find).first }
                return find(v)
            }) {
                print("PROBE \(name) split \(type(of: split)) vertical=\(split.isVertical) divider=\(split.dividerThickness)")
                if let first = split.subviews.first { views(first, depth: 0).prefix(40).forEach { print("PROBE \(name) \($0)") } }
            } else {
                print("PROBE \(name) no NSSplitView")
                views(window.contentView!, depth: 0).prefix(60).forEach { print("PROBE \(name) \($0)") }
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l\(window.windowNumber)", folder.appendingPathComponent("\(name).png").path]
            try process.run()
            process.waitUntilExit()
            window.close()
        }
    }
}

/// The plainest sidebar the system gives: a split view, a sidebar list with two sections.
private struct VanillaSplit: View {
    @State private var selection: String? = "节点"
    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section { Label("活动", systemImage: "gauge.with.needle").tag("活动") }
                Section("代理") {
                    Label("策略", systemImage: "signpost.right").tag("策略")
                    Label("节点", systemImage: "globe.asia.australia").tag("节点")
                    Label("规则", systemImage: "line.3.horizontal.decrease.circle").tag("规则")
                }
                Section("高级") {
                    Label("规则集", systemImage: "tray.2").tag("规则集")
                    Label("DNS", systemImage: "network").tag("DNS")
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)
        } detail: {
            Text("内容").frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar { ToolbarItem { Button("刷新", systemImage: "arrow.clockwise") {} } }
        }
        .frame(minWidth: 900, minHeight: 640)
    }
}

/// Review only: the status menu's latency badges in both appearances, on the menu's own glass
/// colour, when SLUICE_BADGE_PROBE names a file (a PNG).
@MainActor final class LatencyBadgeProbeTests: XCTestCase {
    @MainActor func testBadgesInBothAppearances() throws {
        guard let path = ProcessInfo.processInfo.environment["SLUICE_BADGE_PROBE"] else { return }
        let samples: [(String, Int?)] = [("86 ms", 86), ("412 ms", 412), ("1,234 ms", 1234), ("失败", -1), ("—", nil), ("正在测试…", nil)]
        let size = NSSize(width: 300, height: CGFloat(samples.count) * 26 + 16)
        let image = NSImage(size: NSSize(width: size.width * 2, height: size.height))
        image.lockFocus()
        for (column, name) in [NSAppearance.Name.aqua, .darkAqua].enumerated() {
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                NSRect(x: CGFloat(column) * size.width, y: 0, width: size.width, height: size.height).fill()
                for (row, sample) in samples.enumerated() {
                    let y = size.height - 8 - CGFloat(row + 1) * 26 + 5
                    NSAttributedString(string: "香港 0\(row + 1)", attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.labelColor])
                        .draw(at: NSPoint(x: CGFloat(column) * size.width + 28, y: y))
                    let badge = MenuLatencyBadge.image(sample.0, milliseconds: sample.1)
                    badge.draw(in: NSRect(x: CGFloat(column) * size.width + 240 - badge.size.width, y: y, width: badge.size.width, height: badge.size.height))
                }
            }
        }
        image.unlockFocus()
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }
}
