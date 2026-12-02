import Darwin
import Foundation

/// Runs a small system tool without blocking on a full pipe or waiting forever for exit.
/// A nonblocking poll loop drains stdout/stderr while feeding stdin. It owns every pipe
/// descriptor, so timeout cleanup cannot race an asynchronous reader reusing a closed fd.
enum BoundedTool {
    static let outputLimit = 1024 * 1024
    static let inputLimit = 1024 * 1024

    static func run(executable: URL, arguments: [String], input: String? = nil,
                    timeout: TimeInterval = 2) -> (Int32, String) {
        guard executable.isFileURL, timeout.isFinite, timeout > 0, timeout <= 60 else {
            return (-1, "invalid executable or timeout")
        }
        let supplied = Data((input ?? "").utf8)
        guard supplied.count <= inputLimit else { return (-1, "system tool input limit exceeded") }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = Pipe(), source = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = source
        defer {
            for handle in [output.fileHandleForReading, output.fileHandleForWriting,
                           source.fileHandleForReading, source.fileHandleForWriting] {
                try? handle.close()
            }
        }
        let now = { ProcessInfo.processInfo.systemUptime }
        let deadline = now() + timeout
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        try? output.fileHandleForWriting.close()
        try? source.fileHandleForReading.close()
        let readFD = output.fileHandleForReading.fileDescriptor
        let writeFD = source.fileHandleForWriting.fileDescriptor
        var bytes = Data()
        var sent = 0
        var inputOpen = true
        var outputOpen = true
        var failure: String?

        func nonblocking(_ descriptor: Int32) -> Bool {
            let flags = fcntl(descriptor, F_GETFL)
            return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
        }
        // SIGPIPE must be suppressed per pipe, never by changing the helper's signal handler.
        if !nonblocking(readFD) || !nonblocking(writeFD) || fcntl(writeFD, F_SETNOSIGPIPE, 1) != 0 {
            failure = "cannot configure bounded system tool pipes"
        }
        func closeInput() {
            guard inputOpen else { return }
            inputOpen = false
            try? source.fileHandleForWriting.close()
        }
        if supplied.isEmpty { closeInput() }

        func drain() {
            guard outputOpen, failure == nil else { return }
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = Darwin.read(readFD, &buffer, buffer.count)
                if count > 0 {
                    let remaining = outputLimit - bytes.count
                    if count > remaining {
                        if remaining > 0 { bytes.append(contentsOf: buffer.prefix(remaining)) }
                        failure = "system tool output limit exceeded"
                        return
                    }
                    bytes.append(contentsOf: buffer.prefix(count))
                    if now() >= deadline { failure = "system tool timed out"; return }
                } else if count == 0 {
                    outputOpen = false
                    return
                } else if errno == EINTR {
                    if now() >= deadline { failure = "system tool timed out"; return }
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                } else {
                    failure = "system tool output read failed: \(errno)"
                    return
                }
            }
        }

        while failure == nil {
            drain()
            if failure != nil { break }
            if inputOpen {
                let count = supplied.withUnsafeBytes { raw in
                    Darwin.write(writeFD, raw.baseAddress!.advanced(by: sent), min(16 * 1024, raw.count - sent))
                }
                if count > 0 {
                    sent += count
                    if sent == supplied.count { closeInput() }
                } else if count < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                    failure = "system tool input write failed: \(errno)"
                }
            }
            if failure != nil { break }
            if !process.isRunning {
                // All output already written by the direct child is available now. Do not
                // wait for EOF from a descendant that inherited stdout and outlived it.
                drain()
                if failure == nil && sent != supplied.count { failure = "system tool did not consume its complete input" }
                break
            }
            let remaining = deadline - now()
            if remaining <= 0 { failure = "system tool timed out"; break }
            var descriptors: [pollfd] = []
            if outputOpen { descriptors.append(pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)) }
            if inputOpen { descriptors.append(pollfd(fd: writeFD, events: Int16(POLLOUT), revents: 0)) }
            let milliseconds = Int32(max(1, min(20, remaining * 1000)))
            let result = descriptors.withUnsafeMutableBufferPointer { Darwin.poll($0.baseAddress, nfds_t($0.count), milliseconds) }
            if result < 0 && errno != EINTR { failure = "system tool pipe poll failed: \(errno)" }
        }
        closeInput()
        if let failure {
            if process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGTERM)
                let grace = now() + 0.1
                while process.isRunning && now() < grace { _ = Darwin.poll(nil, 0, 5) }
                if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
            }
            let text = String(decoding: bytes, as: UTF8.self)
            return (-1, text + (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + failure)
        }
        return (process.terminationStatus, String(decoding: bytes, as: UTF8.self))
    }
}
