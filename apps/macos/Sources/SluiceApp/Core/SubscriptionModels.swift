import Foundation
import SluiceMenuKit
import SluiceHelperShared

// Subscriptions, their nodes and catalog as the core reports them.

struct SubscriptionNode: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let source: String
    var kind: String? = nil
    var server: String? = nil
    var port: UInt16? = nil
    var title: String { "\(source) / \(name)" }
}

struct SubscriptionCatalog: Decodable {
    let nodes: [SubscriptionNode]
    let groups: [PolicyGroup]
    var warnings: [String]? = nil
    var subscriptions: [SubscriptionStatus]? = nil
    /// The profile's problems as the core classifies them (`problem::of_config`).
    var problems: [CoreProblem]? = nil
    /// Every rule as loaded, a managed source's included, in matching order.
    var rules: [CatalogRule]? = nil
    /// Single nodes in the profile's `[Node Scope]` no source has any more.
    var node_scope_missing: Int? = nil
    /// What loading each `[Module]` line did.
    var modules: [ModuleStatus]? = nil
    var scripts: [ScriptStatus]? = nil
    var scripting: Bool? = nil
}

extension SubscriptionNode {
    /// What the node is apart from its name, as `[Node Scope]` and saved choices name it.
    var identity: String? {
        guard let kind, let server, let port else { return nil }
        return "\(kind.lowercased())|\(server.lowercased())|\(port)"
    }
}

struct CatalogRule: Decodable {
    /// Where the core says a rule came from: a template's source rule or a module's (`kind`,
    /// absent from older cores: a template's).
    struct Origin: Decodable { let source: String; let id: String; var kind: String? = nil }
    let rule: String
    let policy: String
    var origin: Origin? = nil
}

/// One subscription source as the core last fetched it. Times are Unix seconds.
struct SubscriptionStatus: Decodable, Identifiable, Hashable {
    struct Change: Decodable, Hashable {
        let at: UInt64
        let added: [String]
        let removed: [String]
        /// Managed sources: policy groups that appeared or went away, and the rule count.
        var groupsAdded: [String] = []
        var groupsRemoved: [String] = []
        var rules: [Int]? = nil

        enum CodingKeys: String, CodingKey {
            case at, added, removed, rules
            case groupsAdded = "groups_added", groupsRemoved = "groups_removed"
        }

        init(at: UInt64, added: [String], removed: [String], groupsAdded: [String] = [], groupsRemoved: [String] = [], rules: [Int]? = nil) {
            self.at = at; self.added = added; self.removed = removed
            self.groupsAdded = groupsAdded; self.groupsRemoved = groupsRemoved; self.rules = rules
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            at = try c.decode(UInt64.self, forKey: .at)
            added = try c.decode([String].self, forKey: .added)
            removed = try c.decode([String].self, forKey: .removed)
            groupsAdded = try c.decodeIfPresent([String].self, forKey: .groupsAdded) ?? []
            groupsRemoved = try c.decodeIfPresent([String].self, forKey: .groupsRemoved) ?? []
            rules = try c.decodeIfPresent([Int].self, forKey: .rules)
        }
    }
    let group: String
    let url: String
    var upload: UInt64? = nil
    var download: UInt64? = nil
    var total: UInt64? = nil
    var expire: UInt64? = nil
    var lastFetch: UInt64? = nil
    var lastError: String? = nil
    var nodeCount: Int = 0
    var change: Change? = nil
    /// Entries the core left out because it cannot use them (an unsupported protocol or option).
    var skippedEntries: [SkippedNode]? = nil
    /// A Sluice template (smart profiles): the version in use and where it came from.
    var template: TemplateInfo? = nil
    /// The source has its own filter (`policy-regex-filter` or `-exclude`), so no nodes can
    /// mean the filter left none. Not the core's: read from the lines by `Core.receiveSubscriptions`.
    var filtered = false

    var id: String { group }
    var skipped: [SkippedNode] { skippedEntries ?? [] }
    /// The nodes that are not used at all; the other entries are options left off nodes in use.
    var leftOut: [SkippedNode] { skipped.filter { !$0.kept } }
    var used: UInt64? {
        guard let upload else { return download }
        let (sum, overflow) = upload.addingReportingOverflow(download ?? 0)
        return overflow ? .max : sum
    }
    /// 0…1 of the plan used, when the provider reports a total.
    var usedFraction: Double? {
        guard let total, total > 0, let used else { return nil }
        return min(1, Double(used) / Double(total))
    }
    var expiryDate: Date? { expire.flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil } }
    var lastFetchDate: Date? { lastFetch.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
    var host: String { URL(string: url)?.host ?? "本地文件" }

    enum CodingKeys: String, CodingKey {
        case group, url, upload, download, total, expire, change
        case lastFetch = "last_fetch", lastError = "last_error", nodeCount = "node_count"
        case skippedEntries = "skipped"
        case template
    }
}

/// The Sluice template a smart profile follows, as the core loaded it.
struct TemplateInfo: Decodable, Hashable {
    /// `# sluice-template-version:`, `yyyymmddNN` (0 for a template without one).
    let version: UInt64
    /// `builtin`, `signed` (from sluice.top), or `signed-cache` (the last signed copy, kept
    /// because the latest check failed).
    let from: String
    /// Local versions of groups the template renamed, still under the old reference.
    var renamedOverrides: [RenamedOverride]? = nil

    struct RenamedOverride: Decodable, Hashable { let from: String; let to: String }
    enum CodingKeys: String, CodingKey { case version, from, renamedOverrides = "renamed_overrides" }

    /// "2026.11.25-01" for a dated version, the number otherwise.
    var versionText: String {
        let text = String(version)
        guard text.count == 10 else { return version == 0 ? L("未标版本") : text }
        let c = Array(text)
        return "\(String(c[0..<4])).\(String(c[4..<6])).\(String(c[6..<8]))-\(String(c[8..<10]))"
    }

    var sourceText: String {
        switch from {
        case "builtin": L("应用内置")
        case "signed-cache": L("在线更新 · 最近一次检查失败")
        default: L("在线更新")
        }
    }
}

/// One subscription entry Sluice did not take exactly as written. `key` names only the
/// protocol or option (`node-type:hysteria`, `node-option:smux`, `node:invalid`,
/// `node-ignored:alterId`); it is what gets reported. A `kept` entry is one option left
/// out of a node that is still used; otherwise the node itself was left out.
struct SkippedNode: Decodable, Hashable {
    let name: String
    let key: String
    let reason: String
    var kept = false

    enum CodingKeys: String, CodingKey { case name, key, reason, kept }

    init(name: String, key: String, reason: String, kept: Bool = false) {
        self.name = name; self.key = key; self.reason = reason; self.kept = kept
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        key = try c.decode(String.self, forKey: .key)
        reason = try c.decode(String.self, forKey: .reason)
        kept = try c.decodeIfPresent(Bool.self, forKey: .kept) ?? false
    }

    /// An external program node in pasted text or a subscription: added only by its own form.
    static let externalKey = "node-type:external"

    /// Why, in words, for the subscription card.
    var explanation: String { Self.explain(key) }

    static func explain(_ key: String) -> String {
        let (family, value) = key.split(separator: ":", maxSplits: 1).map(String.init).splitPair
        switch family {
        case "node-type" where key == externalKey: return L("外部程序节点仅能在“添加节点 → 外部程序”中添加")
        case "node-type": return String(format: L("暂不支持 %@ 协议，可将其客户端添加为外部程序节点"), protocolName(value))
        case "node-option": return needed(value) ?? String(format: L("暂不支持 %@"), optionName(value))
        case "node-ignored": return String(format: L("已忽略参数 %@"), value)
        default: return L("节点参数无效")
        }
    }

    /// Options a node cannot do without, in words: what the server or the source asks for.
    private static func needed(_ option: String) -> String? {
        switch option {
        case "client-cert", "certificate", "private-key": L("服务器要求客户端证书，暂不支持")
        case "ech-config", "ech-opts": L("需要 ECH 加密服务器名称，暂不支持")
        case "encryption": L("服务器要求 VLESS 加密，暂不支持")
        case "gecko-password": L("服务器要求 Gecko 混淆，暂不支持")
        case "shadow-tls-password": L("此协议不能套用 ShadowTLS")
        case "token": L("TUIC v4 节点，仅支持 v5")
        case "section-name": L("WireGuard 参数写在来源的单独段落中，无法读取")
        case "dialer-proxy": L("前置节点不是此来源的节点，或互为前置")
        case "server-cert-fingerprint-sha256", "fingerprint", "pinsha256", "pcs": L("证书指纹无效，应为 64 位十六进制的 SHA-256")
        default: nil
        }
    }

    /// The nodes behind one reason, in the source's order.
    struct Reason: Identifiable, Equatable {
        let text: String
        var names: [String]
        var id: String { text }
    }

    /// `entries` by reason, each node once per reason.
    static func reasons(_ entries: [SkippedNode]) -> [Reason] {
        var out: [Reason] = []
        for entry in entries {
            if let i = out.firstIndex(where: { $0.text == entry.explanation }) {
                if !out[i].names.contains(entry.name) { out[i].names.append(entry.name) }
            } else { out.append(Reason(text: entry.explanation, names: [entry.name])) }
        }
        return out
    }

    private static func protocolName(_ value: String) -> String {
        ["hysteria": "Hysteria v1", "mieru": "mieru", "juicity": "Juicity", "vless": "VLESS", "vmess": "VMess", "ss": "Shadowsocks",
         "ssr": "ShadowsocksR", "tuic": "TUIC", "wireguard": "WireGuard", "naive": "NaïveProxy", "brook": "Brook"][value] ?? value
    }

    private static func optionName(_ value: String) -> String {
        ["smux": L("smux 多路复用"), "plugin": L("该插件"), "flow": L("该 flow")][value] ?? String(format: L("参数 %@"), value)
    }

    /// Counts per report key across sources, the only thing that is reported.
    static func reportCounts(_ statuses: [SubscriptionStatus]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for status in statuses { for node in status.skipped { counts[node.key, default: 0] += 1 } }
        return counts
    }
}

extension Array where Element == String {
    var splitPair: (String, String) { (first ?? "", count > 1 ? self[1] : "") }
}

func subscriptionNodeLabel(_ reference: String) -> String {
    guard reference.hasPrefix("@"), let slash = reference.firstIndex(of: "/") else { return reference }
    let source = String(reference[reference.index(after: reference.startIndex)..<slash]).removingPercentEncoding
    let suffix = String(reference[reference.index(after: slash)...])
    let isGroup = suffix.hasPrefix("group/")
    let name = (isGroup ? String(suffix.dropFirst(6)) : suffix).removingPercentEncoding
    guard let source, let name else { return reference }
    return "\(source) / \(name)\(isGroup ? " · 策略组" : "")"
}

/// Text from the core (log lines, error details) with every subscription node reference in it
/// made readable: "health check @resip.net/美国%20Verizon%20·%20主线: timeout" becomes
/// "health check resip.net / 美国 Verizon · 主线: timeout". References are percent-encoded in
/// the config and the core quotes them as they are; people should never see the encoding.
func readableNodeReferences(in text: String) -> String {
    guard text.contains("@"), text.contains("/") else { return text }
    let pattern = #"@[^\s/@]+/[^\s,;\]\)\}\"'@]+"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
    var result = text
    for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
        guard let range = Range(match.range, in: result) else { continue }
        var reference = String(result[range])
        // A colon or full stop right after the name ends the sentence, not the name.
        var tail = ""
        while let last = reference.last, ":.".contains(last) { tail = String(last) + tail; reference.removeLast() }
        let label = subscriptionNodeLabel(reference)
        guard label != reference else { continue }
        result.replaceSubrange(range, with: label + tail)
    }
    return result
}

/// The name alone, without its source: "香港 01" for "@Airport/香港 01".
/// The full label belongs in help text and source badges.
func subscriptionShortLabel(_ reference: String) -> String {
    guard reference.hasPrefix("@"), let slash = reference.firstIndex(of: "/") else { return reference }
    let suffix = String(reference[reference.index(after: slash)...])
    let name = suffix.hasPrefix("group/") ? String(suffix.dropFirst(6)) : suffix
    return name.removingPercentEncoding ?? name
}

func subscriptionNodeReference(source: String, name: String) -> String {
    func component(_ value: String) -> String {
        value.unicodeScalars.map { scalar in
            if scalar.value < 33 || CharacterSet.controlCharacters.contains(scalar) || "%/,=|\"@".unicodeScalars.contains(scalar) {
                return String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
            }
            return String(scalar)
        }.joined()
    }
    return "@\(component(source))/\(component(name))"
}
