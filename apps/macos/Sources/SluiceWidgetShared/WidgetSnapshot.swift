import Foundation

// What the app hands its desktop widgets (the WidgetKit extension, `SluiceWidget`). The app owns
// every judgement (docs/architecture.md section 3): the guard's state words, the verdict tones,
// the quotas and their reset lines are written here already worded in the app's language; the
// widget only lays them out. One file, rewritten when what it says changes.

/// A judgement colour by meaning; the widget maps it to its colours.
public enum WidgetTone: String, Codable, Sendable {
    /// `accent`: a quota with room left, drawn in the theme's blue as on the account page.
    case ok, attention, problem, neutral, accent
}

/// The egress guard as its page and the old desktop card showed it.
public struct GuardWidgetSnapshot: Codable, Equatable, Sendable {
    public struct Service: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        /// The state word (`EgressGuardPresentation.state`).
        public var word: String
        public var tone: WidgetTone
        /// The service's app icon as a small PNG; nil where its app is not on this Mac.
        public var icon: Data?
        public init(id: String, name: String, word: String, tone: WidgetTone, icon: Data? = nil) {
            self.id = id; self.name = name; self.word = word; self.tone = tone; self.icon = icon
        }
    }
    public struct Refusal: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var host: String
        public var at: Date
        public init(id: String, host: String, at: Date) { self.id = id; self.host = host; self.at = at }
    }
    /// Overall state, as the guard page's header: title, the line under it, its symbol and tone.
    public var title: String
    public var subline: String
    public var symbol: String
    public var tone: WidgetTone
    /// Refusals since the core started (`GuardStatus.totalRefusals`).
    public var refusals: Int
    public var services: [Service]
    /// The newest refusals, newest first.
    public var latest: [Refusal]
    /// The line where the newest refusal would be when there is none.
    public var quietLine: String
    public init(title: String, subline: String, symbol: String, tone: WidgetTone, refusals: Int,
                services: [Service], latest: [Refusal], quietLine: String) {
        self.title = title; self.subline = subline; self.symbol = symbol; self.tone = tone
        self.refusals = refusals; self.services = services; self.latest = latest; self.quietLine = quietLine
    }
}

/// The signed-in accounts of the account extensions (Claude, Codex) and their quotas.
public struct AccountsWidgetSnapshot: Codable, Equatable, Sendable {
    public struct Quota: Codable, Equatable, Sendable, Identifiable {
        public var id: String { title }
        /// Short name: “5 小时”, “本周”.
        public var title: String
        /// Percent left, 0–100; nil before the first reading.
        public var remaining: Double?
        public var resetsAt: Date?
        public var tone: WidgetTone
        public init(title: String, remaining: Double?, resetsAt: Date?, tone: WidgetTone) {
            self.title = title; self.remaining = remaining; self.resetsAt = resetsAt; self.tone = tone
        }
    }
    public struct Service: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var account: String
        public var plan: String?
        /// A failure or note that stands in for the quotas (“未登录”, “读取失败”).
        public var status: String?
        public var quotas: [Quota]
        public init(id: String, name: String, account: String, plan: String?, status: String?, quotas: [Quota]) {
            self.id = id; self.name = name; self.account = account; self.plan = plan; self.status = status; self.quotas = quotas
        }
    }
    public var services: [Service]
    public init(services: [Service]) { self.services = services }
}

/// Every widget's data, with the words the widget itself needs, in the app's language.
public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public struct Words: Codable, Equatable, Sendable {
        public var guardTitle = "出口守护"
        public var refusals = "次拦截"
        public var latest = "最近拦截"
        public var noGuard = "未设置出口守护"
        public var noGuardDetail = "在 Sluice 中选择服务并指定允许的出口"
        public var accountsTitle = "账号额度"
        public var noAccounts = "未开启账号扩展"
        public var noSavedAccounts = "还没有保存的账号"
        public var noSavedAccountsDetail = "在 Sluice 的账号切换页保存账号后显示额度"
        public var notRunning = "Sluice 未运行"
        public var more = "另有 %d 个服务"
        /// Optional, so a snapshot from an older version still decodes.
        public var resets: String? = "%@ 重置"
        /// Said once above the gauges: they show what is left, not what is used.
        public var left: String? = "剩余"
        /// The app's language, for the dates the widget writes itself; nil follows the system.
        public var locale: String?
        public init() {}
    }
    public var written: Date
    /// The app was running when it wrote this; a widget older than its next refresh says so.
    public var guardStatus: GuardWidgetSnapshot?
    public var accounts: AccountsWidgetSnapshot?
    public var words: Words
    public init(written: Date, guardStatus: GuardWidgetSnapshot?, accounts: AccountsWidgetSnapshot?, words: Words) {
        self.written = written; self.guardStatus = guardStatus; self.accounts = accounts; self.words = words
    }
}

/// Where the snapshot lives: the user's real Application Support (the sandboxed widget reads it
/// through a read-only home-relative exception, `Entitlements/Widget.entitlements`; an app group
/// needs a team-signed build, and the app is ad-hoc signed).
public enum WidgetSnapshotStore {
    public static let kinds = (guardStatus: "dev.sluice.widget.guard", accounts: "dev.sluice.widget.accounts")
    /// Relative to the home folder; the entitlement names the same folder.
    public static let relativeFolder = "Library/Application Support/Sluice/Widgets"
    public static let fileName = "snapshot.json"

    /// The real home folder, not a sandbox container's.
    public static var home: URL {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public static func url(home: URL = home) -> URL {
        home.appendingPathComponent(relativeFolder, isDirectory: true).appendingPathComponent(fileName)
    }

    public static func read(from url: URL = url()) -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }

    public static func encode(_ snapshot: WidgetSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(snapshot)
    }

    /// Writes atomically; returns whether the bytes changed (no reload when nothing did).
    @discardableResult
    public static func write(_ snapshot: WidgetSnapshot, to url: URL = url()) throws -> Bool {
        var same = snapshot
        // `written` alone never counts as a change.
        if let old = read(from: url) { same.written = old.written; if same == old { return false } }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encode(snapshot).write(to: url, options: .atomic)
        return true
    }
}
