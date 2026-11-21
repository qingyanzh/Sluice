import AppKit
import SwiftUI

// MARK: - Model

/// A node change the core reported for one source, shown until dismissed.
struct SubscriptionNotice: Identifiable, Hashable {
    let source: String
    let change: SubscriptionStatus.Change
    var id: String { "\(source)|\(change.at)" }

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

/// A `[Subscription]` line (or a legacy `policy-path` group) joined with its fetch status.
struct SubscriptionSource: Identifiable {
    let name: String
    let url: String
    let filter: String
    let userAgent: String
    let intervalSeconds: Int
    /// Legacy `Group = select, policy-path=…` sources are read-only here.
    let isLegacy: Bool
    /// `Name = library`: address, User-Agent and interval come from the subscription
    /// library (filled in by `all(in:statuses:library:)`); `filter` is the profile's own.
    var isShared = false
    /// A reference whose name the library does not have.
    var isMissingFromLibrary = false
    /// In the node library: every profile's, edited there.
    var inLibrary = false
    var status: SubscriptionStatus?
    var id: String { name }
    var host: String { URL(string: url)?.host ?? "本地文件" }

    /// Every source in the config, in file order.
    static func all(in text: String, statuses: [SubscriptionStatus], library: [SubscriptionSource] = []) -> [SubscriptionSource] {
        let independent = ConfigText.lines(of: "Subscription", in: text).compactMap { line -> SubscriptionSource? in
            guard SubscriptionLibrary.isReference(line) else { return parse(line, legacy: false) }
            return shared(line, library: library)
        }
        let legacy = ConfigText.lines(of: "Proxy Group", in: text).compactMap { parse($0, legacy: true) }
        return (independent + legacy).map { source in
            var source = source
            source.status = statuses.first { $0.group == source.name }
            return source
        }
    }

    private static func shared(_ line: String, library: [SubscriptionSource]) -> SubscriptionSource? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let name = StructuredConfig.trim(String(line[..<eq]))
        guard !name.isEmpty else { return nil }
        // `Name = library, filters…` read as `Name = policy-path=library, filters…` for its filters.
        let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        let local = parse("\(name) = policy-path=" + value, legacy: false)
        let entry = library.first { $0.name == name }
        var source = SubscriptionSource(name: name, url: entry?.url ?? "", filter: local.map(\.filter).flatMap { $0.isEmpty ? nil : $0 } ?? entry?.filter ?? "",
                                        userAgent: entry?.userAgent ?? "", intervalSeconds: entry?.intervalSeconds ?? 86400, isLegacy: false)
        source.isShared = true
        source.isMissingFromLibrary = entry == nil
        return source
    }

    private static func parse(_ line: String, legacy: Bool) -> SubscriptionSource? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let name = StructuredConfig.trim(String(line[..<eq]))
        var quoted = false
        let parts = line[line.index(after: eq)...].split {
            if $0 == "\"" { quoted.toggle() }
            return $0 == "," && !quoted
        }.map { StructuredConfig.trim(String($0)) }
        var values: [String: String] = [:]
        for part in parts {
            guard let split = part.firstIndex(of: "=") else { continue }
            let key = StructuredConfig.trim(String(part[..<split])).lowercased()
            values[key] = StructuredConfig.trim(String(part[part.index(after: split)...])).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        guard let url = values["policy-path"], !name.isEmpty else { return nil }
        return SubscriptionSource(name: name, url: url, filter: values["policy-regex-filter"] ?? "",
                                  userAgent: values["user-agent"] ?? "",
                                  intervalSeconds: Int(values["update-interval"] ?? "") ?? 86400, isLegacy: legacy)
    }
}

enum SubscriptionFormat {
    static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .binary)
    }

    /// "2026-12-01 · 剩余 31 天", "已过期".
    static func expiry(_ date: Date, now: Date = Date()) -> String {
        let day = date.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits))
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: now), to: Calendar.current.startOfDay(for: date)).day ?? 0
        if days < 0 { return "\(day) · 已过期" }
        return days == 0 ? "\(day) · 今天到期" : "\(day) · 剩余 \(days) 天"
    }

    static func relative(_ date: Date) -> String {
        date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    }
}

// MARK: - Page

struct SubscriptionsView: View {
    @EnvironmentObject var core: Core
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
    /// still carries itself, which the upgrade moves into the library. Templates are rules,
    /// not subscriptions, and are not listed.
    private var sources: [SubscriptionSource] {
        let library = NodeLibrary.contents(of: libraryText).subscriptions.map { entry -> SubscriptionSource in
            var source = entry
            source.inLibrary = true
            source.status = core.subscriptions.first { $0.group == entry.name }
            return source
        }
        let own = SubscriptionSource.all(in: text, statuses: core.subscriptions).filter { !$0.url.hasPrefix("sluice:") }
        return library + own
    }

    var body: some View {
        let sources = sources
        let nodeCount = sources.compactMap(\.status?.nodeCount).reduce(0, +)
        VStack(spacing: 0) {
            PaneHeader(title: "节点", subtitle: sources.isEmpty ? "尚未添加订阅" : "\(sources.count) 个订阅 · \(nodeCount) 个节点") {
                NodesPageSwitch()
            } trailing: {
                Button { update() } label: {
                    Label(core.updatingSubscriptions ? "正在更新…" : "全部更新", systemImage: "arrow.triangle.2.circlepath")
                }.adaptiveAction(core.updatingSubscriptions ? "正在更新…" : "全部更新", help: "更新所有订阅，下载失败时保留旧节点").disabled(sources.isEmpty || core.updatingSubscriptions || !core.canChangeProfile)
                Button { adding = true } label: { Label("添加订阅", systemImage: "plus") }.glassButton(prominent: true).adaptiveAction("添加订阅", help: "添加订阅地址以批量导入节点")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: DS.gap) {
                    if !sources.isEmpty {
                        GuideStrip(icon: "info.circle", text: "订阅属于节点库，所有配置共用；订阅只提供节点，要决定流量使用哪些节点，请在「策略」页编写策略组",
                                   action: ("前往策略", { core.requestedPane = .policy }))
                    }
                    if let error { ErrorText(raw: error).transition(.opacity) }
                    ForEach(core.subscriptionNotices) { notice in
                        SubscriptionNoticeBanner(notice: notice) { withAnimation(DS.spring) { core.dismissSubscriptionNotice(notice) } }
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                        SubscriptionCard(source: source,
                                         edit: { if source.inLibrary { libraryEdit = source } else { editing = source } },
                                         rename: { if source.inLibrary { libraryRename = .subscription(source.name) } else { renaming = source } },
                                         delete: { if source.inLibrary { removal = LibraryRemoval(item: .subscription(source.name), core: core) } else { deleting = source } })
                            .modifier(Entrance(index: index))
                    }
                }
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
                .animation(DS.spring, value: core.subscriptionNotices)
                .animation(DS.spring, value: sources.count)
            }
            .overlay {
                if sources.isEmpty {
                    EmptyState(icon: "link.badge.plus", title: "尚未添加订阅", detail: "订阅只导入节点，以及流量和到期信息",
                               action: ("添加订阅", { adding = true }))
                }
            }
        }
        .alignPageScrollContent()
        .sheet(isPresented: $adding, onDismiss: refresh) { AddSubscriptionSheet() }
        .sheet(item: $editing, onDismiss: refresh) { SubscriptionEditSheet(source: $0) }
        .sheet(item: $renaming, onDismiss: refresh) { SubscriptionRenameSheet(source: $0) }
        .sheet(item: $libraryEdit, onDismiss: refresh) { LibrarySubscriptionEditSheet(source: $0) }
        .sheet(item: Binding(get: { libraryRename.map(IdentifiedItem.init) }, set: { libraryRename = $0?.item }), onDismiss: refresh) { LibraryRenameItemSheet(item: $0.item) }
        .sheet(item: $removal, onDismiss: refresh) { LibraryRemovalSheet(removal: $0) }
        .confirmationDialog("删除订阅「\(deleting?.name ?? "")」？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("删除订阅", role: .destructive) {
                guard let source = deleting else { return }
                Task {
                    error = await core.removeEntry(source.name, isSubscription: true)
                    refresh()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这是这份配置自带的订阅，它的节点会从这份配置的所有策略组中移除，并立即保存配置")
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
            withAnimation(DS.spring) { error = nil }
            let failure = await core.updateSubscriptions()
            withAnimation(DS.spring) { error = failure }
            refresh()
        }
    }
}

private struct SubscriptionNoticeBanner: View {
    let notice: SubscriptionNotice
    let dismiss: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "bell.badge").foregroundStyle(DS.accent)
                Text("「\(notice.source)」已更新：\(notice.summary)").font(DS.labelStrong)
                Text(SubscriptionFormat.relative(Date(timeIntervalSince1970: TimeInterval(notice.change.at))))
                    .font(DS.caption).foregroundStyle(DS.ink3)
                Spacer(minLength: 8)
                Button(expanded ? "收起" : "查看变动") { withAnimation(DS.spring) { expanded.toggle() } }
                    .inlineLink()
                Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }.buttonStyle(.plain).foregroundStyle(DS.ink3).actionHelp("关闭提示", detail: "关闭本条订阅更新提示")
            }
            if expanded {
                HStack(alignment: .top, spacing: 24) {
                    changeList("新增", notice.change.added, tone: DS.ok)
                    changeList("移除", notice.change.removed, tone: DS.fail)
                }.transition(.opacity)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.radius, style: .continuous).strokeBorder(DS.accent.opacity(0.25), lineWidth: 0.5))
    }

    @ViewBuilder private func changeList(_ title: String, _ names: [String], tone: Color) -> some View {
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(title) \(names.count)").font(DS.caption).foregroundStyle(tone)
                ForEach(names.prefix(8), id: \.self) { Text($0).font(DS.small).lineLimit(1) }
                if names.count > 8 { Text("等 \(names.count) 个").font(DS.small).foregroundStyle(DS.ink3) }
            }
        }
    }
}

private struct SubscriptionCard: View {
    @EnvironmentObject var core: Core
    let source: SubscriptionSource
    let edit: () -> Void
    let rename: () -> Void
    let delete: () -> Void
    @State private var hovering = false

    /// One state, one colour: failure red, attention orange, healthy green.
    private var health: (String, Color) {
        guard let status = source.status else { return ("等待更新", DS.off) }
        if status.lastError != nil { return ("更新失败", DS.fail) }
        if let date = status.expiryDate, date < Date() { return ("已过期", DS.fail) }
        if let fraction = status.usedFraction, fraction >= 1 { return ("流量已用完", DS.fail) }
        if let date = status.expiryDate, date.timeIntervalSinceNow < 7 * 86400 { return ("即将到期", DS.warn) }
        if let fraction = status.usedFraction, fraction > 0.9 { return ("流量即将用完", DS.warn) }
        return ("正常", DS.ok)
    }

    var body: some View {
        let status = source.status
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                IconTile(symbol: "link", on: true, size: 32, tone: health.1 == DS.ok ? DS.accent : health.1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(source.name).font(DS.heading).lineLimit(1)
                        StatusBadge(text: health.0, tone: health.1)
                        if !source.inLibrary {
                            StatusBadge(text: L("仅这份配置"), tone: DS.ink2)
                                .appHelp("这份配置自带的订阅，升级迁移时会移进节点库，之后所有配置共用")
                        }
                    }
                    Text(source.host).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 12)
                Button("编辑", action: edit).glassButton().disabled(source.isLegacy || source.isMissingFromLibrary)
                    .appHelp(source.isLegacy ? "旧式订阅请在配置文本中修改" : "修改地址、过滤条件和更新间隔")
                menu
            }
            // Usage and the three facts read as one strip, so a card stays short and
            // several subscriptions fit on screen.
            HStack(alignment: .center, spacing: 0) {
                trafficTile(status).padding(.trailing, 18)
                detailTiles(status)
            }
            .padding(.vertical, 14).padding(.leading, 16).padding(.trailing, 4)
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            if let skipped = status?.skipped, !skipped.isEmpty {
                SkippedNodesRow(skipped: skipped)
            }
            if let raw = status?.lastError {
                let error = FriendlyError.explain(raw)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(DS.fail)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(error.headline).font(DS.smallStrong)
                        Text([error.hint.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "。.")) }, status?.nodeCount ?? 0 > 0 ? L("当前继续使用上次下载的节点") : nil]
                            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: L("，")))
                            .font(DS.small).foregroundStyle(DS.ink2)
                    }
                    Spacer()
                    Button("复制详情") { copyText(raw) }.inlineLink()
                }
                .padding(10)
                .background(DS.fail.opacity(0.06), in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            }
        }
        .padding(DS.cardPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .glass(highlighted: hovering)
        .animation(DS.spring, value: hovering)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("修改名称…", action: rename).disabled(source.isMissingFromLibrary)
            Button("编辑…", action: edit).disabled(source.isLegacy || source.isMissingFromLibrary)
            Button("复制订阅地址") { copyText(source.url) }
            Button("删除订阅", role: .destructive, action: delete)
        }
    }

    private var menu: some View {
        Menu {
            Button("修改名称…", action: rename).disabled(!core.canChangeProfile || source.isMissingFromLibrary)
            Button("复制订阅地址") { copyText(source.url) }
            Divider()
            Button("删除订阅", role: .destructive, action: delete)
        } label: { Image(systemName: "ellipsis") }
            .roundMenu()
            .actionHelp("更多操作", detail: "修改订阅名称、复制地址或删除订阅")
    }

    private func daysLeft(_ date: Date) -> String {
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: Date()), to: Calendar.current.startOfDay(for: date)).day ?? 0
        return days < 0 ? "已过期 \(-days) 天" : days == 0 ? "今天到期" : "剩余 \(days) 天"
    }

    @ViewBuilder private func detailTiles(_ status: SubscriptionStatus?) -> some View {
        Divider().frame(height: 44)
        tile("到期时间", value: status?.expiryDate.map { $0.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits)) } ?? "未提供",
             note: status?.expiryDate.map(daysLeft) ?? "", tone: expiryTone(status?.expiryDate))
        Divider().frame(height: 44)
        tile("节点", value: status.map { "\($0.nodeCount) 个" } ?? "—", note: source.filter.isEmpty ? "未设置过滤" : "按「\(source.filter)」过滤")
        Divider().frame(height: 44)
        tile("自动更新", value: "每 \(humanInterval(source.intervalSeconds))", note: status?.lastFetchDate.map { "上次 \(SubscriptionFormat.relative($0))" } ?? "尚未下载")
    }

    private func expiryTone(_ date: Date?) -> Color {
        guard let date else { return .primary }
        return date < Date() ? DS.fail : date.timeIntervalSinceNow < 7 * 86400 ? DS.warn : .primary
    }

    private func trafficTile(_ status: SubscriptionStatus?) -> some View {
        let fraction = status?.usedFraction
        // The same scale as account quotas: by what is left, not by what was used.
        let remaining = fraction.map { max(0, min(100, (1 - $0) * 100)) }
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("已用流量").font(DS.caption).foregroundStyle(DS.ink2)
                Spacer(minLength: 8)
                if let total = status?.total, total > 0, let used = status?.used {
                    Text(used >= total ? "已用完" : "剩余 \(SubscriptionFormat.bytes(total - used))")
                        .font(DS.caption.monospacedDigit()).foregroundStyle(used >= total ? DS.fail : DS.ink3).lineLimit(1)
                }
                if let fraction { Text("\(Int((fraction * 100).rounded()))%").font(DS.captionStrong.monospacedDigit()).foregroundStyle(DS.ink) }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(status?.used.map(SubscriptionFormat.bytes) ?? "未提供").font(DS.heading.monospacedDigit()).lineLimit(1).fixedSize()
                if let total = status?.total, total > 0 {
                    Text("/ \(SubscriptionFormat.bytes(total))").font(DS.small.monospacedDigit()).foregroundStyle(DS.ink2).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            if remaining != nil {
                QuotaBar(remaining: remaining, label: L("剩余流量"), fillsUsed: true)
            } else {
                Text("服务商未提供流量信息").font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
            }
        }
        .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
        .appHelp(status?.total == nil ? "服务商未提供完整流量信息" : "")
    }

    private func tile(_ title: String, value: String, note: String, tone: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(DS.caption).foregroundStyle(DS.ink2)
            Text(value).font(DS.labelStrong.monospacedDigit()).foregroundStyle(tone).lineLimit(1).minimumScaleFactor(0.85)
            Text(note.isEmpty ? " " : note).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.tail)
        }
        .appHelp(note)
        .padding(.horizontal, 14)
        .frame(width: 116, alignment: .leading)
    }
}

// MARK: - Sheets

struct SubscriptionIntervalPicker: View {
    @Binding var hours: Int
    static let choices = [1, 3, 6, 12, 24, 72, 168]
    var body: some View {
        SheetPicker(label: "自动更新", selection: $hours,
                    choices: (Self.choices.contains(hours) ? Self.choices : (Self.choices + [hours]).sorted()).map { value in
                        SheetChoice(value: value, title: value % 24 == 0 ? "每 \(value / 24) 天" : "每 \(value) 小时")
                    })
    }
}

private struct SubscriptionEditSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    let source: SubscriptionSource
    @State private var name = ""
    @State private var path = ""
    @State private var url = ""
    @State private var filter = ""
    @State private var userAgent = ""
    @State private var hours = 24
    @State private var error: String?
    @State private var busy = false
    @State private var users: [String] = []

    /// Who else an edit reaches.
    private var sharedDetail: String {
        let others = users.filter { $0 != core.activeProfileName }
        return others.isEmpty
            ? L("订阅库中的订阅，节点过滤只属于这份配置")
            : String(format: L("订阅库中的订阅：地址、User-Agent 和更新间隔的修改对 %@ 也生效；节点过滤只属于这份配置"), others.joined(separator: L("、")))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "link", title: source.name, detail: source.isShared ? sharedDetail : L("修改后会立即重新下载订阅"))
            if !source.isShared { SheetField(label: "订阅名称", prompt: "例如 工作、旅行", text: $name) }
            SheetField(label: "订阅地址", prompt: "https://…", text: $url)
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "节点过滤（正则，可选）", prompt: "例如 香港|HK", text: $filter)
                SubscriptionIntervalPicker(hours: $hours)
            }
            SheetField(label: "User-Agent（可选）", prompt: "留空使用默认值", text: $userAgent)
            SheetFooter(error: error, primary: busy ? "正在保存…" : "保存", enabled: !busy && !url.isEmpty, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = source.isShared
                        ? await core.editLibrarySubscription(source, url: url, filter: filter, userAgent: userAgent, intervalHours: hours, expectedPath: path)
                        : await core.editSubscription(source, url: url, filter: filter, userAgent: userAgent, intervalHours: hours, name: name, expectedPath: path)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(28).fittedSheet(width: 600).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear {
            users = core.libraryUsers(of: source.name)
            name = source.name
            path = core.configPath
            url = source.url; filter = source.filter; userAgent = source.userAgent
            hours = max(1, source.intervalSeconds / 3600)
        }
    }
}

private struct SubscriptionRenameSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    let source: SubscriptionSource
    @State private var name = ""
    @State private var path = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "pencil", title: "修改订阅名称", detail: source.isShared ? L("订阅库中的订阅：同步更新所有使用它的配置里的引用和节点选择") : L("同步更新策略组和规则中的引用，订阅地址保持不变"))
            SheetField(label: "订阅名称", prompt: source.name, text: $name)
            SheetFooter(error: error, primary: busy ? "正在保存…" : "保存名称", enabled: !busy && !name.isEmpty && name != source.name,
                        cancel: { dismiss() }) {
                busy = true
                Task {
                    error = source.isShared
                        ? await core.renameLibrarySubscription(source.name, to: name)
                        : await core.renameSubscription(source, to: name, expectedPath: path)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }.padding(28).fittedSheet(width: 540).disabled(busy).interactiveDismissDisabled(busy)
            .onAppear { name = source.name; path = core.configPath }
    }
}

extension Core {
    func renameSubscription(_ source: SubscriptionSource, to name: String, expectedPath: String? = nil) async -> String? {
        await editSubscription(source, url: source.url, filter: source.filter, userAgent: source.userAgent,
                               intervalHours: max(1, source.intervalSeconds / 3600), name: name, expectedPath: expectedPath)
    }

    /// Edit the source and all namespace references as one validated config save.
    func editSubscription(_ source: SubscriptionSource, url: String, filter: String, userAgent: String, intervalHours: Int, name: String? = nil, expectedPath: String? = nil) async -> String? {
        guard canChangeProfile else { return "内核正在应用配置，请稍后再试" }
        guard expectedPath == nil || expectedPath == configPath else { return "当前配置已切换，请关闭表单并重新打开" }
        let url = url.trimmingCharacters(in: .whitespaces)
        let filter = filter.trimmingCharacters(in: .whitespaces)
        let userAgent = userAgent.trimmingCharacters(in: .whitespaces)
        guard Self.isSubscriptionURL(url) else { return "订阅地址需要以 http://、https:// 或 file:// 开头" }
        guard ![url, filter, userAgent].contains(where: { $0.contains(where: { "\r\n\"".contains($0) }) }) else {
            return "地址、过滤规则和 User-Agent 不能包含换行或双引号"
        }
        if !filter.isEmpty, (try? NSRegularExpression(pattern: filter)) == nil { return "节点过滤不是有效的正则表达式" }
        let text = readConfig()
        let path = configPath
        let name = name ?? source.name
        do {
            let section = source.isLegacy ? "Proxy Group" : "Subscription"
            guard let current = SubscriptionSource.all(in: text, statuses: []).first(where: { $0.name == source.name }),
                  current.url == source.url, current.filter == source.filter, current.userAgent == source.userAgent,
                  current.intervalSeconds == source.intervalSeconds,
                  let line = ConfigText.lines(of: section, in: text).first(where: { $0.split(separator: "=", maxSplits: 1).first.map { StructuredConfig.trim(String($0)) } == source.name }),
                  let equal = line.firstIndex(of: "="),
                  var definition = StructuredConfig.Group(line: source.isLegacy ? line : "\(source.name) = select," + line[line.index(after: equal)...]) else {
                return "订阅已被修改，请关闭表单并重新打开"
            }
            if url != source.url { definition.setParameter("policy-path", to: "\"\(url)\"") }
            if filter != source.filter { definition.setParameter("policy-regex-filter", to: filter.isEmpty ? "" : "\"\(filter)\"") }
            if userAgent != source.userAgent { definition.setParameter("user-agent", to: userAgent.isEmpty ? "" : "\"\(userAgent)\"") }
            if intervalHours != max(1, source.intervalSeconds / 3600) { definition.setParameter("update-interval", to: String(max(1, intervalHours) * 3600)) }
            let replacement = source.isLegacy ? definition.serialised : "\(source.name) = " + definition.parameters.joined(separator: ", ")
            let settings = ConfigText.replace(source.name, in: section, with: replacement, of: text)!
            let updated = try SubscriptionChanges.rename(source.name, to: name, in: settings)
            let selected = groups.filter(\.isSelectable).map { ($0.group, $0.selected) }
            let renameOnly = name != source.name && url == source.url && filter == source.filter && userAgent == source.userAgent && intervalHours == max(1, source.intervalSeconds / 3600)
            let saveError = renameOnly
                ? await saveSubscriptionRename(from: source.name, to: name, expected: text)
                : await saveConfig(updated, expected: text)
            if let error = saveError { return Core.explain(error, as: "订阅没有保存") }
            guard configPath == path else { return "当前配置已切换，请检查订阅名称" }
            if name != source.name {
                renameSubscriptionTraffic(from: source.name, to: name)
                let map = { (value: String) in SubscriptionChanges.reference(value, from: source.name, to: name, legacy: source.isLegacy) }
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
            Task { await loadNodeCatalog() }
            return nil
        } catch {
            if readConfig() != text { return "订阅已保存，但部分选择未能恢复\n\(error.localizedDescription)" }
            return error.localizedDescription
        }
    }
}

extension Core {
    /// Moves a profile's own subscription into the library and refers to it from here.
    /// When the library already has the address under another name, the subscription is
    /// renamed to that name first (references and saved choices follow).
    func moveSubscriptionToLibrary(_ source: SubscriptionSource) async -> String? {
        guard canChangeProfile else { return "内核正在应用配置，请稍后再试" }
        guard !source.isShared, !source.isLegacy else { return "这个订阅不能移到订阅库" }
        let library = subscriptionLibrary
        let libraryText = library.read()
        var entryName = source.name
        if let existing = SubscriptionLibrary.entry(for: source.url, userAgent: source.userAgent, in: libraryText) {
            entryName = existing.name
        } else if SubscriptionLibrary.entries(in: libraryText).contains(where: { $0.name == source.name }) {
            return "订阅库里已有名为「\(source.name)」的其他订阅，请先修改这个订阅的名称"
        }
        if entryName != source.name {
            if let error = await renameSubscription(source, to: entryName) { return error }
        }
        let added = SubscriptionLibrary.adding(name: entryName, url: source.url, userAgent: source.userAgent, intervalSeconds: source.intervalSeconds, to: libraryText)
        let text = readConfig()
        guard let updated = SubscriptionLibrary.referencing(entryName, as: entryName, filter: source.filter, in: text) else { return "配置里找不到「\(entryName)」" }
        if added.text != libraryText {
            do { try library.write(added.text) } catch { return "订阅库无法保存：\(error.localizedDescription)" }
        }
        return Core.explain(await saveConfig(updated, expected: text), as: "订阅没有移到订阅库，配置没有改动")
    }

    /// Edits a library entry (address, User-Agent, interval; for every profile that uses it)
    /// and this profile's own filter, then reloads.
    func editLibrarySubscription(_ source: SubscriptionSource, url: String, filter: String, userAgent: String, intervalHours: Int, expectedPath: String? = nil) async -> String? {
        guard canChangeProfile else { return "内核正在应用配置，请稍后再试" }
        guard expectedPath == nil || expectedPath == configPath else { return "当前配置已切换，请关闭表单并重新打开" }
        let url = url.trimmingCharacters(in: .whitespaces)
        let filter = filter.trimmingCharacters(in: .whitespaces)
        let userAgent = userAgent.trimmingCharacters(in: .whitespaces)
        guard Self.isSubscriptionURL(url) else { return "订阅地址需要以 http://、https:// 或 file:// 开头" }
        guard ![url, filter, userAgent].contains(where: { $0.contains(where: { "\r\n\"".contains($0) }) }) else {
            return "地址、过滤规则和 User-Agent 不能包含换行或双引号"
        }
        if !filter.isEmpty, (try? NSRegularExpression(pattern: filter)) == nil { return "节点过滤不是有效的正则表达式" }
        let library = subscriptionLibrary
        let libraryText = library.read()
        guard let entry = SubscriptionLibrary.entries(in: libraryText).first(where: { $0.name == source.name }) else { return "订阅库中没有「\(source.name)」" }
        if let other = SubscriptionLibrary.entry(for: url, userAgent: userAgent, in: libraryText), other.name != entry.name {
            return "订阅库里的「\(other.name)」已经使用这个地址"
        }
        let line = SubscriptionLibrary.entryLine(name: entry.name, url: url, filter: entry.filter, userAgent: userAgent, intervalSeconds: max(1, intervalHours) * 3600)
        let updatedLibrary = ConfigText.replace(entry.name, in: "Subscription", with: line, of: libraryText) ?? libraryText
        let text = readConfig()
        let localFilter = filter == entry.filter ? "" : filter
        let updated = SubscriptionLibrary.referencing(source.name, as: source.name, filter: localFilter, in: text) ?? text
        if updatedLibrary != libraryText {
            do { try library.write(updatedLibrary) } catch { return "订阅库无法保存：\(error.localizedDescription)" }
        }
        if updated != text {
            return Core.explain(await saveConfig(updated, expected: text), as: "订阅没有保存")
        }
        if state == .running { reload() }
        Task { await loadNodeCatalog(force: true) }
        return nil
    }
}

extension ConfigText {
    /// Replaces the `name = …` line of `[section]` in place, leaving references alone.
    static func replace(_ name: String, in section: String, with line: String, of text: String) -> String? {
        var current = ""
        var found = false
        let lines = text.components(separatedBy: "\n").map { raw -> String in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") { current = String(trimmed.dropFirst().dropLast()); return raw }
            guard !found, current == section, !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "="),
                  trimmed[..<eq].trimmingCharacters(in: .whitespaces) == name else { return raw }
            found = true
            return line
        }
        return found ? lines.joined(separator: "\n") : nil
    }
}

/// One line of orientation at the top of a page: what this page is for and where to go next.
struct GuideStrip: View {
    let icon: String
    let text: String
    var action: (String, () -> Void)? = nil
    var body: some View {
        // A hint, not an alert: grey text on the faintest well, no colour and no edge.
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(DS.ink3)
            Text(text).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let action { Button(action.0, action: action.1).inlineLink() }
        }
        .padding(.vertical, 10).padding(.horizontal, 14)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
    }
}

/// Entries in a subscription that Sluice cannot use: a count with the reasons, and the
/// names on request. They are left out of every group, so the user knows why a node they
/// see in another client is missing here.
private struct SkippedNodesRow: View {
    let skipped: [SkippedNode]
    @State private var expanded = false

    private var reasons: [(String, Int)] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for node in skipped {
            let text = node.explanation
            if counts[text] == nil { order.append(text) }
            counts[text, default: 0] += 1
        }
        return order.map { ($0, counts[$0]!) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(DS.warn)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(skipped.count) 个节点无法使用，已跳过").font(DS.smallStrong)
                    Text(reasons.map { String(format: L("%@（%lld 个）"), $0.0, $0.1) }.joined(separator: L("；")))
                        .font(DS.small).foregroundStyle(DS.ink2)
                }
                Spacer()
                Button(expanded ? "收起" : "查看节点") { withAnimation(DS.spring) { expanded.toggle() } }.inlineLink()
                Button("复制详情") { copyText(skipped.map { "\($0.name): \($0.reason)" }.joined(separator: "\n")) }.inlineLink()
            }
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(skipped.enumerated()), id: \.offset) { _, node in
                        HStack(spacing: 8) {
                            Text(node.name).font(DS.small).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 12)
                            Text(node.explanation).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1)
                        }
                    }
                }
                .padding(.leading, 24)
            }
        }
        .padding(10)
        .background(DS.warn.opacity(0.06), in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .appHelp("订阅里这些节点使用了 Sluice 暂不支持的协议或参数，不会出现在策略组里。Sluice 只统计协议和参数名称，用来决定先支持哪些")
    }
}

/// An item for `.sheet(item:)`.
struct IdentifiedItem: Identifiable {
    let item: NodeLibrary.Item
    var id: String { item.kind + item.name }
}

/// Editing a library subscription's source for every profile that uses it.
private struct LibrarySubscriptionEditSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    let source: SubscriptionSource
    @State private var url = ""
    @State private var exclude = ""
    @State private var userAgent = ""
    @State private var hours = 24
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "link", title: source.name, detail: "节点库里的订阅，修改对所有配置生效，保存后重新下载")
            SheetField(label: "订阅地址", prompt: "https://…", text: $url)
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "排除节点（正则，可选）", prompt: "例如 到期|官网|倍率", text: $exclude)
                SubscriptionIntervalPicker(hours: $hours)
            }
            SheetField(label: "User-Agent（可选）", prompt: "留空使用默认值", text: $userAgent)
            SheetFooter(error: error, primary: busy ? "正在保存…" : "保存", enabled: !busy && !url.isEmpty && core.canChangeProfile, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.editLibrarySubscription(source.name, url: url, exclude: exclude, userAgent: userAgent, intervalHours: hours)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(28).fittedSheet(width: 600).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear {
            url = source.url; userAgent = source.userAgent; hours = max(1, source.intervalSeconds / 3600)
            exclude = ConfigText.lines(of: "Subscription", in: core.nodeLibrary.read())
                .first { $0.split(separator: "=", maxSplits: 1).first.map { StructuredConfig.trim(String($0)) } == source.name }
                .flatMap { line in StructuredConfig.Group(line: "\(source.name) = select, " + (line.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""))?.parameter("policy-regex-exclude") }?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"")) ?? ""
        }
    }
}
