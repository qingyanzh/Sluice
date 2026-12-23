import Foundation

/// A Protocol Buffers message read without its schema: field numbers and what the wire says of
/// their values. Names and exact types are only in the .proto, which a captured request has not.
enum Protobuf {
    /// Nil when `data` is not one whole message.
    static func read(_ data: Data) -> JSONNode? {
        var fields = 0
        return message([UInt8](data)[...], depth: 0, fields: &fields)
    }

    /// The messages of a gRPC body: each after a flag byte and its length. Nil when it is not that,
    /// or a message is compressed.
    static func readGRPC(_ data: Data) -> JSONNode? {
        let bytes = [UInt8](data)
        var at = 0, out: [JSONNode] = [], fields = 0
        while at < bytes.count {
            guard bytes.count - at >= 5, bytes[at] == 0 else { return nil }
            let length = bytes[(at + 1)..<(at + 5)].reduce(0) { $0 << 8 | Int($1) }
            guard length <= bytes.count - at - 5, let node = message(bytes[(at + 5)..<(at + 5 + length)], depth: 0, fields: &fields) else { return nil }
            out.append(node); at += 5 + length
        }
        return out.isEmpty ? nil : out.count == 1 ? out[0] : .array(out)
    }

    /// `fields` counts over the whole body: bytes that only look like messages must not run on.
    private static func message(_ bytes: ArraySlice<UInt8>, depth: Int, fields: inout Int) -> JSONNode? {
        guard depth < 32 else { return nil }
        var at = bytes.startIndex, members: [(key: String, value: JSONNode)] = []
        func varint() -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from: 0, to: 64, by: 7) {
                guard at < bytes.endIndex else { return nil }
                let byte = bytes[at]; at += 1
                value |= UInt64(byte & 0x7F) << UInt64(shift)
                if byte & 0x80 == 0 { return value }
            }
            return nil
        }
        func fixed(_ count: Int) -> UInt64? {
            guard bytes.endIndex - at >= count else { return nil }
            defer { at += count }
            return bytes[at..<(at + count)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        while at < bytes.endIndex {
            fields += 1
            guard fields <= 200_000, let tag = varint(), tag >> 3 > 0, tag >> 3 < 1 << 29 else { return nil }
            let value: JSONNode
            switch tag & 7 {
            case 0: guard let number = varint() else { return nil }; value = .number(String(number))
            // Four or eight bytes are a number or a floating one; the likelier of the two.
            case 1: guard let bits = fixed(8) else { return nil }; value = number(Double(bitPattern: bits), or: bits)
            case 5: guard let bits = fixed(4) else { return nil }; value = number(Double(Float(bitPattern: UInt32(bits))), or: bits)
            case 2:
                guard let length = varint(), length <= UInt64(bytes.endIndex - at) else { return nil }
                let content = bytes[at..<(at + Int(length))]; at += Int(length)
                // Words first: many short words are also well-formed messages.
                if let text = String(bytes: content, encoding: .utf8), text.unicodeScalars.allSatisfy({ $0.value >= 0x20 || "\n\r\t".unicodeScalars.contains($0) }) { value = .string(text) }
                else if let inner = message(content, depth: depth + 1, fields: &fields) { value = inner }
                else { value = .string(content.map { String(format: "%02x", $0) }.joined(separator: " ")) }
            default: return nil
            }
            members.append((String(tag >> 3), value))
        }
        return .object(members)
    }

    private static func number(_ floating: Double, or bits: UInt64) -> JSONNode {
        let size = abs(floating)
        return .number(floating.isFinite && (size == 0 && bits == 0 || (1e-6...1e15).contains(size)) ? (floating == floating.rounded() ? String(Int64(floating)) : String(floating)) : String(bits))
    }

    static func isType(_ type: String) -> Bool { type.contains("protobuf") || isGRPC(type) }
    static func isGRPC(_ type: String) -> Bool { type.hasPrefix("application/grpc") }
}
