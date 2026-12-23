import Foundation

/// A JSON value as it was written: members in their order, numbers with their digits (a 19-digit id
/// read as a double loses its end).
indirect enum JSONNode: Equatable, Sendable {
    case object([(key: String, value: JSONNode)]), array([JSONNode]), string(String), number(String), bool(Bool), null

    static func == (a: JSONNode, b: JSONNode) -> Bool {
        switch (a, b) {
        case (.object(let x), .object(let y)): x.count == y.count && zip(x, y).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        case (.array(let x), .array(let y)): x == y
        case (.string(let x), .string(let y)), (.number(let x), .number(let y)): x == y
        case (.bool(let x), .bool(let y)): x == y
        case (.null, .null): true
        default: false
        }
    }

    var children: [(label: String, value: JSONNode)] {
        switch self {
        case .object(let members): members.map { ($0.key, $0.value) }
        case .array(let items): items.enumerated().map { (String($0.offset), $0.element) }
        default: []
        }
    }
    var isContainer: Bool { switch self { case .object, .array: true; default: false } }

    /// Nil when `text` is not one whole JSON value. Deeper than `limit` is refused, not followed: a
    /// body is someone else's, and recursion without end would take the app down.
    static func parse(_ text: String, limit: Int = 256) -> JSONNode? {
        var parser = Parser(bytes: Array(text.utf8), limit: limit)
        parser.space()
        guard let node = parser.value(0) else { return nil }
        parser.space()
        return parser.at == parser.bytes.count ? node : nil
    }

    private struct Parser {
        let bytes: [UInt8]
        let limit: Int
        var at = 0
        init(bytes: [UInt8], limit: Int) { self.bytes = bytes; self.limit = limit }

        mutating func space() { while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 } }
        mutating func take(_ byte: UInt8) -> Bool {
            guard at < bytes.count, bytes[at] == byte else { return false }
            at += 1; return true
        }
        mutating func word(_ word: String) -> Bool {
            let wanted = Array(word.utf8)
            guard bytes.count - at >= wanted.count, Array(bytes[at..<(at + wanted.count)]) == wanted else { return false }
            at += wanted.count; return true
        }
        mutating func value(_ depth: Int) -> JSONNode? {
            guard depth < limit, at < bytes.count else { return nil }
            switch bytes[at] {
            case UInt8(ascii: "{"):
                at += 1; space()
                var members: [(key: String, value: JSONNode)] = []
                if take(UInt8(ascii: "}")) { return .object([]) }
                while true {
                    space()
                    guard let key = string() else { return nil }
                    space()
                    guard take(UInt8(ascii: ":")) else { return nil }
                    space()
                    guard let item = value(depth + 1) else { return nil }
                    members.append((key, item)); space()
                    if take(UInt8(ascii: ",")) { continue }
                    return take(UInt8(ascii: "}")) ? .object(members) : nil
                }
            case UInt8(ascii: "["):
                at += 1; space()
                var items: [JSONNode] = []
                if take(UInt8(ascii: "]")) { return .array([]) }
                while true {
                    space()
                    guard let item = value(depth + 1) else { return nil }
                    items.append(item); space()
                    if take(UInt8(ascii: ",")) { continue }
                    return take(UInt8(ascii: "]")) ? .array(items) : nil
                }
            case UInt8(ascii: "\""): return string().map(JSONNode.string)
            case UInt8(ascii: "t"): return word("true") ? .bool(true) : nil
            case UInt8(ascii: "f"): return word("false") ? .bool(false) : nil
            case UInt8(ascii: "n"): return word("null") ? .null : nil
            default:
                let start = at
                while at < bytes.count, "+-0123456789.eE".utf8.contains(bytes[at]) { at += 1 }
                guard at > start, let text = String(bytes: bytes[start..<at], encoding: .utf8), Double(text) != nil else { return nil }
                return .number(text)
            }
        }
        mutating func string() -> String? {
            guard take(UInt8(ascii: "\"")) else { return nil }
            let start = at
            var escaped = false
            while at < bytes.count {
                if bytes[at] == UInt8(ascii: "\\") { escaped = true; at += 2; continue }
                if bytes[at] == UInt8(ascii: "\"") {
                    let raw = bytes[start..<at]
                    at += 1
                    guard escaped else { return String(bytes: raw, encoding: .utf8) }
                    // The system's decoder knows the escapes, surrogate pairs among them.
                    return try? JSONDecoder().decode(String.self, from: Data([UInt8(ascii: "\"")] + raw + [UInt8(ascii: "\"")]))
                }
                at += 1
            }
            return nil
        }
    }

    /// The value written out, two spaces a level.
    func pretty(_ indent: Int = 0) -> String {
        let pad = String(repeating: "  ", count: indent), inner = pad + "  "
        return switch self {
        case .object(let members) where !members.isEmpty:
            "{\n" + members.map { inner + Self.quoted($0.key) + ": " + $0.value.pretty(indent + 1) }.joined(separator: ",\n") + "\n" + pad + "}"
        case .array(let items) where !items.isEmpty:
            "[\n" + items.map { inner + $0.pretty(indent + 1) }.joined(separator: ",\n") + "\n" + pad + "]"
        case .object: "{}"
        case .array: "[]"
        case .string(let text): Self.quoted(text)
        case .number(let text): text
        case .bool(let value): value ? "true" : "false"
        case .null: "null"
        }
    }
    static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

/// A name and its value from a query or a form.
struct FormField: Equatable, Identifiable {
    let id: Int
    let name: String
    let value: String

    static func parse(_ text: String) -> [FormField] {
        func plain(_ part: Substring) -> String {
            let spaced = part.replacingOccurrences(of: "+", with: " ")
            return spaced.removingPercentEncoding ?? spaced
        }
        return text.split(separator: "&").enumerated().map { index, pair in
            let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return FormField(id: index, name: plain(halves[0]), value: halves.count > 1 ? plain(halves[1]) : "")
        }
    }
    static func query(of url: String) -> [FormField] {
        guard let mark = url.firstIndex(of: "?") else { return [] }
        return parse(String(url[url.index(after: mark)...].prefix { $0 != "#" }))
    }
}

struct GraphQLRequest: Equatable {
    let operation: String?
    let query: String
    let variables: JSONNode?

    /// A JSON body with a GraphQL document in `query` (one request; a batch reads as plain JSON).
    init?(_ node: JSONNode) {
        guard case .object(let members) = node, case .string(let query)? = members.first(where: { $0.key == "query" })?.value,
              query.contains("{") else { return nil }
        self.query = query
        if case .string(let name)? = members.first(where: { $0.key == "operationName" })?.value { operation = name } else { operation = nil }
        let variables = members.first { $0.key == "variables" }?.value
        self.variables = variables == .null ? nil : variables
    }
}

/// What a body is, judged from its bytes and what its headers say, for the panel to show.
enum BodyContent: Equatable {
    case none
    /// Kept once and given up for newer requests.
    case dropped
    /// Compressed in a way the core does not read.
    case opaque(String)
    case json(JSONNode)
    case graphQL(GraphQLRequest, JSONNode)
    case form([FormField])
    /// Protocol Buffers without their schema, fields by number.
    case protobuf(JSONNode)
    case image(Data)
    case text(String)
    case binary(Data)

    static func read(_ body: HTTPExchange.Body?, headers: [HTTPExchange.Header]) -> BodyContent {
        guard let body, !body.isEmpty else { return .none }
        if body.dropped { return .dropped }
        if body.isOpaque { return .opaque(body.encoding ?? "") }
        let type = headers.first { $0.name.lowercased() == "content-type" }?.value.lowercased() ?? ""
        if isImage(body.data, type: type) { return .image(body.data) }
        // Before the text: a short message can be valid UTF-8.
        if Protobuf.isType(type), !body.truncated, let node = Protobuf.isGRPC(type) ? Protobuf.readGRPC(body.data) : Protobuf.read(body.data) { return .protobuf(node) }
        guard let text = body.text else { return .binary(body.data) }
        if type.contains("x-www-form-urlencoded") { return .form(FormField.parse(text)) }
        // By its first character too: many servers send JSON as text/plain.
        if !body.truncated, let first = text.first(where: { !$0.isWhitespace }), type.contains("json") || first == "{" || first == "[", let node = JSONNode.parse(text) {
            if let request = GraphQLRequest(node) { return .graphQL(request, node) }
            return .json(node)
        }
        return .text(text)
    }

    /// By the first bytes: a type alone is often wrong. SVG is text and shown as such.
    static func isImage(_ data: Data, type: String) -> Bool {
        let head = [UInt8](data.prefix(12))
        func starts(_ bytes: [UInt8]) -> Bool { head.starts(with: bytes) }
        return starts([0x89, 0x50, 0x4E, 0x47]) || starts([0xFF, 0xD8, 0xFF]) || starts([0x47, 0x49, 0x46, 0x38]) || starts([0x00, 0x00, 0x01, 0x00])
            || (starts([0x52, 0x49, 0x46, 0x46]) && head.dropFirst(8).elementsEqual([0x57, 0x45, 0x42, 0x50]))
            || (type.hasPrefix("image/") && head.dropFirst(4).prefix(4).elementsEqual([0x66, 0x74, 0x79, 0x70]))
    }

    /// "00000010  48 65 …  He…", sixteen bytes a line, for at most `limit` bytes.
    static func hex(_ data: Data, limit: Int = 64 * 1024) -> String {
        let bytes = [UInt8](data.prefix(limit))
        return stride(from: 0, to: bytes.count, by: 16).map { start in
            let line = bytes[start..<min(start + 16, bytes.count)]
            let codes = line.map { String(format: "%02x", $0) }.joined(separator: " ")
            let words = String(line.map { (0x20..<0x7F).contains($0) ? Character(UnicodeScalar($0)) : "." })
            return String(format: "%08x  ", start) + codes.padding(toLength: 47, withPad: " ", startingAt: 0) + "  " + words
        }.joined(separator: "\n")
    }
}
