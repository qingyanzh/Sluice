import SwiftUI

enum AppEventLevel: String {
    case info, status, warning, error, critical

    var title: String {
        switch self {
        case .info: "信息"
        case .status: "状态"
        case .warning: "警告"
        case .error: "错误"
        case .critical: "紧急"
        }
    }
    var color: Color {
        switch self {
        case .info: DS.accent
        case .status: DS.ink3
        case .warning: DS.warn
        case .error, .critical: DS.fail
        }
    }
}

struct AppEventAction {
    let title: String
    let perform: @MainActor () -> Void
}

struct AppEvent: Identifiable {
    let id: UUID
    let key: String
    var date: Date
    var notice: AppNotice
    /// A button with its own behaviour; otherwise the notice's standard action.
    var custom: AppEventAction?
    var count = 1
    var unread = true
    /// A core problem that no longer holds: kept in the list, marked recovered.
    var resolvedAt: Date?

    var level: AppEventLevel { resolvedAt == nil ? notice.level : .status }
    var title: String { notice.title }
    var hint: String? { notice.reason }
    var detail: String? { notice.detail }
}

/// Low-frequency application events, independent of request and traffic updates. Every event
/// is a `Notice` from `NoticeCatalog`; the core's problems arrive whole through `sync`.
@MainActor final class AppEvents: ObservableObject {
    // Tests also exercise shared UI actions, without appending their sample notices to the
    // user's real event history. Tests of persistence inject their own temporary journal.
    static let shared = AppEvents(journal: NSClassFromString("XCTestCase") == nil ? .standard : nil)
    /// Where events are also written; only the app's own list has one.
    private let journal: EventJournal?
    init(journal: EventJournal? = nil) { self.journal = journal }
    static let limit = 100
    /// The core's problems that still hold (its problem board), errors first: the one reading
    /// every page uses to say "N problems need attention".
    var standingProblems: [AppEvent] {
        items.filter { $0.key.hasPrefix("core.") && $0.resolvedAt == nil && [.warning, .error, .critical].contains($0.level) }
            .sorted { ($0.level == .warning ? 1 : 0, $1.date) < ($1.level == .warning ? 1 : 0, $0.date) }
    }
    @Published private(set) var items: [AppEvent] = []
    /// The event list is open (from the notice strip, ⌘K or the menu bar).
    @Published var listShown = false {
        didSet { if oldValue, !listShown { listClosedAt = Date() } }
    }
    /// The window whose bell shows the list (its toolbar identifier): the main window and the
    /// panel each have a bell, and one shared flag opened both lists at once, the second
    /// popover taking the click meant for the first (test VM, 2026-12-06).
    @Published var listWindow = MainWindowToolbar.id
    /// When the list last closed. A click on the strip outside an open popover first closes it
    /// (the system does that), then reaches the strip: toggling then reopened it at once.
    private var listClosedAt = Date.distantPast
    /// Carries out a notice's standard action (set by `Core`).
    var perform: (@MainActor (NoticeAction) -> Void)?

    /// Opens the list in `window`, or closes it; a click that just closed it does not reopen it.
    func toggleList(in window: String = MainWindowToolbar.id, now: Date = Date()) {
        if listShown, listWindow == window { listShown = false }
        else if listShown { listWindow = window }
        else if now.timeIntervalSince(listClosedAt) > 0.3 { listWindow = window; listShown = true }
    }
    /// Whether `window`'s bell shows the list.
    func listShown(in window: String) -> Bool { listShown && listWindow == window }
    var unreadCount: Int { items.filter(\.unread).count }

    /// The button an event shows.
    func action(of event: AppEvent) -> AppEventAction? {
        if event.resolvedAt != nil { return nil }
        if let custom = event.custom { return custom }
        guard let action = event.notice.action, let perform else { return nil }
        return AppEventAction(title: action.title) { perform(action) }
    }

    /// Posts a notice. The same code and subject within a minute is one event, counted.
    @discardableResult
    func post(_ notice: AppNotice, action: AppEventAction? = nil, unread: Bool = true, now: Date = Date()) -> UUID {
        var notice = notice
        // Core messages quote node references as the config spells them (percent-encoded).
        notice.title = readableNodeReferences(in: notice.title)
        notice.reason = notice.reason.map { readableNodeReferences(in: $0) }
        let key = notice.key
        if let index = items.firstIndex(where: { $0.key == key && $0.resolvedAt == nil && (0..<60).contains(now.timeIntervalSince($0.date)) }) {
            var event = items.remove(at: index)
            event.date = now
            event.notice = notice
            event.custom = action ?? event.custom
            event.count += 1
            event.unread = unread && event.level != .status
            items.insert(event, at: 0)
            return event.id
        }
        var event = AppEvent(id: UUID(), key: key, date: now, notice: notice, custom: action)
        // A status line (core started, ports, attached) is a record, not news: it goes in the
        // list without lighting the bell, or every launch would leave an unread dot.
        event.unread = unread && event.level != .status
        insert(event)
        journal?.record(event, now: now)
        return event.id
    }

    /// The core's current problems. A new one is posted; one still present is updated in
    /// place (not counted again, not unread again); one that is gone is marked recovered.
    func sync(problems: [CoreProblem], now: Date = Date()) {
        var present = Set<String>()
        for problem in problems {
            let notice = NoticeCatalog.notice(for: problem)
            let key = "core." + problem.key
            present.insert(key)
            if let index = items.firstIndex(where: { $0.key == key && $0.resolvedAt == nil }) {
                items[index].notice = notice
                continue
            }
            let since = problem.sinceMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? now
            let event = AppEvent(id: UUID(), key: key, date: min(since, now), notice: notice)
            insert(event)
            journal?.record(event, now: now)
        }
        for index in items.indices where items[index].key.hasPrefix("core.") && items[index].resolvedAt == nil && !present.contains(items[index].key) {
            items[index].resolvedAt = now
            items[index].unread = false
            journal?.record(items[index], resolved: true, now: now)
        }
    }

    /// A problem that ended the core (its last stderr line): posted like any other notice.
    func postFatal(_ problem: CoreProblem, action: AppEventAction? = nil, now: Date = Date()) {
        post(NoticeCatalog.notice(for: problem), action: action, now: now)
    }

    private func insert(_ event: AppEvent) {
        let at = items.firstIndex { $0.date <= event.date } ?? items.endIndex
        items.insert(event, at: at)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
    }

    func markRead() {
        guard unreadCount > 0 else { return }
        items = items.map { var event = $0; event.unread = false; return event }
    }

    func clear() { items = [] }

    /// Removes the events of these codes, or only those about `subject` (situations checked
    /// again just now: whatever still holds is posted afresh).
    func remove(_ codes: Set<NoticeCode>, subject: String? = nil) {
        let matches = { (event: AppEvent) in codes.contains(event.notice.code) && (subject == nil || event.notice.subject == subject) }
        // Callers re-check situations on every reading; when nothing goes, the list (and every
        // view watching it) is left as it is.
        guard items.contains(where: matches) else { return }
        items.removeAll(where: matches)
    }

    func markRead(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].unread else { return }
        items[i].unread = false
    }

}

struct AppEventsButton: View {
    @ObservedObject var events: AppEvents
    @Environment(Core.self) private var core
    var handlesRequests = false
    var showLogs: (() -> Void)? = nil
    @State private var shown = false
    @State private var hovering = false

    /// A bell the size of the buttons in the dashboard's header row (the system's regular 24 pt,
    /// a circle); unread events show as a small count on its corner, red when one needs attention.
    var body: some View {
        let unread = events.unreadCount
        let urgent = events.items.contains { $0.unread && ($0.level == .error || $0.level == .critical) }
        Button { shown.toggle() } label: {
            Image(systemName: "bell").font(.body)
                .foregroundStyle(shown ? DS.accent : DS.ink)
                .frame(width: DS.controlHeight, height: DS.controlHeight)
                .controlSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), lifted: hovering)
                .overlay(alignment: .topTrailing) {
                    if unread > 0 {
                        Text(unread > 99 ? "99+" : "\(unread)").font(DS.micro).monospacedDigit()
                            .foregroundStyle(.white).padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                            .background(urgent ? DS.fail : DS.accent, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                            .offset(x: 6, y: -6)
                            .transition(.float)
                    }
                }
                .contentShape(ControlShape())
                .animation(DS.spring, value: unread)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(L("事件"))
        .accessibilityValue(unread > 0 ? L("\(unread) 条未读") : "")
        .appHelp("查看状态、警告与错误")
        .solidPopover(isPresented: $shown, arrowEdge: .bottom) {
            AppEventsView(events: events) {
                shown = false
                if let showLogs { showLogs() } else { core.showPanel(.logs) }
            }
        }
        .onChange(of: core.requestedEvents) { _, requested in
            if requested && handlesRequests { core.requestedEvents = false; shown = true }
        }
        .onAppear {
            if core.requestedEvents && handlesRequests { core.requestedEvents = false; shown = true }
        }
    }
}

struct AppEventsView: View {
    @ObservedObject var events: AppEvents
    /// Conditions that hold now (no network, another app's system proxy), above the events: the
    /// toolbar bell shows only their badge, so the list is where they are read.
    var standing: [NoticeStrip.Item] = []
    let showLogs: () -> Void
    @State private var contentHeight: CGFloat = 340

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("事件").font(DS.bodyStrong).foregroundStyle(DS.ink2)
                Spacer()
                Button("全部清除") { events.clear() }.buttonStyle(.plain)
                    .font(DS.bodyStrong).foregroundStyle(DS.ink3).disabled(events.items.isEmpty)
            }
            ForEach(standing) { item in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 4) {
                        Circle().fill(item.level.color).frame(width: 6, height: 6)
                        Text(L(item.level.title)).foregroundStyle(item.level.color)
                        Text("·").foregroundStyle(DS.ink3)
                        Text("当前").foregroundStyle(DS.ink3)
                    }.font(DS.footnote)
                    Text(item.title).font(DS.body).foregroundStyle(DS.ink).fixedSize(horizontal: false, vertical: true)
                    if let hint = item.hint {
                        Text(hint).font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                    if let action = item.action {
                        Button(L(action.title), action: action.perform).font(DS.bodyStrong)
                    }
                }
                .textSelection(.enabled)
            }
            if !standing.isEmpty { Divider() }
            if events.items.isEmpty {
                Text("暂无事件").font(DS.body).foregroundStyle(DS.ink3)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(events.items.filter { !NoticeStrip.covered($0, by: standing) }) { event in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 4) {
                                    Circle().fill(event.level.color).frame(width: 6, height: 6)
                                    Text(L(event.level.title)).foregroundStyle(event.level.color)
                                    Text("·").foregroundStyle(DS.ink3)
                                    // To the minute, and today's without the date: seconds are noise in a list
                                    // of what happened.
                                    Text(event.date, format: Calendar.current.isDateInToday(event.date)
                                         ? .dateTime.hour().minute() : .dateTime.month().day().hour().minute())
                                        .foregroundStyle(DS.ink3)
                                    if event.count > 1 { Text("×\(event.count)").foregroundStyle(DS.ink3) }
                                    if let resolved = event.resolvedAt {
                                        Text("·").foregroundStyle(DS.ink3)
                                        Text(String(format: L("已恢复 %@"), resolved.formatted(.dateTime.hour().minute()))).foregroundStyle(DS.ok)
                                    }
                                }.font(DS.footnote)
                                Text(event.title).font(DS.body).foregroundStyle(event.resolvedAt == nil ? DS.ink : DS.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let hint = event.hint {
                                    Text(hint).font(DS.body).foregroundStyle(DS.ink2)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if let detail = event.detail {
                                    DisclosureGroup("详情") {
                                        Text(detail).font(DS.codeStrong).foregroundStyle(DS.ink2)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }.font(DS.body).tint(DS.ink3)
                                }
                                if let action = events.action(of: event) {
                                    Button(action.title, action: action.perform).font(DS.bodyStrong)
                                }
                            }
                            .textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 4)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }.frame(height: min(contentHeight, 340))
                .nestedScroll()
            }
            Button("查看日志", action: showLogs).font(DS.body).buttonStyle(.plain).foregroundStyle(DS.ink3)
        }
        .padding(16).frame(width: 480)
        .onAppear { events.markRead() }
        .onChange(of: events.unreadCount) { _, _ in events.markRead() }
    }
}

/// The main window's one notification area, under the toolbar. Standing conditions come first
/// (no internet, another app holds the system proxy), then unread events newest first, each with its fix
/// when there is one. Clicking opens every event. Hidden when there is nothing to say.
struct NoticeStrip: View {
    @Environment(Core.self) private var core
    @ObservedObject var events: AppEvents
    /// Just the icon (and how many): the words are in the tooltip and the list.
    var compact = false
    /// A window toolbar item drawn by the system, as Finder's: the bell with its name under it
    /// when the toolbar shows text; unread shows as the bell's badge, in the colour of the most
    /// serious one (a warning or failure amber or red). The words are in the tooltip and the list.
    var toolbarButton = false
    @Environment(\.windowToolbarID) private var window
    private var shown: Bool { events.listShown(in: window) }
    private var shownBinding: Binding<Bool> {
        Binding(get: { events.listShown(in: window) }, set: { if $0 || events.listWindow == window { events.listShown = $0 } })
    }

    struct Item: Identifiable {
        let id: String
        let level: AppEventLevel
        let title: String
        var hint: String?
        var action: AppEventAction?
        /// A condition, not an event: it stays until the condition ends.
        var standing = false
        var eventID: UUID?
        /// The event that announced this condition: while the condition holds, the condition
        /// says it, so the event is not shown a second time.
        var covers: NoticeCode?
    }

    /// Whether `event` repeats a condition shown among `standing`.
    static func covered(_ event: AppEvent, by standing: [Item]) -> Bool {
        event.resolvedAt == nil && standing.contains { $0.covers == event.notice.code }
    }

    private var items: [Item] { Self.items(core: core, events: events) }

    @MainActor static func items(core: Core, events: AppEvents) -> [Item] {
        // Newest first: the strip shows the latest message, and a condition that has been true
        // for a while never holds the slot against something that just happened.
        let standing = standingItems(core: core)
        let out: [Item] = events.items.filter { $0.unread && !covered($0, by: standing) }.sorted { $0.date > $1.date }.map {
            Item(id: $0.id.uuidString, level: $0.level, title: $0.title, hint: $0.hint, action: events.action(of: $0), eventID: $0.id)
        }
        return standing.filter { $0.id == "network-health" } + out + standing.filter { $0.id != "network-health" }
    }

    /// Conditions that hold now, read from their owners.
    @MainActor static func standingItems(core: Core) -> [Item] {
        var out: [Item] = []
        // The network itself is down (layers 1–3 of the core's verdict), once announced: a
        // condition, not an event, in the verdict's words (`Core.networkVerdict`); no card in the
        // page. “重新检测” asks the running core; with no link, or no core to ask, there is none.
        let network = core.networkVerdict
        if network.networkDown, core.networkHealthAnnounced {
            let retry = network.origin != .core || network.conclusion == .disconnected ? nil
                : AppEventAction(title: "重新检测") { Task { await core.checkNetworkHealth() } }
            out.insert(Item(id: "network-health", level: .warning, title: network.title, hint: network.basis,
                            action: retry, standing: true, covers: .networkOffline), at: 0)
        }
        if let other = core.otherSystemProxy, !core.displayedSystemProxyOn {
            // "其他代理 (Surge, 127.0.0.1:6152)" -> "Surge, 127.0.0.1:6152"
            let who = other.replacingOccurrences(of: "其他代理", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " ()（）"))
            out.append(Item(id: "other-proxy", level: .warning, title: L("系统代理正由其他程序使用"), hint: who, standing: true))
        }
        return out
    }

    /// Which of several items is showing; the strip turns through them so a standing
    /// condition never holds it, and a new message comes to the front at once.
    @State private var turn = 0
    @State private var hovering = false
    static let turnInterval: Duration = .seconds(6)

    /// The item shown at `turn`: the newest first, then each in order, round and round.
    static func shown(_ items: [Item], turn: Int) -> Item? {
        items.isEmpty ? nil : items[((turn % items.count) + items.count) % items.count]
    }

    var body: some View {
        let items = items
        // One branch for both, so opening the list (which marks events read) keeps the popover's anchor.
        let top = Self.shown(items, turn: turn) ?? Item(id: "none", level: .status, title: L("没有新通知"))
        // Which one of how many, so a turning strip says there is more to see.
        let position = items.count > 1 ? "\(((turn % items.count) + items.count) % items.count + 1)/\(items.count)" : nil
        strip(top, position: position)
        .onHover { hovering = $0 }
        // Asked from the menu bar or ⌘K: the main window's list.
        .onChange(of: core.requestedEvents) { _, requested in
            if requested, window == MainWindowToolbar.id { core.requestedEvents = false; events.listWindow = window; events.listShown = true }
        }
        .onAppear {
            if core.requestedEvents, window == MainWindowToolbar.id { core.requestedEvents = false; events.listWindow = window; events.listShown = true }
        }
        // A new newest message starts the turn again from it.
        .onChange(of: items.first?.id) { _, _ in turn = 0 }
        .task(id: items.map(\.id)) {
            guard items.count > 1 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.turnInterval)
                guard !Task.isCancelled else { return }
                if !hovering && !events.listShown { withAnimation(.easeInOut(duration: 0.3)) { turn += 1 } }
            }
        }
        .animation(.easeOut(duration: 0.2), value: top.id)
    }

    private func strip(_ top: Item, position: String?) -> some View {
        let tone = top.level == .status || top.level == .info ? DS.ink2 : top.level.color
        // Gives way before the page's own actions: the hint goes first, then the words.
        // In the window toolbar: the words give way (truncate) before anything else; the hint
        // shows on hover and in the list.
        return Group {
            if toolbarButton {
                Button { events.toggleList(in: window) } label: { toolbarLabel(unread: top.id != "none") }
            } else {
                row(top, position: position, tone: tone)
                    .contentShape(Capsule())
                    .onTapGesture { events.toggleList(in: window) }
            }
        }
        .solidPopover(isPresented: shownBinding, arrowEdge: .bottom) {
            AppEventsView(events: events, standing: items.filter(\.standing)) { events.listShown = false; core.showPanel(.logs) }
        }
        .transition(.opacity)
        .appHelp([top.title, top.hint, top.standing ? L("开启 Sluice 的系统代理会替换它") : nil].compactMap { $0 }.joined(separator: "\n"))
    }

    /// Worth words in the toolbar: a warning, a failure, or a standing condition. Anything else
    /// (status, information) is a badge on the bell, read in the list.
    static func speaks(_ item: Item) -> Bool {
        item.standing || [.warning, .error, .critical].contains(item.level)
    }

    @ViewBuilder private func row(_ top: Item, position: String?, tone: Color) -> some View {
        if compact || top.id == "none" || !Self.speaks(top) {
            bell(unread: top.id != "none")
        } else {
            message(top, position: position, tone: tone)
        }
    }

    @ViewBuilder private func toolbarLabel(unread: Bool) -> some View {
        if unread {
            // The badge says how serious; the bell itself stays the text colour.
            let worst = items.contains { [.error, .critical].contains($0.level) } ? DS.fail
                : items.contains { $0.level == .warning || $0.standing } ? DS.warn : DS.accent
            Label("通知", systemImage: "bell.badge")
                .symbolRenderingMode(.palette).foregroundStyle(worst, .primary)
                .accessibilityValue(L("有未读"))
        } else {
            Label("通知", systemImage: "bell").accessibilityValue(L("没有新通知"))
        }
    }

    /// The bell alone, the size of the search button beside it; a dot when something is unread.
    private func bell(unread: Bool) -> some View {
        Image(systemName: "bell").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink)
            .frame(width: 18, height: DS.toolbarControlHeight)
            .padding(.horizontal, 12)
            .modifier(OwnCapsuleBefore26())
            .overlay(alignment: .topTrailing) {
                if unread { Circle().fill(DS.accent).frame(width: 7, height: 7).padding(.top, 4).padding(.trailing, 8) }
            }
            .accessibilityLabel(L("通知"))
            .accessibilityValue(unread ? L("有未读") : L("没有新通知"))
    }

    private func message(_ top: Item, position: String?, tone: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon(top.level)).symbolRenderingMode(.hierarchical).foregroundStyle(tone)
                .font(DS.footnote).fontWeight(.semibold)
            Text(top.title).font(DS.bodyStrong).foregroundStyle(DS.ink)
                .lineLimit(1).truncationMode(.tail).contentTransition(.opacity)
            if let action = top.action {
                Button(L(action.title)) { action.perform(); if let id = top.eventID { events.markRead(id) } }
                    .buttonStyle(.plain).font(DS.bodyStrong).foregroundStyle(DS.accent)
            }
            if let position {
                Text(verbatim: position).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3).fixedSize()
                    .liveFigure(Double(position.split(separator: "/").first.map(String.init) ?? "") ?? 0)
            }
            if let id = top.eventID {
                Button { events.markRead(id) } label: { Image(systemName: "xmark").font(DS.footnote).fontWeight(.bold) }
                    .buttonStyle(InlineIconStyle()).foregroundStyle(DS.ink3).actionHelp("好", detail: "")
            }
        }
        .padding(.horizontal, 12).frame(height: DS.toolbarControlHeight)
        // The system's glass, faintly tinted with the state, as a toolbar item; before macOS 26
        // the state's wash on the toolbar's neutral control fill.
        .toolbarGlass(tint: tone.opacity(0.10))
        .fixedSize(horizontal: false, vertical: true)
    }

    private func icon(_ level: AppEventLevel) -> String {
        switch level {
        case .error, .critical: "xmark.octagon.fill"
        case .warning: "exclamationmark.circle.fill"
        case .info: "checkmark.circle.fill"
        case .status: "bell.badge"
        }
    }
}


/// A capsule of its own only before macOS 26; there the toolbar item's system capsule is it.
private struct OwnCapsuleBefore26: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26, *) { content } else { content.controlSurface(Capsule()) }
    }
}
