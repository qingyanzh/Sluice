import AppKit
import SwiftUI

/// What to trace: the request as the request lists know it.
struct RouteTraceQuery: Equatable {
    var target: String
    var url: String?
    var process: String?
    var source: String?

    init(target: String, url: String? = nil, process: String? = nil, source: String? = nil) {
        self.target = target; self.url = url; self.process = process; self.source = source
    }

    init(_ facts: RequestFacts) {
        target = facts.target
        url = facts.url
        // PROCESS-NAME rules match the executable's name.
        process = facts.processPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? facts.process.map(AppNames.executable)
        source = facts.source
    }

    /// `/v1/trace?…`
    var path: String {
        var items = [URLQueryItem(name: "target", value: target)]
        if let url { items.append(URLQueryItem(name: "url", value: url)) }
        if let process, !process.isEmpty { items.append(URLQueryItem(name: "process", value: process)) }
        if let source, !source.isEmpty { items.append(URLQueryItem(name: "src", value: source)) }
        var components = URLComponents()
        components.path = "/v1/trace"
        components.queryItems = items
        // `+` must reach the core as a plus, not a space.
        return components.url!.absoluteString.replacingOccurrences(of: "+", with: "%2B")
    }
}

/// `GET /v1/trace`, as the core reports it.
struct RouteTrace: Decodable, Equatable {
    struct Rule: Decodable, Equatable {
        let text: String
        let index: Int?
        let of: Int
        let listPicks: String
        let listPolicy: String
        enum CodingKeys: String, CodingKey { case text, index, of; case listPicks = "list_picks"; case listPolicy = "list_policy" }
    }
    struct HTTP: Decodable, Equatable {
        struct Rewrite: Decodable, Equatable { let kind: String; var to: String?; var answer: String? }
        let url: String
        let urlRewrite: Rewrite?
        let mapLocal: Bool
        let requestScript: String?
        let responseScript: String?
        enum CodingKeys: String, CodingKey { case url; case urlRewrite = "url_rewrite"; case mapLocal = "map_local"; case requestScript = "request_script"; case responseScript = "response_script" }
    }
    let target: String
    let mode: String
    let decidedBy: String
    let rule: Rule
    let guardName: String?
    let policy: String
    let path: [String]
    let outbound: String
    let server: String?
    let decrypt: Bool
    let http: HTTP?
    var transport: GuardTransportStatus? = nil
    enum CodingKeys: String, CodingKey {
        case target, mode, rule, policy, path, outbound, server, decrypt, http, transport
        case decidedBy = "decided_by"; case guardName = "guard"
    }

    /// The steps in order, as (title, value, detail) rows; a proxy's server masked while 节点服务器
    /// is hidden (`PrivacyDisplay`; a direct exit's server is the target itself).
    var steps: [(String, String, String)] { steps(PrivacyDisplay()) }
    func steps(_ privacy: PrivacyDisplay) -> [(String, String, String)] {
        var out: [(String, String, String)] = []
        out.append((L("出站模式"), L(mode == "rule" ? "规则" : mode == "global" ? "全局代理" : "直接连接"),
                    decidedBy == "outbound-mode" ? L("由出站模式决定，未使用规则") : ""))
        let position = rule.index.map { String(format: L("第 %lld 条，共 %lld 条"), $0, rule.of) } ?? ""
        out.append((L("规则"), decidedBy == "rule" ? rule.text : rule.listPicks,
                    decidedBy == "rule" ? position : String(format: L("规则列表匹配 %@（策略 %@），但未使用"), rule.listPicks, rule.listPolicy)))
        if let guardName { out.append((L("出口守护"), guardName, L("此请求由出口守护判定或复核"))) }
        out.append((L("策略链"), path.joined(separator: " → "), ""))
        out.append((L("出口"), outbound, server.map { L("服务器 ") + (Outbound.isDirect(outbound) ? $0 : privacy.server($0)) } ?? ""))
        if let transport {
            out.append((L("UDP 与 HTTP/3"), transport.udpText,
                        transport.udpMode == "block" ? L("拦截 UDP，使用 TCP") : transport.udpMode == "quic" ? L("仅 QUIC（HTTP/3）") : ""))
            out.append((L("ECH"), GuardPrivacyText.ech(transport.ech), ""))
            out.append((L("TCP 特征"), L(transport.tcpFingerprint == "outbound_managed" ? "由出口决定" : "本机网络栈"), ""))
        }
        out.append((L("HTTPS 解密"), L(decrypt ? "解密" : "不解密"), ""))
        if let http {
            let rewrite = http.urlRewrite.map { r in r.kind == "reject" ? String(format: L("拒绝（%@）"), r.answer ?? "") : "\(r.kind) → \(r.to ?? "")" } ?? L("无")
            out.append((L("URL 重写"), rewrite, http.url))
            out.append((L("本地映射"), L(http.mapLocal ? "命中" : "无"), ""))
            out.append((L("脚本"), [http.requestScript.map { L("请求 ") + $0 }, http.responseScript.map { L("响应 ") + $0 }].compactMap { $0 }.joined(separator: L("，")).nilIfEmpty ?? L("无"), ""))
        }
        return out
    }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

extension APIClient {
    func trace(_ query: RouteTraceQuery) async throws -> RouteTrace {
        try JSONDecoder().decode(RouteTrace.self, from: await requestData("GET", query.path))
    }
}

/// A small window per traced request.
@MainActor enum RouteTraceWindow {
    private static var open: [NSWindow] = []
    private static var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    static func show(_ query: RouteTraceQuery, core: Core) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 420), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = L("路由追踪") + " · " + query.target
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RouteTraceView(query: query).environment(core))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        open.append(window)
        let identity = ObjectIdentifier(window)
        closeObservers[identity] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { note in
            MainActor.assumeIsolated {
                open.removeAll { $0 === note.object as? NSWindow }
                if let observer = closeObservers.removeValue(forKey: identity) { NotificationCenter.default.removeObserver(observer) }
            }
        }
    }
}

struct RouteTraceView: View {
    @Environment(Core.self) var core
    @PrivacySetting private var privacy
    let query: RouteTraceQuery
    @State private var trace: RouteTrace?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(query.target).font(DS.heading).textSelection(.enabled)
                Spacer()
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }.glassButton().actionHelp("按当前配置重新追踪", detail: "")
            }
            Text(L("按当前配置和选择重新判定此请求，不修改任何设置")).font(DS.body).foregroundStyle(DS.ink2)
            if let error { ErrorText(raw: error) }
            if let trace {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(trace.steps(privacy).enumerated()), id: \.offset) { _, step in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(step.0).font(DS.body).foregroundStyle(DS.ink2).frame(width: 90, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(step.1).font(DS.code).textSelection(.enabled)
                                    if !step.2.isEmpty { Text(step.2).font(DS.body).foregroundStyle(DS.ink3).textSelection(.enabled) }
                                }
                                Spacer(minLength: 0)
                            }
                        }
                    }
                }
            } else if error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(DS.sheetInset)
        .frame(minWidth: 480, minHeight: 320)
        .task { await load() }
    }

    private func load() async {
        guard core.state == .running, let api = core.api else { error = L("仅在内核运行时可追踪"); return }
        do { trace = try await api.trace(query); error = nil } catch { self.error = error.localizedDescription }
    }
}
