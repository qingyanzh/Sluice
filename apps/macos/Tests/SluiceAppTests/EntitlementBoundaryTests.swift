import Foundation
import XCTest
@testable import SluiceApp

final class EntitlementBoundaryTests: XCTestCase {
    func testProviderTrafficTotalsSaturateInsteadOfTrapping() throws {
        let data = Data("{\"group\":\"A\",\"url\":\"https://example.test\",\"upload\":18446744073709551615,\"download\":1,\"total\":100,\"node_count\":1}".utf8)
        let status = try JSONDecoder().decode(SubscriptionStatus.self, from: data)
        XCTAssertEqual(status.used, .max)
        XCTAssertEqual(status.usedFraction, 1)
        XCTAssertEqual(SubscriptionHealth(status).kind, .depleted)
        var normal = status
        normal.upload = 3; normal.download = 4
        XCTAssertEqual(normal.used, 7)
        normal.upload = nil
        XCTAssertEqual(normal.used, 4)
    }

    func testAZeroSeatLicenseCannotAuthorizeUseEvenBeforeItsExpiry() {
        let now = Date(timeIntervalSince1970: 100)
        let claims = LicenseManager.Claims(v: 1, email: "a@example.test", device: "mac-test", kind: "paid", seats: 0, expires: 1000, issued: 1, validUntil: 500)
        XCTAssertEqual(LicenseManager.status(for: claims, now: now), .expired(claims))
        let paid = LicenseManager.Claims(v: 1, email: claims.email, device: claims.device, kind: "paid", seats: 1, expires: 1000, issued: 1, validUntil: 500)
        XCTAssertEqual(LicenseManager.status(for: paid, now: now), .active(paid))
        XCTAssertEqual(LicenseManager.status(for: paid, now: Date(timeIntervalSince1970: 501)), .stale(paid))
        XCTAssertEqual(LicenseManager.status(for: paid, now: Date(timeIntervalSince1970: 1001)), .expired(paid))
    }
}
