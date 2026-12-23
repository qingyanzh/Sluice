import AppKit
import SluiceMenuKit
import SwiftUI

// MARK: - Model

/// A node change the core reported for one source, shown until dismissed.
struct SubscriptionNotice: Identifiable, Hashable {
    let source: String
    let change: SubscriptionStatus.Change
    /// The current profile uses only some of this subscription's nodes, so the added ones do
    /// not join it (`NodeScope.leavesOutNewNodes`).
    var newNodesLeftOut = false
    var id: String { "\(source)|\(change.at)" }

    static let leftOutHint = "当前配置仅选择了此订阅的部分节点，新节点不会自动加入；如需使用，在“配置 → 使用节点”中勾选"

    /// "新增 3 个节点，移除 1 个节点"
    var summary: String {
        var parts: [String] = []
        if !change.added.isEmpty { parts.append("新增 \(change.added.count) 个节点") }
        if !change.removed.isEmpty { parts.append("移除 \(change.removed.count) 个节点") }
        if !change.groupsAdded.isEmpty { parts.append("新增策略组 \(change.groupsAdded.joined(separator: "、"))") }
        if !change.groupsRemoved.isEmpty { parts.append("移除策略组 \(change.groupsRemoved.joined(separator: "、"))") }
        if let rules = change.rules, rules.count == 2 { parts.append("规则 \(rules[0]) → \(rules[1]) 条") }
        return parts.joined(separator: "，")
    }
}

struct SubscriptionsView: View {
    @Environment(Core.self) var core
    /// Only this subscription's card, inside the nodes page (no header or scroll of its own).
    var only: String? = nil
    @State private var text = ""
    @State private var libraryText = ""
    @State private var adding = false
    @State private var editing: SubscriptionSource?
    @State private var renaming: SubscriptionSource?
    @State private var deleting: SubscriptionSource?
    @State private var libraryEdit: SubscriptionSource?
    @State private var libraryRename: NodeLibrary.Item?
    @State private var removal: LibraryRemoval?
    @State private var error: String?

    /// The node library's subscriptions (every profile's), then any the current profile
    /// carries itself. Templates are rules,
    /// not subscriptions, and are not listed.
    private var sources: [SubscriptionSource] {
        let library = NodeLibrary.contents(of: libraryText).subscriptions.map { entry -> SubscriptionSource in
            var source = entry
            source.inLibrary = true
            source.status = core.subscriptions.first { $0.group == entry.name }
            return source
        }
        let own = SubscriptionSource.all(in: text, statuses: core.subscriptions).filter { !$0.isTemplate }
        return library + own
    }

    var body: some View {
        if let only { embedded(only) } else { page }
    }

    /// One subscription's card, with its edit, rename and delete sheets.
    private func embedded(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: DS.gap) {
            if let error { ErrorText(raw: error).transition(.reveal) }
            ForEach(sources.filter { $0.name == name }) { source in
                SubscriptionCard(source: source,
                                 edit: { if source.inLibrary { libraryEdit = source } else { editing = source } },
                                 rename: { if source.inLibrary { libraryRename = .subscription(source.name) } else { renaming = source } },
                                 delete: { if source.inLibrary { removal = LibraryRemoval(item: .subscription(source.name), core: core) } else { deleting = source } })
            }
        }
        .withSubscriptionSheets(self)
    }

    private var page: some View {
        let sources = sources
        let nodeCount = sources.compactMap(\.status?.nodeCount).reduce(0, +)
        return VStack(spacing: 0) {
            PaneHeader(title: "节点", subtitle: sources.isEmpty ? "暂无订阅" : "\(sources.count) 个订阅 · \(nodeCount) 个节点") {
                NodesPageSwitch()
            } trailing: {
                Button { update() } label: {
                    Label(core.updatingSubscriptions ? "正在更新…" : "全部更新", systemImage: Symbols.refresh)
                }.adaptiveAction(core.updatingSubscriptions ? "正在更新…" : "全部更新", help: "更新所有订阅，下载失败时保留旧节点").disabled(sources.isEmpty || core.updatingSubscriptions || !core.canChangeProfile)
                Button { adding = true } label: { Label("添加订阅", systemImage: "plus") }.glassButton(prominent: true).adaptiveAction("添加订阅", help: "添加订阅地址以批量导入节点")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: DS.gap) {
                    if let error { ErrorText(raw: error).transition(.reveal) }
                    ForEach(core.subscriptionNotices) { notice in
                        SubscriptionNoticeBanner(notice: notice) { withMotion(DS.spring) { core.dismissSubscriptionNotice(notice) } }
                            .transition(.reveal)
                    }
                    ForEach(sources) { source in
                        SubscriptionCard(source: source,
                                         edit: { if source.inLibrary { libraryEdit = source } else { editing = source } },
                                         rename: { if source.inLibrary { libraryRename = .subscription(source.name) } else { renaming = source } },
                                         delete: { if source.inLibrary { removal = LibraryRemoval(item: .subscription(source.name), core: core) } else { deleting = source } })
                    }
                    if !sources.isEmpty {
                        PageFootnote(text: "订阅属于节点库，由所有配置共用，仅提供节点。流量使用的节点由“策略”页的策略组决定",
                                     action: ("前往策略", { core.requestedPane = .policy }))
                    }
                }
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
                .motion(DS.spring, value: core.subscriptionNotices)
                .motion(DS.spring, value: sources.count)
            }
            .overlay {
                if sources.isEmpty {
                    EmptyState(icon: Pane.subscriptions.icon, title: "暂无订阅", detail: "订阅仅导入节点及流量和到期信息",
                               action: ("添加订阅", { adding = true }))
                }
            }
        }
        .alignPageScrollContent()
        .withSubscriptionSheets(self)
    }

    /// The sheets and confirmations of the subscription cards, for the page and the embedded card.
    fileprivate func sheets<V: View>(_ content: V) -> some View {
        content
        .sheet(isPresented: $adding, onDismiss: refresh) { AddSubscriptionSheet() }
        .sheet(item: $editing, onDismiss: refresh) { SubscriptionEditSheet(source: $0) }
        .sheet(item: $renaming, onDismiss: refresh) { SubscriptionRenameSheet(source: $0) }
        .sheet(item: $libraryEdit, onDismiss: refresh) { LibrarySubscriptionEditSheet(source: $0) }
        .sheet(item: Binding(get: { libraryRename.map(IdentifiedItem.init) }, set: { libraryRename = $0?.item }), onDismiss: refresh) { LibraryRenameItemSheet(item: $0.item) }
        .libraryRemoval($removal, removed: refresh)
        // A profile's own subscription: removed at once, with undo, like a library item no
        // profile uses.
        .onChange(of: deleting?.id) {
            guard let source = deleting else { return }
            deleting = nil
            Task { error = await core.removeEntry(source.name, isSubscription: true, path: core.configPath); refresh() }
        }
        .onAppear { refresh() }
        .onChange(of: core.configPath) { refresh() }
        .onChange(of: core.reloading) { _, busy in if !busy { refresh() } }
    }

    private func refresh() {
        text = core.readConfig()
        libraryText = core.nodeLibrary.read()
        Task { await core.loadNodeCatalog() }
    }

    private func update() {
        Task {
            withMotion(DS.spring) { error = nil }
            let failure = await core.updateSubscriptions()
            withMotion(DS.spring) { error = failure }
            refresh()
        }
    }
}

private struct SubscriptionNoticeBanner: View {
    let notice: SubscriptionNotice
    let dismiss: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "bell.badge").foregroundStyle(DS.ink2)
                Text("「\(notice.source)」已更新：\(notice.summary)").font(DS.bodyStrong)
                Text(SubscriptionFormat.relative(Date(timeIntervalSince1970: TimeInterval(notice.change.at))))
                    .font(DS.footnote).foregroundStyle(DS.ink2)
                Spacer(minLength: 8)
                Button(expanded ? "收起" : "查看变动") { withMotion(DS.spring) { expanded.toggle() } }
                    .inlineLink()
                Button(action: dismiss) { Image(systemName: "xmark").font(DS.footnote).fontWeight(.bold) }.buttonStyle(.borderless).foregroundStyle(DS.ink2).actionHelp("关闭提示", detail: "关闭本条订阅更新提示")
            }
            if notice.newNodesLeftOut {
                Text(L(SubscriptionNotice.leftOutHint)).font(DS.body).foregroundStyle(DS.ink2)
            }
            if expanded {
                HStack(alignment: .top, spacing: 20) {
                    changeList("新增", notice.change.added)
                    changeList("移除", notice.change.removed)
                }.transition(.opacity)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
    }

    /// Added and removed nodes are a change, not a verdict, and their counts no reading to
    /// judge: secondary ink.
    @ViewBuilder private func changeList(_ title: String, _ names: [String]) -> some View {
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(title) \(names.count)").font(DS.footnote).foregroundStyle(DS.ink2)
                ForEach(names.prefix(8), id: \.self) { Text($0).font(DS.body).lineLimit(1) }
                if names.count > 8 { Text("等 \(names.count) 个").font(DS.body).foregroundStyle(DS.ink2) }
            }
        }
    }
}

private struct SubscriptionCard: View {
    @Environment(Core.self) var core
    @PrivacySetting private var privacy
    let source: SubscriptionSource
    let edit: @MainActor () -> Void
    let rename: @MainActor () -> Void
    let delete: @MainActor () -> Void
    @State private var hovering = false

    /// One state, one colour (`SubscriptionHealth`, the one judgement).
    private var health: (String, Color) {
        let health = SubscriptionHealth(source.status)
        return (health.word, health.verdict == .neutral ? DS.off : health.verdict.color)
    }

    var body: some View {
        let status = source.status
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                // A healthy subscription's symbol rests; one that needs a look takes its verdict.
                IconTile(symbol: "link", on: SubscriptionHealth(source.status).verdict != .ok, size: 32, tone: health.1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(verbatim: privacy.subscriptionName(source.name, url: source.url)).font(DS.heading).lineLimit(1)
                        StatusBadge(text: health.0, tone: health.1)
                        if !source.inLibrary {
                            StatusBadge(text: L("仅此配置"), tone: DS.ink2)
                                .appHelp("此配置自带的订阅，升级迁移时将移入节点库，之后由所有配置共用")
                        }
                    }
                    // The host masked while 订阅地址 is hidden, the eye beside it (`PrivacyDisplay`).
                    HStack(spacing: 4) {
                        Text(verbatim: privacy.subscriptionHost(source.host)).font(DS.body).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                        PrivacyEyeButton(kind: .subscription).font(DS.footnote)
                    }
                }
                Spacer(minLength: 12)
                Button("编辑", action: edit).glassButton()
                    .appHelp("修改地址、过滤条件和更新间隔")
                menu
            }
            // Usage and the three facts read as one strip, so a card stays short and
            // several subscriptions fit on screen.
            HStack(alignment: .center, spacing: 0) {
                trafficTile(status).padding(.trailing, 16)
                detailTiles(status)
            }
            .padding(.vertical, 12).padding(.leading, 12).padding(.trailing, 4)
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            if let skipped = status?.skipped, !skipped.isEmpty {
                SkippedNodesRow(skipped: skipped)
            }
            if let raw = status?.lastError, let notice = core.subscriptionFailure(source.name) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: notice.level.verdict.mark).foregroundStyle(notice.level.verdict.fill)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(notice.title).font(DS.bodyStrong)
                        if let reason = notice.reason { Text(reason).font(DS.body).foregroundStyle(DS.ink2) }
                    }
                    Spacer()
                    Button("拷贝详情") { copyText(raw) }.inlineLink()
                }
                .padding(12)
                // A failed update is the subscription's problem (`SubscriptionHealth`).
                .background(DS.quotaTrack, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            }
        }
        .padding(DS.cardPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .glass(highlighted: hovering)
        .motion(DS.highlight, value: hovering)
        .onHover { hovering = $0 }
        .contextMenu { ContextCommands(Self.menuEntries, commands) }
    }

    static let menuEntries: [CommandEntry] = [.command(.edit), .command(.rename), .separator, .command(.copyAddress), .separator, .command(.delete)]

    /// The card's right-click menu and its “…” menu: one list.
    private var commands: CommandSet {
        var set = CommandSet()
        set.set(.rename, enabled: core.canChangeProfile, rename)
        set.set(.edit, edit)
        set.copyAddress(source.url, privacy)
        set.set(.delete, title: L("删除订阅"),
                confirm: source.inLibrary ? .sheet : .alert(.init(title: String(format: L("删除订阅「%@」"), source.name),
                                                                  message: L("将从当前配置中移除此订阅及其节点。可通过“编辑 > 撤销”恢复"), button: L("删除"))), delete)
        return set
    }

    private var menu: some View {
        Menu { PullDownCommands([.command(.rename), .separator, .command(.copyAddress), .separator, .command(.delete)], commands) } label: { Image(systemName: "ellipsis") }
            .roundMenu()
            .actionHelp("更多操作", detail: "修改订阅名称、拷贝地址或删除订阅")
    }

    @ViewBuilder private func detailTiles(_ status: SubscriptionStatus?) -> some View {
        Divider().frame(height: 36)
        tile("到期时间", value: status?.expiryDate.map { DisplayFormat.date($0) } ?? "未提供",
             note: status?.expiryDate.map { SubscriptionHealth.expiryNote($0) } ?? "", tone: SubscriptionHealth.expiry(status?.expiryDate)?.color ?? .primary)
        Divider().frame(height: 36)
        tile("节点", value: status.map { "\($0.nodeCount) 个" } ?? "—", note: source.filter.isEmpty ? "未设置过滤" : "按「\(source.filter)」过滤")
        Divider().frame(height: 36)
        tile("自动更新", value: "每 \(humanInterval(source.intervalSeconds))", note: status?.lastFetchDate.map { "上次 \(SubscriptionFormat.relative($0))" } ?? "尚未下载")
    }

    private func trafficTile(_ status: SubscriptionStatus?) -> some View {
        // The same scale as account quotas: by what is left, not by what was used.
        let remaining = status?.remainingFraction
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("已用流量").font(DS.footnote).foregroundStyle(DS.ink2)
                Spacer(minLength: 8)
                if let total = status?.total, total > 0, let used = status?.used {
                    Text(used >= total ? "已用完" : "剩余 \(SubscriptionFormat.bytes(total - used))")
                        .font(DS.footnote.monospacedDigit()).foregroundStyle((used >= total ? Verdict.problem : .neutral).color).lineLimit(1)
                }
                if let status, status.usedFraction != nil { Text(verbatim: status.usedPercent).font(DS.captionStrong.monospacedDigit()).foregroundStyle(DS.ink) }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(status?.used.map(SubscriptionFormat.bytes) ?? "未提供").font(DS.heading.monospacedDigit()).lineLimit(1).fixedSize()
                if let total = status?.total, total > 0 {
                    Text("/ \(SubscriptionFormat.bytes(total))").font(DS.body.monospacedDigit()).foregroundStyle(DS.ink2).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            if remaining != nil {
                QuotaBar(remaining: remaining, label: L("剩余流量"), fillsUsed: true)
            } else {
                Text("服务商未提供流量信息").font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
            }
        }
        .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
        .appHelp(status?.total == nil ? "服务商未提供完整流量信息" : "")
    }

    private func tile(_ title: String, value: String, note: String, tone: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(DS.footnote).foregroundStyle(DS.ink2)
            Text(value).font(DS.bodyStrong.monospacedDigit()).foregroundStyle(tone).lineLimit(1).minimumScaleFactor(0.85)
            Text(note.isEmpty ? " " : note).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.tail)
        }
        .appHelp(note)
        .padding(.horizontal, 12)
        .frame(width: 116, alignment: .leading)
    }
}

// MARK: - Sheets

extension Core {
    func renameSubscription(_ source: SubscriptionSource, to name: String, expectedPath: String? = nil) async -> String? {
        await editSubscription(source, url: source.url, filter: source.filter, userAgent: source.userAgent,
                               intervalHours: max(1, source.intervalSeconds / 3600), name: name, expectedPath: expectedPath)
    }

    /// Edit the source and all namespace references as one validated config save.
    func editSubscription(_ source: SubscriptionSource, url: String, filter: String, userAgent: String, intervalHours: Int, name: String? = nil, expectedPath: String? = nil) async -> String? {
        guard canChangeProfile else { return "内核正在应用配置，稍后重试" }
        guard expectedPath == nil || expectedPath == configPath else { return "当前配置已切换，关闭表单并重新打开" }
        let url = url.trimmingCharacters(in: .whitespaces)
        let filter = filter.trimmingCharacters(in: .whitespaces)
        let userAgent = userAgent.trimmingCharacters(in: .whitespaces)
        guard Self.isSubscriptionURL(url) else { return "订阅地址须以 http://、https:// 或 file:// 开头" }
        guard ![url, filter, userAgent].contains(where: { $0.contains(where: { $0.isNewline || "\r\n\"".contains($0) }) }) else {
            return "地址、过滤规则和 User-Agent 不能包含换行或双引号"
        }
        if !filter.isEmpty, (try? NSRegularExpression(pattern: filter)) == nil { return "节点过滤不是有效的正则表达式" }
        let text = readConfig()
        let path = configPath
        let name = name ?? source.name
        do {
            let section = "Subscription"
            guard let current = SubscriptionSource.all(in: text, statuses: []).first(where: { $0.name == source.name }),
                  current.url == source.url, current.filter == source.filter, current.userAgent == source.userAgent,
                  current.intervalSeconds == source.intervalSeconds,
                  let line = ConfigText.lines(of: section, in: text).first(where: { $0.split(separator: "=", maxSplits: 1).first.map { StructuredConfig.trim(String($0)) } == source.name }),
                  let equal = line.firstIndex(of: "="),
                  var definition = StructuredConfig.Group(line: "\(source.name) = select," + line[line.index(after: equal)...]) else {
                return "订阅已被修改，关闭表单并重新打开"
            }
            if url != source.url { definition.setParameter("policy-path", to: "\"\(url)\"") }
            if filter != source.filter { definition.setParameter("policy-regex-filter", to: filter.isEmpty ? "" : "\"\(filter)\"") }
            if userAgent != source.userAgent { definition.setParameter("user-agent", to: userAgent.isEmpty ? "" : "\"\(userAgent)\"") }
            if intervalHours != max(1, source.intervalSeconds / 3600) { definition.setParameter("update-interval", to: String(SubscriptionSource.intervalSeconds(hours: intervalHours))) }
            let replacement = "\(source.name) = " + definition.parameters.joined(separator: ", ")
            let settings = ConfigText.replace(source.name, in: section, with: replacement, of: text)!
            let updated = try SubscriptionChanges.rename(source.name, to: name, in: settings)
            let selected = groups.filter(\.isSelectable).map { ($0.group, $0.selected) }
            let renameOnly = name != source.name && url == source.url && filter == source.filter && userAgent == source.userAgent && intervalHours == max(1, source.intervalSeconds / 3600)
            let saveError = renameOnly
                ? await saveSubscriptionRename(from: source.name, to: name, expected: text)
                : await saveConfig(updated, expected: text)
            if let error = saveError { return Core.explain(error, as: "订阅未保存") }
            guard configPath == path else { return "当前配置已切换，检查订阅名称" }
            if name != source.name {
                renameSubscriptionTraffic(from: source.name, to: name)
                let map = { (value: String) in SubscriptionChanges.reference(value, from: source.name, to: name) }
                if state == .running, let api {
                    // Restore manually selected nodes after the namespace changed.
                    for (group, option) in selected where map(group) != group || map(option) != option {
                        if groups.contains(where: { $0.group == map(group) && $0.options.contains(where: { $0.name == map(option) }) }) {
                            try await api.select(group: map(group), option: map(option))
                        }
                    }
                    updateGroups(try await api.policies())
                } else {
                    try SelectionFiles(config: URL(fileURLWithPath: path)).rename(map)
                }
            }
            if state == .running, let api { receiveSubscriptions(try await api.subscriptions()) }
            // Closing a rename form must not wait for catalog/probe work.
            subscriptionEditRefresh = Task { await loadNodeCatalog() }
            return nil
        } catch {
            if readConfig() != text { return "订阅已保存，但部分选择未能恢复\n\(error.localizedDescription)" }
            return error.localizedDescription
        }
    }
}

/// One line of orientation at the top of a page: what this page is for and where to go next.
struct GuideStrip: View {
    let icon: String
    let text: String
    var action: (String, () -> Void)? = nil
    var body: some View {
        // A hint, not an alert: grey text on the faintest well, no colour and no edge.
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(DS.ink2)
            Text(text).font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let action { Button(action.0, action: action.1).inlineLink() }
        }
        .padding(.vertical, 12).padding(.horizontal, 12)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
    }
}

/// Entries in a subscription that Sluice did not take exactly as written: nodes left out
/// (they are in no group, so the user knows why a node they see in another client is missing
/// here) and options left off nodes that are still used. Counts with the reasons, and the
/// names on request.
private struct SkippedNodesRow: View {
    let skipped: [SkippedNode]
    @State private var expanded = false

    private var leftOut: [SkippedNode] { skipped.filter { !$0.kept } }
    /// Nodes in use with at least one option left off.
    private var adjustedNodes: Int { Set(skipped.filter(\.kept).map(\.name)).count }

    private func reasons(_ entries: [SkippedNode]) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for node in entries {
            let text = node.explanation
            if counts[text] == nil { order.append(text) }
            counts[text, default: 0] += 1
        }
        return order.map { String(format: L("%@（%lld 个）"), $0, counts[$0]!) }.joined(separator: L("；"))
    }

    /// Nodes left out need a look; options ignored on nodes still in use are only a note.
    private var verdict: Verdict { leftOut.isEmpty ? .neutral : .attention }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: leftOut.isEmpty ? "info.circle.fill" : Verdict.attention.mark)
                    .foregroundStyle(verdict.color)
                VStack(alignment: .leading, spacing: 2) {
                    if !leftOut.isEmpty {
                        Text(String(format: L("%lld 个节点无法使用，已跳过"), leftOut.count)).font(DS.bodyStrong)
                        Text(reasons(leftOut)).font(DS.body).foregroundStyle(DS.ink2)
                    }
                    if adjustedNodes > 0 {
                        Text(String(format: L("%lld 个节点已忽略部分参数，可正常使用"), adjustedNodes)).font(DS.bodyStrong)
                        Text(reasons(skipped.filter(\.kept))).font(DS.body).foregroundStyle(DS.ink2)
                    }
                }
                Spacer()
                Button(expanded ? "收起" : "查看节点") { withMotion(DS.spring) { expanded.toggle() } }.inlineLink()
                Button("拷贝详情") { copyText(skipped.map { "\($0.name): \($0.reason)" }.joined(separator: "\n")) }.inlineLink()
            }
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(skipped.enumerated()), id: \.offset) { _, node in
                        HStack(spacing: 8) {
                            Text(node.name).font(DS.body).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 12)
                            Text(node.explanation).font(DS.body).foregroundStyle(DS.ink2).lineLimit(1)
                        }
                    }
                }
                .padding(.leading, 20)
            }
        }
        .padding(12)
        // A neutral wash whatever the verdict: attention colours a symbol, never a row.
        .background(DS.ink2.opacity(0.06), in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .appHelp("Sluice 未完全识别以下节点：mihomo 同样不使用的参数和仅影响性能的参数已忽略，节点可正常使用；协议或参数不受支持的节点不会出现在策略组中。Sluice 仅统计协议和参数名称，用于确定支持优先级")
    }
}

/// An item for `.sheet(item:)`.
struct IdentifiedItem: Identifiable {
    let item: NodeLibrary.Item
    var id: String { item.kind + item.name }
}

private extension View {
    func withSubscriptionSheets(_ view: SubscriptionsView) -> some View { view.sheets(self) }
}
