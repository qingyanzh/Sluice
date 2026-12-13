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

/// How a subscription is doing, the one judgement every page reads (design-system.md 4.8, 6.4,
/// 6.9 同源: the nodes page's row and inspector, the subscription card, the activity page's card
/// and attention lines, the status menu): an update failure or a plan run out or expired is a
/// problem, a failure with the last nodes still in use, a plan with less than 20% left (`lowRemaining`), ending
/// within 7 days or a filter that leaves no node needs attention.
struct SubscriptionHealth: Equatable {
    enum Kind: Equatable {
        case waiting, updateIncomplete, noNodes, filteredEmpty, noUsableNodes, expired, depleted, expiring, nearlyDepleted, ok
    }
    let kind: Kind
    let word: String
    let verdict: Verdict

    /// The node count is the core's (`SubscriptionStatus.nodeCount`: the nodes the subscription
    /// yields after its own filter, `src/subscription.rs`), never a page's rows: a catalog not
    /// read yet is not a filter that left nothing (nodes page, 2026-12-11).
    init(_ status: SubscriptionStatus?, now: Date = Date()) {
        guard let status else { self.init(.waiting); return }
        let expiry = Self.expiry(status.expiryDate, now: now)
        let quota = Self.quota(status)
        // A failed update with the last fetched nodes still in use is attention; with nothing
        // fetched yet it is a problem (the rule sets page's words and colours, 6.4; 12-12).
        if status.lastError != nil {
            self.init(status.lastFetchDate != nil || status.nodeCount > 0 ? .updateIncomplete : .noNodes)
        }
        // Fetched and empty: the source's own filter left none, or there was nothing usable (an
        // empty file, or every entry one the core cannot use, `skipped`; src/subscription.rs).
        else if status.nodeCount == 0, status.lastFetchDate != nil { self.init(status.filtered ? .filteredEmpty : .noUsableNodes) }
        else if expiry == .problem { self.init(.expired) }
        else if quota == .problem { self.init(.depleted) }
        // Ending soon says how soon (“1 天后到期”), on the nodes row and the menu alike (VM round 13).
        else if expiry == .attention, let date = status.expiryDate { self.init(.expiring, word: Self.expiryNote(date, now: now)) }
        else if quota == .attention { self.init(.nearlyDepleted) }
        else { self.init(.ok) }
    }

    private init(_ kind: Kind, word: String? = nil) {
        self.kind = kind
        let (fixed, verdict): (String, Verdict) = switch kind {
        case .waiting: (L("等待更新"), .neutral)
        case .updateIncomplete: (L("更新未完成"), .attention)
        case .noNodes: (L("尚无可用节点"), .problem)
        case .filteredEmpty: (L("筛选后无节点"), .attention)
        case .noUsableNodes: (L("无可用节点"), .attention)
        case .expired: (L("已过期"), .problem)
        case .depleted: (L("流量已用完"), .problem)
        case .expiring: (L("即将到期"), .attention)
        case .nearlyDepleted: (L("流量即将用完"), .attention)
        case .ok: (L("正常"), .ok)
        }
        self.word = word ?? fixed
        self.verdict = verdict
    }

    /// How urgent, for lists that show the first few (the activity page's card): problems before
    /// attention, and within them the kinds in this order; the rest last.
    var urgency: Int {
        let order: [Kind] = [.noNodes, .expired, .depleted, .updateIncomplete, .expiring, .nearlyDepleted, .filteredEmpty, .noUsableNodes, .waiting, .ok]
        return order.firstIndex(of: kind) ?? order.count
    }

    /// `statuses` most urgent first (`urgency`); then the nearer expiry, then the more used.
    static func byUrgency(_ statuses: [SubscriptionStatus], now: Date = Date()) -> [SubscriptionStatus] {
        statuses.map { ($0, SubscriptionHealth($0, now: now).urgency) }.sorted { a, b in
            if a.1 != b.1 { return a.1 < b.1 }
            let (da, db) = (a.0.expiryDate ?? .distantFuture, b.0.expiryDate ?? .distantFuture)
            if da != db { return da < db }
            return (a.0.usedFraction ?? 0) > (b.0.usedFraction ?? 0)
        }.map(\.0)
    }

    /// The summary's expiry, nil where the health word already says it (`expiring`).
    static func expiryPart(_ status: SubscriptionStatus?, now: Date = Date()) -> String? {
        guard let status, let date = status.expiryDate, SubscriptionHealth(status, now: now).kind != .expiring else { return nil }
        return expiryText(date, now: now)
    }

    /// The expiry in one phrase: near or past, how near (`expiryNote`); otherwise the day.
    static func expiryText(_ date: Date, now: Date = Date()) -> String {
        expiry(date, now: now) != nil ? expiryNote(date, now: now) : String(format: L("%@到期"), DisplayFormat.date(date, now: now))
    }

    /// A subscription in one line, as the nodes row and the status menu write it: “28 个节点 ·
    /// 已用 223 GB / 378 GB · 剩余 40% · 12月28日到期”. The expiry is left out where the health
    /// word already says it (`expiring`). `nodes` stands in for the count without a status.
    static func summary(_ status: SubscriptionStatus?, nodes: Int? = nil, expiry: Bool = true, now: Date = Date()) -> String {
        summaryParts(status, nodes: nodes, expiry: expiry, now: now).joined(separator: " · ")
    }

    /// `summary`'s pieces, each whole (“28 个节点”, never “28”): a row that runs out of room drops
    /// a piece, it does not cut one.
    static func summaryParts(_ status: SubscriptionStatus?, nodes: Int? = nil, expiry: Bool = true, now: Date = Date()) -> [String] {
        var parts: [String] = []
        if let count = status?.nodeCount ?? nodes { parts.append(Localization.count("%lld 个节点", count)) }
        if let status {
            if let usage = status.usageText { parts.append(usage) }
            if status.usedFraction != nil { parts.append(String(format: L("剩余 %@"), status.remainingPercent)) }
            if expiry, let text = expiryPart(status, now: now) { parts.append(text) }
        }
        return parts
    }

    /// The expiry date alone, judged by the same lines: past is a problem, within 7 days needs
    /// attention, nil when it is fine or not given. The card's expiry figure reads this.
    static func expiry(_ date: Date?, now: Date = Date()) -> Verdict? {
        guard let date else { return nil }
        if date < now { return .problem }
        return date.timeIntervalSince(now) < 7 * 86400 ? .attention : nil
    }

    /// The one quota line (user, 2026-12-13: “统一用 20%，健康也按剩余 20% 提醒”): below this share
    /// left a quota needs attention and every bar, ring and “剩余 x%” turns red (`DS.quotaTint`
    /// and `DS.quotaLow` read it). Accounts and subscriptions alike.
    static let lowRemaining = 0.20
    /// Less than `lowRemaining` is left.
    static func isLow(remaining fraction: Double) -> Bool { fraction < lowRemaining - 1e-9 }

    /// The plan's use alone: used up is a problem, less than 20% left needs attention
    /// (`lowRemaining`), nil when it is fine or not reported.
    static func quota(_ status: SubscriptionStatus) -> Verdict? {
        guard let used = status.usedFraction else { return nil }
        return used >= 1 ? .problem : isLow(remaining: 1 - used) ? .attention : nil
    }

    /// Calendar days from today to the expiry day: 0 on the day, negative once past. Every page
    /// counts days this way (the card, the activity page, the details sheet).
    static func daysLeft(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    }

    /// “31 天后到期”, “今天到期”, “已过期 2 天”.
    static func expiryNote(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let days = daysLeft(date, now: now, calendar: calendar)
        // One day has its own words (“1 day”, not “1 days”).
        return days == -1 ? L("已过期 1 天") : days < 0 ? String(format: L("已过期 %@ 天"), DisplayFormat.count(-days))
            : days == 0 ? L("今天到期") : days == 1 ? L("1 天后到期") : String(format: L("%@ 天后到期"), DisplayFormat.count(days))
    }

    /// The activity page's attention line for a subscription, nil unless it needs attention the
    /// core does not report itself (an update failure, a plan run out or expired are its problems).
    static func attentionLine(_ status: SubscriptionStatus, now: Date = Date()) -> String? {
        let name = subscriptionShortLabel(status.group)
        switch SubscriptionHealth(status, now: now).kind {
        case .expiring:
            guard let date = status.expiryDate else { return nil }
            let days = daysLeft(date, now: now)
            return days <= 0 ? String(format: L("订阅“%@”今天到期"), name)
                : days == 1 ? String(format: L("订阅“%@”1 天后到期"), name) : String(format: L("订阅“%@”%d 天后到期"), name, days)
        case .nearlyDepleted:
            return String(format: L("订阅“%@”已用 %@"), name, status.usedPercent)
        case .filteredEmpty:
            return String(format: L("订阅“%@”筛选后无节点"), name)
        case .noUsableNodes:
            return status.skipped.isEmpty ? String(format: L("订阅“%@”无可用节点"), name)
                : String(format: L("订阅“%@”无可用节点，%@ 个节点不受支持"), name, DisplayFormat.count(status.skipped.count))
        default:
            return nil
        }
    }
}

extension SubscriptionStatus {
    /// A Sluice template (`sluice:` URL): rules, not a subscription; no page lists it as one.
    var isTemplate: Bool { url.hasPrefix("sluice:") }
    /// 0…1 of the plan left, when the provider reports a total.
    var remainingFraction: Double? { usedFraction.map { max(0, 1 - $0) } }
    /// “93%”: used rounds up, so it never reads 100% before it is (`DisplayFormat.percent`).
    var usedPercent: String { DisplayFormat.percent(usedFraction, rounding: .up) }
    /// “7%”: what is left rounds down.
    var remainingPercent: String { DisplayFormat.percent(remainingFraction, rounding: .down) }
    /// “已用 208 GB / 352 GB”, “已用 208 GB” without a total; nil when nothing is reported.
    var usageText: String? {
        guard let used else { return nil }
        if let total, total > 0 { return String(format: L("已用 %@ / %@"), DisplayFormat.bytes(unsigned: used), DisplayFormat.bytes(unsigned: total)) }
        return String(format: L("已用 %@"), DisplayFormat.bytes(unsigned: used))
    }
}

/// A `[Subscription]` line joined with its fetch status.
struct SubscriptionSource: Identifiable {
    let name: String
    let url: String
    let filter: String
    let userAgent: String
    let intervalSeconds: Int
    /// `policy-regex-exclude` (the node library's subscriptions write their filter here).
    var exclude = ""
    /// In the node library: every profile's, edited there.
    var inLibrary = false
    var status: SubscriptionStatus?
    var id: String { name }
    var host: String { URL(string: url)?.host ?? "本地文件" }
    /// A Sluice template: rules, not a subscription (`SubscriptionStatus.isTemplate`).
    var isTemplate: Bool { url.hasPrefix("sluice:") }
    /// It filters its nodes, so “筛选后无节点” can be true of it.
    var hasFilter: Bool { !filter.isEmpty || !exclude.isEmpty }

    /// The names of the sources that filter their nodes, in the node library and the profile.
    static func filtered(library: String, profile: String) -> Set<String> {
        Set((NodeLibrary.contents(of: library).subscriptions + all(in: profile, statuses: [])).filter(\.hasFilter).map(\.name))
    }

    static func intervalSeconds(hours: Int) -> Int {
        min(max(1, hours), Int.max / 3600) * 3600
    }

    /// Every source in the config, in file order.
    static func all(in text: String, statuses: [SubscriptionStatus]) -> [SubscriptionSource] {
        return ConfigText.lines(of: "Subscription", in: text).compactMap(parse).map { source in
            var source = source
            source.status = statuses.first { $0.group == source.name }
            return source
        }
    }

    private static func parse(_ line: String) -> SubscriptionSource? {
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
                                  intervalSeconds: Int(values["update-interval"] ?? "") ?? 86400,
                                  exclude: values["policy-regex-exclude"] ?? "")
    }
}

/// A subscription's figures, written by `DisplayFormat` (design-system.md 6.7).
enum SubscriptionFormat {
    /// Bytes, 1024 to the unit, as lists write them: a 100 GB plan reads "100 GB".
    static func bytes(_ value: UInt64) -> String {
        DisplayFormat.bytes(unsigned: value)
    }

    /// "12月1日 · 剩余 31 天" (`SubscriptionHealth.expiryNote`).
    static func expiry(_ date: Date, now: Date = Date()) -> String {
        DisplayFormat.date(date, now: now) + " · " + SubscriptionHealth.expiryNote(date, now: now)
    }

    /// A moment in the past (last updated): "14:58" today, "昨天 14:58", then the day and time.
    /// Never a ticking "3 分钟前" (design-system.md 6.7).
    static func relative(_ date: Date) -> String {
        DisplayFormat.moment(date)
    }
}

// MARK: - Page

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
                    Label(core.updatingSubscriptions ? "正在更新…" : "全部更新", systemImage: "arrow.triangle.2.circlepath")
                }.adaptiveAction(core.updatingSubscriptions ? "正在更新…" : "全部更新", help: "更新所有订阅，下载失败时保留旧节点").disabled(sources.isEmpty || core.updatingSubscriptions || !core.canChangeProfile)
                Button { adding = true } label: { Label("添加订阅", systemImage: "plus") }.glassButton(prominent: true).adaptiveAction("添加订阅", help: "添加订阅地址以批量导入节点")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: DS.gap) {
                    if let error { ErrorText(raw: error).transition(.reveal) }
                    ForEach(core.subscriptionNotices) { notice in
                        SubscriptionNoticeBanner(notice: notice) { withAnimation(DS.spring) { core.dismissSubscriptionNotice(notice) } }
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
                .animation(DS.spring, value: core.subscriptionNotices)
                .animation(DS.spring, value: sources.count)
            }
            .overlay {
                if sources.isEmpty {
                    EmptyState(icon: "link.badge.plus", title: "暂无订阅", detail: "订阅仅导入节点及流量和到期信息",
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
            Task { error = await core.removeEntry(source.name, isSubscription: true); refresh() }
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
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "bell.badge").foregroundStyle(DS.ink2)
                Text("「\(notice.source)」已更新：\(notice.summary)").font(DS.bodyStrong)
                Text(SubscriptionFormat.relative(Date(timeIntervalSince1970: TimeInterval(notice.change.at))))
                    .font(DS.footnote).foregroundStyle(DS.ink3)
                Spacer(minLength: 8)
                Button(expanded ? "收起" : "查看变动") { withAnimation(DS.spring) { expanded.toggle() } }
                    .inlineLink()
                Button(action: dismiss) { Image(systemName: "xmark").font(DS.footnote).fontWeight(.bold) }.buttonStyle(.borderless).foregroundStyle(DS.ink3).actionHelp("关闭提示", detail: "关闭本条订阅更新提示")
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
    /// judge: secondary ink (design-system.md 6.4).
    @ViewBuilder private func changeList(_ title: String, _ names: [String]) -> some View {
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(title) \(names.count)").font(DS.footnote).foregroundStyle(DS.ink2)
                ForEach(names.prefix(8), id: \.self) { Text($0).font(DS.body).lineLimit(1) }
                if names.count > 8 { Text("等 \(names.count) 个").font(DS.body).foregroundStyle(DS.ink3) }
            }
        }
    }
}

private struct SubscriptionCard: View {
    @Environment(Core.self) var core
    @PrivacySetting private var privacy
    let source: SubscriptionSource
    let edit: () -> Void
    let rename: () -> Void
    let delete: () -> Void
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
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(notice.level.verdict.color)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(notice.title).font(DS.bodyStrong)
                        if let reason = notice.reason { Text(reason).font(DS.body).foregroundStyle(DS.ink2) }
                    }
                    Spacer()
                    Button("拷贝详情") { copyText(raw) }.inlineLink()
                }
                .padding(12)
                // A failed update is the subscription's problem (`SubscriptionHealth`).
                .background(SubscriptionHealth(status).verdict.color.opacity(0.06), in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            }
        }
        .padding(DS.cardPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .glass(highlighted: hovering)
        .animation(DS.highlight, value: hovering)
        .onHover { hovering = $0 }
        .contextMenu { ContextCommands(Self.menuEntries, commands) }
    }

    static let menuEntries: [CommandEntry] = [.command(.rename), .command(.edit), .command(.copyAddress), .separator, .command(.delete)]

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
        Menu { PullDownCommands([.command(.rename), .command(.copyAddress), .separator, .command(.delete)], commands) } label: { Image(systemName: "ellipsis") }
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
        let remaining = status?.remainingFraction.map { $0 * 100 }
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
                Text("服务商未提供流量信息").font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1)
            }
        }
        .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
        .appHelp(status?.total == nil ? "服务商未提供完整流量信息" : "")
    }

    private func tile(_ title: String, value: String, note: String, tone: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(DS.footnote).foregroundStyle(DS.ink2)
            Text(value).font(DS.bodyStrong.monospacedDigit()).foregroundStyle(tone).lineLimit(1).minimumScaleFactor(0.85)
            Text(note.isEmpty ? " " : note).font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.tail)
        }
        .appHelp(note)
        .padding(.horizontal, 12)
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
    @Environment(Core.self) var core
    @PrivacySetting private var privacy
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
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "link", title: source.name, detail: L("修改后会立即重新下载订阅"))
            SheetField(label: "订阅名称", prompt: "例如 工作、旅行", text: $name)
            SheetField(label: "订阅地址", prompt: "https://…", text: $url, secure: privacy.isHidden(.subscription))
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "节点过滤（正则，可选）", prompt: "例如 香港|HK", text: $filter)
                SubscriptionIntervalPicker(hours: $hours)
            }
            SheetField(label: "User-Agent（可选）", prompt: "留空使用默认值", text: $userAgent)
            SheetFooter(error: error, primary: busy ? "正在保存…" : "保存", enabled: !busy && !url.isEmpty, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.editSubscription(source, url: url, filter: filter, userAgent: userAgent, intervalHours: hours, name: name, expectedPath: path)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .fittedSheet(width: 600).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear {
            name = source.name
            path = core.configPath
            url = source.url; filter = source.filter; userAgent = source.userAgent
            hours = max(1, source.intervalSeconds / 3600)
        }
    }
}

private struct SubscriptionRenameSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    let source: SubscriptionSource
    @State private var name = ""
    @State private var path = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "pencil", title: "修改订阅名称", detail: L("同步更新策略组和规则中的引用，订阅地址保持不变"))
            SheetField(label: "订阅名称", prompt: source.name, text: $name)
            SheetFooter(error: error, primary: busy ? "正在保存…" : "保存名称", enabled: !busy && !name.isEmpty && name != source.name,
                        cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.renameSubscription(source, to: name, expectedPath: path)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }.fittedSheet(width: 540).disabled(busy).interactiveDismissDisabled(busy)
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
            Task { await loadNodeCatalog() }
            return nil
        } catch {
            if readConfig() != text { return "订阅已保存，但部分选择未能恢复\n\(error.localizedDescription)" }
            return error.localizedDescription
        }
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
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(DS.ink3)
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
                Image(systemName: leftOut.isEmpty ? "info.circle.fill" : "exclamationmark.circle.fill")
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
                Button(expanded ? "收起" : "查看节点") { withAnimation(DS.spring) { expanded.toggle() } }.inlineLink()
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
        // A neutral wash whatever the verdict: attention colours a symbol, never a row
        // (design-system.md 6.4).
        .background(DS.ink3.opacity(0.06), in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .appHelp("Sluice 未完全识别以下节点：mihomo 同样不使用的参数和仅影响性能的参数已忽略，节点可正常使用；协议或参数不受支持的节点不会出现在策略组中。Sluice 仅统计协议和参数名称，用于确定支持优先级")
    }
}

/// An item for `.sheet(item:)`.
struct IdentifiedItem: Identifiable {
    let item: NodeLibrary.Item
    var id: String { item.kind + item.name }
}

/// Editing a library subscription's source for every profile that uses it.
struct LibrarySubscriptionEditSheet: View {
    @Environment(Core.self) var core
    @PrivacySetting private var privacy
    @Environment(\.dismiss) private var dismiss
    let source: SubscriptionSource
    @State private var url = ""
    @State private var exclude = ""
    @State private var userAgent = ""
    @State private var hours = 24
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "link", title: source.name, detail: "节点库中的订阅，修改对所有配置生效，保存后重新下载")
            SheetField(label: "订阅地址", prompt: "https://…", text: $url, secure: privacy.isHidden(.subscription))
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
        .fittedSheet(width: 600).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear {
            url = source.url; userAgent = source.userAgent; hours = max(1, source.intervalSeconds / 3600)
            exclude = ConfigText.lines(of: "Subscription", in: core.nodeLibrary.read())
                .first { $0.split(separator: "=", maxSplits: 1).first.map { StructuredConfig.trim(String($0)) } == source.name }
                .flatMap { line in StructuredConfig.Group(line: "\(source.name) = select, " + (line.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""))?.parameter("policy-regex-exclude") }?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"")) ?? ""
        }
    }
}


private extension View {
    func withSubscriptionSheets(_ view: SubscriptionsView) -> some View { view.sheets(self) }
}
