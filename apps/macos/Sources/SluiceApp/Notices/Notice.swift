import Foundation

/// A problem as the core reports it (`src/problem.rs`): a fixed code, what it concerns, and
/// the facts that make it specific. Text comes only from `NoticeCatalog`.
struct CoreProblem: Codable, Equatable, Hashable {
    struct Subject: Codable, Equatable, Hashable {
        let kind: String
        let name: String
    }
    let code: String
    var subject: Subject?
    /// Unix seconds of the stale copy used in place of a failed download.
    var cacheAt: Int?
    var status: Int?
    var count: Int?
    var line: Int?
    var port: Int?
    var other: String?
    var raw: String?
    var sinceMs: Int?

    enum CodingKeys: String, CodingKey {
        case code, subject, status, count, line, port, other, raw
        case cacheAt = "cache_at", sinceMs = "since_ms"
    }

    var key: String { "\(code)|\(subject.map { "\($0.kind)=\($0.name)" } ?? "")" }

    /// A core that could not start prints its problem as its last stderr line.
    static func fatal(fromLine line: String) -> CoreProblem? {
        guard line.hasPrefix(Self.fatalPrefix) else { return nil }
        return try? JSONDecoder().decode(CoreProblem.self, from: Data(line.dropFirst(Self.fatalPrefix.count).utf8))
    }
    static let fatalPrefix = "@problem "
    /// The problem a failure's text carries, among its other lines.
    static func said(in text: String) -> CoreProblem? {
        text.split(separator: "\n").lazy.compactMap { fatal(fromLine: String($0)) }.first
    }
}

/// Something to tell the person: one code, its words and at most one action. Built only by
/// `NoticeCatalog`; `AppEvents.post` takes nothing else.
struct AppNotice: Equatable {
    struct Field: Equatable {
        let label: String
        let value: String
    }

    let code: NoticeCode
    /// What it concerns, for merging repeats: one event per code and subject.
    var subject: String?
    var level: AppEventLevel
    var title: String
    /// One sentence: what was done about it, then why.
    var reason: String?
    var action: NoticeAction?
    var fields: [Field] = []
    /// The core's or the system's own words, shown only as the last detail field.
    var raw: String?

    var key: String { "\(code.rawValue)|\(subject ?? "")" }
    /// The detail block: the fields, then the raw error.
    var detail: String? {
        let lines = fields.map { "\($0.label)：\($0.value)" } + (raw.map { [L("原始错误") + "：" + Self.collapsed(NoticeCatalog.peopleLines($0))] } ?? [])
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The core's error chain with each address written once: every layer of a download names
    /// the same (redacted) URL again, so the masked host read three times in a row.
    /// A later mention of an address already given reads “…”; a line that only repeats one is
    /// dropped.
    static func collapsed(_ raw: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"[a-zA-Z][a-zA-Z0-9+.-]*://[^\s)\"']*[^\s)\"':,;.]|\bhost-[0-9a-f]{8}\.[a-z]+\b"#) else { return raw }
        var seen: Set<String> = []
        var kept: [String] = []
        for line in raw.components(separatedBy: "\n") {
            var out = "", cursor = line.startIndex
            for match in regex.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                guard let range = Range(match.range, in: line) else { continue }
                let token = String(line[range])
                out += line[cursor..<range.lowerBound]
                out += seen.contains(token) ? "…" : token
                seen.insert(token)
                // A URL gives its host too: a later bare mention of the host is the same address.
                if let host = URL(string: token)?.host { seen.insert(host) }
                cursor = range.upperBound
            }
            out += line[cursor...]
            if !kept.contains(out) { kept.append(out) }
        }
        return kept.joined(separator: "\n")
    }
}

/// Where a notice's one button leads. `Core.perform(_:)` carries it out.
enum NoticeAction: Equatable {
    case editSubscription(String)
    case updateSubscriptions
    case showRuleSets
    case showModules
    case editGroup(String)
    case editNodeScope
    case openProfile
    case chooseProfile
    case showRules
    case showProxyService
    case showSubscriptions
    case copyFileIntoSluice(String)
    case useSystemProxy
    case repairHelper
    case showLogs
    case showEgressGuard
    case showAccounts

    var title: String {
        switch self {
        case .editSubscription: L("编辑订阅")
        case .updateSubscriptions: L("重试")
        case .showRuleSets: L("查看规则集")
        case .showModules: L("查看模块")
        case .editGroup: L("编辑策略组")
        case .editNodeScope: L("编辑节点范围")
        case .openProfile: L("打开配置")
        case .chooseProfile: L("选择配置")
        case .showRules: L("查看规则")
        case .showProxyService: L("代理服务")
        case .showSubscriptions: L("查看订阅")
        case .copyFileIntoSluice: L("复制到配置文件夹")
        case .useSystemProxy: L("改用系统代理")
        case .repairHelper: L("修复")
        case .showLogs: L("查看日志")
        case .showEgressGuard: L("查看守护")
        case .showAccounts: L("查看账号")
        }
    }
}
