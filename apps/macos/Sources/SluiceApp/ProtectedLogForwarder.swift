import Foundation
import SluiceHelperShared

/// Hands what does not pass through the helper to its protected log store
/// (docs/design-notes.md “受保护的日志库”): the output of a core the app runs itself
/// (system-proxy mode) and the event journal. The helper keeps the only retained copy; the
/// files in `~/Library/Logs/Sluice` are working copies anyone can delete.
///
/// Without a current helper nothing reaches the store: chunks wait, bounded per stream, and
/// are retried; the oldest whole lines are dropped first.
actor ProtectedLogForwarder {
    typealias Send = @Sendable (HelperLogStream, Data) async throws -> Void

    /// Tests never reach the real store: their cores and events stay out of the user's logs.
    static let shared = ProtectedLogForwarder(enabled: NSClassFromString("XCTestCase") == nil) { stream, data in
        try await HelperClient.appendLog(stream: stream, data: data)
    }

    private let send: Send
    nonisolated let enabled: Bool
    private let limit: Int
    private let retry: Duration
    private var pending: [HelperLogStream: Data] = [:]
    private var flushing = false
    /// Why the last chunk did not reach the store, nil once one did.
    private(set) var lastError: String?
    /// Chunks in the order `append` was called. One `Task` per chunk would reach the actor in
    /// no particular order and could interleave a core's output out of sequence.
    private nonisolated let inbox: AsyncStream<(HelperLogStream, Data)>.Continuation

    init(enabled: Bool = true, limit: Int = 4 << 20, retry: Duration = .seconds(30), send: @escaping Send) {
        self.enabled = enabled; self.limit = limit; self.retry = retry; self.send = send
        let (chunks, inbox) = AsyncStream.makeStream(of: (HelperLogStream, Data).self)
        self.inbox = inbox
        // Ends when the forwarder goes away: its continuation finishes the stream.
        Task { [weak self] in
            for await (stream, data) in chunks {
                guard let self else { return }
                await self.enqueue(stream, data)
            }
        }
    }

    nonisolated func append(_ stream: HelperLogStream, _ data: Data) {
        guard enabled, !data.isEmpty else { return }
        inbox.yield((stream, data))
    }

    func enqueue(_ stream: HelperLogStream, _ data: Data) {
        var buffer = pending[stream, default: Data()]
        buffer.append(data)
        if buffer.count > limit {
            // Drop at least the overflow, up to the end of the line it falls in.
            var cut = buffer.count - limit
            if let newline = buffer[(buffer.startIndex + cut - 1)...].firstIndex(of: 0x0a) { cut = newline + 1 - buffer.startIndex }
            buffer = Data(buffer.dropFirst(cut))
        }
        pending[stream] = buffer
        if !flushing { flushing = true; Task { await self.flush() } }
    }

    /// Sends everything pending, one chunk per call, until empty; waits `retry` after a failure.
    func flush() async {
        defer { flushing = false }
        while let stream = HelperLogStream.allCases.first(where: { !(pending[$0] ?? Data()).isEmpty }) {
            let chunk = Data(pending[stream]!.prefix(HelperLogStream.maxChunk))
            do {
                try await send(stream, chunk)
                lastError = nil
                pending[stream] = Data(pending[stream]!.dropFirst(chunk.count))
            } catch {
                lastError = error.localizedDescription
                try? await Task.sleep(for: retry)
            }
        }
    }

    func pendingBytes(_ stream: HelperLogStream) -> Int { pending[stream]?.count ?? 0 }
}
