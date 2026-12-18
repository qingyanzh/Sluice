import Combine
import AppKit
import Foundation
import NetworkExtension
import ServiceManagement
import SluiceMenuKit
import SwiftUI

// The core's log output: parsing lines into the log and the request list.
extension Core {
    func ingest(_ data: Data) {
        for line in outputLines.append(data) { parse(line) }
    }

    private static let logPattern = #/^\[(\S+)\s+(\w+)\s*\]\s(.*)$/#
    private static let connPattern = #/^(UDP )?(\S+) -> (.+) \[(.*)\] via (\S+)$/#

    func parse(_ line: String) {
        guard !line.isEmpty else { return }
        if let problem = CoreProblem.fatal(fromLine: line) {
            fatalProblem = problem
            startupNotice = NoticeCatalog.notice(for: problem)
            return
        }
        if line.hasPrefix("error:") { startupError = line }
        guard let m = line.wholeMatch(of: Core.logPattern) else {
            appendLog(level: line.hasPrefix("error:") ? "ERROR" : "OUT", message: line, coalesce: !line.hasPrefix("error:"))
            return
        }
        guard !eventsConnected else { return }
        let (time, level, message) = (String(m.1), String(m.2), String(m.3))
        let log = appendLog(time: time, level: level, message: message, coalesce: level != "ERROR")
        if !usesConnectionAPI, let connection = connection(from: log) {
            connections.append(connection)
            if connections.count > maxLines { connections.removeFirst(connections.count - maxLines) }
        }
    }

    func connection(from log: LogLine) -> Connection? {
        guard let c = log.message.wholeMatch(of: Core.connPattern) else { return nil }
        return Connection(id: log.id, time: log.time, proto: c.1 == nil ? "TCP" : "UDP",
                          target: String(c.2), policy: String(c.3), rule: String(c.4), outbound: String(c.5),
                          process: nil, src: nil)
    }

    @discardableResult
    /// Adds a line to the log page. Logging never posts events: notices are posted where
    /// the situation is known (`events.post`, `report`, `fail`) and core problems arrive as
    /// state (`AppEvents.sync`).
    func appendLog(time: String? = nil, level: String, message: String, coalesce: Bool = false) -> LogLine {
        nextID += 1
        let t = time.map(Core.shortTime) ?? Core.clock.string(from: Date())
        let line = LogLine(id: nextID, time: t, level: level, message: message)
        pendingLogs.append(line)
        if pendingLogs.count > maxLines { pendingLogs.removeFirst(pendingLogs.count - maxLines) }
        if !coalesce { flushLogs() }
        else if logFlushTask == nil {
            logFlushTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                self?.flushLogs()
            }
        }
        return line
    }

    func requestOrdinaryProxy() {
        _ = requestTakeover(.system, control: .systemProxy)
    }

    private func flushLogs() {
        logFlushTask?.cancel(); logFlushTask = nil
        guard !pendingLogs.isEmpty else { return }
        let next = Array((logs + pendingLogs).suffix(maxLines))
        pendingLogs = []
        logs = next
    }

    /// The log's time stamp column, written by `DisplayFormat.timestamp` ("14:58:03", 24-hour in
    /// both languages). Kept as `clock.string(from:)` for the log events' reader.
    struct LogClock: Sendable {
        func string(from date: Date) -> String { DisplayFormat.timestamp(date) }
    }
    static let clock = LogClock()

    /// `2026-10-29T15:16:02Z` -> local `HH:mm:ss`. Every core log line comes through here on the
    /// main thread: `ISO8601DateFormatter` reloaded ICU's date symbols on each call, about 1 ms a
    /// line, over a second of every half minute under traffic (sampled in the test VM, 12-17).
    /// The core's fixed format is read by hand; lines of the same second share one answer.
    private static let isoClock = ISO8601DateFormatter()
    private static var lastShortTime: (iso: String, short: String)?
    static func shortTime(_ iso: String) -> String {
        if let last = lastShortTime, last.iso == iso { return last.short }
        let short = (parseISOTime(iso) ?? isoClock.date(from: iso)).map(DisplayFormat.timestamp) ?? iso
        lastShortTime = (iso, short)
        return short
    }

    /// `YYYY-MM-DDTHH:MM:SS`, optional fraction, then `Z` or `±HH:MM`; nil for anything else.
    nonisolated static func parseISOTime(_ iso: String) -> Date? {
        let b = Array(iso.utf8)
        guard b.count >= 20, b[4] == 45, b[7] == 45, b[10] == 84 || b[10] == 116, b[13] == 58, b[16] == 58 else { return nil }
        func number(_ from: Int, _ count: Int) -> Int? {
            var value = 0
            for i in from..<from + count {
                let d = Int(b[i]) - 48
                guard (0...9).contains(d) else { return nil }
                value = value * 10 + d
            }
            return value
        }
        guard let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
              let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2),
              (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 61 else { return nil }
        var i = 19
        var fraction = 0.0
        if i < b.count, b[i] == 46 {
            i += 1
            var scale = 0.1
            while i < b.count, (48...57).contains(b[i]) { fraction += Double(b[i] - 48) * scale; scale /= 10; i += 1 }
        }
        guard i < b.count else { return nil }
        var offset = 0
        if b[i] == 90 || b[i] == 122 {
            guard i + 1 == b.count else { return nil }
        } else if b[i] == 43 || b[i] == 45, b.count == i + 6, b[i + 3] == 58,
                  let h = number(i + 1, 2), let m = number(i + 4, 2) {
            offset = (h * 3600 + m * 60) * (b[i] == 43 ? 1 : -1)
        } else { return nil }
        // Days from 1970-01-01 to the date (proleptic Gregorian, Howard Hinnant's days_from_civil).
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146097 + doe - 719468
        let seconds = days * 86400 + hour * 3600 + minute * 60 + second - offset
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
    }
}
