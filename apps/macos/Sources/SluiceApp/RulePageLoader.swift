import Foundation

/// File IO and parsing run on the actor executor, not the UI thread. Attribute
/// checks allow revisiting a page without reparsing an unchanged configuration.
actor RulePageLoader {
    static let shared = RulePageLoader()
    private struct Snapshot {
        let modified: Date?
        let size: UInt64?
        let rows: [RuleRow]
    }
    private var snapshots: [String: Snapshot] = [:]
    func load(path: String) throws -> [RuleRow] {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let modified = attributes[.modificationDate] as? Date
        let size = (attributes[.size] as? NSNumber)?.uint64Value
        if let cached = snapshots[path], cached.modified == modified, cached.size == size { return cached.rows }
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let rows = Self.parse(text)
        if snapshots.count >= 8 { snapshots.removeAll(keepingCapacity: true) }
        snapshots[path] = Snapshot(modified: modified, size: size, rows: rows)
        return rows
    }
    static func parse(_ text: String) -> [RuleRow] {
        ConfigText.lines(of: "Rule", in: text).enumerated().map { i, line in
            let parts = StructuredConfig.splitRule(line)
            let type = parts.first ?? ""
            if type.uppercased() == "FINAL" {
                return RuleRow(id: i + 1, type: type, value: "", policy: parts.count > 1 ? parts[1] : "", options: parts.dropFirst(2).joined(separator: ","))
            }
            return RuleRow(id: i + 1, type: type, value: parts.count > 1 ? parts[1] : "",
                           policy: parts.count > 2 ? parts[2] : "", options: parts.dropFirst(3).joined(separator: ","))
        }
    }
}
