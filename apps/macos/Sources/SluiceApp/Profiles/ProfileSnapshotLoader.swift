import Foundation

actor ProfileSnapshotLoader {
    static let shared = ProfileSnapshotLoader()
    struct Snapshot {
        let text: String
        let summary: ConfigSummary
    }
    private struct Entry { let modified: Date?; let size: UInt64; let snapshot: Snapshot }
    private var entries: [String: Entry] = [:]
    func load(_ path: String) throws -> Snapshot {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let modified = attributes[.modificationDate] as? Date
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        if let entry = entries[path], entry.modified == modified, entry.size == size { return entry.snapshot }
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let snapshot = Snapshot(text: text, summary: ConfigSummary(text: text))
        if entries.count >= 16 { entries.removeAll(keepingCapacity: true) }
        entries[path] = Entry(modified: modified, size: size, snapshot: snapshot)
        return snapshot
    }
}
