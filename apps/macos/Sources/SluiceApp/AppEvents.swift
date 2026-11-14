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
        case .info: DS.ok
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
    var unreadCount: Int { items.filter(\.unread).count }

    @discardableResult
    func post(_ level: AppEventLevel, title: String, hint: String? = nil, detail: String? = nil,
              action: AppEventAction? = nil, key: String? = nil, now: Date = Date()) -> UUID {
        let key = key ?? title
        if let index = items.firstIndex(where: { $0.key == key && (0..<60).contains(now.timeIntervalSince($0.date)) }) {
            var event = items.remove(at: index)
            event.date = now
            event.level = level
            event.title = title
            event.hint = hint
            event.detail = detail
            event.action = action ?? event.action
            event.count += 1
            event.unread = true
            items.insert(event, at: 0)
            return event.id
        }
        let event = AppEvent(id: UUID(), key: key, date: now, level: level, title: title,
                             hint: hint, detail: detail, action: action)
        items.insert(event, at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        return event.id
    }

    func markRead() {
        guard unreadCount > 0 else { return }
        items = items.map { var event = $0; event.unread = false; return event }
    }

    func clear() { items = [] }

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

    var body: some View {
        Button { shown.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: events.unreadCount > 0 ? "bell.badge" : "bell")
                Text("事件")
                if events.unreadCount > 0 {
                    Text("\(events.unreadCount)").font(DS.caption).monospacedDigit()
                        .foregroundStyle(DS.accent)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("事件")
        .help("查看状态、警告与错误")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            AppEventsView(events: events) {
                shown = false
                if let showLogs { showLogs() } else { core.requestedPane = .logs }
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
            }
            Button("查看日志", action: showLogs).font(DS.small).buttonStyle(.plain).foregroundStyle(DS.ink3)
        }
        .padding(20).frame(width: 480)
        .onAppear { events.markRead() }
        .onChange(of: events.unreadCount) { _, _ in events.markRead() }
    }
}
