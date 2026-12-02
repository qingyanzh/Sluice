import XCTest
@testable import SluiceApp

final class GuardReportLifetimeTests: XCTestCase {
    @MainActor func testBothReportersWaitAndRecheckConsentAndCancellation() async {
        for usage in [false, true] {
            for cancel in [false, true] {
                let name = "GuardDelivery.\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
                defer { defaults.removePersistentDomain(forName: name) }
                var gate: CheckedContinuation<Void, Never>?
                var sends = 0
                let delivery = GuardReportDelivery(waitForNetwork: { await withCheckedContinuation { gate = $0 } },
                    transmit: { request in
                        sends += 1
                        return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                    })
                let findings = GuardReporter(defaults: defaults, delivery: delivery)
                let stats = GuardUsageReporter(defaults: defaults, delivery: delivery)
                let work = Task {
                    if usage { await stats.sendIfDue([]) }
                    else { await findings.send([.init(preset: "claude", kind: "host", value: "example.com")]) }
                }
                while gate == nil { await Task.yield() }
                XCTAssertEqual(sends, 0)
                if cancel { work.cancel() }
                else { defaults.set(false, forKey: usage ? GuardUsageReporter.enabledKey : GuardReporter.enabledKey) }
                gate?.resume(); await work.value
                XCTAssertEqual(sends, 0)
                XCTAssertNil(defaults.object(forKey: usage ? "guard.usageSentAt" : "guard.reportedAt"))
            }
        }
    }

    @MainActor func testLateSuccessfulRepliesCannotRecordAfterConsentIsRevoked() async {
        for usage in [false, true] {
            let name = "GuardReply.\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            var reply: CheckedContinuation<(Data, URLResponse), Never>?
            var request: URLRequest?
            let delivery = GuardReportDelivery(waitForNetwork: {}, transmit: { sent in
                request = sent
                return await withCheckedContinuation { reply = $0 }
            })
            let findings = GuardReporter(defaults: defaults, delivery: delivery)
            let stats = GuardUsageReporter(defaults: defaults, delivery: delivery)
            let work = Task {
                if usage { await stats.sendIfDue([]) }
                else { await findings.send([.init(preset: "claude", kind: "host", value: "example.com")]) }
            }
            while reply == nil { await Task.yield() }
            defaults.set(false, forKey: usage ? GuardUsageReporter.enabledKey : GuardReporter.enabledKey)
            reply?.resume(returning: (Data("{}".utf8), HTTPURLResponse(url: request!.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!))
            await work.value
            XCTAssertNil(defaults.object(forKey: usage ? "guard.usageSentAt" : "guard.reportedAt"))
        }
    }

    @MainActor func testSuccessfulReportsAreRecordedAndConcurrentSendsAreCoalesced() async {
        for usage in [false, true] {
            let name = "GuardSuccess.\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            var gate: CheckedContinuation<Void, Never>?
            var sends = 0
            let delivery = GuardReportDelivery(waitForNetwork: { await withCheckedContinuation { gate = $0 } }, transmit: { request in
                sends += 1
                return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
            let findings = GuardReporter(defaults: defaults, delivery: delivery)
            let stats = GuardUsageReporter(defaults: defaults, delivery: delivery)
            let send = {
                if usage { await stats.sendIfDue([]) }
                else { await findings.send([.init(preset: "claude", kind: "host", value: "example.com")]) }
            }
            let work = Task { await send() }
            while gate == nil { await Task.yield() }
            await send()
            gate?.resume(); await work.value
            XCTAssertEqual(sends, 1)
            XCTAssertNotNil(defaults.object(forKey: usage ? "guard.usageSentAt" : "guard.reportedAt"))
            await send()
            XCTAssertEqual(sends, 1)
        }
    }
}
