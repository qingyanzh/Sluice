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

    /// Re-reads every minute while a page shows the numbers.
    func keepFresh() async {
        while !Task.isCancelled {
            await refresh()
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
        }
    }

    /// Tokens of the last 7 days (today included) that `matches` picks out.
    func weekTotal(_ tool: TokenTool, now: Date = .now, matching matches: (TokenEvent) -> Bool) -> Int {
        let since = Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: now)) ?? now
        return (events[tool] ?? []).filter { $0.date >= since && matches($0) }.reduce(0) { $0 + $1.counts.total }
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

/// "Token 用量" under a tool's saved accounts: today, 7 and 30 days in M (B, T when large), then where
/// the selected period's tokens came from, which models and which accounts.
struct TokenUsageSection: View {
    let tool: TokenTool
    let report: TokenReport
    let loading: Bool
    /// False until the logs have been read once: the tiles show "—", not a zero.
    var loaded = true
    @State private var period = TokenReport.Period.week

    private var origin: String {
        tool == .codex ? L("来自本机 Codex 会话记录（ChatGPT 应用与 codex 命令），普通对话不计入")
                       : L("来自本机 Claude Code 会话记录（Claude 桌面端与 claude 命令），普通对话不计入")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.gap) {
            HStack(alignment: .firstTextBaseline) {
                SectionTitle(text: L("Token 用量"))
                if loading { ProgressView().controlSize(.small).padding(.leading, 4) }
            }
            VStack(alignment: .leading, spacing: 16) {
                totals
                let breakdown = report.breakdown(period)
                if !loaded {
                    Text(L("正在读取会话记录…")).font(DS.small).foregroundStyle(DS.ink2)
                } else if breakdown.total.total == 0 {
                    Text(L(period.title + "没有 Token 记录"))
                        .font(DS.small).foregroundStyle(DS.ink2)
                } else {
                    composition(breakdown.total)
                    Divider()
                    HStack(alignment: .top, spacing: 24) {
                        list(L("按来源"), breakdown.sources, of: breakdown.total.total)
                        list(L("按模型"), breakdown.models, of: breakdown.total.total)
                        list(L("按账号"), breakdown.accounts, of: breakdown.total.total)
                    }
                }
            }
            .card()
            Text(origin).font(DS.caption).foregroundStyle(DS.ink3)
        }
    }

    /// The three periods side by side; the selected one is the one broken down below.
    private var totals: some View {
        HStack(spacing: 12) {
            ForEach(TokenReport.Period.allCases, id: \.self) { item in
                let total = report.breakdown(item).total.total
                Button { withAnimation(DS.spring) { period = item } } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L(item.title)).font(DS.small).foregroundStyle(item == period ? DS.accent : DS.ink2)
                        if loaded {
                            let amount = TokenReport.amount(total)
                            BigNumber(value: amount.value, unit: amount.unit, width: 130, size: 24)
                        } else {
                            Text("—").font(DS.figureMedium).foregroundStyle(DS.ink3)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                    .rowHighlight(selected: item == period, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                }
                .buttonStyle(PressableStyle())
                .accessibilityLabel("\(L(item.title)) \(loaded ? TokenReport.tokens(total) : "—")")
                .help(L("点按查看这段时间的来源、模型和账号"))
            }
        }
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
        .help(L("输入不含缓存；输出包含推理和思考"))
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
                        Text(line.name).lineLimit(1).truncationMode(.middle).help(line.name)
                        Spacer(minLength: 6)
                        TokenAmount(text: TokenReport.tokens(line.counts.total)).fixedSize()
                    }.font(DS.small)
                    GeometryReader { proxy in
                        Capsule().fill(DS.series[0].opacity(0.13))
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
