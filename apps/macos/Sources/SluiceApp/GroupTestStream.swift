import Foundation

enum GroupTestEvent: Decodable {
    case result(GroupOption, testURL: String?)
    case complete(GroupTestResult)

    private enum Keys: String, CodingKey { case kind; case testURL = "test_url" }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        switch try fields.decode(String.self, forKey: .kind) {
        case "result": self = .result(try GroupOption(from: decoder), testURL: try fields.decodeIfPresent(String.self, forKey: .testURL))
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
        guard line.count < 4_194_304 else { throw APIError(message: "测速结果过大") }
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
enum GroupProbeStream {
    nonisolated static func run(binary: URL, config: String, group: String,
                                receive: @escaping @Sendable (GroupTestEvent) async throws -> Void) async throws -> GroupTestResult {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = binary
            process.arguments = ["probe-group", config, group, "--stream"]
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output; process.standardError = errors
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            let stderr = Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }
            var parser = GroupTestStreamParser()
            while true {
                // read(upToCount:) can wait to fill its buffer on a pipe. Read
                // available bytes so a short progress line is delivered at once.
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                for byte in chunk {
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
            let errorText = String(decoding: await stderr.value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // The explicit complete frame is the operation's end marker. Waiting
            // for Process termination notifications can stall inside menu tracking.
            throw APIError(message: errorText.isEmpty ? "测速未完整结束，请重试" : errorText)
        }.value
    }
}
