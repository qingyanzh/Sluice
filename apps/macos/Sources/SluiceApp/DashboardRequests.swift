import AppKit
import SluiceMenuKit
import SwiftUI

/// One row of the dashboard's request tables, recent or open.
///
/// A reference type on purpose: SwiftUI's `Table` keeps, for every row it has inserted, the
/// whole data array of that moment. With value rows, a list that gains a few rows a second
/// held hundreds of copies of 2000 rows (about 800 MB); as references each old array is
/// only pointers, and `DashboardRows` hands the same row back while its data is unchanged.
final class DashboardRequest: Identifiable, Equatable {
    static func == (a: DashboardRequest, b: DashboardRequest) -> Bool { a === b }

    let id: String
    let number: UInt64
    let time: String
    let process: String?
    let target: String
    let source: String
    let network: String
    let rule: String
    let policy: String
    let outbound: String
    /// The policies it went through by their configured names, first the rule's policy, last
    /// the outbound (`policy` is the same chain as display labels).
    var hops: [String] = []
    let up: UInt64
    let down: UInt64
    var startMs: Int64 = 0
    var endMs: Int64?
    var pid: Int?
    var url: String?
    /// The recent-request id whose HTTP details the core kept.
    var httpID: Int?
    var remote: String?
    var country: String?
    var asn: Int?
    /// Current rates in bytes per second; shown only while `open`.
    var rateUp: UInt64 = 0
    var rateDown: UInt64 = 0
    var peakUp: UInt64 = 0
    var peakDown: UInt64 = 0
    var ruleMs: Int?
    var connectMs: Int?
    var notes: [ConnectionNote] = []
    /// Why it failed (K4), for a recent request from a core that classifies failures.
    var failure: ConnectionFailure?
    /// The core classifies failures (K4): `failure` alone says whether it failed.
    var classifiesFailures = false
    var open = false

    /// The sidebar's grouping keys, worked out once per row: filtering, grouping and the
    /// sidebar read them for every row on every redraw. `application` is the app's identity
    /// (`ApplicationRequestFilter.owner`), never its name.
    private(set) var application = ""
    /// The app, worked out once when the row is made. Its title in the sidebar and the client
    /// column comes from `ApplicationRequestFilter.titles` over all rows, passed to both.
    private(set) var owner = ApplicationOwner(key: ApplicationRequestFilter.unidentified, name: "", detail: "")
    /// The client column's sort: the name, then what tells two apps of that name apart.
    private(set) var applicationSort = ""
    private(set) var host = ""
    /// The searchable fields joined by a separator no query contains, so one search covers them all.
    private var searchText = ""
    var processPath: String?
    var clientIdentity: String? { AppNames.identity(process, path: processPath) }
    /// The time column: 24-hour, two digits (`DisplayFormat`, design-system.md 6.7).
    static func timestamp(_ ms: Int64) -> String {
        ms > 0 ? DisplayFormat.timestamp(Date(timeIntervalSince1970: Double(ms) / 1000)) : DisplayFormat.none
    }
    static func clientAddress(_ source: String?) -> String {
        guard let source, !source.isEmpty else { return "—" }
        return URLComponents(string: "tcp://" + source)?.host ?? source
    }

    init(_ request: Connection) {
        id = "recent:\(request.id)"; number = UInt64(max(0, request.id)); time = Self.timestamp(request.startMs)
        process = request.process; processPath = request.processPath; target = request.target; source = request.src ?? "—"
        network = request.proto; rule = request.rule; policy = request.policyChain; outbound = request.outbound
        hops = Self.hops([request.policy, request.outbound])
        up = request.up ?? 0; down = request.down ?? 0
        startMs = request.startMs; endMs = request.endMs; pid = request.pid; url = request.url
        httpID = request.hasHTTP ? request.id : nil; remote = request.remote; country = request.country; asn = request.asn
        open = request.endMs == nil && !Outbound.isReject(request.outbound)
        rateUp = open ? request.rateUp ?? 0 : 0; rateDown = open ? request.rateDown ?? 0 : 0
        peakUp = request.peakUp; peakDown = request.peakDown; ruleMs = request.ruleMs; connectMs = request.connectMs; notes = request.notes
        failure = request.failure; classifiesFailures = request.classifiesFailures
        keys()
    }
    init(_ request: ActiveConnection) {
        id = "active:\(request.id)"; number = request.id
        time = Self.timestamp(Int64(request.startMs))
        process = request.process; processPath = request.processPath; target = request.target; source = request.src ?? "—"
        network = request.network; rule = request.rule; policy = request.policyChain; outbound = request.outbound
        hops = Self.hops([request.policy] + request.chain + [request.outbound])
        up = request.up; down = request.down
        startMs = Int64(request.startMs); pid = request.pid; rateUp = request.rateUp; rateDown = request.rateDown; open = true
        peakUp = request.peakUp; peakDown = request.peakDown
        keys()
    }
    /// Each hop once, in order.
    static func hops(_ names: [String]) -> [String] {
        names.filter { !$0.isEmpty }.reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }
    }
    /// A target's host without its port: the one reading the request page groups by and the
    /// activity page counts failures by.
    static func host(of target: String) -> String { URLComponents(string: "tcp://" + target)?.host ?? target }

    private func keys() {
        owner = ApplicationRequestFilter.owner(clientIdentity)
        application = owner.key; applicationSort = owner.name + "\u{0}" + owner.detail
        host = Self.host(of: target)
        // What the table shows is searchable too: the app's name and what tells it apart (its
        // bundle identifier or path), the rule's reading and 直连 / 拒绝 (`Outbound.title`).
        searchText = [target, owner.name, owner.detail, process ?? "", policy, rule, outbound, source, url ?? "",
                      RuleReading(rule: rule, position: nil).title, Outbound.title(outbound), Outbound.title(policy)].joined(separator: "\u{0}")
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || (!query.contains("\u{0}") && searchText.localizedCaseInsensitiveContains(query))
    }

    /// "DOMAIN-SUFFIX" and "apple.com" from "DOMAIN-SUFFIX,apple.com".
    var ruleType: String { rule.split(separator: ",", maxSplits: 1).first.map(String.init) ?? rule }
    var ruleValue: String { rule.split(separator: ",", maxSplits: 1).dropFirst().first.map(String.init) ?? "" }

    /// Milliseconds since it opened, until it closed (or now while open).
    func duration(now: Date = Date()) -> Int64? {
        guard startMs > 0 else { return nil }
        let end = endMs ?? (open ? Int64(now.timeIntervalSince1970 * 1000) : startMs)
        return max(0, end - startMs)
    }
    var durationSort: Int64 { duration() ?? -1 }
    /// Rates sort below every open connection once it ended (a finished request has none).
    var rateUpSort: Int64 { open ? Int64(rateUp) : -1 }
    var rateDownSort: Int64 { open ? Int64(rateDown) : -1 }

    /// "2.1 MB/s" while open, "—" once it ended; an idle open connection reads "0".
    static func rateText(_ bytesPerSecond: UInt64, open: Bool, precision: DisplayFormat.BytePrecision = .list) -> String {
        guard open else { return DisplayFormat.none }
        return bytesPerSecond == 0 ? "0" : DisplayFormat.bytes(unsigned: bytesPerSecond, precision: precision) + "/s"
    }

    /// Bytes as a reading: "—" when the request never carried any (refused, or failed before
    /// a connection), so a column of failures does not read as measured zeros (design-system.md 6.7).
    /// The table writes whole numbers, the inspector one decimal (6.7, `BytePrecision`).
    static func bytesText(_ bytes: UInt64, of row: DashboardRequest, precision: DisplayFormat.BytePrecision = .list) -> String {
        if bytes == 0, row.up == 0, row.down == 0 {
            switch RequestDecision.verdict(row, httpStatus: nil, httpFailed: false) {
            case .refused, .failed: return DisplayFormat.none
            default: break
            }
        }
        return DisplayFormat.bytes(unsigned: bytes, precision: precision)
    }

    /// How long it took (`DisplayFormat.elapsed`); "—" while it has no start.
    static func durationText(_ ms: Int64?) -> String { DisplayFormat.elapsed(milliseconds: ms) }

    /// The protocol as a request list shows it: HTTPS for CONNECT tunnels, HTTP for plain requests.
    var protocolTag: String { network.uppercased() }
    var displayURL: String { url ?? target }
}

/// Rows for the request tables, rebuilt only where the core's data changed.
@MainActor final class DashboardRows {
    private struct Cache<Source: Equatable & Identifiable> {
        var sources: [Source] = []
        var rows: [DashboardRequest] = []
        private var byID: [Source.ID: (source: Source, row: DashboardRequest)] = [:]

        mutating func update(_ next: [Source], make: (Source) -> DashboardRequest) -> [DashboardRequest] {
            if next == sources { return rows }
            var kept: [Source.ID: (source: Source, row: DashboardRequest)] = .init(minimumCapacity: next.count)
            rows = next.map { item in
                let entry = byID[item.id].flatMap { $0.source == item ? $0 : nil } ?? (source: item, row: make(item))
                kept[item.id] = entry
                return entry.row
            }
            byID = kept
            sources = next
            return rows
        }
    }

    private var recentCache = Cache<Connection>()
    private var activeCache = Cache<ActiveConnection>()

    func recent(_ connections: [Connection]) -> [DashboardRequest] {
        recentCache.update(connections) { DashboardRequest($0) }
    }

    func active(_ connections: [ActiveConnection]) -> [DashboardRequest] {
        activeCache.update(connections) { DashboardRequest($0) }
    }
}

extension RequestFacts {
    init(dashboard r: DashboardRequest) {
        self.init(r, active: r.id.hasPrefix("active:"))
        url = r.url; httpID = r.httpID
    }
}

/// Marks a request whose connection failed (a verdict, `Verdict.problem`). A refused request is a
/// policy action, not a failure, and is not marked (design-system.md 6.4); a normal row keeps the
/// space empty so the times stay aligned. A selected row keeps the dot as it is: the system draws
/// the selection around it.
struct RequestStatusDot: View {
    let row: DashboardRequest
    var body: some View {
        let failed = RequestDecision.verdict(row, httpStatus: nil, httpFailed: false) == .failed
        Circle().fill(failed ? Verdict.problem.color : Color.clear).frame(width: 6, height: 6)
            .appHelp(failed ? L("连接失败") : "").accessibilityHidden(!failed).accessibilityLabel(failed ? L("连接失败") : "")
    }
}

/// A URL or host:port with the host in ink and the scheme, port and path quiet, so a
/// column of them reads by host.
struct URLText: View {
    let text: String
    @Environment(\.backgroundProminence) private var prominence
    var body: some View {
        let parts = Self.split(text)
        let quiet = OnSelection.soft(DS.ink2, prominence), main = OnSelection.ink(DS.ink, prominence)
        Text("\(Text(parts.0).foregroundStyle(quiet))\(Text(parts.1).foregroundStyle(main))\(Text(parts.2).foregroundStyle(quiet))" as LocalizedStringKey)
            .lineLimit(1).truncationMode(.tail)
    }

    /// Scheme, host and the rest: "https://" "a.com" "/x?y", or "" "a.com" ":443".
    static func split(_ text: String) -> (String, String, String) {
        var rest = Substring(text)
        var scheme = ""
        if let range = rest.range(of: "://") { scheme = String(rest[..<range.upperBound]); rest = rest[range.upperBound...] }
        let host: Substring
        if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") { host = rest[...close] }
        else { host = rest.prefix { $0 != ":" && $0 != "/" && $0 != "?" } }
        guard !host.isEmpty else { return ("", text, "") }
        return (scheme, String(host), String(rest[host.endIndex...]))
    }
}

/// A figure in a table: monospaced digits, secondary ink.
struct FigureText: View {
    let text: String
    var body: some View { Text(text).monospacedDigit().cellForeground(DS.ink2, soft: true) }
}

/// A matched rule in a table cell, as people read it everywhere (`RuleReading`): its title
/// (“GEOIP CN”, “规则集 geoip.dat”, “出口守护 · ChatGPT”, “最终规则”), and beside a bare value
/// the type keyword as the rules page writes it; the raw rule text in the help.
struct RuleCell: View {
    let reading: RuleReading
    /// The column width from which every row shows its type tag. Decided by the column, never
    /// by the row: a ViewThatFits showed “IP-CIDR” on short rows and hid “DOMAIN-SUFFIX” on long
    /// ones in the same column (VM round 14).
    static let tagColumnWidth: CGFloat = 220
    @State private var width: CGFloat = 0

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let tag = reading.tag, width >= Self.tagColumnWidth { RuleTypeTag(type: tag) }
            title
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width = $0 }
        .appHelp(reading.raw)
    }

    private var title: some View {
        Text(reading.title.isEmpty ? "\u{200B}" : reading.title).lineLimit(1).truncationMode(.tail).cellForeground(DS.ink)
    }
}


extension RuleCell {
    /// Region codes read the same in every rule type. GeoIP takes country codes and the kernel
    /// reports them upper-case (`CN`); GeoSite category names are lower-case by convention, so
    /// the same region inside one (`cn`, `geolocation-!cn`, `steam@cn`) is shown upper-case too.
    /// Display only: the rule text itself, used to find and edit the rule, is unchanged.
    static func displayValue(type: String, value: String) -> String {
        switch type.uppercased() {
        case "GEOIP", "SRC-GEOIP": return value.uppercased()
        case "GEOSITE":
            var out = "", segment = ""
            func flush() {
                let letters = segment.drop(while: { $0 == "!" })
                let isRegion = letters.count == 2 && letters.allSatisfy { $0.isASCII && $0.isLetter }
                out += isRegion ? segment.uppercased() : segment
                segment = ""
            }
            for ch in value {
                if ch == "-" || ch == "@" || ch == "," { flush(); out.append(ch) } else { segment.append(ch) }
            }
            flush()
            return out
        default: return value
        }
    }
}

/// The client column: the app's icon and name (the request table passes its told-apart title).
struct ClientCell: View {
    let process: String?
    var title: String?
    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: AppNames.icon(process)).resizable().interpolation(.high).frame(width: 17, height: 17)
            Text(verbatim: title ?? ApplicationRequestFilter.name(process)).lineLimit(1).truncationMode(.tail).cellForeground(DS.ink)
        }
        .appHelp(AppNames.path(process) ?? AppNames.explanation(process) ?? process ?? "")
    }
}
