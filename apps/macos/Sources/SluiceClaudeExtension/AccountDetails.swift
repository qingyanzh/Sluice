import Foundation
import SluiceClaudeShared

extension ClaudeDesktopUsage {
    private static func date(_ raw: Any?) -> Date? {
        if let seconds = raw as? Double, (1_000_000...4_102_444_800).contains(seconds) {
            return Date(timeIntervalSince1970: seconds)
        }
        guard let text = raw as? String else { return nil }
        return (try? Date(text, strategy: .iso8601)) ??
            (try? Date(text, strategy: .iso8601.year().month().day()))
    }

    static func details(usage: Data, subscription: Data?, account: Data, organization: String, now: Date) -> ClaudeAccountDetails {
        typealias Object = [String: Any]
        func object(_ data: Data?) -> Object {
            data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? Object } ?? [:]
        }
        func percent(_ raw: Any?) -> Double? {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  (0...100).contains(number.doubleValue) else { return nil }
            return number.doubleValue
        }
        let billing = object(subscription), root = object(usage)
        var value = ClaudeAccountDetails()
        var bill = ClaudeBilling(organization: organization, checkedAt: now)
        bill.status = billing["status"] as? String
        bill.interval = billing["billing_interval"] as? String
        bill.charge = date(billing["next_charge_date"])
        bill.ending = date(billing["plan_ending_at"])
        if let app = billing["app_store_app"], !(app is NSNull) {
            bill.appStore = (app as? String)?.isEmpty != true
        }
        value.billing = bill
        value.created = date(object(account)["created_at"])
        let extra = root["extra_usage"] as? Object
        value.extraEnabled = extra?["is_enabled"] as? Bool
        value.extraPercent = percent(extra?["utilization"])
        let meter = root["meter"] as? Object
        value.warning = percent(meter?["warning"])
        value.critical = percent(meter?["critical"])
        let breakdown = root["seven_day_breakdown"] as? Object
        value.shares = (breakdown?["rows"] as? [Any])?.compactMap { item in
            guard let row = item as? Object, let name = row["display_name"] as? String,
                  !name.isEmpty, let amount = percent(row["percent_of_limit"]) else { return nil }
            return .init(name: name, percent: amount)
        }
        return value
    }
}
