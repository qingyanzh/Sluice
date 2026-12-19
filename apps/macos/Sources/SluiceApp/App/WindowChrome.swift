import AppKit
import SwiftUI

// The windows' top band: the system's toolbar.
//
// 12-18 the band was drawn by the app for a day: the system toolbar had laid the page's items over
// the inspector, and switching pages was slow. Both came from where the inspector was attached
// (inside the detail column), not from the toolbar: with `.inspector` on the split view itself
// the toolbar gets a section of its own over the inspector, its switch alone in it, the window
// keeps its width as it opens and closes, and a page switch took 8–16 ms in a test window (12-18).
// So the band is the system's again, as Apple's guidelines (Toolbars) ask: the sidebar switch at
// its leading edge, the page's title, the page's items at the trailing edge of the page's section.

/// A control in the toolbar: the system draws it; a control that is a bare symbol in a page reads
/// `inBand` to leave its own style off there.
struct BandControls: ViewModifier {
    func body(content: Content) -> some View {
        // A symbol for each item, as Apple's toolbars do; a text button keeps its words.
        // The window's theme buttons (`themeButtons`) stay in the page: the toolbar draws its own.
        content.environment(\.inBand, true).labelStyle(.iconOnly).buttonStyle(.automatic)
    }
}

extension EnvironmentValues {
    /// The control is in the window's toolbar (`BandControls`): the toolbar draws it.
    @Entry var inBand = false
}

/// A symbol-only control: the toolbar's own look in the toolbar, the system's borderless button elsewhere.
struct BandOrBorderless: ViewModifier {
    @Environment(\.inBand) private var inBand
    func body(content: Content) -> some View {
        if inBand { content } else { content.buttonStyle(.borderless) }
    }
}

// MARK: the sidebar switch

/// Whether the window's sidebar shows (the system's switch at the toolbar's leading edge, ⌃⌘S).
@Observable @MainActor final class SidebarState {
    var visibility: NavigationSplitViewVisibility = .all
    /// The window has a sidebar now (the panel always does since 12-18).
    var available = true
    var folded: Bool { visibility == .detailOnly }
    func toggle() { withAnimation(DS.spring) { visibility = folded ? .all : .detailOnly } }
}

extension EnvironmentValues {
    /// The window's sidebar (main window, panel, settings); nil where there is none.
    @Entry var windowSidebar: SidebarState? = nil
}

// MARK: the window's search, at the top of the sidebar

/// The search at the top of the sidebar (user 12-18: “把搜索框移动到任务栏最上面”): it searches the
/// page on screen, which says what it searches; on a page with nothing to search the
/// field gives its place to a button for the command palette (⌘K). One place for the window, so it never
/// moves as pages change.
@Observable @MainActor final class WindowSearch {
    private(set) var owner: String?
    private(set) var prompt = ""
    /// What the field shows: the page's text.
    private(set) var text = ""
    @ObservationIgnored private var binding: Binding<String>?
    /// Bumped to put the keyboard in the field (⌘F).
    var focusRequest = 0
    var searchesPage: Bool { owner != nil }

    func attach(_ owner: String, prompt: String, text: Binding<String>) {
        if self.owner != owner { self.owner = owner }
        if self.prompt != prompt { self.prompt = prompt }
        binding = text
        if self.text != text.wrappedValue { self.text = text.wrappedValue }
    }
    func detach(_ owner: String) {
        guard self.owner == owner else { return }
        self.owner = nil; prompt = ""; binding = nil; text = ""
    }
    /// Typed in the field: to the page.
    func type(_ value: String) {
        if text != value { text = value }
        binding?.wrappedValue = value
    }
    /// Changed by the page itself (a jump that searches for a host).
    func pageChanged(_ owner: String, _ value: String) {
        guard self.owner == owner, text != value else { return }
        text = value
    }
}

extension EnvironmentValues {
    /// The window's search (main window, panel); nil where there is none.
    @Entry var windowSearch: WindowSearch? = nil
}

/// The field at the top of the sidebar: the system's search field.
struct SidebarSearchField: View {
    let search: WindowSearch
    /// Opens the command search: the field's search on a page with nothing of its own to search.
    var openCommands: (() -> Void)?
    /// One field on every page, never another control in its place: the field turned into the
    /// command button and back as pages changed, and the sidebar read as jumping under the click
    /// (user 12-19, after three fixes that kept only the rows in place). A page with nothing to
    /// search lends it to the whole app: a click opens the command palette (⌘K).
    var body: some View {
        // One field object for every page: only its prompt and what a click does change.
        let own = search.searchesPage || openCommands == nil
        SystemSearchField(prompt: own ? (search.searchesPage ? search.prompt : "搜索") : "搜索页面、节点与操作",
                          text: own ? Binding(get: { search.text }, set: { search.type($0) }) : .constant(""),
                          focusRequest: search.focusRequest,
                          onBeginEditing: own ? nil : openCommands)
            .appHelp(own ? "" : L("此页没有可搜索的内容：点按查找页面、策略组、节点和操作  ⌘K"))
            .frame(height: 28)
            .padding(.horizontal, 12).padding(.bottom, 8)
    }
}

/// A page's search, kept by the page and shown in the window's field at the top of the sidebar
/// while the page is on screen. Draws nothing where it is declared (in the page's bar items).
struct PageSearch: View {
    let id: String
    let prompt: String
    let text: Binding<String>
    /// Kept for the call sites; the sidebar's field has one width.
    var full = true
    @Environment(\.windowSearch) private var search
    @Environment(\.pageActive) private var active
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            // A page kept alive appears once and is only hidden and shown after that: the field
            // follows the page on screen, not the last one built.
            .onChange(of: active, initial: true) { _, shown in
                if shown { search?.attach(id, prompt: prompt, text: text) } else { search?.detach(id) }
            }
            .onChange(of: prompt) { if active { search?.attach(id, prompt: prompt, text: text) } }
            .onChange(of: text.wrappedValue) { _, value in search?.pageChanged(id, value) }
            .onDisappear { search?.detach(id) }
            .accessibilityHidden(true)
    }
}

// MARK: the page's items

/// The page's own items in the window's toolbar, at the trailing edge
/// of the page's section. Only the page on screen declares any: pages kept alive behind it add none.
struct PageToolbar<Items: View>: ViewModifier {
    let items: Items
    @Environment(\.pageActive) private var active
    func body(content: Content) -> some View {
        content.toolbar {
            if active {
                // One toolbar item holding the page's controls, not one item each: every item is
                // made anew in AppKit on a page switch (about 18 ms each, measured 12-09), and a
                // release build in the VM still spent ~30% of a 90–300 ms switch on the toolbar
                // (12-19). One item is one capsule, as the system groups related items.
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 0) { items }.modifier(BandControls()).controlGroupStyle(.navigation)
                }
            }
        }
    }
}

extension PageToolbar {
    init(@ViewBuilder items: () -> Items) { self.items = items() }
}

/// One item of a page's toolbar. `gap` puts it in a group of its own (a text item beside symbols).
struct PageItem<Content: View>: View {
    let id: String
    var gap = true
    let content: Content
    init(_ id: String, gap: Bool = true, @ViewBuilder content: () -> Content) { self.id = id; self.gap = gap; self.content = content() }
    var body: some View { content }
}

/// Side-by-side views of one page (最近/活动, 全部/路由/系统/问题, the outbound mode): the
/// system's segmented control by name when there is room, else one menu.
struct PageChoice<Value: Hashable>: View {
    let id: String
    let title: String
    let options: [(value: Value, name: String)]
    let selection: Binding<Value>
    let expanded: Bool
    var help: String = ""
    var symbol = "line.3.horizontal.decrease"
    var enabled = true

    var body: some View {
        if expanded {
            Picker(LocalizedStringKey(title), selection: selection) { choices }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(!enabled)
                .actionHelp(title, detail: help)
        } else {
            Menu {
                Picker(LocalizedStringKey(title), selection: selection) { choices }
                    .pickerStyle(.inline).labelsHidden()
            } label: {
                Label(LocalizedStringKey(title), systemImage: symbol)
            }
            .toolbarMenu(indicator: false)
            .disabled(!enabled)
            .actionHelp(title, detail: help)
        }
    }

    @ViewBuilder private var choices: some View {
        ForEach(options.indices, id: \.self) { index in
            Text(LocalizedStringKey(options[index].name)).tag(options[index].value)
        }
    }
}

/// The inspector's switch: alone in the inspector's section of the toolbar while it is open, the
/// last of the page's items while it is closed.
struct InspectorSwitchButton: View {
    let inspector: WindowInspector
    var body: some View {
        Button { withAnimation(DS.spring) { inspector.toggle() } } label: {
            Label(L(inspector.isPresented ? "隐藏检查器" : "显示检查器"), systemImage: "sidebar.right")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.automatic)
        .actionHelp(inspector.isPresented ? "隐藏检查器" : "显示检查器", detail: inspector.help)
    }
}

/// A page in a window (main window, panel, settings): its title in the toolbar (the page's own,
/// `PaneHeader`, else `title`), the window's items after the page's, the inspector's switch while
/// it is closed, and the window's notices under the toolbar.
struct PageBarHost: ViewModifier {
    /// The window's items after the page's.
    var window: AnyView? = nil
    /// The window's notices under the toolbar (`WindowNotices`).
    var notices: AnyView? = nil
    /// The page's name, where the page declares none of its own (`PaneHeader`).
    var title: String? = nil
    /// The page's search as the last item of its toolbar section: the panel, whose sidebar is the
    /// request views' list and folds on the others. The main window's is at the top of its sidebar.
    var searchInToolbar = false
    @Environment(\.windowInspector) private var inspector
    @Environment(\.windowSearch) private var search
    @Environment(\.pageActive) private var active
    func body(content: Content) -> some View {
        content
            .safeAreaBar(edge: .top, spacing: 0) { notices }
            .modifier(FallbackTitle(title: active ? title : nil))
            .toolbar {
                if active {
                    // The window's own items (the panel, the notices) at the left beside the
                    // title, the page's at the right: before, the window's bell led every page's
                    // row and the order changed from page to page (user 12-19: “工具栏按钮排序设计杂乱”).
                    if let window {
                        ToolbarItemGroup(placement: .navigation) { window.modifier(BandControls()) }
                    }
                    if let inspector, inspector.owner != nil, !inspector.isPresented {
                        ToolbarItem(placement: .primaryAction) { InspectorSwitchButton(inspector: inspector).modifier(BandControls()) }
                    }
                    if searchInToolbar, let search, search.searchesPage {
                        ToolbarItem(placement: .primaryAction) {
                            SystemSearchField(prompt: search.prompt, text: Binding(get: { search.text }, set: { search.type($0) }),
                                              focusRequest: search.focusRequest)
                                .frame(width: DS.toolbarSearchWidth)
                        }
                    }
                }
            }
    }
}

private struct FallbackTitle: ViewModifier {
    let title: String?
    func body(content: Content) -> some View {
        // The title is declared beside the page, never by wrapping it in a branch: a page that went
        // from one branch to the other as it was hidden or shown was torn down and built again, so
        // no page was really kept alive (12-19).
        content.background {
            if let title { Color.clear.navigationTitle(L(title)).accessibilityHidden(true) }
        }
    }
}
