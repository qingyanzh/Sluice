import SluiceMenuKit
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
    /// The level as a judgement (design-system.md 6.4): a warning needs attention, an error is a
    /// problem; information and status are neutral, so they carry no colour of their own.
    var verdict: Verdict {
        switch self {
        case .info, .status: .neutral
        case .warning: .attention
        case .error, .critical: .problem
        }
    }
    var color: Color { verdict.color }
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

extension AppEvent {
    /// The words as drawn: masked by the choice made now (`PrivacyDisplay.redact`), so a toggle
    /// reaches events already listed; the stored notice keeps its own words.
    func title(_ privacy: PrivacyDisplay) -> String { privacy.redact(title) }
    func hint(_ privacy: PrivacyDisplay) -> String? { privacy.redact(hint) }
    func detail(_ privacy: PrivacyDisplay) -> String? { privacy.redact(detail) }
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
    /// The core's problems people closed while they still hold, by key and level: not listed
    /// again until the core reports them cleared or worse (then they are news again). The
    /// activity page still counts them (`hiddenProblemCount`): closing quiets, it does not fix.
    private var dismissed: Set<String> = []
    private var dismissedProblems: [AppEvent] = []
    /// The core's problems people closed that still hold.
    var hiddenProblemCount: Int { dismissedProblems.count }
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
        // Only what may need people's attention lights the bell (`NoticeCatalog.interrupts`).
        let unread = unread && NoticeCatalog.interrupts(notice)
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
        event.unread = unread
        insert(event)
        journal?.record(event, now: now)
        return event.id
    }

    /// Whether an event can be closed: everything but a critical problem of the core's that
    /// still holds (the network left unrestored, say), which stays until it is fixed.
    func canClose(_ event: AppEvent) -> Bool { !(event.key.hasPrefix("core.") && event.resolvedAt == nil && event.level == .critical) }

    /// Closes one event. A problem of the core's that still holds stays closed until it clears.
    func remove(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), canClose(items[index]) else { return }
        let event = items.remove(at: index)
        dismiss(event)
    }

    private func dismiss(_ event: AppEvent) {
        guard event.key.hasPrefix("core."), event.resolvedAt == nil else { return }
        dismissed.insert(Self.dismissKey(event.key, event.level))
        dismissedProblems.append(event)
    }

    private static func dismissKey(_ key: String, _ level: AppEventLevel) -> String { key + "#" + level.rawValue }

    /// The core's current problems. A new one is posted; one still present is updated in
    /// place (not counted again, not unread again); one that is gone is marked recovered.
    func sync(problems: [CoreProblem], now: Date = Date()) {
        var present = Set<String>()
        for problem in problems {
            let notice = NoticeCatalog.notice(for: problem)
            let key = "core." + problem.key
            present.insert(key)
            // Closed by people while it still holds at that level: not posted again.
            if dismissed.contains(Self.dismissKey(key, notice.level)) { continue }
            // 0 is "not known" (a problem read before the core's board timed it), never 1970.
            let known = problem.sinceMs.flatMap { $0 > 0 ? Date(timeIntervalSince1970: Double($0) / 1000) : nil }
            if let index = items.firstIndex(where: { $0.key == key && $0.resolvedAt == nil }) {
                items[index].notice = notice
                // The core's time, once it has one, replaces the first sighting's.
                if let known, known < items[index].date {
                    var event = items.remove(at: index); event.date = known; insert(event)
                }
                continue
            }
            let since = known ?? now
            var event = AppEvent(id: UUID(), key: key, date: min(since, now), notice: notice)
            // The one rule for the bell, for the core's problems too (`NoticeCatalog.interrupts`).
            event.unread = NoticeCatalog.interrupts(notice)
            insert(event)
            journal?.record(event, now: now)
        }
        // A closed problem that cleared is news again the next time it happens.
        dismissed = dismissed.filter { present.contains(String($0.split(separator: "#").first ?? "")) }
        dismissedProblems.removeAll { !present.contains($0.key) }
        for index in items.indices where items[index].key.hasPrefix("core.") && items[index].resolvedAt == nil && !present.contains(items[index].key) {
            items[index].resolvedAt = now
            items[index].unread = false
            journal?.record(items[index], resolved: true, now: now)
        }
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

    /// Clears the list as closing each event does: a problem that still holds stays closed until it
    /// clears; a critical one stays.
    func clear() {
        for event in items where canClose(event) { dismiss(event) }
        items.removeAll { canClose($0) }
    }

    /// Removes the events of these codes, or only those about `subject` (situations checked
    /// again just now: whatever still holds is posted afresh).
    func remove(_ codes: Set<NoticeCode>, subject: String? = nil) {
        let matches = { (event: AppEvent) in codes.contains(event.notice.code) && (subject == nil || event.notice.subject == subject) }
        // Callers re-check situations on every reading; when nothing goes, the list (and every
        // view watching it) is left as it is.
        guard items.contains(where: matches) else { return }
        items.removeAll(where: matches)
    }

    /// The list's order (VM round 13: an error sat fourth, under newer records): warnings and
    /// errors that still hold first, the most severe first and then the newest; then everything
    /// else, newest first.
    static func ordered(_ items: [AppEvent]) -> [AppEvent] {
        func rank(_ level: AppEventLevel) -> Int {
            switch level { case .critical: 0; case .error: 1; case .warning: 2; default: 3 }
        }
        return items.sorted { a, b in
            let (ra, rb) = (rank(a.level), rank(b.level))
            return ra != rb ? ra < rb : a.date > b.date
        }
    }

    func markRead(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].unread else { return }
        items[i].unread = false
    }

}

struct AppEventsView: View {
    @ObservedObject var events: AppEvents
    @PrivacySetting private var privacy
    /// Conditions that hold now (no network, another app's system proxy), above the events: the
    /// toolbar bell shows only their badge, so the list is where they are read.
    var standing: [NoticeStrip.Item] = []
    let showLogs: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var contentHeight: CGFloat = 340
    /// Events whose details are open (the word opens them too, not only the arrow).
    @State private var expanded: Set<UUID> = []
    /// The control with the keyboard focus. Tab follows reading order (VM round 16: the first Tab
    /// landed on the first ×, 全部清除 and 详情 were never reached, and the list did not scroll to
    /// events below the fold): 全部清除, the standing conditions' buttons, each event's 详情, its
    /// action and its ×, then 查看日志. SwiftUI's own order on macOS follows the layout's rows (the
    /// × sits in an event's top row) and skipped the 详情 button, which was `.focusable(false)`.
    @FocusState private var focus: Stop?
    /// Whether the keyboard has moved the focus since the list opened. Opened with the mouse,
    /// nothing has the focus or its ring (VM round 17: SwiftUI handed the first `.focused`
    /// control, 全部清除, the focus as the popover appeared, and drew its ring at once, whatever
    /// `InitialFocusNone` did for AppKit); the first Tab goes to 全部清除 and shows it.
    @State private var keyboard = false

    enum Stop: Hashable {
        case clearAll, standing(String), detail(UUID), action(UUID), close(UUID), logs
        var event: UUID? {
            switch self {
            case .detail(let id), .action(let id), .close(let id): id
            default: nil
            }
        }
    }

    private var listed: [AppEvent] { AppEvents.ordered(events.items.filter { !NoticeStrip.covered($0, by: standing) }) }

    /// Every stop in reading order; a disabled 全部清除 is no stop.
    private var stops: [Stop] {
        Self.readingOrder(clearAll: !events.items.isEmpty, standing: standing.filter { $0.action != nil }.map(\.id),
                          events: listed.map { ($0.id, $0.detail != nil, events.action(of: $0) != nil, events.canClose($0)) })
    }

    static func readingOrder(clearAll: Bool, standing: [String],
                             events: [(id: UUID, detail: Bool, action: Bool, close: Bool)]) -> [Stop] {
        var out: [Stop] = clearAll ? [.clearAll] : []
        out += standing.map { .standing($0) }
        for event in events {
            if event.detail { out.append(.detail(event.id)) }
            if event.action { out.append(.action(event.id)) }
            if event.close { out.append(.close(event.id)) }
        }
        return out + [.logs]
    }

    private func move(by step: Int) {
        let all = stops
        guard !all.isEmpty else { return }
        guard let current = focus, let index = all.firstIndex(of: current) else {
            focus = step > 0 ? all.first : all.last
            return
        }
        focus = all[(index + step + all.count) % all.count]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                // Named as the toolbar item that opens it (通知; it said 事件, VM 12-15).
                Text("通知").font(DS.bodyStrong).foregroundStyle(DS.ink)
                Spacer()
                // An action as every link beside a list's header: theme blue (6.1, class 8).
                Button("全部清除") { events.clear() }
                    .inlineLink().disabled(events.items.isEmpty)
                    .focusable().focused($focus, equals: .clearAll)

            }
            ForEach(standing) { item in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 4) {
                        Circle().fill(item.level.color).frame(width: 6, height: 6)
                        Text(L(item.level.title)).foregroundStyle(item.level.color)
                        Text("·").foregroundStyle(DS.ink2)
                        Text("当前").foregroundStyle(DS.ink2)
                    }.font(DS.footnote)
                    Text(privacy.redact(item.title)).font(DS.body).foregroundStyle(DS.ink).fixedSize(horizontal: false, vertical: true)
                    if let hint = privacy.redact(item.hint) {
                        Text(hint).font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                    if let action = item.action {
                        // The same button as the activity page's problem rows (10.8).
                        Button(L(action.title), action: action.perform).glassButton()
                            .focusable().focused($focus, equals: .standing(item.id))
                    }
                }
                .textSelection(.enabled)
            }
            if !standing.isEmpty { Divider() }
            if events.items.isEmpty {
                Text("暂无事件").font(DS.body).foregroundStyle(DS.ink2)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(listed) { event in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 4) {
                                    Circle().fill(event.level.color).frame(width: 6, height: 6)
                                    Text(L(event.level.title)).foregroundStyle(event.level.color)
                                    Text("·").foregroundStyle(DS.ink2)
                                    // A past moment (design-system.md 6.7): to the minute, today's without
                                    // the date; seconds are noise in a list of what happened.
                                    Text(verbatim: DisplayFormat.moment(event.date))
                                        .foregroundStyle(DS.ink2)
                                        .appHelp(DisplayFormat.dateTime(event.date))
                                    if event.count > 1 { Text("×\(event.count)").foregroundStyle(DS.ink2) }
                                    if let resolved = event.resolvedAt {
                                        Text("·").foregroundStyle(DS.ink2)
                                        // The condition is over: a confirmation that it is fine again.
                                        Text(String(format: L("已恢复 %@"), DisplayFormat.moment(resolved))).foregroundStyle(Verdict.ok.color)
                                    }
                                    Spacer(minLength: 8)
                                    // Each event can be closed; a standing problem stays closed until it clears.
                                    if events.canClose(event) {
                                        Button { withAnimation(reduceMotion ? nil : DS.spring) { events.remove(event.id) } } label: {
                                            Image(systemName: "xmark").font(DS.footnote).fontWeight(.semibold)
                                        }
                                        .buttonStyle(.borderless).foregroundStyle(DS.ink2)
                                        .focusable().focused($focus, equals: .close(event.id))
                                        .actionHelp("关闭", detail: event.key.hasPrefix("core.") && event.resolvedAt == nil ? "问题解决前不再显示" : "")
                                    }
                                }.font(DS.footnote)
                                Text(verbatim: Localization.sentence(event.title(privacy))).font(DS.body).foregroundStyle(event.resolvedAt == nil ? DS.ink : DS.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let hint = event.hint(privacy) {
                                    Text(hint).font(DS.footnote).foregroundStyle(DS.ink2)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if let detail = event.detail(privacy) {
                                    // One button, the arrow and the word: a DisclosureGroup's label
                                    // swallowed the tap on the word (VM round 13).
                                    let open = expanded.contains(event.id)
                                    Button { expanded.formSymmetricDifference([event.id]) } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "chevron.right").font(DS.footnote).fontWeight(.semibold)
                                                .rotationEffect(.degrees(open ? 90 : 0))
                                            Text("详情")
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain).font(DS.body).foregroundStyle(DS.ink2)
                                    .focusable().focused($focus, equals: .detail(event.id))
                                    .accessibilityValue(open ? L("已展开") : L("已收起"))
                                    if open {
                                        // Prose, not code: details are sentences ("变化：新增 1 个节点").
                                        Text(detail).font(DS.footnote).foregroundStyle(DS.ink2)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                if let action = events.action(of: event) {
                                    Button(action.title, action: action.perform).glassButton()
                                        .focusable().focused($focus, equals: .action(event.id))
                                }
                            }
                            .textSelection(.enabled)
                            .id(event.id)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 4)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }.frame(height: min(contentHeight, 340))
                // Overflow shows: a scroller is always drawn when the list is taller than the popover
                // (not `nestedScroll`, which hides it: VM round 14 saw none).
                .scrollIndicators(contentHeight > 340 ? .visible : .automatic)
                // The focused control's event scrolled into view (the scroll view did not follow
                // the focus into its content, VM round 16).
                .onChange(of: focus) { _, stop in
                    guard let id = stop?.event else { return }
                    withAnimation(reduceMotion ? nil : DS.spring) { proxy.scrollTo(id) }
                }
                }
            }
            Button("查看日志", action: showLogs).inlineLink()
                .focusable().focused($focus, equals: .logs)
        }
        // Tab and Shift-Tab walk `stops` in reading order once a control has the focus; the first
        // Tab from nothing goes to the first stop.
        .onKeyPress(keys: [.tab], phases: .down) { press in
            if keyboard { move(by: press.modifiers.contains(.shift) ? -1 : 1) }
            else { keyboard = true; focus = press.modifiers.contains(.shift) ? stops.last : stops.first }
            return .handled
        }
        // Focus that arrives without a key press (SwiftUI's own pick as the list appears) is
        // dropped; the first Tab from nothing (no SwiftUI control focused yet, so no
        // `onKeyPress`) lands on the first stop and from then on rings show.
        .onChange(of: focus) { _, stop in
            guard stop != nil, !keyboard else { return }
            if NSApp.currentEvent?.type == .keyDown {
                keyboard = true
                if stop != stops.first { focus = stops.first }
            } else {
                focus = nil
            }
        }
        .onAppear { keyboard = false; focus = nil }
        .focusEffectDisabled(!keyboard)
        // The content is 448 wide inside the padding, so nothing runs past the popover's edge
        // (VM round 14: 全部清除 was clipped on the right).
        .frame(width: 448, alignment: .leading).padding(16)
        // Opened by the mouse, nothing has the focus or its ring; Tab still moves to the first
        // control and shows it (`InitialFocusNone`).
        .background(InitialFocusNone())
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
    @PrivacySetting private var privacy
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

    /// The words masked by the choice made now (`PrivacyDisplay.redact`).
    private var items: [Item] {
        Self.items(core: core, events: events).map { item in
            Item(id: item.id, level: item.level, title: privacy.redact(item.title), hint: privacy.redact(item.hint), action: item.action,
                 standing: item.standing, eventID: item.eventID, covers: item.covers)
        }
    }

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
        if network.networkDown, core.networkNoticeOut {
            let retry = network.origin != .core || network.conclusion == .disconnected ? nil
                : AppEventAction(title: "重新检测") { Task { await core.recheckNetwork() } }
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
        let top = Self.shown(items, turn: turn) ?? Item(id: "none", level: .status, title: L("暂无新通知"))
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
        .appHelp([top.title, top.hint, top.standing ? L("开启 Sluice 的系统代理将替换其设置") : nil].compactMap { $0 }.joined(separator: "\n"))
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
            // The badge says how serious (the worst item's verdict); with nothing to judge it is
            // the plain unread mark, in the accent (design-system.md 6.4). The bell itself stays
            // the text colour.
            let badge = Self.worst(items)?.color ?? AccentRole.unread.color
            Label("通知", systemImage: "bell.badge")
                .symbolRenderingMode(.palette).foregroundStyle(badge, .primary)
                .accessibilityValue(L("有未读"))
        } else {
            Label("通知", systemImage: "bell").accessibilityValue(L("暂无新通知"))
        }
    }

    /// The most serious of `items` as a verdict: a failure is a problem, a warning or a standing
    /// condition needs attention; nil when nothing needs either.
    static func worst(_ items: [Item]) -> Verdict? {
        if items.contains(where: { $0.level.verdict == .problem }) { return .problem }
        if items.contains(where: { $0.level.verdict == .attention || $0.standing }) { return .attention }
        return nil
    }

    /// The bell alone, the size of the search button beside it; a dot when something is unread.
    private func bell(unread: Bool) -> some View {
        Image(systemName: "bell").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink)
            .frame(width: 18, height: DS.toolbarControlHeight)
            .padding(.horizontal, 12)
            .modifier(OwnCapsuleBefore26())
            .overlay(alignment: .topTrailing) {
                if unread { Circle().fill(AccentRole.unread.color).frame(width: 7, height: 7).padding(.top, 4).padding(.trailing, 8) }
            }
            .accessibilityLabel(L("通知"))
            .accessibilityValue(unread ? L("有未读") : L("暂无新通知"))
    }

    private func message(_ top: Item, position: String?, tone: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon(top.level)).symbolRenderingMode(.hierarchical).foregroundStyle(tone)
                .font(DS.footnote).fontWeight(.semibold)
            Text(top.title).font(DS.bodyStrong).foregroundStyle(DS.ink)
                .lineLimit(1).truncationMode(.tail).contentTransition(.opacity)
            if let action = top.action {
                Button(L(action.title)) { action.perform(); if let id = top.eventID { events.markRead(id) } }
                    .font(DS.bodyStrong).inlineLink()
            }
            if let position {
                Text(verbatim: position).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2).fixedSize()
                    .liveFigure(Double(position.split(separator: "/").first.map(String.init) ?? "") ?? 0)
            }
            if let id = top.eventID {
                Button { events.markRead(id) } label: { Image(systemName: "xmark").font(DS.footnote).fontWeight(.bold) }
                    .buttonStyle(.borderless).foregroundStyle(DS.ink2).actionHelp("好", detail: "")
            }
        }
        .padding(.horizontal, 12).frame(height: DS.toolbarControlHeight)
        // The system's glass, faintly tinted with the state, as a toolbar item; before macOS 26
        // the state's wash on the toolbar's neutral control fill.
        // The plain glass: the symbol carries the state, the glass is not tinted with it (user 12-18).
        .toolbarGlass()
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
        content
    }
}

/// Leaves a popover or window with no focused control when it opens: AppKit gives the first
/// key view the focus, and SwiftUI draws its ring even when the popover was opened with the mouse
/// (VM rounds 13–14: 全部清除, then 重新检测 and the first ×). The SwiftUI host itself becomes
/// first responder, not the window: with the window as responder Tab never reached SwiftUI's
/// focus system and showed no ring (VM round 15); from the host, Tab moves to the first
/// focusable control, which the scroll view brings into view.
struct InitialFocusNone: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // After SwiftUI has made its own choice for the new window.
            // The SwiftUI host this view sits in (a popover's content view is AppKit's frame).
            var host: NSView? = superview
            while let view = host, !String(describing: type(of: view)).contains("HostingView") { host = view.superview }
            let target = host ?? window.contentView
            DispatchQueue.main.async { [weak window, weak target] in
                guard let window, let host = target, window.firstResponder !== host else { return }
                if NSApp.currentEvent?.type != .keyDown { window.makeFirstResponder(host) }
            }
        }
    }
}
