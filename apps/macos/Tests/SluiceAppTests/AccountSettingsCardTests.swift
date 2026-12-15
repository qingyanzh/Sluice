import CryptoKit
import Foundation
import XCTest
import SluiceMenuKit
@testable import SluiceApp

/// The Sluice account row (设置 → 账户与授权) signed in, drawn from a manager of its own:
/// a test key, an in-memory token and a defaults suite, never this Mac's keychain or license.
@MainActor
final class AccountSettingsCardTests: XCTestCase {
    static let email = "aurora.z@example.com"
    /// 2030-06-30 at noon UTC: the same day in any time zone from UTC−11 to UTC+11, and a year
    /// other than the run's, so the row writes it the same every year.
    static let expires: Int64 = 1_909_051_200

    /// A paid license for three Macs, one in use, synced today at 09:41.
    static func signedIn(_ defaults: UserDefaults) throws -> LicenseManager {
        let key = Curve25519.Signing.PrivateKey()
        let claims = LicenseManager.Claims(v: 1, email: email, device: "snapshot-mac", kind: "paid", seats: 3,
                                           expires: expires, issued: 1, validUntil: 4_000_000_000)
        let payload = try JSONEncoder().encode(claims)
        let b64: (Data) -> String = { $0.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
        defaults.set(b64(payload) + "." + b64(try key.signature(for: payload)), forKey: "license.token")
        defaults.set(1, forKey: "license.used")
        defaults.set(Calendar.current.startOfDay(for: Date()).addingTimeInterval(9 * 3600 + 41 * 60), forKey: "license.lastSync")
        let manager = LicenseManager(info: ["SluiceLicensePublicKey": key.publicKey.rawRepresentation.base64EncodedString()], defaults: defaults,
                                     credentials: .init(read: { "snapshot-device-token" }, write: { _ in }, remove: {}),
                                     session: URLSession(configuration: .ephemeral), device: "snapshot-mac")
        manager.deviceName = { "MacBook Pro" }
        return manager
    }

    func testSignedInRowReadsItsOwnManager() throws {
        let suite = "AccountSettingsCardTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = try Self.signedIn(defaults)
        guard case .active(let claims) = manager.status else { return XCTFail("signed in and paid: \(manager.status)") }
        XCTAssertEqual(claims.email, Self.email)
        XCTAssertEqual(claims.seats, 3)
        XCTAssertEqual(manager.used, 1)
        XCTAssertTrue(manager.allowsUse)
        // What the card computes from it: the badge, the status line, the device line.
        let card = AccountSettingsCard(license: manager)
        XCTAssertEqual(card.badge.0, L("已授权"))
        XCTAssertEqual(card.statusLine, String(format: L("有效期至 %@"), DisplayFormat.date(Date(timeIntervalSince1970: TimeInterval(Self.expires))))
                       + " · " + String(format: L("已用 %lld / %lld 台设备"), 1, 3))
        XCTAssertTrue(card.statusLine.contains("2030"), card.statusLine)
        XCTAssertEqual(card.deviceLine, "MacBook Pro · " + String(format: L("上次同步：%@"), DisplayFormat.moment(try XCTUnwrap(manager.lastSync))))

        // The row's title through the owner of 隐藏邮箱; the eye's state is the same setting.
        PrivacyDisplay.set(.account, hidden: false, in: defaults)
        XCTAssertFalse(PrivacyDisplay.current(defaults).isHidden(.account))
        XCTAssertEqual(PrivacyDisplay.current(defaults).account(claims.email), Self.email)
        PrivacyDisplay.set(.account, hidden: true, in: defaults)
        XCTAssertTrue(PrivacyDisplay.current(defaults).isHidden(.account), "the eye is slashed")
        XCTAssertEqual(PrivacyDisplay.current(defaults).account(claims.email), "a•••z@•••.com")
    }

    /// The shared manager a test host builds has no public key (none in xctest's Info.plist,
    /// SLUICE_LICENSE_PUBLIC_KEY unset), so it is `.unchecked` and never reads the keychain token.
    func testSharedManagerInTestsReadsNoLicense() {
        XCTAssertFalse(LicenseManager.shared.isChecked, "a test host must not check this Mac's license")
        XCTAssertEqual(LicenseManager.shared.status, .unchecked)
        XCTAssertNil(LicenseManager.shared.claims)
    }
}
