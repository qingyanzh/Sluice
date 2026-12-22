import SwiftUI

// The panel's toolbar: the views, the notices and the search for every view, then each view's own
// items (a state button, a filter, a menu of more, as it has them). Each view only says what those
// items do while it shows (`PanelCommands`), and the toolbar shows that view's items. A switch
// once cost a toolbar rebuild of 120–370 ms; most of it was every kept view recomputed along with
// it (`PanelKeptHost`), not the items, which now cost a few milliseconds.

/// What the panel's toolbar items do for the view on screen, and which it has.
@Observable @MainActor final class PanelCommands {
    /// The state button: pause the list, follow the log.
    struct Toggle {
        var title: String
        var symbol: String
        var on: Bool
        var help: String
        var run: () -> Void
    }
    /// What the list shows: one choice of each group, all of them together.
    struct Filter {
        struct Group {
            var title: String
            /// The first is no narrowing.
            var options: [(id: String, title: String)]
            var selected: String
            var choose: (String) -> Void
        }
        var groups: [Group]
        var help: String
        var clear: () -> Void
        /// The symbol filled while the list is narrowed.
        var narrowed: Bool { groups.contains { $0.selected != $0.options.first?.id } }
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

/// The panel's items, after the views' segments: each view has its own (Photos changes its
/// toolbar with the section shown): the 最近 and 活动 views pause, filter and more, the log follows
/// and has more, the DNS view has more, the traffic and clients views none. Each item is named by
/// what it is (pause, follow, filter, more), so a button two views share stays where it is and a
/// switch adds or takes away only the others: named by view, 最近 → 活动 rebuilt three identical
/// buttons (91 → 157 ms to first frame). The search field stays.
struct PanelToolbarItems: ToolbarContent {
    let commands: PanelCommands
    let search: WindowSearch
    var body: some ToolbarContent {
        if let toggle = commands.toggle {
            ToolbarItem(id: "panel.toggle.\(toggle.title)", placement: .primaryAction) {
                PanelToggleButton(commands: commands).modifier(BandControls())
            }
        }
        if commands.filter != nil {
            ToolbarItem(id: "panel.filter", placement: .primaryAction) {
                PanelFilterMenu(commands: commands).modifier(BandControls())
            }
        }
        if !commands.more.isEmpty {
            ToolbarItem(id: "panel.more", placement: .primaryAction) {
                PanelMoreMenu(commands: commands).modifier(BandControls())
            }
        }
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
                ForEach(Array(filter.groups.enumerated()), id: \.offset) { _, group in
                    let picker = Picker(L(group.title), selection: Binding(get: { group.selected }, set: { group.choose($0) })) {
                        ForEach(group.options, id: \.id) { option in Text(L(option.title)).tag(option.id) }
                    }
                    // Alone it is the menu; beside others each is a submenu that shows its choice.
                    if filter.groups.count == 1 { picker.pickerStyle(.inline).labelsHidden() } else { picker.pickerStyle(.menu) }
                }
                if filter.groups.count > 1 {
                    Divider()
                    Button(L("清除筛选")) { filter.clear() }.disabled(!filter.narrowed)
                }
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
