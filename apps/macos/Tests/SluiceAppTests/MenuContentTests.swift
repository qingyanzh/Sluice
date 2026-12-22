import SluiceMenuKit
import AppKit
import XCTest
@testable import SluiceApp

/// The whole status menu, row by row, in the states that change what it lists: the menu is built
/// from a core whose state is set here (no core runs) and written out as text (`describe`), one
/// block between separators at a time.
@MainActor final class MenuContentTests: XCTestCase {
    private var directory: URL!
    private var suite: String!
    private var core: Core!
    private var item: MenuBarStatusItem!
    /// What the rows asked the app to open, in order.
    private var opened: [String] = []

    override func setUp() async throws {
        suite = "MenuContent.\(UUID())"
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        opened = []
        Updater.shared.availableVersion = nil
    }

    override func tearDown() async throws {
        item = nil
        core = nil
        Updater.shared.availableVersion = nil
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    /// A status item over a core that reads nothing of this Mac: profiles of its own, no core
    /// program, a fixed system proxy, no automatic tests. `config` has no `api-listen`, so
    /// nothing asks a running core for anything.
    private func makeItem(config: String, profiles: [String] = ["Default"]) throws {
        let folder = directory.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in profiles {
            try config.write(to: folder.appendingPathComponent(name + ".conf"), atomically: true, encoding: .utf8)
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: ApplicationVisibility.menuBarKey)   // no status item of the test's own
        defaults.set(folder.appendingPathComponent("Default.conf").path, forKey: "configPath")
        core = Core(defaults: defaults, profilesDirectory: folder)
        core.systemProxyStatus = { _, _, _ in SystemProxy.Status() }
        core.findCore = { nil }
        core.automaticLatencyEnabled = true
        item = MenuBarStatusItem(core: core, showPanel: { [unowned self] in opened.append("panel \($0.map { "\($0)" } ?? "-")") },
                                 showWindow: { [unowned self] in opened.append("window \($0.map { "\($0)" } ?? "-")") })
    }

    /// The menu as it is built ahead of a click, which starts no latency tests.
    private func blocks() -> [String] {
        _ = item.buildPrefetch()
        XCTAssertNil(core.automaticLatencyTask)
        XCTAssertEqual(item.menu.minimumWidth, 320)
        return describe(item.menu).split(separator: "---", omittingEmptySubsequences: false).map { $0.joined(separator: "\n") }
    }

    // MARK: The menu as text

    private func describe(_ menu: NSMenu, indent: String = "") -> [String] {
        XCTAssertFalse(menu.autoenablesItems, menu.title)
        return menu.items.flatMap { row in
            [indent + describe(row)] + (row.submenu.map { describe($0, indent: indent + "    ") } ?? [])
        }
    }

    private func describe(_ row: NSMenuItem) -> String {
        if row.isSeparatorItem { return "---" }
        if row.isSectionHeader { return "# " + row.title }
        let own = row as? MenuRowItem
        var facts = [own?.name ?? row.title]
        if row.state != .off { facts.append(row.state == .on ? "on" : "mixed") }
        if !row.isEnabled { facts.append("disabled") }
        if !row.keyEquivalent.isEmpty { facts.append("key " + modifiers(row.keyEquivalentModifierMask) + row.keyEquivalent) }
        if row.submenu == nil { facts.append(contentsOf: action(row)) }
        if let symbol = own?.symbolName { facts.append("symbol " + symbol) }
        else if let image = row.image { facts.append("image \(Int(image.size.width))×\(Int(image.size.height))") }
        if own?.showsImageAlways == true { facts.append("image always") }
        if let badge = own?.rowBadge { facts.append(describe(badge)) }
        if let title = row.attributedTitle, own?.rowBadge == nil { facts.append(ink(title)) }
        if let view = row.view { facts.append(describe(view)) }
        if let submenu = row.submenu { facts.append(contentsOf: describe(submenu: submenu, of: row)) }
        if let tip = row.toolTip { facts.append("tip " + tip) }
        // Nothing in this menu sets these; AppKit names a row after its action (`invoke`) by itself.
        if row.tag != 0 || row.representedObject != nil || row.identifier.map({ $0.rawValue != "invoke" }) == true
            || row.indentationLevel != 0 || row.isHidden || row.isAlternate || row.subtitle != nil { facts.append("unexpected attribute") }
        return facts.joined(separator: " · ")
    }

    private func modifiers(_ mask: NSEvent.ModifierFlags) -> String {
        [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .filter { mask.contains($0.0) }.map(\.1).joined()
    }

    private func action(_ row: NSMenuItem) -> [String] {
        guard row.action != nil else { return ["no action"] }
        return row.target === row ? [] : ["foreign target"]
    }

    private func describe(_ badge: MenuRowBadge) -> String {
        switch badge {
        case .text(let text): "badge " + text
        case .newItems(let count): "\(count) new"
        case .latency(let text, let milliseconds): "latency \(text) (\(milliseconds.map { "\($0)" } ?? "none"))"
        }
    }

    private func ink(_ title: NSAttributedString) -> String {
        let attributes = title.attributes(at: 0, effectiveRange: nil)
        guard title.length > 0, attributes[.font] as? NSFont == .menuFont(ofSize: 0), let color = attributes[.foregroundColor] as? NSColor else { return "no ink" }
        let named: [(String, NSColor)] = [("label", .labelColor), ("attention", NSColor(Verdict.attention.color)), ("problem", NSColor(Verdict.problem.color))]
        return "ink " + (named.first { MenuTint($0.1) == MenuTint(color) }?.0 ?? "other")
    }

    private func describe(_ view: NSView) -> String {
        switch view {
        case let row as MenuLatencyTestView: "test row “\(row.button.title)”"
        case let row as MenuColumnView:
            if let latency = row.latency { "column “\(row.name)” " + describe(MenuRowBadge.latency(latency.text, latency.milliseconds)) }
            else { "column “\(row.name)” “\(row.detail ?? "-")”" + (row.detailColor == .secondaryLabelColor ? "" : " coloured") }
        default: "view"
        }
    }

    /// A node submenu's badges stand in one column measured from its names, whatever the system
    /// font makes of them, and the submenu is wide enough for it.
    private func describe(submenu: NSMenu, of row: NSMenuItem) -> [String] {
        let nodes = submenu.items.compactMap { $0 as? MenuRowItem }.filter { if case .latency? = $0.rowBadge { true } else { false } }
        var facts = submenu.title == row.title ? [] : ["submenu “\(submenu.title)”"]
        guard !nodes.isEmpty else { return facts + (submenu.minimumWidth == 0 ? [] : ["at least \(Int(submenu.minimumWidth)) wide"]) }
        let edge = MenuRowItem.latencyRightEdge(fitting: nodes.map(\.name))
        let stops = nodes.map { ($0.attributedTitle?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.tabStops.map(\.location) }
        let fits = submenu.minimumWidth == MenuBarStatusItem.nodeMenuWidth(edge) && nodes.allSatisfy { $0.latencyEdge == edge }
            && stops.allSatisfy { $0 == [edge] }
        facts.append(fits ? "badge column" : "badges out of their column")
        return facts
    }

    // MARK: The menu in each state

    private static let windowRows =
        """
        显示主窗口 · symbol macwindow
        打开面板 · key ⌥⌘r · symbol rectangle.split.3x1
        """
    private static let ruleMode =
        """
        出站模式 · column “出站模式” “规则判定”
            直接连接 · key ⌥⌘1 · symbol arrow.left.and.right
            全局代理 · key ⌥⌘2 · symbol globe
            规则判定 · on · key ⌥⌘3 · symbol arrow.triangle.branch
        """
    private static let noSubscriptions =
        """
        订阅
            暂无订阅 · disabled · no action
            ---
            更新全部订阅 · disabled · key ⇧⌘u · symbol arrow.down.circle
            管理订阅… · symbol link
        """
    private static let noClients =
        """
        # 进程与客户端
        — · disabled · no action
        """
    private static let features =
        """
        功能
            活动 · key ⌘1 · symbol gauge.with.needle
            策略 · key ⌘2 · symbol signpost.right
            节点 · key ⌘3 · symbol point.3.connected.trianglepath.dotted
            规则 · key ⌘4 · symbol list.number
            出口守护 · key ⌘5 · symbol checkmark.shield
            ---
            最近请求 · symbol rectangle.split.3x1
            日志 · symbol rectangle.split.3x1
            查看事件 · symbol bell
            ---
            菜单栏显示 · symbol menubar.rectangle
                显示图标和实时速度 · on
                仅显示图标
                仅显示实时速度
                ---
                显示当前的出站模式 · on
            ---
            导出诊断信息… · symbol doc.zipper
            检查更新… · disabled · symbol arrow.down.circle
        """
    private static let profilesStopped =
        """
        切换配置
            Default · on
        重载配置 · disabled · key ⌘r · symbol arrow.triangle.2.circlepath
        """
    private static let quit =
        """
        退出 · key ⌘q
        """

    func testStoppedCoreWithNothingConfigured() throws {
        try stopped()
        XCTAssertEqual(blocks(), [
            Self.windowRows,
            Self.ruleMode,
            """
            暂无策略组 · 可在「策略」页新建 · disabled · no action
            """,
            Self.noSubscriptions,
            """
            网络质量 · disabled · column “网络质量” latency — (none)
            """,
            Self.noClients,
            """
            系统代理（配置没有本机代理端口） · disabled · key ⌥⌘s · symbol network
            增强模式（配置没有本机代理端口） · disabled · key ⌥⌘e · symbol shield.lefthalf.filled
            拷贝终端代理命令 · disabled · symbol terminal
            """,
            Self.features,
            Self.profilesStopped,
            Self.quit,
        ])
    }

    func testRunningCoreWithGroupsSubscriptionsAndTraffic() throws {
        try running()
        XCTAssertEqual(blocks(), [
            Self.windowRows,
            Self.ruleMode,
            """
            # 策略组
            Proxy · column “Proxy” “HK” · badge column
                测试延迟 · test row “测试延迟”
                ---
                HK · on · latency 42 ms (42)
                US · latency 失败 (-1)
                Auto · latency 失败 (-1)
                直连 · latency • — (-2)
            Auto · column “Auto” “US” · badge column
                测试延迟 · test row “正在测试… 1/2”
                ---
                HK · latency 42 ms (42)
                US · on · latency 正在测试… (none)
            Spread · column “Spread” “按连接分配” · badge column
                测试延迟 · test row “测试延迟”
                ---
                HK · latency 42 ms (42)
                US · latency 失败 (-1)
            AI · column “AI” “拒绝” · badge column
                测试延迟 · test row “测试延迟”
                ---
                拒绝 · on · latency — (none)
                US · latency 失败 (-1)
            Long · column “Long” “日本 东京 专线 03 倍率 …仅限晚间使用 请勿下载大文件” · badge column
                测试延迟 · test row “测试延迟”
                ---
                日本 东京 专线 03 倍率 1.5 高速稳定 流媒体解锁 原生地址 备用线路 仅限晚间使用 请勿下载大文件 · on · latency — (none) · tip 日本 东京 专线 03 倍率 1.5 高速稳定 流媒体解锁 原生地址 备用线路 仅限晚间使用 请勿下载大文件
                SG · latency 480 ms (480)
            """,
            """
            订阅 · 4 new
                # Airport
                28 个节点 · 已用 40 GB / 100 GB · 剩余 60% · no action · ink label
                # Backup
                12 个节点 · no action · ink label
                更新未完成：连接超时 · no action · ink attention
                # Empty
                0 个节点 · no action · ink label
                尚无可用节点：连接超时 · no action · ink problem
                「Airport 1」新增 1 个节点 · disabled · no action
                「Airport 2」新增 2 个节点 · disabled · no action
                「Airport 3」新增 3 个节点 · disabled · no action
                ---
                更新全部订阅 · key ⇧⌘u · symbol arrow.down.circle
                管理订阅… · symbol link
            """,
            """
            网络质量 · column “网络质量” latency 42 ms (42)
            """,
            """
            # 进程与客户端
            设备 192.0.2.1 · image 16×16 · image always · badge ↓ 3.0 MB/s
            设备 192.0.2.2 · image 16×16 · image always · badge ↑ 86 KB/s
            设备 192.0.2.3 · image 16×16 · image always · badge 7 MB
            设备 192.0.2.4 · image 16×16 · image always · badge 6 MB
            设备 192.0.2.5 · image 16×16 · image always · badge 5 MB
            设备 192.0.2.6 · image 16×16 · image always · badge 4 MB
            设备 192.0.2.7 · image 16×16 · image always · badge 3 MB
            设备 192.0.2.8 · image 16×16 · image always · badge 2 MB
            全部 10 个应用…
            """,
            """
            系统代理 · on · key ⌥⌘s · symbol network
            增强模式 · key ⌥⌘e · symbol shield.lefthalf.filled
            拷贝终端代理命令 · symbol terminal
            """,
            Self.features,
            """
            切换配置
                Default · on
                Travel
            重载配置 · key ⌘r · symbol arrow.triangle.2.circlepath
            """,
            Self.quit,
        ])
    }

    func testEnhancedModeWithTheGlobalExit() throws {
        try enhancedGlobal()
        XCTAssertEqual(blocks(), [
            Self.windowRows,
            """
            出站模式 · column “出站模式” “全局代理”
                直接连接 · key ⌥⌘1 · symbol arrow.left.and.right
                全局代理 · on · key ⌥⌘2 · symbol globe
                规则判定 · key ⌥⌘3 · symbol arrow.triangle.branch
            """,
            """
            全局出口 · column “全局出口” “US 01” · badge column
                测试延迟 · test row “正在测试… 2/3”
                ---
                US 01 · on · latency 180 ms (180)
                DIRECT · latency — (none)
                HK · latency 正在测试… (none)
                Proxy · latency 42 ms (42)
            """,
            """
            订阅
                # Airport
                1 个节点 · no action · ink label
                ---
                正在更新… · disabled · key ⇧⌘u · symbol arrow.down.circle
                管理订阅… · symbol link
            """,
            """
            网络质量 · column “网络质量” latency 180 ms (180)
            """,
            """
            # 进程与客户端
            系统进程 · image 16×16 · image always · badge ↑ 5.0 MB/s
            """,
            """
            系统代理 · on · key ⌥⌘s · symbol network
            增强模式 · on · key ⌥⌘e · symbol shield.lefthalf.filled
            拷贝终端代理命令 · symbol terminal
            """,
            """
            功能
                活动 · key ⌘1 · symbol gauge.with.needle
                策略 · key ⌘2 · symbol signpost.right
                节点 · key ⌘3 · symbol point.3.connected.trianglepath.dotted
                规则 · key ⌘4 · symbol list.number
                出口守护 · key ⌘5 · symbol checkmark.shield
                ---
                最近请求 · symbol rectangle.split.3x1
                日志 · symbol rectangle.split.3x1
                查看事件 · symbol bell
                ---
                菜单栏显示 · symbol menubar.rectangle
                    显示图标和实时速度
                    仅显示图标
                    仅显示实时速度 · on
                    ---
                    显示当前的出站模式
                ---
                导出诊断信息… · symbol doc.zipper
                更新到 Sluice 9.9.9… · symbol arrow.down.circle.fill
            """,
            """
            切换配置
                Default · on
            重载配置 · key ⌘r · symbol arrow.triangle.2.circlepath
            """,
            Self.quit,
        ])
    }

    func testDirectModeWhileATakeoverSwitches() throws {
        try switchingDirect()
        XCTAssertEqual(blocks(), [
            Self.windowRows,
            """
            出站模式 · disabled · column “出站模式” “直接连接”
                直接连接 · on · disabled · key ⌥⌘1 · symbol arrow.left.and.right
                全局代理 · disabled · key ⌥⌘2 · symbol globe
                规则判定 · disabled · key ⌥⌘3 · symbol arrow.triangle.branch
            """,
            "",
            Self.noSubscriptions,
            """
            网络质量 · column “网络质量” latency 正在测试… (none)
            """,
            """
            # 进程与客户端
            暂无流量 · disabled · no action
            """,
            """
            系统代理（正在切换） · on · disabled · key ⌥⌘s · symbol network
            增强模式（正在切换） · on · disabled · key ⌥⌘e · symbol shield.lefthalf.filled
            拷贝终端代理命令 · symbol terminal
            """,
            Self.features,
            Self.profilesStopped,
            Self.quit,
        ])
    }

    func testFailedCoreListsTheCatalog() throws {
        try failed()
        XCTAssertEqual(blocks(), [
            Self.windowRows,
            Self.ruleMode,
            """
            # 策略组
            Proxy · column “Proxy” “HK” · badge column
                测试延迟 · test row “测试延迟”
                ---
                HK · on · latency — (none)
            """,
            Self.noSubscriptions,
            """
            网络质量 · column “网络质量” latency — (none)
            """,
            Self.noClients,
            """
            系统代理 · key ⌥⌘s · symbol network
            增强模式 · key ⌥⌘e · symbol shield.lefthalf.filled
            拷贝终端代理命令 · symbol terminal
            """,
            Self.features,
            Self.profilesStopped,
            Self.quit,
        ])
    }

    // MARK: What the rows do

    /// The rows that open something open the right thing. The takeover switches, 重载配置, 切换配置,
    /// 拷贝终端代理命令 and 退出 are not run here: they act on this Mac.
    func testRowsOpenTheirPages() throws {
        try running()
        _ = blocks()
        for path in [["显示主窗口"], ["打开面板"], ["订阅", "管理订阅…"], ["设备 192.0.2.1"], ["设备 192.0.2.3"], ["全部 10 个应用…"],
                     ["功能", "活动"], ["功能", "策略"], ["功能", "节点"], ["功能", "规则"], ["功能", "出口守护"],
                     ["功能", "最近请求"], ["功能", "日志"]] {
            try run(path)
        }
        XCTAssertEqual(opened, ["window -", "panel -", "window subscriptions", "panel active", "panel traffic", "panel traffic",
                                "window activity", "window policy", "window nodes", "window rule", "window egressGuard",
                                "panel recent", "panel logs"])
        XCTAssertFalse(core.requestedEvents)
        try run(["功能", "查看事件"])
        XCTAssertTrue(core.requestedEvents)
        XCTAssertEqual(opened.last, "window -")
    }

    func testRowsChangeTheModeTheExitAndTheDisplay() throws {
        try enhancedGlobal()
        _ = blocks()
        try run(["全局出口", "HK"])
        XCTAssertEqual(core.globalRoute?.selected, "HK")
        try run(["出站模式", "直接连接"])
        XCTAssertEqual(core.mode, "direct")
        try run(["功能", "菜单栏显示", "仅显示图标"])
        XCTAssertEqual(core.preferences.string(forKey: "menuBarDisplayMode"), MenuBarDisplayMode.iconOnly.rawValue)
        try run(["功能", "菜单栏显示", "显示当前的出站模式"])
        XCTAssertEqual(core.preferences.object(forKey: "menuBarShowOutboundMode") as? Bool, true)
    }

    // MARK: The open menu

    /// An open menu is not rebuilt and holds still for background readings; a test started from it
    /// shows in every row it covers, 网络质量 included, through to its results.
    func testAnOpenMenuFollowsOnlyATestStartedFromIt() throws {
        try makeItem(config: "[Rule]\nFINAL,Proxy\n")
        core.state = .running
        core.groups = [group("Proxy", "select", selected: "HK", ["HK", "US"])]
        core.nodeLatencies = ["HK": 42]
        _ = blocks()
        let rows = item.menu.items
        item.menuWillOpen(item.menu)
        defer { item.menuDidClose(item.menu) }
        item.menuNeedsUpdate(item.menu)
        XCTAssertTrue(item.menu.items.elementsEqual(rows, by: ===), "rebuilt while open")
        core.nodeLatencies = ["HK": 50, "US": 60]
        XCTAssertEqual(try readings(), ["42 ms", "—", "42 ms"])
        core.testingGroups = ["Proxy"]
        XCTAssertEqual(try readings(), ["正在测试…", "正在测试…", "正在测试…"])
        core.testingGroups = []
        XCTAssertEqual(try readings(), ["50 ms", "60 ms", "50 ms"])
    }

    /// The test row brings its own submenu up to date when its test ends.
    func testTheGlobalTestRowRefreshesItsNodes() throws {
        try enhancedGlobal()
        _ = blocks()
        let test = try XCTUnwrap(row(["全局出口", "测试延迟"]).view as? MenuLatencyTestView)
        core.batchPendingNodes = []
        core.nodeLatencies["HK"] = 77
        test.refreshResults?()
        XCTAssertEqual(try row(["全局出口", "HK"]).rowBadge, .latency("77 ms", 77))
    }

    /// A test that could not be carried out offers to be tried again, in its own row alone.
    func testATestThatCouldNotRunOffersAnotherTry() throws {
        try makeItem(config: "[Rule]\nFINAL,Proxy\n")
        core.state = .running
        core.groups = [group("Proxy", "select", selected: "HK", ["HK"]), group("Video", "select", selected: "HK", ["HK"])]
        core.unfinishedGroupTests = ["Proxy"]
        _ = blocks()
        let title = { (name: String) in (try self.row([name, "测试延迟"]).view as? MenuLatencyTestView)?.button.title }
        XCTAssertEqual(try title("Proxy"), "测试失败 · 点按重试")
        XCTAssertEqual(try title("Video"), "测试延迟")

        try enhancedGlobal()
        core.batchPendingNodes = []
        core.batchTestUnfinished = true
        _ = blocks()
        XCTAssertEqual(try title("全局出口"), "测试失败 · 点按重试")
    }

    /// Opening the menu starts the automatic latency tests; building it ahead does not (`blocks`).
    func testOpeningStartsTheAutomaticTests() throws {
        try makeItem(config: "[Rule]\nFINAL,Proxy\n")
        core.state = .running
        core.groups = [group("Proxy", "select", selected: "HK", ["HK"])]
        _ = blocks()
        item.menuNeedsUpdate(item.menu)
        XCTAssertNotNil(core.automaticLatencyTask)
        core.cancelAutomaticLatencyTests()
    }

    private func row(_ path: [String]) throws -> MenuRowItem {
        var menu: NSMenu? = item.menu
        var found: MenuRowItem?
        for name in path {
            found = try XCTUnwrap(menu?.items.lazy.compactMap { $0 as? MenuRowItem }.first { $0.name == name }, path.joined(separator: " → "))
            menu = found?.submenu
        }
        return try XCTUnwrap(found)
    }

    private func run(_ path: [String]) throws { try XCTUnwrap(row(path) as? MenuBarAction).run() }

    /// HK, US and 网络质量 as they read once the open menu's timer has fired.
    private func readings() throws -> [String] {
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let nodes = try ["HK", "US"].map { name -> String in
            guard case .latency(let text, _)? = try row(["Proxy", name]).rowBadge else { return "none" }
            return text
        }
        return nodes + [(try row(["网络质量"]).view as? MenuColumnView)?.latency?.text ?? "none"]
    }

    // MARK: States

    private func stopped() throws {
        try makeItem(config: "[General]\n")
    }

    /// The rule mode of a running core with the system proxy on, every kind of group, a group
    /// test half done, subscriptions in each state and more apps than the menu lists.
    private func running() throws {
        try makeItem(config: "[General]\nhttp-listen = 127.0.0.1:6252\nsocks5-listen = 127.0.0.1:6253\n[Rule]\nFINAL,Proxy\n",
                     profiles: ["Default", "Travel"])
        core.state = .running
        core.systemProxyOn = true
        let long = "日本 东京 专线 03 倍率 1.5 高速稳定 流媒体解锁 原生地址 备用线路 仅限晚间使用 请勿下载大文件"
        core.groups = [
            group("Proxy", "select", selected: "HK", ["HK", "US", "Auto", "DIRECT"]),
            group("Auto", "url-test", selected: "US", ["HK", "US"]),
            group("Spread", "load-balance", selected: "", ["HK", "US"]),
            group("Chain", "relay", selected: "", ["HK", "US"]),
            group("@Airport/group/AI", "select", selected: "REJECT", ["REJECT", "US"]),
            group("Long", "select", selected: long, [long, "SG"]),
        ]
        core.nodeLatencies = ["HK": 42, "US": -1, "SG": 480, "DIRECT": LatencyValue.noRoundTrip]
        core.testingGroups = ["Auto"]
        core.groupPendingOptions = ["Auto": ["US"]]
        core.groupTestCounts = ["Auto": LatencyTestProgress(done: 1, total: 2)]
        core.subscriptions = [
            SubscriptionStatus(group: "Airport", url: "https://example.test/a", upload: 1 << 30, download: 39 << 30, total: 100 << 30, nodeCount: 28),
            SubscriptionStatus(group: "Backup", url: "https://example.test/b", lastFetch: 1, lastError: "operation timed out", nodeCount: 12),
            SubscriptionStatus(group: "Empty", url: "https://example.test/c", lastError: "operation timed out"),
            SubscriptionStatus(group: "Rules", url: "sluice:smart", template: TemplateInfo(version: 0, from: "builtin")),
        ]
        core.subscriptionNotices = (1...4).map {
            SubscriptionNotice(source: "Airport \($0)", change: .init(at: UInt64($0), added: (0..<$0).map { "N\($0)" }, removed: []))
        }
        core.activeConnections = try connections([
            ("\u{2063}device:192.0.2.1", 1024, 3 << 20), ("\u{2063}device:192.0.2.2", 86 << 10, 1024), ("\u{2063}sluice-internal", 0, 0),
        ])
        core.stats = TrafficStats(up: 0, down: 0, active: 0, policies: [], nodes: [], apps: (3...9).map {
            AppTrafficTotal(process: "\u{2063}device:192.0.2.\($0)", outbound: "HK", policy: "Proxy", up: 0, down: UInt64(10 - $0) << 20)
        }, history: [])
    }

    /// Enhanced mode with the global exit, its nodes being tested, a subscription update under
    /// way, a new version, and the status item's display settings changed.
    private func enhancedGlobal() throws {
        try makeItem(config: "[General]\nsocks5-listen = 127.0.0.1:6253\nenhanced-mode = true\n[Rule]\nFINAL,Proxy\n")
        core.preferences.set(MenuBarDisplayMode.speedOnly.rawValue, forKey: "menuBarDisplayMode")
        core.preferences.set(false, forKey: "menuBarShowOutboundMode")
        core.state = .running
        core.privileged = true
        core.systemProxyOn = true
        core.mode = "global"
        core.groups = [group("Proxy", "select", selected: "HK", ["HK", "US"])]
        core.globalRoute = GlobalRoute(selected: "@Airport/US%2001", options: ["@Airport/US%2001", "DIRECT", "HK", "Proxy"])
        core.nodeLatencies = ["@Airport/US%2001": 180, "HK": 42]
        core.batchPendingNodes = ["HK"]
        core.batchTotal = 3
        core.subscriptions = [SubscriptionStatus(group: "Airport", url: "https://example.test/a", nodeCount: 1)]
        core.updatingSubscriptions = true
        core.activeConnections = try connections([("\u{2063}sluice-system", 5 << 20, 1024)])
        Updater.shared.availableVersion = "9.9.9"
    }

    /// Direct mode while a takeover switch is still being carried out.
    private func switchingDirect() throws {
        try makeItem(config: "[General]\nhttp-listen = 127.0.0.1:6252\n[Rule]\nFINAL,DIRECT\n")
        core.state = .running
        core.mode = "direct"
        core.groups = [group("Proxy", "select", selected: "HK", ["HK"])]
        core.nodeLatencies = ["DIRECT": 8]
        core.testingNodes = ["DIRECT"]
        core.pendingTakeover = PendingTakeover(id: UUID(), control: .enhancedMode, target: .enhanced, keepCoreOnDisable: false)
    }

    /// A core that could not start: the groups and the global exit come from the profile's catalog.
    private func failed() throws {
        try makeItem(config: "[General]\nhttp-listen = [::1]:6252\n[Proxy]\nHome = http, 192.0.2.1, 80\n[Rule]\nFINAL,Proxy\n")
        core.findCore = { URL(fileURLWithPath: "/nonexistent/sluice") }
        core.state = .failed("端口被占用")
        core.catalogGroups = [group("Proxy", "select", selected: "HK", ["HK"])]
    }

    private func group(_ name: String, _ type: String, selected: String, _ options: [String]) -> PolicyGroup {
        PolicyGroup(group: name, type: type, selected: selected, options: options.map { GroupOption(name: $0, latencyMs: nil) })
    }

    private func connections(_ rates: [(process: String, up: Int, down: Int)]) throws -> [ActiveConnection] {
        let rows: [[String: Any]] = rates.enumerated().map { index, client in
            ["id": index + 1, "start_ms": 0, "network": "tcp", "target": "example.test:443", "rule": "FINAL", "policy": "Proxy", "chain": ["HK"],
             "outbound": "HK", "process": client.process, "up": 512, "down": 0, "rate_up": client.up, "rate_down": client.down]
        }
        return try JSONDecoder().decode([ActiveConnection].self, from: JSONSerialization.data(withJSONObject: rows))
    }
}
