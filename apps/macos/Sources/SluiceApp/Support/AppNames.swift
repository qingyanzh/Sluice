import AppKit
import UniformTypeIdentifiers

/// How an app is named in Sluice. The core reports executable names ("WeChat",
/// "Google Chrome Helper"); people know apps by their display name. In the Chinese
/// interface an app made for Chinese users shows its Chinese name (微信), and every
/// other app, Apple's included, keeps its English name (Safari, Google Chrome). The
/// English interface always uses English names.
enum AppNames {
    nonisolated(unsafe) private static var cache: [String: String] = [:]
    private static let lock = NSLock()
    nonisolated(unsafe) private static var icons: [String: NSImage] = [:]
    nonisolated(unsafe) private static var guessedIcons: [String: (Date, NSImage)] = [:]
    /// Executable paths the core reported, by process name. Lists keep passing names;
    /// a known path finds the app bundle even when the app is no longer running.
    nonisolated(unsafe) private static var paths: [String: String] = [:]
    /// Each client's app (`ApplicationRequestFilter.owner`), worked out once: it reads bundles on
    /// disk. Dropped with the name when the path known for a process name changes.
    nonisolated(unsafe) private static var owners: [String: ApplicationOwner] = [:]

    /// Forgets the names and owners worked out so far (they are in the language of the moment):
    /// English snapshots clear it on entry and exit so no Chinese name shows in them, and no
    /// English one stays for later fixtures.
    static func resetNames() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll()
        owners.removeAll()
    }

    /// The client key for Sluice's own requests (subscriptions, rule sets, probes).
    static let internalClient = "\u{2063}sluice-internal"

    /// The client key for requests from a process on this Mac that the core may not see
    /// (another user's, usually a system service) while it runs as the user.
    static let systemClient = "\u{2063}sluice-system"

    /// Why a client is named as it is, for its tooltip; nil when its path says it.
    static func explanation(_ process: String?) -> String? {
        if process == systemClient {
            return L("以其他用户身份运行的进程，多为系统服务（如推送、iCloud）。仅开启系统代理时，内核以当前用户身份运行，无法识别这些进程，开启增强模式后可识别")
        }
        if device(process) != nil { return L("局域网中的其他设备经 Sluice 访问网络") }
        return nil
    }

    /// The client key prefix for requests from another device on the network (no local process).
    static let devicePrefix = "\u{2063}device:"

    /// The process key a connection is listed under, remembering its path for icons and names.
    /// A request with no local process that came from another device is listed under that device.
    static func client(name: String?, path: String?, ownRequest: Bool, src: String? = nil, hidden: Bool = false, pid: Int? = nil) -> String? {
        if ownRequest && (name ?? "").isEmpty { return internalClient }
        var name = (name?.isEmpty == false ? name : path.flatMap { $0.split(separator: "/").last.map(String.init) })
        // An interpreter (node, python…) is the script it runs: listed under both, so
        // Gemini CLI and another node tool are told apart.
        if let interpreter = name, let pid, interpreters.contains(interpreter.lowercased()), let script = script(of: pid) {
            name = interpreter + scriptSeparator + script
        }
        if name == nil, let device = remoteDevice(src) { return devicePrefix + device }
        if name == nil, hidden { return systemClient }
        if let name, let path, !path.isEmpty {
            lock.lock()
            if paths[name] != path { paths[name] = path; cache[name] = nil; icons[name] = nil; owners[name] = nil }
            paths[path] = path
            lock.unlock()
        }
        return name
    }

    static func identity(_ process: String?, path: String?) -> String? {
        guard let path, !path.isEmpty else { return process }
        let key = process.flatMap { value in value.range(of: scriptSeparator).map { path + value[$0.lowerBound...] } } ?? path
        lock.lock(); paths[key] = path; lock.unlock()
        return key
    }

    static func isInternal(_ process: String?) -> Bool { process == internalClient }

    /// The cached owner of `client`, made by `make` (outside the lock: it reads names, which lock).
    static func owner(_ client: String, make: () -> ApplicationOwner) -> ApplicationOwner {
        lock.lock(); let hit = owners[client]; lock.unlock()
        if let hit { return hit }
        let made = make()
        lock.lock(); if owners.count > 4096 { owners.removeAll() }; owners[client] = made; lock.unlock()
        return made
    }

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
                        let text = String(cBuffer: name)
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

    /// The app whose icon stands for a system service (its own is the blank executable icon).
    static let serviceIcons: [String: String] = [
        "com.apple.geod": "com.apple.Maps", "timed": "com.apple.clock", "parsecd": "com.apple.Spotlight",
        "trustd": "com.apple.Passwords", "ocspd": "com.apple.Passwords", "secd": "com.apple.Passwords",
        "AddressBookSourceSync": "com.apple.AddressBook", "contactsd": "com.apple.AddressBook",
        "amsaccountsd": "com.apple.AppStore", "amsengagementd": "com.apple.AppStore", "amsondevicestoraged": "com.apple.AppStore",
        "storedownloadd": "com.apple.AppStore", "commerce": "com.apple.AppStore", "appstoreagent": "com.apple.AppStore",
        "cloudd": "com.apple.finder", "bird": "com.apple.finder", "fileproviderd": "com.apple.finder",
        "mDNSResponder": "com.apple.systempreferences", "apsd": "com.apple.systempreferences",
        "nsurlsessiond": "com.apple.systempreferences", "syspolicyd": "com.apple.systempreferences",
        "softwareupdated": "com.apple.systempreferences", "mobileassetd": "com.apple.systempreferences",
        "akd": "com.apple.systempreferences", "com.apple.WebKit.Networking": "com.apple.Safari",
        "IMDPersistenceAgent": "com.apple.MobileSMS", "imagent": "com.apple.MobileSMS", "identityservicesd": "com.apple.MobileSMS",
        "assistantd": "com.apple.siri.launcher", "suggestd": "com.apple.Spotlight", "photoanalysisd": "com.apple.Photos",
        "cloudphotod": "com.apple.Photos", "mediaanalysisd": "com.apple.Photos", "remindd": "com.apple.reminders",
        "calaccessd": "com.apple.iCal", "weatherd": "com.apple.weather", "newsd": "com.apple.news", "itunescloudd": "com.apple.Music",
    ]

    /// A program outside any app gets a real icon: a known service its app's, the rest of
    /// the system System Settings', and command-line tools Terminal's.
    /// What an app with no icon of its own wears: nothing, its name alone in the icon's place
    /// (the system's blank tile read as a missing image, a dashed square or a window symbol as an
    /// empty checkbox beside the name; 12-19). Clear, so the names still line up.
    static let unknownIcon = NSImage(size: NSSize(width: 32, height: 32))

    static func standInIcon(process: String, path: String) -> NSImage? {
        let name = process.components(separatedBy: scriptSeparator).first ?? process
        let app: String
        if let known = serviceIcons[name] ?? serviceIcons[path.split(separator: "/").last.map(String.init) ?? ""] { app = known }
        else if process.contains(scriptSeparator) || interpreters.contains(name.lowercased()) { app = "com.apple.Terminal" }
        else if ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"].contains(where: path.hasPrefix) { app = "com.apple.systempreferences" }
        else { app = "com.apple.Terminal" }   // /usr/bin, Homebrew, developer tools, a home folder
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app)
                ?? (app == "com.apple.Spotlight" ? URL(fileURLWithPath: "/System/Library/CoreServices/Spotlight.app") : nil) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    /// Command-line products shipped as a bundle inside another app (or in Sluice's own
    /// folder), named and drawn as the product people know rather than the app around them.
    static let nestedProducts: [String: (name: String, owner: String)] = [
        "com.anthropic.claude-code": ("Claude Code", "com.anthropic.claudefordesktop"),
        "com.openai.codex.cli": ("Codex CLI", "com.openai.codex"),
    ]

    /// The innermost app bundle on a path that is one of `nestedProducts`.
    static func nestedProduct(on path: String) -> (name: String, owner: String, bundle: URL)? {
        var url = URL(fileURLWithPath: "/", isDirectory: true)
        var found: (String, String, URL)?
        for part in URL(fileURLWithPath: path).pathComponents where part != "/" {
            url.appendPathComponent(part)
            guard part.hasSuffix(".app"), let id = Bundle(url: url)?.bundleIdentifier?.lowercased(),
                  let product = nestedProducts[id] else { continue }
            found = (product.name, product.owner, url)
        }
        return found
    }

    /// A developer tool inside an app's `Contents/Developer` (git in Xcode) is the tool, not the app.
    static func isDeveloperTool(_ path: String) -> Bool {
        path.contains(".app/Contents/Developer/")
    }

    /// The app a background program outside any bundle belongs to, by the folder it lives in
    /// (`/Library/Application Support/Lemon/LemonDaemon` → Tencent Lemon).
    static func vendorApplication(for path: String) -> URL? {
        let parts = path.split(separator: "/").map(String.init)
        guard let support = parts.firstIndex(of: "Application Support"), support + 2 < parts.count else { return nil }
        let vendor = parts[support + 1].lowercased()
        guard vendor.count >= 3, vendor != "sluice" else { return nil }
        let apps = (try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? []
        return apps.filter { $0.hasSuffix(".app") }
            .first { $0.lowercased().dropLast(4).split(separator: " ").contains { $0 == vendor } }
            .map { URL(fileURLWithPath: "/Applications/" + $0) }
    }

    /// Sluice's own icon; a development build run from the command line has none of its own,
    /// so it borrows the installed app's.
    /// Read through `NSWorkspace`, not `NSApp`: the icon cache asks for it off the main thread.
    static var sluiceIcon: NSImage {
        if Bundle.main.bundleURL.pathExtension == "app" { return NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath) }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.sluice.Sluice") { return NSWorkspace.shared.icon(forFile: url.path) }
        return NSImage(named: NSImage.applicationIconName) ?? NSWorkspace.shared.icon(for: .application)
    }

    /// Programs whose own bundle has no icon take their maker's: Claude Code (a `claude.app`
    /// with none) shows Claude's, Sluice's own extensions show Sluice's.
    private static func borrowedIcon(for path: String, app: URL) -> NSImage? {
        if let product = nestedProduct(on: path) {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: product.owner) {
                return NSWorkspace.shared.icon(forFile: url.path)
            }
            return NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
        }
        if app.pathExtension != "app", path.contains("/Application Support/Sluice/") { return sluiceIcon }
        if isDeveloperTool(path) { return standInIcon(process: URL(fileURLWithPath: path).lastPathComponent, path: path) }
        if app.pathExtension != "app", let vendor = vendorApplication(for: path) { return NSWorkspace.shared.icon(forFile: vendor.path) }
        guard app.pathExtension == "app", let bundle = Bundle(url: app) else { return nil }
        let info = bundle.infoDictionary ?? [:]
        guard info["CFBundleIconFile"] == nil, info["CFBundleIconName"] == nil, info["CFBundleIcons"] == nil else { return nil }
        let owners = ["com.anthropic.": "com.anthropic.claudefordesktop", "com.openai.": "com.openai.codex"]
        guard let id = bundle.bundleIdentifier?.lowercased(),
              let owner = owners.first(where: { id.hasPrefix($0.key) })?.value,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: owner)
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.chat") else {
            return NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    /// How many icons are kept: one per client, so a long session that sees many short-lived
    /// tools (each `node` script, each helper) does not keep every icon for good.
    static let iconLimit = 1024

    static func icon(_ process: String?) -> NSImage {
        let key = process ?? ""
        // Looked up under the lock, worked out outside it: finding an icon reads bundles on
        // disk, and every name and path lookup (each row of a table) waits on this lock.
        lock.lock()
        if let hit = icons[key] { lock.unlock(); return hit }
        let path = paths[key]
        let guess = guessedIcons[key]
        lock.unlock()
        let icon: NSImage
        if key == internalClient { icon = sluiceIcon }
        else if key.hasPrefix(devicePrefix) { icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)! }
        else if key == systemClient { icon = NSImage(systemSymbolName: "gearshape.2", accessibilityDescription: nil)! }
        else if let path {
            // The outermost app bundle on the path, or the executable itself for tools.
            let url = URL(fileURLWithPath: path)
            let app = containingApplicationURL(url)
            icon = borrowedIcon(for: path, app: app) ?? (app.pathExtension == "app"
                ? NSWorkspace.shared.icon(forFile: app.path)
                : standInIcon(process: key, path: path) ?? unknownIcon)
        } else {
            // No path yet: a guess, kept briefly, so the app's own icon shows once its path is
            // known (one row must not keep a stand-in that another, drawn later, does not).
            if let (at, guessed) = guess, at.timeIntervalSinceNow > -30 { return guessed }
            // Unknown: a neutral symbol, never the system's blank app tile (it read as a missing
            // image in every list, user 12-19: “通讯录同步”, “未识别的应用”).
            let found = process.flatMap { application(for: $0)?.icon } ?? unknownIcon
            lock.lock()
            if paths[key] == nil {
                if guessedIcons.count >= iconLimit { guessedIcons.removeAll(keepingCapacity: true) }
                guessedIcons[key] = (Date(), found)
            }
            lock.unlock()
            return found
        }
        lock.lock(); defer { lock.unlock() }
        // A path reported meanwhile (`client`) dropped the icon made for the old one: keep only
        // an icon made for the path that is known now.
        if paths[key] == path {
            if icons.count >= iconLimit { icons.removeAll(keepingCapacity: true) }
            icons[key] = icon
        }
        return icon
    }

    /// The icons kept now (tests).
    static var cachedIconCount: Int { lock.lock(); defer { lock.unlock() }; return icons.count + guessedIcons.count }

    static func display(_ process: String?) -> String {
        guard let process, !process.isEmpty else { return L("未识别的应用") }
        if process == internalClient { return L("Sluice 内部") }
        if let device = device(process) { return L("设备 \(device)") }
        if process == systemClient { return L("系统进程") }
        if let range = process.range(of: scriptSeparator) {
            let script = String(process[range.upperBound...]), interpreter = String(process[..<range.lowerBound].split(separator: "/").last ?? process[..<range.lowerBound])
            return "\(knownScripts[script] ?? script)（\(interpreter)）"
        }
        // As for icons: resolving a name reads bundles on disk, so it runs outside the lock.
        lock.lock()
        if let hit = cache[process] { lock.unlock(); return hit }
        let path = paths[process]
        lock.unlock()
        let name = named(resolve(process, path: path) ?? (process.hasPrefix("/") ? URL(fileURLWithPath: process).lastPathComponent : process), process: process)
        lock.lock(); defer { lock.unlock() }
        if paths[process] == path { cache[process] = name }
        return name
    }

    /// A name that came out empty (a bundle with a blank name) is the process's own: an app the
    /// core named is never listed as unidentified.
    static func named(_ resolved: String, process: String) -> String {
        resolved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? process : resolved
    }

    /// The executable path the core reported for `process`, if any.
    static func path(_ process: String?) -> String? {
        guard let process else { return nil }
        lock.lock(); defer { lock.unlock() }
        return paths[process]
    }

    private static func resolve(_ process: String, path: String?) -> String? {
        // A known path: the bundle that contains it, running or not.
        if let path {
            if let product = nestedProduct(on: path) { return product.name }
            let executable = process.hasPrefix("/") ? URL(fileURLWithPath: path).lastPathComponent : process
            if isDeveloperTool(path) { return systemServices[executable].map { Localization.isEnglish ? $0.1 : $0.0 } ?? executable }
            let app = containingApplicationURL(URL(fileURLWithPath: path))
            if app.pathExtension != "app", let vendor = vendorApplication(for: path), serviceName(executable, path: path) == nil {
                return L("\(appName(at: vendor)) 后台服务")
            }
            if app.pathExtension == "app", let bundle = Bundle(url: app) { return name(of: bundle, fallback: executable) }
            return serviceName(executable, path: path)
        }
        if let app = application(for: process), let url = app.bundleURL, let bundle = Bundle(url: url) {
            return name(of: bundle, fallback: app.localizedName ?? process)
        }
        return serviceName(process, path: nil)
    }

    /// A process outside any app: a known macOS service by its name, else the name of the
    /// bundle around it (an app extension or XPC service) when that reads as a name, else the
    /// executable marked as a system service when it lives in the system.
    static func serviceName(_ process: String, path: String?) -> String? {
        if let known = systemServices[process] { return Localization.isEnglish ? known.1 : known.0 }
        if let path {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            if let end = parts.firstIndex(where: { $0.hasSuffix(".appex") || $0.hasSuffix(".xpc") || $0.hasSuffix(".bundle") }),
               let bundle = Bundle(path: parts[...end].joined(separator: "/")) {
                let info = bundle.infoDictionary ?? [:]
                if let named = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String),
                   !named.isEmpty, named.split(separator: ".").count < 3 {
                    return named
                }
            }
            // Daemon folders only: tools in /usr/bin (curl, ssh) are run by people and keep their name.
            if ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"].contains(where: path.hasPrefix) {
                return L("\(process)（系统服务）")
            }
        }
        return nil
    }

    /// macOS services that reach the network, as people know them (Chinese, English).
    static let systemServices: [String: (String, String)] = [
        "com.apple.geod": ("定位与地图服务", "Location and Maps"), "AddressBookSourceSync": ("通讯录同步", "Contacts Sync"),
        "git-remote-http": ("Git（HTTP 拉取与推送）", "Git (HTTP)"), "git-remote-https": ("Git（HTTPS 拉取与推送）", "Git (HTTPS)"),
        "SluiceClaudeExtension": ("Sluice 的 Claude 扩展", "Sluice Claude Extension"), "SluiceCodexExtension": ("Sluice 的 Codex 扩展", "Sluice Codex Extension"),
        "com.apple.WebKit.Networking": ("网页内容（WebKit）", "Web Content (WebKit)"),
        "apsd": ("Apple 推送服务", "Apple Push Service"), "nsurlsessiond": ("系统后台传输", "Background Transfers"),
        "trustd": ("证书验证", "Certificate Checks"), "ocspd": ("证书吊销检查", "Certificate Revocation"),
        "timed": ("时间同步", "Time Sync"), "mDNSResponder": ("系统 DNS", "System DNS"),
        "softwareupdated": ("软件更新", "Software Update"), "akd": ("Apple 账户", "Apple Account"),
        "cloudd": ("iCloud", "iCloud"), "bird": ("iCloud 云盘", "iCloud Drive"),
        "identityservicesd": ("iMessage 与 FaceTime", "iMessage & FaceTime"), "imagent": ("信息", "Messages"),
        "assistantd": ("Siri", "Siri"), "parsecd": ("Spotlight 建议", "Spotlight Suggestions"),
        "networkserviceproxy": ("iCloud 专用代理", "iCloud Private Relay"), "rapportd": ("设备互联", "Continuity"),
        "sharingd": ("隔空投送与共享", "AirDrop & Sharing"), "locationd": ("定位服务", "Location Services"),
        "geod": ("地图服务", "Maps Service"), "syspolicyd": ("安全策略检查", "Gatekeeper"),
        "storedownloadd": ("App Store 下载", "App Store Downloads"), "appstoreagent": ("App Store", "App Store"),
        "commerce": ("App Store 购买", "App Store Purchases"), "accountsd": ("账户", "Accounts"),
        "mobileassetd": ("系统资源下载", "System Assets"), "suggestd": ("Siri 建议", "Siri Suggestions"),
        "cloudphotod": ("iCloud 照片", "iCloud Photos"), "photoanalysisd": ("照片分析", "Photo Analysis"),
        "nehelper": ("网络扩展", "Network Extensions"), "symptomsd": ("网络诊断", "Network Diagnostics"),
        "remindd": ("提醒事项同步", "Reminders Sync"), "CalendarAgent": ("日历同步", "Calendar Sync"),
        "com.apple.Safari.SafeBrowsing.Service": ("Safari 安全浏览", "Safari Safe Browsing"),
        "SafariBookmarksSyncAgent": ("Safari 书签同步", "Safari Bookmarks Sync"), "netbiosd": ("网络邻居", "NetBIOS"),
        "adprivacyd": ("广告隐私", "Ad Privacy"), "triald": ("系统试验配置", "System Trials"),
        "deleted": ("存储清理", "Storage Cleanup"), "searchpartyd": ("查找", "Find My"),
        "WeatherWidget": ("天气", "Weather"), "NewsToday2": ("新闻", "News"),
    ]

    // MARK: Interpreters

    /// Programs that run a script named in their arguments.
    static let interpreters: Set<String> = ["node", "python", "python3", "ruby", "bun", "deno", "perl", "java", "php", "osascript"]
    static let scriptSeparator = "\u{2063}script:"

    /// The executable a client key stands for, as a PROCESS-NAME rule matches it.
    static func executable(_ key: String) -> String {
        key.range(of: scriptSeparator).map { String(key[..<$0.lowerBound]) } ?? key
    }
    /// Packages and scripts people know by another name.
    static let knownScripts = ["@google/gemini-cli": "Gemini CLI", "@anthropic-ai/claude-code": "Claude Code",
                               "@openai/codex": "Codex CLI", "@githubnext/github-copilot-cli": "Copilot CLI"]
    nonisolated(unsafe) private static var scripts: [Int: (Date, String?)] = [:]

    /// What an interpreter process runs: the npm package for a script under node_modules,
    /// else the script's file name. Read from the process's own arguments.
    static func script(of pid: Int) -> String? {
        lock.lock()
        if let (at, hit) = scripts[pid], at.timeIntervalSinceNow > -600 { lock.unlock(); return hit }
        lock.unlock()
        let found = arguments(of: pid).flatMap(script(in:))
        lock.lock(); scripts[pid] = (Date(), found); if scripts.count > 512 { scripts.removeAll() }; lock.unlock()
        return found
    }

    /// The script among an interpreter's arguments (`node --flag /x/node_modules/@scope/pkg/bin.js`).
    static func script(in arguments: [String]) -> String? {
        // A script is a file: not a device ("/dev/null" an output goes to) and not an address.
        guard let file = arguments.dropFirst().first(where: { argument in
            !argument.hasPrefix("-") && !argument.hasPrefix("/dev/") && !argument.contains("://")
                && (argument.contains("/") || argument.contains("."))
        }) else { return nil }
        let parts = file.split(separator: "/").map(String.init)
        if let modules = parts.lastIndex(of: "node_modules"), modules + 1 < parts.count {
            let scope = parts[modules + 1]
            return scope.hasPrefix("@") && modules + 2 < parts.count ? scope + "/" + parts[modules + 2] : scope
        }
        let name = (parts.last ?? file)
        return name.split(separator: ".").first.map(String.init) ?? name
    }

    /// argv of a process this user can see (KERN_PROCARGS2).
    static func arguments(of pid: Int) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, Int32(pid)]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }          // executable path
        while index < size, buffer[index] == 0 { index += 1 }          // padding
        var out: [String] = []
        while out.count < Int(argc), index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            out.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return out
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
