import AppKit
import SwiftUI

/// One row of the dashboard's request tables, recent or open.
///
/// A reference type on purpose: SwiftUI's `Table` keeps, for every row it has inserted, the
/// whole data array of that moment. With value rows, a list that gains a few rows a second
/// held hundreds of copies of 2000 rows (about 800 MB); as references each old array is
/// only pointers, and `DashboardRows` hands the same row back while its data is unchanged.
final class DashboardRequest: Identifiable, Equatable {
    static func == (a: DashboardRequest, b: DashboardRequest) -> Bool { a === b }

    let id: String
    let number: UInt64
    let time: String
    let process: String?
    let target: String
    let source: String
    let network: String
    let rule: String
    let policy: String
    let outbound: String
    let up: UInt64
    let down: UInt64
    var startMs: Int64 = 0
    var endMs: Int64?
    var pid: Int?
    var url: String?
    /// The recent-request id whose HTTP details the core kept.
    var httpID: Int?
    var remote: String?
    var country: String?
    var asn: Int?
    /// Current rates in bytes per second; shown only while `open`.
    var rateUp: UInt64 = 0
    var rateDown: UInt64 = 0
    var peakUp: UInt64 = 0
    var peakDown: UInt64 = 0
    var ruleMs: Int?
    var connectMs: Int?
    var notes: [ConnectionNote] = []
    var open = false

    /// The sidebar's grouping keys, worked out once per row: filtering, grouping and the
    /// sidebar read them for every row on every redraw.
    private(set) var application = ""
    private(set) var host = ""
    /// The searchable fields joined by a separator no query contains, so one search covers them all.
    private var searchText = ""
    var processPath: String?
    var clientIdentity: String? { AppNames.identity(process, path: processPath) }
    static func clientAddress(_ source: String?) -> String {
        guard let source, !source.isEmpty else { return "—" }
        return URLComponents(string: "tcp://" + source)?.host ?? source
    }

    init(_ request: Connection) {
        id = "recent:\(request.id)"; number = UInt64(max(0, request.id)); time = request.time
        process = request.process; processPath = request.processPath; target = request.target; source = request.src ?? "—"
        network = request.proto; rule = request.rule; policy = request.policyChain; outbound = request.outbound
        up = request.up ?? 0; down = request.down ?? 0
        startMs = request.startMs; endMs = request.endMs; pid = request.pid; url = request.url
        httpID = request.hasHTTP ? request.id : nil; remote = request.remote; country = request.country; asn = request.asn
        open = request.endMs == nil && request.outbound != "REJECT"
        rateUp = open ? request.rateUp ?? 0 : 0; rateDown = open ? request.rateDown ?? 0 : 0
        peakUp = request.peakUp; peakDown = request.peakDown; ruleMs = request.ruleMs; connectMs = request.connectMs; notes = request.notes
        keys()
    }
    init(_ request: ActiveConnection) {
        id = "active:\(request.id)"; number = request.id
        time = Date(timeIntervalSince1970: Double(request.startMs) / 1000).formatted(date: .omitted, time: .standard)
        process = request.process; processPath = request.processPath; target = request.target; source = request.src ?? "—"
        network = request.network; rule = request.rule; policy = request.policyChain; outbound = request.outbound
        up = request.up; down = request.down
        startMs = Int64(request.startMs); pid = request.pid; rateUp = request.rateUp; rateDown = request.rateDown; open = true
        peakUp = request.peakUp; peakDown = request.peakDown
        keys()
    }
    private func keys() {
        application = ApplicationRequestFilter.key(clientIdentity)
        host = URLComponents(string: "tcp://" + target)?.host ?? target
        searchText = [target, application, process ?? "", policy, rule, outbound, source, url ?? ""].joined(separator: "\u{0}")
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || (!query.contains("\u{0}") && searchText.localizedCaseInsensitiveContains(query))
    }

    /// "DOMAIN-SUFFIX" and "apple.com" from "DOMAIN-SUFFIX,apple.com".
    var ruleType: String { rule.split(separator: ",", maxSplits: 1).first.map(String.init) ?? rule }
    var ruleValue: String { rule.split(separator: ",", maxSplits: 1).dropFirst().first.map(String.init) ?? "" }

    /// Milliseconds since it opened, until it closed (or now while open).
    func duration(now: Date = Date()) -> Int64? {
        guard startMs > 0 else { return nil }
        let end = endMs ?? (open ? Int64(now.timeIntervalSince1970 * 1000) : startMs)
        return max(0, end - startMs)
    }
    var durationSort: Int64 { duration() ?? -1 }
    /// Rates sort below every open connection once it ended (a finished request has none).
    var rateUpSort: Int64 { open ? Int64(rateUp) : -1 }
    var rateDownSort: Int64 { open ? Int64(rateDown) : -1 }

    /// "2.1 MB/s" while open, "—" once it ended.
    static func rateText(_ bytesPerSecond: UInt64, open: Bool) -> String {
        open ? "\(formatBytes(Double(bytesPerSecond)))/s" : "—"
    }

    static func durationText(_ ms: Int64?) -> String {
        guard let ms else { return "—" }
        if ms < 1000 { return "\(ms) ms" }
        let s = ms / 1000
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min \(s % 60) s" }
        return "\(s / 3600) h \((s % 3600) / 60) min"
    }

    /// The protocol as a request list shows it: HTTPS for CONNECT tunnels, HTTP for plain requests.
    var protocolTag: String { network.uppercased() }
    var displayURL: String { url ?? target }
}

/// Rows for the request tables, rebuilt only where the core's data changed.
@MainActor final class DashboardRows {
    private struct Cache<Source: Equatable & Identifiable> {
        var sources: [Source] = []
        var rows: [DashboardRequest] = []
        private var byID: [Source.ID: (source: Source, row: DashboardRequest)] = [:]

        mutating func update(_ next: [Source], make: (Source) -> DashboardRequest) -> [DashboardRequest] {
            if next == sources { return rows }
            var kept: [Source.ID: (source: Source, row: DashboardRequest)] = .init(minimumCapacity: next.count)
            rows = next.map { item in
                let entry = byID[item.id].flatMap { $0.source == item ? $0 : nil } ?? (source: item, row: make(item))
                kept[item.id] = entry
                return entry.row
            }
            byID = kept
            sources = next
            return rows
        }
    }

    private var recentCache = Cache<Connection>()
    private var activeCache = Cache<ActiveConnection>()

    func recent(_ connections: [Connection]) -> [DashboardRequest] {
        recentCache.update(connections) { DashboardRequest($0) }
    }

    func active(_ connections: [ActiveConnection]) -> [DashboardRequest] {
        activeCache.update(connections) { DashboardRequest($0) }
    }
}

extension RequestFacts {
    init(dashboard r: DashboardRequest) {
        self.init(r, active: r.id.hasPrefix("active:"))
        url = r.url; httpID = r.httpID
    }
}

/// The protocol badge: neutral; the word itself tells TCP, UDP, HTTP and HTTPS apart.
struct ProtocolBadge: View {
    let text: String
    @Environment(\.backgroundProminence) private var prominence
    var body: some View {
        let selected = prominence == .increased
        Text(text.uppercased()).font(DS.tag)
            .foregroundStyle(selected ? .white : DS.ink2).padding(.horizontal, 6).frame(height: 18)
            .background(selected ? Color.white.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous))
            .overlay { if !selected { RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 0.75) } }
            .fixedSize()
    }
}

/// A request's state as a dot: green while open, red when rejected, grey once finished.
/// Finished is the common case, so it stays quiet and the exceptions stand out.
struct RequestStatusDot: View {
    let row: DashboardRequest
    @Environment(\.backgroundProminence) private var prominence
    var body: some View {
        let (tone, text): (Color, String) = row.outbound == "REJECT" ? (DS.fail, "已拒绝") : row.open ? (DS.accent, "进行中") : (DS.ink3.opacity(0.55), "已完成")
        Circle().fill(prominence == .increased ? Color.white.opacity(row.open || row.outbound == "REJECT" ? 1 : 0.6) : tone).frame(width: 6, height: 6).appHelp(L(text)).accessibilityLabel(L(text))
    }
}

/// A URL or host:port with the host in ink and the scheme, port and path quiet, so a
/// column of them reads by host.
struct URLText: View {
    let text: String
    @Environment(\.backgroundProminence) private var prominence
    var body: some View {
        let parts = Self.split(text)
        let quiet = OnSelection.soft(DS.ink3, prominence), main = OnSelection.ink(DS.ink, prominence)
        (Text(parts.0).foregroundStyle(quiet) + Text(parts.1).foregroundStyle(main) + Text(parts.2).foregroundStyle(quiet))
            .lineLimit(1).truncationMode(.middle)
    }

    /// Scheme, host and the rest: "https://" "a.com" "/x?y", or "" "a.com" ":443".
    static func split(_ text: String) -> (String, String, String) {
        var rest = Substring(text)
        var scheme = ""
        if let range = rest.range(of: "://") { scheme = String(rest[..<range.upperBound]); rest = rest[range.upperBound...] }
        let host: Substring
        if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") { host = rest[...close] }
        else { host = rest.prefix { $0 != ":" && $0 != "/" && $0 != "?" } }
        guard !host.isEmpty else { return ("", text, "") }
        return (scheme, String(host), String(rest[host.endIndex...]))
    }
}

/// A figure in a table: monospaced digits, secondary ink.
struct FigureText: View {
    let text: String
    var body: some View { Text(text).monospacedDigit().cellForeground(DS.ink2, soft: true) }
}

/// A rule as "TYPE value": the type in a small tag, the value as plain text.
struct RuleCell: View {
    let type: String
    let value: String
    var body: some View {
        // On the value's baseline, and always a full text line tall: a type alone (FINAL) would
        // otherwise make a shorter cell that sits above the row's other columns. The value names
        // the rule and the type only qualifies it, so in a narrow column the type gives way first
        // (it stays in the tooltip) instead of squeezing the value to a few letters.
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            RuleTypeTag(type: type, compact: true)
            valueText.layoutPriority(1)
        }
        .appHelp(value.isEmpty ? type : "\(type),\(value)")
    }

    private var valueText: some View {
        let shown = RuleCell.displayValue(type: type, value: value)
        return Text(shown.isEmpty ? "\u{200B}" : shown).lineLimit(1).truncationMode(.middle).cellForeground(DS.ink)
    }
}


extension RuleCell {
    /// Region codes read the same in every rule type. GeoIP takes country codes and the kernel
    /// reports them upper-case (`CN`); GeoSite category names are lower-case by convention, so
    /// the same region inside one (`cn`, `geolocation-!cn`, `steam@cn`) is shown upper-case too.
    /// Display only: the rule text itself, used to find and edit the rule, is unchanged.
    static func displayValue(type: String, value: String) -> String {
        switch type.uppercased() {
        case "GEOIP", "SRC-GEOIP": return value.uppercased()
        case "GEOSITE":
            var out = "", segment = ""
            func flush() {
                let letters = segment.drop(while: { $0 == "!" })
                let isRegion = letters.count == 2 && letters.allSatisfy { $0.isASCII && $0.isLetter }
                out += isRegion ? segment.uppercased() : segment
                segment = ""
            }
            for ch in value {
                if ch == "-" || ch == "@" || ch == "," { flush(); out.append(ch) } else { segment.append(ch) }
            }
            flush()
            return out
        default: return value
        }
    }
}

/// The client column: the app's icon and name.
struct ClientCell: View {
    let process: String?
    var body: some View {
        HStack(spacing: 7) {
            Image(nsImage: AppNames.icon(process)).resizable().interpolation(.high).frame(width: 17, height: 17)
            Text(verbatim: ApplicationRequestFilter.key(process)).lineLimit(1).truncationMode(.tail).cellForeground(DS.ink)
        }
        .appHelp(AppNames.path(process) ?? AppNames.explanation(process) ?? process ?? "")
    }
}

/// The dashboard's detail panel under the request table: a header with the request's
/// actions, then General, the HTTP headers and the HTTP bodies in tabs.
struct DashboardDetailPanel: View {
    @Environment(\.pageActive) private var pageActive
    enum Tab: String, CaseIterable, Identifiable {
        case general, timing, requestHeaders, responseHeaders, requestBody, responseBody
        var id: Self { self }
        var title: String {
            switch self {
            case .general: "概要"
            case .timing: "时序与备注"
            case .requestHeaders: "请求头"
            case .responseHeaders: "响应头"
            case .requestBody: "请求正文"
            case .responseBody: "响应正文"
            }
        }
        var needsHTTP: Bool { self != .general && self != .timing }
    }

    @Environment(Core.self) private var core
    let row: DashboardRequest
    let active: Bool
    var filter: ((RequestIntent) -> Void)?
    @State private var tab: Tab

    init(row: DashboardRequest, active: Bool, filter: ((RequestIntent) -> Void)? = nil, initialTab: Tab = .general, initialExchange: HTTPExchange? = nil) {
        self.row = row; self.active = active; self.filter = filter
        _tab = State(initialValue: initialTab)
        _exchange = State(initialValue: initialExchange)
    }
    @State private var exchange: HTTPExchange?
    @State private var exchangeError: String?
    /// What a replay answered.
    @State private var replayNote: String?
    /// The overview's width: two columns from 640 pt.
    @State private var generalWidth: CGFloat = 800

    var body: some View {
        let facts = RequestFacts(dashboard: row)
        VStack(alignment: .leading, spacing: 0) {
            header(facts)
            HStack(spacing: 2) {
                ForEach(Tab.allCases) { item in
                    let enabled = !item.needsHTTP || row.httpID != nil
                    Button { tab = item } label: {
                        Text(L(item.title)).font(tab == item ? DS.smallStrong : DS.small)
                            .foregroundStyle(tab == item ? DS.ink : enabled ? DS.ink2 : DS.ink3.opacity(0.7))
                            .padding(.horizontal, 12).frame(height: 24)
                            .background {
                                if tab == item {
                                    SelectionFill(shape: RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous))
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!enabled)
                    .appHelp(enabled ? "" : L("只有明文 HTTP 或经 MITM 解密的请求才有这一项"))
                }
                Spacer()
            }
            .padding(2).controlSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), interactive: false)
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.bottom, 10)
            ScrollView {
                Group {
                    switch tab {
                    case .general: general(facts)
                    case .timing: timing
                    case .requestHeaders: headers(exchange?.requestHeaders)
                    case .responseHeaders: headers(exchange?.responseHeaders)
                    case .requestBody: bodyView(exchange?.requestBody)
                    case .responseBody: bodyView(exchange?.responseBody)
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: "\(row.id)|\(row.httpID ?? -1)|\(row.open)|\(pageActive)|\(core.controlGeneration)") {
            guard pageActive else { return }
            exchange = nil; exchangeError = nil
            if row.httpID == nil, tab.needsHTTP { tab = .general }
            guard let id = row.httpID else { return }
            await HTTPExchangeRefresh.run(fetch: { try await core.httpExchange(connection: id) },
                                          keepRefreshing: { row.open }, receive: { exchange = $0; exchangeError = nil },
                                          failed: { exchangeError = ($0 as? APIError)?.status == 404 ? L("内核已不再保留这个请求的 HTTP 详情") : $0.localizedDescription })
        }
    }

    // One type scale throughout: the host at 15 pt, everything else 13 pt with 12 pt captions;
    // labels quiet, values in ink, addresses and paths monospaced.

    private func header(_ facts: RequestFacts) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(nsImage: AppNames.icon(row.process)).resizable().interpolation(.high).frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    let parts = RequestFacts.split(row.target)
                    (Text(parts.host).foregroundStyle(DS.ink) + Text(parts.port.map { ":\($0)" } ?? "").foregroundStyle(DS.ink3))
                        .font(DS.heading).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    HStack(spacing: 6) {
                        Text(verbatim: facts.applicationName).lineLimit(1)
                        dot; Text(verbatim: exchange?.method ?? row.protocolTag)
                        if let status = exchange?.status { dot; Text(verbatim: "\(status)").foregroundStyle(status >= 400 ? DS.fail : DS.ink2) }
                        dot; Text(verbatim: row.time).monospacedDigit()
                        dot; Text(verbatim: DashboardRequest.durationText(row.duration())).monospacedDigit()
                    }.font(DS.caption).foregroundStyle(DS.ink2)
                }
                Spacer(minLength: 8)
                status
            }
            routeStrip
            actions(facts)
        }
        .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 10)
    }

    private var dot: some View { Text(verbatim: "·").foregroundStyle(DS.ink3) }

    /// How it was routed, read left to right: the rule, each policy group, the outbound.
    private var routeStrip: some View {
        // Each hop once, however the policy text already names the outbound.
        let chain = (row.policy.components(separatedBy: "→") + [row.outbound])
            .map { subscriptionNodeLabel($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
            .reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }
        // Every hop opens where it is changed: the rule on the rules page, a group on the
        // strategy page (from the panel window too).
        return HStack(spacing: 8) {
            Button {
                core.perform(.showRule(row.rule))
                AppWindows.showPane?(.rule)
            } label: { RuleCell(type: row.ruleType, value: row.ruleValue).fixedSize() }
                .buttonStyle(PressableStyle()).actionHelp("在规则页查看", detail: row.rule)
            ForEach(chain.indices, id: \.self) { i in
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(DS.ink3)
                if i == chain.count - 1 {
                    OutboundTag(name: row.outbound)
                } else {
                    Button { AppWindows.showPane?(.policy) } label: {
                        Text(chain[i]).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(PressableStyle()).actionHelp("在策略页查看", detail: chain[i])
                }
            }
            Spacer(minLength: 0)
        }
        .font(DS.small)
        .padding(.horizontal, 10).frame(height: 30)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
        .appHelp(row.rule)
    }

    /// Everything one can do with the request, in one row.
    private func actions(_ facts: RequestFacts) -> some View {
        let canClose = core.state == .running && facts.activeID != nil
        let rules = RequestMenu.ruleEntries(for: facts, policies: core.requestRulePolicies, enabled: core.canChangeProfile)
        return HStack(spacing: 8) {
            Menu { RequestMenuItems(entries: RequestMenu.copyEntries(for: facts)) { core.perform($0) } } label: { Label("复制", systemImage: "doc.on.doc") }
                .fixedSize()
            if !rules.isEmpty {
                Menu { RequestMenuItems(entries: rules) { core.perform($0) } } label: { Label("新建规则", systemImage: "plus.rectangle.on.rectangle") }
                    .fixedSize().appHelp(L("用这个请求的域名、IP、端口或应用新建规则，排在规则开头"))
            }
            if let filter {
                Menu {
                    Button("只看此主机的请求") { filter(.filterHost(facts.host)) }
                    Button("只看此应用的请求") { filter(.filterApplication(facts.application)) }
                } label: { Label("筛选", systemImage: "line.3.horizontal.decrease") }.fixedSize()
            }
            if let exchange, exchange.canReplay {
                Button { copyText(exchange.curlCommand) } label: { Label("复制 cURL", systemImage: "terminal") }.fixedSize()
                Button { Task { replayNote = await core.replay(exchange) } } label: { Label("重放", systemImage: "arrow.clockwise") }.fixedSize()
                    .appHelp(L("用同样的方法、头和正文再发一次这个请求"))
            }
            if let path = row.processPath {
                Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } label: { Label("在访达中显示", systemImage: "folder") }
                    .fixedSize().appHelp(path)
            }
            if let id = facts.activeID {
                Button(role: .destructive) { core.closeConnection(id) } label: { Label("断开", systemImage: "xmark.circle") }.disabled(!canClose).fixedSize()
            }
            if let replayNote { Text(replayNote).font(DS.caption).foregroundStyle(DS.ink2).lineLimit(1) }
            Spacer(minLength: 0)
        }
        .labelStyle(.titleAndIcon).controlSize(.small).glassButton()
    }

    private var status: some View {
        let (text, tone): (String, Color) = row.outbound == "REJECT" ? ("已拒绝", DS.fail)
            : row.open ? ("进行中", DS.accent) : ("已完成", DS.ink3)
        return HStack(spacing: 6) {
            Circle().fill(tone).frame(width: 6, height: 6)
            Text(L(text)).font(DS.smallStrong)
        }
        .padding(.horizontal, 10).frame(height: 24)
        .tagWash(tone == DS.ink3 ? nil : tone, capsule: true)
    }

    // MARK: General

    /// Two even columns (where the request went and how; who sent it and how much), one
    /// column when narrow.
    private func general(_ facts: RequestFacts) -> some View {
        let left = VStack(alignment: .leading, spacing: 12) {
            group("连接") {
                field("目标") { Text(row.target).font(DS.code) }
                field("远端") { Text(remoteText).font(row.remote == nil ? DS.small : DS.code) }
                field("地区") { Text(regionText + (row.asn.map { " · AS\($0)" } ?? "")) }
                field("协议") { Text(row.network.uppercased()) }
                if let url = row.url ?? exchange.map({ _ in row.displayURL }) { field("URL") { URLText(text: url).lineLimit(3) } }
            }
            group("路由") {
                field("规则") { RuleCell(type: row.ruleType, value: row.ruleValue) }
                field("策略") { Text(subscriptionNodeLabel(row.policy.components(separatedBy: " → ").first ?? row.policy)) }
                field("出站") { OutboundTag(name: row.outbound) }
                if row.httpID != nil {
                    field("HTTP") { HStack(spacing: 6) { Text(exchange?.method ?? "…"); httpStatus; Text(exchange?.durationMs.map { "\($0) ms" } ?? "").foregroundStyle(DS.ink2) } }
                }
            }
        }
        let right = VStack(alignment: .leading, spacing: 12) {
            group("来源") {
                field("应用") {
                    HStack(spacing: 6) {
                        Image(nsImage: AppNames.icon(row.process)).resizable().frame(width: 16, height: 16)
                        Text(verbatim: facts.applicationName)
                    }
                }
                field("进程") { Text((row.process?.split(separator: "/").last.map(String.init) ?? "—") + (row.pid.map { "  ·  PID \($0)" } ?? "")).monospacedDigit() }
                if let path = row.processPath { field("路径") { Text(path).font(DS.codeSecondary).foregroundStyle(DS.ink2) } }
                field("本机") { Text(row.source).font(DS.code) }
            }
            group("流量") {
                field("上传") { Text(formatBytes(Double(row.up))).monospacedDigit() }
                field("下载") { Text(formatBytes(Double(row.down))).monospacedDigit() }
                field("峰值") { Text(peakText).monospacedDigit() }
                if row.open {
                    field("当前") { Text("↑ \(formatBytes(Double(row.rateUp)))/s   ↓ \(formatBytes(Double(row.rateDown)))/s").monospacedDigit() }
                }
                field("开始") { Text(startText).monospacedDigit() }
                field("时长") { Text(DashboardRequest.durationText(row.duration())).monospacedDigit() }
            }
        }
        return Group {
            if generalWidth >= 640 {
                HStack(alignment: .top, spacing: 12) {
                    left.frame(maxWidth: .infinity, alignment: .topLeading)
                    right.frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) { left; right }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { generalWidth = $0 }
    }

    private var peakText: String {
        guard row.peakUp > 0 || row.peakDown > 0 else { return "—" }
        return "↑ \(formatBytes(Double(row.peakUp)))/s   ↓ \(formatBytes(Double(row.peakDown)))/s"
    }

    @ViewBuilder private var httpStatus: some View {
        if let status = exchange?.status {
            // Only failures take a colour; success is the normal case.
            Text("\(status)").monospacedDigit().foregroundStyle(status >= 400 ? DS.fail : DS.ink)
        } else if exchange?.error != nil {
            Text(L("失败")).foregroundStyle(DS.fail)
        } else { Text(verbatim: "—") }
    }

    /// A titled group: the title quiet above, the fields on a well.
    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L(title)).font(DS.smallStrong).foregroundStyle(DS.ink3).padding(.leading, 2)
            VStack(alignment: .leading, spacing: 0) { content() }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .quietPanel(in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
        }
    }

    /// A label in a fixed column and its value beside it, wrapping under its own start.
    private func field<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(L(label)).font(DS.small).foregroundStyle(DS.ink3).frame(width: 40, alignment: .leading)
            value().font(DS.small).foregroundStyle(DS.ink).textSelection(.enabled)
                .lineLimit(3).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 5)
    }

    private var remoteText: String {
        guard let remote = row.remote else { return row.outbound == "REJECT" ? L("已拒绝，未连接") : "—" }
        return remote + (row.outbound == "DIRECT" ? L("（直连）") : L("（节点）"))
    }

    private var regionText: String {
        guard let code = row.country, code.count == 2 else { return "—" }
        let flag = code.uppercased().unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }.map(String.init).joined()
        let name = Locale(identifier: Localization.isEnglish ? "en" : "zh-Hans").localizedString(forRegionCode: code) ?? code
        return "\(flag) \(name)"
    }

    private var startText: String {
        guard row.startMs > 0 else { return row.time }
        return Date(timeIntervalSince1970: Double(row.startMs) / 1000).formatted(date: .abbreviated, time: .standard)
    }

    // MARK: Timing and notes

    private var timing: some View {
        let steps: [(String, Int?)] = [("规则匹配（含 DNS）", row.ruleMs), ("建立连接（含握手）", row.connectMs), ("等待 HTTP 响应", exchange?.durationMs)]
        let longest = max(1, steps.compactMap(\.1).max() ?? 1)
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("开始")).font(DS.small).foregroundStyle(DS.ink2)
                    Text(startText).font(DS.small).monospacedDigit()
                    Spacer()
                    Text(L("总时长")).font(DS.small).foregroundStyle(DS.ink2)
                    Text(DashboardRequest.durationText(row.duration())).font(DS.smallStrong).monospacedDigit()
                }
                ForEach(steps.indices, id: \.self) { i in
                    HStack(spacing: 10) {
                        Text(L(steps[i].0)).font(DS.small).foregroundStyle(DS.ink2).frame(width: 150, alignment: .leading)
                        GeometryReader { g in
                            RoundedRectangle(cornerRadius: 3).fill(DS.accent.opacity(0.12))
                                .overlay(alignment: .leading) {
                                    if let ms = steps[i].1 {
                                        RoundedRectangle(cornerRadius: 3).fill(DS.accent.opacity(0.75))
                                            .frame(width: max(4, g.size.width * CGFloat(ms) / CGFloat(longest)))
                                    }
                                }
                        }.frame(height: 8)
                        Text(steps[i].1.map { "\($0) ms" } ?? "—").font(DS.small).monospacedDigit().frame(width: 70, alignment: .trailing)
                    }
                }
            }
            .padding(12).quietPanel(in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            VStack(alignment: .leading, spacing: 8) {
                Text(L("备注")).font(DS.smallStrong).foregroundStyle(DS.ink3)
                if row.notes.isEmpty {
                    Text(L(row.id.hasPrefix("active:") ? "活动连接只显示流量，切到“最近请求”可看到这条连接的处理过程" : "这个内核没有记录处理过程"))
                        .font(DS.small).foregroundStyle(DS.ink3)
                }
                ForEach(row.notes.indices, id: \.self) { i in
                    let note = row.notes[i]
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle().fill(note.tone == "fail" ? DS.fail : note.tone == "warn" ? DS.warn : DS.ok).frame(width: 7, height: 7)
                        Text(note.text).font(DS.small).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let exchange { ScriptExecutionDetails(runs: exchange.scripts) }
                if let error = exchange?.error {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle().fill(DS.fail).frame(width: 7, height: 7)
                        Text(L("HTTP 请求失败：\(error)")).font(DS.small).textSelection(.enabled)
                    }
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
        }
    }

    // MARK: HTTP

    @ViewBuilder private func headers(_ list: [HTTPExchange.Header]?) -> some View {
        if let list {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(list) { header in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(header.name).font(DS.codeStrong).foregroundStyle(DS.ink2).frame(width: 200, alignment: .leading).textSelection(.enabled)
                        Text(header.value).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 6)
                    Divider().opacity(0.4)
                }
                if list.isEmpty { Text(L("无")).font(DS.small).foregroundStyle(DS.ink3).padding(.vertical, 8) }
                else {
                    Button(L("复制全部")) { copyText(list.map { "\($0.name): \($0.value)" }.joined(separator: "\n")) }
                        .inlineLink().padding(.top, 8)
                }
            }
        } else { pending }
    }

    @ViewBuilder private func bodyView(_ body: HTTPExchange.Body?) -> some View {
        if let exchange {
            if let body, !body.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if let text = body.displayText {
                        Text(text).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                            .quietPanel(in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
                        HStack {
                            Button(L("复制正文")) { copyText(text) }.inlineLink()
                            if exchange.canReplay { Button(L("复制为 cURL")) { copyText(exchange.curlCommand) }.inlineLink() }
                        }.font(DS.caption)
                    } else {
                        Text(body.isOpaque ? L("以 \(body.encoding ?? "") 压缩，内核不解码这种格式") : L("不是文本内容，无法显示"))
                            .font(DS.small).foregroundStyle(DS.ink3)
                    }
                    Text(L("正文共 \(formatBytes(Double(body.size)))") + (body.truncated ? L("，只记录了开头 32 KB") : ""))
                        .font(DS.caption).foregroundStyle(DS.ink3)
                }
            } else {
                Text(L("没有正文")).font(DS.small).foregroundStyle(DS.ink3).padding(.vertical, 8)
            }
        } else { pending }
    }

    @ViewBuilder private var pending: some View {
        if let exchangeError { Text(exchangeError).font(DS.small).foregroundStyle(DS.ink3).padding(.vertical, 8) }
        else { ProgressView().controlSize(.small).padding(.vertical, 8) }
    }
}
