import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// Layout checks use an isolated profile and local subscription. Optional renders
/// exercise the real views without installing an app or taking over the network.
final class InterfaceReviewTests: XCTestCase {
    @MainActor func testPagesAndEditorsFitTheirSupportedWidths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let subscription = root.appendingPathComponent("nodes.yaml")
        try """
        proxies:
          - {name: 日本 东京, type: trojan, server: jp.example.test, port: 443, password: fixture}
          - {name: 美国 洛杉矶, type: trojan, server: us.example.test, port: 443, password: fixture}
        """.write(to: subscription, atomically: true, encoding: .utf8)
        let text = """
        [General]
        loglevel = info
        [Proxy Group]
        默认出口 = select, use=*
        [Rule]
        DOMAIN-SUFFIX,example.test,默认出口
        FINAL,默认出口
        """
        let config = root.appendingPathComponent("日常.conf")
        try text.write(to: config, atomically: true, encoding: .utf8)
        let suite = "InterfaceReview.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        defaults.set(false, forKey: "autoStart")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        defer { core.stopForQuit() }
        try core.nodeLibrary.write("""
        [Subscription]
        旅行线路 = policy-path="\(subscription.absoluteString)"
        [Proxy]
        工作专线 = trojan, work.example.test, 443, password=fixture
        """)
        try core.createProfile(name: "工作", contents: text)
        let draft = ConfigDraft()
        draft.restore(core.readConfig()); draft.path = core.configPath
        let pages: [(String, AnyView)] = [
            ("activity", AnyView(ActivityView(pane: .constant(.activity), nodesIntent: .constant(nil)))),
            ("requests", AnyView(RequestsView())),
            ("policy", AnyView(PolicyView(draft: draft))),
            ("nodes", AnyView(NodesView(intent: .constant(nil)))),
            ("subscriptions", AnyView(SubscriptionsView())),
            ("rules", AnyView(RuleView())),
            ("modules", AnyView(ModulesView())),
            ("scripts", AnyView(ScriptsView())),
            ("rulesets", AnyView(RuleSetsView())),
            ("rewrite", AnyView(RewriteView())),
            ("dns", AnyView(DNSView())),
            ("dns-settings", AnyView(DNSSettingsView(page: .constant("settings"), compact: false))),
            ("logs", AnyView(LogsView())),
            ("profiles", AnyView(ConfigView(draft: draft))),
            ("settings", AnyView(OverviewView())),
            ("guard", AnyView(EgressGuardPage())),
            ("accounts", AnyView(ExtensionsView())),
        ]
        for (name, page) in pages {
            for width: CGFloat in [680, 1100] {
                let view = page.environmentObject(core).environment(\.pageWidth, width).foregroundStyle(DS.ink).background(DS.page)
                let measured = NSHostingController(rootView: view.frame(height: 650)).sizeThatFits(in: CGSize(width: width, height: 650))
                XCTAssertLessThanOrEqual(measured.width, width + 1, "\(name) must fit \(width) pt")
                if width == 1100 { try await snapshot(AnyView(view), name: name, size: CGSize(width: width, height: 740)) }
            }
        }
        let group = StructuredConfig(text).groups.first!.value
        let chain = StructuredConfig("[Proxy Group]\n代理链 = relay, 工作专线\n").groups.first!.value
        let sheets: [(String, AnyView, CGFloat, CGFloat)] = [
            ("new-custom", AnyView(NewProfileSheet(draft: draft)), 660, 660),
            ("new-smart", AnyView(NewProfileSheet(draft: draft, mode: .smart)), 660, 660),
            ("node-scope", AnyView(NodeScopeSheet(profile: core.activeProfileName!)), 640, 600),
            ("node-selection", AnyView(NodeSelectionReview()), 640, 600),
            ("add-subscription", AnyView(AddSubscriptionSheet()), 600, 480),
            ("add-node", AnyView(AddNodeSheet()), 600, 480),
            ("group-editor", AnyView(GroupConfigSheet(group: group, isNew: false, policies: ["DIRECT", "REJECT"], apply: { _ in nil })), 820, 680),
            ("chain-editor", AnyView(ProxyChainEditor(group: chain, path: core.configPath, snapshot: text, originalName: nil, inLibrary: true)), 760, 660),
            ("guard-editor", AnyView(EgressGuardEditor(entry: .init(name: "chatgpt"), isNew: true, existing: [], guardsMail: false, save: { _, _ in }, cancel: {})), 760, 700),
            ("rename-profile", AnyView(ProfileNameSheet(action: .rename("工作"), submit: { _ in })), 460, 260),
            ("sidebar", AnyView(Sidebar(pane: .constant(.nodes), openPalette: {}, draft: draft)), DS.sidebarWidth, 740),
        ]
        for (name, sheet, width, height) in sheets {
            let view = sheet.environmentObject(core).foregroundStyle(DS.ink).background(DS.sheet)
            let measured = NSHostingController(rootView: view.frame(height: height)).sizeThatFits(in: CGSize(width: width, height: height))
            XCTAssertLessThanOrEqual(measured.width, width + 1, "\(name) must fit its editor width")
            try await snapshot(AnyView(view), name: name, size: CGSize(width: width, height: height))
        }
        core.networkHealth.physicalPath(true)
        core.networkHealth.receive(success: false)
        core.networkHealth.receive(success: false)
        let block = GuardStatus.Block(timeMs: 1, target: "example.test:443", node: "Node", ips: [],
                                      reason: "could not check the exit of Node: timed out")
        let outage = VStack(alignment: .leading, spacing: DS.gap) {
            NetworkHealthNotice()
            BlockFeed(blocks: [block], running: true, networkUnavailable: true)
        }.padding(DS.gutter).environmentObject(core).background(DS.page)
        for width: CGFloat in [380, 680, 1100] {
            let measured = NSHostingController(rootView: outage).sizeThatFits(in: CGSize(width: width, height: 400))
            XCTAssertLessThanOrEqual(measured.width, width + 1, "network feedback must fit narrow windows")
        }
        try await snapshot(AnyView(outage), name: "network-unavailable", size: CGSize(width: 680, height: 260))
    }

    @MainActor private func snapshot(_ view: AnyView, name: String, size: CGSize) async throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_UI_SNAPSHOTS"] else { return }
        let target = URL(fileURLWithPath: folder)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        for scheme in [ColorScheme.light, .dark] {
            let controller = NSHostingController(rootView: view.preferredColorScheme(scheme))
            let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
            panel.isReleasedWhenClosed = false
            panel.contentView = controller.view
            panel.setContentSize(size)
            controller.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(180))
            controller.view.layoutSubtreeIfNeeded()
            if let bitmap = controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds) {
                controller.view.cacheDisplay(in: controller.view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: target.appendingPathComponent("\(name)-\(scheme == .light ? "light" : "dark").png"))
            }
            panel.close()
        }
    }
}

private struct NodeSelectionReview: View {
    @State private var selection = ProfileNodeSelection(scope: NodeScope(subscriptions: ["旅行线路"]))
    var body: some View {
        ScrollView {
            ProfileNodePicker(selection: $selection, addSubscription: {}).padding(DS.sheetInset)
        }
    }
}
