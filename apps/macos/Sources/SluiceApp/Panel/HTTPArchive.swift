import AppKit
import SluiceMenuKit
import SwiftUI
import UniformTypeIdentifiers

/// Requests written to and read from HAR 1.2, the format browsers and other proxies share.
struct HTTPArchive: Equatable {
    struct Entry: Equatable, Identifiable {
        let id: Int
        let started: Date
        let exchange: HTTPExchange
    }
    var entries: [Entry]

    /// Headers that sign someone in: whoever holds the file could use them.
    static let secrets: Set<String> = ["authorization", "proxy-authorization", "cookie", "set-cookie", "x-api-key", "x-auth-token", "x-csrf-token"]
    var hasSecrets: Bool {
        entries.contains { ($0.exchange.requestHeaders + $0.exchange.responseHeaders).contains { Self.secrets.contains($0.name.lowercased()) } }
    }

    /// `redacting`: the values of `secrets` are left out. Addresses and bodies stay as they were.
    func json(redacting: Bool) throws -> Data {
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func headers(_ list: [HTTPExchange.Header]) -> [[String: String]] {
            list.map { ["name": $0.name, "value": redacting && Self.secrets.contains($0.name.lowercased()) ? "(removed)" : $0.value] }
        }
        func type(_ list: [HTTPExchange.Header]) -> String { list.first { $0.name.lowercased() == "content-type" }?.value ?? "" }
        func content(_ body: HTTPExchange.Body?, _ list: [HTTPExchange.Header]) -> [String: Any] {
            var out: [String: Any] = ["size": body?.size ?? 0, "mimeType": type(list)]
            guard let body, !body.isEmpty, !body.dropped else { return out }
            if let text = String(data: body.data, encoding: .utf8), !body.isOpaque { out["text"] = text } else {
                out["text"] = body.data.base64EncodedString(); out["encoding"] = "base64"
            }
            if body.truncated { out["comment"] = "truncated" }
            return out
        }
        let list: [[String: Any]] = entries.map { entry in
            let exchange = entry.exchange, wait = exchange.durationMs ?? 0
            var request: [String: Any] = ["method": exchange.method, "url": exchange.url, "httpVersion": "HTTP/1.1", "cookies": [], "headers": headers(exchange.requestHeaders),
                                          "queryString": FormField.query(of: exchange.url).map { ["name": $0.name, "value": $0.value] },
                                          "headersSize": -1, "bodySize": exchange.requestBody?.size ?? -1]
            if let body = exchange.requestBody, !body.isEmpty { request["postData"] = content(body, exchange.requestHeaders) }
            var out: [String: Any] = ["startedDateTime": dates.string(from: entry.started), "time": wait, "request": request, "cache": [String: Any](),
                                      "timings": ["send": 0, "wait": wait, "receive": 0],
                                      "response": ["status": exchange.status ?? 0, "statusText": "", "httpVersion": "HTTP/1.1", "cookies": [], "headers": headers(exchange.responseHeaders),
                                                   "content": content(exchange.responseBody, exchange.responseHeaders), "redirectURL": "", "headersSize": -1, "bodySize": exchange.responseBody?.size ?? -1] as [String: Any]]
            if let error = exchange.error { out["comment"] = error }
            return out
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return try JSONSerialization.data(withJSONObject: ["log": ["version": "1.2", "creator": ["name": "Sluice", "version": version], "entries": list] as [String: Any]],
                                          options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    struct Unreadable: LocalizedError { var errorDescription: String? { L("文件不是有效的 HAR") } }

    static func read(_ data: Data) throws -> HTTPArchive {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let log = root["log"] as? [String: Any],
              let list = log["entries"] as? [[String: Any]] else { throw Unreadable() }
        let precise = ISO8601DateFormatter(), plain = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func headers(_ value: Any?) -> [(String, String)] {
            (value as? [[String: Any]] ?? []).compactMap { pair in (pair["name"] as? String).map { ($0, pair["value"] as? String ?? "") } }
        }
        func body(_ value: Any?) -> HTTPExchange.Body? {
            guard let content = value as? [String: Any] else { return nil }
            let text = content["text"] as? String
            let data = (content["encoding"] as? String) == "base64" ? Data(base64Encoded: text ?? "") ?? Data() : Data((text ?? "").utf8)
            let size = max((content["size"] as? NSNumber)?.intValue ?? 0, data.count)
            // A size without its text: the bytes were not kept.
            return .init(size: size, truncated: content["comment"] as? String == "truncated" || (text == nil && size > 0), dropped: text == nil && size > 0, data: data)
        }
        return HTTPArchive(entries: list.enumerated().compactMap { index, item in
            guard let request = item["request"] as? [String: Any], let method = request["method"] as? String, let url = request["url"] as? String else { return nil }
            let response = item["response"] as? [String: Any], status = (response?["status"] as? NSNumber)?.intValue ?? 0
            var exchange = HTTPExchange(method: method, url: url, requestHeaders: headers(request["headers"]), status: status > 0 ? status : nil,
                                        responseHeaders: headers(response?["headers"]), durationMs: (item["time"] as? NSNumber).map { Int(min(max($0.doubleValue, 0), 1e9)) },
                                        error: status > 0 ? nil : item["comment"] as? String)
            exchange.requestBody = body(request["postData"]) ?? .init(size: 0, data: Data())
            exchange.responseBody = body(response?["content"])
            let date = item["startedDateTime"] as? String ?? ""
            return Entry(id: index, started: precise.date(from: date) ?? plain.date(from: date) ?? .distantPast, exchange: exchange)
        })
    }
}

extension HTTPArchive {
    static let type = UTType(filenameExtension: "har") ?? .json

    /// The listed requests with what the core still keeps of them.
    @MainActor static func collect(_ rows: [DashboardRequest], core: Core) async -> HTTPArchive {
        var entries: [Entry] = []
        for row in rows {
            // Gone from the core meanwhile (it keeps the latest): the others are still worth having.
            guard let id = row.httpID, let exchange = try? await core.httpExchange(connection: id) else { continue }
            entries.append(Entry(id: entries.count, started: Date(timeIntervalSince1970: Double(row.startMs) / 1000), exchange: exchange))
        }
        return HTTPArchive(entries: entries.sorted { $0.started < $1.started })
    }

    @MainActor func save(redacting: Bool, core: Core) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [Self.type]; panel.nameFieldStringValue = "Sluice.har"
        panel.message = String(format: L("%lld 个请求，正文可能含有个人数据"), entries.count)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try json(redacting: redacting).write(to: url, options: .atomic) } catch { core.fail(L("导出 HAR"), error) }
    }

    @MainActor static func open(core: Core) -> HTTPArchive? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [type, .json]
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do { return try read(Data(contentsOf: url)) } catch { core.fail(L("打开 HAR"), error); return nil }
    }
}

/// Exports the archive once it is there; a HAR is made to be sent on, so what to do with sign-in
/// details is asked first.
struct ArchiveExport: ViewModifier {
    @Environment(Core.self) private var core
    @Binding var archive: HTTPArchive?

    func body(content: Content) -> some View {
        content
            .alert(L("导出内容含有登录信息"), isPresented: Binding(get: { archive?.hasSecrets == true }, set: { if !$0 { archive = nil } }), presenting: archive) { archive in
                Button(L("移除后导出")) { save(archive, redacting: true) }.keyboardShortcut(.defaultAction)
                Button(L("完整导出")) { save(archive, redacting: false) }
                Button(L("取消"), role: .cancel) {}
            } message: { _ in
                Text(L("Cookie、Authorization 等头可用于冒用登录。移除只处理这些头，地址与正文中的令牌仍会保留"))
            }
            .onChange(of: archive) { _, new in
                guard let new, !new.hasSecrets else { return }
                archive = nil
                if new.entries.isEmpty { core.fail(L("导出 HAR"), message: L("列表中没有已读取内容的 HTTP 请求")) } else { save(new, redacting: false) }
            }
    }

    /// After the alert has gone: the save panel does not open under it.
    private func save(_ archive: HTTPArchive, redacting: Bool) {
        DispatchQueue.main.async { archive.save(redacting: redacting, core: core) }
    }
}

/// A HAR file's requests, read only: its list at the left, the chosen one as the panel shows it.
struct ArchiveSheet: View {
    @Environment(\.dismiss) private var dismiss
    let archive: HTTPArchive
    @State private var selection: Int?
    private let columns: (status: CGFloat, method: CGFloat)

    /// Each as wide as its widest word, so the addresses start in one line.
    init(archive: HTTPArchive) {
        self.archive = archive
        func width(_ words: [String]) -> CGFloat {
            TableColumnFit.width(fitting: Set(words).map { NSAttributedString(string: $0, attributes: [.font: DS.appKitFont(.body, monospacedDigits: true)]) }, extra: 0)
        }
        columns = (width(archive.entries.map { NativeRequestTable.status($0.exchange.status, failed: true).words }), width(archive.entries.map(\.exchange.method)))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("HAR").font(DS.toolbarTitle)
                Text(verbatim: Localization.count("%lld 个请求", archive.entries.count)).font(DS.body).foregroundStyle(DS.ink2)
                Spacer()
                SheetCancelButton(title: "完成") { dismiss() }
            }
            .padding(DS.sheetInset)
            Divider()
            HStack(spacing: 0) {
                PickList(items: archive.entries, id: \.id, selection: $selection) { entry in
                    HStack(spacing: DS.inline) {
                        let status = NativeRequestTable.status(entry.exchange.status, failed: true)
                        Text(verbatim: status.words).monospacedDigit().foregroundStyle(status.colour).fixedSize().frame(width: columns.status, alignment: .leading)
                        Text(verbatim: entry.exchange.method).foregroundStyle(DS.ink2).fixedSize().frame(width: columns.method, alignment: .leading)
                        Text(verbatim: entry.exchange.url).lineLimit(1).truncationMode(.middle).appHelp(entry.exchange.url)
                    }
                    .font(DS.body)
                }
                .frame(width: 300)
                Divider()
                if let entry = archive.entries.first(where: { $0.id == selection }) { ExchangePane(exchange: entry.exchange) }
                else { Text(L("选择一个请求以查看内容")).font(DS.body).foregroundStyle(DS.ink2).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
        }
        .resizableSheet(width: 1040, minWidth: 820, minHeight: 420, idealHeight: 600, inset: false)
        .onAppear { selection = archive.entries.first?.id }
    }
}
