import SluiceMenuKit
import AppKit
import Foundation
import SwiftUI
import SluiceHelperShared

/// A guard's apps as people know them: the apps installed here (one row each, with the parts
/// inside them that are guarded with them, such as Claude's computer use), the tools named by
/// the script or program they run (`npm:`, `script:`, `exe:`, matched whenever they run), and
/// the bundle identifiers not installed here (a preset lists every edition of an app).
struct GuardApps {
    struct App: Identifiable { let id: String; let name: String; let url: URL?; var parts: [String] = [] }
    struct Tool: Identifiable { let id: String; let name: String; let how: String }
    let installed: [App]
    let tools: [Tool]
    let missing: [String]
    /// Everything matched, for counts.
    var count: Int { installed.count + tools.count }

    /// Names for identifiers whose own name says little (`claude.app`) or that have no bundle.
    static let names: [String: String] = [
        "com.anthropic.claudefordesktop": "Claude",
        "com.anthropic.aibo.macos": "Claude Duet",
        "com.anthropic.claude-code": "Claude Code（命令行）",
        "npm:@anthropic-ai/claude-code": "Claude Code（npm 安装）",
        "exe:sluiceclaudeextension": "Sluice 的 Claude 扩展（账号与额度）",
        "com.openai.codex.cli": "Codex CLI",
        "com.openai.sky.cuaservice": "Codex 电脑操作",
        "npm:@openai/codex": "Codex CLI（npm 安装）",
        "exe:sluicecodexextension": "Sluice 的 Codex 扩展（账号与额度）",
        "com.openai.atlas": "ChatGPT Atlas",
        "npm:@google/gemini-cli": "Gemini CLI（npm 安装）",
        "com.google.antigravity": "Antigravity",
    ]

    /// What the programs inside an app's `Contents/Helpers` do, where the file name says little.
    static let helperNames: [String: String] = [
        "app-cu-helper": "电脑操作", "chrome-native-host": "浏览器连接（Claude in Chrome）", "claude-ssh-askpass": "SSH 登录",
        "Claude iOS Sim": "iOS 模拟器", "permission-fixer": "权限修复", "disclaimer": "启动器",
    ]

    /// The Team ID's vendor, for “every program signed by …”.
    static let teamVendors: [String: String] = ["Q6L2SF6YDW": "Anthropic", "2DC432GLL2": "OpenAI", "C67CF9S4VU": "Telegram"]

    @MainActor init(_ ids: [String]) {
        var installed: [App] = [], tools: [Tool] = [], missing: [String] = [], seen = Set<String>()
        for id in ids {
            if id == "com.apple.webkit.networking" {
                installed.append(App(id: id, name: L("Safari 与邮件的网页内容"), url: AppLookup.url(for: "com.apple.Safari")))
                continue
            }
            if let tool = Self.tool(id) { tools.append(tool); continue }
            guard let url = AppLookup.url(for: id) else { missing.append(id); continue }
            // Two identifiers can name one installed app; list it once.
            guard seen.insert(url.path).inserted else { continue }
            let name = Self.names[id] ?? FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            installed.append(App(id: id, name: L(name), url: url, parts: Self.parts(of: url)))
        }
        self.installed = installed; self.tools = tools; self.missing = missing
    }

    /// A tool named by what it runs, with how it is recognised.
    static func tool(_ id: String) -> Tool? {
        for (prefix, how) in [("npm:", "按运行的 npm 包识别"), ("script:", "按运行的脚本识别"), ("exe:", "按程序名识别")] where id.hasPrefix(prefix) {
            return Tool(id: id, name: L(names[id] ?? String(id.dropFirst(prefix.count))), how: L(how))
        }
        return nil
    }

    /// The helper programs inside an app, guarded with it (the core matches by the outermost app).
    static func parts(of app: URL) -> [String] {
        let folder = app.appendingPathComponent("Contents/Helpers")
        let items = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return items.filter { !$0.hasPrefix(".") }.sorted().map { item in
            let base = item.hasSuffix(".app") ? String(item.dropLast(4)) : item
            return L(helperNames[base] ?? base)
        }
    }
}

/// An app people may want to guard: a regular app running now.
struct GuardableApp: Identifiable, Hashable {
    let bundleID: String
    let name: String
    let path: String
    var id: String { bundleID }

    @MainActor static func running() -> [GuardableApp] {
        let own = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications.compactMap { app -> GuardableApp? in
            // A helper running on its own (Claude Helper, a renderer) is listed as the app it
            // belongs to, which is what the core guards.
            guard app.activationPolicy == .regular, let url = app.bundleURL,
                  let outer = outermostApp(url), let id = bundleID(ofApp: outer) ?? app.bundleIdentifier?.lowercased(),
                  id != own?.lowercased(), seen.insert(id).inserted else { return nil }
            return GuardableApp(bundleID: id, name: AppNames.appName(at: outer), path: outer.path)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The one rule for which app something is, everywhere on the app side, as the core judges
    /// a connection: the outermost `.app` on its path. Claude Helper.app inside Claude.app is
    /// Claude; a helper's own identifier never names a guarded app.
    static func outermostApp(_ url: URL) -> URL? {
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
        guard let end = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return URL(fileURLWithPath: parts[...end].joined(separator: "/"))
    }

    static func bundleID(ofApp url: URL) -> String? { Bundle(url: url)?.bundleIdentifier?.lowercased() }

    /// The bundle identifier of the outermost `.app` around an executable path.
    static func bundleID(forExecutable path: String) -> String? {
        outermostApp(URL(fileURLWithPath: path)).flatMap(bundleID(ofApp:))
    }

    /// A config name from a bundle identifier: `com.google.Chrome` → `chrome`.
    static func entryName(for bundleID: String, existing: Set<String>) -> String {
        let base = String((bundleID.split(separator: ".").last ?? "app").lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(24))
        var name = base.isEmpty ? "app" : base, n = 2
        while existing.contains(name) { name = "\(base)-\(n)"; n += 1 }
        return name
    }
}

/// Recognizes other proxy and VPN software, so the kill switch never fights it.
enum OtherProxyApps {
    /// Bundle identifiers of proxy apps (lowercased).
    static let bundles: Set<String> = [
        "com.nssurge.surge-mac", "com.west2online.clashx", "com.west2online.clashxpro", "com.metacubex.clashx.meta",
        "io.github.clash-verge-rev.clash-verge-rev", "io.github.clash-verge-rev.clash-verge-rev.dev", "com.github.clash-verge-rev.clash-verge-rev",
        "ws.stash.app.mac", "com.liguangming.shadowrocket", "com.crossutility.quantumult-x", "com.yanue.v2rayu",
        "net.qiuyuzhou.shadowsocksx-ng", "io.nekoray", "com.v2raytun.macos", "com.follow.clash", "party.mihomo.app",
        "app.hiddify.com", "io.nekohasekai.sfavt", "io.nekohasekai.sfm", "com.proxyman.nsproxy", "com.xk72.charles",
        "com.cloudflare.1dot1dot1dot1.macos", "com.nssurge.surge-mac.setapp", "com.loon0x00.loon", "com.v2rayx.v2rayx",
        "com.netease.uu", "app.v2box", "com.flclash.app", "org.outline.macos.client",
    ]
    /// Words in an app's name that mark proxy software when its identifier is not listed.
    static let keywords = ["surge", "clash", "stash", "shadowrocket", "quantumult", "v2ray", "xray", "sing-box", "singbox",
                           "hiddify", "mihomo", "nekoray", "nekobox", "shadowsocks", "trojan", "loon", "proxyman", "charles"]

    /// Proxy apps among running ones, as (bundle id, name) pairs, by name, without duplicates.
    static func running(_ apps: [(String?, String?)]) -> [String] {
        var names: [String] = []
        for (bundle, name) in apps {
            let id = bundle?.lowercased() ?? ""
            if id.hasPrefix("dev.sluice") { continue }
            let lower = name?.lowercased() ?? ""
            guard bundles.contains(id) || keywords.contains(where: { lower.contains($0) }) else { continue }
            let shown = (name?.isEmpty == false ? name : bundle) ?? ""
            if !shown.isEmpty, !names.contains(shown) { names.append(shown) }
        }
        return names
    }

    /// Connected VPN and packet-tunnel services from `scutil --nc list`, by their display names
    /// (Sluice's own tunnel excluded).
    static func connectedTunnels(_ list: String) -> [String] {
        list.split(separator: "\n").compactMap { line -> String? in
            guard line.contains("(Connected)") else { return nil }
            guard let open = line.firstIndex(of: "\""), let close = line[line.index(after: open)...].firstIndex(of: "\"") else { return nil }
            let name = String(line[line.index(after: open)..<close])
            if name.isEmpty || line.lowercased().contains("dev.sluice") || name.lowercased().hasPrefix("sluice") { return nil }
            return name
        }
    }

    static func scutilList() -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        process.arguments = ["--nc", "list"]
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Where an app is installed and its icon, remembered for a minute: the guard page and the
/// desktop cards redraw every few seconds, and LaunchServices is not free.
enum AppLookup {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var urls: [String: (Date, URL?)] = [:]
    nonisolated(unsafe) private static var icons: [String: NSImage] = [:]

    static func url(for bundleID: String) -> URL? {
        lock.lock()
        if let (time, url) = urls[bundleID], time.timeIntervalSinceNow > -60 { lock.unlock(); return url }
        lock.unlock()
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        lock.lock()
        if urls.count >= 512 { urls.removeAll(keepingCapacity: true) }
        urls[bundleID] = (Date(), url); lock.unlock()
        return url
    }

    static func icon(_ path: String) -> NSImage {
        lock.lock()
        if let hit = icons[path] { lock.unlock(); return hit }
        lock.unlock()
        // A program outside any app shows its stand-in (Terminal, System Settings…), not the blank executable.
        let outside = !path.split(separator: "/").contains { $0.hasSuffix(".app") }
        let icon = (outside ? AppNames.standInIcon(process: (path as NSString).lastPathComponent, path: path) : nil)
            ?? NSWorkspace.shared.icon(forFile: path)
        lock.lock()
        if icons.count > 256 { icons.removeAll() }
        icons[path] = icon
        lock.unlock()
        return icon
    }
}
