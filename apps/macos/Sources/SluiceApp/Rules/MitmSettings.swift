import AppKit
import Security
import SluiceMenuKit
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
    enum State: Equatable { case missing, untrusted, trusted, expired(Date) }

    static var directory: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sluice") }
    static var certificate: URL { directory.appendingPathComponent("ca.crt") }

    static func state() -> State {
        guard let pem = try? String(contentsOf: certificate, encoding: .utf8), let der = der(fromPEM: pem),
              let cert = SecCertificateCreateWithData(nil, der as CFData) else { return .missing }
        var trust: SecTrust?
        let evaluated = SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust) == errSecSuccess
        return state(expires: SecCertificateCopyNotValidAfterDate(cert) as Date?, trusted: evaluated && trust.map { SecTrustEvaluateWithError($0, nil) } == true, now: Date())
    }

    /// An expired certificate is never trusted: said as expired, since trusting it again helps nothing.
    static func state(expires: Date?, trusted: Bool, now: Date) -> State {
        if let expires, expires <= now { return .expired(expires) }
        return trusted ? .trusted : .untrusted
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
        _ = summary // as `guardSettings`
        let stamp = FileStamp(path: configPath)
        if let stamp, let cached = mitmCache, cached.stamp == stamp { return cached.settings }
        let settings = RewriteMitmConfig.settings(in: readConfig())
        mitmCache = stamp.map { ($0, settings) }
        return settings
    }

    /// Rewrites `[MITM]` with `change` and applies it. Returns an error to show, or nil.
    func updateMitm(_ change: (inout MitmSettings) -> Void) async -> String? {
        guard canChangeProfile else { return L("内核正在启动或应用配置，稍后重试") }
        let original = readConfig()
        var settings = RewriteMitmConfig.settings(in: original)
        change(&settings)
        let text = RewriteMitmConfig.applying(settings, to: original)
        guard text != original else { return nil }
        return await saveConfig(text, expected: original, undo: .named("修改 HTTPS 解密"))
    }

    /// Runs `sluice mitm gen-ca`, which writes the CA without trusting it. An expired one is replaced,
    /// and a running core reads the new one.
    func generateMitmCertificate(replacing: Bool = false) async -> String? {
        guard let binary = coreBinary else { return L("找不到 Sluice 内核，重新安装完整的 Sluice.app") }
        let (status, output) = await runTool(binary.path, ["mitm", "gen-ca"] + (replacing ? ["--force"] : []), timeout: 30)
        guard status == 0 else { return output.trimmingCharacters(in: .whitespacesAndNewlines) }
        if replacing, state == .running { reload() }
        return nil
    }
}

/// Where HTTPS decryption stands and the one thing to do next, for the page and the panel alike.
struct MitmReadiness: Equatable {
    enum Step: Equatable { case generate, renew, trust, enable, addHost, ready }
    let step: Step
    let title: String
    let detail: String
    /// The button that takes the step; nil when nothing is left to do.
    let action: String?

    /// The certificate comes first: with none, the core refuses a profile that decrypts.
    init(_ settings: MitmSettings, certificate: MitmCertificate.State) {
        let hosts = settings.hostnames.filter { !$0.hasPrefix("-") }.count
        switch certificate {
        case .missing where !settings.customCA:
            (step, title, action) = (.generate, L("暂无证书"), L("生成证书"))
            detail = L("解密 HTTPS 需要一张只保存在这台 Mac 上的证书")
        case .expired(let date) where !settings.customCA:
            (step, title, action) = (.renew, L("证书已过期"), L("重新生成证书"))
            detail = String(format: L("证书于 %@ 过期，重新生成后需再次信任"), DisplayFormat.dateTime(date))
        case .untrusted where !settings.customCA:
            (step, title, action) = (.trust, L("证书未受信任"), L("信任证书…"))
            detail = L("在“钥匙串访问”中打开证书，将“信任”中的 SSL 设为“始终信任”")
        default:
            if !settings.enabled {
                (step, title, action) = (.enable, L("HTTPS 解密未开启"), L("开启解密"))
                detail = L("HTTPS 请求保持加密，下面的规则仅对 HTTP 请求生效")
            } else if hosts == 0 {
                (step, title, action) = (.addHost, L("暂无解密的主机"), L("添加主机…"))
                detail = L("添加后，访问该主机的 HTTPS 请求将被解密")
            } else {
                (step, title, action) = (.ready, String(format: L("解密 %@ 个主机"), DisplayFormat.count(hosts)), nil)
                detail = settings.customCA ? L("使用配置中指定的证书") : L("证书已生成并受信任")
            }
        }
    }

    var symbol: String {
        switch step {
        case .generate, .addHost: "seal"
        case .renew, .trust: "exclamationmark.triangle.fill"
        case .enable: "lock"
        case .ready: "checkmark.seal"
        }
    }
    var needsAttention: Bool { step == .renew || step == .trust }
}

/// The state and its button. Where the switch and the hosts are at hand (the popover), only the
/// certificate's steps keep a button.
struct MitmReadinessRow: View {
    @Environment(Core.self) private var core
    let readiness: MitmReadiness
    let busy: Bool
    var addHost: (() -> Void)?
    /// Runs a change to the certificate or the settings, and reads both again.
    let run: (@escaping @MainActor () async -> String?) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: readiness.symbol).font(DS.heading)
                .foregroundStyle(readiness.needsAttention ? Verdict.attention.color : DS.ink2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: readiness.title).font(DS.bodyStrong).foregroundStyle(DS.ink)
                Text(verbatim: readiness.detail).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if busy { ProgressView().controlSize(.small) }
            if let title = readiness.action, addHost != nil || ![.enable, .addHost].contains(readiness.step) {
                Button(title, action: act).glassButton().fixedSize().disabled(busy || (readiness.step == .enable && !core.canChangeProfile))
            }
        }
    }

    private func act() {
        switch readiness.step {
        case .generate: run { await core.generateMitmCertificate() }
        case .renew: run { await core.generateMitmCertificate(replacing: true) }
        case .trust: NSWorkspace.shared.open(MitmCertificate.certificate)
        case .enable: run { await core.updateMitm { $0.enabled = true } }
        case .addHost: addHost?()
        case .ready: break
        }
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
                    Text(L("HTTPS 解密")).font(DS.heading)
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
                    let hosts = settings.hostnames.filter { !apis.contains($0) }
                    let chips = HostChips(items: hosts) { host in apply { $0.hostnames.removeAll { $0 == host } } }
                    // A long list scrolls: the popover stays on the screen.
                    if hosts.count > 24 { ScrollView { chips }.frame(height: 240) } else { chips }
                    if !apis.isEmpty {
                        HStack(spacing: 8) {
                            Text(L("已排除 \(apis.count) 个常见 API 域名")).font(DS.footnote).foregroundStyle(DS.ink2)
                                .appHelp(apis.joined(separator: ", "))
                            Button(L("全部移除")) { apply { $0.hostnames.removeAll { apis.contains($0) } } }.inlineLink().disabled(busy)
                        }
                    }
                }
                HStack(spacing: 8) {
                    TextField(L("例如 *.example.com、-skip.example.com、host:8443"), text: $newHost).accessibilityLabel(L("解密的主机")).textFieldStyle(.sheetCode).onSubmit(addTyped)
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
        }
        .padding(16)
        .frame(width: 380)
        // The settings are the profile's in use.
        .onChange(of: core.configPath) { reload() }
    }

    private var certificateRow: some View {
        MitmReadinessRow(readiness: MitmReadiness(settings, certificate: certificate), busy: busy) { change in
            busy = true; error = nil
            Task { error = await change(); busy = false; reload() }
        }
        .controlSize(.small)
        .padding(12)
        .background(DS.quotaTrack, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
        // Trusting happens in Keychain Access: read again when people come back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in certificate = MitmCertificate.state() }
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
