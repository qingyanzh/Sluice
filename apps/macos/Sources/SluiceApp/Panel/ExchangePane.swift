import AppKit
import SluiceMenuKit
import SwiftUI

/// The selected request under the table: what was asked at the left, what was answered at the right,
/// each with its own view of its head and body. How it was routed stays in the inspector.
struct ExchangePane: View {
    let exchange: HTTPExchange
    /// A WebSocket's request and answer instead of its messages.
    @State private var showsHandshake = false
    /// Too narrow for both sides (the panel at its narrowest beside its inspector): one at a time.
    @State private var narrow = false
    @State private var side = MessagePane.Side.response

    var body: some View {
        VStack(spacing: 0) {
            if let log = exchange.messages {
                HStack {
                    Picker("", selection: $showsHandshake) { Text(L("消息")).tag(false); Text(L("握手")).tag(true) }
                        .pickerStyle(.segmented).labelsHidden().neutralSegments().fixedSize().accessibilityLabel(L("WebSocket 的内容"))
                    Spacer()
                }
                .padding(.horizontal, 12).frame(height: 40)
                Divider()
                if showsHandshake { sides } else { WebSocketPane(exchange: exchange, log: log) }
            } else { sides }
        }
        // The room given, not the width both sides ask for.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { $0.size.width < 2 * MessagePane.minWidth } action: { narrow = $0 }
    }

    private var sides: some View {
        HStack(spacing: 0) {
            if !narrow || side == .request { MessagePane(side: .request, exchange: exchange, other: narrow ? { side = .response } : nil) }
            if !narrow { Divider() }
            if !narrow || side == .response { MessagePane(side: .response, exchange: exchange, other: narrow ? { side = .request } : nil) }
        }
    }
}

/// The pane of one listed request: its exchange read from the core, and again while it is open.
struct ExchangeDetail: View {
    @Environment(Core.self) private var core
    @Environment(\.pageActive) private var pageActive
    let row: DashboardRequest
    @State private var exchange: HTTPExchange?
    @State private var error: String?

    var body: some View {
        Group {
            if let exchange { ExchangePane(exchange: exchange) }
            else if let error { Text(verbatim: error).font(DS.body).foregroundStyle(DS.ink2).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .background(DS.formCard)
        // Another request keeps the last one on screen until it is read: an empty pane between two
        // rows flashed with every ↓.
        .task(id: "\(row.id)|\(row.open)|\(pageActive)|\(core.controlGeneration)") {
            guard pageActive, let id = row.httpID else { return }
            error = nil
            await HTTPExchangeRefresh.run(fetch: { try await core.httpExchange(connection: id) }, keepRefreshing: { row.open },
                                          receive: { if exchange != $0 { exchange = $0 }; error = nil },
                                          failed: { exchange = nil; error = ($0 as? APIError)?.status == 404 ? L("内核已不再保留此请求的 HTTP 详情") : $0.localizedDescription })
        }
    }
}

/// A body as the pane shows it: read once, whatever is drawn how often.
struct ReadBody: Sendable {
    /// All that what is shown depends on. Not the size: a long download goes on counting after the
    /// core has kept what it keeps, and each count had the same megabytes read again.
    struct Source: Equatable, Sendable {
        let body: HTTPExchange.Body?
        static func == (a: Source, b: Source) -> Bool {
            guard let a = a.body, let b = b.body else { return a.body == nil && b.body == nil }
            return a.isEmpty == b.isEmpty && a.truncated == b.truncated && a.encoding == b.encoding && a.decoded == b.decoded && a.dropped == b.dropped && a.data == b.data
        }
        /// Few enough bytes to read before the next frame; more would hold the window.
        var isShort: Bool { (body?.data.count ?? 0) <= 32 * 1024 }
    }
    let source: Source
    let content: BodyContent
    /// The body as text; nil when it is none.
    let text: String?
    /// The bytes as they passed: the text, or their hexadecimal digits.
    let raw: String
    /// A JSON tree as it opens.
    let rows: [JSONTreeRow]?

    init(_ source: Source, headers: [HTTPExchange.Header]) {
        self.source = source
        content = BodyContent.read(source.body, headers: headers)
        text = source.body?.text
        raw = text ?? source.body.map { BodyContent.hex($0.data) } ?? ""
        rows = switch content {
        case .json(let node), .protobuf(let node): JSONTreeRow.rows(of: node, toggled: [])
        default: nil
        }
    }

    /// Whether `next` is this body with more of it arrived: what came so far stays on screen meanwhile.
    func grows(into next: Source) -> Bool {
        guard let now = source.body?.data, let next = next.body?.data else { return false }
        return !now.isEmpty && next.starts(with: now)
    }
}

/// One side of an exchange.
struct MessagePane: View {
    enum Side { case request, response }
    enum Part: String, CaseIterable { case body, headers, query, raw
        var title: String {
            switch self {
            case .body: "正文"
            case .headers: "头"
            case .query: "查询"
            case .raw: "原始"
            }
        }
    }
    let side: Side
    let exchange: HTTPExchange
    /// One message of a WebSocket, in place of the side's whole body.
    var single: WebSocketLog.Message?
    /// Shows the other side, where there is room for one.
    var other: (() -> Void)?
    static let minWidth: CGFloat = 240
    @Environment(Core.self) private var core
    @State private var part: Part?
    @State private var search = ""
    @State private var current = 0
    @State private var matches = 0
    /// Nil while a long body is being read.
    @State private var read: ReadBody?
    @State private var version = 0

    private var headers: [HTTPExchange.Header] { side == .request ? exchange.requestHeaders : exchange.responseHeaders }
    private var message: HTTPExchange.Body? {
        if let single { return WebSocketLog.body(single, of: exchange) }
        // A WebSocket's bodies are its messages, which are not the handshake's.
        if exchange.messages != nil { return nil }
        return side == .request ? exchange.requestBody : exchange.responseBody
    }
    private var fields: [FormField] { side == .request ? FormField.query(of: exchange.url) : [] }
    private var parts: [Part] { single != nil ? [.body, .raw] : Part.allCases.filter { $0 != .query || !fields.isEmpty } }
    /// A request without a body opens on its head, an answer on its body; one that failed on the
    /// place that says why.
    private var shown: Part {
        let failed = side == .response && exchange.status == nil && exchange.error != nil
        return part.flatMap { parts.contains($0) ? $0 : nil } ?? (message?.isEmpty == false || failed || single != nil ? .body : .headers)
    }

    var body: some View {
        VStack(spacing: 0) {
            // One side in little room: every point counts in English (“Response”, “Headers”).
            HStack(spacing: other == nil ? DS.inline : 4) {
                if let other {
                    Picker("", selection: Binding(get: { side }, set: { if $0 != side { other() } })) {
                        Text(L("请求")).tag(Side.request); Text(L("响应")).tag(Side.response)
                    }
                    .labelsHidden().fixedSize().accessibilityLabel(L("请求或响应"))
                }
                // What does not fit goes: how long it took, then the side's name; its status stays.
                ViewThatFits(in: .horizontal) {
                    title(.whole).fixedSize()
                    title(.untimed).fixedSize()
                    title(.bare).fixedSize()
                }
                Spacer(minLength: 0)
                Picker("", selection: Binding(get: { shown }, set: { part = $0 })) {
                    ForEach(parts, id: \.self) { Text(L($0.title)).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().neutralSegments().fixedSize()
                .accessibilityLabel(L(side == .request ? "请求的内容" : "响应的内容"))
            }
            .padding(.horizontal, other == nil ? 12 : 8).frame(height: 40)
            Divider()
            shownPart.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(minWidth: Self.minWidth, maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: ReadBody.Source(body: message), initial: true) { _, source in
            if source.isShort { show(ReadBody(source, headers: typed)) } else if read?.grows(into: source) != true { read = nil }
        }
        .task(id: ReadBody.Source(body: message)) {
            let source = ReadBody.Source(body: message)
            guard !source.isShort else { return }
            let done = await Task.detached(priority: .userInitiated) { [typed] in ReadBody(source, headers: typed) }.value
            if !Task.isCancelled { show(done) }
        }
        .onChange(of: search) { current = 0 }
    }

    /// The headers that say what the body is; a WebSocket's message has none.
    private var typed: [HTTPExchange.Header] { single == nil ? headers : [] }
    private func show(_ body: ReadBody) { read = body; version += 1; current = 0 }

    private enum Title { case whole, untimed, bare }
    @ViewBuilder private func title(_ form: Title) -> some View {
        if let single {
            Text(verbatim: form == .bare ? L(single.kind) : L(single.client ? "发出" : "收到") + " · " + L(single.kind)).font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1)
        } else { sideTitle(other == nil ? form : form == .whole ? .whole : .bare, named: other == nil && form != .bare) }
    }

    @ViewBuilder private func sideTitle(_ form: Title, named: Bool) -> some View {
        switch side {
        case .request:
            Text(verbatim: (named ? L("请求") + "  " : "") + exchange.method).font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1)
        case .response:
            HStack(spacing: DS.inline) {
                if named { Text(L("响应")).font(DS.bodyStrong).foregroundStyle(DS.ink) }
                if let status = exchange.status {
                    Text(verbatim: "\(status)").font(DS.bodyStrong).monospacedDigit()
                        .foregroundStyle(status >= 500 ? Verdict.problem.color : status >= 400 ? Verdict.attention.color : DS.ink)
                } else if exchange.error != nil {
                    Text(L("失败")).font(DS.bodyStrong).foregroundStyle(Verdict.problem.color)
                } else { ProgressView().controlSize(.mini) }
                if form == .whole, let ms = exchange.durationMs { Text(verbatim: DisplayFormat.elapsed(milliseconds: Int64(ms))).font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit() }
            }
            .lineLimit(1)
        }
    }

    @ViewBuilder private var shownPart: some View {
        switch shown {
        case .headers: FieldList(fields: headers.map { ($0.name, $0.value) }, search: search, matches: $matches)
        case .query: FieldList(fields: fields.map { ($0.name, $0.value) }, search: search, matches: $matches)
        case .raw: raw
        case .body: formatted
        }
    }

    @ViewBuilder private var formatted: some View {
        if let read { formatted(read) } else { reading }
    }
    @ViewBuilder private func formatted(_ read: ReadBody) -> some View {
        switch read.content {
        case .none: note(side == .response && exchange.error != nil ? exchange.error! : L("无正文"), "tray")
        // A request answered on this Mac was not read to its end; nothing was given up.
        case .dropped where side == .request && !exchange.rewrites.isEmpty: note(L("由本机应答，未读取请求正文"), "tray")
        case .dropped: note(L("正文已让给更新的请求，不再保留"), "clock.arrow.circlepath")
        case .opaque(let encoding): note(String(format: L("以 %@ 压缩，内核不解码此格式"), encoding), "archivebox")
        case .json(let node), .protobuf(let node): JSONTree(root: node, version: version, opening: read.rows, query: search, current: current, matches: $matches)
        case .graphQL(let request, _): graphQL(request)
        case .form(let fields): FieldList(fields: fields.map { ($0.name, $0.value) }, search: search, matches: $matches)
        case .image(let data): BodyImage(data: data)
        case .text(let text): CodeText(text: text, query: search, current: current, matches: $matches)
        case .binary: CodeText(text: read.raw, query: search, current: current, matches: $matches)
        }
    }

    private func graphQL(_ request: GraphQLRequest) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let operation = request.operation {
                Text(verbatim: operation).font(DS.bodyStrong).foregroundStyle(DS.ink).padding(.horizontal, 12).padding(.top, 8)
            }
            CodeText(text: request.query, query: search, current: current, matches: $matches)
            if let variables = request.variables {
                Divider()
                Text(L("变量")).font(DS.footnote).foregroundStyle(DS.ink2).padding(.horizontal, 12).padding(.top, 8)
                JSONTree(root: variables, version: version, query: "", current: 0, matches: .constant(0))
            }
        }
    }

    /// The bytes as they passed, once decompressed: nothing indented, nothing left out.
    @ViewBuilder private var raw: some View {
        if let message, !message.isEmpty, !message.dropped {
            if let read { CodeText(text: read.raw, query: search, current: current, matches: $matches) } else { reading }
        } else { note(L("无正文"), "tray") }
    }

    private var reading: some View { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }

    private func note(_ text: String, _ symbol: String) -> some View {
        VStack(spacing: DS.inline) {
            Image(systemName: symbol).font(DS.toolbarTitle).foregroundStyle(DS.inkFaint)
            Text(verbatim: text).font(DS.body).foregroundStyle(DS.ink2).multilineTextAlignment(.center).textSelection(.enabled)
        }
        .padding(DS.cardPadding).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The search, what the body measures, and what can be taken away.
    private var footer: some View {
        HStack(spacing: DS.inline) {
            SystemSearchField(prompt: "在此搜索", text: $search, onSubmit: { if matches > 0 { current = (current + 1) % matches } }).frame(maxWidth: 180)
            if !search.isEmpty {
                Text(verbatim: matches == 0 ? L("无匹配") : shown == .headers || shown == .query ? "\(matches)" : "\(min(current + 1, matches)) / \(matches)\(matches == CodeText.limit ? "+" : "")")
                    .font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit()
            }
            Spacer(minLength: 0)
            if let message, !message.isEmpty {
                Text(verbatim: DisplayFormat.bytes(Int64(message.size), precision: .detail) + (message.truncated && !message.dropped ? " · " + L("仅记录开头部分") : ""))
                    .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                Menu {
                    if let text = read?.text { Button(L("拷贝正文")) { copyText(text) } }
                    if !message.dropped { Button(L("存储正文…")) { save(message) } }
                    if single == nil { Button(L("拷贝全部头")) { copyText(headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n")) } }
                } label: { Image(systemName: "ellipsis") }
                    .roundMenu().actionHelp("更多", detail: "拷贝或存储这一侧的内容")
            }
        }
        .padding(.horizontal, 12).frame(height: 36)
    }

    private func save(_ message: HTTPExchange.Body) {
        let panel = NSSavePanel()
        let name = URL(string: exchange.url)?.lastPathComponent ?? ""
        panel.nameFieldStringValue = name.isEmpty || name == "/" ? "body" : name
        panel.message = L("正文可能含有登录信息或个人数据，存储后注意保管")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try message.data.write(to: url, options: .atomic) } catch { core.fail(L("存储正文"), error) }
    }
}

/// Names and values, each selectable, the ones a search leaves.
private struct FieldList: View {
    let fields: [(String, String)]
    let search: String
    @Binding var matches: Int

    var body: some View {
        let shown = fields.enumerated().filter { search.isEmpty || $0.element.0.localizedCaseInsensitiveContains(search) || $0.element.1.localizedCaseInsensitiveContains(search) }
        ScrollView {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: DS.gap, verticalSpacing: 6) {
                ForEach(shown, id: \.offset) { _, field in
                    GridRow {
                        Text(verbatim: field.0).foregroundStyle(DS.ink2).frame(maxWidth: 180, alignment: .leading)
                        Text(verbatim: field.1).foregroundStyle(DS.ink).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .font(DS.code).textSelection(.enabled)
            .padding(12)
        }
        .overlay { if fields.isEmpty { Text(L("无")).font(DS.body).foregroundStyle(DS.ink2) } }
        .onChange(of: shown.count, initial: true) { _, count in matches = count }
    }
}

/// An image body with what it measures; never larger than itself.
private struct BodyImage: View {
    let data: Data
    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: DS.inline) {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: image.size.width, maxHeight: image.size.height)
                if let bitmap = image.representations.first {
                    Text(verbatim: "\(bitmap.pixelsWide) × \(bitmap.pixelsHigh)").font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit()
                }
            } else { Text(L("无法显示此图片")).font(DS.body).foregroundStyle(DS.ink2) }
        }
        .padding(DS.cardPadding).frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: data, initial: true) { _, data in image = NSImage(data: data) }
    }
}
