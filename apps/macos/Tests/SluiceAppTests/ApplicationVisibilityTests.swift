import XCTest
@testable import SluiceApp

final class ApplicationVisibilityTests: XCTestCase {
    func testNewAndExistingInstallationsKeepBothEntriesByDefault() throws {
        let name = "Visibility.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(ApplicationVisibility(defaults: defaults), ApplicationVisibility(menuBar: true, dock: true))
        let hiddenDock = ApplicationVisibility(defaults: defaults).settingDock(false)
        hiddenDock.save(to: defaults)
        XCTAssertEqual(ApplicationVisibility(defaults: defaults), ApplicationVisibility(menuBar: true, dock: false))
    }
    func testLastEntrySwitchesToTheOtherEntryWithoutMakingAppUnreachable() {
        let both = ApplicationVisibility()
        let menuOnly = both.settingDock(false)
        XCTAssertTrue(menuOnly.menuBar); XCTAssertFalse(menuOnly.dock)
        let dockOnly = menuOnly.settingMenuBar(false)
        XCTAssertFalse(dockOnly.menuBar); XCTAssertTrue(dockOnly.dock)
        XCTAssertEqual(dockOnly.settingDock(false), menuOnly)
        XCTAssertEqual(menuOnly.settingDock(true), both)
        XCTAssertEqual(dockOnly.settingMenuBar(true), both)
    }
    func testInvalidExternallyEditedPreferencesRecoverMenuEntry() throws {
        let name = "Visibility.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(false, forKey: ApplicationVisibility.menuBarKey)
        defaults.set(false, forKey: ApplicationVisibility.dockKey)
        let repaired = ApplicationVisibility(defaults: defaults)
        XCTAssertTrue(repaired.menuBar); XCTAssertFalse(repaired.dock)
        repaired.save(to: defaults)
        XCTAssertTrue(defaults.bool(forKey: ApplicationVisibility.menuBarKey))
        XCTAssertFalse(defaults.bool(forKey: ApplicationVisibility.dockKey))
    }
}
