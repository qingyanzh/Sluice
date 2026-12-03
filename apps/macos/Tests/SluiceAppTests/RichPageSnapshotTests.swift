import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// The nodes and policy pages with a realistic amount of data (two subscriptions, dozens of
/// nodes, a handful of groups), written as images when SLUICE_ACTION_SNAPSHOTS names a folder.
final class RichPageSnapshotTests: XCTestCase {
    @MainActor func testRichPageSnapshots() throws {
        guard SnapshotBaseline.exportFolder != nil || SnapshotBaseline.retinaFolder != nil else { return }
        if try SnapshotBaseline.runIsolated("RichPageSnapshotTests/testRichPageSnapshots", in: Self.self) { return }
        let restore = SnapshotBaseline.prepare()
        defer { restore() }
        let appearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = appearance }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("base.conf")
        try """
        [General]
        [Proxy Group]
        境内 = select, DIRECT, 出口
        境外 = select, 出口, DIRECT
        默认 = select, 出口, DIRECT
        出口 = select, 自动, use=RESIP
        自动 = url-test, use=RESIP
        [Rule]
        GEOSITE,cn,境内
        GEOIP,CN,境内
        FINAL,默认
        """.write(to: config, atomically: true, encoding: .utf8)
        try """
        [Subscription]
        RESIP = policy-path="https://example.com/a", update-interval=86400
        魔戒 = policy-path="https://example.com/b", update-interval=43200
        [Proxy]
        家里 = socks5, 192.168.1.2, 1080
        公司跳板 = trojan, jump.example.com, 443, password=x
        [Proxy Group]
        家里出口 = relay, 家里, 公司跳板
        """.write(to: root.appendingPathComponent(NodeLibrary.fileName), atomically: true, encoding: .utf8)
        let suite = "RichSnapshots.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        defaults.set("all", forKey: "nodes.source")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        // The library sits beside the active profile, inside this test's own folder.
        XCTAssertTrue(core.nodeLibrary.file.path.hasPrefix(root.path))
        try FileManager.default.createDirectory(at: core.nodeLibrary.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: root.appendingPathComponent(NodeLibrary.fileName), to: core.nodeLibrary.file)

        let regions = ["香港", "台湾", "日本", "新加坡", "美国", "英国", "韩国"]
        var nodes: [SubscriptionNode] = []
        for i in 0..<28 {
            let name = "\(regions[i % regions.count]) \(String(format: "%02d", i + 1)) · IEPL 专线 \(i % 3 == 0 ? "x2" : "x1")"
            nodes.append(SubscriptionNode(id: subscriptionNodeReference(source: "RESIP", name: name), name: name, source: "RESIP", kind: i % 2 == 0 ? "anytls" : "trojan",
                                          server: "node\(i).resip.example.net", port: 443))
        }
        for i in 0..<9 {
            let name = "\(regions[i % 5])-\(i + 1) Hysteria2"
            nodes.append(SubscriptionNode(id: subscriptionNodeReference(source: "魔戒", name: name), name: name, source: "魔戒", kind: "hysteria2",
                                          server: "mj\(i).example.org", port: 8443))
        }
        core.catalogNodes = nodes
        core.catalogLoadedAt = Date()
        for (index, node) in nodes.enumerated() where index % 4 != 3 {
            core.nodeLatencies[node.id] = index % 11 == 5 ? -1 : 40 + (index * 37) % 400
        }
        let statuses = [#"{"group":"RESIP","url":"x","download":223870000000,"total":378170000000,"expire":1830000000,"node_count":28}"#,
                        #"{"group":"魔戒","url":"x","download":190000000000,"total":200000000000,"node_count":9}"#]
        core.subscriptions = try statuses.map { try JSONDecoder().decode(SubscriptionStatus.self, from: Data($0.utf8)) }
        let main = nodes[0].id, backup = nodes[1].id
        func option(_ name: String, _ latency: Int?) -> GroupOption { GroupOption(name: name, latencyMs: latency) }
        core.groups = [
            PolicyGroup(group: "境内", type: "select", selected: "DIRECT", options: [option("DIRECT", nil), option("出口", nil)]),
            PolicyGroup(group: "境外", type: "select", selected: "出口", options: [option("出口", nil), option("DIRECT", nil)]),
            PolicyGroup(group: "默认", type: "select", selected: "出口", options: [option("出口", nil), option("DIRECT", nil)]),
            PolicyGroup(group: "出口", type: "select", selected: "自动", options: [option("自动", 302)] + nodes.prefix(12).map { option($0.id, core.nodeLatencies[$0.id]) }),
            PolicyGroup(group: "自动", type: "url-test", selected: main, options: [option(main, 302), option(backup, 745)] + nodes.dropFirst(2).prefix(10).map { option($0.id, core.nodeLatencies[$0.id]) }),
        ]

        let filter = ProcessInfo.processInfo.environment["SLUICE_SNAPSHOT_FILTER"]
        let pages: [(String, AnyView)] = [
            ("rich-nodes", AnyView(NodesView(intent: .constant(nil)))),
            ("rich-policy", AnyView(PolicyView(draft: ConfigDraft()))),
        ]
        let width = Double(ProcessInfo.processInfo.environment["SLUICE_SNAPSHOT_WIDTH"] ?? "") ?? 1100
        for dark in [false, true] {
            NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for (name, page) in pages where filter.map({ $0.split(separator: ",").contains(Substring(name)) }) ?? true {
                let host = NSHostingView(rootView: page.defaultAppStorage(defaults).environment(core).environment(\.locale, Locale(identifier: "zh_Hans_CN")).foregroundStyle(DS.ink).tint(DS.accent).background(DS.page).transaction(SnapshotBaseline.still))
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 760),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                SnapshotBaseline.settle(host)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try SnapshotBaseline.check(bitmap, name: "page-\(name)-width-\(Int(width))\(dark ? "-dark" : "")", compare: false)
                window.contentView = nil
            }
        }
    }
}
