import SwiftUI

/// The main menu: the one complete list of commands. Menus run from the
/// most general to the most specific: 代理 (the whole running state), 规则与策略 (this profile's
/// objects), 请求 (one piece of traffic). A command that cannot run now is disabled, not hidden.
struct MainMenuCommands: Commands {
    var core: Core

    var body: some Commands {
        // Two groups: the Xcode 26 SDK's CommandsBuilder takes at most ten children.
        Group {
            SidebarCommands()
            ToolbarCommands()
            CommandGroup(after: .appInfo) { CheckForUpdatesButton() }
            CommandGroup(replacing: .appSettings) { SettingsWindowButton() }
            CommandGroup(replacing: .newItem) { FileMenuItems(core: core) }
            CommandGroup(before: .textEditing) { MenuItems(core: core, commands: [.find]) }
            CommandGroup(after: .sidebar) { ViewMenuItems(core: core) }
        }
        CommandMenu("代理") { ProxyMenuItems(core: core) }
        CommandMenu("规则与策略") { MenuItems(core: core, commands: Self.rulesAndPolicies) }
        CommandMenu("请求") { RequestMenuBarItems() }
        CommandGroup(after: .windowArrangement) {
            MenuItems(core: core, commands: [nil, .openPanel, .events])
        }
        CommandGroup(replacing: .help) { MenuItems(core: core, commands: [.userGuide, nil, .reportProblem]) }
    }

    /// 规则与策略's commands, kept out of `body` so the builder above stays short to type-check.
    private static var rulesAndPolicies: [AppCommand?] {
        [.addRule, .testRule, .batchEditRules, nil, .newGroup, nil, .addSubscription, .addNode, .newChain, nil,
         .edit, .showDetails, .rename, .toggleEnabled, .moveUp, .moveDown, nil, .useInGroup, .setGlobalExit, .showInNodes, nil,
         .selectNode, .duplicateGroup, .overrideGroup, .setDefaultExit, .relatedRule, .groupReferences, nil, .showHitRequests]
    }
}

/// Main-menu items for a list of commands (nil is a separator): the key window's page offers
/// what it can do with its selection; the rest act on the whole app.
struct MenuItems: View {
    var core: Core
    let commands: [AppCommand?]
    @FocusedValue(\.pageCommands) private var page
    @FocusedValue(\.windowCommands) private var window

    var body: some View {
        let actions = core.globalCommands.merging(window).merging(page)
        ForEach(Array(commands.enumerated()), id: \.offset) { _, command in
            if let command {
                MenuCommandButton(command, actions[command], pageScoped: page?[command] != nil || window?[command] != nil)
            } else { Divider() }
        }
    }
}

/// 文件: 新建 follows the page (规则 adds a rule, 策略 a group, 节点 a node).
private struct FileMenuItems: View {
    var core: Core
    @FocusedValue(\.pageCommands) private var page
    @FocusedValue(\.windowCommands) private var window

    var body: some View {
        let actions = core.globalCommands.merging(window).merging(page)
        MenuCommandButton(.newItem, actions[.newItem], pageScoped: true)
        MenuItems(core: core, commands: [.newProfile, nil, .restoreBundle, .exportBundle, nil, .exportDiagnostics])
    }
}

/// 显示: the system's sidebar, toolbar and inspector items come first; then the pages, the
/// panel's views and the command palette.
private struct ViewMenuItems: View {
    var core: Core
    @FocusedValue(\.pageCommands) private var page
    @FocusedValue(\.windowCommands) private var window

    var body: some View {
        let actions = core.globalCommands.merging(window).merging(page)
        // The panel offers its own views as window commands: the numbers are theirs while it is in front.
        let panelInFront = window?[.panelView(.recent)] != nil
        Divider()
        ForEach(Pane.numbered) { pane in
            MenuCommandButton(.page(pane), actions[.page(pane)], pageScoped: window != nil, shortcut: panelInFront ? nil : AppCommand.page(pane).shortcut)
        }
        // The extensions turned on, without numbers (they come and go with their switches).
        ForEach(Pane.extensions.filter { $0.isAvailable() }) { pane in MenuCommandButton(.page(pane), actions[.page(pane)], pageScoped: window != nil) }
        Menu("高级") { // submenu
            ForEach(Pane.advanced) { pane in MenuCommandButton(.page(pane), actions[.page(pane)], pageScoped: window != nil) }
        }
        Menu("面板") { // submenu
            ForEach(RequestsViewKind.allCases, id: \.self) { view in
                MenuCommandButton(.panelView(view), actions[.panelView(view)], shortcut: panelInFront ? AppCommand.panelShortcut(view) : nil)
            }
        }
        Divider()
        MenuCommandButton(.inspector, actions[.inspector], pageScoped: true)
        MenuCommandButton(.commandPalette, actions[.commandPalette], pageScoped: true)
        Divider()
    }
}

/// 代理: the running state, the same as the menu bar item's switches.
private struct ProxyMenuItems: View {
    var core: Core

    var body: some View {
        let actions = core.globalCommands
        MenuCommandButton(.systemProxy, actions[.systemProxy])
        MenuCommandButton(.enhancedMode, actions[.enhancedMode])
        Divider()
        Section("出站模式") {
            ForEach(OutboundMode.allCases) { mode in MenuCommandButton(.mode(mode), actions[.mode(mode)]) }
        }
        Divider()
        let active = core.activeProfileName
        let busy = core.reloading || core.restarting || core.takeoverBusy || core.switchingProfile != nil
        MenuBarSubmenu(title: AppCommand.switchProfile.title, enabled: !core.profileNames.isEmpty) {
            ForEach(core.profileNames, id: \.self) { name in
                Toggle(isOn: Binding(get: { name == active }, set: { on in
                    guard on, name != active else { return }
                    Task {
                        do { try await core.switchProfile(to: name) } catch { core.fail(L("切换配置"), error) }
                    }
                })) { Text(verbatim: name) }
                .disabled(busy)
            }
        }
        Divider()
        MenuCommandButton(.testLatency, actions[.testLatency])
        MenuCommandButton(.updateSubscriptions, actions[.updateSubscriptions])
        MenuCommandButton(.reload, actions[.reload])
        Divider()
        let scripts = core.scriptStatus.filter(\.canRun)
        let canRun = core.state == .running && core.scriptingEnabled && !core.reloading
        MenuBarSubmenu(title: AppCommand.runScript.title, enabled: !scripts.isEmpty && canRun) {
            ForEach(scripts, id: \.name) { script in
                Button(script.name) { Task { if let error = await core.runScript(script.name) { core.fail(L("运行脚本"), message: error) } } }
            }
        }
        MenuCommandButton(.checkGuard, actions[.checkGuard])
    }
}

/// 请求: the request selected in the panel, the same entries as its row's menu; disabled
/// while none is selected or the panel is not the key window.
private struct RequestMenuBarItems: View {
    @FocusedValue(\.requestCommands) private var context
    @FocusedValue(\.exchangeCommands) private var exchange

    var body: some View {
        let entries = context?.entries ?? []
        let perform = context?.perform ?? { _ in }
        let commands = (context?.commands ?? CommandSet()).merging(exchange)
        submenu(.newRuleFromRequest, entries, perform)
        action(.trace, entries, perform)
        Divider()
        submenu(.copyRequest, entries, perform)
        action(.filterHost, entries, perform)
        action(.filterApplication, entries, perform)
        action(.showRule, entries, perform)
        MenuCommandButton(.copyCurl, commands[.copyCurl])
        MenuCommandButton(.replay, commands[.replay])
        MenuCommandButton(.editRequest, commands[.editRequest])
        MenuCommandButton(.compareBase, commands[.compareBase])
        MenuCommandButton(.compare, commands[.compare])
        MenuCommandButton(.mapLocal, commands[.mapLocal])
        MenuCommandButton(.mapRemote, commands[.mapRemote])
        MenuCommandButton(.requestScript, commands[.requestScript])
        MenuCommandButton(.responseScript, commands[.responseScript])
        Divider()
        action(.decrypt, entries, perform)
        submenu(.addToGuard, entries, perform)
        action(.revealApp, entries, perform)
        Divider()
        action(.disconnect, entries, perform)
        Divider()
        MenuCommandButton(.pauseUpdates, commands[.pauseUpdates])
        MenuCommandButton(.clearRequests, commands[.clearRequests])
    }

    /// The row menu's action for `command`, run with the menu's shortcut rules.
    private func action(_ command: AppCommand, _ entries: [RequestMenuEntry], _ perform: @escaping (RequestIntent) -> Void) -> some View {
        let found = RequestMenu.action(command, in: entries)
        return MenuCommandButton(command, found.map { found in CommandAction(enabled: found.enabled) { perform(found.intent) } })
    }

    @ViewBuilder private func submenu(_ command: AppCommand, _ entries: [RequestMenuEntry], _ perform: @escaping (RequestIntent) -> Void) -> some View {
        let children = RequestMenu.submenu(command, in: entries) ?? []
        MenuBarSubmenu(title: command.title, enabled: !children.isEmpty) { RequestMenuItems(entries: children, perform: perform) }
    }
}

/// A submenu of the main menu. SwiftUI draws a `Menu` there as enabled even when disabled, so
/// one that cannot open now is its title, disabled (HIG: disabled, not hidden).
struct MenuBarSubmenu<Content: View>: View {
    let title: String
    let enabled: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        if enabled { Menu(L(title), content: content) } // submenu
        else { Button(L(title)) {}.disabled(true) }
    }
}
