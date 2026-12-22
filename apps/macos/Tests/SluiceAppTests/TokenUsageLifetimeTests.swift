import XCTest
@testable import SluiceApp

final class TokenUsageLifetimeTests: XCTestCase {
    @MainActor func testRetiredRecorderDoesNotPublishLateScanAndCanRestart() async {
        var pending: CheckedContinuation<[TokenTool: [TokenEvent]], Never>?
        var scans = 0
        let store = TokenUsageStore(scan: {
            scans += 1
            if scans > 1 { return [:] }
            return await withCheckedContinuation { pending = $0 }
        })
        store.startRecording()
        while pending == nil { await Task.yield() }
        store.stopRecording()
        pending?.resume(returning: [:])
        while store.loading { await Task.yield() }
        XCTAssertNil(store.updatedAt)
        store.startRecording()
        while store.updatedAt == nil { await Task.yield() }
        store.stopRecording()
        XCTAssertEqual(scans, 2)
    }

    @MainActor func testCancelledRefreshDoesNotStartScan() async {
        var scans = 0
        let store = TokenUsageStore(scan: { scans += 1; return [:] })
        let work = Task { await store.refresh() }
        work.cancel(); await work.value
        XCTAssertEqual(scans, 0)
        XCTAssertNil(store.updatedAt)
    }

    func testCancelledScannerDoesNotReadAccountEvidenceOrWriteLedger() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TokenCancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ledger = folder.appendingPathComponent("ledger.json")
        let scanner = TokenLogScanner(roots: [], ledgerURL: ledger, timeline: {
            XCTFail("cancelled scanner must not read account evidence")
            return .init()
        })
        let work = Task { await scanner.scan() }
        work.cancel(); _ = await work.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path))
    }
}
