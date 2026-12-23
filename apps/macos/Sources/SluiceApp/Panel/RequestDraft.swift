import Foundation
import SluiceMenuKit
import SwiftUI

/// A captured request as text to change and send again.
struct RequestDraft: Equatable {
    var method: String
    var url: String
    /// "Name: value", one a line.
    var headers: String
    var body: String
    /// A body the captured bytes of which are not text: sent as it was, not editable.
    let binary: Data?
    /// Why the body here is not the request's own, for the person to fill in.
    let missingBody: String?

    init(_ exchange: HTTPExchange) {
        method = exchange.method.uppercased(); url = exchange.url
        headers = exchange.portableRequestHeaders.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
        let text = exchange.replayData.flatMap { String(data: $0, encoding: .utf8) }
        body = text ?? ""
        binary = text == nil ? exchange.replayData : nil
        missingBody = exchange.replayObstacle
    }

    enum Problem: Error, Equatable { case method, url, status, header(Int) }

    /// Headers written "Name: value", one a line.
    static func headers(_ text: String) throws(Problem) -> [(String, String)] {
        var out: [(String, String)] = []
        for (index, line) in text.components(separatedBy: .newlines).enumerated() where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw .header(index + 1) }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard isToken(name) else { throw .header(index + 1) }
            out.append((name, line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        return out
    }
    /// The address as it is sent, nil when it is none. It goes as written: `URL` escapes all of it once
    /// one character needs that, the `%` of what was escaped already too (`x%20y|z` became
    /// `x%2520y%7Cz`, another address). Only what the core cannot carry is changed (`http::Uri`).
    static func address(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false,
              let start = text.range(of: "://")?.upperBound else { return nil }
        let end = text[start...].firstIndex { "/?#".contains($0) } ?? text.endIndex
        var authority = String(text[start..<end])
        if !authority.utf8.allSatisfy({ $0 < 0x80 }) {
            // A name in another script has an ASCII form, which `URL` knows.
            guard let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.encodedHost, !host.contains("%") else { return nil }
            authority = (authority.lastIndex(of: "@").map { String(authority[...$0]) } ?? "") + host + (url.port.map { ":\($0)" } ?? "")
        }
        var query = false, rest = ""
        for scalar in text[end...].unicodeScalars {
            if scalar == "?" { query = true }
            let refused = scalar.value <= 0x20 || scalar.value == 0x7F || scalar == "<" || scalar == ">" || scalar == (query ? "\"" : "`")
            if refused { rest += String(format: "%%%02X", scalar.value) } else { rest.unicodeScalars.append(scalar) }
        }
        return text[..<start] + authority + rest
    }
    /// A name as HTTP allows it (RFC 9110, token).
    static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "!#$%&'*+-.^_`|~".unicodeScalars.contains($0)) }
    }

    struct Written { let method: String, url: String, headers: [(String, String)], body: Data? }

    func written() throws(Problem) -> Written {
        let verb = method.trimmingCharacters(in: .whitespaces)
        guard Self.isToken(verb) else { throw .method }
        guard let url = Self.address(url) else { throw .url }
        return Written(method: verb.uppercased(), url: url, headers: try Self.headers(headers), body: binary ?? (body.isEmpty ? nil : Data(body.utf8)))
    }
    var problem: Problem? { do throws(Problem) { _ = try written(); return nil } catch { return error } }
}

extension RequestDraft.Problem {
    var text: String {
        switch self {
        case .method: L("方法只能包含字母、数字与少数符号")
        case .url: L("地址须以 http:// 或 https:// 开头并包含主机")
        case .status: L("状态码须为 200 至 999")
        case .header(let line): String(format: L("第 %lld 行不是“名称: 值”"), line)
        }
    }
}

/// Changes a captured request and sends it through Sluice, where it is listed like any other.
struct EditRequestSheet: View {
    @Environment(Core.self) private var core
    @Environment(\.dismiss) private var dismiss
    @State var draft: RequestDraft
    @State private var sending = false
    @State private var answer: HTTPExchange?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "square.and.pencil", title: "编辑并重发", detail: "经 Sluice 发出，按规则分流，并出现在请求列表中")
            HStack(alignment: .top, spacing: DS.gap) {
                SheetField(label: "方法", prompt: "GET", text: $draft.method).frame(width: 96)
                SheetField(label: "地址", prompt: "https://example.com/path", text: $draft.url)
            }
            SheetField(label: "头", prompt: "名称: 值，每行一个", text: $draft.headers, multiline: true)
            if let binary = draft.binary {
                Text(verbatim: String(format: L("正文不是文本（%@），将原样发送"), DisplayFormat.bytes(Int64(binary.count), precision: .detail))).font(DS.footnote).foregroundStyle(DS.ink2)
            } else {
                SheetField(label: "正文", prompt: "无正文", text: $draft.body, multiline: true)
            }
            if let missing = draft.missingBody { Text(L(missing)).font(DS.footnote).foregroundStyle(Verdict.attention.color).fixedSize(horizontal: false, vertical: true) }
            if let failure { Text(verbatim: failure).font(DS.body).foregroundStyle(Verdict.problem.color).textSelection(.enabled) }
            if let answer {
                MessagePane(side: .response, exchange: answer).frame(height: 280)
                    .clipShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)).groupedCard()
            }
            SheetButtons {
                if let problem = draft.problem { Text(verbatim: problem.text).font(DS.footnote).foregroundStyle(Verdict.problem.color) }
            } buttons: {
                if sending { ProgressView().controlSize(.small) }
                SheetCancelButton(title: "关闭") { dismiss() }
                Button("发送") { send() }.keyboardShortcut(.return, modifiers: .command).disabled(sending || draft.problem != nil).glassButton(prominent: true)
            }
        }
        .fittedSheet(width: 640)
    }

    private func send() {
        guard let written = try? draft.written() else { return }
        sending = true; failure = nil
        Task {
            do { answer = try await core.send(method: written.method, url: written.url, headers: written.headers, body: written.body) }
            catch { answer = nil; failure = String(format: L("发送失败：%@"), error.localizedDescription) }
            sending = false
        }
    }
}
