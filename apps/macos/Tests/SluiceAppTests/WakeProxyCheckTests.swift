import XCTest
@testable import SluiceApp

final class WakeProxyCheckTests: XCTestCase {
    /// Right after wake there is no primary service until DHCP finishes, and the global proxy
    /// settings read empty meanwhile: that is not a proxy someone changed.
    func testOnlyAPrimaryServiceMakesTheGlobalProxySettingsMeaningful() {
        XCTAssertFalse(SystemProxy.hasPrimaryService(nil), "no State:/Network/Global/IPv4 yet")
        XCTAssertFalse(SystemProxy.hasPrimaryService(["Router": "10.0.0.1"]))
        XCTAssertFalse(SystemProxy.hasPrimaryService(["PrimaryService": ""]))
        XCTAssertTrue(SystemProxy.hasPrimaryService(["PrimaryInterface": "en0", "PrimaryService": "FB8FF799-5FC0-4603-8BD2-E3FCCAA532CC"]))
    }
}

final class WakeProxyWatchTests: XCTestCase {
    func testWaitsForAPrimaryServiceAndConfirmsBeforeSettingTheProxyAgain() {
        var watch = WakeProxyWatch()
        // DHCP still running: no primary service, the settings read empty. Not a change.
        for _ in 0..<8 { XCTAssertEqual(watch.observe(sluice: false, primary: false), .waiting) }
        // The primary service appears with Sluice's proxies (the usual wake): nothing to do.
        XCTAssertEqual(watch.observe(sluice: true, primary: true), .restored)

        var changed = WakeProxyWatch()
        XCTAssertEqual(changed.observe(sluice: false, primary: true), .waiting, "one reading may race configd")
        XCTAssertEqual(changed.observe(sluice: false, primary: true), .changed, "half a second later it really changed")

        var flapping = WakeProxyWatch()
        XCTAssertEqual(flapping.observe(sluice: false, primary: true), .waiting)
        XCTAssertEqual(flapping.observe(sluice: false, primary: false), .waiting, "the primary went away again: start over")
        XCTAssertEqual(flapping.observe(sluice: false, primary: true), .waiting)
    }
}
