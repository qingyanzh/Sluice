import SluiceMenuKit
import SwiftUI

/// The core's account of where its DNS queries went (K2, `dns::privacy`, `GET /v1/dns/privacy`):
/// what the current resolver has observed since the core started or reloaded. Decoded only; the
/// verdict is the core's, and the words are `DNSPrivacyReading`'s.
struct DNSPrivacy: Decodable, Equatable {
    struct Facts: Decodable, Equatable {
        /// Any query observed: false keeps the verdict's “proxied” from reading as proven.
        var observed: Bool
        /// Every path was observable (no system resolver call, no overflow).
        var complete: Bool
        var localQueries: Int
        var remoteQueries: Int
        var localTargetQueries: Int
        var localBootstrapQueries: Int
        var fakeIPAnswers: Int
        var proxyDomainHandoffs: Int
        var systemResolverCalls: Int
        var causesTruncated: Bool
        var omittedCauseOccurrences: Int

        enum CodingKeys: String, CodingKey {
            case observed, complete
            case localQueries = "local_queries", remoteQueries = "remote_queries", localTargetQueries = "local_target_queries"
            case localBootstrapQueries = "local_bootstrap_queries", fakeIPAnswers = "fake_ip_answers"
            case proxyDomainHandoffs = "proxy_domain_handoffs", systemResolverCalls = "system_resolver_calls"
            case causesTruncated = "causes_truncated", omittedCauseOccurrences = "omitted_cause_occurrences"
        }

        init(observed: Bool, complete: Bool = true, localQueries: Int = 0, remoteQueries: Int = 0, localTargetQueries: Int = 0,
             localBootstrapQueries: Int = 0, fakeIPAnswers: Int = 0, proxyDomainHandoffs: Int = 0, systemResolverCalls: Int = 0,
             causesTruncated: Bool = false, omittedCauseOccurrences: Int = 0) {
            self.observed = observed; self.complete = complete; self.localQueries = localQueries; self.remoteQueries = remoteQueries
            self.localTargetQueries = localTargetQueries; self.localBootstrapQueries = localBootstrapQueries; self.fakeIPAnswers = fakeIPAnswers
            self.proxyDomainHandoffs = proxyDomainHandoffs; self.systemResolverCalls = systemResolverCalls
            self.causesTruncated = causesTruncated; self.omittedCauseOccurrences = omittedCauseOccurrences
        }

        /// Counts a newer core leaves out read as zero, never as unreadable.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func n(_ key: CodingKeys) -> Int { ((try? c.decodeIfPresent(Int.self, forKey: key)) ?? nil) ?? 0 }
            observed = ((try? c.decodeIfPresent(Bool.self, forKey: .observed)) ?? nil) ?? false
            complete = ((try? c.decodeIfPresent(Bool.self, forKey: .complete)) ?? nil) ?? true
            causesTruncated = ((try? c.decodeIfPresent(Bool.self, forKey: .causesTruncated)) ?? nil) ?? false
            localQueries = n(.localQueries); remoteQueries = n(.remoteQueries); localTargetQueries = n(.localTargetQueries)
            localBootstrapQueries = n(.localBootstrapQueries); fakeIPAnswers = n(.fakeIPAnswers); proxyDomainHandoffs = n(.proxyDomainHandoffs)
            systemResolverCalls = n(.systemResolverCalls); omittedCauseOccurrences = n(.omittedCauseOccurrences)
        }
    }

    /// One reason queries were sent directly: what decided it (`kind`, a rule, a setting…), its
    /// name, and whether they were for the visited domain or for a proxy's or DNS server's name.
    struct Cause: Decodable, Equatable {
        var kind: String
        var name: String
        var purpose: String
        var queries: Int
    }

    /// `proxied`, `mixed` or `local`, as the core sends it.
    var verdict: String
    var facts: Facts
    var localCauses: [Cause]

    enum CodingKeys: String, CodingKey { case verdict, facts; case localCauses = "local_causes" }
}

/// K2 in words (design-notes “活动页接入 K1–K4”): the “这台 Mac” DNS group's rows, all neutral. It
/// never feeds the activity page's conclusion: sending DNS directly is a rule's intent, not a failure.
struct DNSPrivacyReading: Equatable {
    let privacy: DNSPrivacy

    /// The core's cause kinds (`dns::privacy::Cause::new`), each with its word; `NetworkPathTests`-
    /// style contract test `DNSPrivacyTests` keeps the list equal to the core's. A kind a newer core
    /// adds is written by its name alone.
    static let kindWords: [String: String] = [
        "rule": "规则", "dns_rule": "DNS 规则", "dns_route": "DNS 路由", "rule_match": "规则匹配", "host": "主机映射",
        "network_dns": "网络 DNS", "config": "配置", "upstream": "上游", "outbound": "出站", "entry": "入口",
        "always_real_ip": "始终使用真实 IP", "purpose": "用途",
    ]

    /// The “DNS 查询” row: no query yet, not confirmed (only the system resolver was used), or the
    /// core's verdict. `proxied` is “未直连发出”, never “经代理”: a Fake IP answer does not prove the
    /// later query goes through a proxy.
    var queries: String {
        let facts = privacy.facts
        guard facts.observed else { return facts.systemResolverCalls > 0 ? L("无法确认") : L("暂无查询") }
        switch privacy.verdict {
        case "proxied": return L("未直连发出")
        case "mixed": return L("部分直连发出")
        case "local": return L("均直连发出")
        default: return L("无法确认")
        }
    }

    /// “直连发出”: the count, and how many of those were for a proxy's or DNS server's own name;
    /// nil when none was sent directly.
    var sentDirectly: String? {
        let facts = privacy.facts
        guard facts.localQueries > 0 else { return nil }
        return facts.localBootstrapQueries > 0
            ? String(format: L("%lld 次，其中代理与 DNS 服务器名称 %lld 次"), facts.localQueries, facts.localBootstrapQueries)
            : String(format: L("%lld 次"), facts.localQueries)
    }

    /// The causes by kind and name, most queries first; the same name for the visited domain
    /// and for a server's name is one cause (`purpose` only tells the bootstrap count apart).
    func causes(redact: (String) -> String) -> [(label: String, queries: Int)] {
        var merged: [String: (label: String, queries: Int)] = [:], order: [String] = []
        for cause in privacy.localCauses {
            let key = cause.kind + "\u{0}" + cause.name
            if merged[key] == nil { order.append(key); merged[key] = (Self.label(cause, redact: redact), 0) }
            merged[key]!.queries += cause.queries
        }
        return order.compactMap { merged[$0] }.enumerated()
            .sorted { $0.element.queries != $1.element.queries ? $0.element.queries > $1.element.queries : $0.offset < $1.offset }
            .map(\.element)
    }

    /// “规则 DOMAIN-SUFFIX,example.com”: the kind's word and the name, the name masked as any
    /// text the core wrote (it can be a mapped domain, an upstream's address or a node server).
    static func label(_ cause: DNSPrivacy.Cause, redact: (String) -> String) -> String {
        // The core's own names for what sent a query (a purpose, an entry) read as words alone.
        if let words = nameWords[cause.kind]?[cause.name] { return L(words) }
        let name = redact(cause.name)
        guard let word = kindWords[cause.kind] else { return name }
        // One cause is one rule: a kind with a phrase of its own in the reason line
        // (“DNS 原因：规则 %@” = “Rule %@”) reads in the singular, where the kind's word alone is
        // a page's plural title (“Rules”). Exact keys only, so no template stands in for one.
        let phrase = "DNS 原因：" + word + " %@"
        if Localization.has(phrase) { return String(format: L(phrase), name) }
        return L(word) + " " + name
    }

    /// Names the core gives itself (`Cause::new("purpose" | "entry", "…")` with a fixed name), as
    /// words; `DNSPrivacyTests` collects them from `src/` (VM round 21 read “用途 network_check”).
    static let nameWords: [String: [String: String]] = [
        "purpose": ["network_check": "联网检测", "proxy_endpoint": "代理与 DNS 服务器名称"],
        "entry": ["fake_dns": "Fake IP 的 DNS"],
    ]

    /// A label inside an English list after its first item starts lower case (“…, upstream
    /// 223.5.5.5:53”), unless its word is an acronym (“DNS rules”).
    static func listed(_ label: String, first: Bool, english: Bool = Localization.isEnglish) -> String {
        guard english, !first, let head = label.first, head.isUppercase,
              label.dropFirst().first.map({ !$0.isUppercase }) ?? true else { return label }
        return head.lowercased() + label.dropFirst()
    }

    /// The “原因” row: the first three, and how many more.
    func causeLine(redact: (String) -> String) -> String? {
        let all = causes(redact: redact)
        guard !all.isEmpty else { return nil }
        let first = all.prefix(3).enumerated().map { Self.listed($0.element.label, first: $0.offset == 0) }.joined(separator: L("、"))
        return all.count > 3 ? String(format: L("%@ 等 %lld 项"), first, all.count - 3) : first
    }

    /// The “原因” row's hover: every cause with its count (one query can have several causes, so
    /// they do not add up), and the occurrences not recorded past the core's limit.
    func causeHelp(redact: (String) -> String) -> String {
        var lines = causes(redact: redact).map { $0.label + " · " + String(format: L("%lld 次"), $0.queries) }
        if privacy.facts.causesTruncated { lines.append(String(format: L("另有 %lld 项未记录"), privacy.facts.omittedCauseOccurrences)) }
        return lines.joined(separator: "\n")
    }

    /// “系统解析”: only when the core handed names to the system resolver, which it cannot see send.
    var systemResolver: String? {
        let calls = privacy.facts.systemResolverCalls
        return calls > 0 ? String(format: L("%lld 次，无法确认是否发出"), calls) : nil
    }

    /// The Fake IP row's figure, beside the range.
    var fakeAnswers: String { String(format: L("应答 %lld 次"), privacy.facts.fakeIPAnswers) }

    /// The group title's hover: what is counted and what is not.
    static let scope = "自内核启动或重载以来，仅含内核发出的 DNS 查询，浏览器自带的 DNS 不在其中"
}

extension Core {
    /// Reads the core's DNS account (K2) once. A core without it (404) is not asked again until
    /// another core runs (`controlGeneration`); a failed read keeps the last one.
    func refreshDNSPrivacy() async {
        guard state == .running else { return }
        let control = controlGeneration
        guard dnsPrivacyUnsupported != control else { return }
        // A missing API is no answer about the core (it throws); only a real 404 is “unsupported”.
        let read = dnsPrivacyOverride ?? { [weak self] in
            guard let api = self?.api else { throw CancellationError() }
            return try await api.dnsPrivacy()
        }
        let answer: DNSPrivacy?
        do { answer = try await read() } catch { return }
        guard !Task.isCancelled, controlGeneration == control, state == .running else { return }
        if let answer {
            dnsPrivacy = DNSPrivacyRead(control: control, privacy: answer)
        } else {
            dnsPrivacyUnsupported = control
            dnsPrivacy = nil
        }
    }

    /// The current core's DNS account, nil while none is known (stopped, an old core, not read).
    var currentDNSPrivacy: DNSPrivacy? {
        guard state == .running, let read = dnsPrivacy, read.control == controlGeneration else { return nil }
        return read.privacy
    }
}

/// One read of the DNS account, tied to the core it came from.
struct DNSPrivacyRead: Equatable {
    let control: UUID
    let privacy: DNSPrivacy
}

/// The “这台 Mac” DNS group (7.4): while the core runs and reports K2, the account's rows in
/// neutral ink; otherwise only the Fake IP range, as before.
struct DNSPrivacySection: View {
    @Environment(Core.self) private var core
    let fakeIPRange: String?

    var body: some View {
        if let privacy = core.currentDNSPrivacy {
            DNSPrivacyGroup(privacy: privacy, fakeIPRange: fakeIPRange)
        } else if let fakeIPRange {
            Section("DNS") {
                LabeledContent("Fake IP") { Text(verbatim: fakeIPRange).font(DS.code) }
            }
        }
    }
}

/// The DNS group's rows from one account (snapshots draw it with a fixed one).
struct DNSPrivacyGroup: View {
    @PrivacySetting private var privacyDisplay
    let privacy: DNSPrivacy
    let fakeIPRange: String?

    var body: some View {
        let reading = DNSPrivacyReading(privacy: privacy)
        let redact = { (text: String) in privacyDisplay.redact(text) }
        Section {
            LabeledContent(L("DNS 查询"), value: reading.queries)
            if let sent = reading.sentDirectly { LabeledContent(L("直连发出")) { Text(verbatim: sent).monospacedDigit() } }
            if let causes = reading.causeLine(redact: redact) {
                LabeledContent(L("原因")) { Text(verbatim: causes).multilineTextAlignment(.trailing).lineLimit(3) }
                    .appHelp(reading.causeHelp(redact: redact))
            }
            if let system = reading.systemResolver { LabeledContent(L("系统解析")) { Text(verbatim: system).monospacedDigit() } }
            if fakeIPRange != nil || privacy.facts.fakeIPAnswers > 0 {
                // The range whole on its own line (a narrow inspector cut it beside the count).
                LabeledContent("Fake IP") {
                    VStack(alignment: .trailing, spacing: 2) {
                        if let fakeIPRange { Text(verbatim: fakeIPRange).font(DS.code).fixedSize() }
                        Text(verbatim: reading.fakeAnswers).monospacedDigit()
                    }
                }
            }
        } header: {
            Text(verbatim: "DNS").appHelp(L(DNSPrivacyReading.scope))
        }
    }
}
