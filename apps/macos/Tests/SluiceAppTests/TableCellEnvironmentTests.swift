import XCTest

/// Table cells get what they show passed in: a `Table` builds the rows it inserts (expanding a
/// group, searching) outside the window's environment, and a cell that read `Core` from it
/// crashed the app ("No Observable object of type Core found": policy page 12-11, its current
/// cell 12-07).
final class TableCellEnvironmentTests: XCTestCase {
    func testNoCellReadsCoreFromTheEnvironment() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/SluiceApp").standardizedFileURL
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        let cell = try NSRegularExpression(pattern: #"struct (\w+Cell)\s*:\s*View\s*\{"#)
        var found: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in cell.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text), let name = Range(match.range(at: 1), in: text) else { continue }
                // The struct's body up to its first `var body`: where its properties are declared.
                let rest = text[range.upperBound...]
                let head = rest.range(of: "var body").map { rest[..<$0.lowerBound] } ?? rest.prefix(600)
                if head.contains("@Environment(Core.self)") { found.append("\(file.lastPathComponent): \(text[name])") }
            }
        }
        XCTAssertEqual(found, [], "table cells take Core (or what they need of it) as a parameter")
    }
}
