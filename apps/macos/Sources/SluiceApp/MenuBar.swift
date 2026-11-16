import AppKit
import Combine
import SwiftUI

private extension NSFont {
    var bold: NSFont { NSFontManager.shared.convert(self, toHaveTrait: .boldFontMask) }
}

enum MenuBarDisplayMode: String, CaseIterable, Identifiable {
    case iconAndSpeed, iconOnly, speedOnly

    var id: String { rawValue }
    var title: String {
        switch self {
        case .iconAndSpeed: "显示图标和实时速度"
        case .iconOnly: "仅显示图标"
        case .speedOnly: "仅显示实时速度"
        }
    }
    var showsIcon: Bool { self != .speedOnly }
    var showsSpeed: Bool { self != .iconOnly }
}

func menuBarSpeed(_ bytesPerSecond: Double) -> String {
    var formatter = RateUnitFormatter.menuBar
    return formatter.format(bytesPerSecond).text
}

/// Value-independent geometry. Measure the actual drawing font once, reserving
/// every supported unit, including the widest five-column number.
/// The badge always has room, so toggling it cannot move neighbouring items.
struct MenuBarLayout {
    let font: NSFont
    let mode: MenuBarDisplayMode
    let speedWidth: CGFloat
    let speedX: CGFloat
    let imageSize: NSSize
    let statusItemLength: CGFloat

    init(mode: MenuBarDisplayMode, font: NSFont) {
        self.mode = mode
        self.font = font
        speedWidth = ceil(["KB", "MB", "GB", "TB"].map { unit in "999 \(unit)/s" }.map {
            ($0 as NSString).size(withAttributes: [.font: font]).width
        }.max() ?? 0)
        speedX = mode.showsIcon ? 23 : 0
        let width = mode.showsSpeed ? speedX + speedWidth : 23
        imageSize = NSSize(width: width, height: 22)
        // NSStatusBarButton's image has six points of horizontal inset per side.
        statusItemLength = width + 12
    }
}

/// Pure width computation: rates, connection state, and badge text are deliberately
/// absent from the inputs. The controller caches this layout between setting changes.
func menuBarStatusItemWidth(mode: MenuBarDisplayMode, font: NSFont) -> CGFloat {
    MenuBarLayout(mode: mode, font: font).statusItemLength
}

/// Sluice's mark for the menu bar: a trunk, a small gap, then two branches from one point,
/// with the proportions of the app icon (Icon/make-icon.swift, small variant).
struct SluiceMark: Shape {
    func path(in rect: CGRect) -> Path {
        // App-icon units: line width, gap, trunk length and branch reach.
        let line: CGFloat = 70, gap: CGFloat = 32, trunk: CGFloat = 170
        let reach = CGSize(width: 176, height: 152)
        let extent = CGSize(width: trunk + line + gap + reach.width + line, height: reach.height * 2 + line)
        let scale = min(rect.width / extent.width, rect.height / extent.height)
        let origin = CGPoint(x: rect.midX - extent.width * scale / 2 + line * scale / 2, y: rect.midY)
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * scale, y: origin.y + y * scale) }
        let split = trunk + line + gap
        var strokes = Path()
        strokes.move(to: p(0, 0)); strokes.addLine(to: p(trunk, 0))
        strokes.move(to: p(split, 0)); strokes.addLine(to: p(split + reach.width, -reach.height))
        strokes.move(to: p(split, 0)); strokes.addLine(to: p(split + reach.width, reach.height))
        return strokes.strokedPath(StrokeStyle(lineWidth: line * scale, lineCap: .round, lineJoin: .round))
    }
}

/// The status item: Sluice's -< mark as a bare monochrome glyph in the menu bar's ink (white
/// on dark menu bars, black on light), like other status icons. The outbound mode is a small
/// badge at the lower right, clear of the glyph. Dimmed when not proxying.
enum MenuBarIcon {
    static func draw(mode: String, dimmed: Bool, failed: Bool, dark: Bool, ink: NSColor, in rect: NSRect, context: CGContext) {
        let badged = !mode.isEmpty || failed
        // The bare -< glyph in the menu bar's ink, no tile behind it.
        let markRect = badged ? NSRect(x: rect.minX, y: rect.minY + 7, width: 15.5, height: 13)
                              : NSRect(x: rect.minX + 0.5, y: rect.minY + 4, width: 17, height: 14)
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        ink.setFill()
        context.addPath(SluiceMark().path(in: markRect).cgPath)
        context.fillPath()
        if badged {
            // A small solid badge under the lower branch, cut free of the glyph by a thin gap.
            // A small rounded-square tile, like the app icon's, with the letter cut out.
            let size: CGFloat = 9
            let badge = NSRect(x: markRect.maxX - 2.8, y: rect.minY + 1.2, width: size, height: size)
            func tile(_ r: NSRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil) }
            context.setBlendMode(.clear)
            context.addPath(tile(badge.insetBy(dx: -1.2, dy: -1.2), 3.2)); context.fillPath()
            context.setBlendMode(.normal)
            ink.setFill()
            context.addPath(tile(badge, 2.4)); context.fillPath()
            context.setBlendMode(.clear)
            let text = NSAttributedString(string: failed ? "!" : mode, attributes: [
                .font: NSFont.systemFont(ofSize: 6.8, weight: .heavy), .foregroundColor: NSColor.black,
            ])
            let t = text.size()
            text.draw(at: NSPoint(x: badge.midX - t.width / 2, y: badge.midY - t.height / 2 + 0.25))
        }
        context.setBlendMode(.normal)
        context.endTransparencyLayer()
        context.restoreGState()
    }
}

/// A bold capital drawn as a row of vertical bars: the glyph outline clips evenly spaced
/// strokes, so R, G and D read as letters made of light bars. No tile behind it.
enum ModeLetter {
    static func draw(_ letter: String, in rect: NSRect, ink: NSColor, context: CGContext) {
        let font = CTFontCreateWithName("SFProRounded-Black" as CFString, rect.height * 1.12, nil)
        let fallback = NSFont.systemFont(ofSize: rect.height * 1.12, weight: .black) as CTFont
        let use = CTFontCopyFamilyName(font) as String == "SF Pro Rounded" ? font : fallback
        var unichars = Array(letter.utf16.prefix(1)), glyphs = [CGGlyph](repeating: 0, count: 1)
        guard CTFontGetGlyphsForCharacters(use, &unichars, &glyphs, 1), let glyph = CTFontCreatePathForGlyph(use, glyphs[0], nil) else { return }
        let box = glyph.boundingBoxOfPath
        let scale = min(rect.width / box.width, rect.height / box.height)
        var transform = CGAffineTransform(translationX: rect.midX - box.midX * scale, y: rect.midY - box.midY * scale).scaledBy(x: scale, y: scale)
        guard let path = glyph.copy(using: &transform) else { return }
        let bounds = path.boundingBoxOfPath
        context.saveGState()
        context.addPath(path)
        context.clip()
        context.setFillColor(ink.cgColor)
        let bar: CGFloat = 1.5, gap: CGFloat = 1
        var x = bounds.minX
        while x < bounds.maxX {
            context.fill(CGRect(x: x, y: bounds.minY - 1, width: bar, height: bounds.height + 2))
            x += bar + gap
        }
        context.restoreGState()
    }
}

/// Two rows drawn inside a cached rectangle; changing either rate only changes ink.
enum MenuBarLabel {
    /// Drawing order is top to bottom: upload, then download.
    static func speedRows(mode: MenuBarDisplayMode, upload: String, download: String) -> [String] {
        mode.showsSpeed ? [upload, download] : []
    }

    static func image(layout: MenuBarLayout, upload: String, download: String,
                      modeMark: String, showsMode: Bool, dark: Bool, ink: NSColor, failed: Bool = false) -> NSImage {
        return NSImage(size: layout.imageSize, flipped: false) { _ in
            if layout.mode.showsIcon, let context = NSGraphicsContext.current?.cgContext {
                MenuBarIcon.draw(mode: showsMode ? modeMark : "", dimmed: ink.alphaComponent < 1, failed: failed,
                                 dark: dark, ink: ink, in: NSRect(x: 0, y: 0, width: 20, height: 22), context: context)
            }
            if layout.mode.showsSpeed {
                let aligned = NSMutableParagraphStyle()
                aligned.alignment = .right
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: layout.font,
                    .foregroundColor: ink,
                    .paragraphStyle: aligned,
                ]
                for (index, row) in speedRows(mode: layout.mode, upload: upload, download: download).enumerated() {
                    (row as NSString).draw(in: NSRect(x: layout.speedX, y: CGFloat(11 - index * 11),
                                                     width: layout.speedWidth, height: 11), withAttributes: attributes)
                }
            }
            return true
        }
    }
}

/// Own the NSStatusItem so AppKit never derives its length from changing content.
struct MenuBarImageKey: Equatable {
    let mode: MenuBarDisplayMode
    let font: NSFont
    let upload: String
    let download: String
    let modeMark: String
    let showsMode: Bool
    let dark: Bool
    let ink: NSColor
    var failed = false
}

struct MenuBarImageCache {
    private var lastKey: MenuBarImageKey?

    mutating func image(for key: MenuBarImageKey, render: () -> NSImage) -> NSImage? {
        guard key != lastKey else { return nil }
        // Commit before assigning button.image, which can trigger appearance KVO.
        lastKey = key
        return render()
    }
}

@MainActor
final class MenuBarStatusItem: NSObject, NSMenuDelegate {
    nonisolated static let mainMinimumWidth: CGFloat = 320
    nonisolated static let policyMinimumWidth: CGFloat = 260
    private let core: Core
    private let menuModel: MenuBarModel
    private let showWindow: (Pane?) -> Void
    private let showDashboard: () -> Void
    private let statusItem: NSStatusItem
    private var layout: MenuBarLayout
    private var subscriptions = Set<AnyCancellable>()
    private var appearanceObservation: NSKeyValueObservation?
    private var showsMode = true
    private var dimWhenNotProxying = true
    private var imageCache = MenuBarImageCache()
    private var refreshPending = false
    private var accessibilityLabel: String?
    private var menuIsTracking = false
    private var measurementRefreshers: [(PolicyLatencyLookup) -> Void] = []
    private var menuTimer: Timer?

    init(core: Core, showDashboard: @escaping () -> Void = {}, showWindow: @escaping (Pane?) -> Void) {
        self.core = core
        menuModel = MenuBarModel(core: core, diagnostics: .shared)
        self.showWindow = showWindow
        self.showDashboard = showDashboard
        let defaults = core.preferences
        let mode = MenuBarDisplayMode(rawValue: defaults.string(forKey: "menuBarDisplayMode") ?? "") ?? .iconAndSpeed
        let font = Self.font(in: defaults)
        layout = MenuBarLayout(mode: mode, font: font)
        statusItem = NSStatusBar.system.statusItem(withLength: layout.statusItemLength)
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        statusItem.button?.imagePosition = .imageOnly
        refreshSettings()
        core.enableAutomaticLatencyTesting()
        // objectWillChange fires before @Published values are assigned. Deliver on
        // the next main-queue turn so the image uses the new rates and state.
        core.objectWillChange.merge(with: core.live.objectWillChange).sink { [weak self] _ in
            self?.scheduleRefresh()
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.refreshSettings()
            }.store(in: &subscriptions)
        appearanceObservation = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.scheduleRefresh() }
        }
    }

    deinit { NSStatusBar.system.removeStatusItem(statusItem) }

    func inspectMenu() {
        guard E2ELaunch.current != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let view = NSApp.keyWindow?.contentView else { return }
            let menu = NSMenu()
            menu.delegate = self
            menu.autoenablesItems = false
            menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.width - 20, y: view.bounds.height - 30), in: view)
        }
    }

    private static func font(in defaults: UserDefaults) -> NSFont {
        let size = defaults.double(forKey: "menuBarSpeedFontSize")
        return .monospacedDigitSystemFont(ofSize: size.isFinite && size > 0 ? size : 9, weight: .regular)
    }

    private func refreshSettings() {
        let defaults = core.preferences
        statusItem.isVisible = ApplicationVisibility(defaults: defaults).menuBar
        let mode = MenuBarDisplayMode(rawValue: defaults.string(forKey: "menuBarDisplayMode") ?? "") ?? .iconAndSpeed
        let font = Self.font(in: defaults)
        if mode != layout.mode || font != layout.font {
            layout = MenuBarLayout(mode: mode, font: font)
            statusItem.length = layout.statusItemLength
        }
        showsMode = defaults.object(forKey: "menuBarShowOutboundMode") as? Bool ?? true
        dimWhenNotProxying = defaults.object(forKey: "menuBarDimWhenNotProxying") as? Bool ?? true
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            refreshPending = false
            refreshImage()
        }
    }

    private func refreshImage() {
        guard let button = statusItem.button else { return }
        let dark = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let dimmed = MenuPolicyPresentation.dimsIcon(enabled: dimWhenNotProxying, systemProxy: core.displayedSystemProxyOn, enhanced: core.displayedEnhancedModeOn)
        let ink = (core.displayedCoreState.isFailed ? MenuPalette.reject : dark ? NSColor.white : NSColor.black)
            .withAlphaComponent(dimmed ? 0.55 : 1)
        let mode = OutboundMode(rawValue: core.mode) ?? .rule
        let mark: String = switch mode {
        case .direct: "D"
        case .global: "G"
        case .rule: "R"
        }
        let key = MenuBarImageKey(mode: layout.mode, font: layout.font,
                                  upload: layout.mode.showsSpeed ? core.displayedRates.up.menuText : "",
                                  download: layout.mode.showsSpeed ? core.displayedRates.down.menuText : "",
                                  modeMark: showsMode && layout.mode.showsIcon ? mark : "",
                                  showsMode: showsMode, dark: dark, ink: ink, failed: core.displayedCoreState.isFailed)
        if let image = imageCache.image(for: key, render: {
            MenuBarLabel.image(layout: layout, upload: key.upload, download: key.download,
                               modeMark: key.modeMark, showsMode: key.showsMode, dark: dark, ink: ink, failed: key.failed)
        }) { button.image = image }
        let label = "Sluice，\(core.displayedCoreState.label)\(showsMode && layout.mode.showsIcon ? "，\(mode.title)" : "")\(layout.mode.showsSpeed ? "，上传每秒 \(core.displayedRates.up.menuText)，下载每秒 \(core.displayedRates.down.menuText)" : "")"
        if accessibilityLabel != label {
            accessibilityLabel = label
            button.setAccessibilityLabel(label)
        }
    }

    /// Menu order: main window; outbound mode; one row per policy group
    /// (current choice on the right); network quality; busiest processes; takeover
    /// switches and the terminal proxy command; a features submenu; profiles and
    /// reload; quit. Takeover state is represented by the two proxy switches.
    func menuWillOpen(_ menu: NSMenu) {
        menuIsTracking = true
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let lookup = self.core.latencyLookup
                self.measurementRefreshers.forEach { $0(lookup) }
            }
        }
        menuTimer = timer
        RunLoop.main.add(timer, forMode: .common); RunLoop.main.add(timer, forMode: .eventTracking)
    }
    func menuDidClose(_ menu: NSMenu) {
        menuIsTracking = false; menuTimer?.invalidate(); menuTimer = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard !menuIsTracking else { return }
        measurementRefreshers = []
        core.scheduleAutomaticLatencyTests()
        // Freeze menu choices during tracking; the fixed-width status label
        // continues receiving live rates independently.
        menuModel.refresh()
        let state = menuModel.value
        let latencyLookup = core.latencyLookup
        let running = state.state == .running
        menu.removeAllItems()
        menu.minimumWidth = Self.mainMinimumWidth

        add(to: menu, "显示主窗口", key: "m") { [showWindow] in showWindow(nil) }
        add(to: menu, "打开面板", key: "d") { [showDashboard] in showDashboard() }
        let modeBadge = MenuModeBadge(mode: state.mode.rawValue)
        let processes = busiestProcesses()
        var rows: [RightColumn] = []

        menu.addItem(.separator())
        let modes = submenu(in: menu, title: "出站模式", enabled: core.canChangeRouting)
        rows.append(RightColumn(item: menu.items.last!, name: "出站模式", detail: modeBadge.rawValue, badge: modeBadge))
        var modeRows: [RightColumn] = []
        for option in OutboundMode.allCases {
            let rawValue = option.rawValue
            let item = add(to: modes, option.title, symbol: option.icon, checked: option == state.mode) { [core, rawValue] in core.setMode(rawValue) }
            let badge = MenuModeBadge(mode: rawValue)
            modeRows.append(RightColumn(item: item, name: option.title, detail: badge.rawValue, badge: badge))
        }
        Self.alignRightColumn(of: modes, modeRows)

        menu.addItem(.separator())
        if MenuPolicyPresentation.showsGroups(mode: state.mode), !state.groups.isEmpty {
            menu.addItem(Self.sectionTitle("策略组"))
            for group in state.groups {
                let groupName = group.group
                let options = submenu(in: menu, title: subscriptionShortLabel(groupName))
                options.minimumWidth = Self.policyMinimumWidth
                let directOnly = latencyLookup.onlyDirect(groupName)
                rows.append(RightColumn(item: menu.items.last!, name: subscriptionShortLabel(groupName), detail: MenuPolicyPresentation.selectionLabel(group, lookup: latencyLookup),
                                        color: directOnly ? MenuPalette.proxy : outboundColor(group.selected), rowHeight: MenuColumnView.policyRowHeight))
                var optionRows: [RightColumn] = []
                let testView = MenuLatencyTestView(
                    isTesting: { [core, groupName] in core.testingGroups.contains(groupName) },
                    failure: { [core, groupName] in core.lastActionError?.hasPrefix("测试 \(groupName) 失败：") == true },
                    action: { [core, groupName] in core.test(group: groupName) })
                let testItem = NSMenuItem(title: L("测试延迟"), action: nil, keyEquivalent: "")
                testItem.view = testView
                options.addItem(testItem)
                options.addItem(.separator())
                for option in group.options {
                    let optionName = option.name
                    let label = MenuPolicyPresentation.optionLabel(optionName)
                    let item = add(to: options, label, checked: group.selected == optionName) { [core, groupName, optionName] in
                        if core.state == .running, group.isSelectable { core.select(group: groupName, option: optionName) }
                        else { core.test(node: optionName) }
                    }
                    let latency = latencyLookup.latency(optionName) ?? option.latencyMs
                    let pending = core.isTesting(group: groupName, option: optionName)
                    optionRows.append(RightColumn(item: item, name: label, detail: pending ? "测试中…" : latencyText(latency),
                                                  color: pending ? .secondaryLabelColor : MenuPalette.latency(latency), rowHeight: MenuColumnView.policyRowHeight))
                    item.image = latencyIcon(pending ? nil : latency)
                }
                let measurementNames = group.options.map(\.name)
                let pendingValues = { [core] in measurementNames.map { core.isTesting(group: groupName, option: $0) } }
                let stableRows = optionRows
                var lastLatencies = measurementNames.map { latencyLookup.latency($0) }
                var lastTesting = pendingValues()
                let refresh: (PolicyLatencyLookup) -> Void = { [weak self, weak options] lookup in
                    guard let self, let options else { return }
                    let latencies = measurementNames.map { lookup.latency($0) }
                    let testing = pendingValues()
                    guard latencies != lastLatencies || testing != lastTesting else { return }
                    lastLatencies = latencies
                    lastTesting = testing
                    let refreshed = stableRows.enumerated().map { index, row in
                        let latency = latencies[index], pending = testing[index]
                        row.item.image = self.latencyIcon(pending ? nil : latency)
                        return RightColumn(item: row.item, name: row.name, detail: pending ? "测试中…" : latencyText(latency),
                                           color: pending ? .secondaryLabelColor : MenuPalette.latency(latency), rowHeight: row.rowHeight)
                    }
                    Self.alignRightColumn(of: options, refreshed)
                }
                testView.refreshResults = { [core] in refresh(core.latencyLookup) }
                measurementRefreshers.append(refresh)
                Self.alignRightColumn(of: options, optionRows)
            }
        } else if state.mode == .global {
            let global = submenu(in: menu, title: "全局出口", enabled: core.canChangeRouting)
            global.minimumWidth = Self.policyMinimumWidth
            rows.append(RightColumn(item: menu.items.last!, name: "全局出口", detail: subscriptionShortLabel(state.globalRoute.selected), color: MenuPalette.proxy, rowHeight: MenuColumnView.policyRowHeight))
            let tester = MenuLatencyTestView(isTesting: { [core] in core.testingGlobalNodes }, failure: { [core] in core.lastActionError?.hasPrefix("测试 ") == true },
                action: { [core] in core.testNodes([state.globalRoute.selected] + state.globalRoute.options) })
            let testItem = NSMenuItem(title: L("测试延迟"), action: nil, keyEquivalent: "")
            testItem.view = tester; global.addItem(testItem); global.addItem(.separator())
            var options: [RightColumn] = []
            for name in state.globalRoute.options {
                let item = add(to: global, subscriptionShortLabel(name), checked: name == state.globalRoute.selected) { [core, name] in core.selectGlobal(name) }
                let latency = latencyLookup.latency(name)
                options.append(RightColumn(item: item, name: subscriptionShortLabel(name), detail: latencyText(latency), color: MenuPalette.latency(latency), rowHeight: MenuColumnView.policyRowHeight))
            }
            Self.alignRightColumn(of: global, options)
            var last = state.globalRoute.options.map { latencyLookup.latency($0) }
            var lastPending = state.globalRoute.options.map { core.isGlobalNodeTesting($0) }
            let refreshGlobal: (PolicyLatencyLookup) -> Void = { [weak global, core] lookup in
                guard let global else { return }
                let next = state.globalRoute.options.map { lookup.latency($0) }
                let pending = state.globalRoute.options.map { core.isGlobalNodeTesting($0) }
                guard last != next || lastPending != pending else { return }; last = next; lastPending = pending
                let updated = options.enumerated().map { index, row in
                    RightColumn(item: row.item, name: row.name, detail: pending[index] ? "测试中…" : latencyText(next[index]),
                                color: pending[index] ? .secondaryLabelColor : MenuPalette.latency(next[index]), rowHeight: row.rowHeight)
                }
                Self.alignRightColumn(of: global, updated)
            }
            tester.refreshResults = { [core] in refreshGlobal(core.latencyLookup) }
            measurementRefreshers.append(refreshGlobal)
        } else if state.mode == .rule {
            menu.addItem(info("配置中没有策略组 · 可在「策略」页新建"))
        }

        menu.addItem(.separator())
        let subscriptions = submenu(in: menu, title: core.subscriptionNotices.isEmpty ? "订阅" : "订阅 · 有更新")
        if core.subscriptions.isEmpty {
            subscriptions.addItem(info("尚未添加订阅"))
        }
        for status in core.subscriptions {
            let used = status.used.map(SubscriptionFormat.bytes)
            let total = status.total.flatMap { $0 > 0 ? SubscriptionFormat.bytes($0) : nil }
            let traffic = used.map { u in total.map { "\(u) / \($0)" } ?? "已用 \(u)" } ?? "流量未提供"
            let expiry = status.expiryDate.map { "到期 " + $0.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits)) }
            subscriptions.addItem(.sectionHeader(title: status.group))
            subscriptions.addItem(readableInfo([traffic, expiry, "\(status.nodeCount) 个节点"].compactMap { $0 }.joined(separator: " · ")))
            if status.lastError != nil { subscriptions.addItem(readableInfo("上次更新失败：" + FriendlyError.explain(status.lastError ?? "").headline, color: MenuPalette.attention)) }
        }
        for notice in core.subscriptionNotices.prefix(3) {
            subscriptions.addItem(info("「\(notice.source)」\(notice.summary)"))
        }
        subscriptions.addItem(.separator())
        add(to: subscriptions, core.updatingSubscriptions ? "正在更新…" : "全部更新", symbol: "arrow.triangle.2.circlepath",
            enabled: !core.subscriptions.isEmpty && !core.updatingSubscriptions) { [core] in
            Task { if let error = await core.updateSubscriptions() { core.noteSubscriptionUpdateFailure(error) } }
        }
        add(to: subscriptions, "管理订阅…", symbol: "link") { [showWindow] in showWindow(.subscriptions) }

        menu.addItem(.separator())
        let quality = add(to: menu, "网络质量", enabled: core.canTestNodes) { [core] in core.testAll() }
        rows.append(RightColumn(item: quality, name: "网络质量", detail: latencyText(core.networkLatency), color: MenuPalette.latency(core.networkLatency)))

        menu.addItem(.separator())
        menu.addItem(Self.sectionTitle("进程与客户端"))
        if processes.isEmpty {
            menu.addItem(info(running ? "暂无活动连接" : "—"))
        } else {
            for (process, rate) in processes {
                let title = AppNames.display(process)
                let item = add(to: menu, title) { [showWindow] in showWindow(.requests) }
                rows.append(RightColumn(item: item, name: title, detail: menuBarSpeed(rate)))
                item.image = Self.menuIcon(process)
            }
        }

        menu.addItem(.separator())
        add(to: menu, "设置为系统代理", key: "s", enabled: state.canSetSystemProxy,
            checked: state.systemProxyOn) { [core, on = !state.systemProxyOn] in core.setSystemProxy(on) }
        add(to: menu, "增强模式", key: "e",
            enabled: state.canSetSystemProxy, checked: state.enhancedMode) { [core, on = !state.enhancedMode] in core.requestEnhancedMode(on) }
        add(to: menu, "复制终端代理命令", key: "c", enabled: terminalProxyCommand != nil) { [weak self] in
            if let command = self?.terminalProxyCommand { copyText(command) }
        }

        menu.addItem(.separator())
        let features = submenu(in: menu, title: "功能")
        // The pages people open most, then display and maintenance, divided by separators
        // only: section titles sit indented and break the left edge of the menu.
        add(to: features, "查看请求", symbol: "arrow.up.arrow.down.circle") { [showWindow] in showWindow(.requests) }
        add(to: features, "出口守护", symbol: "lock.shield") { [showWindow] in showWindow(.egressGuard) }
        add(to: features, "策略", symbol: "signpost.right") { [showWindow] in showWindow(.policy) }
        add(to: features, "节点", symbol: "globe.asia.australia") { [showWindow] in showWindow(.nodes) }
        add(to: features, "规则", symbol: "list.bullet.rectangle") { [showWindow] in showWindow(.rule) }
        add(to: features, "日志", symbol: "doc.text") { [showWindow] in showWindow(.logs) }
        add(to: features, "查看事件", symbol: "bell") { [core, showWindow] in
            core.requestedEvents = true
            showWindow(nil)
        }
        features.addItem(.separator())
        let display = submenu(in: features, title: "菜单栏显示", symbol: "menubar.rectangle")
        for option in MenuBarDisplayMode.allCases {
            let rawValue = option.rawValue
            add(to: display, option.title, checked: state.displayMode == option) { [weak self, core, rawValue] in
                core.preferences.set(rawValue, forKey: "menuBarDisplayMode")
                self?.refreshSettings()
            }
        }
        display.addItem(.separator())
        add(to: display, "显示当前的出站模式", checked: state.showOutboundMode) { [weak self, show = !state.showOutboundMode] in
            guard let self else { return }
            core.preferences.set(show, forKey: "menuBarShowOutboundMode")
            refreshSettings()
        }
        features.addItem(.separator())
        let diagnostics = DiagnosticsExporter.shared
        add(to: features, "导出诊断信息…", symbol: "stethoscope", enabled: !state.isExporting) { [core, showWindow] in
            if core.lastActionError?.hasPrefix("导出诊断信息失败：") == true { core.lastActionError = nil }
            Task {
                await diagnostics.export(api: core.state == .running ? core.api : nil,
                                         binary: core.coreBinary, configPath: core.configPath)
                if case .failed(let message) = diagnostics.state {
                    core.lastActionError = "导出诊断信息失败：\(message)"
                    showWindow(.overview)
                }
            }
        }
        if let version = Updater.shared.availableVersion {
            add(to: features, String(format: L("更新到 Sluice %@…"), version), symbol: "arrow.down.circle.fill", enabled: true) { Updater.shared.showAvailable() }
        } else {
            add(to: features, "检查更新…", symbol: "arrow.down.circle", enabled: Updater.shared.canCheck) { Updater.shared.checkForUpdates() }
        }

        menu.addItem(.separator())
        let profiles = submenu(in: menu, title: "切换配置", enabled: !core.profileNames.isEmpty)
        for name in core.profileNames {
            add(to: profiles, name, checked: name == state.profileName) { [core, name] in
                Task {
                    do { try await core.switchProfile(to: name) }
                    catch {
                        if HelperPrompt.handle(error, retry: { Task { try? await core.switchProfile(to: name) } }) { return }
                        core.lastActionError = "配置没有切换\n\(error.localizedDescription)"
                    }
                }
            }
        }
        add(to: menu, "重载配置", key: "r", enabled: running && !state.reloading) { [core] in core.reload() }

        menu.addItem(.separator())
        add(to: menu, "退出", key: "q") { NSApp.terminate(nil) }
        var lastQuality = core.networkLatency
        let rootRows = rows
        measurementRefreshers.append { [weak menu, core, weak quality] lookup in
            let next = lookup.latency(core.currentPolicyReference)
            guard let menu, let quality, next != lastQuality else { return }
            lastQuality = next
            let updated = rootRows.map { row in ObjectIdentifier(row.item) == ObjectIdentifier(quality) ? RightColumn(item: quality, name: "网络质量", detail: latencyText(lastQuality), color: MenuPalette.latency(lastQuality)) : row }
            Self.alignRightColumn(of: menu, updated)
        }
        Self.alignRightColumn(of: menu, rows)
    }

    /// Direct green, reject red, any proxy or group sapphire: the same grammar as the window.
    private func outboundColor(_ name: String) -> NSColor {
        name == "DIRECT" ? MenuPalette.direct : name == "REJECT" ? MenuPalette.reject : MenuPalette.proxy
    }

    /// Up to five processes with the highest current rate, keyed like every request list
    /// (`AppNames.client`), so names and icons match the 请求 page; nil is an unidentified app.
    private func busiestProcesses() -> [(String?, Double)] {
        var rates: [String: Double] = [:]
        for connection in core.activeConnections {
            rates[connection.process ?? "", default: 0] += Double(connection.rateUp + connection.rateDown)
        }
        return rates.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(5).map { ($0.key.isEmpty ? nil : $0.key, $0.value) }
    }

    /// `export https_proxy=… http_proxy=… all_proxy=…` for the configured listeners.
    private var terminalProxyCommand: String? {
        var parts: [String] = []
        if let (host, port) = SystemProxy.split(core.summary.httpListen) {
            parts += ["https_proxy=http://\(host):\(port)", "http_proxy=http://\(host):\(port)"]
        }
        if let (host, port) = SystemProxy.split(core.summary.socksListen) { parts.append("all_proxy=socks5://\(host):\(port)") }
        return parts.isEmpty ? nil : "export " + parts.joined(separator: " ")
    }

    /// The process's icon as the request lists show it (`AppNames.icon`: the app bundle on the
    /// reported executable path, a stand-in for tools and helpers), at menu size. The cached
    /// image is shared with every list, so the menu resizes a copy, never the original.
    static func menuIcon(_ process: String?) -> NSImage {
        let icon = (AppNames.icon(process).copy() as? NSImage) ?? AppNames.icon(process)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

    /// A non-interactive line (status, rates, hints).
    private func info(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: L(title), action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func readableInfo(_ title: String, color: NSColor = .labelColor) -> NSMenuItem {
        let title = L(title)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: color])
        item.isEnabled = true
        return item
    }

    private func info(attributed: NSAttributedString) -> NSMenuItem {
        let item = info(attributed.string)
        item.attributedTitle = attributed
        return item
    }

    /// Text that shares the native menu's title field and trailing column.
    struct RightColumn {
        let item: NSMenuItem
        let name: String
        var detail: String? = nil
        var color: NSColor = .secondaryLabelColor
        var dimmed = false
        var badge: MenuModeBadge? = nil
        var rowHeight: CGFloat = MenuColumnView.rowHeight
    }

    /// Section labels use the exact font, baseline and leading inset of normal
    /// menu rows, while remaining non-interactive.
    static func sectionTitle(_ title: String) -> NSMenuItem {
        let title = L(title)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        let width = MenuColumnView.requiredWidth(item: item, name: title, detail: nil, reservesArrow: false)
        item.view = MenuColumnView(item: item, name: title, detail: nil, color: .secondaryLabelColor,
                                   dimmed: true, reservesArrow: false, width: width)
        item.setAccessibilityLabel(title)
        return item
    }

    /// One full-width view owns both columns, icons and the arrow. Native title
    /// fields add a separate arrow gutter and extra image indentation per item.
    static func alignRightColumn(of menu: NSMenu, _ rows: [RightColumn]) {
        var rows = rows
        let listed = Set(rows.map { ObjectIdentifier($0.item) })
        for item in menu.items {
            guard !listed.contains(ObjectIdentifier(item)) else { continue }
            if let action = item as? MenuBarAction, let shortcut = action.shortcut {
                rows.append(RightColumn(item: item, name: action.menuTitle, detail: shortcut, color: MenuPalette.faint))
            } else if item.submenu != nil {
                rows.append(RightColumn(item: item, name: item.title))
            } else if !item.isSeparatorItem, !item.isEnabled, item.action == nil, item.view == nil || item.view is MenuColumnView {
                rows.append(RightColumn(item: item, name: item.title, dimmed: true))
            }
        }
        guard !rows.isEmpty else { return }
        let reservesArrow = menu.items.contains { $0.submenu != nil }
        let special = Set(rows.map { ObjectIdentifier($0.item) })
        let plain = menu.items.filter { !$0.isSeparatorItem && !special.contains(ObjectIdentifier($0)) }
        let widths = rows.map { MenuColumnView.requiredWidth(item: $0.item, name: $0.name, detail: $0.detail, reservesArrow: reservesArrow, badge: $0.badge) }
            + plain.map { MenuColumnView.requiredWidth(item: $0, name: $0.title, detail: nil, reservesArrow: reservesArrow) }
            + plain.compactMap { $0.view?.frame.width }
        let width = max(menu.minimumWidth, widths.max() ?? 0)
        menu.minimumWidth = width
        for row in rows {
            row.item.attributedTitle = nil
            row.item.title = row.name
            if let view = row.item.view as? MenuColumnView {
                view.update(name: row.name, detail: row.detail, color: row.color, dimmed: row.dimmed, reservesArrow: reservesArrow, width: width, badge: row.badge, rowHeight: row.rowHeight)
            } else {
                row.item.view = MenuColumnView(item: row.item, name: row.name, detail: row.detail, color: row.color,
                                              dimmed: row.dimmed, reservesArrow: reservesArrow, width: width, badge: row.badge, rowHeight: row.rowHeight)
            }
            row.item.setAccessibilityLabel([row.name, row.detail].compactMap { $0 }.joined(separator: "，"))
        }
    }

    @discardableResult
    private func add(to menu: NSMenu, _ title: String, key: String = "", symbol: String? = nil, enabled: Bool = true,
                     checked: Bool = false, action: @escaping () -> Void) -> NSMenuItem {
        let item = MenuBarAction(title: L(title), key: key, action: action)
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        item.isEnabled = enabled
        item.state = checked ? .on : .off
        menu.addItem(item)
        return item
    }

    private func submenu(in menu: NSMenu, title: String, symbol: String? = nil, enabled: Bool = true) -> NSMenu {
        let item = NSMenuItem(title: L(title), action: nil, keyEquivalent: "")
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        item.isEnabled = enabled
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        item.submenu = submenu
        menu.addItem(item)
        return submenu
    }

    private func latencyIcon(_ milliseconds: Int?) -> NSImage {
        let color = MenuPalette.latency(milliseconds)
        return NSImage(size: NSSize(width: 12, height: 12), flipped: false) { _ in
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: 3, y: 3, width: 6, height: 6)).fill()
            return true
        }
    }
}

@MainActor
final class MenuBarAction: NSMenuItem {
    private let handler: () -> Void
    // attributedTitle also changes NSMenuItem.title. Always rebuild from the
    // original label, or each live refresh appends another shortcut to it.
    let menuTitle: String
    /// Drawn in the right column with the other details ("⌘M") instead of in AppKit's
    /// separate key-equivalent column, so everything on the right lines up.
    let shortcut: String?

    init(title: String, key: String, action: @escaping () -> Void) {
        handler = action
        menuTitle = title
        shortcut = key.isEmpty ? nil : "⌘" + key.uppercased()
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func invoke() { handler() }
}

/// Neutral policy values and latency badges; the outbound-mode badge keeps its
/// accent. Semantic warning/failure colours adapt to the menu's appearance.
enum MenuPalette {
    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
    }
    static let mode = dynamic(0x5A86DE, 0x8CB2F8)
    /// Policy values: secondary text, dark enough to read on the menu's vibrancy (a light
    /// grey such as #969AA2 washes out against the blurred desktop behind it).
    static let proxy = dynamic(0x5C6068, 0xC9CDD4)
    static let direct = proxy
    static let latencyBackground = dynamic(0xD7D9DD, 0x666B73)
    static let latencyForeground = dynamic(0x50545C, 0xF3F4F6)
    // Badge size and spacing, measured for two-digit and three-digit values (287 ms / 303 ms).
    // Keep these opaque badge fills stable across menu appearances.
    static let latencyGood = dynamic(0x5DD600, 0x5DD600)
    static let latencyMedium = dynamic(0xFFA100, 0xFFA100)
    static let latencyPoor = dynamic(0xED5954, 0xD74F4B)
    static let reject = dynamic(0xC62828, 0xF0453D)
    /// Warnings in the menu read as red too: a small orange on menu vibrancy looks brown.
    static let attention = reject
    /// Untested latency and shortcuts: the system's secondary label colour; tertiary is too
    /// faint to read on the menu.
    static let faint = NSColor.secondaryLabelColor

    static func latency(_ milliseconds: Int?) -> NSColor {
        switch LatencyClassification(milliseconds: milliseconds) {
        case .untested: faint
        case .good: latencyGood
        case .ok: latencyMedium
        case .slow, .timeout: latencyPoor
        }
    }
}
