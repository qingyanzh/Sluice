import SluiceWidgetShared
import SwiftUI
import WidgetKit

// Sluice's desktop and Notification Center widgets (WidgetKit). The system places, sizes, tints
// and backs them; Sluice only lays out what the app wrote (`WidgetSnapshotStore`). Every word
// and judgement comes from the app (docs/architecture.md section 3).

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
    private static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let v = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
    /// The app's verdict colours and theme blue, light and dark (`DS.ok`, `warn`, `fail`, `accent`).
    /// Fine is green again (user 12-19: a card all in black and white did not say it protects).
    var color: Color {
        switch self {
        case .ok: Self.pair(0x1E7B22, 0x62D860)
        case .attention: Self.pair(0xD08A1E, 0xF1B866)
        case .problem: Self.pair(0xC93B36, 0xF47A75)
        case .neutral: .secondary
        case .accent: Self.pair(0x3464C1, 0x7DA2FF)
        }
    }
    /// The colour as a plate under white (`PlateTone`): the app's two shades, light from above.
    var plate: LinearGradient {
        let shades: (UInt32, UInt32) = switch self {
        case .ok: (0x46C248, 0x249A31)
        case .attention: (0xF3AE43, 0xD6841A)
        case .problem: (0xF06C66, 0xD4423E)
        case .neutral, .accent: (0xA2A8B1, 0x7A828D)
        }
        return LinearGradient(colors: [Self.pair(shades.0, shades.0), Self.pair(shades.1, shades.1)], startPoint: .top, endPoint: .bottom)
    }
    var mark: String {
        switch self {
        case .ok: "checkmark.circle.fill"
        case .attention: "exclamationmark.triangle.fill"
        case .problem: "xmark.octagon.fill"
        case .neutral, .accent: "circle.dashed"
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
                VStack(alignment: .leading, spacing: 0) {
                    shield(state, stale: stale, size: 38)
                    Spacer(minLength: 0)
                    figure(state, words: words, size: 46)
                    Text(words.refusals).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .overlay(alignment: .topTrailing) { stateWord(state, words: words, stale: stale).font(.headline) }
            case .systemMedium:
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 8) {
                            shield(state, stale: stale, size: 32)
                            stateWord(state, words: words, stale: stale).font(.headline)
                        }
                        Spacer(minLength: 0)
                        figure(state, words: words, size: 46)
                        Text(words.refusals).font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(width: 122, alignment: .leading)
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                    serviceRows(state.services, limit: 4, words: words, rowHeight: 34)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            default:
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center, spacing: 12) {
                        shield(state, stale: stale, size: 46)
                        VStack(alignment: .leading, spacing: 2) {
                            stateWord(state, words: words, stale: stale).font(.title2.weight(.semibold))
                            if !stale, !state.subline.isEmpty {
                                Text(state.subline).font(.callout).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        figure(state, words: words, size: 56)
                        Text(words.refusals).font(.title3).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        if state.latest.isEmpty, !state.quietLine.isEmpty {
                            Text(state.quietLine).font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.trailing)
                        }
                    }
                    Divider().opacity(0.6)
                    // The list takes the room that is left, whatever number of services there is.
                    serviceRows(state.services, limit: state.latest.isEmpty ? 5 : 3, words: words, rowHeight: nil)
                        .frame(maxHeight: .infinity)
                    if !state.latest.isEmpty { latestList(state, words: words) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        } else {
            EmptyWidget(symbol: "shield", title: entry.snapshot?.words.noGuard ?? "未设置出口守护",
                        detail: entry.snapshot?.words.noGuardDetail ?? "在 Sluice 中选择服务并指定允许的出口")
        }
    }

    /// The state as the app's lead mark: its symbol in its colour on a quiet neutral tile (the
    /// gradient tiles read as loud, user 12-19: “彩色图标很难看”).
    private func shield(_ state: GuardWidgetSnapshot, stale: Bool, size: CGFloat) -> some View {
        Image(systemName: stale ? "shield.slash.fill" : state.symbol)
            .font(.system(size: size * 0.5, weight: .semibold)).symbolVariant(.fill)
            .foregroundStyle(stale || state.tone == .neutral ? AnyShapeStyle(.secondary) : AnyShapeStyle(state.tone.color))
            .frame(width: size, height: size)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
            .widgetAccentable()
    }

    private func stateWord(_ state: GuardWidgetSnapshot, words: WidgetSnapshot.Words, stale: Bool) -> some View {
        Text(stale ? words.notRunning : state.title).lineLimit(1).minimumScaleFactor(0.8)
            .foregroundStyle(stale ? AnyShapeStyle(.secondary) : state.tone == .neutral ? AnyShapeStyle(.primary) : AnyShapeStyle(state.tone.color))
    }

    private func figure(_ state: GuardWidgetSnapshot, words: WidgetSnapshot.Words, size: CGFloat) -> some View {
        Text(state.refusals, format: .number)
            .font(.system(size: size, weight: .semibold, design: .rounded))
            .monospacedDigit().minimumScaleFactor(0.6).lineLimit(1)
            .foregroundStyle(state.refusals > 0 ? .primary : .secondary)
            .contentTransition(.numericText())
    }

    /// The services one per line: the app's icon, the name, the state with its mark.
    private func serviceRows(_ services: [GuardWidgetSnapshot.Service], limit: Int, words: WidgetSnapshot.Words, rowHeight: CGFloat?) -> some View {
        let overflow = services.count > limit
        let shown = Array(services.prefix(overflow ? limit - 1 : limit))
        let large = family == .systemLarge
        let icon: CGFloat = large ? 26 : 22
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(shown) { service in
                HStack(spacing: large ? 10 : 8) {
                    if let data = service.icon, let image = NSImage(data: data) {
                        Image(nsImage: image).resizable().interpolation(.high).frame(width: icon, height: icon)
                    } else {
                        Image(systemName: "globe").font(.system(size: icon * 0.62)).foregroundStyle(.secondary).frame(width: icon, height: icon)
                    }
                    Text(service.name).font(large ? .title3 : .body).lineLimit(1)
                    Spacer(minLength: 4)
                    if large || service.tone.flagged {
                        Text(service.word).font(large ? .callout : .caption)
                            .foregroundStyle(service.tone.flagged ? AnyShapeStyle(service.tone.color) : AnyShapeStyle(.secondary)).lineLimit(1)
                    }
                    Image(systemName: service.tone.mark).font(large ? .body : .callout)
                        .foregroundStyle(service.tone.color).widgetAccentable()
                }
                .frame(height: rowHeight)
                .frame(maxHeight: rowHeight == nil ? 46 : nil)
            }
            if overflow {
                Text(String(format: words.more, services.count - shown.count)).font(.callout).foregroundStyle(.secondary)
                    .frame(height: rowHeight).frame(maxHeight: rowHeight == nil ? 46 : nil)
            }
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
            // Services with readings first: one that only says why it has none is a grey line at the
            // foot, never half the card.
            let withReadings = accounts.services.filter { $0.status == nil && !$0.quotas.isEmpty }
            let withoutReadings = accounts.services.filter { $0.status != nil || $0.quotas.isEmpty }
            let services = withReadings.isEmpty ? withoutReadings : withReadings
            switch family {
            case .systemSmall: TightestQuota(service: Self.tightest(services), words: snapshot.words)
            case .systemMedium:
                HStack(alignment: .top, spacing: 16) {
                    ForEach(services.prefix(2)) { service in
                        ServiceBlock(service: service, words: snapshot.words, ring: services.count > 1 ? 66 : 80, large: false, short: services.count > 1)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if service.id != services.prefix(2).last?.id { Divider() }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            default:
                let notes = withReadings.isEmpty ? [] : withoutReadings
                // The largest rings that fit, tried rather than worked out: line heights differ by
                // language, and on the desktop the last line was cut at the card's edge (VM 12-19).
                ViewThatFits(in: .vertical) {
                    ForEach(Array(stride(from: 132, through: 44, by: -4)), id: \.self) { ring in
                        large(services, notes: notes, ring: CGFloat(ring), words: snapshot.words)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if let snapshot = entry.snapshot, snapshot.accounts != nil {
            // The extension is on but nothing is saved yet: say that, not “not enabled” (VM 12-15).
            EmptyWidget(symbol: "person.2", title: snapshot.words.noSavedAccounts, detail: snapshot.words.noSavedAccountsDetail)
        } else {
            EmptyWidget(symbol: "person.2", title: entry.snapshot?.words.noAccounts ?? "未开启账号扩展",
                        detail: entry.snapshot?.words.accountsTitle ?? "账号额度")
        }
    }

    private func large(_ services: [AccountsWidgetSnapshot.Service], notes: [AccountsWidgetSnapshot.Service],
                       ring: CGFloat, words: WidgetSnapshot.Words) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(services) { service in
                ServiceBlock(service: service, words: words, ring: ring, large: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if service.id != services.last?.id { Divider() }
            }
            ForEach(notes) { service in
                Text("\(service.name) · \(service.status ?? "")").font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    /// The service whose quota is nearest its end: the one worth the small card's only ring.
    static func tightest(_ services: [AccountsWidgetSnapshot.Service]) -> AccountsWidgetSnapshot.Service {
        func left(_ service: AccountsWidgetSnapshot.Service) -> Double { service.quotas.compactMap(\.remaining).min() ?? 101 }
        return services.min { left($0) < left($1) } ?? services[0]
    }
}

/// The small card: the service's tightest quota as one large ring, the other in a line under it.
private struct TightestQuota: View {
    let service: AccountsWidgetSnapshot.Service
    let words: WidgetSnapshot.Words
    var body: some View {
        let sorted = service.quotas.sorted { ($0.remaining ?? 101) < ($1.remaining ?? 101) }
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(service.name).font(.headline).lineLimit(1)
                Spacer(minLength: 4)
                if let first = sorted.first { Text(first.title).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
            }
            if let first = sorted.first {
                QuotaRing(quota: first, diameter: 88, caption: words.left)
                if sorted.count > 1 {
                    HStack(spacing: 4) {
                        Text(sorted[1].title).foregroundStyle(.secondary)
                        Text(QuotaRing.percent(sorted[1])).fontWeight(.semibold).monospacedDigit()
                    }
                    .font(.callout).lineLimit(1)
                }
            } else {
                Spacer(minLength: 0)
                Text(service.status ?? "").font(.callout).foregroundStyle(.secondary).lineLimit(3)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One service: its name and plan (the account at the right in the large card), then a ring per
/// quota with its name and reset under it.
private struct ServiceBlock: View {
    let service: AccountsWidgetSnapshot.Service
    let words: WidgetSnapshot.Words
    let ring: CGFloat
    let large: Bool
    /// Half a medium card: a later day by its weekday alone.
    var short = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(service.name).font(large ? .title3.weight(.semibold) : .headline).lineLimit(1)
                if let plan = service.plan {
                    Text(plan.prefix(1).uppercased() + plan.dropFirst()).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if large, !service.account.isEmpty {
                    Text(service.account).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            if let status = service.status {
                Text(status).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(service.quotas.prefix(large ? 3 : 2)) { quota in
                        VStack(spacing: 0) {
                            QuotaRing(quota: quota, diameter: ring, caption: words.left).padding(.bottom, 6)
                            Text(quota.title).font(large ? .body.weight(.semibold) : .callout.weight(.semibold)).lineLimit(1)
                            // Kept when there is no reset, so the rings beside it stay level.
                            Text(reset(quota) ?? " ").font(large ? .caption : .caption2).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private func reset(_ quota: AccountsWidgetSnapshot.Quota) -> String? {
        guard let date = quota.resetsAt, date > Date() else { return nil }
        return String(format: words.resets ?? "%@", Self.when(date, short: short, locale: words.locale.map(Locale.init(identifier:)) ?? .current))
    }

    /// A time today, else the weekday and time: a moment, not a countdown that is stale the
    /// minute after the widget is drawn.
    static func when(_ date: Date, short: Bool = false, locale: Locale = .current) -> String {
        Calendar.current.isDateInToday(date) ? date.formatted(.dateTime.hour().minute().locale(locale))
            : short ? date.formatted(.dateTime.weekday(.abbreviated).locale(locale))
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute().locale(locale))
    }
}

/// What is left of a quota: a ring and the figure large inside it (user 12-19: a little thinner
/// than 11.5 % of its width).
private struct QuotaRing: View {
    let quota: AccountsWidgetSnapshot.Quota
    let diameter: CGFloat
    /// What the figure counts (“剩余”), where the ring has room for it.
    var caption: String? = nil

    static func percent(_ quota: AccountsWidgetSnapshot.Quota) -> String {
        quota.remaining.map { "\(Int($0.rounded(.down)))%" } ?? "—"
    }
    private var line: CGFloat { (diameter * 0.09).rounded() }

    var body: some View {
        let share = min(1, max(0, (quota.remaining ?? 0) / 100))
        ZStack {
            // One neutral grey under every colour: a colour faded into the track read as a second
            // one (user 12-18).
            Circle().stroke(Color.primary.opacity(0.1), lineWidth: line)
            Circle().trim(from: 0, to: share)
                .stroke(quota.remaining == nil ? Color.secondary : quota.tone.color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .widgetAccentable()
            VStack(spacing: -1) {
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text(quota.remaining.map { "\(Int($0.rounded(.down)))" } ?? "—")
                        // Three digits (100) take less height, not an ellipsis.
                        .font(.system(size: diameter * ((quota.remaining ?? 0) >= 100 ? 0.26 : 0.32), weight: .semibold, design: .rounded)).monospacedDigit().fixedSize()
                        .contentTransition(.numericText())
                    if quota.remaining != nil {
                        Text(verbatim: "%").font(.system(size: diameter * 0.14, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                if let caption, diameter >= 80 {
                    Text(caption).font(.system(size: max(10, diameter * 0.12))).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .fixedSize()
        }
        .padding(line / 2)
        .frame(width: diameter, height: diameter)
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
