import Foundation

/// The events, kept on disk as well as in memory: what the app reported can be read after
/// the fact (`~/Library/Logs/Sluice/events.log`), not only while its window is open. Titles,
/// reasons and codes only; details, which can quote addresses, stay in memory.
struct EventJournal {
    let url: URL
    var limit = 1 << 20
    /// Also hands each line to the protected log store; only the app's own journal does.
    var forward: (@Sendable (Data) -> Void)? = nil

    static let standard = EventJournal(url: Core.logDir.appendingPathComponent("events.log"),
                                       forward: { ProtectedLogForwarder.shared.append(.events, $0) })

    func record(_ event: AppEvent, resolved: Bool = false, now: Date = Date()) {
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime]
        var line = "\(clock.string(from: now)) [\(resolved ? "resolved" : event.level.rawValue)] \(event.title) key=\(event.key)"
        if !resolved, let hint = event.hint, !hint.isEmpty { line += " · \(hint)" }
        append(line.replacingOccurrences(of: "\n", with: " ") + "\n")
    }

    private func append(_ line: String) {
        forward?(Data(line.utf8))
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > limit {
            let previous = url.deletingPathExtension().appendingPathExtension("1.log")
            try? fm.removeItem(at: previous)
            try? fm.moveItem(at: url, to: previous)
        }
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }
}
