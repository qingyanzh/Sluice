import SwiftUI

// The panel's toolbar is built once, for every view: the views, the notices, the search, and a
// state button, a filter and a menu of more, hidden where the view has no use for them. Each view only says what
// those items do while it shows (`PanelCommands`). Before 12-19 every view declared its own items, and each switch had
// the toolbar take them all down and build the next view's: about half of a 120–370 ms switch
// (a sample of the debug build: NSToolbarView layout, ToolbarBridge, item views re-added to the
// window). User 12-19: “面板应用切换 … 页面存在明显卡顿”.

/// What the panel's fixed toolbar items do for the view on screen.
@Observable @MainActor final class PanelCommands {
    /// The state button: pause the list, follow the log.
    struct Toggle {
        var title: String
        var symbol: String
        var on: Bool
        var help: String
        var run: () -> Void
    }
    /// One choice of what the list shows.
    struct Filter {
        var options: [(id: String, title: String)]
        var selected: String
        var help: String
        var choose: (String) -> Void
        /// The symbol filled while the list is narrowed.
        var narrowed: Bool { selected != options.first?.id }
    }
    /// A command of the more menu.
    struct Entry: Identifiable {
        var id: String { title }
        var title: String
        var symbol: String
        var enabled = true
        var destructive = false
        /// A checked item (a view option such as wrapping lines).
        var checked: Bool? = nil
        var dividerBefore = false
        var run: () -> Void
    }

    private(set) var owner: String?
    private(set) var toggle: Toggle?
    private(set) var filter: Filter?
    private(set) var more: [Entry] = []
    /// What the items show, compared before setting: closures change on every render of the view,
    /// so they are taken anew only with a change people can see.
    @ObservationIgnored private var signature: AnyHashable?

    func set(_ owner: String, signature: AnyHashable, toggle: Toggle?, filter: Filter?, more: [Entry]) {
        guard self.owner != owner || self.signature != signature else { return }
        self.owner = owner; self.signature = signature
        self.toggle = toggle; self.filter = filter; self.more = more
    }
    func clear(_ owner: String) {
        guard self.owner == owner else { return }
        self.owner = nil; signature = nil; toggle = nil; filter = nil; more = []
    }
}

extension EnvironmentValues {
    @Entry var panelCommands: PanelCommands? = nil
}

extension View {
    /// The view's part of the panel's toolbar while it shows; `signature` holds whatever the items
    /// show (states, choices, which commands are enabled).
    func panelCommands(_ owner: RequestsViewKind, signature: AnyHashable,
                       toggle: PanelCommands.Toggle? = nil, filter: PanelCommands.Filter? = nil,
                       more: [PanelCommands.Entry] = []) -> some View {
        modifier(PanelCommandsAttach(owner: "panel.\(owner.rawValue)", signature: signature, toggle: toggle, filter: filter, more: more))
    }
}

private struct PanelCommandsAttach: ViewModifier {
    let owner: String
    let signature: AnyHashable
    let toggle: PanelCommands.Toggle?
    let filter: PanelCommands.Filter?
    let more: [PanelCommands.Entry]
    @Environment(\.panelCommands) private var commands
    @Environment(\.pageActive) private var active
    func body(content: Content) -> some View {
        content
            .onChange(of: Key(active: active, signature: signature), initial: true) { _, key in
                if key.active { commands?.set(owner, signature: key.signature, toggle: toggle, filter: filter, more: more) }
                else { commands?.clear(owner) }
            }
    }
    private struct Key: Equatable { let active: Bool; let signature: AnyHashable }
}

/// The panel's items, after the views' segments: the state button, the filter and the more menu,
/// each its own toolbar item that is hidden, not removed, on a view with no use for it (user
/// 12-19: a disabled pause and filter on the traffic, clients and DNS views were controls for
/// nothing). Taking them out of the toolbar and putting them back on each switch more than doubled
/// the main thread's time per switch (debug build, `WindowTourTests.testPanelSwitchTimes`: a
/// median 420 ms against 188 ms with fixed items); hiding keeps the toolbar's items the same.
struct PanelToolbarItems: ToolbarContent {
    let commands: PanelCommands
    let search: WindowSearch
    var body: some ToolbarContent {
        ToolbarItem(id: "panel.toggle", placement: .primaryAction) {
            PanelToggleButton(commands: commands).modifier(BandControls())
        }
        .hidden(commands.toggle == nil)
        ToolbarItem(id: "panel.filter", placement: .primaryAction) {
            PanelFilterMenu(commands: commands).modifier(BandControls())
        }
        .hidden(commands.filter == nil)
        ToolbarItem(id: "panel.more", placement: .primaryAction) {
            PanelMoreMenu(commands: commands).modifier(BandControls())
        }
        .hidden(commands.more.isEmpty)
        ToolbarItem(id: "panel.search", placement: .primaryAction) {
            SystemSearchField(prompt: search.searchesPage ? search.prompt : "搜索",
                              text: Binding(get: { search.text }, set: { search.type($0) }),
                              focusRequest: search.focusRequest)
                .frame(width: DS.toolbarSearchWidth)
                .disabled(!search.searchesPage)
                .modifier(BandControls())
        }
    }
}

private struct PanelToggleButton: View {
    let commands: PanelCommands
    var body: some View {
        let toggle = commands.toggle
        Button { toggle?.run() } label: {
            Label(L(toggle?.title ?? "暂停更新"), systemImage: toggle?.symbol ?? "pause")
        }
        .foregroundStyle(toggle?.on == true ? AnyShapeStyle(AccentRole.on.color) : AnyShapeStyle(.primary))
        .help(L(toggle?.help ?? ""))
    }
}

private struct PanelFilterMenu: View {
    let commands: PanelCommands
    var body: some View {
        let filter = commands.filter
        Menu {
            if let filter {
                Picker(L("筛选"), selection: Binding(get: { filter.selected }, set: { filter.choose($0) })) {
                    ForEach(filter.options, id: \.id) { option in Text(L(option.title)).tag(option.id) }
                }
                .pickerStyle(.inline).labelsHidden()
            }
        } label: {
            Label(L("筛选"), systemImage: filter?.narrowed == true ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
        .toolbarMenu(indicator: false)
        .help(L(filter?.help ?? ""))
    }
}

private struct PanelMoreMenu: View {
    let commands: PanelCommands
    var body: some View {
        Menu {
            ForEach(commands.more) { entry in
                if entry.dividerBefore { Divider() }
                if let checked = entry.checked {
                    SwiftUI.Toggle(L(entry.title), systemImage: entry.symbol, isOn: Binding(get: { checked }, set: { _ in entry.run() }))
                        .disabled(!entry.enabled)
                } else {
                    Button(role: entry.destructive ? .destructive : nil, action: entry.run) {
                        Label(L(entry.title), systemImage: entry.symbol)
                    }
                    .disabled(!entry.enabled)
                }
            }
        } label: { Label(L("更多"), systemImage: "ellipsis") }
        .toolbarMenu(indicator: false)
    }
}
