import AppKit

/// How an app is named in Sluice. The core reports executable names ("WeChat",
/// "Google Chrome Helper"); people know apps by their display name. In the Chinese
/// interface an app made for Chinese users shows its Chinese name (微信), and every
/// other app, Apple's included, keeps its English name (Safari, Google Chrome). The
/// English interface always uses English names.
enum AppNames {
    nonisolated(unsafe) private static var cache: [String: String] = [:]
    private static let lock = NSLock()

    static func display(_ process: String?) -> String {
        guard let process, !process.isEmpty else { return L("未识别应用") }
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[process] { return hit }
        let name = resolve(process) ?? process
        cache[process] = name
        return name
    }

    private static func resolve(_ process: String) -> String? {
        guard let app = application(for: process), let url = app.bundleURL, let bundle = Bundle(url: url) else { return nil }
        let info = bundle.infoDictionary ?? [:]
        let base = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? app.localizedName ?? process
        let english = localizedName(bundle, ["en", "English", "en_US", "en-US"]) ?? base
        guard !Localization.isEnglish else { return english }
        let isApple = bundle.bundleIdentifier?.hasPrefix("com.apple.") ?? false
        if !isApple, let chinese = localizedName(bundle, ["zh-Hans", "zh_CN", "zh-CN", "zh_Hans", "zh-Hans-CN"]),
           chinese != english, chinese.unicodeScalars.contains(where: Localization.isIdeograph) {
            return chinese
        }
        // An app named only in Chinese keeps that name.
        return base.unicodeScalars.contains(where: Localization.isIdeograph) && !isApple ? base : english
    }

    /// The running app behind a process; helper processes belong to their main app.
    private static func application(for process: String) -> NSRunningApplication? {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleURL != nil }
        if let exact = apps.first(where: { $0.executableURL?.lastPathComponent == process || $0.localizedName == process }) { return exact }
        return apps.filter { app in
            guard let executable = app.executableURL?.lastPathComponent, executable.count > 2 else { return false }
            return process.hasPrefix(executable + " ")
        }.max { ($0.executableURL?.lastPathComponent.count ?? 0) < ($1.executableURL?.lastPathComponent.count ?? 0) }
    }

    /// CFBundleDisplayName or CFBundleName from InfoPlist.strings or InfoPlist.loctable.
    private static func localizedName(_ bundle: Bundle, _ localizations: [String]) -> String? {
        for localization in localizations {
            if let url = bundle.url(forResource: "InfoPlist", withExtension: "strings", subdirectory: nil, localization: localization),
               let strings = NSDictionary(contentsOf: url) as? [String: Any],
               let name = (strings["CFBundleDisplayName"] ?? strings["CFBundleName"]) as? String, !name.isEmpty {
                return name
            }
        }
        if let url = bundle.url(forResource: "InfoPlist", withExtension: "loctable"),
           let table = NSDictionary(contentsOf: url) as? [String: [String: Any]] {
            for localization in localizations {
                if let entry = table[localization], let name = (entry["CFBundleDisplayName"] ?? entry["CFBundleName"]) as? String, !name.isEmpty {
                    return name
                }
            }
        }
        return nil
    }
}
