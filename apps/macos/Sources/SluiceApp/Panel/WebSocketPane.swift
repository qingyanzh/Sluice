import SluiceMenuKit
import SwiftUI

/// The messages of a WebSocket in the order they passed. Their contents are the exchange's two
/// bodies, one after another; each message says where its own lies.
struct WebSocketLog: Decodable, Equatable {
    struct Message: Decodable, Equatable {
        let ms: Int64, client: Bool, op: Int, offset: Int, kept: Int, size: Int, compressed: Bool
        var kind: String {
            switch op {
            case 1: "文本"
            case 2: "二进制"
            case 8: "关闭"
            case 9: "Ping"
            case 10: "Pong"
            default: "\(op)"
            }
        }
    }
    let list: [Message]
    /// Passed after the list was full.
    let more: Int

    /// A message's bytes as a body, for the same views a body has.
    static func body(_ message: Message, of exchange: HTTPExchange) -> HTTPExchange.Body {
        let all = message.client ? exchange.requestBody : exchange.responseBody
        let start = message.offset, end = message.offset + message.kept
        let data = all.flatMap { body in start >= 0 && end >= start && end <= body.data.count ? body.data.dropFirst(start).prefix(message.kept) : nil }.map { Data($0) } ?? Data()
        return .init(size: message.size, truncated: data.count < message.size, encoding: message.compressed ? "permessage-deflate" : nil,
                     dropped: all?.dropped == true && message.size > 0, data: data)
    }
}

struct WebSocketPane: View {
    let exchange: HTTPExchange
    let log: WebSocketLog
    @State private var selection: Int?
    @State private var search = ""

    /// Too narrow for the list and a message side by side: one over the other.
    @State private var narrow = false

    var body: some View {
        let layout = narrow ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            VStack(spacing: 0) {
                HStack {
                    Text(verbatim: Localization.count("%lld 条消息", log.list.count + log.more)).font(DS.bodyStrong).foregroundStyle(DS.ink)
                    if log.more > 0 { Text(verbatim: String(format: L("仅列出前 %lld 条"), log.list.count)).font(DS.footnote).foregroundStyle(DS.ink2) }
                    Spacer()
                }
                .padding(.horizontal, 12).frame(height: 40)
                Divider()
                PickList(items: shown, id: \.offset, selection: $selection) { row($0.element) }
                .overlay { if log.list.isEmpty { Text(L("暂无消息")).font(DS.body).foregroundStyle(DS.ink2) } }
                Divider()
                HStack { SystemSearchField(prompt: "在消息中搜索", text: $search).frame(maxWidth: 240); Spacer(minLength: 0) }
                    .padding(.horizontal, 12).frame(height: 36)
            }
            .frame(minWidth: 240, maxWidth: .infinity)
            Divider()
            if let selection, log.list.indices.contains(selection) {
                MessagePane(side: log.list[selection].client ? .request : .response, exchange: exchange, single: log.list[selection])
            } else {
                Text(L("选择一条消息以查看内容")).font(DS.body).foregroundStyle(DS.ink2).frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // The room given, not the width both sides ask for.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { $0.size.width < 2 * MessagePane.minWidth } action: { narrow = $0 }
    }

    private var shown: [(offset: Int, element: WebSocketLog.Message)] {
        let all = Array(log.list.enumerated())
        guard !search.isEmpty else { return all }
        return all.filter { preview($0.element, limit: .max).localizedCaseInsensitiveContains(search) }
    }

    private func row(_ message: WebSocketLog.Message) -> some View {
        HStack(spacing: DS.inline) {
            Image(systemName: message.client ? "arrow.up" : "arrow.down").foregroundStyle(DS.ink2).accessibilityLabel(L(message.client ? "发出" : "收到"))
            Text(verbatim: DisplayFormat.timestamp(Date(timeIntervalSince1970: Double(message.ms) / 1000))).foregroundStyle(DS.ink2).monospacedDigit()
            Text(verbatim: message.op == 1 ? preview(message, limit: 200) : L(message.kind)).lineLimit(1).foregroundStyle(message.op == 1 ? DS.ink : DS.ink2)
            Spacer(minLength: DS.inline)
            Text(verbatim: DisplayFormat.bytes(Int64(message.size), precision: .detail)).foregroundStyle(DS.ink2).monospacedDigit()
        }
        .font(DS.body)
    }

    private func preview(_ message: WebSocketLog.Message, limit: Int) -> String {
        let body = WebSocketLog.body(message, of: exchange)
        return String(decoding: body.data.prefix(limit), as: UTF8.self).replacingOccurrences(of: "\n", with: " ")
    }
}
