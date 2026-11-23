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
    var level: AppEventLevel
    var title: String
    var hint: String?
    var detail: String?
    var action: AppEventAction?
    var count = 1
    var unread = true
}

/// Low-frequency application events, independent of request and traffic updates.
@MainActor final class AppEvents: ObservableObject {
    static let shared = AppEvents()
    static let limit = 100
    @Published private(set) var items: [AppEvent] = []
    /// The event list is open (from the notice strip, ⌘K or the menu bar).
    @Published var listShown = false {
        didSet { if oldValue, !listShown { listClosedAt = Date() } }
    }
    /// When the list last closed. A click on the strip outside an open popover first closes it
    /// (the system does that), then reaches the strip: toggling then reopened it at once.
    private var listClosedAt = Date.distantPast

    /// Opens the list, or closes it; a click that just closed it does not reopen it.
    func toggleList(now: Date = Date()) {
        if listShown { listShown = false }
        else if now.timeIntervalSince(listClosedAt) > 0.3 { listShown = true }
    }
    var unreadCount: Int { items.filter(\.unread).count }

    @discardableResult
    func post(_ level: AppEventLevel, title: String, hint: String? = nil, detail: String? = nil,
              action: AppEventAction? = nil, key: String? = nil, unread: Bool = true, now: Date = Date()) -> UUID {
        let key = key ?? title
        // Core messages quote node references as the config spells them (percent-encoded).
        let title = readableNodeReferences(in: title)
        let hint = hint.map { readableNodeReferences(in: $0) }
        let detail = detail.map { readableNodeReferences(in: $0) }
        if let index = items.firstIndex(where: { $0.key == key && (0..<60).contains(now.timeIntervalSince($0.date)) }) {
            var event = items.remove(at: index)
            event.date = now
            event.level = level
            event.title = title
            event.hint = hint
            event.detail = detail
            event.action = action ?? event.action
            event.count += 1
            event.unread = unread
            items.insert(event, at: 0)
            return event.id
        }
        var event = AppEvent(id: UUID(), key: key, date: now, level: level, title: title,
                             hint: hint, detail: detail, action: action)
        event.unread = unread
        items.insert(event, at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        return event.id
    }

    func markRead() {
        guard unreadCount > 0 else { return }
        items = items.map { var event = $0; event.unread = false; return event }
    }

    func clear() { items = [] }

    /// Removes the events whose key starts with `prefix` (situations checked again just now:
    /// whatever still holds is posted afresh).
    func remove(keysWithPrefix prefix: String) {
        items.removeAll { $0.key.hasPrefix(prefix) }
    }

    func markRead(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].unread else { return }
        items[i].unread = false
    }

    /// A failed network rollback can leave the Mac with unusable proxy/DNS settings.
    static func needsImmediateAttention(_ message: String) -> Bool {
        ["恢复原网络设置失败", "恢复未完成", "did not exit after SIGKILL"].contains { message.contains($0) }
    }
}

struct AppEventsButton: View {
    @ObservedObject var events: AppEvents
    @EnvironmentObject private var core: Core
    var handlesRequests = false
    var showLogs: (() -> Void)? = nil
    @State private var shown = false
    @State private var hovering = false

    /// A bell the size of the toolbar pills; unread events show as a small count on its corner,
    /// red when one needs attention.
    var body: some View {
        let unread = events.unreadCount
        let urgent = events.items.contains { $0.unread && ($0.level == .error || $0.level == .critical) }
        Button { shown.toggle() } label: {
            Image(systemName: "bell").font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(shown ? DS.accent : DS.ink)
                .frame(width: DS.compactControlHeight + 2, height: DS.compactControlHeight)
                .controlSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), lifted: hovering)
                .overlay(alignment: .topTrailing) {
                    if unread > 0 {
                        Text(unread > 99 ? "99+" : "\(unread)").font(DS.micro).monospacedDigit()
                            .foregroundStyle(.white).padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                            .background(urgent ? DS.fail : DS.accent, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                            .offset(x: 6, y: -6)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
                .animation(DS.spring, value: unread)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(L("事件"))
        .accessibilityValue(unread > 0 ? L("\(unread) 条未读") : "")
        .appHelp("查看状态、警告与错误")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            AppEventsView(events: events) {
                shown = false
                if let showLogs { showLogs() } else { core.requestedPane = .logs }
            }
            .presentationBackground(DS.sheet).environment(\.onCard, true)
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
    let showLogs: () -> Void
    @State private var contentHeight: CGFloat = 340

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("事件").font(DS.labelStrong).foregroundStyle(DS.ink2)
                Spacer()
                Button("全部清除") { events.clear() }.buttonStyle(.plain)
                    .font(DS.smallStrong).foregroundStyle(DS.ink3).disabled(events.items.isEmpty)
            }
            if events.items.isEmpty {
                Text("暂无事件").font(DS.label).foregroundStyle(DS.ink3)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(events.items) { event in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 5) {
                                    Circle().fill(event.level.color).frame(width: 6, height: 6)
                                    Text(L(event.level.title)).foregroundStyle(event.level.color)
                                    Text("·").foregroundStyle(DS.ink3)
                                    Text(event.date, format: .dateTime.month().day().hour().minute().second())
                                        .foregroundStyle(DS.ink3)
                                    if event.count > 1 { Text("×\(event.count)").foregroundStyle(DS.ink3) }
                                }.font(DS.caption)
                                Text(L(event.title)).font(DS.label).foregroundStyle(DS.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let hint = event.hint {
                                    Text(L(hint)).font(DS.small).foregroundStyle(DS.ink2)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if let detail = event.detail {
                                    DisclosureGroup("详情") {
                                        Text(detail).font(DS.code).foregroundStyle(DS.ink2)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }.font(DS.small).tint(DS.ink3)
                                }
                                if let action = event.action {
                                    Button(L(action.title), action: action.perform).font(DS.smallStrong)
                                }
                            }
                            .textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 4)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }.frame(height: min(contentHeight, 340))
                .nestedScroll()
            }
            Button("查看日志", action: showLogs).font(DS.small).buttonStyle(.plain).foregroundStyle(DS.ink3)
        }
        .padding(20).frame(width: 480)
        .onAppear { events.markRead() }
        .onChange(of: events.unreadCount) { _, _ in events.markRead() }
    }
}

/// The main window's one notification area, under the toolbar. Standing conditions come first
/// (another app holds the system proxy), then unread events newest first, each with its fix
/// when there is one. Clicking opens every event. Hidden when there is nothing to say.
struct NoticeStrip: View {
    @EnvironmentObject private var core: Core
    @ObservedObject var events: AppEvents
    /// Just the icon (and how many): the words are in the tooltip and the list.
    var compact = false
    private var shown: Bool { events.listShown }
    private var shownBinding: Binding<Bool> { Binding(get: { events.listShown }, set: { events.listShown = $0 }) }

    struct Item: Identifiable {
        let id: String
        let level: AppEventLevel
        let title: String
        var hint: String?
        var action: AppEventAction?
        /// A condition, not an event: it stays until the condition ends.
        var standing = false
        var eventID: UUID?
    }

    private var items: [Item] { Self.items(core: core, events: events) }

    @MainActor static func items(core: Core, events: AppEvents) -> [Item] {
        // Newest first: the strip shows the latest message, and a condition that has been true
        // for a while never holds the slot against something that just happened.
        var out: [Item] = events.items.filter(\.unread).sorted { $0.date > $1.date }.map {
            Item(id: $0.id.uuidString, level: $0.level, title: L($0.title), hint: $0.hint.map(L), action: $0.action, eventID: $0.id)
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
        let top = Self.shown(items, turn: compact ? 0 : turn) ?? Item(id: "none", level: .status, title: L("没有新通知"))
        // Which one of how many, so a turning strip says there is more to see.
        let position = compact ? (items.isEmpty ? nil : "\(items.count)")
            : items.count > 1 ? "\(((turn % items.count) + items.count) % items.count + 1)/\(items.count)" : nil
        strip(top, position: position)
        .onHover { hovering = $0 }
        .onChange(of: core.requestedEvents) { _, requested in if requested { core.requestedEvents = false; events.listShown = true } }
        .onAppear { if core.requestedEvents { core.requestedEvents = false; events.listShown = true } }
        // A new newest message starts the turn again from it.
        .onChange(of: items.first?.id) { _, _ in turn = 0 }
        .task(id: items.map(\.id)) {
            guard items.count > 1 && !compact else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.turnInterval)
                guard !Task.isCancelled else { return }
                if !hovering && !events.listShown { withAnimation(.easeInOut(duration: 0.3)) { turn += 1 } }
            }
        }
        .animation(.easeInOut(duration: 0.3), value: top.id)
    }

    private func strip(_ top: Item, position: String?) -> some View {
        let tone = top.level == .status || top.level == .info ? DS.ink2 : top.level.color
        // Gives way before the page's own actions: the hint goes first, then the words.
        // In the window toolbar: the words give way (truncate) before anything else; the hint
        // shows on hover and in the list.
        return Group {
            if compact {
                Button { events.toggleList() } label: { row(top, position: position, tone: tone) }
                    .buttonStyle(.plain).accessibilityLabel("通知").accessibilityValue(top.title)
            } else {
                row(top, position: position, tone: tone).contentShape(Capsule())
                    .onTapGesture { events.toggleList() }
            }
        }
        .popover(isPresented: shownBinding, arrowEdge: .bottom) {
            AppEventsView(events: events) { events.listShown = false; core.requestedPane = .logs }
                .presentationBackground(DS.sheet).environment(\.onCard, true)
        }
        .transition(.opacity)
        .appHelp([top.title, top.hint, top.standing ? L("开启 Sluice 的系统代理会替换它") : nil].compactMap { $0 }.joined(separator: "\n"))
    }

    private func row(_ top: Item, position: String?, tone: Color) -> some View {
        let quiet = top.id == "none"
        return HStack(spacing: 7) {
            // The macOS notification bell; with nothing new its badge stays empty and grey.
            Group {
                if quiet {
                    Image(systemName: "bell").symbolRenderingMode(.hierarchical).foregroundStyle(tone)
                } else if top.level == .status {
                    Image(systemName: "bell.badge").symbolRenderingMode(.palette).foregroundStyle(DS.fail, tone)
                } else {
                    Image(systemName: icon(top.level)).symbolRenderingMode(.hierarchical).foregroundStyle(tone)
                }
            }
            .font(.system(size: 12.5, weight: .semibold))
            if !compact {
                Text(top.title).font(quiet ? DS.small : DS.smallStrong).foregroundStyle(quiet ? DS.ink3 : DS.ink)
                    .lineLimit(1).truncationMode(.tail).contentTransition(.opacity)
            }
            if let action = top.action, !compact {
                Button(L(action.title)) { action.perform(); if let id = top.eventID { events.markRead(id) } }
                    .buttonStyle(.plain).font(DS.smallStrong).foregroundStyle(DS.accent)
            }
            if let position {
                Text(verbatim: position).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3).fixedSize()
                    .contentTransition(.numericText())
            }
            if !compact {
                Button { events.toggleList() } label: { Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(DS.ink3).appHelp(L("查看全部事件"))
            }
            if let id = top.eventID, !compact {
                Button { events.markRead(id) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(DS.ink3).appHelp(L("知道了"))
            }
        }
        .padding(.horizontal, 12).frame(height: 30)
        .background {
            if quiet { Capsule().fill(.clear) } else { ZStack { Capsule().fill(DS.surface); Capsule().fill(tone.opacity(0.07)) } }
        }
        .overlay { if !quiet { Capsule().strokeBorder(tone.opacity(0.22), lineWidth: 0.75) } }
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


extension AppEvents {
    /// The title shown for an app status message: the app logs in English (for diagnostics);
    /// the notice strip says it in the interface language. Unknown messages pass through.
    nonisolated static func statusTitle(_ message: String) -> String {
        if message.contains("proxy listening on") {
            return message.replacingOccurrences(of: "HTTP proxy listening on ", with: L("HTTP 代理服务已启动，监听于 "))
                .replacingOccurrences(of: "SOCKS5 proxy listening on ", with: L("SOCKS5 代理服务已启动，监听于 "))
        }
        let table: [(String, String)] = [
            ("system routes and DNS restored", "系统路由和 DNS 已恢复"),
            ("started core as root", "增强模式内核已启动"),
            ("started core ", "代理内核已启动"),
            ("core exited with status 0", "代理内核已停止"),
            ("core exited with status", "代理内核意外退出"),
            ("core process ended", "代理内核已结束"),
            ("attached to existing core", "已连接到正在运行的内核"),
            ("network changed on the same interface", "网络已变化，增强模式已切换到新网关"),
            ("network changed to another interface", "网络已切换，正在重启增强模式"),
            ("network changed; restarting stopped core", "网络已变化，正在重新启动内核"),
            ("network changed; checking egress guard", "网络已变化，正在重新检查出口守护"),
            ("egress guard kill switch on", "出口守护的断网保护已开启"),
            ("egress guard kill switch off", "出口守护的断网保护已关闭"),
            ("egress guard presets applied", "出口守护清单已更新"),
            ("egress guard found unguarded apps", "出口守护发现并加入了新应用"),
            ("egress guard: added ", "出口守护已加入疑似应用"),
        ]
        if message.hasPrefix("egress guard: "), message.contains("without being guarded") { return L("发现未守护的应用访问了守护服务，已临时守护") }
        for (prefix, title) in table where message.hasPrefix(prefix) { return L(title) }
        return message
    }
}
