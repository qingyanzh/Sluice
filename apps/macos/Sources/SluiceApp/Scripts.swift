import SluiceMenuKit
import Foundation
import AppKit
import UserNotifications

struct ScriptRunStatus: Decodable, Equatable {
    let name: String
    let type: String
    let time_ms: UInt64
    let ms: UInt64
    let outcome: String
    var error: String?
    var notes: [String] = []
    var detailTitle: String { "\(name) · \(type) · \(DisplayFormat.elapsed(milliseconds: Int64(clamping: ms))) · \(outcomeLabel)" }
    var accessibilityDetails: String { ([detailTitle] + [error].compactMap { $0 } + notes).joined(separator: "\n") }
    var outcomeLabel: String { switch outcome { case "done": L("已完成"); case "skipped": L("已跳过"); case "error": L("失败"); default: outcome } }
}

struct ScriptStatus: Decodable, Identifiable, Equatable {
    let name: String
    let type: String
    let path: String
    var enabled: Bool
    var pattern: String?
    var cronexp: String?
    var event_name: String?
    var hash: String?
    var error: String?
    var last: ScriptRunStatus?
    /// Its latest runs, newest first (at most 20, kept across reloads; older cores send none).
    var history: [ScriptRunStatus]? = nil
    var id: String { name }
    var condition: String { pattern ?? cronexp ?? event_name ?? "" }
    var canRun: Bool { type == "cron" && enabled }
    var lastError: String? { last?.error ?? error }
    var lastDate: Date? { last.map { Date(timeIntervalSince1970: Double($0.time_ms) / 1000) } }
    var typeLabel: String {
        switch type {
        case "http-request": L("HTTP 请求")
        case "http-response": L("HTTP 响应")
        case "rule": L("规则脚本")
        case "dns": "DNS"
        case "event": L("事件")
        case "cron": L("定时")
        default: type
        }
    }
}
struct ScriptCatalog: Decodable { let enabled: Bool; let scripts: [ScriptStatus] }

/// Text edits keep every other option, quoted argument, comment and section intact.
enum ScriptProfile {
    static func entries(in text: String) -> [ScriptStatus] {
        ConfigText.lines(of: "Script", in: text).compactMap { line in
            guard let eq = line.firstIndex(of: "=") else { return nil }
            let name = line[..<eq].trimmingCharacters(in: .whitespaces)
            let parts = ModuleEntry.split(String(line[line.index(after: eq)...]))
            var options: [String: String] = [:]
            for part in parts {
                guard let eq = part.firstIndex(of: "=") else { continue }
                options[part[..<eq].trimmingCharacters(in: .whitespaces)] = String(part[part.index(after: eq)...]).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
            guard !name.isEmpty, let type = options["type"], let path = options["script-path"] else { return nil }
            return ScriptStatus(name: name, type: type, path: path, enabled: options["enabled"] != "false",
                                pattern: options["pattern"], cronexp: options["cronexp"], event_name: options["event-name"])
        }
    }
    static func enabled(in text: String) -> Bool { !ConfigText.lines(of: "General", in: text).contains { line in let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }; return parts == ["scripting", "false"] } }
    static func setting(_ name: String, enabled: Bool, in text: String) -> String? {
        var section = ""
        var lines = text.components(separatedBy: "\n")
        for (index, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { section = line; continue }
            guard section == "[Script]", !line.hasPrefix("#"), !line.hasPrefix(";"), let eq = line.firstIndex(of: "="), line[..<eq].trimmingCharacters(in: .whitespaces) == name else { continue }
            var parts = ModuleEntry.split(String(line[line.index(after: eq)...]))
            parts.removeAll { $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) == "enabled" }
            parts.append("enabled=\(enabled)")
            lines[index] = "\(name) = " + parts.joined(separator: ", ")
            return lines.joined(separator: "\n")
        }
        return nil
    }
}

extension APIClient {
    func scripts() async throws -> ScriptCatalog { try JSONDecoder().decode(ScriptCatalog.self, from: await requestData("GET", "/v1/scripts")) }
    func scriptNotifications() async throws -> [ScriptNotification] { try JSONDecoder().decode([ScriptNotification].self, from: await requestData("GET", "/v1/scripts/notifications")) }
    func runScript(_ name: String) async throws -> ScriptRunStatus {
        try JSONDecoder().decode(ScriptRunStatus.self, from: await requestData("POST", "/v1/scripts/\(ModuleEntry.encode(name))/run", timeout: 310))
    }
    func setScript(_ name: String, enabled: Bool) async throws { _ = try await requestData("POST", "/v1/scripts/\(ModuleEntry.encode(name))/enabled?enabled=\(enabled)") }
}

extension Core {
    func refreshScripts() async {
        if state == .running, let api {
            let path = configPath, generation = controlGeneration
            do {
                let catalog = try await api.scripts()
                guard acceptsControlReply(path: path, generation: generation) else { return }
                scriptStatus = catalog.scripts; scriptingEnabled = catalog.enabled
            } catch {
                guard acceptsControlReply(path: path, generation: generation) else { return }
                fail(L("读取脚本"), error)
            }
        } else {
            scriptStatus = ScriptProfile.entries(in: readConfig()); scriptingEnabled = ScriptProfile.enabled(in: readConfig())
            await loadNodeCatalog(force: true)
        }
    }
    func setScripting(_ on: Bool) async -> String? {
        let text = readConfig()
        let error = Core.explain(await saveConfig(ConfigText.setGeneral("scripting", String(on), in: text), expected: text), as: "脚本设置未保存")
        await refreshScripts(); return error
    }
    func setScript(_ name: String, enabled: Bool) async -> String? {
        let text = readConfig()
        if let updated = ScriptProfile.setting(name, enabled: enabled, in: text) {
            let error = Core.explain(await saveConfig(updated, expected: text), as: "脚本设置未保存")
            await refreshScripts(); return error
        }
        guard let api, state == .running else { return L("模块脚本的开关在内核运行时可用") }
        do { try await api.setScript(name, enabled: enabled); await refreshScripts(); return nil }
        catch { return error.localizedDescription }
    }
    func runScript(_ name: String) async -> String? {
        guard state == .running, let api else { return L("脚本在内核运行时执行") }
        do { let result = try await api.runScript(name); await refreshScripts(); return result.error }
        catch { return error.localizedDescription }
    }
    func refreshScriptNotifications(_ api: APIClient) async {
        guard let notifications = try? await api.scriptNotifications() else { return }
        for notification in notifications { receiveScriptNotification(notification) }
    }
    func receiveScriptNotification(_ notification: ScriptNotification) {
        var inbox = ScriptNotificationInbox(seen: preferences.stringArray(forKey: ScriptNotificationInbox.key) ?? [])
        guard inbox.accept(notification) else { return }
        preferences.set(inbox.seen, forKey: ScriptNotificationInbox.key)
        let action = notification.safeURL.map { url in AppEventAction(title: notification.options?.text ?? L("打开链接")) { NSWorkspace.shared.open(url) } }
        events.post(NoticeCatalog.scriptNotification(id: notification.id, title: notification.title, subtitle: notification.subtitle, body: notification.body),
                    action: action, now: Date(timeIntervalSince1970: Double(notification.time_ms) / 1000))
        ScriptNotificationPresenter.shared.deliver(notification)
    }
}

struct ScriptNotification: Decodable, Equatable {
    struct Options: Decodable, Equatable {
        var url: String?
        var action: String?
        var text: String?
        var sound: Bool?
        var autoDismiss: Bool?
        enum CodingKeys: String, CodingKey { case url, action, text, sound; case autoDismiss = "auto-dismiss" }
        init(from decoder: Decoder) throws {
            let f = try decoder.container(keyedBy: CodingKeys.self)
            url = try f.decodeIfPresent(String.self, forKey: .url); action = try f.decodeIfPresent(String.self, forKey: .action)
            text = try f.decodeIfPresent(String.self, forKey: .text)
            sound = (try? f.decode(Bool.self, forKey: .sound)) ?? (try? f.decode(String.self, forKey: .sound)).map { !$0.isEmpty }
            autoDismiss = try? f.decode(Bool.self, forKey: .autoDismiss)
        }
    }
    let id: String
    let time_ms: UInt64
    let script: String
    let title: String
    let subtitle: String
    let body: String
    var options: Options?
    var safeURL: URL? {
        guard let text = options?.url, let url = URL(string: text), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }
    static func decode(_ frame: SSEFrame) throws -> Self? { frame.event == "notification" ? try JSONDecoder().decode(Self.self, from: Data(frame.data.utf8)) : nil }
}
struct ScriptNotificationInbox {
    static let key = "scripts.notifications.seen"
    var seen: [String] = []
    mutating func accept(_ notification: ScriptNotification) -> Bool {
        guard !seen.contains(notification.id) else { return false }
        seen.append(notification.id); seen = Array(seen.suffix(250)); return true
    }
}

/// Notification callbacks only open HTTP(S) links after the person clicks.
final class ScriptNotificationPresenter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = ScriptNotificationPresenter()
    @MainActor func deliver(_ note: ScriptNotification) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current(); center.delegate = self
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent(); content.title = note.title; content.subtitle = note.subtitle; content.body = note.body
            if note.options?.sound != false { content.sound = .default }
            if let url = note.safeURL { content.userInfo = ["url": url.absoluteString] }
            try? await center.add(UNNotificationRequest(identifier: "script.\(note.id)", content: content, trigger: nil))
            if note.options?.autoDismiss == true { try? await Task.sleep(for: .seconds(5)); center.removeDeliveredNotifications(withIdentifiers: ["script.\(note.id)"]) }
        }
    }
    /// A Claude quota alert; clicking it asks to switch to the suggested account.
    @MainActor func deliverClaudeQuota(title: String, body: String, target: String?) {
        deliverQuota(service: .claude, title: title, body: body, target: target)
    }
    /// A quota alert; clicking it asks to switch to the suggested account of that service.
    @MainActor func deliverQuota(service: AccountTool, title: String, body: String, target: String?) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current(); center.delegate = self
        let (identifier, switchKey) = service == .claude ? ("claudeQuota", "claudeSwitch") : ("codexQuota", "codexSwitch")
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent(); content.title = title; content.body = body; content.sound = .default
            if let target { content.userInfo = [switchKey: target] }
            try? await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        }
    }
    /// A new version of Sluice; clicking it opens the update.
    @MainActor func deliverUpdate(version: String, downloaded: Bool) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current(); center.delegate = self
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            // An update can wait: a quiet banner, no sound (12-12).
            let content = UNMutableNotificationContent()
            content.title = downloaded ? L("Sluice \(version) 已下载") : L("Sluice \(version) 可用")
            content.body = downloaded ? L("点按以立即安装，或在退出 Sluice 时自动安装") : L("点按查看更新内容")
            content.userInfo = ["update": true]
            try? await center.add(UNNotificationRequest(identifier: "update", content: content, trigger: nil))
        }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.notification.request.content.userInfo["update"] != nil, response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            Task { @MainActor in Updater.shared.openFromNotification() }
        }
        if let target = response.notification.request.content.userInfo["claudeSwitch"] as? String,
           response.actionIdentifier == UNNotificationDefaultActionIdentifier, OptionalFeature.accounts.isOn() {
            Task { @MainActor in ClaudeDesktopSwitch.shared.confirmAndSwitch(to: target) }
        }
        if let target = response.notification.request.content.userInfo["codexSwitch"] as? String,
           response.actionIdentifier == UNNotificationDefaultActionIdentifier, OptionalFeature.accounts.isOn() {
            Task { @MainActor in CodexDesktopSwitch.confirmAndSwitch(to: target) }
        }
        if let text = response.notification.request.content.userInfo["url"] as? String, let url = URL(string: text), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil {
            Task { @MainActor in NSWorkspace.shared.open(url) }
        }
        completionHandler()
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) { completionHandler([.banner, .sound]) }
}
