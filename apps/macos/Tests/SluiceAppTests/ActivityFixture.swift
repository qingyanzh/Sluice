import Foundation
@testable import SluiceApp

/// The activity page's state for snapshots, built from fixed inputs instead of the core's live
/// reads: draw it with `ActivityView(pane:nodesIntent:inspection:live: false)`, so the picture
/// does not depend on when the first reads, the IP lookup or the catalog land.
enum ActivityFixture {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// Two apps through the default exit (香港 01 in Proxy) and one direct, read for `seconds`
    /// seconds at fixed times; one host failing on the default exit.
    @MainActor static func inspection(seconds: Int = 4, guards: [ExitFlowModel.Guard] = [],
                                      failing: [ActivityFacts.FailingTarget]? = [.init(host: "api.example.com", count: 3, timedOut: true, outbound: "HK")])
        -> ActivityInspection {
        let inspection = ActivityInspection()
        var clock: TimeInterval = 0
        inspection.uptime = { clock }
        for second in 0..<seconds {
            let moved = UInt64(second + 1)
            let at = start.addingTimeInterval(Double(second))
            let connections: [ExitFlowTracker.Connection] = [
                .init(id: 1, app: "com.apple.Safari", policy: "Proxy", chain: ["Proxy"], outbound: "HK", up: moved * 20_000, down: moved * 1_200_000, opened: start),
                .init(id: 2, app: "com.openai.chat", policy: "Proxy", chain: ["Proxy"], outbound: "HK", up: moved * 8_000, down: moved * 300_000, opened: start),
                .init(id: 3, app: "com.apple.Music", policy: "DIRECT", chain: ["DIRECT"], outbound: "DIRECT", up: moved * 2_000, down: moved * 150_000, opened: start),
            ]
            let input = ExitFlowTracker.Input(now: at, measuredAt: at, connections: connections, guards: guards,
                                              defaultNode: "HK", defaultIP: "203.0.113.8", defaultGroup: "Proxy", names: ["HK": "🇭🇰 香港 01"])
            clock = Double(second)
            inspection.update(input, failing: failing, animated: false)
        }
        return inspection
    }
}
