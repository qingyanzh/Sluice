import AppKit
import Combine
import Foundation

/// Crash and diagnostics reports sent with the user's consent, plus categorized import
/// compatibility counters that contain no source configuration data.
///
/// - Crashes: at launch, macOS crash reports (`.ips`) for the app or the core and the core's
///   own panic reports (already redacted by the core) that appeared since the last check.
///   The user is asked each time unless they chose to send automatically.
/// - Core failures: an abnormal core exit is reported with its exit status only (no logs:
///   they name the sites the user visited).
/// - Diagnostics: the redacted diagnostics bundle, sent only when the user asks, with an
///   optional description and user-selected attachments.
@MainActor
final class ReportCenter: ObservableObject {
    static let shared = ReportCenter()

    enum SendState: Equatable { case idle, sending, sent(String), failed(String) }

    @Published private(set) var diagnostics: SendState = .idle
    @Published var autoSendCrashes: Bool {
        didSet { defaults.set(autoSendCrashes, forKey: Self.autoKey) }
    }

    static let autoKey = "reports.autoSendCrashes"
    static let lastScanKey = "reports.lastScan"
    /// Largest crash report file sent; bigger ones are cut (the start holds the crashing thread).
    nonisolated static let maxCrashBytes = 2 * 1024 * 1024

    private let defaults: UserDefaults
    private let events: AppEvents
    private var pendingCrashes: [(Report, Data)] = []
    private let uploader: Uploader

    typealias Uploader = (Report, Data) async throws -> String

    struct Report: Equatable {
        var kind: String
        var summary: String
        var description = ""
        var fileName = ""
        /// Version recorded by the crashed core; independent of the uploading app.
        var coreVersion: String? = nil
        /// Where a reply should go; empty means the signed-in account's email.
        var contact = ""
    }

    init(defaults: UserDefaults = .standard, events: AppEvents? = nil, uploader: Uploader? = nil) {
        self.defaults = defaults
        self.events = events ?? .shared
        autoSendCrashes = defaults.bool(forKey: Self.autoKey)
        self.uploader = uploader ?? Self.upload
    }

    // MARK: crashes

    /// Looks for crash reports newer than the last check. The first run only records the time.
    func checkForCrashes(now: Date = Date(), directories: [URL] = ReportCenter.crashDirectories) async {
        guard let last = defaults.object(forKey: Self.lastScanKey) as? Date else {
            defaults.set(now, forKey: Self.lastScanKey)
            return
        }
        defaults.set(now, forKey: Self.lastScanKey)
        let found = Array(Self.crashFiles(in: directories, since: last).lazy.compactMap { Self.crashReport($0) }.prefix(5))
        guard !found.isEmpty else { return }
        if !autoSendCrashes {
            pendingCrashes = Array((found + pendingCrashes).prefix(5))
            events.post(.warning, title: L("Sluice 上次意外退出"),
                        hint: L("发送崩溃报告可以帮助我们找到并修复问题，报告只包含崩溃时的调用栈、应用和 macOS 版本、Mac 型号，不包含你的节点、密码、配置或访问记录"),
                        action: .init(title: L("发送")) { [weak self] in
                guard let self, !pendingCrashes.isEmpty else { return }
                let reports = pendingCrashes
                pendingCrashes = []
                Task { await self.sendCrashes(reports) }
            }, key: "reports.crashes")
            return
        }
        await sendCrashes(found)
    }

    private func sendCrashes(_ reports: [(Report, Data)]) async {
        for (report, data) in reports {
            _ = try? await uploader(report, data)
        }
    }

    nonisolated static var crashDirectories: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent("Library/Logs/DiagnosticReports"), home.appendingPathComponent("Library/Logs/Sluice/crashes")]
    }

    /// Crash files for the app (`Sluice…`), the core (`sluice…`) or the core's panic reports
    /// (`crash-…txt`), modified after `since`, newest first.
    nonisolated static func crashFiles(in directories: [URL], since: Date) -> [URL] {
        let fm = FileManager.default
        var found: [(URL, Date)] = []
        for dir in directories {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for url in items {
                let name = url.lastPathComponent
                let ours = (name.lowercased().hasPrefix("sluice") && ["ips", "crash"].contains(url.pathExtension))
                    || (name.hasPrefix("crash-") && url.pathExtension == "txt")
                guard ours, let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date > since else { continue }
                found.append((url, date))
            }
        }
        return found.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// The report for one crash file: its kind, a one-line summary and the redacted bytes.
    nonisolated static func crashReport(_ file: URL) -> (Report, Data)? {
        guard var data = try? Data(contentsOf: file) else { return nil }
        if data.count > maxCrashBytes { data = data.prefix(maxCrashBytes) }
        let text = redact(String(decoding: data, as: UTF8.self))
        let isCore = file.lastPathComponent.hasPrefix("crash-") || file.lastPathComponent.hasPrefix("sluice")
        let isPanicReport = file.lastPathComponent.hasPrefix("crash-") && text.hasPrefix("Sluice crash report\n")
        if isPanicReport, let panic = panicMessage(in: text), isClosedOutput(panic) { return nil }
        let coreVersion = isPanicReport ? panicVersion(in: text) : nil
        // Only this build's app and core: a development binary or an old copy named
        // "sluice" crashing elsewhere is not a Sluice crash to report.
        if file.pathExtension == "ips", !isOurs(ipsUUID: sliceUUID(in: text), known: ownBinaryUUIDs) { return nil }
        if let coreVersion, let version = ownVersion, !coreVersion.hasPrefix(version) { return nil }
        let report = Report(kind: isCore ? "core" : "crash", summary: summary(of: text, file: file.lastPathComponent),
                            fileName: file.lastPathComponent, coreVersion: coreVersion)
        return (report, Data(text.utf8))
    }

    /// The app's version, inside the Sluice bundle only.
    nonisolated static var ownVersion: String? {
        guard Bundle.main.bundleIdentifier == "dev.sluice.Sluice" else { return nil }
        return Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    /// `slice_uuid` from an `.ips` header line.
    nonisolated static func sliceUUID(in text: String) -> String? {
        guard let header = text.split(separator: "\n", maxSplits: 1).first,
              let json = try? JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: Any] else { return nil }
        return (json["slice_uuid"] as? String)?.lowercased()
    }

    /// Whether a dump belongs to one of `known` (when the bundle's binaries could be read).
    nonisolated static func isOurs(ipsUUID: String?, known: Set<String>) -> Bool {
        guard !known.isEmpty else { return true }
        guard let ipsUUID else { return false }
        return known.contains(ipsUUID)
    }

    /// The Mach-O UUIDs of this app and its bundled core, every architecture slice.
    /// Empty outside the Sluice app bundle (tests, `swift run`), where every dump is considered.
    nonisolated static let ownBinaryUUIDs: Set<String> = {
        guard Bundle.main.bundleIdentifier == "dev.sluice.Sluice" else { return [] }
        var urls = [Bundle.main.executableURL].compactMap { $0 }
        urls.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/sluice"))
        return urls.reduce(into: Set<String>()) { $0.formUnion(MachO.uuids(of: $1)) }
    }()

    private nonisolated static func panicMessage(in text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
        guard let index = lines.firstIndex(where: { $0.hasPrefix("panic: ") }) else { return nil }
        return ([String(lines[index].dropFirst(7))] + lines.dropFirst(index + 1).prefix(while: { !$0.isEmpty }))
            .joined(separator: "\n")
    }

    private nonisolated static func isClosedOutput(_ panic: String) -> Bool {
        let lines = panic.components(separatedBy: "\n")
        // Recognize only stdio's exact broken-pipe panic, not an unrelated panic
        // whose backtrace or message happens to mention a closed pipe.
        guard lines.count == 1 || (lines.count == 2 && lines[0].hasPrefix("panicked at ")
                                  && lines[0].contains("/library/std/src/io/stdio.rs:")) else { return false }
        // The reader went away: the same set of errors the core's panic hook treats as a normal end.
        let last = lines.last ?? ""
        return (last.hasPrefix("failed printing to stdout: ") || last.hasPrefix("failed printing to stderr: "))
            && ["(os error 32)", "(os error 9)", "(os error 5)", "(os error 6)", "(os error 57)"].contains { last.hasSuffix($0) }
    }

    private nonisolated static func panicVersion(in text: String) -> String? {
        guard let line = text.split(separator: "\n").prefix(10).first(where: { $0.hasPrefix("version: sluice ") }) else { return nil }
        let version = String(line.dropFirst("version: sluice ".count))
        guard !version.isEmpty, version.count <= 64,
              version.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [43, 45, 46].contains($0) }) else { return nil }
        return version
    }

    /// macOS crash reports name the user in paths and carry a per-Mac identifier; drop both.
    nonisolated static func redact(_ text: String) -> String {
        var out = text
        let user = NSUserName()
        if !user.isEmpty {
            out = out.replacingOccurrences(of: "/Users/\(user)/", with: "/Users/USER/")
            out = out.replacingOccurrences(of: "/Users/\(user)\"", with: "/Users/USER\"")
        }
        for key in ["crashReporterKey", "sleepWakeUUID", "deviceIdentifierForVendor", "userID"] {
            out = out.replacingOccurrences(of: "\"\(key)\"\\s*:\\s*(\"[^\"]*\"|[0-9]+)", with: "\"\(key)\":\"[REDACTED]\"", options: .regularExpression)
            out = out.replacingOccurrences(of: "(?m)^\(key):.*$", with: "\(key): [REDACTED]", options: .regularExpression)
        }
        // Descriptions can be prefilled with raw download errors. A subscription
        // URL may carry credentials in its path as well as in query parameters.
        out = out.replacingOccurrences(of: #"(?i)\b(?:https?|ss|ssr|trojan|vmess|vless|hysteria2?|hy2|tuic|anytls)://[^\s<>"']+"#,
                                       with: "[REDACTED-URL]", options: .regularExpression)
        out = out.replacingOccurrences(of: #"(?i)\b(password|passwd|token|secret|api[-_]?key|uuid|private[-_]?key)\s*[:=]\s*(?:"[^"\n]*"|'[^'\n]*'|[^\s,;]+)"#,
                                       with: "$1=[REDACTED]", options: .regularExpression)
        return out
    }

    /// The panic line of a core report, or the exception of an `.ips` file.
    nonisolated static func summary(of text: String, file: String) -> String {
        if let panic = panicMessage(in: text) {
            let lines = panic.components(separatedBy: "\n")
            let reason = lines.count > 1 && lines[0].hasPrefix("panicked at ") ? lines.dropFirst().joined(separator: " ") : panic
            return String(("panic: " + reason).prefix(200))
        }
        // .ips: a JSON header line, then a JSON body with "exception" and "termination".
        let lines = text.split(separator: "\n", maxSplits: 1)
        if lines.count == 2, let body = try? JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any] {
            let exception = body["exception"] as? [String: Any]
            let parts = [exception?["type"] as? String, exception?["signal"] as? String, (body["termination"] as? [String: Any])?["indicator"] as? String]
            let joined = parts.compactMap { $0 }.joined(separator: " · ")
            if !joined.isEmpty { return String(joined.prefix(200)) }
        }
        return "crash report \(file)"
    }

    // MARK: core failures

    /// The core exited abnormally. Sent only when the user chose automatic crash reports.
    /// `recentLog` is the end of the session's log, attached so the report says what led up to it.
    func coreExited(status: Int32?, reason: String?, recentLog: [String] = []) {
        guard autoSendCrashes, !Self.isEnvironmentProblem(reason) else { return }
        var report = Report(kind: "core", summary: (status.map { "core exited with status \($0)" } ?? "core process ended; exit status unavailable") + (reason.map { ": \(Self.redact($0).prefix(120))" } ?? ""))
        let log = Self.redact(recentLog.suffix(200).joined(separator: "\n"))
        // This session's own core, so its version is the app's.
        if !log.isEmpty { report.fileName = "core-log.txt"; report.coreVersion = LicenseManager.appVersion }
        Task { _ = try? await uploader(report, Data(log.utf8)) }
    }

    /// A start that failed because of this Mac's network or another app, not because of Sluice:
    /// the app already explains it, and there is nothing to fix in the core.
    nonisolated static func isEnvironmentProblem(_ reason: String?) -> Bool {
        guard let reason = reason?.lowercased() else { return false }
        return ["already used by", "another proxy app's tun", "no default route", "are you online?", "address already in use"]
            .contains { reason.contains($0) }
    }

    // MARK: diagnostics

    /// Packs the redacted diagnostics bundle and sends it with the user's description.
    func sendDiagnostics(api: APIClient?, binary: URL?, configPath: String, description: String, contact: String = "",
                         attachments: [URL] = []) async {
        guard diagnostics != .sending else { return }
        diagnostics = .sending
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("Sluice-diag-\(UUID().uuidString.prefix(8)).zip")
        defer { try? FileManager.default.removeItem(at: output) }
        do {
            let file = try await DiagnosticsExporter.writeBundle(api: api, binary: binary, configPath: configPath, output: output)
            let data = try await FeedbackAttachments.payload(diagnostics: file, attachments: attachments)
            let summary = description.split(separator: "\n").first.map { String($0.prefix(120)) } ?? ""
            let name = attachments.isEmpty ? "Sluice-diag.zip" : "Sluice-feedback.zip"
            let id = try await uploader(Report(kind: "diagnostics", summary: summary.isEmpty ? L("用户提交的诊断信息") : summary, description: description, fileName: name, contact: contact), data)
            diagnostics = .sent(id)
        } catch {
            diagnostics = .failed(error.localizedDescription)
        }
    }

    func resetDiagnostics() { if diagnostics != .sending { diagnostics = .idle } }

    /// Automatically sends only the importer's categorized counters, never source text.
    func submitImportIssues(in profile: String) async {
        let prefix = "# sluice-import-issues: "
        guard let line = profile.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }),
              let data = String(line.dropFirst(prefix.count)).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Int], !object.isEmpty,
              let payload = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        let fingerprint = "\(LicenseManager.appVersion):\(payload.base64EncodedString())"
        let key = "reports.sentImportIssues"
        var sent = defaults.stringArray(forKey: key) ?? []
        guard !sent.contains(fingerprint) else { return }
        guard (try? await uploader(Report(kind: "import-compat", summary: "Profile import compatibility"), payload)) != nil else { return }
        sent.append(fingerprint)
        defaults.set(Array(sent.suffix(32)), forKey: key)
    }

    /// Subscription entries Sluice could not use, counted by protocol or option name only
    /// (never names, servers or values), so the missing protocols that matter most come first.
    /// Sent once per distinct set of counts per app version.
    func submitSubscriptionIssues(_ counts: [String: Int]) async {
        guard !counts.isEmpty else { return }
        var object = counts
        object["format:subscription"] = 1
        guard let payload = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        let fingerprint = "\(LicenseManager.appVersion):\(payload.base64EncodedString())"
        let key = "reports.sentSubscriptionIssues"
        var sent = defaults.stringArray(forKey: key) ?? []
        guard !sent.contains(fingerprint) else { return }
        guard (try? await uploader(Report(kind: "import-compat", summary: "Subscription node compatibility"), payload)) != nil else { return }
        sent.append(fingerprint)
        defaults.set(Array(sent.suffix(32)), forKey: key)
    }

    /// A conversion that produced no usable profile, counted once per app version a day.
    func submitImportFailure() async {
        let day = Int(Date().timeIntervalSince1970 / 86400)
        let key = "reports.sentImportFailure"
        let fingerprint = "\(LicenseManager.appVersion):\(day)"
        guard defaults.string(forKey: key) != fingerprint,
              let payload = try? JSONSerialization.data(withJSONObject: ["fatal:import": 1], options: [.sortedKeys]) else { return }
        guard (try? await uploader(Report(kind: "import-compat", summary: "Profile import failure"), payload)) != nil else { return }
        defaults.set(fingerprint, forKey: key)
    }

    // MARK: upload

    /// `POST /v1/reports` with metadata in the query and the file as the body.
    nonisolated static func request(for report: Report, data: Data, base: URL, token: String?) -> URLRequest {
        var parts = URLComponents(url: base.appendingPathComponent("v1/reports"), resolvingAgainstBaseURL: false)!
        let info = ProcessInfo.processInfo.operatingSystemVersion
        parts.queryItems = [
            URLQueryItem(name: "kind", value: report.kind),
            URLQueryItem(name: "app_version", value: LicenseManager.appVersion),
            URLQueryItem(name: "core_version", value: report.coreVersion ?? (report.kind == "core" && !report.fileName.isEmpty ? "" : LicenseManager.appVersion)),
            URLQueryItem(name: "os", value: "macOS \(info.majorVersion).\(info.minorVersion).\(info.patchVersion)"),
            URLQueryItem(name: "model", value: LicenseManager.deviceModel),
            URLQueryItem(name: "summary", value: redact(report.summary)),
            URLQueryItem(name: "description", value: redact(report.description)),
            URLQueryItem(name: "file_name", value: report.fileName),
        ] + (report.contact.isEmpty ? [] : [URLQueryItem(name: "contact", value: report.contact)])
        var req = URLRequest(url: parts.url!, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(LicenseManager.appVersion, forHTTPHeaderField: "X-Sluice-Version")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = data
        return req
    }

    private static func upload(_ report: Report, _ data: Data) async throws -> String {
        let manager = LicenseManager.shared
        let req = request(for: report, data: data, base: manager.apiBase, token: manager.deviceToken)
        let (body, response) = try await URLSession.sluiceServers.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status), let id = json["id"] as? String else {
            throw APIError(message: json["message"] as? String ?? L("发送失败，请稍后再试"))
        }
        return id
    }
}

import SwiftUI
import UniformTypeIdentifiers

/// Settings › 诊断: automatic crash reports, and sending diagnostics to the Sluice team.
struct ReportsSettingsCard: View {
    @EnvironmentObject private var core: Core
    @ObservedObject private var reports = ReportCenter.shared
    @State private var composing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FeatureCard(icon: "arrow.up.doc", title: "自动发送崩溃报告",
                        detail: "Sluice 或内核崩溃后，下次启动时自动把崩溃报告发给开发者，关闭时每次都会先询问，报告不含节点、密码、配置和访问记录",
                        isOn: $reports.autoSendCrashes,
                        status: reports.autoSendCrashes ? "已开启" : "每次询问", statusOn: reports.autoSendCrashes)
            Divider().padding(.horizontal, DS.cardPadding)
            SettingsRow(icon: "paperplane", title: "发送诊断信息给开发者",
                        detail: "遇到问题时，把已脱敏的日志和配置摘要连同你的描述一起发送，方便我们排查") {
                Button(reports.diagnostics == .sending ? "正在发送…" : "描述问题并发送…", systemImage: "paperplane") {
                    reports.resetDiagnostics()
                    composing = true
                }
                .glassButton().disabled(reports.diagnostics == .sending)
            }
            switch reports.diagnostics {
            case .sent(let id):
                Label("已发送，编号 \(id)，如需跟进，请在邮件中附上这个编号", systemImage: "checkmark.circle.fill")
                    .font(DS.small).foregroundStyle(DS.ok).textSelection(.enabled)
                    .padding(.horizontal, DS.cardPadding).padding(.bottom, 14)
            case .failed(let message):
                Label("发送失败：\(message)", systemImage: "exclamationmark.triangle")
                    .font(DS.small).foregroundStyle(DS.fail).textSelection(.enabled)
                    .padding(.horizontal, DS.cardPadding).padding(.bottom, 14)
            case .idle, .sending:
                EmptyView()
            }
        }
        .sheet(isPresented: $composing) { SendDiagnosticsSheet().environmentObject(core) }
    }
}

struct SendDiagnosticsSheet: View {
    @FocusState private var descriptionFocused: Bool
    @EnvironmentObject private var core: Core
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var reports = ReportCenter.shared
    @State private var text = ""
    @State private var contact = LicenseManager.shared.claims?.email ?? ""
    @State private var attachments: [URL] = []
    @State private var choosingAttachments = false
    @State private var attachmentError: String?
    private var sending: Bool { reports.diagnostics == .sending }
    private var formError: String? {
        if let attachmentError { return attachmentError }
        if case .failed(let message) = reports.diagnostics { return L("发送失败：\(message)") }
        return nil
    }
    private var contactValid: Bool {
        let c = contact.trimmingCharacters(in: .whitespaces)
        return c.isEmpty || (c.contains("@") && !c.contains(" ") && c.count <= 254)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "paperplane", title: "发送诊断信息",
                        detail: "会附上最近的日志、崩溃报告、已脱敏的配置与网络快照，节点密码、密钥、订阅地址和服务器地址都会被遮盖")
            VStack(alignment: .leading, spacing: 6) {
                SheetLabel("遇到了什么问题？")
                TextEditor(text: $text)
                    .focused($descriptionFocused).accessibilityLabel(L("遇到了什么问题？"))
                    .font(DS.label).frame(minHeight: 110)
                    .scrollContentBackground(.hidden).padding(8)
                    .sheetWell(focused: descriptionFocused)
                    .disabled(sending)
                Text("例如：什么时候开始、做了什么操作、哪些网站或应用受影响").font(DS.small).foregroundStyle(DS.ink3)
            }
            VStack(alignment: .leading, spacing: 6) {
                SheetField(label: "联系邮箱", prompt: "name@example.com", text: $contact)
                    .sheetInvalid(!contactValid).disabled(sending)
                Text(contactValid ? "我们会通过这个邮箱回复你，留空则不回复" : "邮箱格式不正确").font(DS.small)
                    .foregroundStyle(contactValid ? DS.ink3 : DS.fail)
            }
            VStack(alignment: .leading, spacing: 6) {
                Button("添加附件…", systemImage: "paperclip") { choosingAttachments = true }
                    .glassButton()
                    .disabled(sending || attachments.count >= FeedbackAttachments.maxCount)
                ForEach(attachments, id: \.self) { url in
                    HStack {
                        Label(url.lastPathComponent, systemImage: "doc").lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Button("移除附件", systemImage: "xmark.circle") {
                            attachments.removeAll { $0 == url }
                            attachmentError = nil
                            reports.resetDiagnostics()
                        }
                        .labelStyle(.iconOnly).appHelp("移除附件")
                    }
                    .font(DS.small).disabled(sending)
                }
                Text("最多 5 个图片或文件，附件按原样发送，请先遮盖敏感信息，附件原始大小与最终报告各限 8 MB")
                    .font(DS.small).foregroundStyle(DS.ink3)
            }
            SheetFooter(error: formError, primary: sending ? "正在发送…" : "发送", enabled: !sending && contactValid,
                        cancelEnabled: !sending, cancel: { dismiss() }) {
                let description = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let email = contact.trimmingCharacters(in: .whitespaces).lowercased()
                let selected = attachments
                attachmentError = nil
                Task {
                    await reports.sendDiagnostics(api: core.state == .running ? core.api : nil, binary: core.coreBinary,
                                                  configPath: core.configPath, description: String(description.prefix(2000)),
                                                  contact: email, attachments: selected)
                    if case .sent = reports.diagnostics { dismiss() }
                }
            }
        }
        .padding(28).fittedSheet(width: 520)
        .interactiveDismissDisabled(sending)
        .fileImporter(isPresented: $choosingAttachments, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            do {
                var selected = attachments
                for url in try result.get() where !selected.contains(url) { selected.append(url) }
                guard selected.count <= FeedbackAttachments.maxCount else {
                    attachmentError = L("最多添加 5 个附件")
                    return
                }
                attachments = selected
                attachmentError = nil
                reports.resetDiagnostics()
            } catch {
                attachmentError = error.localizedDescription
            }
        }
    }
}


/// Reads `LC_UUID` from a Mach-O file, thin or universal.
enum MachO {
    static func uuids(of url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count >= 32 else { return [] }
        func be32(_ at: Int) -> UInt32 { at + 4 <= data.count ? data[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) } : 0 }
        func be64(_ at: Int) -> UInt64 { at + 8 <= data.count ? data[at..<at + 8].reduce(0) { $0 << 8 | UInt64($1) } : 0 }
        switch be32(0) {
        case 0xcafebabe, 0xcafebabf:
            let wide = be32(0) == 0xcafebabf
            let count = Int(min(be32(4), 16))
            var out = Set<String>()
            for index in 0..<count {
                let entry = 8 + index * (wide ? 32 : 20)
                let offset = wide ? Int(be64(entry + 8)) : Int(be32(entry + 8))
                if let uuid = thinUUID(data, at: offset) { out.insert(uuid) }
            }
            return out
        default:
            return thinUUID(data, at: 0).map { [$0] } ?? []
        }
    }

    private static func thinUUID(_ data: Data, at base: Int) -> String? {
        func le32(_ at: Int) -> UInt32 {
            guard at >= 0, at + 4 <= data.count else { return 0 }
            return data[at..<at + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }
        let magic = le32(base)
        guard magic == 0xfeedfacf || magic == 0xfeedface else { return nil }
        var cursor = base + (magic == 0xfeedfacf ? 32 : 28)
        for _ in 0..<min(Int(le32(base + 16)), 512) {
            let command = le32(cursor), size = Int(le32(cursor + 4))
            guard size >= 8 else { return nil }
            if command == 0x1b, cursor + 24 <= data.count {
                let bytes = Array(data[(cursor + 8)..<(cursor + 24)])
                let hex = bytes.map { String(format: "%02x", $0) }.joined()
                let parts = [hex.prefix(8), hex.dropFirst(8).prefix(4), hex.dropFirst(12).prefix(4), hex.dropFirst(16).prefix(4), hex.dropFirst(20)]
                return parts.joined(separator: "-")
            }
            cursor += size
        }
        return nil
    }
}
