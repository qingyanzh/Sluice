import SwiftUI
import SluiceCodexShared

/// The token logs, read in the background: once in full, then only what was appended.
@MainActor
final class TokenUsageStore: ObservableObject {
    static let shared = TokenUsageStore()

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

/// "Token 用量" under a tool's saved accounts, in the manner of a usage HUD: the period's total
/// beside the four kinds of tokens, a histogram stacked by model (hover a bar for its split,
/// click it to make it the period), the models as one proportional bar with a legend, then
/// where the tokens came from and which accounts used them.
struct TokenUsageSection: View {
    let tool: TokenTool
    let report: TokenReport
    let loading: Bool
    /// False until the logs have been read once: the total shows "—", not a zero.
    var loaded = true
    @State private var scale = TokenReport.Scale.day
    /// The chosen bar; nil is the latest (today, this week, this month).
    @State private var chosen: Date?
    @State private var hovered: Date?
    /// Layout tests: the bar (counted from the latest) shown as if under the pointer.
    var previewHover: Int? = nil

    private var origin: String {
        tool == .codex ? L("统计本机 Codex 会话（ChatGPT 应用与 codex 命令），不含普通对话")
                       : L("统计本机 Claude Code 会话（Claude 应用与 claude 命令），不含普通对话")
    }

    /// The models that get their own colour: the largest four over the shown bars.
    private func palette(_ buckets: [TokenReport.Bucket]) -> [String: Color] {
        var totals: [String: Int] = [:]
        for bucket in buckets { for line in bucket.breakdown.models { totals[line.name, default: 0] &+= line.counts.total } }
        let top = totals.sorted { $0.value > $1.value }.prefix(DS.series.count).map(\.key)
        return Dictionary(uniqueKeysWithValues: top.enumerated().map { ($0.element, DS.series[$0.offset]) })
    }

    var body: some View {
        let buckets = report.buckets(scale)
        let current = buckets.first { $0.start == chosen } ?? buckets.last
        let colours = palette(buckets)
        VStack(alignment: .leading, spacing: DS.gap) {
            HStack(alignment: .firstTextBaseline) {
                SectionTitle(text: L("Token 用量"))
                if loading { ProgressView().controlSize(.small).padding(.leading, 4) }
                Spacer()
                GlassSegmented(options: TokenReport.Scale.allCases.map { ($0, L($0.title), nil) },
                               selection: Binding(get: { scale }, set: { scale = $0; chosen = nil }))
                    .frame(width: 186)
            }
            summary(current).heroCard(.violet)
            VStack(alignment: .leading, spacing: 16) {
                chart(buckets, current: current, colours: colours)
                if let breakdown = current?.breakdown, loaded, breakdown.total.total > 0 {
                    Divider().opacity(0.5)
                    models(breakdown, colours: colours)
                    Divider().opacity(0.5)
                    HStack(alignment: .top, spacing: 24) {
                        list(L("来源"), breakdown.sources, of: breakdown.total.total)
                        list(L("账号"), breakdown.accounts, of: breakdown.total.total)
                    }
                } else if loaded {
                    Text(L("此期间无用量")).font(DS.body).foregroundStyle(DS.ink3)
                } else {
                    Text(L("正在读取会话记录…")).font(DS.body).foregroundStyle(DS.ink3)
                }
            }
            .card()
            Text(origin).font(DS.footnote).foregroundStyle(DS.ink3)
        }
        .onAppear {
            if let previewHover { let all = report.buckets(scale); if all.count > previewHover { hovered = all[all.count - 1 - previewHover].start } }
        }
    }

    /// The period and its total, with input, output and the cache beside it.
    private func summary(_ bucket: TokenReport.Bucket?) -> some View {
        let counts = bucket?.breakdown.total ?? TokenCounts()
        let prompt = counts.input &+ counts.cacheRead &+ counts.cacheWrite
        return HStack(alignment: .bottom, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(bucket.map { TokenReport.title($0.start, scale: scale) } ?? " ")
                    .font(DS.body).heroSecondary().monospacedDigit()
                if loaded, bucket != nil {
                    let amount = TokenReport.amount(counts.total)
                    BigNumber(value: amount.value, unit: amount.unit, width: 150, size: 28)
                } else {
                    Text("—").font(DS.figure).heroSecondary(DS.ink3)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 26, verticalSpacing: 6) {
                GridRow {
                    stat(L("输入"), counts.input); stat(L("输出"), counts.output)
                }
                GridRow {
                    stat(L("读缓存"), counts.cacheRead); stat(L("写缓存"), counts.cacheWrite)
                }
            }
            .opacity(loaded ? 1 : 0.4)
            Spacer(minLength: 0)
            if loaded, prompt > 0 {
                VStack(alignment: .trailing, spacing: 2) {
                    let share = Double(counts.cacheRead) / Double(prompt) * 100
                    Text(verbatim: String(format: "%.0f%%", share))
                        .font(DS.figureSmall).foregroundStyle(DS.ink).liveFigure(share.rounded())
                    Text("缓存命中").font(DS.footnote).heroSecondary(DS.ink3)
                }
                .appHelp(L("读缓存占全部输入的比例，越高越省"))
            }
        }
    }

    private func stat(_ title: String, _ tokens: Int) -> some View {
        HStack(spacing: 8) {
            Text(title).font(DS.footnote).heroSecondary(DS.ink3).frame(width: 40, alignment: .leading)
            TokenAmount(text: TokenReport.tokens(tokens))
        }
    }

    /// One bar per day, week or month, stacked by model and scaled to the largest.
    private func chart(_ buckets: [TokenReport.Bucket], current: TokenReport.Bucket?, colours: [String: Color]) -> some View {
        let peak = max(buckets.map(\.breakdown.total.total).max() ?? 0, 1)
        let showLabel = { (index: Int) in buckets.count <= 12 || index % 5 == (buckets.count - 1) % 5 }
        return HStack(alignment: .bottom, spacing: buckets.count > 12 ? 4 : 12) {
            ForEach(Array(buckets.enumerated()), id: \.element.id) { index, bucket in
                let total = bucket.breakdown.total.total
                let on = bucket.start == current?.start
                let latest = index == buckets.count - 1
                VStack(spacing: 8) {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        stack(bucket, height: loaded && total > 0 ? max(3, 120 * CGFloat(total) / CGFloat(peak)) : 2, colours: colours)
                            .opacity(on || hovered == bucket.start ? 1 : 0.5)
                    }
                    .frame(height: 124)
                    Text(showLabel(index) ? TokenReport.label(bucket.start, scale: scale, latest: latest) : " ")
                        .font(on ? DS.captionStrong : DS.footnote).foregroundStyle(on ? DS.accent : DS.ink3)
                        .lineLimit(1).fixedSize().monospacedDigit()
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(DS.spring) { chosen = latest ? nil : bucket.start } }
                .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { hovered = inside ? bucket.start : (hovered == bucket.start ? nil : hovered) } }
                .zIndex(hovered == bucket.start ? 1 : 0)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(TokenReport.title(bucket.start, scale: scale)) \(loaded ? TokenReport.tokens(total) : "—")")
                .accessibilityAddTraits(.isButton)
            }
        }
        // The same height before the logs are read and with no bars, so the page never jumps.
        .frame(height: 150, alignment: .bottom)
        // The hovered bar's split, beside the bar and inside the chart, so the card never clips it:
        // to the right of bars in the left half, to the left of the others, from the chart's top.
        .overlay(alignment: .topLeading) {
            GeometryReader { proxy in
                let spacing: CGFloat = buckets.count > 12 ? 4 : 12
                let count = CGFloat(max(buckets.count, 1))
                let width = (proxy.size.width - spacing * (count - 1)) / count
                if let index = buckets.firstIndex(where: { $0.start == hovered }), loaded, buckets[index].breakdown.total.total > 0 {
                    let centre = CGFloat(index) * (width + spacing) + width / 2
                    let tipWidth: CGFloat = 210
                    let x = centre < proxy.size.width / 2 ? centre + width / 2 + 6 : centre - width / 2 - 6 - tipWidth
                    tooltip(buckets[index], colours: colours)
                        .frame(width: tipWidth, alignment: .leading)
                        .offset(x: min(max(0, x), proxy.size.width - tipWidth), y: 0)
                        .transition(.opacity)
                }
            }
            .allowsHitTesting(false)
        }
        .animation(DS.spring, value: scale)
    }

    private func stack(_ bucket: TokenReport.Bucket, height: CGFloat, colours: [String: Color]) -> some View {
        let total = max(bucket.breakdown.total.total, 1)
        let lines = bucket.breakdown.models
        let other = lines.filter { colours[$0.name] == nil }.reduce(0) { $0 &+ $1.counts.total }
        let parts: [(Color, Int)] = lines.compactMap { line in colours[line.name].map { ($0, line.counts.total) } } + (other > 0 ? [(DS.ink3.opacity(0.45), other)] : [])
        return VStack(spacing: 2) {
            ForEach(Array(parts.reversed().enumerated()), id: \.offset) { _, part in
                Rectangle().fill(part.0).frame(height: max(0, (height - CGFloat(parts.count - 1)) * CGFloat(part.1) / CGFloat(total)))
            }
            if parts.isEmpty { Rectangle().fill(DS.quotaTrack).frame(height: height) }
        }
        .frame(maxWidth: 34)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 3, bottomLeadingRadius: 1, bottomTrailingRadius: 1, topTrailingRadius: 3, style: .continuous))
    }

    private func tooltip(_ bucket: TokenReport.Bucket, colours: [String: Color]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(TokenReport.title(bucket.start, scale: scale)).font(DS.footnote).foregroundStyle(DS.ink3)
            Text(verbatim: TokenReport.tokens(bucket.breakdown.total.total) + " tokens").font(DS.bodyStrong)
            ForEach(bucket.breakdown.models.prefix(4)) { line in
                HStack(spacing: 8) {
                    Circle().fill(colours[line.name] ?? DS.ink3.opacity(0.45)).frame(width: 7, height: 7)
                    Text(line.name).font(DS.footnote).lineLimit(1)
                    Spacer(minLength: 14)
                    Text(TokenReport.tokens(line.counts.total)).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2)
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.floating, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        .allowsHitTesting(false)
    }

    /// The models as one bar in proportion, then a legend with each one's share.
    private func models(_ breakdown: TokenReport.Breakdown, colours: [String: Color]) -> some View {
        let total = max(breakdown.total.total, 1)
        let shown = Array(breakdown.models.prefix(5))
        return VStack(alignment: .leading, spacing: 12) {
            Text("模型").font(DS.bodyStrong).foregroundStyle(DS.ink2)
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    ForEach(breakdown.models) { line in
                        Rectangle().fill(colours[line.name] ?? DS.ink3.opacity(0.45))
                            .frame(width: max(2, (proxy.size.width - CGFloat(breakdown.models.count - 1) * 2) * CGFloat(line.counts.total) / CGFloat(total)))
                    }
                }
            }
            .frame(height: 8).clipShape(Capsule())
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 24), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                ForEach(shown) { line in
                    HStack(spacing: 8) {
                        Circle().fill(colours[line.name] ?? DS.ink3.opacity(0.45)).frame(width: 8, height: 8)
                        Text(line.name).font(DS.body).lineLimit(1).truncationMode(.middle).appHelp(line.name)
                        Spacer(minLength: 6)
                        TokenAmount(text: TokenReport.tokens(line.counts.total)).fixedSize()
                        Text(verbatim: percent(line.counts.total, of: total)).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3)
                            .frame(width: 38, alignment: .trailing)
                    }
                }
            }
            if breakdown.models.count > shown.count {
                Text(L("另有 \(breakdown.models.count - shown.count) 个模型")).font(DS.footnote).foregroundStyle(DS.ink3)
            }
        }
    }

    private func percent(_ part: Int, of total: Int) -> String {
        let value = Double(part) / Double(max(total, 1)) * 100
        return value < 1 ? "<1%" : String(format: "%.0f%%", value)
    }

    private func list(_ title: String, _ lines: [TokenReport.Line], of total: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(DS.bodyStrong).foregroundStyle(DS.ink2)
            ForEach(lines.prefix(5)) { line in
                HStack(spacing: 8) {
                    Text(line.name).font(DS.body).lineLimit(1).truncationMode(.middle).appHelp(line.name)
                    Spacer(minLength: 6)
                    TokenAmount(text: TokenReport.tokens(line.counts.total)).fixedSize()
                    Text(verbatim: percent(line.counts.total, of: total)).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3)
                        .frame(width: 38, alignment: .trailing)
                }
            }
            if lines.isEmpty { Text("—").font(DS.body).foregroundStyle(DS.ink3) }
            if lines.count > 5 {
                Text(L("另有 \(lines.count - 5) 项")).font(DS.footnote).foregroundStyle(DS.ink3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A token figure such as "227.0M": the number in the given weight, the unit (M, B, T) after it
/// smaller and quieter, as in the period totals.
struct TokenAmount: View {
    let text: String
    var font: Font = DS.bodyStrong
    @Environment(\.onHero) private var onHero
    var body: some View {
        if let unit = text.last, "MBT".contains(unit) {
            Text("\(Text(verbatim: String(text.dropLast())).font(font).monospacedDigit())\(Text(verbatim: " " + String(unit)).font(DS.footnote.weight(.medium)).foregroundStyle(onHero ? Color.white.opacity(0.6) : DS.ink3))" as LocalizedStringKey)
        } else {
            Text(verbatim: text).font(font).monospacedDigit()
        }
    }
}
