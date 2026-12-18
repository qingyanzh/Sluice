import SluiceWidgetShared
import SwiftUI
import WidgetKit

// Sluice's desktop and Notification Center widgets (WidgetKit). The system places, sizes, tints
// and backs them; Sluice only lays out what the app wrote (`WidgetSnapshotStore`). Every word
// and judgement comes from the app (docs/architecture.md section 3, design-system.md 9.4).

#if !WIDGET_RENDER
@main
#endif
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
        // Fine is the quiet state: ink, not green (user 12-18). Colour marks only what needs a look.
        case .ok: .secondary
        case .attention: .orange
        // The app's verdict red (#BB3F44, dark #F08687), not the system red: a ring or dot in the
        // system red read loud, and the ring's pale track turned pink (user 12-18).
        case .problem: Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 0xF0 / 255, green: 0x86 / 255, blue: 0x87 / 255, alpha: 1)
                : NSColor(srgbRed: 0xBB / 255, green: 0x3F / 255, blue: 0x44 / 255, alpha: 1)
        })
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
            FamilyReader { GuardWidgetView(entry: entry, family: $0) }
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
    /// Passed in (`FamilyReader`), so the card can also be drawn outside the desktop
    /// (scripts/ui/widgets.sh renders every size for review).
    let family: WidgetFamily

    var body: some View {
        if let snapshot = entry.snapshot, let state = snapshot.guardStatus {
            let words = snapshot.words
            let stale = Freshness.stale(snapshot, at: entry.date)
            // The refusals are the card's one figure; the state and the services read around it
            // (user 12-17: the large card was a short list over an empty field, the count a
            // corner label).
            switch family {
            case .systemSmall:
                VStack(alignment: .leading, spacing: 2) {
                    title(state, words: words, stale: stale)
                    Spacer(minLength: 0)
                    figure(state, words: words, size: 40)
                    Text(words.refusals).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            case .systemMedium:
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        title(state, words: words, stale: stale)
                        Spacer(minLength: 0)
                        figure(state, words: words, size: 36)
                        Text(words.refusals).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(width: 120, alignment: .leading)
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                    VStack(alignment: .leading, spacing: 0) {
                        serviceRows(state.services, limit: 4, words: words, rowHeight: 22)
                        Spacer(minLength: 4)
                        if !state.latest.isEmpty || !state.quietLine.isEmpty { latestLine(state, words: words) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            default:
                VStack(alignment: .leading, spacing: 12) {
                    title(state, words: words, stale: stale)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        figure(state, words: words, size: 44)
                        Text(words.refusals).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if state.latest.isEmpty && !state.quietLine.isEmpty {
                        Text(state.quietLine).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Divider().opacity(0.6)
                    // Rows sized to the large card: the list fills it instead of a gap under it.
                    serviceRows(state.services, limit: 6, words: words, rowHeight: 38)
                    Spacer(minLength: 0)
                    if !state.latest.isEmpty { latestList(state, words: words) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        } else {
            EmptyWidget(symbol: "shield", title: entry.snapshot?.words.noGuard ?? "未设置出口守护",
                        detail: entry.snapshot?.words.noGuardDetail ?? "在 Sluice 中选择服务并指定允许的出口")
        }
    }

    /// The shield and the card's name, the state under it in the verdict's colour when it is one.
    private func title(_ state: GuardWidgetSnapshot, words: WidgetSnapshot.Words, stale: Bool) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: stale ? "shield.slash" : state.symbol)
                .font(.system(size: 17)).symbolRenderingMode(.hierarchical)
                .foregroundStyle(stale ? .secondary : state.tone.color).widgetAccentable()
            VStack(alignment: .leading, spacing: 1) {
                Text(words.guardTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(stale ? words.notRunning : state.title).font(.headline).lineLimit(1)
                    .foregroundStyle(stale || state.tone == .ok ? .primary : state.tone.color)
                if family == .systemLarge, !stale, !state.subline.isEmpty {
                    Text(state.subline).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    private func figure(_ state: GuardWidgetSnapshot, words: WidgetSnapshot.Words, size: CGFloat) -> some View {
        Text(state.refusals, format: .number)
            .font(.system(size: size, weight: .semibold, design: .rounded))
            .monospacedDigit().minimumScaleFactor(0.6).lineLimit(1)
            .foregroundStyle(state.refusals > 0 ? .primary : .secondary)
            .contentTransition(.numericText())
    }

    /// The services one per line: the tone's dot, the name, and the word when it is not plain.
    @ViewBuilder
    private func serviceRows(_ services: [GuardWidgetSnapshot.Service], limit: Int, words: WidgetSnapshot.Words, rowHeight: CGFloat) -> some View {
        let overflow = services.count > limit
        let shown = Array(services.prefix(overflow ? limit - 1 : limit))
        // A dot only on a service that needs a look; the others keep its place, and with none to
        // mark there is no place, so the names line up with the text above.
        let marks = shown.contains { $0.tone.flagged }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(shown) { service in
                HStack(spacing: 7) {
                    if marks {
                        Circle().fill(service.tone.flagged ? service.tone.color : .clear).frame(width: 6, height: 6).widgetAccentable()
                    }
                    Text(service.name).font(family == .systemLarge ? .body : .subheadline).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(service.word).font(.caption)
                        .foregroundStyle(service.tone.flagged ? service.tone.color : .secondary).lineLimit(1)
                }
                .frame(height: rowHeight)
            }
            if overflow {
                Text(String(format: words.more, services.count - shown.count)).font(.caption).foregroundStyle(.secondary)
                    .frame(height: rowHeight)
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
            // The title only over refusals; the held line alone reads as it is.
            if state.latest.isEmpty {
                Text(state.quietLine).font(.caption).foregroundStyle(.secondary)
            } else {
                Text(words.latest).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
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
            FamilyReader { AccountsWidgetView(entry: entry, family: $0) }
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
    let family: WidgetFamily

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
                HStack(alignment: .top, spacing: 14) {
                    ForEach(services.prefix(2)) { service in
                        ServiceBlock(service: service, family: family, date: entry.date, words: snapshot.words, compact: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        if service.id != services.prefix(2).last?.id { Divider() }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                GeometryReader { room in
                let ring = ServiceBlock.diameter(family: family, height: room.size.height,
                                                 services: services.count, footnotes: footnotes.count)
                VStack(alignment: .leading, spacing: family == .systemLarge ? 14 : 10) {
                    ForEach(services) { service in
                        // Each service its share of the height, its lines spread over it.
                        ServiceBlock(service: service, family: family, date: entry.date, words: snapshot.words,
                                     compact: family == .systemMedium, ring: ring)
                            // Each service in the middle of its share of the height: the card's room
                            // goes round the groups, not into one empty band at the foot (user 12-17).
                            .frame(maxHeight: .infinity, alignment: .center)
                        if service.id != services.last?.id { Divider() }
                    }
                    ForEach(footnotes) { service in
                        Text("\(service.name) · \(service.status ?? "")").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                // One service in the small card sits in its middle; stacked ones share the height.
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: family == .systemSmall ? .leading : .topLeading)
                }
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

/// One service: its name and plan (the account too in the large size), then a ring per quota.
/// A ring is the glance (user 12-17): the share left as the figure inside a thin ring, the
/// window's name and its reset under it, the reset line kept for every ring so they line up.
private struct ServiceBlock: View {
    let service: AccountsWidgetSnapshot.Service
    let family: WidgetFamily
    let date: Date
    let words: WidgetSnapshot.Words
    /// Half a medium widget.
    var compact = false

    /// The ring's size, from `diameter(family:height:services:footnotes:)`.
    var ring: CGFloat? = nil
    private var diameter: CGFloat { ring ?? Self.largest(family) }

    private static func largest(_ family: WidgetFamily) -> CGFloat { family == .systemLarge ? 78 : family == .systemSmall ? 54 : 52 }

    /// The rings as large as the card's height lets them be, never larger than `largest`. A fixed
    /// 78 pt overflowed the real large card (about 345 pt square on the desktop, not the 382 pt
    /// tall one it was drawn at): the heading touched the top and the last reset line was cut
    /// (user 12-18). What a service needs besides its ring: heading (with the account in the large
    /// size), the gap, the ring's foot, the window's name and its reset line.
    static func diameter(family: WidgetFamily, height: CGFloat, services: Int, footnotes: Int) -> CGFloat {
        let n = CGFloat(max(1, services))
        let spacing: CGFloat = family == .systemLarge ? 14 : 10
        let besides: CGFloat = family == .systemLarge ? 34 + 12 + 4 + 18 + 15 : 20 + 8 + 4 + 15 + (family == .systemSmall ? 0 : 14)
        // Between services: a gap, the divider, a gap; each footnote a line and a gap.
        let between = (n - 1) * (spacing * 2 + 1) + CGFloat(footnotes) * (16 + spacing)
        let room = (height - between) / n - besides
        return max(36, min(largest(family), room.rounded(.down)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: family == .systemLarge ? 12 : 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(service.name).font(.headline).lineLimit(1)
                    if let plan = service.plan, family != .systemSmall {
                        Text(plan.prefix(1).uppercased() + plan.dropFirst()).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    // Where the rings are too small to say it inside, once in the heading.
                    if service.status == nil, let left = words.left, diameter < QuotaRing.captionFrom {
                        Text(left).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if family == .systemLarge && !service.account.isEmpty {
                    Text(service.account).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            if let status = service.status {
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(service.quotas.prefix(family == .systemLarge ? 3 : 2)) { quota in
                        QuotaRing(quota: quota, diameter: diameter, resets: words.resets ?? "%@",
                                  showsReset: family != .systemSmall, short: compact, caption: words.left)
                    }
                }
            }
        }
    }
}

private struct QuotaRing: View {
    let quota: AccountsWidgetSnapshot.Quota
    let diameter: CGFloat
    let resets: String
    var showsReset = true
    /// Half a medium widget: a later day by its weekday alone.
    var short = false
    /// What the figure counts (“剩余”), inside the ring where it has room.
    var caption: String? = nil

    /// As the Claude usage rings measure: the line about 8.5% of the ring, the track neutral
    /// grey and plainly a whole circle, the figure and its “%” one size and weight.
    private var line: CGFloat { (diameter * 0.085).rounded() }
    /// From this size the ring has room to say “剩余” under its figure; smaller, the heading says it.
    static let captionFrom: CGFloat = 64
    private var tint: Color { quota.remaining == nil ? .secondary : quota.tone.color }
    /// The whole circle under the arc: one neutral grey under every colour. A colour faded into
    /// the track read as a second colour, pink under red and pale blue under blue (user 12-18).
    private var track: Color { Color.primary.opacity(0.1) }

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Circle().stroke(track, lineWidth: line)
                Circle().trim(from: 0, to: min(1, max(0, (quota.remaining ?? 0) / 100)))
                    .stroke(tint, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .widgetAccentable()
                VStack(spacing: 0) {
                    Text(quota.remaining.map { "\(Int($0.rounded(.down)))%" } ?? "—")
                        .font(.system(size: diameter * 0.23, weight: .semibold))
                        .monospacedDigit().minimumScaleFactor(0.7).lineLimit(1)
                        .contentTransition(.numericText())
                    if let caption, diameter >= Self.captionFrom {
                        Text(caption).font(.system(size: diameter * 0.12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .padding(.horizontal, line + 2)
            }
            .frame(width: diameter, height: diameter)
            .padding(.bottom, 4)
            Text(quota.title).font(diameter >= Self.captionFrom ? .subheadline.weight(.semibold) : .caption.weight(.semibold)).lineLimit(1)
            if showsReset {
                // Kept when there is no reset, so the rings beside it stay level.
                Text(reset ?? " ").font(.caption2).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var reset: String? {
        guard let date = quota.resetsAt, date > Date() else { return nil }
        return String(format: resets, Self.when(date, short: short))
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

/// The size the system gives the widget, handed to its view.
struct FamilyReader<Content: View>: View {
    @Environment(\.widgetFamily) private var family
    @ViewBuilder let content: (WidgetFamily) -> Content
    var body: some View { content(family) }
}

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
