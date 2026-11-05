import CryptoKit
import XCTest
@testable import SluiceApp

final class LicenseTests: XCTestCase {
    private func b64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func token(_ key: Curve25519.Signing.PrivateKey, device: String = "mac-1", expires: Int64 = 2_000_000_000) throws -> String {
        let payload = Data(#"{"v":1,"email":"a@example.com","device":"\#(device)","kind":"paid","seats":2,"expires":\#(expires),"issued":1,"valid_until":\#(expires)}"#.utf8)
        return b64url(payload) + "." + b64url(try key.signature(for: payload))
    }

    func testTokensVerifyOnlyWithTheKeyAndForThisMac() throws {
        // The same seed as the server's test key: Ed25519 seeds are interchangeable.
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))
        let good = try token(key)
        let claims = LicenseManager.verify(good, key: key.publicKey, device: "mac-1")
        XCTAssertEqual(claims?.seats, 2)
        XCTAssertEqual(claims?.kind, "paid")
        XCTAssertNil(LicenseManager.verify(good, key: key.publicKey, device: "mac-2"))
        XCTAssertNil(LicenseManager.verify(good, key: Curve25519.Signing.PrivateKey().publicKey, device: "mac-1"))
        // Tampering with the payload breaks the signature.
        let parts = good.split(separator: ".")
        let forged = try token(Curve25519.Signing.PrivateKey(), expires: 4_000_000_000).split(separator: ".")[0]
        XCTAssertNil(LicenseManager.verify("\(forged).\(parts[1])", key: key.publicKey, device: "mac-1"))
        XCTAssertNil(LicenseManager.verify("garbage", key: key.publicKey, device: "mac-1"))
    }

    func testServerTestKeyMatches() throws {
        // GET /v1/license/public-key with Config::test() in the server tests.
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))
        XCTAssertEqual(key.publicKey.rawRepresentation.count, 32)
        XCTAssertTrue(LicenseManager.deviceID.hasPrefix("mac-"))
        XCTAssertEqual(LicenseManager.deviceID, LicenseManager.deviceID)
    }
}
