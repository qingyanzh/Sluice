import Foundation

/// Why the core refused something, in the interface's words. The core classifies what it can by a
/// code (`NoticeCatalog.notice(for:)`); a setting, rule or node it could not read comes as one of
/// its own fixed English sentences, and a Chinese page showed that sentence as it stood. The usual
/// ones are worded here; one this list does not know stays as the core wrote it, and the original
/// is always in the details. An English interface keeps the core's words.
enum CoreReason {
    /// The reason to show at first sight: worded here, else the core's own first line without the
    /// line number the title already gives.
    static func text(_ raw: String?) -> String? {
        if let words = words(raw) { return words }
        guard let raw else { return nil }
        if let fault = regexFault(raw) { return "Invalid regular expression: " + fault }
        let line = raw.split(separator: "\n").first.map { $0.replacing(#/^(?:error: |line \d+: )+/#, with: "").trimmingCharacters(in: .whitespaces) } ?? ""
        return line.isEmpty ? nil : line
    }

    /// What the core's regex parser says, at the end of a drawing of the pattern over several lines.
    private static func regexFault(_ raw: String) -> String? {
        guard raw.contains("regex parse error") else { return nil }
        return raw.split(separator: "\n").last { $0.hasPrefix("error: ") && !$0.contains("regex parse error") }.map { String($0.dropFirst("error: ".count)) }
    }

    static func words(_ raw: String?) -> String? {
        guard !Localization.isEnglish, let raw, let line = raw.split(separator: "\n").first.map(String.init) else { return nil }
        if let fault = regexFault(raw) {
            return "正则表达式无效：" + (regexFaults.first { fault.hasPrefix($0.0) }?.1 ?? fault)
        }
        let range = NSRange(line.startIndex..., in: line)
        for (pattern, template) in known {
            guard let match = pattern.firstMatch(in: line, range: range) else { continue }
            return (1..<match.numberOfRanges).reduce(template) { text, group in
                let value = Range(match.range(at: group), in: line).map { String(line[$0]) } ?? ""
                return text.replacingOccurrences(of: "$\(group)", with: value.replacingOccurrences(of: "\\\"", with: "\""))
            }
        }
        return nil
    }

    /// Longer before shorter: the first that matches is used. `~` stands for a quoted value.
    private static let known: [(NSRegularExpression, String)] = (libraries + sentences).map { pattern, template in
        (try! NSRegularExpression(pattern: pattern.replacingOccurrences(of: "~", with: #""((?:[^"\\]|\\.)*)""#)), template)
    }

    /// Said by a library the core uses, so not found in its source.
    private static let libraries: [(String, String)] = [
        (#"Pattern must have between 5 and 7 fields"#, "计划需包含 5 到 7 段，例如 0 9 * * *"),
    ]
    private static let regexFaults: [(String, String)] = [
        ("unclosed group", "左括号“(”没有对应的右括号"),
        ("unopened group", "右括号“)”没有对应的左括号"),
        ("unclosed character class", "方括号“[”未闭合"),
        ("unclosed counted repetition", "花括号“{”未闭合"),
        ("repetition operator missing expression", "“*”、“+”、“?”或“{}”前缺少内容"),
        ("invalid repetition count range", "“{}”中的次数范围无效"),
        ("invalid character class range", "方括号中的范围起始大于结束"),
        ("incomplete escape sequence", "末尾的反斜杠后缺少字符"),
        ("unrecognized escape sequence", "反斜杠后的字符不需要或不支持转义"),
        ("look-around", "不支持前后断言（如 (?=…)、(?!…)）"),
        ("backreferences are not supported", "不支持反向引用（如 \\1）"),
    ]

    static let sentences: [(String, String)] = [
        // Rewrites and scripts
        (#"jq syntax error in ~"#, "jq 过滤器“$1”有语法错误"),
        (#"script target is loopback, link-local or reserved"#, "脚本不能访问本机、链路本地或保留地址"),
        (#"script cannot access kernel listeners"#, "脚本不能访问 Sluice 自己的监听端口"),
        (#"network access is off in this trial run"#, "未开启“允许联网”"),
        (#"HTTP request rejected by policy"#, "被规则拒绝"),
        (#"^HTTP timeout"#, "请求超时"),
        // DNS
        (#"DNS server ~ must be an IP address"#, "DNS 服务器“$1”不是有效的 IP 地址"),
        (#"unsupported DNS server ~"#, "不支持 DNS 服务器“$1”，需填写 IP 地址，或以 https://、h3://、tls://、quic:// 开头"),
        (#"encrypted-dns-server (\S+) is not"#, "加密 DNS“$1”需以 https://、tls:// 或 quic:// 开头"),
        (#"bad port in ~"#, "“$1”的端口无效"),
        (#"missing host in ~"#, "“$1”缺少主机名"),
        (#"bad address ~"#, "地址“$1”格式不正确"),
        (#"bad DNS server ~"#, "DNS 服务器“$1”格式不正确"),
        (#"bad hijack-dns entry ~"#, "DNS 劫持地址“$1”格式不正确"),
        (#"fake-ip-range prefix must be between (\S+) and (\S+)"#, "Fake IP 地址段的前缀长度需在 $1 到 $2 之间"),
        (#"invalid fake-ip-range"#, "Fake IP 地址段格式不正确，例如 198.18.0.0/15"),
        (#"no DNS server configured"#, "未配置 DNS 服务器"),
        (#"DNS rule requires a server"#, "DNS 规则缺少服务器"),
        (#"DNS rules with an explicit proxy require DoH or DoT"#, "指定代理的 DNS 规则需使用 DoH 或 DoT"),
        (#"\[DNS Rule\] requires a domain condition"#, "DNS 规则需填写域名条件或使用 FINAL"),
        (#"\[Host\] ([^:]+): expected IP addresses"#, "主机映射“$1”需填写 IP 地址或 server:<DNS>"),
        (#"\[Network DNS\] needs a condition"#, "按网络设置 DNS 需填写条件，例如 SSID:Home 或 TYPE:WIRED"),
        (#"\[Network DNS\] (\S+) lists no DNS server"#, "网络条件“$1”缺少 DNS 服务器"),
        (#"DNS fallback requires at least one server"#, "备用 DNS 至少需要一个服务器"),
        // Listening and general settings
        (#"lan-allowed-ips ~"#, "允许的局域网地址“$1”不是有效的 IP 或网段"),
        (#"lan-auth must be user:password"#, "局域网认证格式应为“用户名:密码”"),
        (#"API listen address must be"#, "控制接口地址格式应为“IP:端口”"),
        (#"bad tun-mtu"#, "MTU 需为数字"),
        (#"bad rule-set-update-interval"#, "规则集更新间隔需为数字"),
        (#"unsupported \[General\] option ~"#, "[General] 不支持设置“$1”"),
        (#"unsupported \[MITM\] option ~"#, "[MITM] 不支持设置“$1”"),
        (#"unsupported section \[([^\]]*)\]"#, "不支持配置段 [$1]"),
        (#"entry outside a section"#, "内容不在任何配置段内"),
        (#"expected `key = value`"#, "格式应为“名称 = 值”"),
        (#"invalid ipv6 value"#, "ipv6 的值无效"),
        (#"invalid dns-ipv6 value"#, "dns-ipv6 的值无效"),
        // Rules
        (#"rule needs TYPE,VALUE,POLICY"#, "规则格式应为“类型,值,策略”"),
        (#"unsupported rule type (\S+)"#, "不支持规则类型 $1"),
        (#"FINAL needs a policy"#, "最终规则缺少策略"),
        (#"bad CIDR (?:address |prefix in )?~"#, "网段“$1”格式不正确，例如 192.168.0.0/16"),
        (#"CIDR prefix too long in ~"#, "网段“$1”的前缀长度超出范围"),
        (#"bad ASN ~"#, "ASN“$1”需为数字"),
        (#"bad SRC-IP ~"#, "来源 IP“$1”格式不正确"),
        (#"empty port range ~"#, "端口范围“$1”起始大于结束"),
        (#"unknown protocol ~"#, "不支持协议“$1”，可用 TCP、UDP、HTTP、HTTPS、QUIC"),
        (#"bad (PROCESS-NAME-REGEX|PROCESS-PATH-REGEX|URL-REGEX)"#, "$1 的正则表达式无效"),
        (#"NOT takes exactly one sub-rule"#, "NOT 只能包含一条子规则"),
        (#"sub-rule ~ must be in parentheses"#, "子规则“$1”需放在括号内"),
        (#"(\S+) needs at least one sub-rule"#, "$1 至少需要一条子规则"),
        (#"(\S+) cannot be nested"#, "$1 不能作为子规则"),
        (#"(AND|OR|NOT) needs \(\("#, "$1 的格式应为 ((规则),(规则)…)"),
        (#"rule list contains no supported entries"#, "规则集中没有可用的规则"),
        (#"unknown built-in source ~"#, "没有内置规则集“$1”"),
        (#"SUBSCRIPTION-RULES needs a subscription name"#, "SUBSCRIPTION-RULES 缺少订阅名称"),
        // Policy groups
        (#"group ~ has no options"#, "策略组“$1”没有成员"),
        (#"empty group"#, "策略组没有成员"),
        (#"unsupported group type ~"#, "不支持策略组类型“$1”"),
        (#"unsupported group parameter\(s\): (.+)$"#, "策略组不支持参数 $1"),
        (#"unsupported load-balance strategy ~"#, "不支持负载均衡方式“$1”"),
        (#"group ~ refers to unknown subscription ~"#, "策略组“$1”引用了不存在的订阅“$2”"),
        (#"group ~ refers to an unknown subscription node source"#, "策略组“$1”引用了不存在的订阅节点"),
        // Nodes and subscriptions
        (#"proxy needs `type, server, port"#, "节点格式应为“类型, 服务器, 端口, …”"),
        (#"unsupported proxy type ~"#, "不支持节点类型“$1”"),
        (#"unsupported (?:proxy|\S+) parameter\(s\): (.+)$"#, "节点不支持参数 $1"),
        (#"this protocol requires TLS"#, "该协议必须启用 TLS"),
        (#"this proxy type does not support UDP"#, "该节点类型不支持 UDP"),
        (#"vless needs uuid|vmess needs username"#, "节点缺少 UUID"),
        (#"(?:ss|trojan|anytls|hysteria2) needs password"#, "节点缺少密码"),
        (#"ss needs encrypt-method"#, "节点缺少加密方式"),
        (#"unterminated quote"#, "引号没有成对"),
        (#"subscription needs policy-path"#, "订阅缺少地址"),
        (#"invalid subscription name"#, "订阅名称无效"),
        (#"duplicate subscription source ~"#, "订阅“$1”重复"),
        (#"unsupported URL scheme"#, "不支持该地址类型，需以 https://、http:// 或 file:// 开头"),
        (#"URL without host"#, "地址缺少主机名"),
        (#"resource exceeds size limit|HTTP body too large|decoded body too large"#, "文件超出大小上限"),
        (#"too many redirects"#, "重定向次数过多"),
        // Rewrites, modules, scripts
        (#"bad regex ~"#, "正则表达式“$1”无效"),
        (#"unknown URL rewrite type ~"#, "不支持重写方式“$1”"),
        (#"unknown header operation ~"#, "不支持请求头操作“$1”"),
        (#"bad header name ~"#, "请求头名称“$1”无效"),
        (#"bad header value ~"#, "请求头的值“$1”无效"),
        (#"Map Local (?:body|file) exceeds 8 MiB"#, "本地响应超过 8 MB"),
        (#"Map Local needs data"#, "本地响应缺少内容"),
        (#"this does not look like a module"#, "该文件不是模块：没有 #!name，也没有配置段"),
        (#"a module may not contain \[([^\]]*)\]"#, "模块不能包含 [$1]"),
        (#"a module may not set \[General\] (\S+)"#, "模块不能设置 [General] $1"),
        (#"rule uses ~, which this profile does not have"#, "模块的规则使用了“$1”，此配置中没有该策略"),
        (#"duplicate script name ~"#, "脚本名称“$1”重复"),
        (#"cron script needs cronexp"#, "定时脚本缺少执行时间"),
        (#"script timeout must be in"#, "脚本超时需在 0–300 秒之间"),
        (#"script max-size must be"#, "脚本处理的正文上限需在 1 字节到 16 MB 之间"),
        (#"HTTP script needs pattern"#, "HTTP 脚本缺少匹配的网址"),
        (#"unsupported script type ~"#, "不支持脚本类型“$1”"),
        // Shared shapes, last
        (#"(\S+) must be true or false"#, "$1 只能是 true 或 false"),
        (#"bad port ~"#, "端口“$1”无效"),
        (#"^(?:line \d+: )?bad ([a-z][a-z-]+) ~"#, "$1 的值“$2”无效"),
        (#"(\S+) needs a value"#, "$1 缺少值"),
    ]
}
