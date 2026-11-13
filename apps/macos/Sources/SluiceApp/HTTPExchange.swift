import Foundation
import SwiftUI

/// The HTTP side of a request the core could read: a plain HTTP request, or an HTTPS one
/// decrypted by MITM. Headers only; the core streams bodies and does not keep them.
struct HTTPExchange: Decodable, Equatable {
    struct Header: Equatable, Identifiable {
        let id: Int
        let name: String
        let value: String
    }
    let method: String
    let url: String
    let requestHeaders: [Header]
    let status: Int?
    let responseHeaders: [Header]
    let durationMs: Int?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case method, url, status, error
        case requestHeaders = "request_headers", responseHeaders = "response_headers", durationMs = "duration_ms"
    }

    init(method: String, url: String, requestHeaders: [(String, String)], status: Int? = nil,
         responseHeaders: [(String, String)] = [], durationMs: Int? = nil, error: String? = nil) {
        self.method = method; self.url = url; self.status = status; self.durationMs = durationMs; self.error = error
        self.requestHeaders = requestHeaders.enumerated().map { Header(id: $0.offset, name: $0.element.0, value: $0.element.1) }
        self.responseHeaders = responseHeaders.enumerated().map { Header(id: $0.offset, name: $0.element.0, value: $0.element.1) }
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        func pairs(_ key: CodingKeys) throws -> [(String, String)] {
            try fields.decode([[String]].self, forKey: key).compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
        }
        self.init(method: try fields.decode(String.self, forKey: .method), url: try fields.decode(String.self, forKey: .url),
                  requestHeaders: try pairs(.requestHeaders), status: try fields.decodeIfPresent(Int.self, forKey: .status),
                  responseHeaders: try pairs(.responseHeaders), durationMs: try fields.decodeIfPresent(Int.self, forKey: .durationMs),
                  error: try fields.decodeIfPresent(String.self, forKey: .error))
    }

    /// Bodies are not captured, so only requests that normally have none can be sent again faithfully.
    var canReplay: Bool { ["GET", "HEAD", "OPTIONS"].contains(method.uppercased()) }

    /// Headers a client sets for itself; repeating them in cURL or a replay would be wrong or refused.
    private static let managed: Set<String> = ["host", "content-length", "connection", "proxy-connection", "transfer-encoding", "accept-encoding"]
    var portableRequestHeaders: [Header] {
        requestHeaders.filter { !$0.name.hasPrefix(":") && !Self.managed.contains($0.name.lowercased()) }
    }

    /// The request as a cURL command. `--compressed` stands in for Accept-Encoding; a request
    /// that had a body is marked, since the body itself was not captured.
    var curlCommand: String {
        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var parts = ["curl"]
        let verb = method.uppercased()
        if verb == "HEAD" { parts.append("--head") } else if verb != "GET" { parts.append("-X \(verb)") }
        parts.append(quote(url))
        for header in portableRequestHeaders { parts.append("-H \(quote("\(header.name): \(header.value)"))") }
        if requestHeaders.contains(where: { $0.name.lowercased() == "accept-encoding" }) { parts.append("--compressed") }
        if !canReplay { parts.append("--data-binary @-  # 请求正文未被记录，请自行提供") }
        return parts.joined(separator: " \\\n  ")
    }

    var statusText: String {
        if let status { return "\(status)" }
        return error == nil ? "等待响应" : "失败"
    }
}

extension APIClient {
    func httpExchange(connection id: Int) async throws -> HTTPExchange {
        try JSONDecoder().decode(HTTPExchange.self, from: await requestData("GET", "/v1/connections/\(id)/http"))
    }
}

extension Core {
    /// HTTP details of a recent request, when the core kept them.
    func httpExchange(connection id: Int) async throws -> HTTPExchange {
        guard let api, state == .running else { throw APIError(message: "Sluice 未运行") }
        return try await api.httpExchange(connection: id)
    }

    /// Sends a captured request again through Sluice's own HTTP listener, so it is routed,
    /// decrypted and listed like the original. Returns a one-line result to show.
    func replay(_ exchange: HTTPExchange) async -> String {
        guard exchange.canReplay else { return "只能重放没有正文的请求（GET、HEAD、OPTIONS）" }
        guard state == .running, let listen = summary.httpListen,
              let port = listen.split(separator: ":").last.flatMap({ Int($0) }), let url = URL(string: exchange.url) else {
            return "需要内核运行并开启 HTTP 监听"
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 1, kCFNetworkProxiesHTTPProxy as String: "127.0.0.1", kCFNetworkProxiesHTTPPort as String: port,
            kCFNetworkProxiesHTTPSEnable as String: 1, kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1", kCFNetworkProxiesHTTPSPort as String: port,
        ]
        configuration.timeoutIntervalForRequest = 20
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.httpMethod = exchange.method.uppercased()
        for header in exchange.portableRequestHeaders { request.addValue(header.value, forHTTPHeaderField: header.name) }
        let started = Date()
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return "已重放：\(status) · \(Int(Date().timeIntervalSince(started) * 1000)) ms · \(formatBytes(Double(data.count)))"
        } catch {
            return "重放失败：\(error.localizedDescription)"
        }
    }
}

/// The HTTP section of the request inspector: method, URL, status and timing, the two
/// header lists, and what can be done with the request.
struct HTTPExchangeSection: View {
    @EnvironmentObject private var core: Core
    let connectionID: Int
    /// The URL the connection list already knows, shown while the details load.
    let url: String?
    @State private var exchange: HTTPExchange?
    @State private var failure: String?
    @State private var showRequest = true
    @State private var showResponse = false
    @State private var replayResult: String?
    @State private var replaying = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CardTitle(text: "HTTP", icon: "chevron.left.forwardslash.chevron.right", tint: DS.Hue.magenta.color)
            VStack(alignment: .leading, spacing: 10) {
                if let exchange {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(exchange.method.uppercased()).font(DS.codeStrong).foregroundStyle(DS.Hue.magenta.color)
                            .padding(.horizontal, 6).frame(height: 20)
                            .background(DS.Hue.magenta.color.opacity(0.13), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        StatusBadge(text: exchange.statusText, tone: tone(exchange))
                        if let ms = exchange.durationMs { Text("\(ms) ms").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3) }
                        Spacer(minLength: 0)
                    }
                    Text(exchange.url).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let error = exchange.error { Text(error).font(DS.caption).foregroundStyle(DS.fail).textSelection(.enabled) }
                    HStack(spacing: 8) {
                        Button { copyText(exchange.curlCommand) } label: { Label("复制为 cURL", systemImage: "terminal") }
                        Button { copyText(exchange.url) } label: { Label("复制 URL", systemImage: "link") }
                        Button {
                            replaying = true
                            Task { replayResult = await core.replay(exchange); replaying = false }
                        } label: { Label(replaying ? "重放中…" : "重放", systemImage: "arrow.clockwise") }
                            .disabled(replaying || !exchange.canReplay || core.state != .running)
                            .help(exchange.canReplay ? "通过 Sluice 再发送一次这个请求，结果会出现在请求列表里" : "请求正文未被记录，只能重放 GET、HEAD、OPTIONS")
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    if let replayResult { Text(replayResult).font(DS.caption).foregroundStyle(DS.ink2).textSelection(.enabled) }
                    headers("请求头", exchange.requestHeaders, open: $showRequest)
                    headers("响应头", exchange.responseHeaders, open: $showResponse)
                } else if let failure {
                    if let url { Text(url).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled) }
                    Text(failure).font(DS.caption).foregroundStyle(DS.ink3)
                } else {
                    if let url { Text(url).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled) }
                    ProgressView().controlSize(.small)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .wellSurface(DS.well, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        }
        .task(id: connectionID) {
            exchange = nil; failure = nil; replayResult = nil
            do { exchange = try await core.httpExchange(connection: connectionID) }
            catch { failure = (error as? APIError)?.status == 404 ? "内核已不再保留这个请求的 HTTP 详情（只保留最近 300 个）" : "无法读取 HTTP 详情：\(error.localizedDescription)" }
        }
    }

    private func tone(_ exchange: HTTPExchange) -> Color {
        guard let status = exchange.status else { return exchange.error == nil ? .secondary : DS.fail }
        return status >= 500 ? DS.fail : status >= 400 ? DS.warn : DS.ok
    }

    private func headers(_ title: String, _ list: [HTTPExchange.Header], open: Binding<Bool>) -> some View {
        DisclosureGroup(isExpanded: open) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(list) { header in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(header.name).font(DS.caption).foregroundStyle(DS.ink3)
                        Text(header.value).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if list.isEmpty { Text("无").font(DS.caption).foregroundStyle(DS.ink3) }
                else {
                    Button("复制全部") { copyText(list.map { "\($0.name): \($0.value)" }.joined(separator: "\n")) }
                        .buttonStyle(.link).font(DS.caption)
                }
            }
            .padding(.top, 6).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("\(title) · \(list.count)").font(DS.smallStrong).foregroundStyle(DS.ink2)
        }
    }
}
