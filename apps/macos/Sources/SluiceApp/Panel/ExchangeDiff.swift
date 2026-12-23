import Foundation
import SwiftUI

/// What differs between two exchanges, section by section, as lines.
struct ExchangeDiff: Equatable {
    struct Line: Equatable, Identifiable {
        enum Change { case same, removed, added }
        let id: Int
        let change: Change
        let text: String
    }
    struct Section: Equatable, Identifiable {
        let title: String
        let lines: [Line]
        /// Too long to compare line by line; whether they are equal is still known.
        var tooLong = false
        var id: String { title }
        /// Equal lines past `limit`, counted and not kept.
        var more = 0
        var differs: Bool { lines.contains { $0.change != .same } }

        /// The section as it is shown: with `onlyChanges`, each run of equal lines is their number.
        enum Row: Equatable { case line(Line), same(Int), empty, tooLong }
        func rows(onlyChanges: Bool) -> [Row] {
            if tooLong { return [.tooLong] }
            if lines.isEmpty { return [.empty] }
            var out: [Row] = [], equal = 0
            func fold() { if equal > 0 { out.append(.same(equal)); equal = 0 } }
            for line in lines {
                if onlyChanges, line.change == .same { equal += 1 } else { fold(); out.append(.line(line)) }
            }
            equal += more
            fold()
            return out
        }
    }
    let sections: [Section]
    var differs: Bool { sections.contains(where: \.differs) }

    /// Past this many lines a side, finding the shortest difference takes longer than a person waits.
    static let limit = 4_000

    init(_ a: HTTPExchange, _ b: HTTPExchange) {
        func head(_ exchange: HTTPExchange) -> [String] { ["\(exchange.method) \(exchange.url)"] }
        func list(_ headers: [HTTPExchange.Header]) -> [String] { headers.map { "\($0.name.lowercased()): \($0.value)" }.sorted() }
        func body(_ body: HTTPExchange.Body?, _ headers: [HTTPExchange.Header]) -> [String] {
            switch BodyContent.read(body, headers: headers) {
            case .none: []
            case .dropped: [L("正文已让给更新的请求，不再保留")]
            case .json(let node), .graphQL(_, let node), .protobuf(let node): node.pretty().components(separatedBy: "\n")
            case .form(let fields): fields.map { "\($0.name)=\($0.value)" }
            case .text(let text): text.components(separatedBy: "\n")
            case .image(let data), .binary(let data): BodyContent.hex(data).components(separatedBy: "\n")
            case .opaque: BodyContent.hex(body?.data ?? Data()).components(separatedBy: "\n")
            }
        }
        sections = [
            Self.section("请求", head(a), head(b)),
            Self.section("请求头", list(a.requestHeaders), list(b.requestHeaders)),
            Self.section("请求正文", body(a.requestBody, a.requestHeaders), body(b.requestBody, b.requestHeaders)),
            Self.section("状态", [a.status.map(String.init) ?? a.error ?? "—"], [b.status.map(String.init) ?? b.error ?? "—"]),
            Self.section("响应头", list(a.responseHeaders), list(b.responseHeaders)),
            Self.section("响应正文", body(a.responseBody, a.responseHeaders), body(b.responseBody, b.responseHeaders)),
        ]
    }

    static func section(_ title: String, _ a: [String], _ b: [String]) -> Section {
        if a == b { return Section(title: title, lines: a.prefix(limit).enumerated().map { Line(id: $0.offset, change: .same, text: $0.element) }, more: max(0, a.count - limit)) }
        guard a.count <= limit, b.count <= limit else { return Section(title: title, lines: [], tooLong: true) }
        var removed: Set<Int> = [], added: Set<Int> = []
        for change in b.difference(from: a) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        var lines: [Line] = [], i = 0, j = 0
        func add(_ change: Line.Change, _ text: String) { lines.append(Line(id: lines.count, change: change, text: text)) }
        while i < a.count || j < b.count {
            if i < a.count, removed.contains(i) { add(.removed, a[i]); i += 1 }
            else if j < b.count, added.contains(j) { add(.added, b[j]); j += 1 }
            else { add(.same, b[j]); i += 1; j += 1 }
        }
        return Section(title: title, lines: lines)
    }
}

/// Two requests compared. Which side a line is from is a sign before it, not a colour alone.
struct ExchangeDiffSheet: View {
    @Environment(\.dismiss) private var dismiss
    let first: HTTPExchange
    let second: HTTPExchange
    @State private var diff: ExchangeDiff?
    @State private var onlyChanges = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "arrow.left.arrow.right", title: "对比请求", detail: "“−”仅在基准中，“+”仅在所选请求中；头按名称排序后比较")
            Toggle(L("仅显示不同之处"), isOn: $onlyChanges).toggleStyle(.checkbox).font(DS.body)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let diff {
                        if !diff.differs && !diff.sections.contains(where: \.tooLong) { Text(L("两个请求没有不同")).font(DS.body).foregroundStyle(DS.ink2).padding(.vertical, 8) }
                        ForEach(diff.sections) { section in
                            Text(L(section.title)).font(DS.bodyStrong).foregroundStyle(DS.ink).padding(.top, 12).padding(.bottom, 4)
                            // The section in the identity: a lazy stack leaves out what repeats one.
                            ForEach(section.rows(onlyChanges: onlyChanges).enumerated().map { (id: "\(section.title)/\($0.offset)", row: $0.element) }, id: \.id) { row($0.row) }
                        }
                    } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(DS.cardPadding) }
                }
                .padding(.horizontal, 12).padding(.bottom, 12).textSelection(.enabled)
            }
            .groupedCard()
            SheetDoneFooter { dismiss() }
        }
        .resizableSheet(width: 860, minWidth: 560, minHeight: 360, idealHeight: 600)
        .task {
            let (first, second) = (first, second)
            diff = await Task.detached(priority: .userInitiated) { ExchangeDiff(first, second) }.value
        }
    }

    @ViewBuilder private func row(_ row: ExchangeDiff.Section.Row) -> some View {
        switch row {
        case .line(let one): line(one)
        case .same(let count): note(Localization.count("%lld 行相同", count))
        case .empty: note(L("双方都没有内容"))
        case .tooLong: note(L("内容不同，但过长，无法逐行比较"))
        }
    }
    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(DS.footnote).foregroundStyle(DS.ink2).padding(.leading, 24).padding(.vertical, 2)
    }

    private func line(_ line: ExchangeDiff.Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: line.change == .same ? " " : line.change == .added ? "+" : "−").foregroundStyle(DS.ink2).frame(width: 12)
                .accessibilityLabel(L(line.change == .same ? "相同" : line.change == .added ? "仅在所选请求中" : "仅在基准中"))
            Text(verbatim: line.text).foregroundStyle(line.change == .same ? DS.ink2 : DS.ink).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(DS.code).padding(.vertical, 2).padding(.horizontal, 4)
        .background(line.change == .added ? DS.rowSelected : line.change == .removed ? DS.rowHover : .clear)
    }
}
