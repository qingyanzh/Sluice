import SwiftUI
import SluiceCodexShared

/// The token logs, read in the background: once in full, then only what was appended.
@MainActor
final class TokenUsageStore: ObservableObject {
    static let shared = TokenUsageStore()

    @Published private(set) var events: [TokenTool: [TokenEvent]] = [:]
    @Published private(set) var loading = false
    @Published private(set) var updatedAt: Date?
    private let scanner: TokenLogScanner

    init(scanner: TokenLogScanner = .standard()) { self.scanner = scanner }

    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let found = await scanner.scan()
        if found != events { events = found }
        updatedAt = .now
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

    /// Tokens of the last 7 days (today included) that `matches` picks out.
    func weekTotal(_ tool: TokenTool, now: Date = .now, matching matches: (TokenEvent) -> Bool) -> Int {
        let since = Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: now)) ?? now
        return (events[tool] ?? []).filter { $0.date >= since && matches($0) }.reduce(0) { $0.addingReportingOverflow($1.counts.total).overflow ? Int.max : $0 + $1.counts.total }
    }

    // MARK: accounts

    /// A Codex session names the ChatGPT account it ran under (`creator_account_id`), which is
    /// the saved account's `workspace`. Two saved logins in one workspace cannot be told apart.
    static func codexAccount(_ event: TokenEvent, accounts: [CodexAccount]) -> String? {
        guard let id = event.account, !id.isEmpty else { return nil }
        let matches = accounts.filter { !$0.usesAPIKey && $0.workspace == id }
        if matches.count == 1 { return matches[0].label }
        return matches.isEmpty ? L("未保存的账号") : nil
    }

    /// Only the Claude app's own Code runs under the account open in the app; the `claude`
    /// command signs in by itself. With a single saved account every app token is that account's,
    /// including those from before Sluice began noting which account was open.
    static func claudeAccountKey(_ event: TokenEvent, timeline: ClaudeAccountTimeline, soleAccount: String? = nil) -> String? {
        guard event.source == "claude-desktop" else { return nil }
        return soleAccount ?? timeline.account(at: event.date)
    }
}

/// "Token 用量" under a tool's saved accounts: bars for the last 7 days, 8 weeks or 6 months;
/// the chosen bar's total, then where its tokens came from, which models and which accounts.
struct TokenUsageSection: View {
    let tool: TokenTool
    let report: TokenReport
    let loading: Bool
    /// False until the logs have been read once: the total shows "—", not a zero.
    var loaded = true
    @State private var scale = TokenReport.Scale.day
    /// The chosen bar; nil is the latest (today, this week, this month).
    @State private var chosen: Date?

    private var origin: String {
        tool == .codex ? L("统计本机 Codex 会话（ChatGPT 应用与 codex 命令），不含普通对话")
                       : L("统计本机 Claude Code 会话（Claude 应用与 claude 命令），不含普通对话")
    }

    var body: some View {
        let buckets = report.buckets(scale)
        let current = buckets.first { $0.start == chosen } ?? buckets.last
        VStack(alignment: .leading, spacing: DS.gap) {
            HStack(alignment: .firstTextBaseline) {
                SectionTitle(text: L("Token 用量"))
                if loading { ProgressView().controlSize(.small).padding(.leading, 4) }
            }
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    headline(current)
                    Spacer(minLength: 12)
                    GlassSegmented(options: TokenReport.Scale.allCases.map { ($0, $0.title, nil) },
                                   selection: Binding(get: { scale }, set: { scale = $0; chosen = nil }))
                        .frame(width: 180)
                }
                chart(buckets, current: current)
                if let breakdown = current?.breakdown, loaded {
                    if breakdown.total.total == 0 {
                        Text(L("此期间无用量")).font(DS.small).foregroundStyle(DS.ink2)
                    } else {
                        composition(breakdown.total)
                        Divider()
                        HStack(alignment: .top, spacing: 24) {
                            list(L("按来源"), breakdown.sources, of: breakdown.total.total)
                            list(L("按模型"), breakdown.models, of: breakdown.total.total)
                            list(L("按账号"), breakdown.accounts, of: breakdown.total.total)
                        }
                    }
                } else if !loaded {
                    Text(L("正在读取会话记录…")).font(DS.small).foregroundStyle(DS.ink2)
                }
            }
            .card()
            Text(origin).font(DS.caption).foregroundStyle(DS.ink3)
        }
    }

    /// The chosen day, week or month and its total.
    private func headline(_ bucket: TokenReport.Bucket?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(bucket.map { TokenReport.title($0.start, scale: scale) } ?? " ")
                .font(DS.small).foregroundStyle(DS.ink2).monospacedDigit()
            if loaded, let bucket {
                let amount = TokenReport.amount(bucket.breakdown.total.total)
                BigNumber(value: amount.value, unit: amount.unit, width: 150, size: 26)
            } else {
                Text("—").font(DS.figureMedium).foregroundStyle(DS.ink3)
            }
        }
    }

    /// One bar per day, week or month, scaled to the largest; the chosen one in full colour.
    private func chart(_ buckets: [TokenReport.Bucket], current: TokenReport.Bucket?) -> some View {
        let peak = max(buckets.map(\.breakdown.total.total).max() ?? 0, 1)
        return HStack(alignment: .bottom, spacing: 10) {
            ForEach(Array(buckets.enumerated()), id: \.element.id) { index, bucket in
                let total = bucket.breakdown.total.total
                let on = bucket.start == current?.start
                let latest = index == buckets.count - 1
                Button { withAnimation(DS.spring) { chosen = latest ? nil : bucket.start } } label: {
                    VStack(spacing: 6) {
                        // The figure rides on top of its bar.
                        VStack(spacing: 4) {
                            Spacer(minLength: 0)
                            Text(loaded && total > 0 ? TokenReport.tokens(total) : " ")
                                .font(DS.caption.monospacedDigit()).foregroundStyle(on ? DS.ink : DS.ink3)
                                .lineLimit(1).minimumScaleFactor(0.8)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(DS.series[0].opacity(on ? 1 : 0.45))
                                .frame(width: 30, height: loaded && total > 0 ? max(3, 92 * CGFloat(total) / CGFloat(peak)) : 2)
                        }
                        .frame(height: 112)
                        Text(TokenReport.label(bucket.start, scale: scale, latest: latest))
                            .font(on ? DS.captionStrong : DS.caption).foregroundStyle(on ? DS.accent : DS.ink2)
                            .lineLimit(1).monospacedDigit()
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .accessibilityLabel("\(TokenReport.title(bucket.start, scale: scale)) \(loaded ? TokenReport.tokens(total) : "—")")
                .appHelp(L("查看此期间的来源、模型和账号"))
            }
        }
        // The same height before the logs are read and with no bars, so the page never jumps.
        .frame(height: 140, alignment: .bottom)
        .animation(DS.spring, value: scale)
    }

    private func composition(_ counts: TokenCounts) -> some View {
        HStack(spacing: 18) {
            part(L("输入"), counts.input)
            part(L("读缓存"), counts.cacheRead)
            part(L("写缓存"), counts.cacheWrite)
            part(L("输出"), counts.output)
            Spacer(minLength: 0)
        }
        .font(DS.small)
        .appHelp(L("输入不含缓存，输出含推理"))
    }

    private func part(_ title: String, _ tokens: Int) -> some View {
        HStack(spacing: 5) {
            Text(title).foregroundStyle(DS.ink2)
            TokenAmount(text: TokenReport.tokens(tokens))
        }
    }

    private func list(_ title: String, _ lines: [TokenReport.Line], of total: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(DS.smallStrong).foregroundStyle(DS.ink2)
            ForEach(lines.prefix(6)) { line in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(line.name).lineLimit(1).truncationMode(.middle).appHelp(line.name)
                        Spacer(minLength: 6)
                        TokenAmount(text: TokenReport.tokens(line.counts.total)).fixedSize()
                    }.font(DS.small)
                    GeometryReader { proxy in
                        Capsule().fill(DS.quotaTrack)
                            .overlay(alignment: .leading) {
                                Capsule().fill(DS.series[0])
                                    .frame(width: proxy.size.width * CGFloat(line.counts.total) / CGFloat(max(total, 1)))
                            }
                    }.frame(height: 4)
                }
            }
            if lines.count > 6 {
                Text(L("另有 \(lines.count - 6) 项")).font(DS.caption).foregroundStyle(DS.ink3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A token figure such as "227.0M": the number in the given weight, the unit (M, B, T) after it
/// smaller and quieter, as in the period totals.
struct TokenAmount: View {
    let text: String
    var font: Font = DS.smallStrong
    var body: some View {
        if let unit = text.last, "MBT".contains(unit) {
            Text(verbatim: String(text.dropLast())).font(font).monospacedDigit()
                + Text(verbatim: " " + String(unit)).font(DS.caption.weight(.medium)).foregroundStyle(DS.ink3)
        } else {
            Text(verbatim: text).font(font).monospacedDigit()
        }
    }
}
