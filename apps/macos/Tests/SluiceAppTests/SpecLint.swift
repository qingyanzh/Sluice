import XCTest

/// What the design-standard checks share: the app's sources and the register of exceptions,
/// `apps/macos/Tests/design-token-backlog.md` (one row per check and file, with a count, a
/// reason and when it goes). A file over its count has a new use and fails; a file under it has
/// been cleaned up and its row must come down too, so the register only shrinks.
enum SpecLint {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../..").standardized

    /// The Swift files of these source folders, by file name, with their lines.
    static func sources(_ folders: [String] = ["SluiceApp"]) throws -> [(name: String, lines: [String])] {
        try folders.flatMap { folder in
            let directory = root.appendingPathComponent("apps/macos/Sources/\(folder)")
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "swift" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
                .map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8).components(separatedBy: "\n")) }
        }
    }

    /// Whether a line is a comment only.
    static func isComment(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespaces).hasPrefix("//") }

    /// The registered count per file for one check.
    static func registered(_ check: String) throws -> [String: Int] {
        let section = try String(contentsOf: root.appendingPathComponent("apps/macos/Tests/design-token-backlog.md"), encoding: .utf8)
        let row = try NSRegularExpression(pattern: #"^\| \#(NSRegularExpression.escapedPattern(for: check)) \| `([^`]+)` \| ([0-9]+) \|"#, options: .anchorsMatchLines)
        var counts: [String: Int] = [:]
        for match in row.matches(in: section, range: NSRange(section.startIndex..., in: section)) {
            let ns = section as NSString
            counts[ns.substring(with: match.range(at: 1)), default: 0] += Int(ns.substring(with: match.range(at: 2))) ?? 0
        }
        return counts
    }

    /// Compares what a check found (places per file) with the register.
    static func assertRegistered(check: String, found: [String: [String]], why: String,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let registered = try registered(check)
        // `SPEC_LINT_DUMP=<file>`: writes what was found as register rows (XCTest cuts long
        // failure messages), for registering a new check's existing uses.
        if let dump = ProcessInfo.processInfo.environment["SPEC_LINT_DUMP"], !dump.isEmpty {
            let rows = found.sorted { $0.key < $1.key }.map { "| \(check) | `\($0.key)` | \($0.value.count) | |" }.joined(separator: "\n")
            if let handle = FileHandle(forWritingAtPath: dump) ?? (FileManager.default.createFile(atPath: dump, contents: nil) ? FileHandle(forWritingAtPath: dump) : nil) {
                handle.seekToEndOfFile(); handle.write(Data((rows + "\n").utf8)); handle.closeFile()
            }
        }
        var problems: [String] = []
        for (name, uses) in found.sorted(by: { $0.key < $1.key }) where uses.count > registered[name, default: 0] {
            problems.append("\(name): \(uses.count) uses, \(registered[name, default: 0]) registered — new: \(uses.joined(separator: ", "))")
        }
        for (name, count) in registered.sorted(by: { $0.key < $1.key }) where found[name, default: []].count < count {
            problems.append("\(name): \(count) registered, \(found[name, default: []].count) left — lower the row in apps/macos/Tests/design-token-backlog.md")
        }
        XCTAssertEqual(problems, [], "\(check): \(why)", file: file, line: line)
    }

    /// Counts each file's matches of `pattern` outside its owners' blocks and compares them with
    /// the register.
    static func assertOnlyRegistered(check: String, pattern: String, owners: [(file: String, block: String)],
                                     exempt: String? = nil, folders: [String] = ["SluiceApp"], why: String,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        let regex = try NSRegularExpression(pattern: pattern)
        let skip = try exempt.map { try NSRegularExpression(pattern: $0) }
        // Lines that define a token (`static let ok = …`) are the palette, not a use of it.
        let definition = try NSRegularExpression(pattern: #"^\s*(?:private |fileprivate )?static (?:let|var) \w+(?:: [\w<>]+)? = "#)
        var found: [String: [String]] = [:]
        for (name, lines) in try sources(folders) {
            var owned = IndexSet()
            for owner in owners where owner.file == name {
                owned.formUnion(owner.block.isEmpty ? IndexSet(integersIn: 0..<lines.count) : block(owner.block, in: lines))
            }
            for (number, line) in lines.enumerated() where !owned.contains(number) && !isComment(line) {
                var text = line
                if let skip { text = skip.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "") }
                if definition.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil { continue }
                let hits = regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
                if hits > 0 { found[name, default: []].append(contentsOf: Array(repeating: "\(name):\(number + 1)", count: hits)) }
            }
        }
        try assertRegistered(check: check, found: found, why: why, file: file, line: line)
    }

    /// The lines of a declaration's body, from the line that starts with `declaration` to its
    /// closing brace.
    static func block(_ declaration: String, in lines: [String]) -> IndexSet {
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(declaration) }) else { return [] }
        var depth = 0, opened = false
        for index in start..<lines.count {
            for character in lines[index] {
                if character == "{" { depth += 1; opened = true } else if character == "}" { depth -= 1 }
            }
            if opened && depth <= 0 { return IndexSet(integersIn: start...index) }
        }
        return IndexSet(integersIn: start..<lines.count)
    }

    /// The text from the brace at `open` to the brace that closes it.
    static func braced(_ text: String, from open: String.Index) -> Substring {
        var depth = 0
        var index = open
        while index < text.endIndex {
            if text[index] == "{" { depth += 1 } else if text[index] == "}" { depth -= 1; if depth == 0 { return text[open...index] } }
            index = text.index(after: index)
        }
        return text[open...]
    }

    /// The closure written after a call whose opening parenthesis is at `paren`: the first brace
    /// after the matching closing parenthesis.
    static func trailingClosure(_ text: String, afterParenAt paren: String.Index) -> Substring? {
        var depth = 0
        var index = paren
        while index < text.endIndex {
            if text[index] == "(" { depth += 1 } else if text[index] == ")" { depth -= 1; if depth == 0 { break } }
            index = text.index(after: index)
        }
        guard index < text.endIndex, let open = text[index...].firstIndex(of: "{") else { return nil }
        // Only a closure that follows directly (whitespace or a label such as `content:`).
        let between = text[text.index(after: index)..<open]
        guard between.allSatisfy({ $0.isWhitespace || $0.isLetter || $0 == ":" }) else { return nil }
        return braced(text, from: open)
    }
}
