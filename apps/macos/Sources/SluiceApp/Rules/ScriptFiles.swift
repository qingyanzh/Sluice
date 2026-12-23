import Foundation

/// The scripts' own files on this Mac. A path in the profile is read next to it, as the core does
/// (`script::local_path`).
enum ScriptFiles {
    /// New scripts go into a folder beside the profile, where the core may read them whoever runs it.
    static let folder = "scripts"
    /// Larger sources are not edited here: the text view lays the whole text out.
    static let largest = 4 << 20

    enum Failure: LocalizedError, Equatable {
        case missing, tooLarge, notText
        var errorDescription: String? {
            switch self {
            case .missing: L("找不到脚本文件")
            case .tooLarge: L("脚本文件超过 4 MB，无法在此编辑")
            case .notText: L("脚本文件不是 UTF-8 文本")
            }
        }
    }

    static func url(_ path: String, beside profile: String) -> URL? {
        guard !path.isEmpty, !ScriptDefinition.isRemote(path) else { return nil }
        if path.hasPrefix("file://") { return URL(string: path) }
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL(fileURLWithPath: profile).deletingLastPathComponent().appendingPathComponent(path)
    }

    static func read(_ url: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { throw Failure.missing }
        let data = try Data(contentsOf: url)
        guard data.count <= largest else { throw Failure.tooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.notText }
        return text
    }

    /// Replaces the file at once, never half of it; a link stays one, and the file keeps its mode.
    static func write(_ text: String, to url: URL) throws {
        let file = url.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let mode = try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
        try Data(text.utf8).write(to: file, options: .atomic)
        if let mode { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path) }
    }

    /// A free path for a new script named `name`, as the profile writes it.
    static func vacant(for name: String, beside profile: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_. "))
        let kept = String(String.UnicodeScalarView(name.unicodeScalars.map { allowed.contains($0) ? $0 : "-" })).trimmingCharacters(in: CharacterSet(charactersIn: ". -"))
        let stem = kept.isEmpty ? "script" : String(kept.prefix(60))
        let paths = ["\(folder)/\(stem).js"] + (2...999).map { "\(folder)/\(stem) \($0).js" }
        return paths.first { path in url(path, beside: profile).map { !FileManager.default.fileExists(atPath: $0.path) } ?? false } ?? "\(folder)/\(UUID().uuidString).js"
    }
}

/// What a new script starts from: the smallest one of its kind that does something.
enum ScriptTemplates {
    static func source(_ kind: ScriptKind, json: Bool = true) -> String {
        switch kind {
        case .httpRequest: """
            // \(L("$request：url、method、headers，开启“读取正文”后还有 body"))
            const headers = $request.headers;
            headers["X-Sluice"] = "1";

            // \(L("只返回要修改的部分；$done({}) 不作修改，$done({ abort: true }) 中止请求"))
            // \(L("$done({ response: { status, headers, body } }) 直接返回响应，不访问服务器"))
            $done({ headers });

            """
        case .httpResponse where json: """
            // \(L("$request：url、method、headers。$response：status、headers，开启“读取正文”后还有 body"))
            const data = JSON.parse($response.body);
            data.modified = true;

            // \(L("只返回要修改的部分；$done({}) 不作修改"))
            $done({ body: JSON.stringify(data) });

            """
        case .httpResponse: """
            // \(L("$request：url、method、headers。$response：status、headers，开启“读取正文”后还有 body"))
            const headers = $response.headers;
            headers["X-Sluice"] = "1";

            // \(L("只返回要修改的部分；$done({}) 不作修改"))
            $done({ headers });

            """
        case .rule: """
            // \(L("$request：hostname、destPort、protocol、processPath、url、dnsResult"))
            const matched = ($request.hostname || "").endsWith(".example.com");

            $done({ matched });

            """
        case .dns: """
            // \(L("返回 address、addresses、server 或 servers 中的一项；$done({}) 使用普通 DNS 解析"))
            if ($domain === "home.example.com") {
              $done({ address: "192.168.1.2", ttl: 60 });
            } else {
              $done({});
            }

            """
        case .cron: """
            // \(L("$httpClient 可访问网络，$persistentStore 保存数据，$notification 发送通知"))
            $httpClient.get("https://example.com/", (error, response, body) => {
              if (error) {
                console.error(error);
              } else {
                $notification.post("Sluice", "", `HTTP ${response.status}`);
              }
              $done();
            });

            """
        case .event: """
            // \(L("$event：name 和 data"))
            console.log($event.name, $event.data);
            $done();

            """
        }
    }

    /// A new script of `kind`, with the options its template needs.
    static func definition(_ kind: ScriptKind, name: String) -> ScriptDefinition {
        var script = ScriptDefinition(name: name, kind: kind)
        switch kind {
        case .httpRequest: script["pattern"] = #"^https?://example\.com/"#
        case .httpResponse: script["pattern"] = #"^https?://example\.com/"#; script["requires-body"] = "true"
        case .cron: script["cronexp"] = "0 9 * * *"
        case .event: script["event-name"] = "network-changed"
        case .rule, .dns: break
        }
        return script
    }
}

/// A script made from a captured request: when it runs, and the request as its sample.
struct ScriptFromRequest: Equatable {
    let script: ScriptDefinition
    let source: String
    let sample: ScriptSample
    /// Why the sample is not the whole request, when it is not.
    var note: String?

    init(_ exchange: HTTPExchange, kind: ScriptKind) {
        var script = ScriptTemplates.definition(kind, name: Self.name(for: exchange.url))
        script["pattern"] = Self.pattern(for: exchange.url)
        var sample = ScriptSample()
        sample.url = exchange.url
        sample.method = exchange.method
        sample.headers = ScriptSample.text(exchange.requestHeaders)
        sample.body = ScriptSampleBody(exchange.requestBody)
        if let status = exchange.status { sample.status = String(status) }
        sample.responseHeaders = ScriptSample.text(exchange.responseHeaders)
        sample.responseBody = ScriptSampleBody(exchange.responseBody)
        let body = kind == .httpResponse ? exchange.responseBody : exchange.requestBody
        let size = (kind == .httpResponse ? sample.responseBody : sample.body).data.count
        script.set("requires-body", size > 0)
        // The core leaves a message whose body is larger than this alone (or stops the request).
        if size > ScriptDefinition.defaultMaxSize { script["max-size"] = String(min(ScriptDefinition.largestMaxSize, size * 2)) }
        if let body, !body.isEmpty, body.truncated || body.dropped || body.isOpaque { note = L("未保留完整正文，样例中的正文不完整") }
        let json = (try? JSONSerialization.jsonObject(with: sample.responseBody.data)) as? [String: Any]
        self.script = script
        source = ScriptTemplates.source(kind, json: json != nil)
        self.sample = sample
    }

    /// The address with any query: the same resource asked for another way still matches.
    static func pattern(for address: String) -> String {
        let bare = address.prefix { $0 != "?" && $0 != "#" }
        let escaped = bare.map { #"\.+*?()[]{}^$|"#.contains($0) ? "\\\($0)" : String($0) }.joined()
        return "^\(escaped)(\\?|$)"
    }
    /// The host and the last part of the path: `api.example.com users`.
    static func name(for address: String) -> String {
        guard let url = URL(string: address), let host = url.host() else { return L("新脚本") }
        let last = url.pathComponents.last { $0 != "/" }.map { String($0.filter { !"=,()".contains($0) && !$0.isNewline }.prefix(24)) } ?? ""
        return last.isEmpty ? host : "\(host) \(last)"
    }
}
