import Foundation
import SluiceMenuKit

enum GroupTestEvent: Decodable {
    /// One option's result, and how many of the group's options the core has finished (`done`,
    /// `total`; nil from a core older than the count).
    case result(GroupOption, testURL: String?, progress: LatencyTestProgress? = nil)
    case complete(GroupTestResult)

    private enum Keys: String, CodingKey { case kind; case testURL = "test_url"; case done, total }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        switch try fields.decode(String.self, forKey: .kind) {
        case "result":
            let done = try fields.decodeIfPresent(Int.self, forKey: .done), total = try fields.decodeIfPresent(Int.self, forKey: .total)
            self = .result(try GroupOption(from: decoder), testURL: try fields.decodeIfPresent(String.self, forKey: .testURL),
                           progress: done.flatMap { done in total.map { LatencyTestProgress(done: done, total: $0) } })
        case "complete": self = .complete(try GroupTestResult(from: decoder))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: fields, debugDescription: "Unknown group-test event")
        }
    }
}

struct GroupTestStreamParser {
    private var line = Data()
    mutating func append(_ byte: UInt8) throws -> GroupTestEvent? {
        if byte == 10 {
            defer { line.removeAll(keepingCapacity: true) }
            guard !line.isEmpty else { return nil }
            return try JSONDecoder().decode(GroupTestEvent.self, from: line)
        }
        guard line.count < 4_194_304 else { throw APIError(message: "延迟测试结果过大") }
        line.append(byte)
        return nil
    }
    mutating func finish() throws -> GroupTestEvent? {
        guard !line.isEmpty else { return nil }
        return try append(10)
    }
}

/// The stopped-core path builds the router once, then reads flushed result lines
/// from one short-lived probe process. No proxy listener or helper is started.
private final class GroupProbeProcess: @unchecked Sendable {
    private let lock = NSLock()
    private let process = Process()
    private var cancelled = false

    func launch(binary: URL, arguments: [String], output: Pipe, errors: Pipe) throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        process.executableURL = binary; process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output; process.standardError = errors
        try process.run()
    }
    func check() throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw CancellationError() }
    }
    func cancel() {
        lock.lock(); cancelled = true
        if process.isRunning { process.terminate() }
        lock.unlock()
    }
    func reap() {
        guard process.processIdentifier > 0 else { return }
        cancel()
        let deadline = ContinuousClock.now + .milliseconds(250)
        while process.isRunning && ContinuousClock.now < deadline { usleep(10_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        let killDeadline = ContinuousClock.now + .seconds(2)
        while process.isRunning && ContinuousClock.now < killDeadline { usleep(10_000) }
    }
}

enum GroupProbeStream {
    nonisolated static func run(binary: URL, config: String, group: String, timeout: TimeInterval = 300,
                                receive: @escaping @Sendable (GroupTestEvent) async throws -> Void) async throws -> GroupTestResult {
        let child = GroupProbeProcess()
        return try await withTaskCancellationHandler {
            let output = Pipe(), errors = Pipe()
            defer {
                child.reap()
                try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
                try? errors.fileHandleForReading.close(); try? errors.fileHandleForWriting.close()
            }
            try child.launch(binary: binary, arguments: ["probe-group", config, group, "--stream"], output: output, errors: errors)
            try output.fileHandleForWriting.close(); try errors.fileHandleForWriting.close()
            for file in [output.fileHandleForReading, errors.fileHandleForReading] {
                let flags = fcntl(file.fileDescriptor, F_GETFL)
                guard flags >= 0, fcntl(file.fileDescriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { throw APIError(message: "无法读取延迟测试结果") }
            }
            let deadline = ContinuousClock.now + .seconds(timeout)
            var parser = GroupTestStreamParser(), stderr = Data()
            var bytes = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                try child.check(); try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw APIError(message: "延迟测试超时，可重试") }
                let errorCount = read(errors.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
                if errorCount > 0 { stderr.append(contentsOf: bytes.prefix(min(errorCount, max(0, 64 * 1024 - stderr.count)))) }
                let count = read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
                if count < 0 && [EAGAIN, EWOULDBLOCK, EINTR].contains(errno) {
                    try await Task.sleep(for: .milliseconds(10)); continue
                }
                if count == 0 { break }
                guard count > 0 else { throw APIError(message: "无法读取延迟测试结果") }
                for byte in bytes.prefix(count) {
                    if let event = try parser.append(byte) {
                        try await receive(event)
                        if case .complete(let result) = event { return result }
                    }
                }
            }
            if let event = try parser.finish() {
                try await receive(event)
                if case .complete(let result) = event { return result }
            }
            let message = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw APIError(message: message.isEmpty ? "延迟测试未完成，可重试" : message)
        } onCancel: { child.cancel() }
    }
}
