import Foundation

public struct FormattedRate: Equatable {
    public let number: String
    public let unit: String

    public init(number: String, unit: String) {
        self.number = number; self.unit = unit
    }
    public var text: String { "\(number) \(unit)/s" }
}

/// Stateful unit selection; formatting itself has no UI or clock dependency.
/// Promote at 1.0 of the next unit, demote only below 0.9 of the current unit.
public struct RateUnitFormatter {
    public var radix: Double = 1024
    /// KB is the smallest unit the app shows (B and B/s are never displayed).
    public var minimumUnit = 1
    public var fixedWidth = false
    public private(set) var unitIndex = 0

    public init(radix: Double = 1024, minimumUnit: Int = 1, fixedWidth: Bool = false) {
        self.radix = radix; self.minimumUnit = minimumUnit; self.fixedWidth = fixedWidth
    }

    public mutating func format(_ raw: Double) -> FormattedRate {
        let bytes = raw.isFinite ? max(0, raw) : 0
        unitIndex = max(minimumUnit, unitIndex)
        if bytes == 0 { unitIndex = minimumUnit }
        while unitIndex < 4, bytes >= pow(radix, Double(unitIndex + 1)) { unitIndex += 1 }
        while unitIndex > minimumUnit, bytes < 0.9 * pow(radix, Double(unitIndex)) { unitIndex -= 1 }
        let value = bytes / pow(radix, Double(unitIndex))
        let number: String
        if fixedWidth {
            // Whole numbers, at most three digits ("0", "12", "999"): the menu bar item
            // stays narrow. Capping avoids "1000" just below a unit transition.
            // The renderer right-aligns it in a fixed box; unit selection keeps hysteresis.
            number = String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), min(999, value))
        } else {
            number = String(format: value >= 10 || value == 0 ? "%.0f" : "%.1f", value)
        }
        return FormattedRate(number: number, unit: ["B", "KB", "MB", "GB", "TB"][unitIndex])
    }

    public static var menuBar: Self { Self(radix: 1000, fixedWidth: true) }
}
