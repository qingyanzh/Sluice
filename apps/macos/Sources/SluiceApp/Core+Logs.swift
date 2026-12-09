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

    /// `2026-10-29T15:16:02Z` -> local `HH:mm:ss`.
    private static let isoClock = ISO8601DateFormatter()
    private static func shortTime(_ iso: String) -> String {
        return isoClock.date(from: iso).map(DisplayFormat.timestamp) ?? iso
    }
}
