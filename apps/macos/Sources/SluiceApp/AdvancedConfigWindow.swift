import SwiftUI

/// 高级配置: what a profile sets up once and then rarely touches (rule sets, modules, scripts,
/// rewriting and decryption, DNS, the proxy service), in a window of its own so the main sidebar
/// keeps only the places people go every day. Built like the main window (the same split view,
/// sidebar rows, page titles and backdrop), so the two read as one app.
struct AdvancedConfigWindow: View {
    static let paneKey = "advanced.pane"
    @Environment(Core.self) var core
    @AppStorage(AdvancedConfigWindow.paneKey) private var stored = Pane.ruleSets.rawValue
    @State private var hovered: Pane?
    @State private var pageWidth: CGFloat = .infinity
    /// The toolbar shows names under the icons (the user's right-click choice).
    @State private var toolbarShowsText = false
    @Namespace private var ns

    private var pane: Pane { Pane(rawValue: stored).flatMap { Pane.advanced.contains($0) ? $0 : nil } ?? .ruleSets }

    var body: some View {
        NavigationSplitView {
            List {
                ForEach(Pane.advanced) { item in
                    row(item)
                        .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 0)
            .scrollContentBackground(.hidden)
            .padding(.top, 4)
            .background(DS.sidebarWash.ignoresSafeArea())
            .navigationSplitViewColumnWidth(min: DS.sidebarMinWidth, ideal: DS.sidebarWidth, max: DS.sidebarWidth + 40)
        } detail: {
            page(pane)
                .id(pane)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .modifier(PaneAppear())
                .background(Backdrop().ignoresSafeArea())
                .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { pageWidth = $0 }
                .environment(\.pageWidth, pageWidth)
                .environment(\.toolbarShowsText, toolbarShowsText)
                .background(ToolbarShowsTextReader(showsText: $toolbarShowsText))
                // Deletions here (hosts, DNS rules, rewrites) offer the same undo as the main window.
                .overlay { UndoToast() }
        }
        .sharpScrollEdges()
        .hidingSystemToolbarTitle()
        .background(WindowGlass(vivid: false))
        .frame(minWidth: 900, minHeight: 600)
    }

    @ViewBuilder private func page(_ pane: Pane) -> some View {
        switch pane {
        case .ruleSets: RuleSetsView()
        case .modules: ModulesView()
        case .scripts: ScriptsView()
        case .rewrite: RewriteView()
        case .dns: DNSView()
        default: ProxyServicePage()
        }
    }

    /// The main window's sidebar row.
    private func row(_ item: Pane) -> some View {
        let on = item == pane
        return Button { withAnimation(DS.spring) { stored = item.rawValue } } label: {
            HStack(spacing: 12) {
                SidebarGlyph(pane: item, on: on)
                Text(item.title).font(on ? DS.navigationSelected : DS.navigation).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(DS.ink)
            .padding(.leading, 12).padding(.trailing, 8).frame(height: 30)
            .background {
                if on { SidebarSelection().matchedGeometryEffect(id: "selection", in: ns) }
                else if hovered == item {
                    Color.clear.rowHighlight(selected: false, hovering: true, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hovered = inside ? item : (hovered == item ? nil : hovered) } }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
