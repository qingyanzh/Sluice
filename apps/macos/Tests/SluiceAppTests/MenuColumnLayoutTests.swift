import SluiceMenuKit
import AppKit
import XCTest
@testable import SluiceApp

final class MenuColumnLayoutTests: XCTestCase {
    @MainActor func testMenuMinimumsKeepOrdinaryRatesAndLatenciesAtOneWidth() throws {
        var rootWidths: [CGFloat] = []
        var policyWidths: [CGFloat] = []
        for (speed, latency) in [("0 KB/s", "未测试"), ("999 KB/s", "287 ms"), ("1 MB/s", "99999 ms"), ("0 KB/s", "正在测试…")] {
            let root = NSMenu(); root.autoenablesItems = false
            root.minimumWidth = MenuBarStatusItem.mainMinimumWidth
            let process = NSMenuItem(title: "Google Chrome Helper (Aperitif)", action: nil, keyEquivalent: "")
            process.image = NSImage(size: NSSize(width: 16, height: 16)); root.addItem(process)
            MenuBarStatusItem.alignRightColumn(of: root, [.init(item: process, name: process.title, detail: speed)])
            rootWidths.append(root.size.width)
            let submenu = NSMenu(); submenu.autoenablesItems = false
            submenu.minimumWidth = MenuBarStatusItem.policyMinimumWidth
            let node = NSMenuItem(title: "🇭🇰 Hong Kong | 01", action: nil, keyEquivalent: "")
            node.image = NSImage(size: NSSize(width: 12, height: 12)); submenu.addItem(node)
            MenuBarStatusItem.alignRightColumn(of: submenu, [.init(item: node, name: node.title, detail: latency)])
            policyWidths.append(submenu.size.width)
        }
        XCTAssertEqual(Set(rootWidths).count, 1, "Opening the menu with a different rate must not change its normal width")
        XCTAssertEqual(Set(policyWidths).count, 1, "Test start, completion and latency digit changes must not resize the submenu")
        XCTAssertGreaterThanOrEqual(rootWidths[0], MenuBarStatusItem.mainMinimumWidth)
        XCTAssertGreaterThanOrEqual(policyWidths[0], MenuBarStatusItem.policyMinimumWidth)
    }

    @MainActor func testValuesUseTheSameTrailingEdgeWithAndWithoutIcons() throws {
        let menu = NSMenu(); menu.autoenablesItems = false
        let group = NSMenuItem(title: "SSRDog", action: nil, keyEquivalent: "")
        group.submenu = NSMenu(title: "SSRDog")
        let process = MenuBarAction(title: "Google Chrome Helper (Aperitif)", key: "", action: {})
        process.image = NSImage(size: NSSize(width: 16, height: 16))
        let proxy = MenuBarAction(title: "设置为系统代理", key: "s", action: {})
        let quality = NSMenuItem(title: "网络质量", action: nil, keyEquivalent: "")
        let profiles = NSMenuItem(title: "切换配置", action: nil, keyEquivalent: "")
        profiles.submenu = NSMenu(title: "切换配置")
        for item in [group, process, proxy, quality, profiles] { menu.addItem(item) }
        MenuBarStatusItem.alignRightColumn(of: menu, [
            .init(item: group, name: "SSRDog", detail: "🇭🇰 Hong Kong | 01"),
            .init(item: process, name: process.menuTitle, detail: "0 KB/s"),
            .init(item: quality, name: "网络质量", detail: "274 ms"),
        ])
        let views = try [group, process, proxy, quality].map { try XCTUnwrap($0.view as? MenuColumnView) }
        for view in views {
            XCTAssertEqual(view.detailRect.maxX, views[0].detailRect.maxX, accuracy: 0.01)
            XCTAssertEqual(view.arrowRect.minX - view.detailRect.maxX, 9, accuracy: 0.01,
                           "Measure the value-to-arrow gap, not just alignment within the title")
            XCTAssertGreaterThanOrEqual(view.detailRect.minX - view.nameRect.maxX, 24)
            XCTAssertEqual(view.frame.width, menu.size.width, accuracy: 1, "No additional native title/arrow gutter")
        }
        XCTAssertEqual(views[1].nameRect.minX - views[0].nameRect.minX, 22)
        XCTAssertEqual(proxy.title, "设置为系统代理")
        XCTAssertNil(proxy.attributedTitle)
        let profileView = try XCTUnwrap(profiles.view as? MenuColumnView)
        XCTAssertEqual(profileView.arrowRect, views[0].arrowRect, "Unadorned submenu rows must share the same arrow column")
    }

    @MainActor func testLatencyUpdateRetainsViewsWidthAndCompactTrailingMargin() throws {
        let menu = NSMenu(); menu.autoenablesItems = false
        let control = NSMenuItem(title: "测试延迟", action: nil, keyEquivalent: "")
        control.view = MenuLatencyTestView(isTesting: { false }, failure: { false }, action: {})
        menu.addItem(control)
        let names = ["DIRECT", "🇭🇰 Hong Kong", "🇺🇸 United States", "🇬🇧 Great Britain"]
        let items = names.map { name in
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.image = NSImage(size: NSSize(width: 12, height: 12))
            menu.addItem(item); return item
        }
        var width: CGFloat?
        var previous: [MenuColumnView] = []
        for latencies: [Int?] in [[nil, nil, nil, nil], [160, 1462, -1, 245], [0, 8, 99999, -1]] {
            let rows = zip(items.indices, latencies).map { index, latency in
                MenuBarStatusItem.RightColumn(item: items[index], name: names[index], detail: latencyText(latency), color: .systemRed,
                                               rowHeight: MenuColumnView.policyRowHeight)
            }
            MenuBarStatusItem.alignRightColumn(of: menu, rows)
            if let width { XCTAssertEqual(menu.size.width, width, accuracy: 1) }
            else { width = menu.size.width }
            let views = try items.map { try XCTUnwrap($0.view as? MenuColumnView) }
            for (index, view) in views.enumerated() {
                XCTAssertEqual(view.detail, latencyText(latencies[index]))
                XCTAssertEqual(view.frame.height, 26, "Latency updates must preserve the taller policy rows")
                XCTAssertEqual(view.bounds.maxX - view.detailRect.maxX, 12, accuracy: 0.01)
                XCTAssertLessThanOrEqual(view.nameRect.maxX + 24, view.detailRect.minX)
                if !previous.isEmpty { XCTAssertTrue(view === previous[index], "Updating results must retain the tracked view") }
            }
            previous = views
        }
    }

    @MainActor func testRepeatedRefreshNeverAccumulatesShortcutsOrGutters() throws {
        let menu = NSMenu(); menu.autoenablesItems = false
        let show = MenuBarAction(title: "显示主窗口", key: "m", action: {})
        let proxy = MenuBarAction(title: "设置为系统代理", key: "s", action: {})
        let enhanced = MenuBarAction(title: "增强模式", key: "e", action: {})
        for item in [show, proxy, enhanced] { menu.addItem(item) }
        let quality = NSMenuItem(title: "网络质量", action: nil, keyEquivalent: "")
        menu.addItem(quality)
        var width: CGFloat?
        for latency in 160..<180 {
            MenuBarStatusItem.alignRightColumn(of: menu, [.init(item: quality, name: "网络质量", detail: "\(latency) ms")])
            if let width { XCTAssertEqual(menu.size.width, width, accuracy: 1) }
            else { width = menu.size.width }
            for item in [show, proxy, enhanced] {
                let view = try XCTUnwrap(item.view as? MenuColumnView)
                XCTAssertEqual(view.name, item.menuTitle)
                XCTAssertEqual(view.detail, item.shortcut)
                XCTAssertEqual(item.title, item.menuTitle)
            }
        }
    }

    @MainActor func testLeafActionDispatchesOnceAndDisabledOrParentRowsDoNotDispatch() throws {
        let menu = NSMenu(); menu.autoenablesItems = false
        var calls = 0
        let leaf = MenuBarAction(title: "选择节点", key: "", action: { calls += 1 })
        let parent = MenuBarAction(title: "策略组", key: "", action: { XCTFail("A submenu must retain native tracking") })
        parent.submenu = NSMenu(title: "策略组")
        menu.addItem(leaf); menu.addItem(parent)
        MenuBarStatusItem.alignRightColumn(of: menu, [.init(item: leaf, name: leaf.menuTitle, detail: "123 ms"), .init(item: parent, name: parent.menuTitle, detail: "HK")])
        let view = try XCTUnwrap(leaf.view as? MenuColumnView)
        view.activate(); XCTAssertEqual(calls, 1)
        leaf.isEnabled = false; view.activate(); XCTAssertEqual(calls, 1)
        (parent.view as? MenuColumnView)?.activate(); XCTAssertEqual(calls, 1)
    }

    @MainActor func testRenderedRowContainsTrailingTextAndArrowAtMeasuredPositions() throws {
        let menu = NSMenu(); menu.autoenablesItems = false
        let item = NSMenuItem(title: "默认选择", action: nil, keyEquivalent: "")
        item.submenu = NSMenu(title: "默认选择"); menu.addItem(item)
        MenuBarStatusItem.alignRightColumn(of: menu, [.init(item: item, name: "默认选择", detail: "1462 ms", color: .systemRed)])
        let view = try XCTUnwrap(item.view as? MenuColumnView)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.frame.width), pixelsHigh: 24,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        NSColor.white.setFill(); view.bounds.fill()
        view.layoutSubtreeIfNeeded()
        view.cacheDisplay(in: view.bounds, to: bitmap)
        context.flushGraphics(); NSGraphicsContext.restoreGraphicsState()
        var redPixels = 0
        for y in 0..<24 {
            for x in Int(view.detailRect.minX)..<Int(view.detailRect.maxX) {
                if let color = bitmap.colorAt(x: x, y: y), color.redComponent > color.greenComponent + 0.2 { redPixels += 1 }
            }
        }
        XCTAssertGreaterThan(redPixels, 10)
        XCTAssertEqual(view.arrowRect.minX - view.detailRect.maxX, 9, accuracy: 0.01)
        if let path = ProcessInfo.processInfo.environment["SLUICE_MENU_PREVIEW_PATH"] {
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
    @MainActor func testLatencyBadgeRendersGreenWithWhiteDigits() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
                for (value, expected) in [("287 ms", (93.0, 214.0, 0.0)), ("303 ms", (255.0, 161.0, 0.0))] {
                    let color = MenuLatencyBadge(value)!.fill.usingColorSpace(.sRGB)!
                    XCTAssertEqual(color.redComponent * 255, expected.0, accuracy: 1)
                    XCTAssertEqual(color.greenComponent * 255, expected.1, accuracy: 1)
                    XCTAssertEqual(color.blueComponent * 255, expected.2, accuracy: 1)
                }
            }
        }
        let badge = try XCTUnwrap(MenuLatencyBadge("22 ms"))
        let size = badge.size
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance {
            badge.draw(in: NSRect(origin: .zero, size: size))
        }
        context.flushGraphics(); NSGraphicsContext.restoreGraphicsState()
        var green = 0, white = 0
        for y in 0..<Int(size.height) {
            for x in 0..<Int(size.width) {
                guard let pixel = bitmap.colorAt(x: x, y: y), pixel.alphaComponent > 0.9 else { continue }
                if pixel.greenComponent > pixel.redComponent + 0.2 && pixel.greenComponent > pixel.blueComponent + 0.3 { green += 1 }
                if min(pixel.redComponent, pixel.greenComponent, pixel.blueComponent) > 0.95 { white += 1 }
            }
        }
        XCTAssertGreaterThan(green, 100)
        XCTAssertGreaterThan(white, 10)
        let warm = try XCTUnwrap(MenuLatencyBadge("303 ms"))
        let warmBitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(warm.size.width), pixelsHigh: Int(warm.size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: warmBitmap))
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance { warm.draw(in: NSRect(origin: .zero, size: warm.size)) }
        NSGraphicsContext.current?.flushGraphics(); NSGraphicsContext.restoreGraphicsState()
        let whitePixels = (0..<Int(warm.size.height)).reduce(0) { count, y in
            count + (0..<Int(warm.size.width)).filter { x in
                guard let pixel = warmBitmap.colorAt(x: x, y: y) else { return false }
                return pixel.alphaComponent > 0.9 && min(pixel.redComponent, pixel.greenComponent, pixel.blueComponent) > 0.95
            }.count
        }
        XCTAssertGreaterThan(whitePixels, 10, "The warm latency badge must retain white digits")
        XCTAssertNil(MenuLatencyBadge("0 KB/s"), "Process traffic must stay plain text")
        XCTAssertNil(MenuLatencyBadge("DIRECT"), "Route names must stay plain text")
        XCTAssertNotNil(MenuLatencyBadge(L("超时")))
        if let directory = ProcessInfo.processInfo.environment["SLUICE_UI_PREVIEW_DIRECTORY"] {
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("latency-badge.png"))
            try warmBitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("warm-latency-badge.png"))
        }
    }

}
