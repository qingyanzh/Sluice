import Foundation

/// The one place dates are written and read for machines (design-system.md 6.7): file and folder
/// names, ledger keys, other programs' log stamps. Fixed `en_US_POSIX` and the Gregorian
/// calendar, never shown to people; a date people read is `DisplayFormat`'s.
enum MachineFormat {
    private static func formatter(_ format: String, utc: Bool = false) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc ? TimeZone(identifier: "UTC") : .autoupdatingCurrent
        formatter.dateFormat = format
        return formatter
    }

    // Built once each: a `DateFormatter` per call kept the main thread busy where a ledger asks
    // for dozens of keys on a redraw. Read-only after this, which `DateFormatter` allows across threads.
    nonisolated(unsafe) private static let compact = formatter("yyyyMMdd-HHmmss")
    nonisolated(unsafe) private static let log = formatter("yyyy-MM-dd HH:mm:ss")
    nonisolated(unsafe) private static let day = formatter("yyyy-MM-dd")
    nonisolated(unsafe) private static let utcDay = formatter("yyyy-MM-dd", utc: true)
    nonisolated(unsafe) private static let utcMillis = formatter("yyyyMMdd'T'HHmmss.SSS'Z'", utc: true)

    /// A folder name to the second, local time: "20261214-145803" (backups).
    static func compactStamp(_ date: Date) -> String { compact.string(from: date) }

    /// A stamp in another program's log, local time: "2026-12-14 14:58:03" (Claude's `main.log`).
    static func logStamp(_ text: String) -> Date? { log.date(from: text) }

    /// A day key, local time: "2026-12-14" (the subscription traffic ledger).
    static func dayKey(_ date: Date) -> String { day.string(from: date) }

    /// An ISO 8601 day in UTC for a file name: "2026-12-14" (the profile bundle).
    static func isoDay(_ date: Date) -> String { utcDay.string(from: date) }

    /// A UTC stamp to the millisecond for a file name: "20261214T065803.123Z" (profile history).
    static func utcStamp(_ date: Date) -> String { utcMillis.string(from: date) }
    static func utcStamp(parsing text: String) -> Date? { utcMillis.date(from: text) }
}
