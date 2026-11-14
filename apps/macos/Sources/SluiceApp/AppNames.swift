import AppKit

/// How an app is named in Sluice. The core reports executable names ("WeChat",
/// "Google Chrome Helper"); people know apps by their display name. In the Chinese
/// interface an app made for Chinese users shows its Chinese name (微信), and every
/// other app, Apple's included, keeps its English name (Safari, Google Chrome). The
/// English interface always uses English names.
enum AppNames {
    nonisolated(unsafe) private static var cache: [String: String] = [:]
    private static let lock = NSLock()
    nonisolated(unsafe) private static var icons: [String: NSImage] = [:]
    /// Executable paths the core reported, by process name. Lists keep passing names;
    /// a known path finds the app bundle even when the app is no longer running.
    nonisolated(unsafe) private static var paths: [String: String] = [:]

    /// The client key for Sluice's own requests (subscriptions, rule sets, probes).
    static let internalClient = "\u{2063}sluice-internal"

    /// The client key for requests from a process on this Mac that the core may not see
    /// (another user's, usually a system service) while it runs as the user.
    static let systemClient = "\u{2063}sluice-system"

    /// Why a client is named as it is, for its tooltip; nil when its path says it.
    static func explanation(_ process: String?) -> String? {
        if process == systemClient {
            return L("以其他用户身份运行的进程，多为系统服务（如推送、iCloud）；只开系统代理时内核以当前用户运行，macOS 不让它看到这些进程；开启增强模式后可以识别")
        }
        if device(process) != nil { return L("局域网中的其他设备经 Sluice 上网") }
        return nil
    }

    /// The client key prefix for requests from another device on the network (no local process).
    static let devicePrefix = "\u{2063}device:"

    /// The process key a connection is listed under, remembering its path for icons and names.
    /// A request with no local process that came from another device is listed under that device.
    static func client(name: String?, path: String?, ownRequest: Bool, src: String? = nil, hidden: Bool = false) -> String? {
        if ownRequest && (name ?? "").isEmpty { return internalClient }
        let name = (name?.isEmpty == false ? name : path.flatMap { $0.split(separator: "/").last.map(String.init) })
        if name == nil, let device = remoteDevice(src) { return devicePrefix + device }
        if name == nil, hidden { return systemClient }
        if let name, let path, !path.isEmpty {
            lock.lock()
            if paths[name] != path { paths[name] = path; cache[name] = nil; icons[name] = nil }
            lock.unlock()
        }
        return name
    }

    static func isInternal(_ process: String?) -> Bool { process == internalClient }

    /// The device address behind a client key from [`client`], if it is one.
    static func device(_ process: String?) -> String? {
        guard let process, process.hasPrefix(devicePrefix) else { return nil }
        return String(process.dropFirst(devicePrefix.count))
    }

    /// The IP of a client socket address that belongs to another device: not loopback, not the
    /// enhanced-mode tunnel (fake-IP range), and not one of this Mac's own addresses.
    static func remoteDevice(_ src: String?) -> String? {
        guard var host = src, !host.isEmpty else { return nil }
        if host.hasPrefix("[") { host = String(host.dropFirst().prefix { $0 != "]" }) }
        else if host.filter({ $0 == ":" }).count == 1, let colon = host.lastIndex(of: ":") { host = String(host[..<colon]) }
        if host.hasPrefix("::ffff:") { host = String(host.dropFirst(7)) }
        if host == "::1" || host.hasPrefix("127.") || host == "localhost" || host.hasPrefix("fe80:") { return nil }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4, parts[0] == 198, parts[1] == 18 || parts[1] == 19 { return nil }
        if localAddresses().contains(host) { return nil }
        return host
    }

    nonisolated(unsafe) private static var ownAddresses: (Date, Set<String>) = (.distantPast, [])

    private static func localAddresses() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        if ownAddresses.0.timeIntervalSinceNow > -30 { return ownAddresses.1 }
        var found = Set<String>()
        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0, let first = list {
            var item: UnsafeMutablePointer<ifaddrs>? = first
            while let entry = item {
                if let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) || addr.pointee.sa_family == UInt8(AF_INET6) {
                    var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let length = socklen_t(addr.pointee.sa_family == UInt8(AF_INET) ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
                    if getnameinfo(addr, length, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let text = String(cString: name)
                        found.insert(String(text.split(separator: "%").first ?? Substring(text)))
                    }
                }
                item = entry.pointee.ifa_next
            }
            freeifaddrs(first)
        }
        ownAddresses = (Date(), found)
        return found
    }

    static func icon(_ process: String?) -> NSImage {
        let key = process ?? ""
        lock.lock(); defer { lock.unlock() }
        if let hit = icons[key] { return hit }
        let icon: NSImage
        if key == internalClient { icon = NSApp.applicationIconImage }
        else if key.hasPrefix(devicePrefix) { icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)! }
        else if key == systemClient { icon = NSImage(systemSymbolName: "gearshape.2", accessibilityDescription: nil)! }
        else if let path = paths[key] {
            // The outermost app bundle on the path, or the executable itself for tools.
            let url = URL(fileURLWithPath: path)
            let app = containingApplicationURL(url)
            icon = NSWorkspace.shared.icon(forFile: app.pathExtension == "app" ? app.path : path)
        } else {
            icon = process.flatMap { application(for: $0)?.icon }
                ?? NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)!
        }
        icons[key] = icon
        return icon
    }

    static func display(_ process: String?) -> String {
        guard let process, !process.isEmpty else { return L("未识别应用") }
        if process == internalClient { return L("Sluice 内部") }
        if let device = device(process) { return L("设备 \(device)") }
        if process == systemClient { return L("系统进程") }
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[process] { return hit }
        let name = resolve(process) ?? process
        cache[process] = name
        return name
    }

    /// The executable path the core reported for `process`, if any.
    static func path(_ process: String?) -> String? {
        guard let process else { return nil }
        lock.lock(); defer { lock.unlock() }
        return paths[process]
    }

    private static func resolve(_ process: String) -> String? {
        // A known path: the bundle that contains it, running or not.
        if let path = paths[process] {
            let app = containingApplicationURL(URL(fileURLWithPath: path))
            if app.pathExtension == "app", let bundle = Bundle(url: app) { return name(of: bundle, fallback: process) }
            return nil
        }
        guard let app = application(for: process), let url = app.bundleURL, let bundle = Bundle(url: url) else { return nil }
        return name(of: bundle, fallback: app.localizedName ?? process)
    }

    /// The name people know an app bundle by (Chinese for apps made for Chinese users, in the
    /// Chinese interface), as everywhere else in Sluice.
    static func appName(at url: URL) -> String {
        let fallback = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        guard let bundle = Bundle(url: url) else { return fallback }
        return name(of: bundle, fallback: fallback)
    }

    private static func name(of bundle: Bundle, fallback process: String) -> String {
        let info = bundle.infoDictionary ?? [:]
        let base = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? process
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
        let parents = apps.filter { app in
            guard let url = app.bundleURL else { return false }
            return containingApplicationURL(url) == url
        }
        if let parent = parents.filter({ app in
            guard let executable = app.executableURL?.lastPathComponent, executable.count > 2 else { return false }
            return process == executable || process.hasPrefix(executable + " ") || app.localizedName == process
        }).max(by: { ($0.executableURL?.lastPathComponent.count ?? 0) < ($1.executableURL?.lastPathComponent.count ?? 0) }) { return parent }
        if let exact = apps.first(where: { $0.executableURL?.lastPathComponent == process || $0.localizedName == process }) {
            if let url = exact.bundleURL,
               let parent = parents.first(where: { $0.bundleURL == containingApplicationURL(url) }) { return parent }
            return exact
        }
        return nil
    }

    /// Nested helper bundles inherit the outer app's identity.
    static func containingApplicationURL(_ url: URL) -> URL {
        var result = URL(fileURLWithPath: "/", isDirectory: true)
        for part in url.pathComponents where part != "/" {
            result.appendPathComponent(part)
            if part.hasSuffix(".app") { return result }
        }
        return url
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
