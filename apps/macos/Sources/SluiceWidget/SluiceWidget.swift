import SluiceWidgetShared
import SwiftUI
import WidgetKit

// Sluice's desktop and Notification Center widgets (WidgetKit). The system places, sizes, tints
// and backs them; Sluice only lays out what the app wrote (`WidgetSnapshotStore`). Every word
// and judgement comes from the app (docs/architecture.md section 3, design-system.md 9.4).

@main
struct SluiceWidgets: WidgetBundle {
    var body: some Widget {
        GuardWidget()
        AccountsWidget()
    }
}

// MARK: Timeline

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
}

/// Reads the app's snapshot. The app reloads the timelines when the snapshot changes; the
/// quarter-hour refresh only catches an app that stopped writing.
struct SnapshotProvider: TimelineProvider {
    var preview: WidgetSnapshot { WidgetPreview.snapshot }

    func placeholder(in context: Context) -> SnapshotEntry { SnapshotEntry(date: Date(), snapshot: preview) }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        let read = WidgetSnapshotStore.read()
        completion(SnapshotEntry(date: Date(), snapshot: context.isPreview ? (read ?? preview) : read))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        let now = Date()
        completion(Timeline(entries: [SnapshotEntry(date: now, snapshot: WidgetSnapshotStore.read())],
                            policy: .after(now.addingTimeInterval(15 * 60))))
    }
}

/// How long a snapshot stays current: the app rewrites it within seconds of any change while it
/// runs, so an older one means Sluice is not running.
enum Freshness {
    static let limit: TimeInterval = 30 * 60
    static func stale(_ snapshot: WidgetSnapshot, at date: Date) -> Bool { date.timeIntervalSince(snapshot.written) > limit }
}

// Widgets are system glass with desktop tinting (9.4): text keeps the hierarchical system styles
// (`.secondary`), which the system redraws in its vibrant and accented modes; DS inks would not follow.
extension WidgetTone {
    var color: Color {
        switch self {
        case .ok: .green
        case .attention: .orange
        case .problem: .red
        case .neutral: .secondary
        case .accent: Color(red: 0x34 / 255, green: 0x64 / 255, blue: 0xC1 / 255)
        }
    }
    var flagged: Bool { self == .attention || self == .problem }
}

// MARK: Guard

struct GuardWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshotStore.kinds.guardStatus, provider: SnapshotProvider()) { entry in
            GuardWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(URL(string: "sluice://open/egressGuard"))
        }
        .configurationDisplayName(Text("出口守护"))
        .description(Text("受守护服务的状态与最近拦截"))
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct GuardWidgetView: View {
    let entry: SnapshotEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let snapshot = entry.snapshot, let state = snapshot.guardStatus {
            let words = snapshot.words
            let stale = Freshness.stale(snapshot, at: entry.date)
            VStack(alignment: .leading, spacing: family == .systemSmall ? 6 : 10) {
                header(state, words: words, stale: stale)
                switch family {
                case .systemSmall:
                    Spacer(minLength: 0)
                    count(state, words: words)
                case .systemMedium:
                    services(state.services, columns: 2, limit: 4, words: words)
                    Spacer(minLength: 0)
                    latestLine(state, words: words)
                default:
                    services(state.services, columns: 1, limit: 5, words: words)
                    Spacer(minLength: 0)
                    latestList(state, words: words)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            EmptyWidget(symbol: "shield", title: entry.snapshot?.words.noGuard ?? "未设置出口守护",
                        detail: entry.snapshot?.words.noGuardDetail ?? "在 Sluice 中选择服务并指定允许的出口")
        }
    }

    private func header(_ state: GuardWidgetSnapshot, words: WidgetSnapshot.Words, stale: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: stale ? "shield.slash" : state.symbol)
                .font(.title3)
                .foregroundStyle(stale ? .secondary : state.tone.color)
                .widgetAccentable()
            VStack(alignment: .leading, spacing: 1) {
                Text(words.guardTitle).font(.caption).foregroundStyle(.secondary)
                Text(stale ? words.notRunning : state.title).font(.headline).lineLimit(1)
                if family != .systemSmall, !stale, !state.subline.isEmpty {
                    Text(state.subline).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if family != .systemSmall { count(state, words: words) }
        }
    }

    private func count(_ state: GuardWidgetSnapshot, words: WidgetSnapshot.Words) -> some View {
        VStack(alignment: family == .systemSmall ? .leading : .trailing, spacing: 0) {
            Text(state.refusals, format: .number)
                .font(.system(family == .systemSmall ? .largeTitle : .title2, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(state.refusals > 0 ? .primary : .secondary)
                .contentTransition(.numericText())
            Text(words.refusals).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func services(_ services: [GuardWidgetSnapshot.Service], columns: Int, limit: Int, words: WidgetSnapshot.Words) -> some View {
        let overflow = services.count > limit
        let shown = Array(services.prefix(overflow ? limit - 1 : limit))
        let grid = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .leading), count: columns)
        LazyVGrid(columns: grid, alignment: .leading, spacing: columns == 1 ? 6 : 4) {
            ForEach(shown) { service in
                HStack(spacing: 6) {
                    Circle().fill(service.tone.color).frame(width: 6, height: 6).widgetAccentable()
                    Text(service.name).font(.subheadline).lineLimit(1)
                    Spacer(minLength: 4)
                    if columns == 1 || service.tone.flagged {
                        Text(service.word).font(.caption)
                            .foregroundStyle(service.tone.flagged ? service.tone.color : .secondary).lineLimit(1)
                    }
                }
            }
            if overflow {
                Text(String(format: words.more, services.count - shown.count)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func latestLine(_ state: GuardWidgetSnapshot, words: WidgetSnapshot.Words) -> some View {
        if let refusal = state.latest.first {
            HStack(spacing: 6) {
                Text(words.latest).foregroundStyle(.secondary)
                Text(refusal.host).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(refusal.at, style: .time).foregroundStyle(.secondary).monospacedDigit()
            }
            .font(.caption)
        } else if !state.quietLine.isEmpty {
            Text(state.quietLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    /// The latest refusals, or the held line; nothing at all when nothing happened (the count
    /// in the header already says 0).
    @ViewBuilder
    private func latestList(_ state: GuardWidgetSnapshot, words: WidgetSnapshot.Words) -> some View {
        if !state.latest.isEmpty || !state.quietLine.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
            Text(words.latest).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if state.latest.isEmpty {
                Text(state.quietLine).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(state.latest.prefix(3)) { refusal in
                HStack(spacing: 6) {
                    Text(refusal.host).font(.subheadline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(refusal.at, style: .time).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
        }
    }
}

// MARK: Accounts

struct AccountsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshotStore.kinds.accounts, provider: SnapshotProvider()) { entry in
            AccountsWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(URL(string: "sluice://open/accounts"))
        }
        .configurationDisplayName(Text("账号额度"))
        .description(Text("ChatGPT 与 Claude 账号的剩余额度"))
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct AccountsWidgetView: View {
    let entry: SnapshotEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let snapshot = entry.snapshot, let accounts = snapshot.accounts, !accounts.services.isEmpty {
            // Services with readings first: a service that only says why it has none takes one
            // line at the end, not the top half (user 12-17).
            let withReadings = accounts.services.filter { $0.status == nil }
            let withoutReadings = accounts.services.filter { $0.status != nil }
            // A service with nothing to show is one grey line at the foot, not half the widget
            // (review 12-17: the empty half read as a failed load).
            let services = family == .systemSmall ? Array((withReadings + withoutReadings).prefix(1))
                : withReadings.isEmpty ? withoutReadings : withReadings
            let footnotes = family == .systemSmall || withReadings.isEmpty ? [] : withoutReadings
            if family == .systemMedium && services.count > 1 {
                // Medium with two services: side by side, the name and the gauges only; stacked,
                // the second was cut off (VM 12-15). The account and plan are in the large size.
                HStack(alignment: .top, spacing: 12) {
                    ForEach(services.prefix(2)) { service in
                        ServiceBlock(service: service, family: family, date: entry.date, words: snapshot.words, compact: true)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        if service.id != services.prefix(2).last?.id { Divider() }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                VStack(alignment: .leading, spacing: family == .systemLarge ? 16 : 10) {
                    ForEach(services) { service in
                        // A medium widget has room for the name and the rings, not the account line.
                        ServiceBlock(service: service, family: family, date: entry.date, words: snapshot.words,
                                     compact: family == .systemMedium)
                        if service.id != services.last?.id { Divider() }
                    }
                    ForEach(footnotes) { service in
                        Text("\(service.name) · \(service.status ?? "")").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        } else if let snapshot = entry.snapshot, snapshot.accounts != nil {
            // The extension is on but nothing is saved yet: say that, not “not enabled” (VM 12-15).
            EmptyWidget(symbol: "person.2", title: snapshot.words.noSavedAccounts, detail: snapshot.words.noSavedAccountsDetail)
        } else {
            EmptyWidget(symbol: "person.2", title: entry.snapshot?.words.noAccounts ?? "未开启账号扩展",
                        detail: entry.snapshot?.words.accountsTitle ?? "账号额度")
        }
    }
}

private struct ServiceBlock: View {
    let service: AccountsWidgetSnapshot.Service
    let family: WidgetFamily
    let date: Date
    let words: WidgetSnapshot.Words
    /// Name and gauges only (a medium widget with two services).
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(service.name).font(.headline).lineLimit(1)
                if !compact, let plan = service.plan {
                    Text(plan).font(.caption2).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
                Spacer(minLength: 0)
            }
            if family != .systemSmall && !compact && !service.account.isEmpty {
                Text(service.account).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if let status = service.status {
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(service.quotas.prefix(family == .systemSmall || compact ? 2 : 3)) { quota in
                        QuotaGaugeView(quota: quota, showsReset: family != .systemSmall, resets: words.resets ?? "%@", left: words.left, large: family == .systemLarge, short: compact)
                    }
                }
            }
        }
    }
}

private struct QuotaGaugeView: View {
    let quota: AccountsWidgetSnapshot.Quota
    let showsReset: Bool
    let resets: String
    /// Said under each ring with the window's name (“5 小时 剩余”): the ring shows what is left.
    var left: String?
    var large = false
    /// Half a medium widget: a later day by its weekday alone, so the line fits.
    var short = false

    /// The ring with the share left in it (“70%”), then the window's name and when it resets as
    /// a time, all centred on the ring: one unit (user 12-17: a bare “70” read as used or left,
    /// and the countdown sat left of the ring).
    var body: some View {
        VStack(spacing: 3) {
            Gauge(value: min(100, max(0, quota.remaining ?? 0)), in: 0...100) {
                Text(quota.title)
            } currentValueLabel: {
                Text(quota.remaining.map { "\(Int($0.rounded()))%" } ?? "—").monospacedDigit()
            }
            .gaugeStyle(.accessoryCircularCapacity)
            .tint(quota.remaining == nil ? .secondary : quota.tone.color)
            .widgetAccentable()
            // The large size has the room: the rings grow instead of leaving it empty.
            .scaleEffect(large ? 1.3 : 1).padding(.vertical, large ? 8 : 0)
            Text(left.map { "\(quota.title) \($0)" } ?? quota.title).font(.caption2.weight(.medium)).lineLimit(1)
            if showsReset, let reset = quota.resetsAt, reset > Date() {
                Text(String(format: resets, Self.when(reset, short: short))).font(.caption2).foregroundStyle(.secondary)
                    .monospacedDigit().lineLimit(1)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    /// A time today, else the weekday and time: a moment, not a countdown that is stale the
    /// minute after the widget is drawn.
    static func when(_ date: Date, short: Bool = false) -> String {
        Calendar.current.isDateInToday(date) ? date.formatted(.dateTime.hour().minute())
            : short ? date.formatted(.dateTime.weekday(.abbreviated))
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}

// MARK: Shared

private struct EmptyWidget: View {
    let symbol: String
    let title: String
    let detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.secondary).widgetAccentable()
            Spacer(minLength: 0)
            Text(title).font(.headline).lineLimit(2)
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The widget gallery's sample, before Sluice has written anything: in the system's language, as
/// the gallery's names are (the words were Chinese beside English names, VM 12-15).
enum WidgetPreview {
    private static func w(_ key: String) -> String { Bundle.main.localizedString(forKey: key, value: key, table: nil) }
    static var snapshot: WidgetSnapshot {
        let now = Date()
        var words = WidgetSnapshot.Words()
        words.guardTitle = w(words.guardTitle); words.refusals = w(words.refusals); words.latest = w(words.latest)
        words.accountsTitle = w(words.accountsTitle); words.more = w(words.more)
        return WidgetSnapshot(
            written: now,
            guardStatus: GuardWidgetSnapshot(
                title: w("守护中"), subline: w("3 个服务 · 出口一致"), symbol: "checkmark.shield.fill", tone: .ok, refusals: 12,
                services: [.init(id: "claude", name: "Claude", word: w("出口一致"), tone: .ok),
                           .init(id: "chatgpt", name: "ChatGPT", word: w("出口一致"), tone: .ok),
                           .init(id: "gemini", name: "Gemini", word: w("出口一致"), tone: .ok)],
                latest: [.init(id: "1", host: "claude.ai", at: now.addingTimeInterval(-300))],
                quietLine: ""),
            // Both services, so the gallery's medium and large previews show what the widget holds.
            accounts: AccountsWidgetSnapshot(services: [
                .init(id: "chatgpt", name: "ChatGPT", account: "name@example.com", plan: "Plus", status: nil,
                      quotas: [.init(title: w("5 小时"), remaining: 88, resetsAt: now.addingTimeInterval(5400), tone: .accent),
                               .init(title: w("本周"), remaining: 63, resetsAt: now.addingTimeInterval(86400 * 4), tone: .accent)]),
                .init(id: "claude", name: "Claude", account: "name@example.com", plan: "Max", status: nil,
                      quotas: [.init(title: w("5 小时"), remaining: 72, resetsAt: now.addingTimeInterval(7200), tone: .accent),
                               .init(title: w("本周"), remaining: 41, resetsAt: now.addingTimeInterval(86400 * 3), tone: .accent)]),
            ]),
            words: words)
    }
}
