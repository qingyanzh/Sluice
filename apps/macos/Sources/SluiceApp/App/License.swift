import SluiceMenuKit
import AppKit
import CryptoKit
import Foundation
import IOKit
import Security
import SwiftUI

/// The Sluice account on this Mac and its license.
///
/// Signing in registers this Mac as a device (it takes one of the license's seats) and keeps
/// a device token in the Keychain. The server answers GET /v1/license with an Ed25519-signed
/// token naming this Mac; the app checks it against the public key in Info.plist
/// (`SluiceLicensePublicKey`), so it keeps working offline until the token's `valid_until`
/// (at most seven days after the last sync). Deactivating frees the seat.
///
/// Builds without a public key (development, tests) don't check licenses at all.
@MainActor
final class LicenseManager: ObservableObject {
    static let shared = LicenseManager()
    /// Lifetime licenses are paid ones ending on 2100-01-01 (server/src/billing.rs).
    nonisolated static let lifetimeExpires: Int64 = 4_102_444_800

    struct Claims: Codable, Equatable {
        let v: Int
        let email: String
        let device: String
        let kind: String
        let seats: Int
        let expires: Int64
        let issued: Int64
        let validUntil: Int64

        enum CodingKeys: String, CodingKey {
            case v, email, device, kind, seats, expires, issued
            case validUntil = "valid_until"
        }
    }

    enum Status: Equatable {
        /// This build doesn't check licenses.
        case unchecked
        case signedOut
        case trial(Claims)
        case active(Claims)
        case expired(Claims)
        /// Signed in, but the license hasn't synced for too long.
        case stale(Claims)
    }

    @Published private(set) var status: Status = .signedOut
    @Published private(set) var used: Int?
    @Published private(set) var lastSync: Date?
    @Published private(set) var syncing = false
    @Published var syncError: String?

    /// This Mac's name as the settings row shows it; a test gives a fixed one.
    var deviceName: () -> String = { LicenseManager.deviceName }

    /// Called when the license stops allowing use while the proxy may be on.
    var onLapse: (() -> Void)?

    let apiBase: URL
    let website: URL
    private let publicKey: Curve25519.Signing.PublicKey?
    struct Credentials {
        var read: () -> String?
        var write: (String) throws -> Void
        var remove: () -> Void
    }
    private let defaults: UserDefaults
    private let credentials: Credentials
    private let session: URLSession
    private let device: String
    private var timer: Timer?
    private var syncGeneration = UUID()
    private var authenticationGeneration = UUID()

    func abandonSignIn() { authenticationGeneration = UUID() }

    private convenience init() {
        // Info.plist in release builds; the environment lets a development run use a test server.
        var info = Bundle.main.infoDictionary ?? [:]
        let env = ProcessInfo.processInfo.environment
        for (key, name) in [("SluiceAPIURL", "SLUICE_API_URL"), ("SluiceWebsiteURL", "SLUICE_WEBSITE_URL"), ("SluiceLicensePublicKey", "SLUICE_LICENSE_PUBLIC_KEY")]
        where info[key] == nil { if let v = env[name], !v.isEmpty { info[key] = v } }
        self.init(info: info, defaults: .standard,
                  credentials: Credentials(read: { Keychain.read(Self.tokenAccount) }, write: { try Keychain.write(Self.tokenAccount, $0) }, remove: { Keychain.delete(Self.tokenAccount) }),
                  session: .sluiceServers, device: Self.deviceID)
    }

    /// Isolated credentials, defaults and transport let regressions run without account data.
    init(info: [String: Any], defaults: UserDefaults, credentials: Credentials, session: URLSession, device: String) {
        self.defaults = defaults
        self.credentials = credentials
        self.session = session
        self.device = device
        let base = (info["SluiceAPIURL"] as? String).flatMap(URL.init(string:)) ?? URL(string: "https://sluice.top/api")!
        apiBase = base
        website = (info["SluiceWebsiteURL"] as? String).flatMap(URL.init(string:)) ?? URL(string: "https://sluice.top")!
        publicKey = (info["SluiceLicensePublicKey"] as? String)
            .flatMap { Data(base64Encoded: $0.trimmingCharacters(in: .whitespaces)) }
            .flatMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }
        if let t = defaults.object(forKey: "license.lastSync") as? Date { lastSync = t }
        used = defaults.object(forKey: "license.used") as? Int
        recompute()
    }

    var isChecked: Bool { publicKey != nil }
    var isSignedIn: Bool { credentials.read() != nil }

    /// Whether the proxy may be turned on.
    var allowsUse: Bool {
        switch status {
        case .unchecked, .trial, .active: true
        case .signedOut, .expired, .stale: false
        }
    }

    var claims: Claims? {
        switch status {
        case .trial(let c), .active(let c), .expired(let c), .stale(let c): c
        case .unchecked, .signedOut: nil
        }
    }

    /// Automatic work waits for connectivity, then checks that it still belongs
    /// to the same signed-in account. Local expiry/sign-out remains immediate.
    func refreshAutomatically(waitForNetwork: () async -> Void = { await NetworkGate.shared.wait() }) async {
        recompute()
        guard isChecked, let token = credentials.read(), !Task.isCancelled else { return }
        await waitForNetwork()
        guard !Task.isCancelled, isChecked, credentials.read() == token else { return }
        await refresh()
    }

    /// Starts the daily sync. Call once at launch.
    func start() {
        guard isChecked else { return }
        timer?.invalidate()
        // Hourly, so a Mac removed or an account disabled on the server stops soon after.
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            Task { @MainActor in await LicenseManager.shared.refreshAutomatically() }
        }
        // Also when the Mac wakes or Sluice comes to the front, at most every ten minutes.
        for (center, name) in [(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
                               (NotificationCenter.default, NSApplication.didBecomeActiveNotification)] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    let manager = LicenseManager.shared
                    guard manager.lastSync.map({ Date().timeIntervalSince($0) > 600 }) ?? true else { return }
                    // Right after a wake the network is not back yet: sync once it is.
                    await manager.refreshAutomatically()
                }
            }
        }
        // Re-evaluate expiry each minute without the network.
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in LicenseManager.shared.recompute() }
        }
        // Local credentials and expiry do not wait behind an unavailable network.
        recompute()
        if status == .signedOut { AccountWindow.show() }
        Task { await refreshAutomatically() }
    }

    // MARK: device identity

    /// Stable across reinstalls: derived from the hardware UUID, never sent in the clear.
    nonisolated static let deviceID: String = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        let uuid = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
        let seed = uuid ?? {
            if let saved = UserDefaults.standard.string(forKey: "license.deviceSeed") { return saved }
            let fresh = UUID().uuidString
            UserDefaults.standard.set(fresh, forKey: "license.deviceSeed")
            return fresh
        }()
        let digest = SHA256.hash(data: Data("sluice-device:\(seed)".utf8))
        return "mac-" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }()

    static var deviceName: String { Host.current().localizedName ?? "Mac" }

    nonisolated static var deviceModel: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(cBuffer: buffer)
    }

    // MARK: actions

    func signIn(email: String, key: String) async throws {
        let generation = UUID()
        authenticationGeneration = generation
        let body: [String: Any] = [
            "email": email.trimmingCharacters(in: .whitespacesAndNewlines),
            "key": key.trimmingCharacters(in: .whitespacesAndNewlines),
            "device": [
                "id": device, "name": Self.deviceName, "model": Self.deviceModel,
                "os": "macOS " + ProcessInfo.processInfo.operatingSystemVersionString,
            ],
        ]
        let reply = try await request("POST", "/v1/auth/session", body: body, token: nil)
        try Task.checkCancellation()
        guard authenticationGeneration == generation else { throw CancellationError() }
        guard let token = reply["token"] as? String else { throw LicenseError.message(L("服务暂时不可用，稍后重试")) }
        try credentials.write(token)
        await refresh()
        try Task.checkCancellation()
        guard authenticationGeneration == generation else { throw CancellationError() }
        if let syncError { throw LicenseError.message(syncError) }
    }

    /// Frees this Mac's seat and forgets the account here.
    func deactivate() async throws {
        abandonSignIn()
        if let token = credentials.read() {
            do {
                _ = try await request("POST", "/v1/license/deactivate", body: nil, token: token)
            } catch LicenseError.unauthorized, LicenseError.disabled {
                // Already removed elsewhere.
            }
            // A new sign-in may have completed while the old deactivation was in flight.
            guard credentials.read() == token else { return }
        }
        clear()
    }

    func refresh() async {
        guard isChecked, let token = credentials.read() else { recompute(); return }
        let generation = UUID()
        syncGeneration = generation
        syncing = true
        defer { if syncGeneration == generation { syncing = false } }
        func isCurrent() -> Bool { syncGeneration == generation && credentials.read() == token }
        do {
            let reply = try await request("GET", "/v1/license", body: nil, token: token)
            guard isCurrent() else { return }
            guard let signed = reply["token"] as? String, verify(signed) != nil else {
                throw LicenseError.message(L("授权信息无法验证，稍后重试"))
            }
            defaults.set(signed, forKey: "license.token")
            used = reply["used"] as? Int
            defaults.set(used, forKey: "license.used")
            lastSync = Date()
            defaults.set(lastSync, forKey: "license.lastSync")
            syncError = nil
        } catch {
            // Old responses (including 401/disabled) must not clear a newer account.
            guard isCurrent() else { return }
            switch error {
            case LicenseError.unauthorized:
                clear()
                syncError = L("这台 Mac 已退出登录，重新登录")
            case LicenseError.disabled(let message):
                clear()
                syncError = message
            default:
                syncError = (error as? LicenseError)?.text ?? L("无法连接授权服务器，稍后将自动重试")
            }
        }
        recompute()
    }

    func recompute() {
        let before = allowsUse
        status = computeStatus(now: Date())
        if before && !allowsUse { onLapse?() }
    }

    private func clear() {
        syncGeneration = UUID()
        syncing = false
        credentials.remove()
        defaults.removeObject(forKey: "license.token")
        defaults.removeObject(forKey: "license.used")
        used = nil
        recompute()
    }

    // MARK: verification

    func computeStatus(now: Date) -> Status {
        guard isChecked else { return .unchecked }
        guard isSignedIn, let token = defaults.string(forKey: "license.token"), let c = verify(token) else { return .signedOut }
        return Self.status(for: c, now: now)
    }

    nonisolated static func status(for c: Claims, now: Date) -> Status {
        let t = Int64(now.timeIntervalSince1970)
        if c.seats <= 0 || c.expires < t { return .expired(c) }
        if c.validUntil < t { return .stale(c) }
        return c.kind == "paid" ? .active(c) : .trial(c)
    }

    /// The claims of a token signed by the license key for this Mac, or nil.
    func verify(_ token: String) -> Claims? {
        guard let publicKey else { return nil }
        return Self.verify(token, key: publicKey, device: device)
    }

    nonisolated static func verify(_ token: String, key: Curve25519.Signing.PublicKey, device: String) -> Claims? {
        let parts = token.split(separator: ".")
        guard parts.count == 2, let payload = base64URL(parts[0]), let signature = base64URL(parts[1]),
              key.isValidSignature(signature, for: payload),
              let claims = try? JSONDecoder().decode(Claims.self, from: payload),
              claims.v == 1, claims.device == device else { return nil }
        return claims
    }

    nonisolated static func base64URL<S: StringProtocol>(_ s: S) -> Data? {
        var text = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        return Data(base64Encoded: text)
    }

    // MARK: network

    enum LicenseError: Error {
        case unauthorized
        /// The account was disabled by an administrator.
        case disabled(String)
        case message(String)
        var text: String {
            switch self {
            case .unauthorized: L("登录已过期，重新登录")
            case .disabled(let m), .message(let m): m
            }
        }
    }

    private static let tokenAccount = "device-token"

    /// This Mac's session token, for requests that should be linked to the account.
    var deviceToken: String? { credentials.read() }

    nonisolated static var appVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev" }

    private func request(_ method: String, _ path: String, body: [String: Any]?, token: String?) async throws -> [String: Any] {
        var req = URLRequest(url: apiBase.appendingPathComponent(String(path.dropFirst())), timeoutInterval: 20)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Localization.isEnglish ? "en" : "zh-CN", forHTTPHeaderField: "Accept-Language")
        req.setValue(Self.appVersion, forHTTPHeaderField: "X-Sluice-Version")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw LicenseError.message(L("无法连接授权服务器，检查网络"))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if status == 401, token != nil { throw LicenseError.unauthorized }
        if status == 403, json["error"] as? String == "account_disabled" {
            throw LicenseError.disabled(json["message"] as? String ?? L("此账户已停用，联系技术支持"))
        }
        guard (200..<300).contains(status) else {
            throw LicenseError.message(json["message"] as? String ?? L("服务暂时不可用，稍后重试"))
        }
        return json
    }

    // MARK: prompting

    /// Keep authorization problems in Events; open sign-in or renewal only on request.
    func explainBlocked() {
        if case .stale = status {
            AppEvents.shared.post(NoticeCatalog.licenseStale, action: .init(title: L("重试")) { [weak self] in
                Task { await self?.refresh() }
            })
            return
        }
        let expired: Bool
        if case .expired = status { expired = true } else { expired = false }
        AppEvents.shared.post(expired ? NoticeCatalog.licenseExpired : NoticeCatalog.licenseSignIn,
                              action: .init(title: isSignedIn ? L("续费…") : L("登录…")) { [weak self] in
            guard let self else { return }
            if isSignedIn { NSWorkspace.shared.open(website.appendingPathComponent("account.html")) }
            else { AccountWindow.show() }
        })
    }
}

/// The device token, in the login Keychain.
///
/// Read once per launch and kept in memory: macOS asks before an app it doesn't recognise
/// (every ad-hoc build after an update) reads the item, and it asks again on every read.
/// The app checks the token in many places, which used to stack up a dialog for each.
enum Keychain {
    private static let service = "top.sluice.account"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String?] = [:]

    static func read(_ account: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let cached = cache[account] { return cached }
        let value = readFromKeychain(account)
        cache[account] = .some(value)
        return value
    }

    private static func readFromKeychain(_ account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ account: String, _ value: String) throws {
        lock.lock(); defer { lock.unlock() }
        try persist(account, value, update: { SecItemUpdate($0, $1) }, add: { SecItemAdd($0, nil) })
        cache[account] = .some(value)
    }

    /// The update/add boundary can fail without publishing or deleting credentials.
    static func persist(_ account: String, _ value: String,
                        update: (CFDictionary, CFDictionary) -> OSStatus,
                        add: (CFDictionary) -> OSStatus) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                  kSecAttrAccount as String: account]
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8),
                                       kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = update(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound { status = add(query.merging(attributes) { _, new in new } as CFDictionary) }
        guard status == errSecSuccess else {
            throw LicenseManager.LicenseError.message(L("无法保存登录凭据：\(status)"))
        }
    }

    static func delete(_ account: String) {
        lock.lock(); cache[account] = .some(nil); lock.unlock()
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - settings

struct AccountSettingsCard: View {
    /// The app's own account; a test passes a manager of its own (isolated credentials and
    /// defaults) to draw a signed-in state without this Mac's keychain.
    @ObservedObject private var license: LicenseManager
    @PrivacySetting private var privacy
    @State private var confirmDeactivate = false
    @State private var working = false
    @State private var actionError: String?

    @MainActor init(license: LicenseManager? = nil) { self.license = license ?? .shared }

    /// The account as rows of the settings form (visual direction 4, 12-17): the account and its
    /// licence, this Mac and its last sync (or why it could not sync), and taking this Mac off the
    /// licence as a red line of its own at the end. Each a row of its own, so the form draws the
    /// separators; until 12-17 the rows sat in one row with an error indented under them.
    var body: some View {
        switch license.status {
        case .unchecked:
            SettingsRow(title: "授权验证", detail: "此构建未启用") { EmptyView() }
        case .signedOut:
            SettingsRow(title: "登录 Sluice 账户",
                        detail: "注册后可免费试用 14 天，每台已登录的 Mac 占用一个授权名额") {
                HStack(spacing: 12) {
                    Button { NSWorkspace.shared.open(license.website.appendingPathComponent("signup.html")) } label: { LeavesApp(title: "注册账户") }
                        .glassButton()
                    Button("登录…") { AccountWindow.show() }.glassButton(prominent: true)
                }
            }
        default:
            signedIn
        }
    }

    @ViewBuilder private var signedIn: some View {
        let c = license.claims
        // The Sluice account's email is an account too: masked while 账号 is hidden, the eye
        // beside it (`PrivacyDisplay`); the row offers no copy. The licence is its description,
        // said once (“终身授权 · 已用 1 / 6 台设备”), coloured only when it asks for action.
        SettingsRow(title: c.map { privacy.account($0.email) } ?? "Sluice", detail: statusLine, status: attention) {
            HStack(spacing: 12) {
                if c != nil { PrivacyEyeButton(kind: .account) }
                Button { NSWorkspace.shared.open(license.website.appendingPathComponent("account.html")) } label: {
                    LeavesApp(title: isLapsed ? "续费" : "管理账户")
                }
                .glassButton(prominent: isLapsed)
            }
        }
        // This Mac and its sync: the error, when there is one, is this row's description.
        SettingsRow(title: "这台 Mac", detail: license.syncError ?? deviceLine,
                    status: license.syncError == nil ? nil : (L("同步失败"), Verdict.attention.color)) {
          HStack(spacing: DS.inline) {
            Button { Task { await license.refresh() } } label: {
                Label {
                    Text("同步授权")
                } icon: {
                    Image(systemName: "arrow.clockwise")
                        .opacity(license.syncing ? 0 : 1)
                        .overlay {
                            if license.syncing { ProgressView().controlSize(.small) }
                        }
                }
            }
            .glassButton().disabled(license.syncing).adaptiveAction("同步授权", help: "立即同步授权")
            // The destructive action as System Settings' "Sign Out…": a plain button beside the
            // device's other action, red only in the confirmation (user 12-19: a line of red
            // words read badly).
            Button("取消授权…") { confirmDeactivate = true }
                .glassButton().disabled(working).appHelp(L("取消这台 Mac 的授权"))
                .confirmationDialog("取消这台 Mac 的授权", isPresented: $confirmDeactivate, titleVisibility: .visible) {
            Button("取消授权", role: .destructive) { deactivate() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这台 Mac 将退出账户并释放一个授权名额，系统代理和增强模式将关闭，之后可在其他 Mac 上登录")
        }
          }
        }
        if let actionError { Text(actionError).font(DS.footnote).foregroundStyle(Verdict.attention.color) }
    }

    /// The licence's state in words before its line, only when it asks for action.
    private var attention: (text: String, tone: Color)? {
        switch license.status {
        case .expired, .stale: (badge.0, badge.1)
        default: nil
        }
    }

    private var isLapsed: Bool {
        if case .expired = license.status { return true }
        return false
    }

    /// The badge, the status line and the device line, as the rows show them (read by tests too).
    var badge: (String, Color) {
        switch license.status {
        case .trial: (L("试用中"), DS.ink2)
        case .active(let c): (c.expires >= LicenseManager.lifetimeExpires ? L("终身授权") : L("已授权"), DS.ink2)
        case .expired: (L("已到期"), Verdict.problem.color)
        case .stale: (L("需要同步"), Verdict.attention.color)
        default: ("", .secondary)
        }
    }

    var statusLine: String {
        guard let c = license.claims else { return "" }
        let date = DisplayFormat.date(Date(timeIntervalSince1970: TimeInterval(c.expires)))
        let seats = license.used.map { String(format: L("已用 %lld / %lld 台设备"), $0, c.seats) } ?? String(format: L("%lld 台设备"), c.seats)
        switch license.status {
        case .trial: return String(format: L("免费试用至 %@"), date) + " · " + seats
        case .expired: return String(format: L("已于 %@ 到期"), date)
        default:
            if c.expires >= LicenseManager.lifetimeExpires { return L("终身授权") + " · " + seats }
            return String(format: L("有效期至 %@"), date) + " · " + seats
        }
    }

    var deviceLine: String {
        let sync = license.lastSync.map { String(format: L("上次同步：%@"), DisplayFormat.moment($0)) } ?? L("尚未同步")
        return license.deviceName() + " · " + sync
    }

    private func deactivate() {
        working = true
        actionError = nil
        Task {
            do { try await license.deactivate() } catch { actionError = (error as? LicenseManager.LicenseError)?.text ?? error.localizedDescription }
            working = false
        }
    }
}

/// Email + account key, as on the website, in the app's own card style.
struct AccountSignInView: View {
    var done: () -> Void
    @State private var email = ""
    @State private var key = ""
    @State private var error: String?
    @State private var busy = false
    @FocusState private var focus: Field?

    private enum Field { case email, key }
    private var website: URL { LicenseManager.shared.website }
    private var canSubmit: Bool {
        !busy && email.contains("@") && key.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count >= 16
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage ?? NSImage(named: NSImage.applicationIconName)!).resizable().frame(width: 64, height: 64)
                Text("登录 Sluice 账户").font(DS.display).foregroundStyle(DS.ink)
                Text("使用注册时获得的账户密钥登录，这台 Mac 将占用一个授权名额")
                    .font(DS.body).foregroundStyle(DS.ink2).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 24).padding(.bottom, 20)

            VStack(alignment: .leading, spacing: 12) {
                field("邮箱", icon: "envelope", focused: .email) {
                    TextField("name@example.com", text: $email).textContentType(.emailAddress)
                        .focused($focus, equals: .email).onSubmit { focus = .key }
                }
                field("账户密钥", icon: "key", focused: .key) {
                    TextField("SLC-XXXX-XXXX-XXXX-XXXX", text: $key).font(DS.code)
                        .focused($focus, equals: .key).onSubmit { if canSubmit { submit() } }
                }
                if let error {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Verdict.problem.fill)
                        Text(error).font(DS.body).foregroundStyle(DS.ink).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
                }
                Button { submit() } label: {
                    Text(busy ? "正在登录…" : "登录")
                }
                .buttonStyle(PrimaryCapsuleStyle(large: true, fill: true))
                .keyboardShortcut(.defaultAction).disabled(!canSubmit)
            }
            .padding(16)
            .glass()

            VStack(spacing: 12) {
                HStack(spacing: 16) {
                    benefit("calendar.badge.clock", "免费试用 14 天")
                    benefit("laptopcomputer", "按设备授权")
                    benefit("wifi.slash", "离线可用 7 天")
                }
                HStack(spacing: 8) {
                    Text("尚无账户").foregroundStyle(DS.ink2)
                    Button("注册账户") { NSWorkspace.shared.open(website.appendingPathComponent("signup.html")) }
                    Text("·").foregroundStyle(DS.ink2)
                    Button("找回密钥") { NSWorkspace.shared.open(website.appendingPathComponent("recover.html")) }
                    Text("·").foregroundStyle(DS.ink2)
                    Button("稍后") { LicenseManager.shared.abandonSignIn(); done() }.keyboardShortcut(.cancelAction)
                }
                .inlineLink()
            }
            .padding(.top, 16).padding(.bottom, 20)
        }
        .padding(.horizontal, 24)
        .frame(width: 440)
        .background(DS.page)
        .animation(DS.spring, value: error)
        .onAppear { focus = .email }
        .onDisappear { LicenseManager.shared.abandonSignIn() }
    }

    private func field<F: View>(_ title: String, icon: String, focused: Field, @ViewBuilder _ content: () -> F) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L(title)).font(DS.bodyStrong).foregroundStyle(DS.ink)
            HStack(spacing: 8) {
                Image(systemName: icon).font(DS.footnote).foregroundStyle(DS.ink2).frame(width: 16)
                content().textFieldStyle(.plain).font(DS.body)
            }
            .padding(.horizontal, 12).frame(height: DS.largeControlHeight)
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous)
                .strokeBorder(focus == focused ? SystemMark.focus : DS.wellStrong, lineWidth: focus == focused ? 1.5 : 0.5))
        }
    }

    private func benefit(_ icon: String, _ title: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).foregroundStyle(DS.ink2)
            Text(L(title)).foregroundStyle(DS.ink2)
        }.font(DS.footnote)
    }

    private func submit() {
        busy = true
        error = nil
        Task {
            do {
                try await LicenseManager.shared.signIn(email: email, key: key)
                done()
            } catch {
                self.error = (error as? LicenseManager.LicenseError)?.text ?? error.localizedDescription
            }
            busy = false
        }
    }
}

/// A standalone window for signing in: at launch when signed out, or when the proxy is
/// switched on from the menu bar.
@MainActor
enum AccountWindow {
    private static var window: NSWindow?
    private static let delegate = CloseDelegate()
    private final class CloseDelegate: NSObject, NSWindowDelegate {
        nonisolated func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated {
                LicenseManager.shared.abandonSignIn()
                AccountWindow.window = nil
            }
        }
    }

    static func show() {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let host = NSHostingController(rootView: AccountSignInView { AccountWindow.close() }.foregroundStyle(DS.ink))
        let w = NSWindow(contentViewController: host)
        w.title = L("登录 Sluice 账户")
        w.delegate = delegate
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.backgroundColor = NSColor(DS.page)
        w.isReleasedWhenClosed = false
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    static func close() {
        window?.close()
        window = nil
    }
}

/// A button's words when it opens a web page: the title, then ↗ (visual direction 9).
struct LeavesApp: View {
    let title: String
    var body: some View {
        HStack(spacing: 4) {
            Text(L(title))
            Image(systemName: "arrow.up.right").font(DS.footnote)
        }
    }
}
