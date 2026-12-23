import SwiftUI

/// A request described for `POST /v1/rewrite/test`. The core answers with what its rewrites make of
/// it and sends nothing.
struct RewriteSample: Encodable, Equatable {
    static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
    var url = ""
    var method = "GET"
    /// As typed, one `Name: value` a line.
    var headerText = ""
    var body = ""
    var responseBody = ""
    /// An entry tried before it is saved, in the place it would have.
    var draft: Draft?

    struct Draft: Encodable, Equatable {
        let section: String
        let entry: String
        let replaces: String?
    }

    enum CodingKeys: String, CodingKey { case url, method, headers, body, response_body, draft }
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(address, forKey: .url)
        try fields.encode(method, forKey: .method)
        try fields.encode(headers, forKey: .headers)
        try fields.encode(body, forKey: .body)
        if !responseBody.isEmpty { try fields.encode(responseBody, forKey: .response_body) }
        try fields.encodeIfPresent(draft, forKey: .draft)
    }

    func trying(_ draft: Draft) -> Self { var next = self; next.draft = draft; return next }

    /// The address with a scheme: `example.com/a` is asked as HTTPS, as a browser would.
    var address: String {
        let typed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty || typed.contains("://") ? typed : "https://" + typed
    }
    var headers: [[String]] {
        headerText.split(whereSeparator: \.isNewline).compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return [line[..<colon], line[line.index(after: colon)...]].map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }
}

extension RewriteSample {
    /// A recorded request, with the bodies that were kept whole and can be shown in a field.
    init(_ exchange: HTTPExchange) {
        func text(_ body: HTTPExchange.Body?) -> String { body.flatMap { $0.truncated || $0.size > 1 << 20 ? nil : $0.text } ?? "" }
        self.init(url: exchange.url, method: exchange.method.uppercased(),
                  headerText: exchange.requestHeaders.filter { !$0.name.hasPrefix(":") }.map { "\($0.name): \($0.value)" }.joined(separator: "\n"),
                  body: text(exchange.requestBody), responseBody: text(exchange.responseBody))
    }
}

struct RewriteTestResult: Decodable, Equatable {
    struct Step: Decodable, Equatable {
        let section: String
        let entry: String
        let used: Bool
        let changed: Bool?
        /// Why the core skipped it.
        var note: String?
    }
    struct Answer: Decodable, Equatable {
        let kind: String
        let status: Int
        let headers: [[String]]
        let size: Int
        let text: String?
        let truncated: Bool
        let file: String?
    }
    struct Request: Decodable, Equatable {
        let method: String
        let headers: [[String]]
        let body: String
    }
    let asked: String
    /// False for HTTPS to a host that is not decrypted: no rewrite sees it.
    let read: Bool
    let url: String
    let steps: [Step]
    let answer: Answer?
    let request: Request?
    let response_body: String?

    /// `− name: value` and `+ name: value` for what the rewrites did to the headers sent.
    func headerChanges(from sent: [[String]]) -> [String] {
        func lines(_ headers: [[String]]) -> [String] { headers.map { "\($0[0].lowercased()): \($0[1])" } }
        guard let request else { return [] }
        return lines(request.headers).difference(from: lines(sent)).map { change in
            switch change {
            case .remove(_, let line, _): "− " + line
            case .insert(_, let line, _): "+ " + line
            }
        }
    }

    /// Where the request ends up, in one line.
    var outcome: String {
        guard let answer else {
            return url == asked ? L("发往原地址") : String(format: L("改为发往 %@"), url)
        }
        let location = answer.headers.first { $0.first == "location" }?.last ?? ""
        return switch answer.kind {
        case "redirect": String(format: L("%lld 重定向到 %@"), answer.status, location)
        case "reject": String(format: L("已拒绝，返回 %lld"), answer.status)
        default: String(format: L("由本地映射应答，返回 %lld"), answer.status)
        }
    }
}

extension RewriteTestResult.Step {
    var title: String { RewriteEntry.Kind(rawValue: section)?.title ?? L("脚本") }
    var detail: String {
        guard let kind = RewriteEntry.Kind(rawValue: section), let parsed = RewriteEntry(kind: kind, line: entry) else { return entry }
        return "\(parsed.pattern)  \(parsed.detail)"
    }
    var state: String {
        if section == "Script" { return L("测试中不运行") }
        if note != nil { return L("已跳过") }
        if !used { return L("未使用，前面的规则已生效") }
        return switch changed {
        case true?: L("已生效")
        case false?: L("已匹配，没有可改的内容")
        case nil: L("收到响应后处理")
        }
    }
}

extension APIClient {
    func testRewrite(_ sample: RewriteSample) async throws -> RewriteTestResult {
        try JSONDecoder().decode(RewriteTestResult.self, from: await requestData("POST", "/v1/rewrite/test", body: JSONEncoder().encode(sample)))
    }
}

struct RewriteTestSheet: View {
    @Environment(Core.self) private var core
    @Environment(\.dismiss) private var dismiss
    @State var sample = RewriteSample()
    /// What the answer on show was asked with.
    @State var result: (sample: RewriteSample, answer: RewriteTestResult)?
    @State var more = false
    @State private var error: String?
    @State private var testing = false
    @State private var answers = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: AppCommand.testRewrite.icon, title: "测试重写", detail: sample.draft == nil ? "由内核按运行中的配置判断，不发出请求" : "按运行中的配置加上这条未保存的重写判断，不发出请求")
            ScrollViewReader { proxy in ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .bottom, spacing: 8) {
                        SheetPicker(label: "方法", selection: $sample.method, choices: (RewriteSample.methods + (RewriteSample.methods.contains(sample.method) ? [] : [sample.method])).map { SheetChoice(value: $0, title: $0) }).frame(width: 120, alignment: .leading)
                        SheetField(label: "地址", prompt: "例如 https://example.com/api/items", text: $sample.url, startsFocused: true)
                    }
                    DisclosureGroup(L("请求头与正文"), isExpanded: $more) {
                        VStack(alignment: .leading, spacing: 12) {
                            SheetField(label: "请求头（可选）", prompt: "每行一个，例如 User-Agent: curl", text: $sample.headerText, multiline: true)
                            SheetField(label: "请求正文（可选）", prompt: "用来查看请求正文重写的结果", text: $sample.body, multiline: true)
                            SheetField(label: "响应正文（可选）", prompt: "用来查看响应正文重写的结果", text: $sample.responseBody, multiline: true)
                        }.padding(.top, 8)
                    }
                    .disclosureGroupStyle(.words).font(DS.body)
                    if let result { VStack(alignment: .leading, spacing: 12) { answer(result.answer, sent: result.sample.headers) }.id("answer") }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // With the fields open the answer is under the edge, and the button seemed to do nothing.
            .task(id: answers) { if more, result != nil { withMotion(DS.highlight) { proxy.scrollTo("answer", anchor: .top) } } } }
            if core.state != .running { Text(L("启动 Sluice 后可测试")).font(DS.footnote).foregroundStyle(DS.ink2) }
            SheetFooter(error: error, primary: testing ? L("正在测试…") : L("测试"),
                        enabled: !testing && core.state == .running && !sample.address.isEmpty, cancel: { dismiss() }, action: test)
        }
        .resizableSheet(width: 680, minHeight: 420, idealHeight: 560)
        .onChange(of: sample) { _, now in if result?.sample != now { result = nil }; error = nil }
    }

    @ViewBuilder private func answer(_ result: RewriteTestResult, sent: [[String]]) -> some View {
        Divider()
        if !result.read {
            Label { Text(L("此主机未解密，它的 HTTPS 请求不经过重写。以下是解密后的结果")).font(DS.body).foregroundStyle(DS.ink) }
                icon: { Image(systemName: Verdict.attention.mark).foregroundStyle(Verdict.attention.color) }
        }
        VStack(alignment: .leading, spacing: 4) {
            SheetLabel("结果")
            Text(verbatim: result.outcome).font(DS.bodyStrong).foregroundStyle(DS.ink).textSelection(.enabled)
        }
        VStack(alignment: .leading, spacing: 8) {
            SheetLabel("匹配的规则")
            if result.steps.isEmpty { Text(L("没有匹配的重写")).font(DS.body).foregroundStyle(DS.ink2) }
            ForEach(Array(result.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: "\(index + 1)").monospacedDigit().foregroundStyle(DS.ink2)
                    Text(verbatim: step.title).foregroundStyle(DS.ink)
                    Text(verbatim: step.detail).font(DS.code).foregroundStyle(DS.ink2).lineLimit(2).truncationMode(.middle).appHelp(step.entry)
                    Spacer(minLength: 8)
                    Text(verbatim: step.state).font(DS.footnote).foregroundStyle(DS.ink2)
                }
                .font(DS.body)
                .accessibilityElement(children: .combine)
                if let note = step.note { Text(verbatim: note).font(DS.footnote).foregroundStyle(DS.ink2).textSelection(.enabled) }
            }
        }
        block("请求头的改动", result.headerChanges(from: sent).joined(separator: "\n"))
        if let request = result.request { block("改写后的请求正文", request.body == sample.body ? "" : request.body) }
        block("改写后的响应正文", result.response_body.flatMap { $0 == sample.responseBody ? nil : $0 } ?? "")
        if let answer = result.answer {
            block("本地文件", answer.file ?? "")
            block("响应头", answer.headers.map { $0.joined(separator: ": ") }.joined(separator: "\n"))
            if answer.size > 0 { block("响应正文", (answer.text ?? L("二进制内容")) + (answer.truncated ? "…" : "")) }
        }
    }

    @ViewBuilder private func block(_ title: String, _ text: String) -> some View {
        if !text.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                SheetLabel(title)
                Text(verbatim: text).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func test() {
        guard let api = core.api else { return }
        let asked = sample, path = core.configPath, generation = core.controlGeneration
        testing = true; error = nil
        Task {
            defer { testing = false }
            do {
                let answer = try await api.testRewrite(asked)
                guard core.acceptsControlReply(path: path, generation: generation), sample == asked else { return }
                result = (asked, answer); answers += 1
            } catch {
                result = nil
                self.error = L("重写测试失败") + "\n" + error.localizedDescription
            }
        }
    }
}
