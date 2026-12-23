import AppKit
import SluiceMenuKit
import SwiftUI

/// Where messages stop. The core keeps them only while the panel reads them, so they are of this
/// session and are never written to the profile.
struct Breakpoint: Codable, Equatable, Identifiable {
    var pattern: String
    var request = true
    var response = false
    var id: String { pattern }
}

/// A request or response the core holds until it is answered.
struct HeldMessage: Decodable, Equatable, Identifiable {
    let id: Int
    let phase: String
    let method: String
    let url: String
    let status: Int?
    let headers: [[String]]
    /// Nil when it is too large to change.
    let base64: String?
    let remainingMs: Int
    enum CodingKeys: String, CodingKey { case id, phase, method, url, status, headers, base64; case remainingMs = "remaining_ms" }

    var isRequest: Bool { phase == "request" }
    var body: Data? { base64.flatMap { Data(base64Encoded: $0) } }
}

/// A held message as text, and the answer it makes.
struct HeldDraft: Equatable {
    var method: String, url: String, status: String, headers: String, body: String
    /// Whether the body is text that can be changed here.
    let editsBody: Bool

    init(_ held: HeldMessage) {
        method = held.method; url = held.url; status = held.status.map(String.init) ?? ""
        headers = held.headers.filter { $0.count == 2 }.map { "\($0[0]): \($0[1])" }.joined(separator: "\n")
        let encoded = held.headers.contains { $0.count == 2 && $0[0].lowercased() == "content-encoding" && $0[1].lowercased() != "identity" }
        let text = encoded ? nil : held.body.flatMap { String(data: $0, encoding: .utf8) }
        body = text ?? ""; editsBody = text != nil
    }

    /// Only what was changed: the rest goes on byte for byte.
    func answer(to held: HeldMessage) throws(RequestDraft.Problem) -> [String: Any] {
        let before = HeldDraft(held)
        var out: [String: Any] = ["action": "continue"]
        if method != before.method {
            let verb = method.trimmingCharacters(in: .whitespaces).uppercased()
            guard RequestDraft.isToken(verb) else { throw .method }
            out["method"] = verb
        }
        if url != before.url {
            guard let address = RequestDraft.address(url) else { throw .url }
            out["url"] = address.absoluteString
        }
        if status != before.status {
            guard let code = Int(status), (200...999).contains(code) else { throw .status }
            out["status"] = code
        }
        if headers != before.headers { out["headers"] = try RequestDraft.headers(headers).map { [$0.0, $0.1] } }
        if editsBody, body != before.body { out["base64"] = Data(body.utf8).base64EncodedString() }
        return out
    }
}

@MainActor @Observable final class Breakpoints {
    private(set) var points: [Breakpoint] = []
    private(set) var held: [HeldMessage] = []
    /// Why the last change or answer did not reach the core.
    var error: String?
    /// The panel's window: with it closed or in the Dock nobody can answer, and nothing is held.
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var reading: Task<Void, Never>?

    func set(_ points: [Breakpoint], api: @escaping @MainActor () -> APIClient?) async {
        guard let client = api() else { error = L("Sluice 未运行"); return }
        do {
            struct Body: Encodable { let points: [Breakpoint] }
            _ = try await client.requestData("POST", "/v1/breakpoints", body: JSONEncoder().encode(Body(points: points.filter { $0.request || $0.response })))
            self.points = points; error = nil
        } catch { self.error = error.localizedDescription; return }
        if points.isEmpty { reading?.cancel(); reading = nil; held = []; return }
        guard reading == nil else { return }
        reading = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, await read(api()) else { break }
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.points = []; self?.held = []; self?.reading = nil
        }
    }

    /// False when the breakpoints are over: the window went, or the core no longer has them.
    private func read(_ client: APIClient?) async -> Bool {
        struct Answer: Decodable { let points: [Breakpoint]; let held: [HeldMessage] }
        guard let client else { return false }
        guard window?.isVisible == true else {
            _ = try? await client.requestData("POST", "/v1/breakpoints", body: Data(#"{"points":[]}"#.utf8))
            return false
        }
        // One read that failed is tried again; the core lets go by itself if they all do.
        guard let data = try? await client.requestData("GET", "/v1/breakpoints", timeout: 5), let answer = try? JSONDecoder().decode(Answer.self, from: data) else { return true }
        if answer.held != held { held = answer.held }
        return !answer.points.isEmpty || !points.contains { $0.request || $0.response }
    }

    func answer(_ held: HeldMessage, _ body: [String: Any], api: APIClient?) async -> Bool {
        guard let api else { return false }
        do {
            _ = try await api.requestData("POST", "/v1/breakpoints/\(held.id)", body: JSONSerialization.data(withJSONObject: body))
            self.held.removeAll { $0.id == held.id }; error = nil
            return true
        } catch let failure as APIError where failure.status == 404 {
            self.held.removeAll { $0.id == held.id }
            error = L("该消息已超时放行")
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
}

/// Over the list while something waits: whose turn it is is never hidden behind a menu.
struct HeldBar: View {
    @Environment(Core.self) private var core
    let open: () -> Void
    var body: some View {
        if !core.breakpoints.points.isEmpty {
            HStack(spacing: DS.inline) {
                Image(systemName: "pause.circle").foregroundStyle(core.breakpoints.held.isEmpty ? DS.ink2 : Verdict.attention.color)
                Text(verbatim: core.breakpoints.held.isEmpty ? Localization.count("%lld 个断点生效中", core.breakpoints.points.count)
                    : Localization.count("%lld 条消息停在断点，等待处理", core.breakpoints.held.count))
                    .font(DS.body).foregroundStyle(DS.ink)
                Spacer()
                Button(core.breakpoints.held.isEmpty ? "编辑断点…" : "查看…", action: open).glassButton().controlSize(.small)
            }
            .padding(.horizontal, 12).frame(height: 36)
            .overlay(alignment: .bottom) { Divider() }
        }
    }
}

struct BreakpointsSheet: View {
    @Environment(Core.self) private var core
    @Environment(\.dismiss) private var dismiss
    /// The selected request's address without its query, offered as a pattern.
    let suggestion: String?
    @State private var pattern = ""
    @State private var selection: HeldMessage.ID?
    @State private var draft: HeldDraft?

    private var model: Breakpoints { core.breakpoints }
    private var chosen: HeldMessage? { model.held.first { $0.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "pause.circle", title: "断点", detail: "匹配的请求或响应将停下等待修改，最长 2 分钟，超时或关闭面板后原样放行")
            points
            if let error = model.error { Text(verbatim: error).font(DS.footnote).foregroundStyle(Verdict.problem.color) }
            Divider()
            HStack(alignment: .top, spacing: DS.gap) {
                if !model.held.isEmpty {
                    waiting.frame(width: 240).clipShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)).groupedCard()
                }
                if let chosen { editor(chosen) } else {
                    Text(L(model.held.isEmpty ? "暂无停住的消息" : "选择一条消息以查看和修改")).font(DS.body).foregroundStyle(DS.ink2).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).glassButton() }
        }
        .resizableSheet(width: 860, minWidth: 720, minHeight: 480, idealHeight: 620)
        .onChange(of: model.held.map(\.id), initial: true) { _, ids in
            if let selection, ids.contains(selection) { return }
            selection = ids.first
        }
        .onChange(of: selection, initial: true) { draft = chosen.map(HeldDraft.init) }
    }

    private var points: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.points) { point in
                HStack(spacing: DS.gap) {
                    Text(verbatim: point.pattern).font(DS.code).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle).appHelp(point.pattern)
                    Spacer()
                    Toggle(L("请求"), isOn: toggle(point, \.request))
                    Toggle(L("响应"), isOn: toggle(point, \.response))
                    Button { change(model.points.filter { $0.id != point.id }) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).actionHelp("移除", detail: "移除此断点")
                }
                .toggleStyle(.checkbox).font(DS.body)
            }
            HStack(spacing: 8) {
                TextField(L("断点地址"), text: $pattern, prompt: Text(L("地址的一部分，或用 * 匹配整个地址")).foregroundStyle(DS.ink2))
                    .accessibilityLabel(L("断点地址")).textFieldStyle(.sheetCode).onSubmit(add)
                Button("添加", action: add).disabled(typed.isEmpty || model.points.contains { $0.pattern == typed }).glassButton()
            }
            if let suggestion, !model.points.contains(where: { $0.pattern == suggestion }) {
                Button { change(model.points + [Breakpoint(pattern: suggestion)]) } label: { Label(L("在所选请求的地址设断点"), systemImage: "plus") }.inlineLink().appHelp(suggestion)
            }
        }
    }

    private var waiting: some View {
        PickList(items: model.held, id: \.id, selection: $selection) { held in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(verbatim: held.isRequest ? L("请求") + " " + held.method : L("响应") + " \(held.status ?? 0)").font(DS.bodyStrong)
                    Spacer()
                    Text(verbatim: L("\(held.remainingMs / 1000) 秒")).font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit().appHelp(L("剩余等待时间"))
                }
                Text(verbatim: held.url).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    @ViewBuilder private func editor(_ held: HeldMessage) -> some View {
        if let draft {
            let value = Binding(get: { self.draft ?? draft }, set: { self.draft = $0 })
            VStack(alignment: .leading, spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if held.isRequest {
                            HStack(alignment: .top, spacing: DS.gap) {
                                SheetField(label: "方法", prompt: "GET", text: value.method).frame(width: 96)
                                SheetField(label: "地址", prompt: "https://example.com/path", text: value.url)
                            }
                        } else { SheetField(label: "状态码", prompt: "200", text: value.status).frame(width: 96) }
                        SheetField(label: "头", prompt: "名称: 值，每行一个", text: value.headers, multiline: true)
                        if draft.editsBody { SheetField(label: "正文", prompt: "无正文", text: value.body, multiline: true) }
                        else { Text(L("正文过大、已压缩或不是文本，将原样放行")).font(DS.footnote).foregroundStyle(DS.ink2) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                HStack(spacing: DS.inline) {
                    Button("阻止", role: .destructive) { send(held, ["action": "abort"]) }.glassButton().appHelp(L("不再继续，应用会收到错误"))
                    Spacer()
                    Button("原样放行") { send(held, ["action": "continue"]) }.glassButton()
                    Button("应用修改并放行") {
                        // Read now: ⌘↩ runs the action of an earlier redraw, with the text half typed.
                        guard let written = self.draft else { return }
                        do throws(RequestDraft.Problem) { send(held, try written.answer(to: held)) } catch { model.error = error.text }
                    }
                    .keyboardShortcut(.return, modifiers: .command).disabled(draft == HeldDraft(held)).glassButton(prominent: true)
                }
            }
        }
    }

    private var typed: String { pattern.trimmingCharacters(in: .whitespaces) }
    private func add() {
        guard !typed.isEmpty, !model.points.contains(where: { $0.pattern == typed }) else { return }
        change(model.points + [Breakpoint(pattern: typed)]); pattern = ""
    }
    private func change(_ points: [Breakpoint]) { Task { await model.set(points) { core.api } } }
    private func toggle(_ point: Breakpoint, _ key: WritableKeyPath<Breakpoint, Bool>) -> Binding<Bool> {
        Binding(get: { point[keyPath: key] }, set: { on in
            change(model.points.map { var item = $0; if item.id == point.id { item[keyPath: key] = on }; return item })
        })
    }
    private func send(_ held: HeldMessage, _ body: [String: Any]) { Task { _ = await model.answer(held, body, api: core.api) } }
}
