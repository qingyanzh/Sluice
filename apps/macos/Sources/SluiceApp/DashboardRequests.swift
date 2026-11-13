import AppKit
import SwiftUI

/// One row of the dashboard's request tables, recent or open.
struct DashboardRequest: Identifiable, Equatable {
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
    var rateUp: UInt64 = 0
    var rateDown: UInt64 = 0
    var peakUp: UInt64 = 0
    var peakDown: UInt64 = 0
    var ruleMs: Int?
    var connectMs: Int?
    var notes: [ConnectionNote] = []
    var open = false

    var application: String { ApplicationRequestFilter.key(process) }
    var host: String { URLComponents(string: "tcp://" + target)?.host ?? target }
    var processPath: String? { AppNames.path(process) }
    static func clientAddress(_ source: String?) -> String {
        guard let source, !source.isEmpty else { return "—" }
        return URLComponents(string: "tcp://" + source)?.host ?? source
    }

    init(_ request: Connection) {
        id = "recent:\(request.id)"; number = UInt64(max(0, request.id)); time = request.time
        process = request.process; target = request.target; source = request.src ?? "—"
        network = request.proto; rule = request.rule; policy = request.policyChain; outbound = request.outbound
        up = request.up ?? 0; down = request.down ?? 0
        startMs = request.startMs; endMs = request.endMs; pid = request.pid; url = request.url
        httpID = request.hasHTTP ? request.id : nil; remote = request.remote; country = request.country; asn = request.asn
        open = request.endMs == nil && request.outbound != "REJECT"
        peakUp = request.peakUp; peakDown = request.peakDown; ruleMs = request.ruleMs; connectMs = request.connectMs; notes = request.notes
    }
    init(_ request: ActiveConnection) {
        id = "active:\(request.id)"; number = request.id
        time = Date(timeIntervalSince1970: Double(request.startMs) / 1000).formatted(date: .omitted, time: .standard)
        process = request.process; target = request.target; source = request.src ?? "—"
        network = request.network; rule = request.rule; policy = request.policyChain; outbound = request.outbound
        up = request.up; down = request.down
        startMs = Int64(request.startMs); pid = request.pid; rateUp = request.rateUp; rateDown = request.rateDown; open = true
        peakUp = request.peakUp; peakDown = request.peakDown
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [target, application, process ?? "", policy, rule, outbound, source, url ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(query) }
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

extension RequestFacts {
    init(dashboard r: DashboardRequest) {
        self.init(r, active: r.id.hasPrefix("active:"))
        url = r.url; httpID = r.httpID
    }
}

/// The protocol badge: neutral; the word itself tells TCP, UDP, HTTP and HTTPS apart.
struct ProtocolBadge: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundStyle(DS.ink2).padding(.horizontal, 6).frame(height: 18)
            .background(DS.wellStrong.opacity(0.8), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .fixedSize()
    }
}

/// A rule as "TYPE value": the type in a small tag, the value as plain text.
struct RuleCell: View {
    let type: String
    let value: String
    var body: some View {
        HStack(spacing: 6) {
            RuleTypeTag(type: type, compact: true)
            if !value.isEmpty { Text(value).lineLimit(1).truncationMode(.middle) }
        }
    }
}

/// An outbound in a table cell: a dot in its colour, then the short name.
struct OutboundText: View {
    let name: String
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Semantic.outbound(name)).frame(width: 6, height: 6)
            Text(subscriptionShortLabel(name)).lineLimit(1).truncationMode(.middle)
        }
    }
}

/// The client column: the app's icon and name.
struct ClientCell: View {
    let process: String?
    var body: some View {
        HStack(spacing: 7) {
            Image(nsImage: AppNames.icon(process)).resizable().interpolation(.high).frame(width: 17, height: 17)
            Text(verbatim: ApplicationRequestFilter.key(process)).lineLimit(1).truncationMode(.tail)
        }
        .help(AppNames.path(process) ?? process ?? "")
    }
}

/// The dashboard's detail panel under the request table: a header with the request's
/// actions, then General, the HTTP headers and the HTTP bodies in tabs.
struct DashboardDetailPanel: View {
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

    @EnvironmentObject private var core: Core
    let row: DashboardRequest
    let active: Bool
    var filter: ((RequestIntent) -> Void)?
    @State private var tab: Tab

    init(row: DashboardRequest, active: Bool, filter: ((RequestIntent) -> Void)? = nil, initialTab: Tab = .general) {
        self.row = row; self.active = active; self.filter = filter
        _tab = State(initialValue: initialTab)
    }
    @State private var exchange: HTTPExchange?
    @State private var exchangeError: String?

    var body: some View {
        let facts = RequestFacts(dashboard: row)
        VStack(alignment: .leading, spacing: 0) {
            header(facts)
            HStack(spacing: 2) {
                ForEach(Tab.allCases) { item in
                    let enabled = !item.needsHTTP || row.httpID != nil
                    Button { tab = item } label: {
                        Text(L(item.title)).font(tab == item ? DS.smallStrong : DS.small)
                            .foregroundStyle(tab == item ? Color.white : enabled ? DS.ink : DS.ink3)
                            .padding(.horizontal, 12).frame(height: 26)
                            .background(tab == item ? AnyShapeStyle(DS.accentGradient) : AnyShapeStyle(Color.clear), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!enabled)
                    .help(enabled ? "" : L("只有明文 HTTP 或经 MITM 解密的请求才有这一项"))
                }
                Spacer()
            }
            .padding(3).background(DS.well, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .padding(.horizontal, 14).padding(.bottom, 10)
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
                .padding(.horizontal, 14).padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: row.httpID) {
            exchange = nil; exchangeError = nil
            if row.httpID == nil, tab.needsHTTP { tab = .general }
            guard let id = row.httpID else { return }
            do { exchange = try await core.httpExchange(connection: id) }
            catch { exchangeError = (error as? APIError)?.status == 404 ? L("内核已不再保留这个请求的 HTTP 详情") : error.localizedDescription }
        }
    }

    private func header(_ facts: RequestFacts) -> some View {
        let canClose = core.state == .running && facts.activeID != nil
        return HStack(alignment: .center, spacing: 12) {
            Image(nsImage: AppNames.icon(row.process)).resizable().interpolation(.high).frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: row.application).font(DS.heading).lineLimit(1)
                HStack(spacing: 6) {
                    ProtocolBadge(text: exchange?.method ?? row.protocolTag)
                    Text(row.displayURL).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            Menu { RequestMenuItems(entries: RequestMenu.copyEntries(for: facts)) { core.perform($0) } } label: { Label("复制", systemImage: "doc.on.doc") }
                .menuStyle(.button).fixedSize()
            let rules = RequestMenu.ruleEntries(for: facts, policies: core.requestRulePolicies, enabled: core.canChangeProfile)
            if !rules.isEmpty {
                Menu { RequestMenuItems(entries: rules) { core.perform($0) } } label: { Label("新建规则", systemImage: "plus.rectangle.on.rectangle") }
                    .menuStyle(.button).fixedSize()
            }
            if let id = facts.activeID {
                Button("断开", role: .destructive) { core.closeConnection(id) }.disabled(!canClose)
            }
            status
        }
        .controlSize(.small)
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    private var status: some View {
        let (text, tone): (String, Color) = row.outbound == "REJECT" ? ("已拒绝", DS.fail)
            : row.open ? ("进行中", DS.ok) : ("已完成", DS.ink3)
        return HStack(spacing: 6) {
            Circle().fill(tone).frame(width: 7, height: 7)
            Text(L(text)).font(DS.smallStrong)
        }
        .padding(.horizontal, 10).frame(height: 26)
        .background(DS.well, in: Capsule())
    }

    // MARK: General

    private func general(_ facts: RequestFacts) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 10, alignment: .top)], alignment: .leading, spacing: 10) {
            card("HTTP", [("方法", exchange?.method ?? (row.httpID == nil ? "—" : "…")),
                          ("状态码", exchange?.status.map(String.init) ?? (exchange?.error == nil ? "—" : L("失败"))),
                          ("耗时", exchange?.durationMs.map { "\($0) ms" } ?? "—")])
            card("总流量", [("上传", formatBytes(Double(row.up))), ("下载", formatBytes(Double(row.down)))])
            card("最大带宽", [("上传", row.peakUp > 0 ? "\(formatBytes(Double(row.peakUp)))/s" : "—"),
                              ("下载", row.peakDown > 0 ? "\(formatBytes(Double(row.peakDown)))/s" : "—")])
            card("当前速度", row.open && active
                 ? [("上传", "\(formatBytes(Double(row.rateUp)))/s"), ("下载", "\(formatBytes(Double(row.rateDown)))/s")]
                 : [("上传", "—"), ("下载", "—")])
            ruleCard
            card("远端地址", [("地址", remoteText), ("地区", regionText), ("ASN", row.asn.map { "AS\($0)" } ?? "—")])
            card("本机", [("客户端地址", row.source), ("进程 ID", row.pid.map(String.init) ?? "—"), ("进程路径", row.processPath ?? "—")])
            card("时间", [("开始", startText), ("时长", DashboardRequest.durationText(row.duration())), ("主机名", row.host)])
        }
    }

    /// The policy card: the rule as its coloured tag, and the outbound in its colour.
    private var ruleCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(L("策略")).font(DS.caption).foregroundStyle(DS.ink3)
            HStack(spacing: 6) { Text(L("规则")).font(DS.small).foregroundStyle(DS.ink2); RuleCell(type: row.ruleType, value: row.ruleValue).font(DS.small) }
            HStack(spacing: 6) { Text(L("策略")).font(DS.small).foregroundStyle(DS.ink2); OutboundText(name: row.outbound).font(DS.small) }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("策略链")).font(DS.small).foregroundStyle(DS.ink2)
                Text(row.policy).font(DS.small).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
        .background(DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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

    private func card(_ title: String, _ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(L(title)).font(DS.caption).foregroundStyle(DS.ink3)
            ForEach(rows.indices, id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(L(rows[i].0)).font(DS.small).foregroundStyle(DS.ink2).fixedSize()
                    Text(verbatim: rows[i].1).font(DS.small).foregroundStyle(DS.ink)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
        .background(DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: Timing and notes

    private var timing: some View {
        let steps: [(String, Int?)] = [("规则匹配（含 DNS）", row.ruleMs), ("建立连接（含握手）", row.connectMs), ("等待 HTTP 响应", exchange?.durationMs)]
        let longest = max(1, steps.compactMap(\.1).max() ?? 1)
        return VStack(alignment: .leading, spacing: 14) {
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
                            RoundedRectangle(cornerRadius: 3).fill(DS.wellStrong)
                                .overlay(alignment: .leading) {
                                    if let ms = steps[i].1 {
                                        RoundedRectangle(cornerRadius: 3).fill(DS.accentGradient)
                                            .frame(width: max(4, g.size.width * CGFloat(ms) / CGFloat(longest)))
                                    }
                                }
                        }.frame(height: 8)
                        Text(steps[i].1.map { "\($0) ms" } ?? "—").font(DS.small).monospacedDigit().frame(width: 70, alignment: .trailing)
                    }
                }
            }
            .padding(12).background(DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 8) {
                Text(L("备注")).font(DS.smallStrong).foregroundStyle(DS.ink2)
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
                if let error = exchange?.error {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle().fill(DS.fail).frame(width: 7, height: 7)
                        Text(L("HTTP 请求失败：\(error)")).font(DS.small).textSelection(.enabled)
                    }
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
                        .buttonStyle(.link).font(DS.caption).padding(.top, 8)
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
                            .background(DS.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        HStack {
                            Button(L("复制正文")) { copyText(text) }.buttonStyle(.link)
                            if exchange.canReplay { Button(L("复制为 cURL")) { copyText(exchange.curlCommand) }.buttonStyle(.link) }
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
