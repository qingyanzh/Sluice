import AppKit
import SwiftUI

/// One command of the app: its name, symbol and main-menu shortcut, defined once here. The main menu, the context menus, the toolbars, the inspector's
/// “…” menus and ⌘K all take a command from here; what it does and whether it can run now
/// come from whoever offers it (a page, a row, the core) as a `CommandAction`.
/// `CommandSourceLintTests` keeps menus, toolbars and the palette from naming commands themselves.
struct AppCommand: Hashable, Identifiable {
    let id: String
    /// The menu title, with “…” when the command asks for more before it acts (HIG, Menus).
    let title: String
    let icon: String
    /// Shown and used only in the main menu (HIG: context menus show no shortcuts).
    var shortcut: KeyboardShortcut?
    /// What the shortcut means to a text field (⌘⌫ deletes to the line's start, ↩ submits).
    /// While the user types, the menu item hands the key to the field instead of acting.
    var textAction: Selector?

    /// The title without the ellipsis: toolbar items and buttons act or open at once.
    var shortTitle: String { title.hasSuffix("…") ? String(title.dropLast()) : title }

    static func == (a: AppCommand, b: AppCommand) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

// MARK: - The commands

extension AppCommand {
    // 文件
    static let newItem = AppCommand(id: "file.new", title: "新建", icon: "plus", shortcut: KeyboardShortcut("n"))
    static let newProfile = AppCommand(id: "file.newProfile", title: "新建配置…", icon: "doc.badge.plus", shortcut: KeyboardShortcut("n", modifiers: [.command, .shift]))
    static let restoreBundle = AppCommand(id: "file.restoreBundle", title: "从配置包恢复…", icon: "square.and.arrow.down")
    static let exportBundle = AppCommand(id: "file.exportBundle", title: "导出配置包…", icon: "square.and.arrow.up")
    static let exportDiagnostics = AppCommand(id: "file.exportDiagnostics", title: "导出诊断信息…", icon: "doc.zipper")

    // 编辑
    static let find = AppCommand(id: "edit.find", title: "查找", icon: "magnifyingglass", shortcut: KeyboardShortcut("f"))

    // 显示
    static let commandPalette = AppCommand(id: "view.palette", title: "命令面板…", icon: "command", shortcut: KeyboardShortcut("k"))
    /// Ours, not SwiftUI's `InspectorCommands`: that one joined the system's English verb to the
    /// toolbar item's name (“Hide检查器”). The title follows the state where offered.
    static let inspector = AppCommand(id: "view.inspector", title: "显示检查器", icon: Symbols.inspector, shortcut: KeyboardShortcut("i", modifiers: [.control, .command]))
    static func page(_ pane: Pane) -> AppCommand {
        let number = Pane.numbered.firstIndex(of: pane).map { KeyboardShortcut(KeyEquivalent(Character("\($0 + 1)"))) }
        return AppCommand(id: "view.page." + pane.rawValue, title: pane.title, icon: pane.icon, shortcut: number)
    }
    static func panelView(_ view: RequestsViewKind) -> AppCommand {
        AppCommand(id: "view.panel." + view.rawValue, title: view.destinationTitle, icon: "rectangle.split.3x1")
    }
    /// ⌘1…⌘6 for the panel's views, in the order of its switch. Only while the panel is in front,
    /// where the pages give the numbers up (`ViewMenuItems`): the command itself has none.
    static func panelShortcut(_ view: RequestsViewKind) -> KeyboardShortcut? {
        RequestsViewKind.allCases.firstIndex(of: view).map { KeyboardShortcut(KeyEquivalent(Character("\($0 + 1)"))) }
    }

    // 代理
    static let systemProxy = AppCommand(id: "proxy.systemProxy", title: "系统代理", icon: "network", shortcut: KeyboardShortcut("s", modifiers: [.command, .option]))
    static let enhancedMode = AppCommand(id: "proxy.enhancedMode", title: "增强模式", icon: "shield.lefthalf.filled", shortcut: KeyboardShortcut("e", modifiers: [.command, .option]))
    static func mode(_ mode: OutboundMode) -> AppCommand {
        let index = OutboundMode.allCases.firstIndex(of: mode) ?? 0
        return AppCommand(id: "proxy.mode." + mode.rawValue, title: mode.title, icon: mode.icon,
                          shortcut: KeyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command, .option]))
    }
    static let switchProfile = AppCommand(id: "proxy.switchProfile", title: "切换配置", icon: "doc.on.doc")
    static let testLatency = AppCommand(id: "proxy.testLatency", title: "测试延迟", icon: "speedometer", shortcut: KeyboardShortcut("t", modifiers: [.command, .shift]))
    static let updateSubscriptions = AppCommand(id: "proxy.updateSubscriptions", title: "更新全部订阅", icon: Symbols.refresh, shortcut: KeyboardShortcut("u", modifiers: [.command, .shift]))
    static let reload = AppCommand(id: "proxy.reload", title: "重载配置", icon: Symbols.reload, shortcut: KeyboardShortcut("r"))

    // 规则与策略：新建
    static let addRule = AppCommand(id: "rules.add", title: "添加规则…", icon: "plus")
    static let testRule = AppCommand(id: "rules.test", title: "测试规则…", icon: "scope", shortcut: KeyboardShortcut("t", modifiers: [.command, .control]))
    static let addScript = AppCommand(id: "scripts.add", title: "新建脚本…", icon: "plus")
    static let batchEditRules = AppCommand(id: "rules.batch", title: "批量编辑规则…", icon: "square.and.pencil")
    static let testRewrite = AppCommand(id: "rewrite.test", title: "测试重写…", icon: "scope")
    static let mapLocal = AppCommand(id: "rewrite.mapLocal", title: "添加本地映射…", icon: "doc")
    static let mapRemote = AppCommand(id: "rewrite.mapRemote", title: "添加远程映射…", icon: "arrow.triangle.branch")
    static let addURLRewrite = AppCommand(id: "rewrite.addURL", title: "添加 URL 重写…", icon: "link")
    static let addHeaderRewrite = AppCommand(id: "rewrite.addHeader", title: "添加头重写…", icon: "list.bullet.rectangle")
    static let addBodyRewrite = AppCommand(id: "rewrite.addBody", title: "添加正文重写…", icon: "text.quote")
    static let newGroup = AppCommand(id: "groups.new", title: "新建策略组…", icon: "plus")
    static let addSubscription = AppCommand(id: "nodes.addSubscription", title: "添加订阅…", icon: "link.badge.plus")
    static let addNode = AppCommand(id: "nodes.add", title: "添加节点…", icon: "plus.circle")
    static let newChain = AppCommand(id: "nodes.newChain", title: "新建链路…", icon: "point.3.connected.trianglepath.dotted")

    // 规则与策略：所选对象
    static let edit = AppCommand(id: "object.edit", title: "编辑…", icon: "pencil", shortcut: KeyboardShortcut(.return, modifiers: []),
                                 textAction: #selector(NSResponder.insertNewline(_:)))
    static let toggleEnabled = AppCommand(id: "object.toggle", title: "启用或停用", icon: "nosign")
    static let moveUp = AppCommand(id: "object.moveUp", title: "上移", icon: "arrow.up", shortcut: KeyboardShortcut(.upArrow, modifiers: [.command, .option]))
    static let moveDown = AppCommand(id: "object.moveDown", title: "下移", icon: "arrow.down", shortcut: KeyboardShortcut(.downArrow, modifiers: [.command, .option]))
    static let moveToTop = AppCommand(id: "object.moveToTop", title: "移到规则开头", icon: "arrow.up.to.line")
    static let moveToBottom = AppCommand(id: "object.moveToBottom", title: "移到最终规则之前", icon: "arrow.down.to.line")
    static let insertAbove = AppCommand(id: "rules.insertAbove", title: "在上方插入规则…", icon: "text.insert")
    static let showHitRequests = AppCommand(id: "rules.hits", title: "查看命中的请求", icon: "arrow.up.arrow.down.circle")
    static let rename = AppCommand(id: "object.rename", title: "重命名…", icon: "character.cursor.ibeam")
    static let showDetails = AppCommand(id: "object.details", title: "查看详情", icon: "info.circle")
    static let delete = AppCommand(id: "object.delete", title: "删除", icon: "trash")
    static let copyName = AppCommand(id: "object.copyName", title: "拷贝名称", icon: "doc.on.doc")
    static let copyServer = AppCommand(id: "nodes.copyServer", title: "拷贝服务器", icon: "doc.on.doc")
    /// A submenu of the manual groups that list the node: choosing one selects the node there.
    static let useInGroup = AppCommand(id: "nodes.useInGroup", title: "用于策略组", icon: "checkmark.circle")
    static let setGlobalExit = AppCommand(id: "nodes.setGlobalExit", title: "设为全局出口", icon: "globe")
    static let showSourceOnly = AppCommand(id: "subscriptions.only", title: "仅显示此订阅的节点", icon: Symbols.filter)
    static let copyAddress = AppCommand(id: "subscriptions.copyAddress", title: "拷贝订阅地址", icon: "doc.on.doc")
    static let updateSubscription = AppCommand(id: "subscriptions.update", title: "更新此订阅", icon: Symbols.refresh)
    static let selectNode = AppCommand(id: "groups.select", title: "选择节点", icon: "checkmark.circle")
    /// A policy group's member on the nodes page, its one home: the row selected there, its
    /// details in that page's inspector.
    static let showInNodes = AppCommand(id: "members.showInNodes", title: "在节点页查看", icon: "arrow.right.circle")
    static let duplicateGroup = AppCommand(id: "groups.duplicate", title: "复制为本地策略组…", icon: "plus.square.on.square")
    static let overrideGroup = AppCommand(id: "groups.override", title: "在本地修改此组…", icon: "pencil")
    static let setDefaultExit = AppCommand(id: "groups.defaultExit", title: "设为默认出口", icon: "flag")
    static let relatedRule = AppCommand(id: "groups.rule", title: "关联专用规则…", icon: Symbols.rule)
    static let groupReferences = AppCommand(id: "groups.references", title: "查看引用与执行链", icon: "point.3.connected.trianglepath.dotted")
    static let policyFlow = AppCommand(id: "groups.flow", title: "引用关系", icon: "point.3.connected.trianglepath.dotted")

    // 请求
    static let newRuleFromRequest = AppCommand(id: "request.newRule", title: "新建规则", icon: "plus")
    static let copyRequest = AppCommand(id: "request.copy", title: "拷贝", icon: "doc.on.doc")
    static let filterHost = AppCommand(id: "request.filterHost", title: "仅显示此主机的请求", icon: Symbols.filter)
    static let filterApplication = AppCommand(id: "request.filterApp", title: "仅显示此应用的请求", icon: Symbols.filter)
    static let showRule = AppCommand(id: "request.showRule", title: "在规则页查看", icon: "arrow.right.circle")
    static let trace = AppCommand(id: "request.trace", title: "路由追踪…", icon: "point.topleft.down.to.point.bottomright.curvepath")
    static let decrypt = AppCommand(id: "request.decrypt", title: "解密此主机的 HTTPS（MITM）", icon: "lock.open")
    static let addToGuard = AppCommand(id: "request.guard", title: "加入出口守护", icon: "checkmark.shield")

    // 出口守护：所选服务
    static let checkService = AppCommand(id: "guard.check", title: "检测", icon: "arrow.clockwise")
    /// The activity page's service row: stop checking it (K3; a choice of what to show).
    static let stopCheckingService = AppCommand(id: "activity.stopService", title: "不再检测", icon: "minus.circle")
    static let copyAllowedExits = AppCommand(id: "guard.copyExits", title: "拷贝允许的出口", icon: "doc.on.doc")
    static let removeGuard = AppCommand(id: "guard.remove", title: "移除", icon: "trash")
    static let copyCurl = AppCommand(id: "request.curl", title: "拷贝为 cURL", icon: "terminal")
    static let replay = AppCommand(id: "request.replay", title: "重放", icon: "arrow.clockwise")
    static let editRequest = AppCommand(id: "request.edit", title: "编辑并重发…", icon: "square.and.pencil")
    static let compareBase = AppCommand(id: "request.compareBase", title: "设为对比基准", icon: "flag")
    static let compare = AppCommand(id: "request.compare", title: "与基准对比…", icon: "arrow.left.arrow.right")
    static let requestScript = AppCommand(id: "request.requestScript", title: "新建请求脚本…", icon: "curlybraces")
    static let responseScript = AppCommand(id: "request.responseScript", title: "新建响应脚本…", icon: "curlybraces")
    static let copyValue = AppCommand(id: "body.copyValue", title: "拷贝值", icon: "doc.on.doc")
    static let copyKey = AppCommand(id: "body.copyKey", title: "拷贝名称", icon: "doc.on.doc")
    static let revealApp = AppCommand(id: "request.revealApp", title: "在访达中显示应用", icon: "folder")
    static let disconnect = AppCommand(id: "request.disconnect", title: "断开连接", icon: "xmark.circle",
                                       shortcut: KeyboardShortcut(.delete, modifiers: .command),
                                       textAction: #selector(NSResponder.deleteToBeginningOfLine(_:)))
    static let pauseUpdates = AppCommand(id: "request.pause", title: "暂停更新", icon: "pause")
    static let clearRequests = AppCommand(id: "request.clear", title: "清除请求", icon: "trash")
    static let copyDomain = AppCommand(id: "dns.copyDomain", title: "拷贝域名", icon: "doc.on.doc")
    /// A rule set's row on the rule sets page, from a rule that reads it (its one home, 5).
    static let showInRuleSets = AppCommand(id: "ruleSets.show", title: "在规则集页查看", icon: "arrow.right.circle")
    static let copyRuleSetAddress = AppCommand(id: "ruleSets.copyAddress", title: "拷贝规则集地址", icon: "doc.on.doc")
    /// One remote rule set or module downloaded now, whatever its interval.
    static let updateNow = AppCommand(id: "source.updateNow", title: "立即更新", icon: Symbols.refresh)
    static let copyExit = AppCommand(id: "activity.copyExit", title: "拷贝出口 IP", icon: "doc.on.doc")
    static let showConnections = AppCommand(id: "activity.connections", title: "在面板中查看连接", icon: "arrow.right.circle")
    static let openGuard = AppCommand(id: "activity.openGuard", title: "打开出口守护", icon: "arrow.right.circle")
    static let openPolicy = AppCommand(id: "activity.openPolicy", title: "在策略页打开", icon: "arrow.right.circle")
    static let pinApp = AppCommand(id: "activity.pin", title: "始终显示", icon: "pin")
    static let hideApp = AppCommand(id: "activity.hide", title: "不再显示", icon: "minus.circle")
    static let refreshUsage = AppCommand(id: "accounts.refresh", title: "刷新用量", icon: "arrow.clockwise")
    static let editNote = AppCommand(id: "accounts.note", title: "修改备注…", icon: "pencil")
    static let removeAccount = AppCommand(id: "accounts.remove", title: "移除账号", icon: "trash")
    static let copyLog = AppCommand(id: "logs.copy", title: "拷贝完整日志", icon: "doc.on.doc")
    static let copyAnswers = AppCommand(id: "dns.copyAnswers", title: "拷贝解析结果", icon: "doc.on.doc")

    // 代理（续）、窗口：⌘K 也有的
    static let revealInFinder = AppCommand(id: "object.revealInFinder", title: "在访达中显示", icon: "folder")
    static let copyLocation = AppCommand(id: "object.copyLocation", title: "拷贝地址", icon: "doc.on.doc")
    static let copyPath = AppCommand(id: "object.copyPath", title: "拷贝路径", icon: "doc.on.doc")
    static let runScript = AppCommand(id: "proxy.runScript", title: "运行脚本", icon: "play.circle")
    static let checkGuard = AppCommand(id: "proxy.checkGuard", title: "重新检测出口", icon: "checkmark.shield")
    static let events = AppCommand(id: "window.events", title: "查看事件", icon: "bell")

    // 菜单栏状态菜单：只在那里有的两项（主窗口在“窗口”菜单里由系统列出；⌘M 是系统的“最小化”，
    // ⌘C 是“拷贝”，所以都不带快捷键）
    static let showMainWindow = AppCommand(id: "window.main", title: "显示主窗口", icon: "macwindow")
    static let copyTerminalProxy = AppCommand(id: "proxy.copyTerminal", title: "拷贝终端代理命令", icon: "terminal")

    // 窗口与帮助
    static let openPanel = AppCommand(id: "window.panel", title: "打开面板", icon: "rectangle.split.3x1", shortcut: KeyboardShortcut("r", modifiers: [.command, .option]))
    static let userGuide = AppCommand(id: "help.userGuide", title: "Sluice 用户指南", icon: "book")
    static let reportProblem = AppCommand(id: "help.report", title: "报告问题…", icon: "exclamationmark.bubble")

    /// Every fixed command, for the checks: one title and one shortcut each.
    static let catalog: [AppCommand] = [
        newItem, newProfile, restoreBundle, exportBundle, exportDiagnostics, find, commandPalette,
        systemProxy, enhancedMode, switchProfile, testLatency, updateSubscriptions, reload,
        addRule, testRule, batchEditRules, addScript, testRewrite, mapLocal, mapRemote, addURLRewrite, addHeaderRewrite, addBodyRewrite, newGroup, addSubscription, addNode, newChain,
        edit, toggleEnabled, moveUp, moveDown, moveToTop, moveToBottom, insertAbove, showHitRequests, rename, showDetails,
        delete, copyName, copyServer, useInGroup, setGlobalExit, showSourceOnly, copyAddress, updateSubscription, duplicateGroup, overrideGroup,
        setDefaultExit, relatedRule, groupReferences, policyFlow, selectNode, showInNodes,
        newRuleFromRequest, copyRequest, filterHost, filterApplication, showRule, trace, decrypt, addToGuard, copyCurl,
        checkService, stopCheckingService, copyAllowedExits, removeGuard,
        copyValue, copyKey, replay, editRequest, compareBase, compare, requestScript, responseScript, revealApp, disconnect, pauseUpdates, clearRequests, copyDomain, copyAnswers, copyLog, copyExit, showConnections, openGuard, openPolicy, pinApp, hideApp, refreshUsage, editNote, removeAccount, copyRuleSetAddress, updateNow,
        openPanel, userGuide, reportProblem, runScript, checkGuard, events,
        showMainWindow, copyTerminalProxy, inspector,
    ] + Pane.numbered.map(page) + Pane.extensions.map(page) + Pane.advanced.map(page) + RequestsViewKind.allCases.map(panelView) + OutboundMode.allCases.map(mode)
}

// MARK: - What can run now

/// What a command does where it is offered, and whether it can run now. A page, a row or the
/// core makes these; the command's name and shortcut stay in `AppCommand`.
struct CommandAction {
    var enabled = true
    /// A title for this object (“停用这条来自「订阅」的规则”); the command's own otherwise.
    var title: String?
    /// Checked in the main menu (a mode in use, a switch that is on).
    var checked: Bool?
    /// How a destructive command is confirmed; nil for any other. Set, never skipped: every way
    /// in (context menu, main menu, ⌫, inspector button) runs the same confirmed `perform`.
    var confirm: Confirmation? = nil
    var destructive: Bool { confirm != nil }
    /// A submenu's choices (用于策略组 ▸); nil for a plain command. One level only (HIG).
    var choices: [CommandChoice]? = nil
    let perform: @MainActor () -> Void
}

/// How a destructive command asks before it runs.
enum Confirmation {
    /// The system alert: the title states the action and its object (“删除策略组「香港」”), the
    /// message the consequence, the button repeats the verb.
    case alert(Question)
    /// Not asked: the deletion acts at once and the window offers 撤销 (`Core.offerUndo`), which is
    /// its safety. For one item only; a deletion of several, or one without undo, asks.
    case undoable
    /// The command opens its own confirmation sheet (a removal that lists what it reaches).
    case sheet

    struct Question: Equatable {
        let title: String
        let message: String
        let button: String
    }

    /// Asks; runs `perform` only on the destructive button. Replaceable in tests.
    @MainActor static var ask: (Question, @escaping () -> Void) -> Void = { question, perform in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = question.title
        alert.informativeText = question.message
        // The destructive action is never the default (HIG, Alerts): red words and no Return, so a
        // stray Return deletes nothing; 取消 takes Esc. As the default it was drawn solid blue.
        let action = alert.addButton(withTitle: question.button)
        action.hasDestructiveAction = true
        action.keyEquivalent = ""
        alert.addButton(withTitle: L("取消")).keyEquivalent = "\u{1b}"
        if let window = NSApp.keyWindow, window.attachedSheet == nil {
            alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { perform() } }
        } else if alert.runModal() == .alertFirstButtonReturn {
            perform()
        }
    }
}

/// One item of a command's submenu: a title, whether it is the current one, what it does.
struct CommandChoice {
    let title: String
    var checked = false
    let perform: @MainActor () -> Void
}

/// The commands a page, a row or a window offers, keyed by command.
struct CommandSet {
    var actions: [String: CommandAction] = [:]
    subscript(_ command: AppCommand) -> CommandAction? {
        get { actions[command.id] }
        set { actions[command.id] = newValue }
    }
    mutating func set(_ command: AppCommand, enabled: Bool = true, title: String? = nil, checked: Bool? = nil,
                      _ perform: @escaping @MainActor () -> Void) {
        actions[command.id] = CommandAction(enabled: enabled, title: title, checked: checked, perform: perform)
    }
    /// A destructive command (删除, 清除): it runs only once confirmed.
    /// An `.alert` asks here; `.sheet` names a command whose own sheet is the confirmation.
    mutating func set(_ command: AppCommand, enabled: Bool = true, title: String? = nil, confirm: Confirmation,
                      _ perform: @escaping @MainActor () -> Void) {
        let confirmed: @MainActor () -> Void
        switch confirm {
        case .alert(let question): confirmed = { Confirmation.ask(question, perform) }
        case .sheet, .undoable: confirmed = perform
        }
        actions[command.id] = CommandAction(enabled: enabled, title: title, confirm: confirm, perform: confirmed)
    }
    /// A command that opens a submenu of `choices`; it cannot run when there are none.
    mutating func set(_ command: AppCommand, enabled: Bool = true, choices: [CommandChoice]) {
        actions[command.id] = CommandAction(enabled: enabled && !choices.isEmpty, choices: choices, perform: {})
    }
    /// A set of one command, for a menu with a single item.
    static func one(_ command: AppCommand, _ perform: @escaping @MainActor () -> Void) -> CommandSet {
        var set = CommandSet(); set.set(command, perform); return set
    }
    /// `other` wins where both offer a command.
    func merging(_ other: CommandSet?) -> CommandSet {
        guard let other else { return self }
        return CommandSet(actions: actions.merging(other.actions) { _, new in new })
    }
}

/// A context menu's shape: commands in order, separated into groups.
enum CommandEntry {
    case command(AppCommand)
    case separator
}

/// What the key window's page offers the main menu (its selection, its sheets). The main
/// window's page and the panel's view each publish theirs with `.focusedSceneValue`.
struct PageCommandsKey: FocusedValueKey { typealias Value = CommandSet }
/// What the main window offers wherever its page is: going to a page, the command palette.
struct WindowCommandsKey: FocusedValueKey { typealias Value = CommandSet }
/// The request selected in the panel, for the 请求 menu.
struct RequestCommandsKey: FocusedValueKey { typealias Value = RequestMenuContext }
/// The inspector's cURL and replay for the selected request.
struct ExchangeCommandsKey: FocusedValueKey { typealias Value = CommandSet }

extension FocusedValues {
    var pageCommands: CommandSet? {
        get { self[PageCommandsKey.self] }
        set { self[PageCommandsKey.self] = newValue }
    }
    var windowCommands: CommandSet? {
        get { self[WindowCommandsKey.self] }
        set { self[WindowCommandsKey.self] = newValue }
    }
    var exchangeCommands: CommandSet? {
        get { self[ExchangeCommandsKey.self] }
        set { self[ExchangeCommandsKey.self] = newValue }
    }
    var requestCommands: RequestMenuContext? {
        get { self[RequestCommandsKey.self] }
        set { self[RequestCommandsKey.self] = newValue }
    }
}

/// The selected request and what its menu does, published by the panel's request views.
struct RequestMenuContext {
    var entries: [RequestMenuEntry]
    var perform: (RequestIntent) -> Void
    /// The view's own commands: pause, clear, cURL, replay, reveal.
    var commands: CommandSet
}

// MARK: - Rendering

/// A command in the main menu: its shortcut, disabled (not hidden) when it cannot run (HIG).
struct MenuCommandButton: View {
    let command: AppCommand
    let action: CommandAction?
    /// Offered by a window's page (its selection, its sheets): it waits while a sheet is open on
    /// that window, as the page behind a sheet takes no commands (HIG, Sheets).
    let pageScoped: Bool
    /// The command's own, unless the window in front gives the keys another meaning.
    let shortcut: KeyboardShortcut?

    init(_ command: AppCommand, _ action: CommandAction?, pageScoped: Bool = false) {
        self.init(command, action, pageScoped: pageScoped, shortcut: command.shortcut)
    }
    init(_ command: AppCommand, _ action: CommandAction?, pageScoped: Bool = false, shortcut: KeyboardShortcut?) {
        self.command = command; self.action = action; self.pageScoped = pageScoped; self.shortcut = shortcut
    }

    var body: some View {
        let title = L(action?.title ?? command.title)
        Group {
            if let choices = action?.choices {
                Menu(title) { CommandChoices(choices: choices) } // submenu
            } else if let checked = action?.checked {
                Toggle(title, isOn: Binding(get: { checked }, set: { _ in run() }))
            } else {
                Button(title, role: action?.destructive == true ? .destructive : nil) { run() }
            }
        }
        .keyboardShortcut(shortcut)
        .disabled(!(action?.enabled ?? false))
    }

    private func run() {
        // Typing in a field: the key keeps its text meaning there (⌘⌫, ↩).
        if let selector = command.textAction, NSApp.currentEvent?.type == .keyDown,
           let text = NSApp.keyWindow?.firstResponder as? NSTextView, text.isEditable {
            text.doCommand(by: selector)
            return
        }
        if pageScoped, NSApp.keyWindow?.sheetParent != nil || NSApp.keyWindow?.attachedSheet != nil {
            NSSound.beep()
            return
        }
        action?.perform()
    }
}

/// A context menu's commands: what the object offers, those that cannot run now disabled with the
/// reason in their title (“删除策略组（仍被规则使用）”), never left out, so the menu of an object is
/// always the same; no shortcuts, and no separator at either end or
/// twice in a row.
struct ContextCommands: View {
    let entries: [CommandEntry]
    let actions: CommandSet

    init(_ entries: [CommandEntry], _ actions: CommandSet) { self.entries = entries; self.actions = actions }

    var body: some View {
        ForEach(Array(Self.shown(entries, actions).enumerated()), id: \.offset) { _, entry in
            switch entry {
            case .separator: Divider()
            case .command(let command):
                if let action = actions[command] {
                    if let choices = action.choices {
                        Menu(L(action.title ?? command.title)) { CommandChoices(choices: choices) } // submenu
                    } else {
                        Button(L(action.title ?? command.title), role: action.destructive ? .destructive : nil, action: action.perform)
                            .disabled(!action.enabled)
                    }
                }
            }
        }
    }

    /// The entries a context menu shows: the object's commands, separators only between groups.
    static func shown(_ entries: [CommandEntry], _ actions: CommandSet) -> [CommandEntry] {
        var out: [CommandEntry] = []
        for entry in entries {
            switch entry {
            case .command(let command):
                if actions[command] != nil { out.append(entry) }
            case .separator:
                if let last = out.last, case .command = last { out.append(.separator) }
            }
        }
        if let last = out.last, case .separator = last { out.removeLast() }
        return out
    }
}

extension ContextCommands {
    /// The same menu for an AppKit view (a native table's rows).
    @MainActor static func fill(_ menu: NSMenu, _ entries: [CommandEntry], _ actions: CommandSet) {
        for entry in shown(entries, actions) {
            guard case .command(let command) = entry, let action = actions[command] else { menu.addItem(.separator()); continue }
            let title = L(action.title ?? command.title)
            let item: NSMenuItem
            if let choices = action.choices {
                item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let submenu = NSMenu(title: title)
                submenu.autoenablesItems = false
                for choice in choices {
                    let one = ClosureMenuItem(title: choice.title) { if !choice.checked { choice.perform() } }
                    one.state = choice.checked ? .on : .off
                    submenu.addItem(one)
                }
                item.submenu = submenu
            } else {
                item = ClosureMenuItem(title: title) { action.perform() }
            }
            item.isEnabled = action.enabled
            menu.addItem(item)
        }
    }
}

/// A command's submenu: its choices, the current one checked.
struct CommandChoices: View {
    let choices: [CommandChoice]
    var body: some View {
        ForEach(Array(choices.enumerated()), id: \.offset) { _, choice in
            Toggle(isOn: Binding(get: { choice.checked }, set: { _ in if !choice.checked { choice.perform() } })) { Text(verbatim: choice.title) }
        }
    }
}

/// A pull-down menu's commands (a toolbar item's menu, a “…” button): disabled, not hidden,
/// when they cannot run, as in the main menu but without shortcuts.
struct PullDownCommands: View {
    let entries: [CommandEntry]
    let actions: CommandSet
    /// Symbols beside the names, as a toolbar's 添加 menu shows them.
    var icons = false

    init(_ entries: [CommandEntry], _ actions: CommandSet, icons: Bool = false) { self.entries = entries; self.actions = actions; self.icons = icons }

    var body: some View {
        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
            switch entry {
            case .separator: Divider()
            case .command(let command):
                if let action = actions[command] {
                    Button(role: action.destructive ? .destructive : nil, action: action.perform) {
                        if icons { Label(LocalizedStringKey(action.title ?? command.title), systemImage: command.icon) }
                        else { Text(LocalizedStringKey(action.title ?? command.title)) }
                    }
                    .disabled(!action.enabled)
                }
            }
        }
    }
}

/// A command as a toolbar item's or a button's label: its short title and symbol.
struct CommandLabel: View {
    let command: AppCommand
    /// In a pull-down menu the title keeps its “…”, as in the main menu.
    var inMenu = false
    init(_ command: AppCommand, inMenu: Bool = false) { self.command = command; self.inMenu = inMenu }
    var body: some View { Label(LocalizedStringKey(inMenu ? command.title : command.shortTitle), systemImage: command.icon) }
}

extension RowContextMenu.Menu {
    /// The AppKit row menu's commands, by the same rules as `ContextCommands`.
    @MainActor func addCommands(_ entries: [CommandEntry], _ actions: CommandSet) {
        for entry in ContextCommands.shown(entries, actions) {
            switch entry {
            case .separator: addItem(.separator())
            case .command(let command):
                if let action = actions[command] { addAction(action.title ?? command.title, isEnabled: action.enabled, perform: action.perform) }
            }
        }
    }
}

// MARK: - Commands every window offers

/// Asks a page to open one of its sheets, wherever the user is: the main window turns to the
/// page, which takes the request when it appears (`Core.requestedPageAction`).
enum PageAction: Equatable {
    case addRule, testRule, batchEditRules, newGroup, addSubscription, addNode, newChain

    var pane: Pane {
        switch self {
        case .addRule, .testRule, .batchEditRules: .rule
        case .newGroup: .policy
        case .addSubscription, .addNode, .newChain: .nodes
        }
    }
}

extension Core {
    /// Turns the main window to the page of `action` and asks it to open the sheet.
    func requestPageAction(_ action: PageAction) {
        if action.pane == .rule { UserDefaults.standard.set(RulesPage.rules.rawValue, forKey: RulesPage.key) }
        requestedPageAction = action
        if let show = AppWindows.showPane { show(action.pane) } else { requestedPane = action.pane }
    }

    /// Turns the main window to the nodes page with this node (`NodeRecord.id`) selected: the
    /// nodes list, not the subscriptions, whatever it showed last.
    func revealNode(_ id: String) {
        UserDefaults.standard.set(false, forKey: NodesPage.sourcesKey)
        requestedNodeReveal = id
        if let show = AppWindows.showPane { show(.nodes) } else { requestedPane = .nodes }
    }

    /// The commands that act on the whole app, whatever window is in front.
    var globalCommands: CommandSet {
        var set = CommandSet()
        let busy = reloading || restarting || takeoverBusy || updatingSubscriptions
        set.set(.systemProxy, enabled: canRequestTakeover, checked: displayedSystemProxyOn) { [self] in setSystemProxy(!displayedSystemProxyOn) }
        set.set(.enhancedMode, enabled: canRequestTakeover, checked: displayedEnhancedModeOn) { [self] in
            let target = !displayedEnhancedModeOn
            Task { if let error = await setEnhancedMode(target) { fail(L("切换增强模式"), message: error) } }
        }
        for mode in OutboundMode.allCases {
            set.set(.mode(mode), enabled: state == .running && canChangeRouting, checked: self.mode == mode.rawValue) { [self] in setMode(mode.rawValue) }
        }
        set.set(.testLatency, enabled: canTestNodes && !isMeasuringLatency, title: testLatencyTitle()) { [self] in testAll() }
        set.set(.updateSubscriptions, enabled: state == .running && !subscriptions.isEmpty && !busy) { [self] in
            Task { if let error = await updateSubscriptions() { fail(L("更新订阅"), message: error) } }
        }
        set.set(.reload, enabled: state == .running && !reloading) { [self] in reload() }
        set.set(.newProfile, enabled: !busy) { [self] in
            requestedProfileSheet = .create
            if let show = AppWindows.showPane { show(nil) }
        }
        set.set(.restoreBundle, enabled: canChangeProfile) { [self] in
            Task { if let error = await ProfileBundle.restoreInteractively(core: self) { fail(L("从配置包恢复"), message: error) } }
        }
        set.set(.exportBundle) { [self] in
            Task { if let error = await ProfileBundle.exportInteractively(core: self) { fail(L("导出配置包"), message: error) } }
        }
        set.set(.exportDiagnostics, enabled: !DiagnosticsExporter.shared.state.isExporting) { [self] in
            Task { if let error = await exportDiagnostics() { fail(L("导出诊断信息"), message: error) } }
        }
        let editable = canChangeProfile
        for (command, action) in [(AppCommand.addRule, PageAction.addRule), (.batchEditRules, .batchEditRules), (.newGroup, .newGroup),
                                  (.addSubscription, .addSubscription), (.addNode, .addNode), (.newChain, .newChain)] {
            set.set(command, enabled: editable) { [self] in requestPageAction(action) }
        }
        set.set(.testRule) { [self] in requestPageAction(.testRule) }
        set.set(.openPanel) { [self] in showPanel() }
        for view in RequestsViewKind.allCases { set.set(.panelView(view)) { [self] in showPanel(view) } }
        for pane in Pane.numbered + Pane.extensions + Pane.advanced where pane.isAvailable() {
            set.set(.page(pane)) { [self] in
                if let show = AppWindows.showPane { show(pane) } else { requestedPane = pane }
            }
        }
        set.set(.userGuide) { NSWorkspace.shared.open(URL(string: "https://sluice.top/guide.html")!) }
        set.set(.reportProblem) { AppWindows.showSettings?(.diagnostics) }
        set.set(.checkGuard, enabled: state == .running && !guardSettings.entries.isEmpty) { [self] in Task { await checkGuardNow() } }
        set.set(.events) { [self] in
            requestedEvents = true
            if let show = AppWindows.showPane { show(nil) }
        }
        set.set(.find) {
            guard let window = NSApp.keyWindow, !SourceTextView.find(in: window), let field = SearchFieldFinder.first(in: window) else { return }
            window.makeFirstResponder(field)
        }
        return set
    }
}

/// The key window's search field: the page's toolbar search, or a field in the page.
enum SearchFieldFinder {
    @MainActor static func first(in window: NSWindow) -> NSSearchField? {
        func search(_ view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField, !field.isHiddenOrHasHiddenAncestor, field.isEnabled { return field }
            for child in view.subviews { if let found = search(child) { return found } }
            return nil
        }
        // The toolbar lives in the window's frame view, above the content view.
        return (window.contentView?.superview).flatMap(search)
    }
}
