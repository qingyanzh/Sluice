import Foundation

/// The status menu's 进程与客户端: the apps moving data now first, the busiest at the top, then the
/// others that used the network since the core started, by how much. Only what was moving at the
/// instant the menu opened was listed before, five at most, so most apps were missing (user 12-19).
struct MenuClients: Equatable {
    struct Row: Equatable {
        /// The app's client key (`AppNames.client`); nil for one the core never identified.
        let app: String?
        /// Bytes per second over its open connections.
        let up: Double
        let down: Double
        /// Bytes both ways since the core started.
        let total: UInt64
        var moving: Bool { up + down > 0 }
    }

    static let limit = 8
    let rows: [Row]
    /// Every app, those beyond `limit` included.
    let count: Int

    init(active: [ActiveConnection], totals: [AppTrafficTotal], limit: Int = Self.limit) {
        struct Sum {
            var up = 0.0, down = 0.0, open: UInt64 = 0, total: UInt64 = 0
            mutating func add(_ connection: ActiveConnection) {
                up += Double(connection.rateUp)
                down += Double(connection.rateDown)
                open = ByteCount.adding(open, ByteCount.adding(connection.up, connection.down))
            }
        }
        var apps: [String?: Sum] = [:]
        // Refused traffic moved nothing (6.4).
        for connection in active where !Outbound.isReject(connection.outbound) {
            // One look-up a connection: there can be thousands.
            apps[connection.process, default: Sum()].add(connection)
        }
        for total in totals where !Outbound.isReject(total.outbound) {
            let app = total.process.flatMap { AppNames.client(name: $0, path: nil, ownRequest: false) }
            apps[app, default: Sum()].total = ByteCount.adding(apps[app]?.total ?? 0, ByteCount.adding(total.up, total.down))
        }
        // The totals are read less often than the connections: never less than what is open now.
        let all = apps.map { Row(app: $0.key, up: $0.value.up, down: $0.value.down, total: max($0.value.total, $0.value.open)) }
            .filter { $0.moving || $0.total > 0 }
            .sorted { a, b in
                let (x, y) = (a.up + a.down, b.up + b.down)
                if x != y { return x > y }
                return a.total == b.total ? (a.app ?? "") < (b.app ?? "") : a.total > b.total
            }
        rows = Array(all.prefix(limit))
        count = all.count
    }
}
