import AppKit
import Security
import SwiftUI

/// The `[MITM]` section as the dashboard edits it: whether decryption is on, which hosts
/// it covers, and whether plain HTTP is recorded. Other keys and lines are kept as they are.
struct MitmSettings: Equatable {
    var enabled = true
    var httpCapture = false
    var hostnames: [String] = []
    /// The profile names its own CA (`ca-p12`, or `ca-cert` with `ca-key`).
    var customCA = false

    init(_ text: String) {
        for (key, value) in Self.entries(in: text) {
            switch key {
            case "enable": enabled = Self.flag(value)
            case "http-capture": httpCapture = Self.flag(value)
            case "hostname": hostnames = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            case "ca-p12", "ca-cert": customCA = true
            default: break
            }
        }
    }

    /// Whether decryption actually runs: on, with at least one host.
    var active: Bool { enabled && !hostnames.isEmpty }

    /// `text` with this section's three keys rewritten in place, or added to a new or
    /// existing `[MITM]` section; nothing else changes.
    func applied(to text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        // One line per edited key: the reader takes the last occurrence, so a later duplicate
        // (in this or another [MITM] section) would silently override the edit. Keep the first.
        let edited: Set<String> = ["hostname", "enable", "http-capture"]
        // (Only the first [MITM] section is written below, so occurrences in later ones go.)
        var seen: Set<String> = []
        var mitmSections = 0, inMITM = false
        lines = lines.filter { line in
            if let section = Self.section(of: line) {
                inMITM = section == "mitm"
                if inMITM { mitmSections += 1 }
                return true
            }
            guard inMITM, let key = Self.key(of: line), edited.contains(key) else { return true }
            return mitmSections == 1 && seen.insert(key).inserted
        }
        let values: [(String, String)] = [("hostname", hostnames.joined(separator: ", ")),
                                          ("enable", enabled ? "true" : "false"),
                                          ("http-capture", httpCapture ? "true" : "false")]
        guard let header = lines.firstIndex(where: { Self.section(of: $0) == "mitm" }) else {
            if lines.last?.isEmpty == false { lines.append("") }
            lines.append("[MITM]")
            for (key, value) in values where !(key == "hostname" && value.isEmpty) { lines.append("\(key) = \(value)") }
            lines.append("")
            return lines.joined(separator: "\n")
        }
        var end = lines.count
        for i in (header + 1)..<lines.count where Self.section(of: lines[i]) != nil { end = i; break }
        for (key, value) in values {
            if let i = (header + 1..<end).first(where: { Self.key(of: lines[$0]) == key }) {
                lines[i] = "\(key) = \(value)"
            } else if !(key == "hostname" && value.isEmpty) {
                // After the section's last entry, before any blank lines that separate it.
                var at = end
                while at > header + 1, lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty { at -= 1 }
                lines.insert("\(key) = \(value)", at: at)
                end += 1
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Whether the list already decrypts `host`: an exact entry or a matching `*` glob,
    /// and no `-host` exclusion.
    func covers(_ host: String) -> Bool {
        let host = host.lowercased()
        if hostnames.contains(where: { $0.hasPrefix("-") && Self.glob(String($0.dropFirst()), host) }) { return false }
        return hostnames.contains { !$0.hasPrefix("-") && Self.glob($0, host) }
    }

    /// Adds `host` (idempotent; an excluded `-host` entry is removed first). Adding a broad
    /// wildcard also writes the common API exclusions, as visible entries.
    mutating func include(_ host: String) {
        let host = host.lowercased()
        let before = hostnames
        hostnames.removeAll { $0.lowercased() == "-" + host }
        if !hostnames.contains(where: { $0.lowercased() == host }) { hostnames.append(host) }
        excludeCommonAPIs(ifBroadenedFrom: before)
    }

    /// Exclusions written in front of a broad wildcard (`*`, `*.com`): API endpoints of
    /// command-line tools and package managers. Node, Python, Go, Rust and git check their
    /// own root lists, not the keychain, so a trusted Sluice CA still breaks them
    /// (e.g. Claude Code's `SELF_SIGNED_CERT_IN_CHAIN`). They are ordinary `-` entries the
    /// user can see and delete; nothing in the core skips them on its own.
    static let commonAPIExclusions = [
        // AI services and coding tools
        "-*.anthropic.com", "-claude.ai", "-*.claude.ai", "-*.claude.com",
        "-*.openai.com", "-chatgpt.com", "-*.chatgpt.com", "-generativelanguage.googleapis.com",
        "-api.x.ai", "-api.mistral.ai", "-api.deepseek.com", "-openrouter.ai",
        "-*.cursor.sh", "-*.githubcopilot.com",
        // Code hosting and package registries
        "-github.com", "-*.github.com", "-*.githubusercontent.com",
        "-registry.npmjs.org", "-registry.yarnpkg.com", "-pypi.org", "-files.pythonhosted.org",
        "-crates.io", "-*.crates.io", "-proxy.golang.org", "-sum.golang.org", "-*.docker.io"
    ]

    /// Whether `pattern` decrypts every host of a top-level domain or more: `*`, `*.com`.
    static func isBroad(_ pattern: String) -> Bool {
        guard !pattern.hasPrefix("-") else { return false }
        let host = pattern.split(separator: ":").first.map(String.init) ?? pattern
        guard host.contains("*") else { return false }
        return !host.drop(while: { $0 == "*" || $0 == "." }).contains(".")
    }

    /// When the list gained its first broad wildcard since `old`, puts the common API
    /// exclusions in front of it: those not already listed, and not ones that would block
    /// a host the list names on its own (`api.openai.com` keeps `-*.openai.com` out).
    mutating func excludeCommonAPIs(ifBroadenedFrom old: [String]) {
        guard !old.contains(where: Self.isBroad), hostnames.contains(where: Self.isBroad) else { return }
        let named = hostnames.filter { !$0.hasPrefix("-") && !Self.isBroad($0) }
            .map { ($0.split(separator: ":").first.map(String.init) ?? $0).lowercased() }
        let listed = Set(hostnames.map { $0.lowercased() })
        let added = Self.commonAPIExclusions.filter { entry in
            !listed.contains(entry) && !named.contains { Self.glob(String(entry.dropFirst()), $0) || Self.glob($0, String(entry.dropFirst())) }
        }
        hostnames.insert(contentsOf: added, at: 0)
    }

    /// The common API exclusions present in the list.
    var listedAPIExclusions: [String] {
        let common = Set(Self.commonAPIExclusions)
        return hostnames.filter { common.contains($0.lowercased()) }
    }

    /// Case-insensitive `*`/`?` glob on the host part of `pattern` (any `:port` dropped).
    private static func glob(_ pattern: String, _ host: String) -> Bool {
        let pattern = pattern.lowercased().split(separator: ":").first.map(String.init) ?? ""
        return NSPredicate(format: "SELF LIKE %@", pattern).evaluate(with: host.lowercased())
    }

    private static func flag(_ value: String) -> Bool { ["true", "1", "yes", "on"].contains(value.lowercased()) }
    private static func section(of line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("["), t.hasSuffix("]") else { return nil }
        return String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces).lowercased()
    }
    private static func key(of line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard !t.hasPrefix("#"), !t.hasPrefix(";"), let eq = t.firstIndex(of: "=") else { return nil }
        return t[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
    }
    private static func entries(in text: String) -> [(String, String)] {
        var inside = false, out: [(String, String)] = []
        for line in text.components(separatedBy: .newlines) {
            if let section = section(of: line) { inside = section == "mitm"; continue }
            guard inside, let key = key(of: line), let eq = line.firstIndex(of: "=") else { continue }
            out.append((key, line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)))
        }
        return out
    }
}

/// The CA that `sluice mitm gen-ca` writes, and whether macOS trusts it.
enum MitmCertificate {
    enum State: Equatable { case missing, untrusted, trusted }

    static var directory: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sluice") }
    static var certificate: URL { directory.appendingPathComponent("ca.crt") }

    static func state() -> State {
        guard let pem = try? String(contentsOf: certificate, encoding: .utf8), let der = der(fromPEM: pem),
              let cert = SecCertificateCreateWithData(nil, der as CFData) else { return .missing }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust else { return .untrusted }
        return SecTrustEvaluateWithError(trust, nil) ? .trusted : .untrusted
    }

    static func der(fromPEM pem: String) -> Data? {
        let body = pem.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") }.joined()
        return Data(base64Encoded: body)
    }
}

/// A file's identity and last change, read with one `stat`: equal stamps mean the same bytes
/// for any write that goes through the file system (size, inode and nanosecond change time).
struct FileStamp: Equatable {
    let path: String, device: Int64, inode: UInt64, size: Int64, modified: timespec, changed: timespec

    init?(path: String) {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        self.path = path; device = Int64(info.st_dev); inode = UInt64(info.st_ino); size = Int64(info.st_size)
        modified = info.st_mtimespec; changed = info.st_ctimespec
    }

    static func == (a: Self, b: Self) -> Bool {
        a.path == b.path && a.device == b.device && a.inode == b.inode && a.size == b.size
            && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec
            && a.changed.tv_sec == b.changed.tv_sec && a.changed.tv_nsec == b.changed.tv_nsec
    }
}

extension Core {
    /// Read again only when the config file changed: views read this while they redraw.
    var mitmSettings: MitmSettings {
        let stamp = FileStamp(path: configPath)
        if let stamp, let cached = mitmCache, cached.stamp == stamp { return cached.settings }
        let settings = MitmSettings(readConfig())
        mitmCache = stamp.map { ($0, settings) }
        return settings
    }

    /// Rewrites `[MITM]` with `change` and applies it. Returns an error to show, or nil.
    func updateMitm(_ change: (inout MitmSettings) -> Void) async -> String? {
        guard canChangeProfile else { return L("内核正在启动或应用配置，稍后重试") }
        let original = readConfig()
        var settings = MitmSettings(original)
        change(&settings)
        let text = settings.applied(to: original)
        guard text != original else { return nil }
        return await saveConfig(text, expected: original)
    }

    /// Runs `sluice mitm gen-ca`, which writes the CA without trusting it.
    func generateMitmCertificate() async -> String? {
        guard let binary = coreBinary else { return L("找不到 Sluice 内核，重新安装完整的 Sluice.app") }
        let (status, output) = await runTool(binary.path, ["mitm", "gen-ca"], timeout: 30)
        return status == 0 ? nil : output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The dashboard's MITM controls: on/off, the certificate, the hosts, and HTTP capture.
struct MitmPopover: View {
    @Environment(Core.self) private var core
    /// The selected request's host, offered for one-click decryption.
    let suggestedHost: String?
    // Start from the profile itself: a default first value would show its switch flipping
    // to the real one as the popover opens.
    @State private var settings: MitmSettings
    @State private var certificate: MitmCertificate.State
    @State private var newHost = ""
    @State private var busy = false
    @State private var error: String?

    init(settings: MitmSettings, suggestedHost: String?) {
        self.suggestedHost = suggestedHost
        _settings = State(initialValue: settings)
        _certificate = State(initialValue: MitmCertificate.state())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("HTTPS 解密（MITM）")).font(DS.heading)
                    Text(L("仅可查看解密列表中主机的 HTTPS 请求头和正文")).font(DS.footnote).foregroundStyle(DS.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle("", isOn: Binding(get: { settings.enabled }, set: { on in apply { $0.enabled = on } }))
                    .sluiceSwitch().labelsHidden().disabled(busy)
            }
            certificateRow
            VStack(alignment: .leading, spacing: 8) {
                Text(L("解密的主机")).font(DS.bodyStrong).foregroundStyle(DS.ink)
                if settings.hostnames.isEmpty {
                    Text(L("暂无主机，添加后，访问该主机的 HTTPS 请求将被解密")).font(DS.footnote).foregroundStyle(DS.ink2)
                } else {
                    let apis = settings.listedAPIExclusions
                    HostChips(items: settings.hostnames.filter { !apis.contains($0) }) { host in apply { $0.hostnames.removeAll { $0 == host } } }
                    if !apis.isEmpty {
                        HStack(spacing: 8) {
                            Text(L("已排除 \(apis.count) 个常见 API 域名")).font(DS.footnote).foregroundStyle(DS.ink2)
                                .appHelp(apis.joined(separator: ", "))
                            Button(L("全部移除")) { apply { $0.hostnames.removeAll { apis.contains($0) } } }.inlineLink().disabled(busy)
                        }
                    }
                }
                HStack(spacing: 8) {
                    TextField(L("例如 *.example.com"), text: $newHost).accessibilityLabel(L("解密的主机")).textFieldStyle(.sheetCode).onSubmit(addTyped)
                    Button(L("添加"), action: addTyped).disabled(newHost.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                }
                if let host = suggestedHost, !settings.covers(host) {
                    Button { apply { $0.include(host); $0.enabled = true } } label: { Label(L("解密当前请求的主机 \(host)"), systemImage: "plus") }
                        .inlineLink().disabled(busy)
                }
            }
            Divider()
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("HTTP 抓包")).font(DS.bodyStrong)
                    Text(L("记录所有明文 HTTP 请求的头和正文，无需证书")).font(DS.footnote).foregroundStyle(DS.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle("", isOn: Binding(get: { settings.httpCapture }, set: { on in apply { $0.httpCapture = on } }))
                    .sluiceSwitch().labelsHidden().disabled(busy)
            }
            if let error { Text(verbatim: NoticeCatalog.sentence(error)).font(DS.footnote).foregroundStyle(Verdict.problem.color).fixedSize(horizontal: false, vertical: true) }
            if busy { ProgressView().controlSize(.small) }
        }
        .padding(16)
        .frame(width: 380)
            }

    @ViewBuilder private var certificateRow: some View {
        let (icon, tone, text): (String, Color, String) = switch (settings.customCA, certificate) {
        case (true, _): ("checkmark.seal", DS.ink2, L("使用配置中指定的证书"))
        case (_, .trusted): ("checkmark.seal.fill", DS.ink2, L("证书已生成并受信任"))
        case (_, .untrusted): ("exclamationmark.triangle.fill", Verdict.attention.color, L("证书未受信任，HTTPS 请求将出现证书错误"))
        case (_, .missing): ("seal", DS.ink2, L("暂无证书"))
        }
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(tone)
            Text(text).font(DS.body).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if !settings.customCA {
                switch certificate {
                case .missing:
                    Button(L("生成证书")) {
                        busy = true
                        Task { error = await core.generateMitmCertificate(); busy = false; reload() }
                    }.disabled(busy)
                case .untrusted:
                    Button(L("信任证书…")) { NSWorkspace.shared.open(MitmCertificate.certificate) }
                        .appHelp(L("在“钥匙串访问”中打开证书，将“信任”中的 SSL 设为“始终信任”"))
                    Button(L("重新检查")) { reload() }.inlineLink()
                case .trusted: EmptyView()
                }
            }
        }
        .controlSize(.small)
        .padding(12)
        .background(DS.quotaTrack, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
    }

    private func reload() { settings = core.mitmSettings; certificate = MitmCertificate.state() }

    private func addTyped() {
        let host = newHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !host.contains(","), !host.contains(" ") else { return }
        newHost = ""
        apply { $0.include(host) }
    }

    private func apply(_ change: @escaping (inout MitmSettings) -> Void) {
        var preview = settings; change(&preview); settings = preview
        busy = true; error = nil
        Task {
            error = await core.updateMitm(change)
            busy = false
            reload()
        }
    }
}

/// Host chips that wrap, each removable; an excluded host (“-host”) in a dashed outline, so the
/// two read apart at a glance.
struct HostChips: View {
    let items: [String]
    let remove: (String) -> Void
    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(items, id: \.self) { host in
                HStack(spacing: 4) {
                    Text(host).font(DS.code).lineLimit(1)
                    Button { remove(host) } label: { Image(systemName: "xmark").font(DS.footnote).fontWeight(.bold) }
                        .buttonStyle(.borderless).foregroundStyle(DS.ink2).actionHelp("移除", detail: "")
                }
                .padding(.horizontal, 8).frame(height: 24)
                .modifier(HostChipSurface(excluded: host.hasPrefix("-")))
                .appHelp(host.hasPrefix("-") ? L("排除：不解密此主机") : "")
            }
        }
    }
}

private struct HostChipSurface: ViewModifier {
    let excluded: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if excluded {
            content.overlay(Capsule().strokeBorder(DS.ink2, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
        } else {
            content.quietPanel(in: Capsule())
        }
    }
}

/// Lays children out in rows, wrapping when a row is full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 360
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += row + spacing; row = 0 }
            x += size.width + spacing; row = max(row, size.height)
        }
        return CGSize(width: width, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing; row = max(row, size.height)
        }
    }
}
