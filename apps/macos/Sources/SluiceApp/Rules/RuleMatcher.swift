import AppKit
import Charts
import ServiceManagement
import SluiceMenuKit
import SwiftUI

/// Where a rule comes from, in one place for the table and the inspector: a source (template or
/// subscription), the profile itself (本地), or neither: a module's, applied by the core and not
/// in the profile (VM 12-12 read those as 本地).
struct RuleOrigin {
    let rule: RuleRow
    let local: Bool
    /// A module's: the core names it; one without a name is from an older core.
    var isModule: Bool { rule.sourceKind == "module" || (rule.source == nil && !local) }
    var short: String {
        if isModule { return rule.source ?? L("来自模块") }
        return rule.source ?? (local ? L("本地") : L("来自模块"))
    }
    var long: String {
        if isModule { return rule.source.map { L("来自模块「\($0)」") } ?? L("来自模块") }
        return rule.source.map { L("来自「\($0)」") } ?? (local ? L("本地") : L("来自模块"))
    }
    var help: String {
        if isModule { return L("由启用的模块加入，在模块页管理") }
        if rule.source != nil { return L("来源规则随来源更新，在本地只能停用") }
        return local ? L("写入此配置的规则") : L("由启用的模块加入，在模块页管理")
    }
}

/// Offline rule matching for the common rule types, used while the core is stopped.
/// Types it can't judge without the core (GEOIP, PROCESS-NAME, …) are skipped.
enum RuleMatcher {
    static func match(_ target: String, in rules: [RuleRow]) -> RuleRow? {
        let host = hostPart(target).lowercased()
        for r in rules {
            let v = r.value.lowercased()
            switch r.type.uppercased() {
            case "DOMAIN": if host == v { return r }
            case "DOMAIN-SUFFIX": if host == v || host.hasSuffix("." + v) { return r }
            case "DOMAIN-KEYWORD": if host.contains(v) { return r }
            case "IP-CIDR": if let ip = ipv4(host), let (net, bits) = cidr(v), bits <= 32, bits == 0 || (ip ^ net) >> (32 - bits) == 0 { return r }
            case "FINAL": return r
            default: continue
            }
        }
        return nil
    }

    private static func hostPart(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("["), let end = t.firstIndex(of: "]") { return String(t[t.index(after: t.startIndex)..<end]) }
        if t.filter({ $0 == ":" }).count == 1, let c = t.lastIndex(of: ":"), Int(t[t.index(after: c)...]) != nil {
            return String(t[..<c]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func ipv4(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let p = parts.compactMap { UInt32($0) }
        guard p.count == 4, p.allSatisfy({ $0 < 256 }) else { return nil }
        return p.reduce(0) { $0 << 8 | $1 }
    }

    private static func cidr(_ s: String) -> (UInt32, UInt32)? {
        let parts = s.split(separator: "/")
        guard parts.count == 2, let ip = ipv4(String(parts[0])), let bits = UInt32(parts[1]) else { return nil }
        return (ip, bits)
    }
}

// MARK: logs

/// `SUBSCRIPTION-RULES,<source>,skip=<id>|<id>`: the source rules a managed profile leaves out.
enum ManagedRules {
    private static func fields(_ line: String) -> (String, [String])? {
        let trimmed = StructuredConfig.trim(line)
        let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false).map { StructuredConfig.trim(String($0)) }
        guard parts.count >= 2, parts[0].uppercased() == "SUBSCRIPTION-RULES" else { return nil }
        let ids = parts.dropFirst(2).first { $0.hasPrefix("skip=") }.map { $0.dropFirst(5).split(separator: "|").map(String.init) } ?? []
        return (parts[1], ids)
    }

    static func skipped(source: String, in text: String) -> [String] {
        ConfigText.lines(of: "Rule", in: text).compactMap(fields).first { $0.0 == source }?.1 ?? []
    }

    private static func rewrite(source: String, in text: String, _ change: ([String]) -> [String]) -> String? {
        var section = ""
        var changed = false
        let lines = text.components(separatedBy: "\n").map { line -> String in
            let trimmed = StructuredConfig.trim(line)
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]") { section = trimmed; return line }
            guard section == "[Rule]", let (name, ids) = fields(line), name == source else { return line }
            changed = true
            let kept = change(ids)
            return "SUBSCRIPTION-RULES,\(name)" + (kept.isEmpty ? "" : ",skip=" + kept.joined(separator: "|"))
        }
        return changed ? lines.joined(separator: "\n") : nil
    }

    /// The profile with one source rule skipped or restored; nil when the source has no rule line.
    static func setSkipped(_ id: String, source: String, _ skip: Bool, in text: String) -> String? {
        rewrite(source: source, in: text) { ids in skip ? (ids.contains(id) ? ids : ids + [id]) : ids.filter { $0 != id } }
    }

    static func clearSkipped(source: String, in text: String) -> String {
        rewrite(source: source, in: text) { _ in [] } ?? text
    }
}
