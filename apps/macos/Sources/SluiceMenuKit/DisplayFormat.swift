import Foundation

/// The one place numbers, dates and durations are written for people: one spelling for each kind of value across the app and the menu bar,
/// in the interface language rather than the system region (a Chinese page in an English region
/// otherwise reads "更新于：11/20, 2:58 PM"). Formats a machine reads (file names, ledger keys,
/// ISO 8601) are not written here.
///
/// Every function returns "—" for no reading and "0" for a reading that is truly zero.
public enum DisplayFormat {
    /// No reading yet: not measured, not connected, no data.
    public static let none = "—"

    /// The interface language's region. The app sets it at launch from its interface language;
    /// tests set it to check both columns of the table.
    nonisolated(unsafe) public static var locale = Locale(identifier: "zh-Hans")
    /// The clock dates are read on: the person's own time zone, the Gregorian calendar.
    nonisolated(unsafe) public static var timeZone = TimeZone.current

    private static var english: Bool { locale.language.languageCode == .english }
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        calendar.timeZone = timeZone
        return calendar
    }
    private static func style(_ base: Date.FormatStyle) -> Date.FormatStyle {
        var style = base.locale(locale)
        style.calendar = calendar
        style.timeZone = timeZone
        return style
    }

    // MARK: Dates and times

    /// Compact billing dates for the renewal column, with the full date in account details.
    public static func billingDate(_ date: Date, year: Bool = false, time: Bool = false) -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let day = String(format: "%02d-%02d", parts.month ?? 0, parts.day ?? 0)
        let prefix = year ? String(format: "%04d-", parts.year ?? 0) : ""
        let suffix = time ? String(format: " %02d:%02d", parts.hour ?? 0, parts.minute ?? 0) : ""
        return prefix + day + suffix
    }

    /// A day: "11月20日" / "Nov 20"; another year adds it: "2025年3月2日" / "Mar 2, 2025".
    public static func date(_ date: Date, now: Date = Date()) -> String {
        let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        return date.formatted(style(sameYear ? .dateTime.month().day() : .dateTime.year().month().day()))
    }

    /// A month of a year: "2026年11月" / "Nov 2026".
    public static func month(_ date: Date) -> String {
        date.formatted(style(.dateTime.year().month()))
    }

    /// A day and its time: "11月20日 14:58" / "Nov 20 at 2:58 PM".
    public static func dateTime(_ date: Date, now: Date = Date()) -> String {
        let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        return date.formatted(style(sameYear ? .dateTime.month().day().hour().minute()
                                              : .dateTime.year().month().day().hour().minute()))
    }

    /// A moment in the past (updated at, last checked, an event): the time alone today,
    /// "昨天 14:58" / "Yesterday 2:58 PM", and the day and time before that. Never a ticking
    /// "3 分钟前".
    public static func moment(_ date: Date, now: Date = Date()) -> String {
        let time = date.formatted(style(.dateTime.hour().minute()))
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            // The system's own word for the day before ("昨天" / "Yesterday").
            let named = RelativeDateTimeFormatter()
            named.locale = locale
            named.dateTimeStyle = .named
            named.formattingContext = .beginningOfSentence
            let word = named.localizedString(from: DateComponents(day: -1))
            return "\(word) \(time)"
        }
        return dateTime(date, now: now)
    }

    /// A time stamp in a column (logs, requests, events): "14:58:03", 24-hour, in both languages.
    public static func timestamp(_ date: Date) -> String {
        date.formatted(Date.VerbatimFormatStyle(
            format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
            timeZone: timeZone, calendar: calendar))
    }

    // MARK: Durations

    /// How long until something happens (a reset, an expiry): "1小时30分钟" / "1 hr, 30 min",
    /// at most two units; under a minute "不足 1 分钟" / "under 1 min". The caller's template adds
    /// "后重置".
    public static func remaining(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite else { return none }
        guard seconds >= 60 else { return english ? "under 1 min" : "不足 1 分钟" }
        // Rounded up to the minute: the text never promises the moment sooner than it comes.
        return Duration.seconds((seconds / 60).rounded(.up) * 60).formatted(
            .units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2).locale(locale))
    }

    /// How long something took (a request, a script run, a takeover): "850 ms" under a second,
    /// "12.4秒" / "12.4 sec" under a minute, then "3分钟20秒" / "3 min, 20 sec".
    public static func elapsed(milliseconds: Int64?) -> String {
        guard let milliseconds, milliseconds >= 0 else { return none }
        if milliseconds < 1000 { return "\(milliseconds.formatted(.number.locale(locale))) ms" }
        let duration = Duration.milliseconds(milliseconds)
        if milliseconds < 60_000 {
            return duration.formatted(.units(allowed: [.seconds], width: .abbreviated,
                                             fractionalPart: .show(length: 1)).locale(locale))
        }
        return duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated,
                                         maximumUnitCount: 2).locale(locale))
    }

    /// A measured latency: "120 ms". A timeout or failure is a word, not a figure; the caller
    /// writes it with its verdict.
    public static func latency(milliseconds: Int?) -> String {
        guard let milliseconds, milliseconds >= 0 else { return none }
        return "\(milliseconds.formatted(.number.locale(locale))) ms"
    }

    // MARK: Amounts

    /// How precisely an amount of bytes is written: `.list` in
    /// tables and menus, a whole number to keep columns calm ("117 KB"); `.detail` where one
    /// item is read closely, such as an inspector, one decimal ("2.3 KB").
    public enum BytePrecision: Sendable { case list, detail }

    /// Bytes, 1024 to the unit (a 100 GB plan reads 100 GB), in the app's one spelling KB, MB,
    /// GB, TB, as the rates and the menu bar write them: "117 KB" in a list, "2.3 KB" in detail;
    /// under 1 KB "300 B"; zero is "0". The system's `ByteCountFormatStyle` is not
    /// used: on macOS 27 it writes "kB" and picks its own digits ("2 MB" for 2.1 MB).
    public static func bytes(_ count: Int64?, precision: BytePrecision = .list) -> String {
        guard let count, count >= 0 else { return none }
        return bytes(unsigned: UInt64(count), precision: precision)
    }

    /// The core's byte counters span UInt64: values above Int64.max must retain their magnitude.
    public static func bytes(unsigned count: UInt64?, precision: BytePrecision = .list) -> String {
        guard let count else { return none }
        guard count > 0 else { return "0" }
        guard count >= 1024 else {
            // “824 B”, the same unit set as KB and MB beside it (“824字节” over “12 MB” read as two
            // kinds of figure in one column).
            return count.formatted(.number.grouping(.never).locale(locale)) + " B"
        }
        var value = Double(count) / 1024, unit = 0
        let units = ["KB", "MB", "GB", "TB"]
        while value >= 1024 && unit < units.count - 1 { value /= 1024; unit += 1 }
        let digits = precision == .detail ? 1 : 0
        return value.formatted(.number.precision(.fractionLength(digits)).grouping(.never).locale(locale)) + " " + units[unit]
    }

    /// Integrating rate samples produces a floating-point byte count. Validate it here, before
    /// converting to an integer, so a missing or non-finite reading never traps or reads as zero.
    public static func bytes(approximating count: Double, precision: BytePrecision = .list) -> String {
        guard count.isFinite, count >= 0 else { return none }
        return bytes(unsigned: count >= Double(UInt64.max) ? UInt64.max : UInt64(count), precision: precision)
    }

    /// A rate, 1024 to the unit, KB at least: "3.1 MB/s", "86 KB/s"; zero is "0 KB/s" (a rate
    /// that is measured and idle). The unit is `RateUnitFormatter`'s, as everywhere in the app.
    public static func rate(_ bytesPerSecond: Double) -> String {
        var formatter = RateUnitFormatter()
        return formatter.format(bytesPerSecond).text
    }

    public enum Rounding: Sendable { case down, up }

    /// A share as a whole percentage: what is left rounds down and what is used rounds up, so
    /// neither reads 0% or 100% before it is; above zero but under 1% is "<1%".
    public static func percent(_ fraction: Double?, rounding: Rounding) -> String {
        guard let fraction, fraction.isFinite else { return none }
        let share = min(1, max(0, fraction))
        if share == 0 { return 0.0.formatted(.percent.locale(locale)) }
        if share < 0.01 { return "<" + 0.01.formatted(.percent.locale(locale)) }
        // Rounded to a millionth first: a share computed as 1 - 0.92 is 0.0799…, which must floor to
        // 8%, not 7% (nodes page).
        let percent = (share * 100 * 1_000_000).rounded() / 1_000_000
        var whole = percent.rounded(rounding == .down ? .down : .up)
        if share < 1 { whole = min(whole, 99) }
        return (whole / 100).formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }

    /// The parts of one whole, which read as adding up to it: each rounded down, and the points
    /// left over given to those that lost most. None reads 100% before it is all of it.
    public static func shares(_ parts: [Int], of total: Int) -> [String] {
        guard total > 0 else { return parts.map { percent($0 > 0 ? 1 : 0, rounding: .down) } }
        let exact = parts.map { Double($0) * 100 / Double(total) }
        var whole = exact.map { $0.rounded(.down) }
        // Under 1% is written "<1%" and takes no point.
        let open = exact.indices.filter { exact[$0] >= 1 && whole[$0] < 99 }.sorted { exact[$0] - whole[$0] > exact[$1] - whole[$1] }
        let left = min(open.count, max(0, Int((exact.reduce(0, +)).rounded() - whole.reduce(0, +))))
        for index in open.prefix(left) { whole[index] += 1 }
        return exact.indices.map { exact[$0] < 1 ? percent(exact[$0] / 100, rounding: .down) : percent(whole[$0] / 100, rounding: .down) }
    }

    /// A count, grouped by thousands: "12,345". The unit word belongs to the caller's template.
    public static func count(_ value: Int?) -> String {
        guard let value else { return none }
        return value.formatted(.number.locale(locale))
    }

    /// A large count such as tokens: three significant digits and K, M, B or T, written the same
    /// in both languages (as the providers' consoles do): "9.20M", "227M", "1.23B", "12.3K".
    /// The unit is chosen after rounding, so 999,960 reads "1.00M", never "1000K".
    public static func large(_ value: Int?) -> String {
        guard let value, value >= 0 else { return none }
        guard value >= 1000 else { return String(value) }
        let units: [(Double, String)] = [(1e3, "K"), (1e6, "M"), (1e9, "B"), (1e12, "T")]
        let posix = Locale(identifier: "en_US_POSIX")
        for (index, (scale, unit)) in units.enumerated() {
            let text = (Double(value) / scale).formatted(.number.precision(.significantDigits(3...3)).grouping(.never).locale(posix))
            if (Double(text) ?? 0) < 1000 || index == units.count - 1 { return text + unit }
        }
        return String(value)
    }
}
