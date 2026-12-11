import XCTest

/// “网络结论的归属” rule 1 (docs/design-notes.md, stage 3): the core is the only judge of the
/// network. The app sends no network health request of its own, reads the system's link in one
/// fallback place, and words the core's verdict in one model. These scans keep a second judge
/// from coming back, the way `the_ipv6_answer_has_one_source` does in the core.
final class NetworkVerdictOwnerTests: XCTestCase {
    private static let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")

    /// Every Swift file of every app target (app, menu bar, helper, tunnel, extensions),
    /// relative path to its text.
    private func files() throws -> [(String, String)] {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
        var found: [(String, String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = String(url.path.dropFirst(Self.sources.path.count + 1))
            found.append((relative, try String(contentsOf: url, encoding: .utf8)))
        }
        XCTAssertGreaterThan(found.count, 50, "the scan must see the sources")
        return found.sorted { $0.0 < $1.0 }
    }

    private func lines(_ text: String) -> [(Int, String)] {
        text.components(separatedBy: "\n").enumerated().map { ($0.offset + 1, $0.element) }
    }

    /// No request whose purpose is to judge the network: the well-known connectivity-check
    /// addresses, or a type or function named as a network probe, or a reachability API.
    /// The exceptions are policy groups' latency-test URLs: values the core fetches through a
    /// node to test that node (DIRECT's own, the default a new group gets, and the editor's
    /// placeholder), never the app judging the network.
    func testTheAppSendsNoNetworkCheckOfItsOwn() throws {
        let addresses = ["generate_204", "hotspot-detect", "success.html", "cp.cloudflare.com", "www.gstatic.com",
                         "connectivitycheck", "connectivity-check", "connecttest", "msftncsi", "nmcheck"]
        let allowed = [
            ("SluiceApp/PolicyPresentation.swift", #"static let directProbeURL = "http://captive.apple.com/hotspot-detect.html""#),
            ("SluiceApp/EgressGuardView.swift", #"if group.url.isEmpty { group.url = "http://www.gstatic.com/generate_204" }"#),
            ("SluiceApp/PolicyGroupEditor.swift", #"SheetField(label: "延迟测试地址", prompt: "http://www.gstatic.com/generate_204", text: $group.url)"#),
        ]
        let names = try NSRegularExpression(pattern:
            #"\b\w*(Network|Health|Connectivity|Internet|Online|Reachab)\w*Probe\w*\b|\bProbe\w*(Network|Health|Connectivity|Internet|Online)\w*\b|SCNetworkReachability|\bReachability\b"#)
        var offenders: [String] = []
        for (path, text) in try files() {
            for (number, line) in lines(text) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if allowed.contains(where: { $0.0 == path && trimmed == $0.1 }) { continue }
                if addresses.contains(where: { line.localizedCaseInsensitiveContains($0) })
                    || names.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    offenders.append("\(path):\(number): \(trimmed)")
                }
            }
        }
        XCTAssertEqual(offenders, [], "the app does not judge the network itself; ask the core (`POST /v1/network/check`)")
    }

    /// The system's link report is read in one place: the fallback in `SluiceApp.swift`, used only
    /// while no core reports the network (`Core.coreOwnsTheNetwork`).
    func testTheSystemsLinkIsReadInOneFallback() throws {
        var monitors: [String] = []
        for (path, text) in try files() {
            for (number, line) in lines(text) where line.contains("NWPathMonitor(") { monitors.append("\(path):\(number)") }
        }
        XCTAssertEqual(monitors.count, 1, "\(monitors)")
        XCTAssertTrue(monitors.first?.hasPrefix("SluiceApp/SluiceApp.swift:") == true, "\(monitors)")
    }

    /// Pages stage 2b has moved to the verdict (docs/design-notes.md, “阶段 2b 交接清单”) read
    /// only `Core.networkVerdict`: not the old phase, its title or attention flag, nor the
    /// system's link report, and they write none of the network's words themselves (those come
    /// from `NetworkVerdictPresentation`, so the sidebar and the activity page cannot disagree).
    /// Each page joined this list when it moved; the old phase is gone (`testTheOldPhaseIsGone`).
    func testMovedPagesReadOnlyTheVerdict() throws {
        let moved: Set<String> = [
            "SluiceApp/ProfileSwitcher.swift",                // sidebar profile block (2026-12-06)
            "SluiceApp/ActivityOverview.swift",               // activity: conclusion
            "SluiceApp/ActivityView.swift",                   // activity: layout, services, traffic
            "SluiceApp/IPInfoView.swift",                     // activity: default route and exits
            "SluiceApp/EgressGuardPresentation.swift",        // guard: conclusion and badges (2026-12-07)
            "SluiceApp/EgressGuardView.swift",                // guard: page and block feed
            "SluiceApp/DesktopCards.swift",                   // desktop guard card (2026-12-07)
            "SluiceApp/AppEvents.swift",                      // notifications: the list's current item (2026-12-07)
            "SluiceApp/NoticeCatalog.swift",                  // notifications: lost and restored
        ]
        // The guard's own conclusion about its allowed exits (owner: the guard's status), not
        // the network's exit layer.
        let ownWords: [String: Set<String>] = ["SluiceApp/EgressGuardPresentation.swift": ["出口异常"]]
        let old = try NSRegularExpression(pattern:
            #"\blinkUp\b|\bnetworkWasDown\b|\bneedsAttention\b|\bphysicalConnected\b|\bnetworkChecking\b"#)
        let words = ["网络已断开", "等待联网", "需要网页认证", "外网不可达", "出口异常", "无法联网", "暂时无法联网",
                     "已联网", "正在确认联网", "网络可用", "网络已连接"]
        var offenders: [String] = []
        let found = try files()
        XCTAssertEqual(Set(found.map(\.0)).intersection(moved), moved, "a moved page was renamed: update the list")
        for (path, text) in found where moved.contains(path) {
            for (number, line) in lines(text) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { continue }
                let code = line.components(separatedBy: "//").first ?? line
                if old.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil
                    || words.contains(where: { !(ownWords[path]?.contains($0) ?? false) && code.contains("\"\($0)") }) {
                    offenders.append("\(path):\(number): \(trimmed)")
                }
            }
        }
        XCTAssertEqual(offenders, [], "read `Core.networkVerdict` and its words (NetworkVerdictPresentation)")
    }

    /// The core's layers become words in one model. Outside it (and the decoder, the stored
    /// reading in `Core` with the link and outage it keeps, `NetworkReading.swift`) no file
    /// reads the core's path, its layers or its `connectivity` to reach a conclusion of its own.
    func testOnlyThePresentationModelWordsTheLayers() throws {
        let owners: Set<String> = ["SluiceApp/API.swift", "SluiceApp/NetworkVerdictPresentation.swift", "SluiceApp/NetworkReading.swift"]
        let tokens = try NSRegularExpression(pattern:
            #"\bcorePath\b|\bcoreConnectivity\b|\bCoreNetworkPath\b|\bCoreConnectivity\b|\bCoreReading\b|\.report\(\.(link|captive|internet|exit)\)|\.verdict\.(layer|state)\b"#)
        // `Core` keeps the reading; declaring it is not reading it.
        let declarations: Set<String> = ["var coreConnectivity: CoreConnectivity?", "var corePath: CoreNetworkPath?"]
        var offenders: [String] = []
        for (path, text) in try files() where !owners.contains(path) {
            for (number, line) in lines(text) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if path == "SluiceApp/Core.swift", declarations.contains(trimmed) { continue }
                if trimmed.hasPrefix("//") { continue }
                if tokens.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    offenders.append("\(path):\(number): \(trimmed)")
                }
            }
        }
        XCTAssertEqual(offenders, [], "read `Core.networkVerdict` (NetworkVerdictPresentation) instead")
    }

    /// Stage 2b's last step (docs/design-notes.md, “网络结论的归属”): the app's old network phase
    /// (`NetworkHealth`, its `Phase`, `title`, `needsAttention`, and the names built on it) is
    /// deleted, not kept beside the verdict. Nothing in the app, its tests, the scripts or the
    /// audit register names it again; a page that needs the network's state reads
    /// `Core.networkVerdict`.
    func testTheOldPhaseIsGone() throws {
        let repository = Self.sources.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let roots = ["apps/macos/Sources", "apps/macos/Tests", "scripts", "resources", "src"]
        let this = URL(fileURLWithPath: #filePath).standardizedFileURL.path
        let old = try NSRegularExpression(pattern: #"[nN]etworkHealth|\bphysicalPath\(|\bcoreStopped\(|\bCoreReading\b"#)
        var offenders: [String] = [], scanned = 0
        for root in roots {
            let base = repository.appendingPathComponent(root)
            guard let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in enumerator where ["swift", "rs", "py", "sh", "json", "txt"].contains(url.pathExtension) {
                guard url.standardizedFileURL.path != this, !url.path.contains("/.build/"),
                      let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                scanned += 1
                for (number, line) in lines(text) where old.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    offenders.append("\(url.path.dropFirst(repository.path.count + 1)):\(number): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertGreaterThan(scanned, 200, "the scan must see the repository")
        XCTAssertEqual(offenders, [], "the old network phase is deleted: read `Core.networkVerdict`")
    }
}
