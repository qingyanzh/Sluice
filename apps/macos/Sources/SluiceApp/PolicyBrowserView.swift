import SwiftUI

private struct OutboundPathFlowLayout: Layout {
    var spacing: CGFloat = 8
    private let maximumItemWidth: CGFloat = 300

    private func measurements(_ subviews: Subviews, width: CGFloat) -> (sizes: [CGSize], positions: [CGPoint], height: CGFloat) {
        var sizes: [CGSize] = []
        var positions: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let itemWidth = min(max(1, width), maximumItemWidth, ideal.width)
            let size = subview.sizeThatFits(ProposedViewSize(width: itemWidth, height: nil))
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            positions.append(CGPoint(x: x, y: y))
            sizes.append(size)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (sizes, positions, y + rowHeight)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = max(1, proposal.width ?? subviews.reduce(0) { $0 + $1.sizeThatFits(.unspecified).width + spacing })
        return CGSize(width: width, height: measurements(subviews, width: width).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = measurements(subviews, width: max(1, bounds.width))
        for (index, subview) in subviews.enumerated() {
            subview.place(at: CGPoint(x: bounds.minX + layout.positions[index].x, y: bounds.minY + layout.positions[index].y),
                          anchor: .topLeading,
                          proposal: ProposedViewSize(width: layout.sizes[index].width, height: layout.sizes[index].height))
        }
    }
}

private struct GlobalOutboundRowLayout: Layout {
    var spacing: CGFloat = 16

    private func layout(width: CGFloat, subviews: Subviews) -> (pickerWidth: CGFloat, pathWidth: CGFloat, pickerHeight: CGFloat, pathHeight: CGFloat, stacked: Bool) {
        let stacked = width < 680
        let pickerWidth = min(490, stacked ? width : max(260, width * 0.38))
        let pathWidth = stacked ? width : max(1, width - pickerWidth - spacing)
        let pickerHeight = subviews[0].sizeThatFits(ProposedViewSize(width: pickerWidth, height: nil)).height
        let pathHeight = subviews[1].sizeThatFits(ProposedViewSize(width: pathWidth, height: nil)).height
        return (pickerWidth, pathWidth, pickerHeight, pathHeight, stacked)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 800
        let values = layout(width: width, subviews: subviews)
        let height = values.stacked ? values.pickerHeight + spacing + values.pathHeight : max(values.pickerHeight, values.pathHeight)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let values = layout(width: bounds.width, subviews: subviews)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: values.pickerWidth, height: values.pickerHeight))
        let pathY = bounds.minY + (values.stacked ? values.pickerHeight + spacing : 0)
        let pathX = bounds.minX + (values.stacked ? 0 : values.pickerWidth + spacing)
        subviews[1].place(at: CGPoint(x: pathX, y: pathY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: values.pathWidth, height: values.pathHeight))
    }
}

private struct PolicyEditRequest: Identifiable {
    let id = UUID()
    let path: String
    let text: String
    let group: StructuredConfig.Group
    let originalName: String?
    let knownGroups: [PolicyGroup]
}

private struct PolicyReferenceRequest: Identifiable {
    let id = UUID()
    let name: String
    let organization: PolicyOrganization
    var linkRule = false
    let path: String
    let text: String
}

private struct GlobalOutboundPicker: View {
    let route: GlobalRoute
    let enabled: Bool
    let select: (String) -> Void
    @State private var presented = false
    @State private var filter = ""

    private var options: [String] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return route.options.filter { query.isEmpty || MenuPolicyPresentation.optionLabel($0).localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        HStack(spacing: 12) {
            Text("全局出口").font(DS.body).foregroundStyle(DS.ink2)
            Button { filter = ""; presented = true } label: {
                HStack(spacing: 12) {
                    Text(MenuPolicyPresentation.optionLabel(route.selected))
                        .font(DS.bodyStrong).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.up.chevron.down").font(DS.footnote).foregroundStyle(DS.ink3)
                }
                .padding(.horizontal, 12).frame(height: 32)
                .frame(maxWidth: .infinity, alignment: .leading)
                .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.stroke))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).frame(maxWidth: 420)
            .appHelp(MenuPolicyPresentation.optionLabel(route.selected))
            .accessibilityLabel("全局出口")
            .disabled(!enabled)
            Spacer(minLength: 0)
        }
        // Host the popover outside its trigger button so its controls do not
        // inherit the button's transient disabled state while presenting.
        .solidPopover(isPresented: $presented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.up.right.circle").font(DS.heading).foregroundStyle(DS.accent)
                    Text("全局出口").font(DS.heading).foregroundStyle(DS.ink)
                    Spacer()
                    Text("\(options.count)").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .quietPanel(in: Capsule())
                }
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(DS.ink3)
                    TextField("搜索节点或策略组", text: $filter).textFieldStyle(.plain)
                    if !filter.isEmpty {
                        Button { filter = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(DS.ink3) }
                            .buttonStyle(InlineIconStyle()).actionHelp("清除搜索", detail: "清空搜索内容，显示全部结果")
                    }
                }
                .font(DS.body).padding(.horizontal, 12).frame(height: 32)
                .quietPanel(in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
                Divider().overlay(DS.hairline)
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(options, id: \.self) { name in
                            GlobalOutboundOption(name: name, selected: name == route.selected) {
                                select(name); presented = false
                            }
                        }
                        if options.isEmpty { Text("没有匹配的节点").font(DS.body).foregroundStyle(DS.ink3).padding() }
                    }
                }.scrollBarRoom()
            }.padding(16).frame(width: 420, height: 380).background(DS.surface)
                .disabled(!enabled)
                .presentationBackground(DS.surface)
        }
    }
}

private struct GlobalOutboundOption: View {
    let name: String
    let selected: Bool
    let select: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: 12) {
                Image(systemName: name == "DIRECT" ? "arrow.up.right" : "globe.asia.australia")
                    .font(DS.iconGlyph).foregroundStyle(selected ? DS.accent : DS.iconRest)
                    .frame(width: 24, height: 28)
                Text(MenuPolicyPresentation.optionLabel(name)).font(selected ? DS.bodyStrong : DS.body)
                    .foregroundStyle(DS.ink).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Image(systemName: "checkmark.circle.fill").font(DS.body).foregroundStyle(DS.accent)
                    .opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .rowHighlight(selected: selected, hovering: hovering, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .appHelp(MenuPolicyPresentation.optionLabel(name))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

struct PolicyView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(Core.self) var core
    @ObservedObject var draft: ConfigDraft
    @State private var filter = ""
    @Environment(\.openWindow) private var openWindow
    @State private var text = ""
    @State private var document = StructuredConfig("")
    @State private var showUnused = false
    @State private var editing: PolicyEditRequest?
    @State private var reference: PolicyReferenceRequest?
    /// Groups opened in the list (their members shown).
    @State private var expandedGroups: Set<String> = []

    private var organization: PolicyOrganization {
        PolicyOrganization(document: document, groups: core.policyGroups)
    }
    private var activeName: String { core.activeProfileName ?? URL(fileURLWithPath: core.configPath).deletingPathExtension().lastPathComponent }

    var body: some View {
        let organization = organization
        let groups = visibleGroups()
        let used = groups.filter { organization.usage(of: $0.group) != "未引用" }
        let unused = groups.filter { organization.usage(of: $0.group) == "未引用" }
        ScrollView {
            VStack(alignment: .leading, spacing: DS.gap) {
                executionCard(organization)
                if let error = core.catalogError { ErrorText(raw: error).alertCard(tone: DS.fail) }
                if core.loadingCatalog && core.strategyGroups.isEmpty {
                    LoadingCards(label: "正在读取策略组…").transition(.opacity)
                } else if groups.isEmpty {
                    EmptyState(icon: "square.stack", title: filter.isEmpty ? "暂无策略组" : "没有匹配的策略组",
                               detail: filter.isEmpty ? "新建策略组，从任意订阅挑选节点" : "清除搜索后查看全部策略组",
                               action: filter.isEmpty ? ("新建策略组", { edit(nil) }) : ("清除搜索", { filter = "" }))
                        .padding(.vertical, 32)
                } else {
                    groupList(used, organization: organization)
                    if !unused.isEmpty {
                        Button { withAnimation(DS.spring) { showUnused.toggle() } } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "chevron.right").rotationEffect(.degrees(showUnused || !filter.isEmpty ? 90 : 0))
                                Text("未被规则引用的组").font(DS.bodyStrong)
                                Text("\(unused.count)").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3)
                                Spacer()
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(DS.ink2).padding(.top, 4)
                        if showUnused || !filter.isEmpty {
                            groupList(unused, organization: organization).transition(.opacity)
                        }
                    }
                }
                // An explanation does not stay on the page (docs/design-system.md 9.2).
                if !finderStyle {
                    PageFootnote(text: "规则把流量交给策略组，策略组决定使用哪个节点，未命中规则的流量使用默认出口", action: ("查看规则", { core.requestedPane = .rule }))
                }
            }
            // The groups fade in where the placeholder cards were.
            .animation(DS.highlight, value: core.strategyGroups.isEmpty)
            .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
        }
        .paneHeader {
            if #available(macOS 26.1, *) {
                // The title alone; the outbound mode and the actions are the window's toolbar
                // items, as Finder's (docs/design-system.md 9.3).
                PaneHeader(title: "策略", inToolbar: true) {} trailing: {}
                    .modifier(PageToolbar(items: toolbarItems))
            } else {
            PaneHeader(title: "策略", subtitle: "\(activeName) · \(core.strategyGroups.count) 个策略组") {
                SearchField(prompt: "搜索节点或策略组", text: $filter, width: 240)
            } trailing: {
                Button { openWindow(id: "policy-flow") } label: { Label("引用关系", systemImage: "point.3.connected.trianglepath.dotted") }
                    .glassButton().adaptiveAction("引用关系", help: "规则、策略组和节点之间的引用关系")
                TestAllLatencyButton(help: "测试当前配置的所有策略组")
                Button { edit(nil) } label: { CommandLabel(.newGroup) }
                    .glassButton(prominent: true).adaptiveAction(AppCommand.newGroup.shortTitle, help: "创建策略组并选择节点与出站方式").disabled(!core.canChangeProfile)
            }
            }
        }
        .onPageVisibility { if $0 { refreshText() } }
        // 文件 → 新建 and 规则与策略 → 新建策略组 (design-system.md 3.4).
        .focusedSceneValue(\.pageCommands, pageCommands)
        .onChange(of: core.requestedPageAction, initial: true) { _, action in
            guard action == .newGroup else { return }
            core.requestedPageAction = nil
            edit(nil)
        }
        .onChange(of: core.requestedGroupEdit, initial: true) { _, name in
            guard let name else { return }
            core.requestedGroupEdit = nil
            editGroup(named: name)
        }
        .task(id: "\(core.configPath)|\(core.state == .running)") {
            refreshText()
            if core.state != .running { await core.loadNodeCatalog() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshText() }
        .onChange(of: core.reloading) { _, busy in if !busy { refreshText() } }
        .sheet(item: $editing, onDismiss: refreshText) { request in
            PolicyGroupSaveSheet(request: request)
        }
        .sheet(item: $reference, onDismiss: refreshText) { request in
            PolicyReferencesSheet(request: request)
        }
    }

    private func visibleGroups() -> [PolicyGroup] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return core.strategyGroups.filter { group in
            query.isEmpty || subscriptionNodeLabel(group.group).localizedCaseInsensitiveContains(query)
                || group.options.contains { subscriptionNodeLabel($0.name).localizedCaseInsensitiveContains(query) }
        }
    }

    /// Every group as a card of one size, in config order, as many to a row as fit; a double
    /// click opens its members.
    private func groupList(_ groups: [PolicyGroup], organization: PolicyOrganization) -> some View {
        let inUse = PolicyChanges.namesInUse(in: text)
        // Read once from the config this page already holds, not from disk for every card.
        let followed = ProfileKind.of(text).followed
        if finderStyle {
            return AnyView(VStack(spacing: 0) {
                ForEach(groups) { group in
                    let owned = organization.source(of: group.group) == nil
                    PolicyGroupRow(group: group, usage: organization.usage(of: group.group),
                                   expanded: Binding(get: { expandedGroups.contains(group.group) || !filter.isEmpty },
                                                     set: { if $0 { expandedGroups.insert(group.group) } else { expandedGroups.remove(group.group) } }),
                                   onEdit: owned ? { edit(group) } : nil,
                                   onCopy: owned ? nil : { copy(group) },
                                   onOverride: owned || PolicyOrganization.importedSource(of: group.group).map { !followed.contains($0) } ?? true ? nil : { override(group) },
                                   onDefault: organization.defaultPolicy != group.group ? { makeDefault(group) } : nil,
                                   onRule: { references(group, link: true) }, onReferences: { references(group, link: false) },
                                   onDelete: owned ? { delete(group) } : nil,
                                   deleteBlocked: inUse.contains(group.group))
                    if group.id != groups.last?.id { Divider().padding(.leading, 32) }
                }
            })
        }
        return AnyView(EqualRowGrid(minimum: 260, spacing: DS.gap) {
            ForEach(groups) { group in
                let owned = organization.source(of: group.group) == nil
                PolicyGroupCard(group: group, filter: filter, usage: organization.usage(of: group.group),
                                onEdit: owned ? { edit(group) } : nil,
                                onCopy: owned ? nil : { copy(group) },
                                onOverride: owned || PolicyOrganization.importedSource(of: group.group).map { !followed.contains($0) } ?? true ? nil : { override(group) },
                                onDefault: organization.defaultPolicy != group.group ? { makeDefault(group) } : nil,
                                onRule: { references(group, link: true) }, onReferences: { references(group, link: false) },
                                onDelete: owned ? { delete(group) } : nil,
                                deleteBlocked: inUse.contains(group.group))
            }
        })
    }

    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    /// As the page narrows the search field shortens first, then the three modes fold into a
    /// menu (measured in the running window, macOS 27).
    static let searchFits = ToolbarFit(iconsOnly: 570, withText: 670)

    @available(macOS 26.1, *)
    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        // The outbound mode is the first step of the route on the page; occasional views go
        // into 更多, so the toolbar holds three actions at most (docs/design-system.md 9.1).
        PageItem("policy.test") { TestAllLatencyButton(help: "测试当前配置的所有策略组", toolbar: true) }
        PageItem("policy.new") {
            Button { edit(nil) } label: { CommandLabel(.newGroup) }
                .disabled(!core.canChangeProfile)
                .actionHelp(AppCommand.newGroup.shortTitle, detail: "创建策略组并选择节点与出站方式")
        }
        PageItem("policy.more") {
            Menu {
                Button { openWindow(id: "policy-flow") } label: { CommandLabel(.policyFlow) }
            } label: { Label("更多", systemImage: "ellipsis") }
            .toolbarMenu(indicator: false)
            .actionHelp("更多", detail: "规则、策略组和节点之间的引用关系")
        }
        PageSearch(id: "policy", prompt: "搜索节点或策略组", text: $filter,
                   full: Self.searchFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }

    /// The finder-style page: the mode is in the toolbar, the route is the page's conclusion.
    private var finderStyle: Bool { if #available(macOS 26.1, *) { true } else { false } }

    /// The outbound mode as the route's first step: a menu showing the mode in use. What it
    /// changes and where the traffic then goes read on one line (user decision 2026-12-04).
    private var modeStep: some View {
        let mode = OutboundMode(rawValue: core.mode) ?? .rule
        let running = core.state == .running
        return Menu {
            Picker("出站模式", selection: Binding(get: { mode }, set: { core.setMode($0.rawValue) })) {
                ForEach(OutboundMode.allCases) { Label(LocalizedStringKey($0.title), systemImage: $0.icon).tag($0) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: mode.icon).font(DS.footnote).fontWeight(.medium)
                Text(LocalizedStringKey(mode.title)).font(DS.bodyStrong)
                Image(systemName: "chevron.down").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3)
            }
            .foregroundStyle(DS.ink)
            .padding(.horizontal, 12).frame(height: 26)
            .background(DS.ink.opacity(0.06), in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .disabled(!running || !core.canChangeRouting)
        .actionHelp("出站模式", detail: running ? "直接连接、全局代理，或按规则判定" : "启动内核后可切换出站模式")
    }

    private var modeControls: some View {
        GlassSegmented(options: OutboundMode.allCases.map { ($0, $0.title, $0.icon) },
                       selection: Binding(get: { OutboundMode(rawValue: core.mode) ?? .rule }, set: { core.setMode($0.rawValue) }))
            .disabled(core.state != .running || !core.canChangeRouting)
            .frame(maxWidth: 360)
            .appHelp(core.state != .running ? "启动内核后可切换出站模式" : "")
    }

    private func executionCard(_ organization: PolicyOrganization) -> some View {
        let mode = OutboundMode(rawValue: core.mode) ?? .rule
        let path = organization.outboundPath(mode: mode, globalSelection: core.menuGlobalRoute.selected)
        return VStack(alignment: .leading, spacing: 12) {
            if !finderStyle {
                HStack(spacing: 12) {
                    Text("出站").font(DS.heading)
                    Spacer(minLength: 12)
                    modeControls
                }
            }
            if finderStyle {
                HStack(alignment: .center, spacing: 8) {
                    modeStep
                    Image(systemName: "chevron.right").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3)
                    if mode == .global {
                        GlobalOutboundRowLayout {
                            GlobalOutboundPicker(route: core.menuGlobalRoute, enabled: core.canChangeRouting, select: core.selectGlobal)
                            outboundPath(path)
                        }
                    } else {
                        outboundPath(path)
                    }
                }
            } else if mode == .global {
                GlobalOutboundRowLayout {
                    GlobalOutboundPicker(route: core.menuGlobalRoute, enabled: core.canChangeRouting, select: core.selectGlobal)
                    outboundPath(path)
                }
            } else {
                outboundPath(path)
            }
            Text(core.state != .running ? "内核未启动，可先编辑策略组和测速" : mode == .direct ? "直接连接模式不经过策略组" : mode == .global ? "全局模式：所有流量经所选全局出口" : "未命中专用规则的流量使用默认出口")
                .font(DS.body).heroSecondary()
        }
        // The conclusion sits on the page (template A): no card around it.
        .modifier(ExecutionSurface(card: !finderStyle))
    }

    private func outboundPath(_ path: [String]) -> some View {
        OutboundPathFlowLayout(spacing: 8) {
            ForEach(Array(path.enumerated()), id: \.offset) { index, step in
                let exit = index == path.count - 1
                let hero = false
                HStack(spacing: 8) {
                    if index > 0 { Image(systemName: "chevron.right").font(DS.footnote).fontWeight(.semibold).foregroundStyle(hero ? Color.white.opacity(0.6) : DS.ink3) }
                    Text(subscriptionShortLabel(step))
                        .font((exit ? DS.bodyStrong : DS.body))
                        .foregroundStyle(hero ? (exit ? Color(red: 0.30, green: 0.20, blue: 0.75) : .white) : (exit ? DS.accent : .primary))
                        .lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 12).frame(height: 26)
                        // Steps on the way are outlined; the exit in use carries the accent
                        // (on Aurora's hero card, a solid white pill).
                        .background(hero ? (exit ? Color.white : Color.white.opacity(0.14)) : (exit ? DS.accent.opacity(0.10) : .clear), in: Capsule())
                        .overlay(Capsule().strokeBorder(hero ? Color.white.opacity(exit ? 0 : 0.28) : (exit ? DS.accent.opacity(0.22) : DS.hairline), lineWidth: exit ? 0.5 : 0.75))
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
        .animation(DS.spring, value: path)
    }

    private func refreshText() {
        let fresh = core.readConfig()
        if text != fresh { text = fresh; document = StructuredConfig(fresh) }
        draft.refresh(path: core.configPath, disk: fresh)
    }
    /// Opens the editor for a group named by a notice. A group this profile does not own (a
    /// template's or an import's) has no editor of its own; the page is shown instead.
    private func editGroup(named name: String) {
        let snapshot = core.readConfig()
        guard organization.source(of: name) == nil,
              let original = StructuredConfig(snapshot).groups.first(where: { $0.value.name == name })?.value else { return }
        editing = PolicyEditRequest(path: core.configPath, text: snapshot, group: original, originalName: original.name, knownGroups: core.policyGroups)
    }

    private var pageCommands: CommandSet {
        var set = CommandSet()
        set.set(.newGroup, enabled: core.canChangeProfile) { edit(nil) }
        set.set(.newItem, enabled: core.canChangeProfile, title: L(AppCommand.newGroup.title)) { edit(nil) }
        return set
    }

    private func edit(_ group: PolicyGroup?) {
        let snapshot = core.readConfig()
        let original = group.flatMap { selected in StructuredConfig(snapshot).groups.first { $0.value.name == selected.group }?.value }
        editing = PolicyEditRequest(path: core.configPath, text: snapshot, group: original ?? StructuredConfig.Group(), originalName: original?.name, knownGroups: core.policyGroups)
    }
    /// The sources whose groups this profile loads on every update (a template or a full import).

    /// A local version under the source group's own name: everything that uses it keeps
    /// doing so, and it survives updates of the source.
    private func override(_ group: PolicyGroup) {
        let snapshot = core.readConfig()
        let org = PolicyOrganization(document: StructuredConfig(snapshot), groups: core.policyGroups)
        editing = PolicyEditRequest(path: core.configPath, text: snapshot, group: org.ownedCopy(of: group, named: group.group), originalName: nil, knownGroups: core.policyGroups)
    }

    private func copy(_ group: PolicyGroup) {
        let snapshot = core.readConfig()
        let org = PolicyOrganization(document: StructuredConfig(snapshot), groups: core.policyGroups)
        let base = subscriptionNodeLabel(group.group).replacingOccurrences(of: " · 策略组", with: "") + " 副本"
        let taken = ConfigText.names(in: snapshot).union(core.policyGroups.map(\.group))
        var name = base; var suffix = 2
        while taken.contains(name) { name = "\(base) \(suffix)"; suffix += 1 }
        editing = PolicyEditRequest(path: core.configPath, text: snapshot, group: org.ownedCopy(of: group, named: name), originalName: nil, knownGroups: core.policyGroups)
    }
    private func delete(_ group: PolicyGroup) {
        let snapshot = core.readConfig(); let path = core.configPath
        Task {
            if let error = await core.deletePolicyGroup(group.group, path: path, expected: snapshot) { core.fail(L("删除策略组"), message: error) }
            refreshText()
        }
    }
    private func makeDefault(_ group: PolicyGroup) {
        let snapshot = core.readConfig(); let path = core.configPath
        Task {
            if let error = await core.makeDefaultPolicy(group.group, path: path, expected: snapshot) { core.fail(L("设为默认出口"), message: error) }
            refreshText()
        }
    }
    private func references(_ group: PolicyGroup, link: Bool) {
        reference = PolicyReferenceRequest(name: group.group, organization: organization, linkRule: link, path: core.configPath, text: core.readConfig())
    }
}

/// The route's surface: the hero card before macOS 26.1, the page itself after.
private struct ExecutionSurface: ViewModifier {
    let card: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if card { content.heroCard(.violet) } else { content.padding(.top, 4).padding(.bottom, 8) }
    }
}

private struct PolicyGroupSaveSheet: View {
    @Environment(Core.self) var core
    let request: PolicyEditRequest
    @State private var usage = PolicyGroupUse()
    var body: some View {
        // The profile's own policies plus the shared library's manual nodes and chains: a
        // custom profile usually has no [Proxy] of its own any more.
        let library = NodeLibrary.contents(of: core.nodeLibrary.read())
        let own = StructuredConfig(request.text)
        let libraryNames = library.nodes.map(\.name) + library.chains.map(\.name)
        GroupConfigSheet(group: request.group, isNew: request.originalName == nil,
                         policies: own.policies + libraryNames.filter { !own.policies.contains($0) },
                         sourceNames: own.subscriptionNames,
                         chainNames: Set(own.chainNodes.map { $0.value.name } + library.chains.map(\.name)),
                         loadCatalog: { try await core.subscriptionCatalog(in: request.text) },
                         usage: $usage, submitTitle: "保存", save: { group in
            await core.savePolicyGroup(group, originalName: request.originalName, usage: usage,
                                       path: request.path, expected: request.text, knownGroups: request.knownGroups)
        }) { _ in nil }
    }
}

private struct PolicyReferencesSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    let request: PolicyReferenceRequest
    @State private var usage = PolicyGroupUse(mode: .rule)
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(icon: "arrow.triangle.branch", title: subscriptionNodeLabel(request.name), detail: request.linkRule ? "关联专用规则" : "引用与执行链")
            if request.linkRule {
                SheetPicker(label: "规则类型", selection: $usage.ruleType, choices: [
                    SheetChoice(value: "DOMAIN-SUFFIX", title: "域名后缀"), SheetChoice(value: "DOMAIN", title: "完整域名"),
                    SheetChoice(value: "PROCESS-NAME", title: "进程名称"),
                ])
                SheetField(label: "匹配值", prompt: usage.ruleType == "PROCESS-NAME" ? "例如 Safari" : "例如 example.com", text: $usage.value)
                Text("规则插入在 FINAL 之前，只处理匹配的请求").font(DS.body).foregroundStyle(DS.ink2)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(request.organization.chain(from: request.name).map(subscriptionNodeLabel).joined(separator: " → ")).font(DS.body).textSelection(.enabled)
                        let rules = request.organization.ruleReferences(to: request.name)
                        let parents = request.organization.parentReferences(to: request.name)
                        if rules.isEmpty && parents.isEmpty { Text("此组尚未被规则或其他组引用，不承载流量").font(DS.body).foregroundStyle(DS.ink2) }
                        ForEach(Array(rules.enumerated()), id: \.offset) { _, rule in Text("规则：\(rule.type) \(rule.value)").font(DS.body) }
                        ForEach(parents, id: \.self) { Text("被策略组引用：\(subscriptionNodeLabel($0))").font(DS.body) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.scrollBarRoom().frame(minHeight: 180, maxHeight: .infinity)
            }
            SheetFooter(error: error, primary: request.linkRule ? "保存规则" : "完成", enabled: !busy,
                        cancel: { dismiss() }) {
                if !request.linkRule { dismiss(); return }
                busy = true
                Task {
                    error = await core.linkPolicyRule(request.name, usage: usage, path: request.path, expected: request.text)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }.resizableSheet(width: 560, minHeight: 360, idealHeight: 480).disabled(busy).interactiveDismissDisabled(busy)
    }
}
