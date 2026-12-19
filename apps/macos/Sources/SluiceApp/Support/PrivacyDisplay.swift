import Darwin
import Foundation
import SwiftUI

/// What the person chose to keep off the screen (2026-12-13, user: “都可以加个隐藏按钮 包括账号切换的账号等等
/// 选择权交给用户”): the one owner of which sensitive kinds are hidden, and of how each is masked. Every view, menu and notification that shows an account email, an
/// exit IP, a subscription address or a node server writes it through here; the eye buttons and
/// the settings' 隐私 group write the same stored set. Nothing hidden by default.
///
/// Masks are partial and stable (the same input always reads the same), so the person can still
/// tell entries apart. Hover never reveals more. Copying follows one rule: a copy control of a
/// hidden kind is disabled and says the kind is hidden; a copied summary carries the mask.
/// The diagnostics export keeps its own redaction and does not read this.
struct PrivacyDisplay: Equatable, Sendable {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case account, exitIP = "exit-ip", subscription, server
        var id: String { rawValue }

        /// What hiding it covers, and how it then reads (the settings row). The first kind is
        /// emails, the Sluice account's (账户) and the ChatGPT and Claude logins' (账号) alike;
        /// two that still read the same are told apart by their notes.
        var detail: String {
            switch self {
            case .account: "Sluice 账户与 Claude、ChatGPT 账号的邮箱，隐藏后显示为 a•••z@•••.com；读起来相同的账号以备注区分"
            case .exitIP: "公网出口 IP，隐藏后仅显示最后一段"
            case .subscription: "订阅的地址与域名，隐藏后仅显示顶级域名"
            case .server: "节点的服务器地址，隐藏后仅显示最后一段与端口"
            }
        }
        var hiddenNote: String {
            switch self {
            case .account: "邮箱已隐藏"
            case .exitIP: "出口 IP 已隐藏"
            case .subscription: "订阅地址已隐藏"
            case .server: "节点服务器已隐藏"
            }
        }
        var showTitle: String {
            switch self {
            case .account: "显示邮箱"
            case .exitIP: "显示出口 IP"
            case .subscription: "显示订阅地址"
            case .server: "显示节点服务器"
            }
        }
        var hideTitle: String {
            switch self {
            case .account: "隐藏邮箱"
            case .exitIP: "隐藏出口 IP"
            case .subscription: "隐藏订阅地址"
            case .server: "隐藏节点服务器"
            }
        }
    }

    /// The hidden kinds, one stored string (`UserDefaults`, as the app's other settings).
    static let key = "privacy.hidden"
    static let dots = "•••"

    private(set) var hidden: Set<Kind>

    init(hidden: Set<Kind> = []) { self.hidden = hidden }
    init(stored: String) {
        hidden = Set(stored.split(separator: ",").compactMap { Kind(rawValue: String($0)) })
    }
    var stored: String { Kind.allCases.filter(hidden.contains).map(\.rawValue).joined(separator: ",") }

    /// The app's store (`core.preferences`, the windows' `defaultAppStorage`), set by the app's
    /// `Core`; a test's own `Core` leaves it alone.
    nonisolated(unsafe) static var store: UserDefaults = .standard
    /// The choice as stored now in the app's store; places outside views read it when they write.
    static func current() -> PrivacyDisplay { current(store) }
    /// The choice as stored in `defaults` (a watcher or a test with its own store).
    static func current(_ defaults: UserDefaults) -> PrivacyDisplay {
        PrivacyDisplay(stored: defaults.string(forKey: key) ?? "")
    }
    static func set(_ kind: Kind, hidden: Bool, in defaults: UserDefaults) {
        var display = current(defaults)
        display.setHidden(kind, hidden)
        defaults.set(display.stored, forKey: key)
    }
    mutating func setHidden(_ kind: Kind, _ on: Bool) {
        if on { hidden.insert(kind) } else { hidden.remove(kind) }
    }

    func isHidden(_ kind: Kind) -> Bool { hidden.contains(kind) }

    // MARK: what a view shows

    /// An account's name as shown: every email in it masked; a note the person wrote stays, so
    /// accounts can still be told apart and switched.
    func account(_ text: String) -> String { isHidden(.account) ? Self.maskEmails(in: text) : text }
    /// A public exit address, or several joined by any separator.
    func exitIP(_ text: String) -> String { isHidden(.exitIP) ? Self.maskAddresses(in: text, Self.maskIP) : text }
    /// An allowed exit as the guard lists it: a single address (`/32`, `/128`, what the exit
    /// finder adds) is an exit IP and masked; a wider range is the person's setting and shown.
    func exitRange(_ range: String) -> String {
        guard isHidden(.exitIP) else { return range }
        let parts = range.split(separator: "/", maxSplits: 1).map(String.init)
        let single = parts.count == 1 || parts[1] == "32" || parts[1] == "128"
        guard single, Self.isAddress(parts[0]) else { return range }
        return Self.maskIP(parts[0]) + (parts.count > 1 ? "/" + parts[1] : "")
    }
    /// A subscription's whole address.
    func subscription(_ url: String) -> String { isHidden(.subscription) ? Self.maskURL(url) : url }
    /// A subscription's host alone (the cards and the nodes page show the host); the words for a
    /// local file (“本地文件”) are no address and stay.
    func subscriptionHost(_ host: String) -> String {
        guard isHidden(.subscription), host.contains(".") || host.contains(":") else { return host }
        // An address as host keeps nothing (`maskURL`'s shape): its last octet is no domain
        // (VM round 17 read “订阅 · •••.1”).
        return Self.isAddress(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) ? Self.dots : Self.maskHost(host)
    }
    /// A subscription's name: one that is its address's host (older subscriptions were named
    /// after it) reads as the host does.
    func subscriptionName(_ name: String, url: String) -> String {
        guard let host = URL(string: url)?.host, !host.isEmpty, name == host else { return name }
        return subscriptionHost(name)
    }
    /// A node's server: `host`, `host:port` or `[v6]:port`.
    func server(_ endpoint: String) -> String { isHidden(.server) ? Self.maskEndpoint(endpoint) : endpoint }

    // MARK: free text (events, notices, raw errors, logs)

    /// Free text the core or an earlier moment wrote (an event, a raw error, a log line), masked
    /// when it is drawn, copied or put in a tooltip, so a toggle reaches what is already listed:
    /// - 邮箱: every email;
    /// - 节点服务器: every `host:port` and `[v6]:port`, and every bare mention of a known node
    ///   server (`KnownServers`, from the catalog), since the core writes them into its errors
    ///   (“connect to hk1.example.com:443”);
    /// - 出口 IP: every public IPv4 and IPv6 literal; loopback, private, link-local, shared,
    ///   documentation, benchmarking, multicast and reserved ranges are no exit and stay.
    static func redact(text: String, hidden: Set<Kind>, servers: KnownServers.Known = KnownServers.current) -> String {
        var out = text
        if hidden.contains(.account) { out = maskEmails(in: out) }
        if hidden.contains(.subscription) { out = maskSubscriptions(in: out, known: servers) }
        if hidden.contains(.server) { out = maskServers(in: out, known: servers) }
        if hidden.contains(.exitIP) { out = maskAddresses(in: out) { isPublic($0) ? maskIP($0) : $0 } }
        return out
    }
    func redact(_ text: String) -> String { Self.redact(text: text, hidden: hidden) }
    func redact(_ text: String?) -> String? { text.map(redact) }

    /// Whether a literal is a public address. Not public: 0/8, 10/8, 100.64/10, 127/8,
    /// 169.254/16, 172.16/12, 192.0.0/24, 192.0.2/24, 192.168/16, 198.18/15, 198.51.100/24,
    /// 203.0.113/24, 224/4 and 240/4 (broadcast included); ::, ::1, fc00::/7, fe80::/10, ff00::/8,
    /// 2001:db8::/32; an IPv4-mapped or NAT64 address by its IPv4 part.
    static func isPublic(_ text: String) -> Bool {
        if let b = ipv4Bytes(text) {
            switch (b[0], b[1], b[2]) {
            case (0, _, _), (10, _, _), (127, _, _), (224...255, _, _): return false
            case (169, 254, _), (192, 168, _), (172, 16...31, _), (100, 64...127, _), (198, 18...19, _): return false
            case (192, 0, 0), (192, 0, 2), (198, 51, 100), (203, 0, 113): return false
            default: return true
            }
        }
        guard let groups = ipv6Groups(text) else { return false }
        if let v4 = embeddedIPv4(groups) { return isPublic(v4) }
        let first = UInt16(groups[0], radix: 16) ?? 0
        if groups.allSatisfy({ $0 == "0" }) || groups.dropLast().allSatisfy({ $0 == "0" }) && groups[7] == "1" { return false }
        if first & 0xFE00 == 0xFC00 || first & 0xFFC0 == 0xFE80 || first & 0xFF00 == 0xFF00 { return false }
        if groups[0] == "2001" && groups[1] == "db8" { return false }
        return true
    }

    // MARK: masks (pure)

    private static let emailPattern = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#)

    /// `alice.z@mail.example.com` → `a•••z@•••.com`: the local part's first and last character,
    /// the domain's last label; a one-character local part keeps that one.
    static func maskEmail(_ email: String) -> String {
        guard let at = email.lastIndex(of: "@"), at > email.startIndex else { return dots }
        let local = email[..<at], domain = email[email.index(after: at)...]
        let ends = local.count > 1 ? String(local.first!) + dots + String(local.last!) : String(local) + dots
        return ends + "@" + maskHost(String(domain))
    }
    static func maskEmails(in text: String) -> String {
        replacing(emailPattern, in: text, with: maskEmail)
    }

    /// IPv4 keeps its last octet (`•••.•••.•••.53`), IPv6 its last group (`•••:c3d4`,
    /// canonical); an IPv4-mapped or NAT64 address reads as its IPv4; anything else is `•••`.
    static func maskIP(_ text: String) -> String {
        let ip = text.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        if let b = ipv4Bytes(ip) { return "\(dots).\(dots).\(dots).\(b[3])" }
        if let groups = ipv6Groups(ip) {
            if let v4 = embeddedIPv4(groups) { return maskIP(v4) }
            return "\(dots):\(groups[7])"
        }
        return dots
    }

    /// `https://sub.example.com/api?token=…` → `https://•••.com`: the scheme, the host masked but
    /// its last label, no path or query; a local file is `file://•••`.
    static func maskURL(_ text: String) -> String {
        // The core's own redaction (`/[REDACTED]`) is no valid URL path: the host is what counts.
        let plain = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "[REDACTED]", with: "x")
        guard let url = URL(string: plain), let scheme = url.scheme else { return dots }
        guard let host = url.host, !host.isEmpty, !isAddress(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) else { return "\(scheme)://\(dots)" }
        return "\(scheme)://\(maskHost(host))"
    }

    /// All but the last label: `hk1.example.com` → `•••.com`; an address literal as `maskIP`;
    /// a single label `•••`.
    static func maskHost(_ text: String) -> String {
        let host = text.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        if isAddress(host) { return maskIP(host) }
        let labels = host.split(separator: ".", omittingEmptySubsequences: true)
        guard labels.count > 1, let last = labels.last else { return dots }
        return "\(dots).\(last)"
    }

    /// `host:port` keeps its port; `[v6]:port` keeps its brackets.
    static func maskEndpoint(_ text: String) -> String {
        let endpoint = text.trimmingCharacters(in: .whitespaces)
        if endpoint.hasPrefix("["), let close = endpoint.firstIndex(of: "]") {
            let rest = endpoint[endpoint.index(after: close)...]
            return "[" + maskHost(String(endpoint[endpoint.index(after: endpoint.startIndex)..<close])) + "]" + rest
        }
        if ipv6Groups(endpoint) != nil { return maskHost(endpoint) }
        if let colon = endpoint.lastIndex(of: ":"), Int(endpoint[endpoint.index(after: colon)...]) != nil {
            return maskHost(String(endpoint[..<colon])) + endpoint[colon...]
        }
        return maskHost(endpoint)
    }

    /// Every address in a text (“1.2.3.4, 2001:db8::1”) through `mask`, the rest kept. An
    /// address stands alone: not inside a longer number or word (“1234.5.6.7”, “v1.2.3.4a”),
    /// an IPv4 may carry a `:port`, an IPv6 needs two non-empty groups (“std::io::Error” is none).
    static func maskAddresses(in text: String, _ mask: (String) -> String) -> String {
        replacing(addressPattern, in: text) { token in
            guard isAddress(token) else { return nil }
            if token.contains(":"), token.split(separator: ":", omittingEmptySubsequences: true).count < 2 { return nil }
            return mask(token)
        }
    }
    private static let addressPattern = try! NSRegularExpression(pattern:
        #"(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?!\w|\.\d|:(?!\d{1,5}(?!\w|[.:]\w)))"# + "|" +
        #"(?<![\w.:])[0-9A-Fa-f]{0,4}(?::[0-9A-Fa-f]{0,4}){2,7}(?:(?<=:)(?:\d{1,3}\.){3}\d{1,3})?(?![\w:]|\.\d)"#)

    /// The profile's subscription addresses as the core writes them in its logs and errors
    /// (VM round 18: “1 nodes from http://127.0.0.1:8096/mid.txt”, “download
    /// http://127.0.0.1:1/[REDACTED]”): every URL whose host and port are a subscription's, its
    /// path redacted or not, reads as the card does (`maskURL`); a bare `host:port` of one reads
    /// as its host does (`subscriptionHost`). Another URL on the same host but another port
    /// (the core's own API on 127.0.0.1) is no subscription and stays.
    static func maskSubscriptions(in text: String, known: KnownServers.Known) -> String {
        guard !known.subscriptions.isEmpty else { return text }
        var out = replacing(urlPattern, in: text) { token in
            known.subscriptions.contains(KnownServers.authority(of: token) ?? "") ? maskURL(token) : nil
        }
        out = replacing(endpointPattern, in: out) { token in
            guard known.subscriptions.contains(KnownServers.normalized(token)) else { return nil }
            let host = token.hasPrefix("[") ? String(token.dropFirst().prefix { $0 != "]" }) : String(token[..<(token.lastIndex(of: ":") ?? token.endIndex)])
            return isAddress(host) ? dots : maskHost(host)
        }
        return out
    }
    /// A URL in prose, without the punctuation that ends a sentence or a log field after it.
    private static let urlPattern = try! NSRegularExpression(pattern: #"\bhttps?://(?:[^\s"'<>(){}\[\]，。、；]|\[REDACTED\])*(?:[^\s"'<>(){}\[\]，。、；.,:;!?]|\[REDACTED\])"#)

    /// `host:port`, `[v6]:port` and the known servers' bare hosts, masked. A node server is
    /// sensitive wherever it lives (VM round 17: a SOCKS node on `127.0.0.1:1088` and one on
    /// `203.0.113.20:1080` stayed in the logs while the nodes table masked them): a known
    /// server's endpoint is masked whatever its address; any other loopback or private
    /// endpoint (the core's own listeners) is no node server and stays.
    static func maskServers(in text: String, known: KnownServers.Known) -> String {
        var out = replacing(endpointPattern, in: text) { token in
            let host = token.hasPrefix("[") ? String(token.dropFirst().prefix { $0 != "]" }) : String(token[..<(token.lastIndex(of: ":") ?? token.endIndex)])
            let local = host.lowercased() == "localhost" || isAddress(host) && !isPublic(host)
            if local && !known.endpoints.contains(KnownServers.normalized(token)) { return nil }
            return maskEndpoint(token)
        }
        // Bare mentions (“resolve hk1.example.com”): every known host but a loopback one, whose
        // bare address is as often the core's own listener.
        for host in known.hosts where out.contains(host) {
            let pattern = try? NSRegularExpression(pattern: "(?<![\\w.-])" + NSRegularExpression.escapedPattern(for: host) + "(?![\\w-]|\\.\\w)")
            if let pattern { out = replacing(pattern, in: out) { maskHost($0) } }
        }
        return out
    }
    private static let endpointPattern = try! NSRegularExpression(pattern:
        #"\[[0-9A-Fa-f:.]+\]:\d{1,5}(?![\w.])"# + "|" +
        #"(?<![\w.@-])(?:(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}|(?:\d{1,3}\.){3}\d{1,3}):\d{1,5}(?![\w]|[.:]\w)"#)

    static func isAddress(_ text: String) -> Bool { ipv4Bytes(text) != nil || ipv6Groups(text) != nil }

    private static func ipv4Bytes(_ text: String) -> [UInt8]? {
        var v4 = in_addr()
        guard inet_pton(AF_INET, text, &v4) == 1 else { return nil }
        return withUnsafeBytes(of: &v4) { Array($0) }
    }

    /// The eight groups of an IPv6 address, lowercase without leading zeros; nil for anything else.
    private static func ipv6Groups(_ text: String) -> [String]? {
        var address = in6_addr()
        let plain = text.split(separator: "%").first.map(String.init) ?? text
        guard plain.contains(":"), inet_pton(AF_INET6, plain, &address) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &address) { Array($0) }
        return stride(from: 0, to: 16, by: 2).map { String(UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]), radix: 16) }
    }

    /// The IPv4 inside an IPv4-mapped (`::ffff:0:0/96`) or NAT64 (`64:ff9b::/96`) address.
    private static func embeddedIPv4(_ groups: [String]) -> String? {
        let mapped = groups[0..<5].allSatisfy { $0 == "0" } && groups[5] == "ffff"
        let nat64 = groups[0] == "64" && groups[1] == "ff9b" && groups[2..<6].allSatisfy { $0 == "0" }
        guard mapped || nat64, let hi = UInt16(groups[6], radix: 16), let lo = UInt16(groups[7], radix: 16) else { return nil }
        return "\(hi >> 8).\(hi & 0xFF).\(lo >> 8).\(lo & 0xFF)"
    }

    /// Each match through `mask`; nil keeps the match as it is.
    private static func replacing(_ regex: NSRegularExpression, in text: String, with mask: (String) -> String?) -> String {
        var out = "", cursor = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), let masked = mask(String(text[range])) else { continue }
            out += text[cursor..<range.lowerBound] + masked
            cursor = range.upperBound
        }
        return out + text[cursor...]
    }
}

/// The node servers the catalog knows, by host, for `PrivacyDisplay.redact`: a raw error names
/// a server alone (“lookup hk1.example.com”) as often as with its port. Set by `Core` with the
/// node records; read from any thread.
enum KnownServers {
    /// The catalog's servers: their endpoints exactly (`host:port`, `[v6]:port`), and the hosts
    /// a bare mention is masked by, longest first so a host is masked before a shorter one
    /// inside it.
    struct Known: Equatable, Sendable {
        var hosts: [String] = []
        var endpoints: Set<String> = []
        /// The subscriptions' `host:port` (the scheme's port when the address names none).
        var subscriptions: Set<String> = []
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var known = Known()

    static var current: Known { lock.withLock { known } }

    static func set(_ endpoints: [String]) {
        let fresh = of(endpoints)
        lock.withLock { known.hosts = fresh.hosts; known.endpoints = fresh.endpoints }
    }

    /// The profile's subscription addresses (`Core.subscriptions`), for `maskSubscriptions`.
    static func setSubscriptions(_ urls: [String]) {
        let found = Set(urls.compactMap(authority))
        lock.withLock { known.subscriptions = found }
    }

    /// A URL's `host:port`, lowercased, with the scheme's port when it names none; nil for a
    /// local file or a template (`sluice:`).
    static func authority(of url: String) -> String? {
        guard let parts = URLComponents(string: url.replacingOccurrences(of: "[REDACTED]", with: "x")), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = parts.host, !host.isEmpty else { return nil }
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        return normalized(host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)")
    }

    /// Every server counts, loopback and private ones included: a node server is sensitive
    /// wherever it lives. Only a loopback host is left out of the bare mentions (its endpoint
    /// still counts), and so is `localhost`.
    static func of(_ endpoints: [String]) -> Known {
        var hosts = Set<String>(), exact = Set<String>()
        for endpoint in endpoints {
            var host = endpoint
            if host.hasPrefix("["), let close = host.firstIndex(of: "]") { host = String(host[host.index(after: host.startIndex)..<close]) }
            else if let colon = host.lastIndex(of: ":"), !PrivacyDisplay.isAddress(host) { host = String(host[..<colon]) }
            guard !host.isEmpty, host.lowercased() != "localhost" else { continue }
            if host != endpoint { exact.insert(normalized(endpoint)) }
            if host.count > 3, !loopback(host) { hosts.insert(host) }
        }
        return Known(hosts: hosts.sorted { $0.count > $1.count }, endpoints: exact)
    }

    /// One spelling of an endpoint for comparing: lowercase.
    static func normalized(_ endpoint: String) -> String { endpoint.lowercased() }

    private static func loopback(_ host: String) -> Bool {
        host.hasPrefix("127.") && PrivacyDisplay.isAddress(host) || host == "::1"
    }
}

/// The owner as a view reads it: the stored choice, redrawn when either control changes it.
@propertyWrapper struct PrivacySetting: DynamicProperty {
    @AppStorage(PrivacyDisplay.key) private var stored = ""
    init() {}
    var wrappedValue: PrivacyDisplay { PrivacyDisplay(stored: stored) }
    var projectedValue: PrivacySetting { self }

    /// Hidden or shown, as a switch binds it.
    func binding(_ kind: PrivacyDisplay.Kind) -> Binding<Bool> {
        Binding(get: { PrivacyDisplay(stored: stored).isHidden(kind) }, set: { set(kind, $0) })
    }
    func set(_ kind: PrivacyDisplay.Kind, _ hidden: Bool) {
        var display = PrivacyDisplay(stored: stored)
        display.setHidden(kind, hidden)
        stored = display.stored
    }
}

/// The eye beside a header or row that shows a kind: shows or hides that kind everywhere (the
/// same choice as 设置 › 隐私). A symbol-only control, so the system's borderless button in
/// neutral ink.
struct PrivacyEyeButton: View {
    let kind: PrivacyDisplay.Kind
    @PrivacySetting private var privacy

    var body: some View {
        let hidden = privacy.isHidden(kind)
        Button { $privacy.set(kind, !hidden) } label: {
            Image(systemName: hidden ? "eye.slash" : "eye").foregroundStyle(DS.ink2)
        }
        .modifier(BandOrBorderless())
        .actionHelp(hidden ? kind.showTitle : kind.hideTitle, detail: "与设置中的“隐私”同步，作用于页面、菜单、事件与日志；已送达的系统通知、配置文本编辑器与诊断导出按各自规则处理")
    }
}

/// The eye as a menu item, where a button cannot go (a system table's column title): the same
/// symbol and words as `PrivacyEyeButton`.
struct PrivacyEyeMenuItem: View {
    let kind: PrivacyDisplay.Kind
    @PrivacySetting private var privacy

    var body: some View {
        let hidden = privacy.isHidden(kind)
        Button { $privacy.set(kind, !hidden) } label: {
            Label(L(hidden ? kind.showTitle : kind.hideTitle), systemImage: hidden ? "eye.slash" : "eye")
        }
    }
}

/// The one hidden-copy look: a copy control of a kind that may be hidden is disabled while it
/// is, with a visible note beside it saying so (a tooltip on a disabled control may never show).
struct PrivacyCopyControl<Label: View>: View {
    let kind: PrivacyDisplay.Kind
    let value: String
    @ViewBuilder var label: Label
    @PrivacySetting private var privacy
    /// Copied a moment ago: the label turns into a tick, so the click is seen to have worked
    /// (user 12-19: “IP旁边的按钮不能用”: it copied, and said nothing).
    @State private var copied = false

    var body: some View {
        let hidden = privacy.isHidden(kind)
        HStack(spacing: 4) {
            Button {
                copyText(value)
                withAnimation(.easeOut(duration: 0.15)) { copied = true }
            } label: {
                if copied { Image(systemName: "checkmark").font(DS.footnote.weight(.semibold)).foregroundStyle(Verdict.ok.color) } else { label }
            }
            .disabled(hidden)
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.5))
                withAnimation(.easeOut(duration: 0.15)) { copied = false }
            }
            if hidden { Text(L(kind.hiddenNote)).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).fixedSize() }
        }
    }
}

/// 设置 › 隐私: one switch per kind, on = hidden.
struct PrivacySettingsGroup: View {
    @PrivacySetting private var privacy

    var body: some View {
        Section {
            ForEach(PrivacyDisplay.Kind.allCases) { kind in
                SettingsRow(title: L(kind.hideTitle), detail: L(kind.detail)) {
                    Toggle(L(kind.hideTitle), isOn: $privacy.binding(kind)).labelsHidden().sluiceSwitch()
                }
            }
        } footer: {
            Text("页面旁的眼睛按钮与此处同步。隐藏后不在悬停时显示全文，拷贝按钮不可用；事件列表与日志随开关即时遮盖。已送达的系统通知不变；配置文本编辑器显示原文，以便编辑；诊断导出另行脱敏，不受此设置影响")
        }
    }
}

extension CommandSet {
    /// 拷贝订阅地址, off while 订阅地址 is hidden (the one copy rule, `PrivacyDisplay`).
    mutating func copyAddress(_ url: String, _ privacy: PrivacyDisplay) {
        if privacy.isHidden(.subscription) { set(.copyAddress, enabled: false, title: L("拷贝订阅地址（订阅地址已隐藏）")) {} }
        else { set(.copyAddress) { copyText(url) } }
    }
    /// 拷贝服务器, off while 节点服务器 is hidden.
    mutating func copyServer(_ endpoint: String, _ privacy: PrivacyDisplay) {
        if privacy.isHidden(.server) { set(.copyServer, enabled: false, title: L("拷贝服务器（节点服务器已隐藏）")) {} }
        else { set(.copyServer) { copyText(endpoint) } }
    }
}

/// An account note in the rename sheet (“修改账号备注”). While 邮箱 is hidden a note that holds an
/// email would show it in the field: the field starts empty with the masked note as its prompt,
/// and saving it empty keeps the note, so a mask is never saved by accident; 清除备注 is its own
/// action. The choice is read again when the sheet is drawn and saved (it can change while the
/// sheet is open). Any other note prefills as before.
struct AccountNoteDraft: Equatable {
    let original: String
    /// Started empty over a note that holds an email.
    let blanked: Bool

    init(note: String, privacy: PrivacyDisplay) {
        original = note
        blanked = privacy.account(note) != note
    }

    /// What the field starts with.
    var text: String { blanked ? "" : original }
    /// The field's prompt: the note as shown now, or the usual example.
    func prompt(_ privacy: PrivacyDisplay) -> String { blanked ? privacy.account(original) : "例如 工作" }
    /// Whether saving an empty field is allowed (it keeps the note).
    var keepsOnEmpty: Bool { blanked }

    /// What saving writes for the typed text: trimmed; an empty field keeps a note that holds an
    /// email while emails are hidden, or when the field started empty over it.
    func saved(_ typed: String, privacy: PrivacyDisplay) -> String {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.isEmpty else { return name }
        return blanked || privacy.account(original) != original ? original : ""
    }
}
