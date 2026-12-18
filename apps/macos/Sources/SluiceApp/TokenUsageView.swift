import Charts
import SwiftUI
import SluiceCodexShared
import SluiceMenuKit

/// The token logs, read in the background: once in full, then only what was appended.
@MainActor
final class TokenUsageStore: ObservableObject {
    /// The app's store. A variable only so the real-window review render can give it fixed
    /// events (it read this Mac's logs and showed "正在读取会话记录…").
    static var shared = TokenUsageStore()

    @Published private(set) var events: [TokenTool: [TokenEvent]] = [:]
    @Published private(set) var loading = false
    @Published private(set) var updatedAt: Date?
    /// What `refresh` reads: the logs and the ledger, or fixed events.
    private let scan: () async -> [TokenTool: [TokenEvent]]
    /// The time the numbers are reckoned from ("today", the last 7 days, the chart's last
    /// column). Every view of this store takes it from here, so a fixed clock fixes them all.
    let now: () -> Date

    init(scanner: TokenLogScanner = .standard(), now: @escaping () -> Date = Date.init) {
        scan = { await scanner.scan() }
        self.now = now
    }

    /// Fixed usage at a fixed time, for snapshot tests: nothing on this Mac is read.
    init(events: [TokenTool: [TokenEvent]], now: Date) {
        scan = { events }
        self.now = { now }
    }

    init(scan: @escaping () async -> [TokenTool: [TokenEvent]], now: @escaping () -> Date = Date.init) {
        self.scan = scan
        self.now = now
    }

    func refresh() async {
        guard !loading, !Task.isCancelled else { return }
        loading = true
        defer { loading = false }
        let found = await scan()
        guard !Task.isCancelled else { return }
        if found != events { events = found; derivedValues = [:] }
        updatedAt = now()
    }

    /// Reports and totals made from `events`, kept until the events change or a new day starts.
    /// Pages redraw for many reasons (a menu choice, a hover, a quota reading): none of them
    /// should regroup every event. `key` names whatever else the result depends on, such as the
    /// saved accounts that events are attributed to.
    private var derivedValues: [String: Any] = [:]
    private var derivedDay: Date?
    func derived<T>(_ key: String, make: () -> T) -> T {
        let day = Calendar.current.startOfDay(for: now())
        if derivedDay != day { derivedValues = [:]; derivedDay = day }
        if let value = derivedValues[key] as? T { return value }
        let value = make()
        if derivedValues.count >= 64 { derivedValues = [:] }
        derivedValues[key] = value
        return value
    }

    /// `TokenReport.make` over this tool's events, made once per change of the events or `key`.
    func report(_ tool: TokenTool, key: String, account: (TokenEvent) -> String?) -> TokenReport {
        derived("report|\(tool)|\(key)") { TokenReport.make(events[tool] ?? [], tool: tool, now: now(), account: account) }
    }

    /// `weekTotal`, made once per change of the events or `key` (which must name what `matches` picks).
    func weekTotal(_ tool: TokenTool, key: String, matching matches: (TokenEvent) -> Bool) -> Int {
        derived("week|\(tool)|\(key)") { weekTotal(tool, matching: matches) }
    }

    /// Re-reads every minute while a page shows the numbers (`every` longer for the
    /// background record).
    func keepFresh(every interval: Duration = .seconds(60)) async {
        while !Task.isCancelled {
            await refresh()
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    /// Records usage into the ledger every 5 minutes from launch, whether or not a page shows
    /// it, so tokens are kept before Codex or Claude delete their session logs.
    private var recorder: Task<Void, Never>?
    func startRecording() {
        guard recorder == nil else { return }
        recorder = Task { [weak self] in await self?.keepFresh(every: .seconds(300)) }
    }

    func stopRecording() {
        recorder?.cancel(); recorder = nil
    }

    /// Tokens of the last 7 days (today included) that `matches` picks out.
    func weekTotal(_ tool: TokenTool, matching matches: (TokenEvent) -> Bool) -> Int {
        let now = now()
        let since = Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: now)) ?? now
        return (events[tool] ?? []).filter { $0.date >= since && matches($0) }.reduce(0) { $0.addingReportingOverflow($1.counts.total).overflow ? Int.max : $0 + $1.counts.total }
    }

    // MARK: accounts

    /// The saved ChatGPT account an event belongs to. The login Sluice noted when it read the
    /// line is retained only when it agrees with the workspace; other lines
    /// use the session's workspace (`creator_account_id`), which names an account only
    /// when one saved login is in it.
    static func codexAccount(_ event: TokenEvent, accounts: [CodexAccount]) -> String? {
        if let email = TokenLogins.email(event.login) {
            if let saved = accounts.first(where: { !$0.usesAPIKey && $0.email.lowercased() == email }),
               event.account == nil || event.account == saved.workspace { return saved.label }
            if event.account == nil { return email }
        }
        guard let id = event.account, !id.isEmpty else { return nil }
        let matches = accounts.filter { !$0.usesAPIKey && $0.workspace == id }
        if matches.count == 1 { return matches[0].label }
        return matches.isEmpty ? L("未保存的账号") : nil
    }

    /// Whether an event is this saved ChatGPT account's.
    static func isCodexAccount(_ event: TokenEvent, _ account: CodexAccount, among accounts: [CodexAccount]) -> Bool {
        guard !account.usesAPIKey else { return false }
        if let email = TokenLogins.email(event.login),
           let saved = accounts.first(where: { !$0.usesAPIKey && $0.email.lowercased() == email }),
           event.account == nil || event.account == saved.workspace {
            return account.id == saved.id
        }
        return !account.workspace.isEmpty && event.account == account.workspace
            && accounts.filter({ !$0.usesAPIKey && $0.workspace == account.workspace }).count == 1
    }

    /// Who a Claude event belongs to: a saved account's key (the Claude app's Code runs under
    /// the account open in the app), or the `claude` command's own login as `email:<address>`.
    /// Lines read before Sluice noted logins fall back to the account timeline; with a single
    /// saved account every app token is that account's.
    static func claudeAccountKey(_ event: TokenEvent, timeline: ClaudeAccountTimeline, soleAccount: String? = nil) -> String? {
        if let key = TokenLogins.desktopKey(event.login) { return key }
        if let login = event.login, TokenLogins.email(login) != nil { return login }
        if event.attributionRecorded == true { return nil }
        guard event.source == "claude-desktop" else { return nil }
        return soleAccount ?? timeline.account(at: event.date)
    }
}

/// Token 用量 as groups of the extension's form (design-system.md 7.3, 扩展页): the period
/// (day, week or month, the system's segmented control in the group's header) with its total and
/// its kinds of tokens, a Swift Charts bar chart stacked by model (click a bar to make it the
/// period), then the models, the sources and, while the accounts extension is on, the accounts.
struct TokenUsageSection: View {
    let tool: TokenTool
    let report: TokenReport
    let loading: Bool
    /// False until the logs have been read once: the total shows "—", not a zero.
    var loaded = true
    /// The section's own title: off on the Token 用量 page, whose title is the window's.
    var titled = true
    @State private var scale = TokenReport.Scale.day
    @PrivacySetting private var privacy
    /// The chosen bar; nil is the latest (today, this week, this month).
    @State private var chosen: Date?
    /// Layout tests: the bar (counted from the latest) shown as chosen.
    var previewHover: Int? = nil

    private var origin: String {
        tool == .codex ? L("统计本机 Codex 会话（ChatGPT 应用与 codex 命令），不含普通对话。")
                       : L("统计本机 Claude Code 会话（Claude 应用与 claude 命令），不含普通对话。")
    }


    var body: some View {
        let buckets = report.buckets(scale)
        let current = buckets.first { $0.start == chosen } ?? buckets.last
        // The page's one line first (what is counted), then the period's readings over the
        // chart, then one list per breakdown, all in one column (visual direction, 12-17).
        Section {} footer: { Text(origin).font(DS.body) }
        Section {
            summary(current)
            chart(buckets, current: current)
        } header: {
            HStack(spacing: DS.inline) {
                Text(titled ? L("Token 用量") : (current.map { TokenReport.title($0.start, scale: scale) } ?? ""))
                if loading { ProgressView().controlSize(.small) }
                Spacer(minLength: DS.inline)
                Picker("统计周期", selection: Binding(get: { scale }, set: { scale = $0; chosen = nil })) {
                    ForEach(TokenReport.Scale.allCases, id: \.self) { Text(L($0.title)).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().neutralSegments()
            }
        }
        .onAppear {
            if let previewHover { let all = report.buckets(scale); if all.count > previewHover { chosen = all[all.count - 1 - previewHover].start } }
        }
        if let breakdown = current?.breakdown, loaded, breakdown.total.total > 0 {
            Section("模型") { lines(breakdown.models, of: breakdown.total.total) }
            // A list of one at 100% says nothing the total does not: shown from two entries.
            if breakdown.sources.count > 1 { Section("来源") { lines(breakdown.sources, of: breakdown.total.total) } }
            if breakdown.accounts.count > 1 {
                Section { lines(breakdown.accounts, of: breakdown.total.total) } header: {
                    HStack(spacing: DS.inline) { Text("账号"); Spacer(minLength: DS.inline); PrivacyEyeButton(kind: .account) }
                }
            }
        } else {
            // Under the chart at its width: alone in a half column it left the other half empty
            // (VM 12-15).
            Section {
                Text(L(loaded ? "此期间无用量" : "正在读取会话记录…")).foregroundStyle(DS.ink2)
            }
        }
    }

    /// The period's readings in one strip: the total large, then each kind of token and the
    /// cache's share, each a label over its figure; three to a row when the page is narrow.
    @ViewBuilder private func summary(_ bucket: TokenReport.Bucket?) -> some View {
        let counts = bucket?.breakdown.total ?? TokenCounts()
        let prompt = counts.input &+ counts.cacheRead &+ counts.cacheWrite
        let shown = loaded && bucket != nil
        let readings: [(String, String, String?)] = [
            (L("输入"), shown ? TokenReport.tokens(counts.input) : DisplayFormat.none, nil),
            (L("输出"), shown ? TokenReport.tokens(counts.output) : DisplayFormat.none, nil),
            (L("读缓存"), shown ? TokenReport.tokens(counts.cacheRead) : DisplayFormat.none, nil),
            (L("写缓存"), shown ? TokenReport.tokens(counts.cacheWrite) : DisplayFormat.none, nil),
            (L("缓存命中"), shown && prompt > 0 ? percent(counts.cacheRead, of: prompt) : DisplayFormat.none,
             L("读缓存占全部输入的比例，比例越高成本越低")),
        ]
        let total = VStack(alignment: .leading, spacing: 2) {
            Text("合计").font(DS.footnote).foregroundStyle(DS.ink2)
            if shown { TokenAmount(text: TokenReport.tokens(counts.total), font: DS.leadFigure) }
            else { Text(verbatim: DisplayFormat.none).font(DS.leadFigure).foregroundStyle(DS.inkFaint) }
        }
        ViewThatFits(in: .horizontal) {
            // Six equal columns: the total leads by its size, not by a wider column.
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                total.frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                ForEach(readings, id: \.0) { reading in tile(reading).frame(minWidth: 88, maxWidth: .infinity, alignment: .leading) }
            }
            VStack(alignment: .leading, spacing: 12) {
                total
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                    GridRow { ForEach(readings.prefix(3), id: \.0) { tile($0) } }
                    GridRow { ForEach(readings.suffix(2), id: \.0) { tile($0) } }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func tile(_ reading: (String, String, String?)) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: reading.0).font(DS.footnote).foregroundStyle(DS.ink2)
            if reading.1 == DisplayFormat.none {
                Text(verbatim: reading.1).font(DS.heading).foregroundStyle(DS.inkFaint)
            } else {
                TokenAmount(text: reading.1, font: DS.heading)
            }
        }
        .appHelp(reading.2 ?? "")
    }

    private func amount(_ tokens: Int) -> some View {
        Text(verbatim: loaded ? TokenReport.tokens(tokens) : DisplayFormat.none).monospacedDigit()
            .foregroundStyle(loaded ? DS.ink : DS.inkFaint)
    }

    /// One bar per day, week or month, stacked by model (the largest four, the rest as one), in
    /// Swift Charts with the system's axes; a click makes a bar the period shown above.
    /// One colour for the data (user 12-17: the per-model hues, faded on unchosen bars, read as
    /// lilac, pink and teal that meant nothing): every bar the period's total in a quiet grey,
    /// the chosen bar in the accent. Models are told apart by name in the 模型 list, not by hue.
    private func chart(_ buckets: [TokenReport.Bucket], current: TokenReport.Bucket?) -> some View {
        let labels = buckets.enumerated().map { index, bucket in
            TokenReport.label(bucket.start, scale: scale, latest: index == buckets.count - 1)
        }
        let every = max(1, buckets.count / 6)
        let shownLabels = labels.enumerated().filter { ($0.offset - (labels.count - 1)) % every == 0 }.map(\.element)
        return Chart {
            ForEach(Array(buckets.enumerated()), id: \.element.id) { index, bucket in
                BarMark(x: .value("时间", labels[index]), y: .value("Token", loaded ? bucket.breakdown.total.total : 0))
                    .foregroundStyle(bucket.start == current?.start ? AccentRole.data.color : DS.chartRest)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            }
        }
        // A label on every few bars, counted back from the latest, so they never crowd.
        .chartXAxis {
            AxisMarks { value in
                if let label = value.as(String.self), shownLabels.contains(label) {
                    // At its own width: a bar's band is narrower than "Today", which the system
                    // label cut to "Tod…" (English, VM 12-18).
                    AxisValueLabel(collisionResolution: .disabled) { Text(verbatim: label).fixedSize() }
                }
            }
        }
        .chartYAxis {
            AxisMarks { value in
                AxisGridLine()
                AxisValueLabel { if let tokens = value.as(Int.self) { Text(verbatim: TokenReport.tokens(tokens)) } }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onTapGesture { location in
                        guard let frame = proxy.plotFrame else { return }
                        let x = location.x - geometry[frame].origin.x
                        guard let label: String = proxy.value(atX: x), let index = labels.firstIndex(of: label) else { return }
                        chosen = index == buckets.count - 1 ? nil : buckets[index].start
                    }
            }
        }
        .frame(height: 220)
        .padding(.vertical, DS.inline)
        .accessibilityLabel(L("Token 用量趋势"))
    }

    /// A list's rows, each one line: the name, then the share as a short bar in the accent (the
    /// one data colour), the tokens and the share in figures, so the largest reads at a glance.
    @ViewBuilder private func lines(_ lines: [TokenReport.Line], of total: Int) -> some View {
        ForEach(lines.prefix(8)) { line in
            HStack(spacing: 12) {
                // Source names are ours (“ChatGPT 应用”) and translate; model names stay as they are.
                // An account's email masked while 账号 is hidden (`PrivacyDisplay`).
                let name = privacy.account(L(line.name))
                Text(verbatim: name).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle).appHelp(privacy.account(line.name))
                Spacer(minLength: DS.inline)
                ShareBar(fraction: Double(line.counts.total) / Double(max(total, 1))).frame(width: 180)
                TokenAmount(text: TokenReport.tokens(line.counts.total), font: DS.body)
                    .frame(minWidth: 64, alignment: .trailing)
                Text(verbatim: percent(line.counts.total, of: total)).monospacedDigit().foregroundStyle(DS.ink2)
                    .frame(minWidth: 40, alignment: .trailing)
            }
        }
        if lines.count > 8 {
            Text(L("另有 \(lines.count - 8) 项")).font(DS.footnote).foregroundStyle(DS.ink2)
        }
    }

    /// A share of the period's tokens (`DisplayFormat.percent`): rounded down, so no part reads
    /// 100% before it is all of it; above zero but under 1% is "<1%".
    private func percent(_ part: Int, of total: Int) -> String {
        DisplayFormat.percent(Double(part) / Double(max(total, 1)), rounding: .down)
    }
}

/// A token figure such as "227M" (`TokenReport.tokens`): the number in the given weight, the
/// unit (K, M, B, T) after it smaller and quieter, as in the period totals.
struct TokenAmount: View {
    let text: String
    var font: Font = DS.bodyStrong
    @Environment(\.onHero) private var onHero
    var body: some View {
        if let unit = text.last, "KMBT".contains(unit) {
            Text("\(Text(verbatim: String(text.dropLast())).font(font).monospacedDigit())\(Text(verbatim: " " + String(unit)).font(DS.footnote.weight(.medium)).foregroundStyle(onHero ? Color.white.opacity(0.6) : DS.ink2))" as LocalizedStringKey)
        } else {
            Text(verbatim: text).font(font).monospacedDigit()
        }
    }
}

