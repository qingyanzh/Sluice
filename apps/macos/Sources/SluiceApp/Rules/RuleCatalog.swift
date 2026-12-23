import Foundation

/// Every rule type the core accepts (`src/rule.rs` · `Matcher::parse`), grouped for choosing,
/// with what it matches, when to use it, what its value looks like and how to check it.
/// The rule editor, its sub-conditions and the type help all read from here.
struct RuleKind: Identifiable, Equatable {
    /// The kind's name in the interface's language. Two Chinese names are also page names
    /// (规则集, 脚本), which are plural in English; a rule kind is one of them.
    var localizedTitle: String {
        guard Localization.isEnglish else { return title }
        switch id {
        case "RULE-SET": return "Rule Set"
        case "SCRIPT": return "Script"
        default: return L(title)
        }
    }

    enum Category: String, CaseIterable, Identifiable {
        case domain, address, port, source, set, logic, fallback
        var id: Self { self }
        var title: String {
            switch self {
            case .domain: "域名与网址"
            case .address: "IP 与归属地"
            case .port: "端口与协议"
            case .source: "来源与应用"
            case .set: "规则集"
            case .logic: "组合条件"
            case .fallback: "最终规则"
            }
        }
        var icon: String {
            switch self {
            case .domain: "globe"
            case .address: "mappin.and.ellipse"
            case .port: "number"
            case .source: "macwindow"
            case .set: Symbols.ruleSet
            case .logic: "arrow.triangle.branch"
            case .fallback: "flag.checkered"
            }
        }
        var detail: String {
            switch self {
            case .domain: "按访问的域名判断，最常用"
            case .address: "按目标 IP 判断，域名需先解析"
            case .port: "按目标端口、入站端口或协议判断"
            case .source: "按发起请求的应用、进程或设备判断"
            case .set: "引用一份外部规则或域名列表"
            case .logic: "将多个条件组合为一条规则"
            case .fallback: "未命中任何规则时使用"
            }
        }
    }

    /// How the value is entered.
    enum Input: Equatable { case text, app, choice([String]), logical, none }

    let id: String
    let category: Category
    let title: String
    /// What it matches, in one line.
    let summary: String
    /// When to use it and what to watch for.
    let detail: String
    let placeholder: String
    /// Values to start from; picking one fills the field.
    let examples: [String]
    var input: Input = .text
    /// Accepts `no-resolve` (IP conditions: skip resolving a domain to test it).
    var resolves = false
    /// Can appear inside AND / OR / NOT.
    var nestable = true

    /// The type a search most likely means: the code or name exactly, then one that starts with
    /// the text, then one that contains it ("IP" is IP-CIDR, not SCRIPT).
    static func best(for query: String) -> RuleKind? {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return nil }
        func rank(_ kind: RuleKind) -> Int? {
            let names = [kind.id, kind.title]
            if names.contains(where: { $0.caseInsensitiveCompare(q) == .orderedSame }) { return 0 }
            if names.contains(where: { $0.lowercased().hasPrefix(q.lowercased()) }) { return 1 }
            if names.contains(where: { $0.localizedCaseInsensitiveContains(q) }) { return 2 }
            if kind.summary.localizedCaseInsensitiveContains(q) { return 3 }
            return nil
        }
        return all.enumerated().compactMap { index, kind in rank(kind).map { ($0, index, kind) } }
            .min { ($0.0, $0.1) < ($1.0, $1.1) }?.2
    }

    static let all: [RuleKind] = [
        .init(id: "DOMAIN-SUFFIX", category: .domain, title: "域名后缀",
              summary: "该域名及其所有子域名",
              detail: "google.com 同时匹配 google.com、www.google.com 和 mail.google.com，不匹配 notgoogle.com。按网站分流时首选此类型",
              placeholder: "google.com", examples: ["google.com", "openai.com", "apple.com"]),
        .init(id: "DOMAIN", category: .domain, title: "完整域名",
              summary: "仅匹配完全相同的域名",
              detail: "www.google.com 不匹配 google.com 或 mail.google.com。用于处理单个主机",
              placeholder: "www.google.com", examples: ["www.google.com", "api.openai.com"]),
        .init(id: "DOMAIN-KEYWORD", category: .domain, title: "域名关键词",
              summary: "域名包含此文本",
              detail: "google 匹配 google.com、googleapis.com，也可能误匹配其他包含该文本的域名，范围最宽，谨慎使用",
              placeholder: "google", examples: ["google", "github", "ads"]),
        .init(id: "DOMAIN-REGEX", category: .domain, title: "域名正则",
              summary: "按正则表达式匹配域名", detail: "表达式匹配域名，可用 ^ 和 $ 限制开头和结尾",
              placeholder: "^ads[.]example[.]com$", examples: []),
        .init(id: "DOMAIN-WILDCARD", category: .domain, title: "域名通配",
              summary: "按通配符匹配域名", detail: "* 匹配任意字符（包括点），? 匹配一个字符。*.example.com 匹配所有子域名，但不匹配 example.com 本身",
              placeholder: "*.example.com", examples: ["*.example.com", "api?.example.com"]),
        .init(id: "GEOSITE", category: .domain, title: "域名分类",
              summary: "内置域名库中的一类网站",
              detail: "如 cn 是中国大陆常见网站，category-ads-all 是广告域名，openai 是 OpenAI 的全部域名。可填写 分类@属性，如 google@cn，前缀 ! 表示取反",
              placeholder: "category-ads-all",
              examples: ["cn", "geolocation-!cn", "category-ads-all", "openai", "google", "apple", "telegram", "netflix"]),
        .init(id: "URL-REGEX", category: .domain, title: "URL 正则",
              summary: "完整 URL 符合此正则表达式",
              detail: "仅对可获取完整 URL 的请求生效：明文 HTTP，或已启用 MITM 解密的 HTTPS。普通 HTTPS 仅能获取域名，改用域名类规则",
              placeholder: "^https?://ads\\.example\\.com/", examples: ["^http://ad\\.", "\\.(jpg|png)$"]),
        .init(id: "SCRIPT", category: .logic, title: "脚本",
              summary: "由 [Script] 中的 rule 脚本判断是否命中",
              detail: "填写 type=rule 脚本的名称。脚本接收目标域名、端口、来源和进程等信息，返回 matched 为真即命中。超时或出错视为未命中，继续匹配下一条规则",
              placeholder: "脚本名称", examples: [], nestable: false),
        .init(id: "IP-CIDR", category: .address, title: "IPv4 网段",
              summary: "目标 IPv4 地址在该网段内",
              detail: "单个地址可直接填写，如 1.1.1.1。局域网常用 192.168.0.0/16、10.0.0.0/8、172.16.0.0/12",
              placeholder: "192.168.0.0/16", examples: ["192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12", "127.0.0.0/8"], resolves: true),
        .init(id: "IP-CIDR6", category: .address, title: "IPv6 网段",
              summary: "目标 IPv6 地址在该网段内",
              detail: "单个地址可直接填写。fe80::/10 是本地链路，fc00::/7 是私有地址",
              placeholder: "fc00::/7", examples: ["fc00::/7", "fe80::/10", "::1/128"], resolves: true),
        .init(id: "GEOIP", category: .address, title: "国家或地区",
              summary: "目标 IP 属于该国家或地区",
              detail: "使用两位国家或地区代码，如 CN、HK、US。需要 IP 数据库（已内置）。局域网地址不属于任何国家或地区，改用 IPv4 网段",
              placeholder: "CN", examples: ["CN", "HK", "TW", "JP", "SG", "US", "KR", "GB", "DE"], resolves: true),
        .init(id: "GEOIP-DAT", category: .address, title: "外部 IP 地区库",
              summary: "按外部 geoip.dat 匹配目标地区", detail: "填写数据库地址、竖线和地区代码",
              placeholder: "https://example.com/geoip.dat|CN", examples: [], resolves: true),
        .init(id: "IP-ASN", category: .address, title: "自治系统号",
              summary: "目标 IP 属于该网络运营商（ASN）",
              detail: "适合按云服务商或运营商整体分流，如 13335 是 Cloudflare，15169 是 Google。需在配置中设置 asn-db",
              placeholder: "13335", examples: ["13335", "15169", "16509"], resolves: true),
        .init(id: "DST-PORT", category: .port, title: "目标端口",
              summary: "连接的目标端口",
              detail: "可填写单个端口 443、范围 8000-9000，或 >1024、<=1023。邮件端口 25、465、587、993 通常设为直连",
              placeholder: "443", examples: ["443", "80", "8000-9000", ">1024"]),
        .init(id: "IN-PORT", category: .port, title: "入站端口",
              summary: "请求进入 Sluice 时使用的本机端口",
              detail: "配置了多个代理端口时，按入站端口选择出口",
              placeholder: "7890", examples: ["7890", "7891"]),
        .init(id: "PROTOCOL", category: .port, title: "协议",
              summary: "连接的协议",
              detail: "QUIC 是 HTTP/3 使用的 UDP 协议，通常设为拒绝，使浏览器改用 TCP 以便代理",
              placeholder: "", examples: [], input: .choice(["TCP", "UDP", "HTTP", "HTTPS", "QUIC", "ICMP", "STUN"])),
        .init(id: "HOSTNAME-TYPE", category: .port, title: "目标形式",
              summary: "目标是域名、单词主机名还是 IP 地址",
              detail: "SIMPLE 是不含点的主机名，如 localhost 或局域网设备名。用于让直接访问 IP 的连接单独走一个策略",
              placeholder: "", examples: [], input: .choice(["DOMAIN", "SIMPLE", "IPv4", "IPv6"])),
        .init(id: "SUBNET", category: .source, title: "当前网络",
              summary: "Mac 当前连接的网络符合此条件",
              detail: "可写 SSID:名称、BSSID:地址、ROUTER:路由器地址、TYPE:WIFI、TYPE:WIRED 或 IP-CIDR:网段，名称可用 * 和 ?。macOS 不提供 Wi-Fi 名称时，SSID 条件不会命中",
              placeholder: "SSID:Home", examples: ["TYPE:WIFI", "TYPE:WIRED", "ROUTER:192.168.1.1"]),
        .init(id: "OUTBOUND-MODE", category: .port, title: "出站模式",
              summary: "匹配当前的出站模式", detail: "完整配置的分流规则可按直接连接或全局代理模式选择策略",
              placeholder: "", examples: [], input: .choice(["direct", "global", "rule"])),
        .init(id: "CIDR-SET", category: .set, title: "IP 网段规则集",
              summary: "按外部列表的 IP 网段匹配", detail: "每行填写一个 IPv4 或 IPv6 网段",
              placeholder: "https://example.com/ip.list", examples: [], resolves: true, nestable: false),
        .init(id: "SRS-SET", category: .set, title: "sing-box 二进制规则集",
              summary: "从 .srs 文件匹配域名或 IP", detail: "可在地址后加竖线和已有的策略名指定下载出口",
              placeholder: "https://example.com/rules.srs", examples: [], resolves: true),
        .init(id: "MRS-SET", category: .set, title: "mihomo 二进制规则集",
              summary: "从 .mrs 文件匹配域名或 IP", detail: "mihomo 的 .mrs 规则集，按文件中记录的域名或 IP 网段匹配",
              placeholder: "https://example.com/rules.mrs", examples: [], resolves: true, nestable: false),
        .init(id: "PROCESS-BUNDLE", category: .source, title: "应用",
              summary: "该应用发起的请求，包括其辅助进程",
              detail: "按应用的包标识符匹配，包括同一应用的辅助进程和命令行工具。需开启增强模式或应用使用系统代理才能识别来源",
              placeholder: "com.openai.chat", examples: [], input: .app),
        .init(id: "PROCESS-NAME", category: .source, title: "进程名",
              summary: "可执行文件名相同的进程",
              detail: "不区分大小写，如 curl、Telegram，可用 * 和 ?。以 / 开头时按完整路径匹配，以 / 结尾则匹配该文件夹内的全部程序。如需包括应用的全部进程，改用“应用”",
              placeholder: "curl", examples: ["curl", "git", "ssh"]),
        .init(id: "PROCESS-NAME-REGEX", category: .source, title: "进程名正则",
              summary: "可执行文件名符合此正则表达式", detail: "区分大小写，例如 ^(curl|wget)$",
              placeholder: "^curl$", examples: []),
        .init(id: "PROCESS-PATH", category: .source, title: "进程路径",
              summary: "可执行文件的完整路径相同", detail: "如 /usr/bin/curl。需开启增强模式或应用使用系统代理才能识别来源",
              placeholder: "/usr/bin/curl", examples: ["/usr/bin/curl"]),
        .init(id: "PROCESS-PATH-REGEX", category: .source, title: "进程路径正则",
              summary: "可执行文件的完整路径符合此正则表达式", detail: "如 ^/Applications/ 匹配“应用程序”文件夹中的全部程序",
              placeholder: "^/Applications/", examples: []),
        .init(id: "SRC-PORT", category: .source, title: "来源端口",
              summary: "发起请求的一端使用的端口", detail: "可填写单个端口或范围，如 50000-60000",
              placeholder: "50000-60000", examples: []),
        .init(id: "SRC-IP", category: .source, title: "来源地址",
              summary: "发起请求的设备地址",
              detail: "局域网其他设备经 Sluice 联网时，按其 IP 分流。可填写单个地址或网段",
              placeholder: "192.168.1.20", examples: ["192.168.1.20", "192.168.1.0/24"]),
        .init(id: "RULE-SET", category: .set, title: "规则集",
              summary: "规则列表中任一规则命中",
              detail: "填写 https 地址或本机文件路径，文件每行一条规则（不含策略），定期自动更新。填写 LAN 使用内置的局域网地址，SYSTEM 使用内置的 macOS 系统服务，也可填写配置中 [Ruleset 名称] 段的名称",
              placeholder: "https://example.com/rules.list", examples: [], resolves: true, nestable: false),
        .init(id: "DOMAIN-SET", category: .set, title: "域名列表",
              summary: "域名列表中的任一域名",
              detail: "每行一个域名，以 . 开头表示包括子域名。匹配速度快于规则集，适合大量域名",
              placeholder: "https://example.com/domains.txt", examples: [], nestable: false),
        .init(id: "AND", category: .logic, title: "同时满足",
              summary: "以下所有条件均满足时命中",
              detail: "例如“域名后缀 example.com”且“目标端口 443”",
              placeholder: "", examples: [], input: .logical, nestable: false),
        .init(id: "OR", category: .logic, title: "任一满足",
              summary: "以下任一条件满足时命中",
              detail: "将策略相同的多条规则合并为一条",
              placeholder: "", examples: [], input: .logical, nestable: false),
        .init(id: "NOT", category: .logic, title: "不满足",
              summary: "以下条件不满足时命中",
              detail: "只能有一个条件，例如“不是 GEOIP CN”",
              placeholder: "", examples: [], input: .logical, nestable: false),
        .init(id: "FINAL", category: .fallback, title: "最终规则",
              summary: "之前的规则均未命中时使用",
              detail: "每份配置仅需一条，位于规则末尾",
              placeholder: "", examples: [], input: .none, nestable: false),
    ]

    /// Older or alternative spellings the core reads the same way.
    static let aliases = ["DEST-PORT": "DST-PORT", "NETWORK": "PROTOCOL", "SRC-IP-CIDR": "SRC-IP"]

    static func kind(_ type: String) -> RuleKind? {
        let upper = type.uppercased()
        return all.first { $0.id == (aliases[upper] ?? upper) }
    }

    static var nestableKinds: [RuleKind] { all.filter(\.nestable) }

    /// Why `value` is not valid for this kind, in words; nil when it is.
    func problem(with raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        switch input {
        case .none: return nil
        case .logical: return Self.logicalProblem(id, value)
        default: break
        }
        if value.isEmpty { return input == .app ? "未选择应用" : "匹配内容不能为空" }
        let quoted = value.count > 1 && value.hasPrefix("\"") && value.hasSuffix("\"")
        if value.contains(",") && !quoted && input != .logical { return "不能包含逗号" }
        switch id {
        case "DOMAIN", "DOMAIN-SUFFIX":
            if value.contains("://") || value.contains("/") { return "仅填写域名，不含 https:// 或路径" }
            if value.contains(" ") || !value.contains(".") { return "域名无效，示例：google.com" }
        case "DOMAIN-KEYWORD":
            if value.contains(" ") { return "关键词不能包含空格" }
        case "GEOSITE":
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_.!@")
            if value.lowercased().unicodeScalars.contains(where: { !allowed.contains($0) }) { return "分类名只含字母、数字和 - _ . ! @" }
        case "URL-REGEX", "DOMAIN-REGEX", "PROCESS-NAME-REGEX", "PROCESS-PATH-REGEX":
            if (try? NSRegularExpression(pattern: quoted ? String(value.dropFirst().dropLast()) : value)) == nil { return "正则表达式无法解析" }
        case "IP-CIDR": if !(Self.isCIDR(value, v6: false) || (Self.isIP(value) && !value.contains(":"))) { return "需要 IPv4 地址或网段，如 192.168.0.0/16" }
        case "IP-CIDR6": if !(Self.isCIDR(value, v6: true) || (Self.isIP(value) && value.contains(":"))) { return "需要 IPv6 地址或网段，如 fc00::/7" }
        case "GEOIP":
            if value.count != 2 || !value.allSatisfy(\.isLetter) { return "需要两位国家或地区代码，如 CN、US" }
        case "IP-ASN":
            let digits = value.uppercased().hasPrefix("AS") ? String(value.dropFirst(2)) : value
            if UInt32(digits) == nil { return "需要 ASN 数字，如 13335" }
        case "DST-PORT", "IN-PORT", "SRC-PORT": if !Self.isPortRange(value) { return "需要端口 0–65535，如 443、8000-9000 或 >1024" }
        case "SRC-IP":
            if !(Self.isIP(value) || Self.isCIDR(value, v6: value.contains(":"))) { return "需要 IP 地址或网段" }
        case "PROTOCOL":
            if !["TCP", "UDP", "HTTP", "HTTPS", "QUIC", "ICMP", "STUN"].contains(value.uppercased()) { return "协议只能是 TCP、UDP、HTTP、HTTPS、QUIC、ICMP 或 STUN" }
        case "HOSTNAME-TYPE":
            if !["DOMAIN", "SIMPLE", "IPV4", "IPV6"].contains(value.uppercased()) { return "只能是 DOMAIN、SIMPLE、IPv4 或 IPv6" }
        case "SUBNET":
            let parts = value.split(separator: ":", maxSplits: 1)
            if parts.count != 2 || !StructuredConfig.Group.NetworkMapping.kinds.contains(parts[0].uppercased()) { return "需要网络条件，如 SSID:Home 或 TYPE:WIRED" }
        case "PROCESS-BUNDLE":
            if !value.contains(".") || value.contains(" ") { return "需要应用的包标识符，如 com.openai.chat" }
        case "RULE-SET", "DOMAIN-SET", "CIDR-SET", "SRS-SET", "MRS-SET", "GEOIP-DAT":
            // The core also reads a path relative to the profile ("rules/custom.list"): only another scheme is refused.
            let scheme = value.range(of: "://").map { value[..<$0.lowerBound].lowercased() }
            if value.isEmpty || (scheme != nil && scheme != "https" && scheme != "http") {
                return "填写 https 地址或本机文件路径"
            }
        default: break
        }
        return nil
    }

    // MARK: Sub-conditions of AND / OR / NOT

    struct Condition: Identifiable, Equatable {
        let id = UUID()
        var type = "DOMAIN-SUFFIX"
        var value = ""
        var options: [String] = []
        static func == (a: Condition, b: Condition) -> Bool { a.type == b.type && a.value == b.value && a.options == b.options }
    }

    /// `((DOMAIN,a.com),(DST-PORT,443))` -> conditions; nil when it is not in that shape.
    static func conditions(_ value: String) -> [Condition]? {
        let text = value.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("("), text.hasSuffix(")") else { return text.isEmpty ? [] : nil }
        let inner = String(text.dropFirst().dropLast())
        var out: [Condition] = []
        for part in splitTop(inner) where !part.isEmpty {
            guard part.hasPrefix("("), part.hasSuffix(")") else { return nil }
            let fields = splitTop(String(part.dropFirst().dropLast()))
            guard let type = fields.first, !type.isEmpty else { return nil }
            out.append(Condition(type: type.uppercased(), value: fields.count > 1 ? fields[1] : "", options: Array(fields.dropFirst(2))))
        }
        return out
    }

    static func serialise(_ conditions: [Condition]) -> String {
        "(" + conditions.map { "(" + ([$0.type, $0.value.trimmingCharacters(in: .whitespaces)] + $0.options).joined(separator: ",") + ")" }.joined(separator: ",") + ")"
    }

    private static func logicalProblem(_ kind: String, _ value: String) -> String? {
        guard let parts = conditions(value) else { return "条件格式无法识别，在文本中修改" }
        if parts.isEmpty { return "至少添加一个条件" }
        if kind == "NOT" && parts.count != 1 { return "“不满足”只能有一个条件" }
        for (index, part) in parts.enumerated() {
            // Worded here in the interface's language: an interpolated sentence has no key to look up.
            guard let sub = RuleKind.kind(part.type), sub.nestable else { return String(format: L("第 %lld 个条件的类型不能用于组合条件"), index + 1) }
            if !part.options.allSatisfy({ $0.lowercased() == "no-resolve" && sub.resolves }) { return String(format: L("第 %lld 个条件的选项无法识别"), index + 1) }
            if let problem = sub.problem(with: part.value) { return String(format: L("第 %lld 个条件：%@"), index + 1, L(problem)) }
        }
        return nil
    }

    private static func splitTop(_ text: String) -> [String] {
        var out: [String] = [], depth = 0, current = ""
        for c in text {
            if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
            if c == "," && depth == 0 { out.append(current.trimmingCharacters(in: .whitespaces)); current = "" } else { current.append(c) }
        }
        out.append(current.trimmingCharacters(in: .whitespaces))
        return out
    }

    // MARK: Values

    static func isIP(_ text: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
    }

    static func isCIDR(_ text: String, v6: Bool) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let prefix = Int(parts[1]) else { return false }
        if v6 {
            var addr = in6_addr()
            return inet_pton(AF_INET6, String(parts[0]), &addr) == 1 && (0...128).contains(prefix)
        }
        var addr = in_addr()
        return inet_pton(AF_INET, String(parts[0]), &addr) == 1 && (0...32).contains(prefix)
    }

    static func isPortRange(_ text: String) -> Bool {
        let port = { (s: Substring) in UInt16(s.trimmingCharacters(in: .whitespaces)) != nil }
        for prefix in [">=", "<=", ">", "<"] where text.hasPrefix(prefix) { return port(text.dropFirst(prefix.count)) }
        let range = text.split(separator: "-", omittingEmptySubsequences: false).map { UInt16($0.trimmingCharacters(in: .whitespaces)) }
        if range.count == 2 { guard let lo = range[0], let hi = range[1] else { return false }; return lo <= hi }
        return port(Substring(text))
    }
}
