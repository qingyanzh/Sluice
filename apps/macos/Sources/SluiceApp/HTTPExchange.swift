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
    /// The start of each body, when the core kept one (cores before body previews send none).
    var scripts: [ScriptRunStatus] = []
    var requestBody: Body?
    var responseBody: Body?

    /// The first part of a body as it passed through the core.
    struct Body: Decodable, Equatable {
        /// Bytes that passed in total.
        let size: Int
        /// Whether the body is longer than `data`.
        let truncated: Bool
        /// Content-Encoding, when the body was compressed.
        let encoding: String?
        /// Whether `data` is the decompressed content rather than the bytes on the wire.
        let decoded: Bool
        let data: Data

        enum CodingKeys: String, CodingKey { case size, truncated, encoding, decoded, base64 }
        init(size: Int, truncated: Bool = false, encoding: String? = nil, decoded: Bool = false, data: Data) {
            self.size = size; self.truncated = truncated; self.encoding = encoding; self.decoded = decoded; self.data = data
        }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            size = try fields.decode(Int.self, forKey: .size)
            truncated = try fields.decode(Bool.self, forKey: .truncated)
            encoding = try fields.decodeIfPresent(String.self, forKey: .encoding)
            decoded = try fields.decodeIfPresent(Bool.self, forKey: .decoded) ?? false
            data = Data(base64Encoded: try fields.decode(String.self, forKey: .base64)) ?? Data()
        }

        var isEmpty: Bool { size == 0 }
        /// Still compressed in a way the core does not decode (br, zstd): not readable as text.
        var isOpaque: Bool { encoding != nil && !decoded }
        /// The body as text, when it is text. A preview cut inside a multi-byte character
        /// loses that last character rather than the whole text.
        var text: String? {
            guard !isOpaque, !data.isEmpty else { return nil }
            for drop in 0...3 where data.count > drop {
                if let text = String(data: data.dropLast(drop), encoding: .utf8) {
                    return text.unicodeScalars.contains { $0.value < 9 || ($0.value > 13 && $0.value < 32) } ? nil : text
                }
                if !truncated { break }
            }
            return nil
        }
        /// Text for display: complete JSON is indented, everything else is shown as it is.
        var displayText: String? {
            guard let text else { return nil }
            guard !truncated, let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
                  JSONSerialization.isValidJSONObject(object),
                  let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return text }
            return String(data: pretty, encoding: .utf8) ?? text
        }
        /// The exact bytes that were sent, when the preview holds all of them.
        var wireData: Data? { truncated || decoded ? nil : data }
    }

    enum CodingKeys: String, CodingKey {
        case method, url, status, error, scripts
        case requestHeaders = "request_headers", responseHeaders = "response_headers", durationMs = "duration_ms"
        case requestBody = "request_body", responseBody = "response_body"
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
        scripts = try fields.decodeIfPresent([ScriptRunStatus].self, forKey: .scripts) ?? []
        requestBody = try fields.decodeIfPresent(Body.self, forKey: .requestBody)
        responseBody = try fields.decodeIfPresent(Body.self, forKey: .responseBody)
    }

    /// The request body to send again: none for a request without one, otherwise the exact
    /// bytes when the preview holds the whole body.
    private var replayBody: Data?? {
        // Before the response arrives the upload may still be going: what was captured so far
        // (even nothing) is not known to be the whole body.
        if status == nil, error == nil, !["GET", "HEAD", "OPTIONS"].contains(method.uppercased()) { return nil }
        guard let body = requestBody, !body.isEmpty else {
            // No preview at all (an older core) is only safe for methods that carry no body.
            return requestBody != nil || ["GET", "HEAD", "OPTIONS"].contains(method.uppercased()) ? .some(nil) : nil
        }
        return body.wireData.map { .some($0) }
    }
    /// Whether the request can be sent again exactly as it was.
    var canReplay: Bool { replayBody != nil }
    var replayData: Data? { replayBody ?? nil }
    /// Why it cannot, for the button's help.
    var replayObstacle: String? {
        guard !canReplay else { return nil }
        if status == nil, error == nil { return "请求还没有完成，正文可能尚未全部上传" }
        guard let body = requestBody else { return "这个内核没有记录请求正文，只能重放 GET、HEAD、OPTIONS" }
        return body.truncated ? "请求正文超过 32 KB，只记录了开头，无法原样重放" : "请求正文经过压缩，无法原样重放"
    }

    /// Headers a client sets for itself; repeating them in cURL or a replay would be wrong or refused.
    private static let managed: Set<String> = ["host", "content-length", "connection", "proxy-connection", "transfer-encoding", "accept-encoding"]
    var portableRequestHeaders: [Header] {
        requestHeaders.filter { !$0.name.hasPrefix(":") && !Self.managed.contains($0.name.lowercased()) }
    }

    /// The request as a cURL command. `--compressed` stands in for Accept-Encoding; a request
    /// that had a body is marked, since the body itself was not captured.
    var curlCommand: String {
        var parts = ["curl"]
        let verb = method.uppercased()
        // With a body cURL would default to POST: a GET that carried one says so explicitly.
        let hasBody = requestBody.map { !$0.isEmpty } ?? (requestBody == nil && !canReplay)
        if verb == "HEAD" { parts.append("--head") } else if verb != "GET" || hasBody { parts.append("-X \(shellQuote(verb))") }
        parts.append(shellQuote(url))
        for header in portableRequestHeaders { parts.append("-H \(shellQuote("\(header.name): \(header.value)"))") }
        if requestHeaders.contains(where: { $0.name.lowercased() == "accept-encoding" }) { parts.append("--compressed") }
        if let body = requestBody, !body.isEmpty {
            if let data = body.wireData, let text = String(data: data, encoding: .utf8), body.text != nil {
                parts.append("--data-raw \(shellQuote(text))")
            } else {
                parts.append("--data-binary @-  # 请求正文\(body.truncated ? "只记录了开头" : "不是文本")，请自行提供")
            }
        } else if requestBody == nil, !canReplay {
            parts.append("--data-binary @-  # 请求正文未被记录，请自行提供")
        }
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
        guard exchange.canReplay else { return exchange.replayObstacle ?? "无法重放这个请求" }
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
        request.httpBody = exchange.replayData
        for header in exchange.portableRequestHeaders { request.addValue(header.value, forHTTPHeaderField: header.name) }
        let started = Date()
        do {
            // Counted as it streams, never kept: a replayed download or an endless stream must
            // not fill memory. Reading stops after 64 MB or a minute; what arrived is reported.
            let (bytes, response) = try await session.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var count = 0
            var cut = false
            for try await _ in bytes {
                count += 1
                if count >= 64 << 20 || Date().timeIntervalSince(started) > 60 { cut = true; break }
            }
            let size = formatBytes(Double(count)) + (cut ? "+" : "")
            return "已重放：\(status) · \(Int(Date().timeIntervalSince(started) * 1000)) ms · \(size)"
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
    @State private var showRequestBody = false
    @State private var showResponseBody = true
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
                            .appHelp(exchange.replayObstacle ?? "通过 Sluice 再发送一次这个请求，结果会出现在请求列表里")
                    }
                    .glassButton()
                    if let replayResult { Text(replayResult).font(DS.caption).foregroundStyle(DS.ink2).textSelection(.enabled) }
                    ForEach(Array(exchange.scripts.enumerated()), id: \.offset) { _, run in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(run.name) · \(run.type) · \(run.ms) ms · \(run.outcomeLabel)").font(DS.codeSmall).foregroundStyle(DS.ink2)
                            if let error = run.error { Text(error).font(DS.small).foregroundStyle(DS.fail) }
                            ForEach(Array(run.notes.enumerated()), id: \.offset) { _, note in Text(note).font(DS.codeSmall).foregroundStyle(DS.ink3) }
                        }.textSelection(.enabled)
                    }
                    headers("请求头", exchange.requestHeaders, open: $showRequest)
                    headers("响应头", exchange.responseHeaders, open: $showResponse)
                    if let body = exchange.requestBody, !body.isEmpty { bodyView("请求正文", body, open: $showRequestBody) }
                    if let body = exchange.responseBody, !body.isEmpty { bodyView("响应正文", body, open: $showResponseBody) }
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
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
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

    private func bodyView(_ title: String, _ body: HTTPExchange.Body, open: Binding<Bool>) -> some View {
        DisclosureGroup(isExpanded: open) {
            VStack(alignment: .leading, spacing: 6) {
                if let text = body.displayText {
                    ScrollView([.vertical, .horizontal]) {
                        Text(text).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }.scrollBarRoom()
                    .frame(maxHeight: 240)
                    .background(DS.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.hairline, lineWidth: 0.5))
                    Button("复制正文") { copyText(text) }.inlineLink()
                } else {
                    Text(body.isOpaque ? "以 \(body.encoding ?? "") 压缩，内核不解码这种格式" : "不是文本内容，无法显示")
                        .font(DS.caption).foregroundStyle(DS.ink3)
                }
                if body.truncated { Text("正文共 \(formatBytes(Double(body.size)))，只记录了开头 32 KB").font(DS.caption).foregroundStyle(DS.ink3) }
            }
            .padding(.top, 6).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("\(title) · \(formatBytes(Double(body.size)))").font(DS.smallStrong).foregroundStyle(DS.ink2)
        }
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
                        .inlineLink()
                }
            }
            .padding(.top, 6).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("\(title) · \(list.count)").font(DS.smallStrong).foregroundStyle(DS.ink2)
        }
    }
}
