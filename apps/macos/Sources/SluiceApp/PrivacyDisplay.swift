import Darwin
import Foundation
import SwiftUI

/// What the person chose to keep off the screen (2026-12-13, user: “都可以加个隐藏按钮 包括账号切换的账号等等
/// 选择权交给用户”): the one owner of which sensitive kinds are hidden, and of how each is masked
/// (docs/design-system.md 6.10). Every view, menu and notification that shows an account email, an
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

        /// The kind's name (design-system.md 8: 账号 is a ChatGPT or Claude login).
        var title: String {
            switch self {
            case .account: "账号"
            case .exitIP: "出口 IP"
            case .subscription: "订阅地址"
            case .server: "节点服务器"
            }
        }
        /// What hiding it covers, and how it then reads (the settings row).
        var detail: String {
            switch self {
            case .account: "Sluice 账户与 Claude、ChatGPT 账号的邮箱，隐藏后显示为 a•••@example.com"
            case .exitIP: "公网出口 IP，隐藏后仅显示末两段"
            case .subscription: "订阅的地址与域名，隐藏后仅显示顶级域名"
            case .server: "节点的服务器地址，隐藏后仅显示最后一段与端口"
            }
        }
        var hiddenNote: String {
            switch self {
            case .account: "账号已隐藏"
            case .exitIP: "出口 IP 已隐藏"
            case .subscription: "订阅地址已隐藏"
            case .server: "节点服务器已隐藏"
            }
        }
        var showTitle: String {
            switch self {
            case .account: "显示账号"
            case .exitIP: "显示出口 IP"
            case .subscription: "显示订阅地址"
            case .server: "显示节点服务器"
            }
        }
        var hideTitle: String {
            switch self {
            case .account: "隐藏账号"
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

    /// The choice as stored now; places outside views (notifications, menus) read it when they write.
    static func current(_ defaults: UserDefaults = .standard) -> PrivacyDisplay {
        PrivacyDisplay(stored: defaults.string(forKey: key) ?? "")
    }
    static func set(_ kind: Kind, hidden: Bool, in defaults: UserDefaults = .standard) {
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
    /// A subscription's whole address.
    func subscription(_ url: String) -> String { isHidden(.subscription) ? Self.maskURL(url) : url }
    /// A subscription's host alone (the cards and the nodes page show the host); the words for a
    /// local file (“本地文件”) are no address and stay.
    func subscriptionHost(_ host: String) -> String {
        isHidden(.subscription) && (host.contains(".") || host.contains(":")) ? Self.maskHost(host) : host
    }
    /// A node's server: `host`, `host:port` or `[v6]:port`.
    func server(_ endpoint: String) -> String { isHidden(.server) ? Self.maskEndpoint(endpoint) : endpoint }

    // MARK: free text (events and notices)

    /// Free text written before the choice could apply (an event's title, reason and detail),
    /// masked when it is drawn so a toggle reaches what is already listed: emails while 账号 is
    /// hidden; IPv4 and IPv6 literals while 出口 IP is hidden, except loopback and private ranges,
    /// which are no exit address.
    static func redact(text: String, hidden: Set<Kind>) -> String {
        var out = text
        if hidden.contains(.account) { out = maskEmails(in: out) }
        if hidden.contains(.exitIP) { out = maskAddresses(in: out) { isPublic($0) ? maskIP($0) : $0 } }
        return out
    }
    func redact(_ text: String) -> String { Self.redact(text: text, hidden: hidden) }
    func redact(_ text: String?) -> String? { text.map(redact) }

    /// Whether a literal is a public address: not loopback, private (RFC 1918, IPv6 ULA),
    /// link-local, shared (100.64/10), unspecified or not an address at all.
    static func isPublic(_ text: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            let b = withUnsafeBytes(of: &v4) { Array($0) }
            switch (b[0], b[1]) {
            case (0, _), (10, _), (127, _): return false
            case (169, 254), (192, 168): return false
            case (172, 16...31), (100, 64...127): return false
            default: return true
            }
        }
        guard let groups = ipv6Groups(text), let first = UInt16(groups[0], radix: 16) else { return false }
        if groups.allSatisfy({ $0 == "0" }) || groups.dropLast().allSatisfy({ $0 == "0" }) && groups[7] == "1" { return false }
        if first & 0xFE00 == 0xFC00 || first & 0xFFC0 == 0xFE80 { return false }
        // An IPv4-mapped address is judged by its IPv4 part.
        if groups[0..<5].allSatisfy({ $0 == "0" }) && groups[5] == "ffff", let hi = UInt16(groups[6], radix: 16), let lo = UInt16(groups[7], radix: 16) {
            return isPublic("\(hi >> 8).\(hi & 0xFF).\(lo >> 8).\(lo & 0xFF)")
        }
        return true
    }

    // MARK: masks (pure)

    private static let emailPattern = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#)

    /// `alice@example.com` → `a•••@example.com`: the first character and the domain.
    static func maskEmail(_ email: String) -> String {
        guard let at = email.lastIndex(of: "@"), at > email.startIndex else { return dots }
        return String(email[email.startIndex]) + dots + email[at...]
    }
    static func maskEmails(in text: String) -> String {
        replacing(emailPattern, in: text, with: maskEmail)
    }

    /// IPv4 keeps its last two octets (`•••.•••.115.53`), IPv6 its last two groups
    /// (`•••:a1b2:c3d4`, canonical); anything else is `•••`.
    static func maskIP(_ text: String) -> String {
        let ip = text.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            let octets = ip.split(separator: ".")
            return "\(dots).\(dots).\(octets[2]).\(octets[3])"
        }
        if let groups = ipv6Groups(ip) { return "\(dots):\(groups[6]):\(groups[7])" }
        return dots
    }

    /// `https://sub.example.com/api?token=…` → `https://•••.com`: the scheme, the host masked but
    /// its last label, no path or query; a local file is `file://•••`.
    static func maskURL(_ text: String) -> String {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespaces)), let scheme = url.scheme else { return dots }
        guard let host = url.host, !host.isEmpty else { return "\(scheme)://\(dots)" }
        return "\(scheme)://\(maskHost(host))"
    }

    /// All but the last label: `hk1.example.com` → `•••.com`; an IPv4 literal `•••.251`, an IPv6
    /// literal `•••:c3d4`; a single label `•••`.
    static func maskHost(_ text: String) -> String {
        let host = text.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        if let groups = ipv6Groups(host) { return "\(dots):\(groups[7])" }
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

    /// Every address in a list (“1.2.3.4, 2001:db8::1”) through `mask`, separators kept.
    static func maskAddresses(in text: String, _ mask: (String) -> String) -> String {
        replacing(addressPattern, in: text, with: mask)
    }
    private static let addressPattern = try! NSRegularExpression(pattern: #"(?:\d{1,3}\.){3}\d{1,3}|[0-9A-Fa-f]{0,4}(?::[0-9A-Fa-f]{0,4}){2,7}"#)

    /// The eight groups of an IPv6 address, lowercase without leading zeros; nil for anything else.
    private static func ipv6Groups(_ text: String) -> [String]? {
        var address = in6_addr()
        let plain = text.split(separator: "%").first.map(String.init) ?? text
        guard plain.contains(":"), inet_pton(AF_INET6, plain, &address) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &address) { Array($0) }
        return stride(from: 0, to: 16, by: 2).map { String(UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]), radix: 16) }
    }

    private static func replacing(_ regex: NSRegularExpression, in text: String, with mask: (String) -> String) -> String {
        var out = "", cursor = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            let token = String(text[range])
            // A time (“12:30:05”) or a lone run of colons is not an address.
            if token.contains(":") && ipv6Groups(token) == nil { continue }
            out += text[cursor..<range.lowerBound] + mask(token)
            cursor = range.upperBound
        }
        return out + text[cursor...]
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
/// neutral ink (design-system.md 6.1).
struct PrivacyEyeButton: View {
    let kind: PrivacyDisplay.Kind
    @PrivacySetting private var privacy

    var body: some View {
        let hidden = privacy.isHidden(kind)
        Button { $privacy.set(kind, !hidden) } label: {
            Image(systemName: hidden ? "eye.slash" : "eye").foregroundStyle(DS.ink2)
        }
        .buttonStyle(.borderless)
        .actionHelp(hidden ? kind.showTitle : kind.hideTitle, detail: "与设置中的“隐私”同步，影响所有页面、菜单和通知")
    }
}

/// 设置 › 隐私: one switch per kind, on = hidden.
struct PrivacySettingsGroup: View {
    @PrivacySetting private var privacy

    var body: some View {
        Section {
            ForEach(PrivacyDisplay.Kind.allCases) { kind in
                SettingsRow(title: L(kind.hideTitle), detail: L(kind.detail)) {
                    Toggle(L(kind.hideTitle), isOn: $privacy.binding(kind)).labelsHidden().toggleStyle(.switch)
                }
            }
        } footer: {
            Text("页面旁的眼睛按钮与此处同步。隐藏后不在悬停时显示全文，拷贝按钮不可用；事件列表随开关即时遮盖，已送达的系统通知不变；诊断导出另行脱敏，不受此设置影响")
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

/// An account note in the rename sheet (“修改账号备注”). While 账号 is hidden a note that holds an
/// email would show it in the field: the field starts empty with the masked note as its prompt,
/// and saving it empty keeps the old note, so a mask is never saved by accident. Any other note
/// prefills as before.
struct AccountNoteDraft: Equatable {
    /// What the field starts with.
    let text: String
    /// The masked old note as the field's prompt; nil when the note prefills.
    let placeholder: String?
    let original: String

    init(note: String, privacy: PrivacyDisplay) {
        original = note
        let masked = privacy.account(note)
        if masked != note {
            text = ""; placeholder = masked
        } else {
            text = note; placeholder = nil
        }
    }

    /// The field's prompt: the masked note, or the usual example.
    var prompt: String { placeholder ?? "例如 工作" }
    /// Whether saving an empty field is allowed (it keeps the old note).
    var keepsOnEmpty: Bool { placeholder != nil }

    /// What saving writes for the typed text: trimmed; an empty field over a masked note keeps it.
    func saved(_ typed: String) -> String {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty && keepsOnEmpty ? original : name
    }
}
