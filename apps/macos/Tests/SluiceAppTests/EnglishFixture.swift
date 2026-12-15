import Foundation
import ObjectiveC
import XCTest
@testable import SluiceApp

/// Renders a snapshot fixture in English, as the app does when launched in English.
///
/// Two lookups make the interface's words: `L` (text passed as a `String`) and SwiftUI's own
/// (`LocalizedStringKey`: section titles, disclosure labels, literal keys), which reads
/// `Bundle.main`. An XCTest host's main bundle is xctest's and ships no English, so inside
/// `run` `L` answers from the app's English table (`Localization.rendering(english:)`) and
/// `Bundle.main` is a bundle laid out as `scripts/build-app.sh` lays out the app's
/// (`en.lproj/Localizable.strings`). Both are restored when `run` returns.
@MainActor
enum EnglishFixture {
    static let strings = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Localization/en.lproj/Localizable.strings").standardizedFileURL

    static func table() throws -> Localization.Table {
        Localization.Table(try XCTUnwrap(NSDictionary(contentsOf: strings) as? [String: String], "English table at \(strings.path)"))
    }

    /// The app's English strings in a bundle of their own, made once per test process.
    private static func bundle() throws -> Bundle {
        if let made = EnglishMainBundle.bundle { return made }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-english-\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("en.lproj"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: strings, to: root.appendingPathComponent("en.lproj/Localizable.strings"))
        // The real executable under the bundle, so `Bundle.main.executableURL` (read by
        // `CompatibilityHelper` and others) is never nil while the swap is in place.
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(executable.lastPathComponent), withDestinationURL: executable)
        let info: NSDictionary = ["CFBundleIdentifier": "sluice.tests.english", "CFBundleDevelopmentRegion": "en", "CFBundleLocalizations": ["en"],
                                  "CFBundleExecutable": executable.lastPathComponent]
        try info.write(to: root.appendingPathComponent("Info.plist"))
        let made = try XCTUnwrap(Bundle(url: root))
        XCTAssertNotNil(made.executableURL)
        EnglishMainBundle.bundle = made
        return made
    }

    static func run<T>(_ body: () throws -> T) throws -> T {
        let table = try table()
        _ = try bundle()
        // Statics that read the main bundle once, touched before the swap so they keep the real one.
        _ = CompatibilityHelper.needed
        let original = try XCTUnwrap(class_getClassMethod(Bundle.self, #selector(getter: Bundle.main)))
        let replacement = try XCTUnwrap(class_getClassMethod(Bundle.self, #selector(getter: Bundle.sluiceEnglishMain)))
        // Names are cached in the language they were read in.
        AppNames.resetNames()
        EnglishMainBundle.active = true
        method_exchangeImplementations(original, replacement)
        defer {
            method_exchangeImplementations(original, replacement)
            EnglishMainBundle.active = false
            AppNames.resetNames()
        }
        return try Localization.rendering(english: table, body)
    }
}

private enum EnglishMainBundle {
    nonisolated(unsafe) static var bundle: Bundle?
    nonisolated(unsafe) static var active = false
}

extension Bundle {
    /// `Bundle.main` while `EnglishFixture.run` is drawing, on the main thread only (work on other
    /// threads keeps the real bundle); after the exchange this name calls the original getter.
    @objc fileprivate class var sluiceEnglishMain: Bundle {
        if Thread.isMainThread, EnglishMainBundle.active, let english = EnglishMainBundle.bundle { return english }
        return Bundle.sluiceEnglishMain
    }
}
