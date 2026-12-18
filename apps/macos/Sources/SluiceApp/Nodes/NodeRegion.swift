import Foundation

/// The region a node's name points to (香港, HK, 🇭🇰…), as a flag for lists. Names only: a
/// node's confirmed exit lives elsewhere; this is a reading aid, never a routing decision.
enum NodeRegion {
    private static let names: [(String, [String])] = [
        ("HK", ["香港", "港"]), ("TW", ["台湾", "台灣", "台北"]), ("JP", ["日本", "东京", "大阪"]),
        ("SG", ["新加坡", "狮城"]), ("US", ["美国", "美國", "洛杉矶", "硅谷", "西雅图", "纽约"]),
        ("KR", ["韩国", "首尔"]), ("GB", ["英国", "伦敦"]), ("DE", ["德国", "法兰克福"]),
        ("FR", ["法国", "巴黎"]), ("CA", ["加拿大"]), ("AU", ["澳大利亚", "澳洲", "悉尼"]),
        ("RU", ["俄罗斯"]), ("IN", ["印度"]), ("NL", ["荷兰"]), ("TR", ["土耳其"]),
        ("MO", ["澳门"]), ("MY", ["马来西亚"]), ("TH", ["泰国"]), ("VN", ["越南"]),
        ("PH", ["菲律宾"]), ("ID", ["印尼", "印度尼西亚"]), ("AR", ["阿根廷"]), ("BR", ["巴西"]),
        ("CN", ["中国", "回国"]),
    ]
    private static let codes: Set<String> = ["HK", "TW", "JP", "SG", "US", "KR", "UK", "GB", "DE", "FR", "CA", "AU",
                                             "RU", "IN", "NL", "TR", "MO", "MY", "TH", "VN", "PH", "AR", "BR"]

    /// An ISO region code, or nil when the name says nothing about where the node is.
    static func code(for name: String) -> String? {
        for scalar in name.unicodeScalars where (0x1F1E6...0x1F1FF).contains(scalar.value) {
            let scalars = Array(name.unicodeScalars)
            if let i = scalars.firstIndex(of: scalar), i + 1 < scalars.count, (0x1F1E6...0x1F1FF).contains(scalars[i + 1].value) {
                return String([scalars[i], scalars[i + 1]].map { Character(UnicodeScalar($0.value - 0x1F1E6 + 65)!) })
            }
        }
        for (code, words) in names where words.contains(where: name.contains) {
            // "港" alone matches too much ("港澳" aside); only as a whole short word.
            if code == "HK", !name.contains("香港"), !name.hasPrefix("港") { continue }
            return code
        }
        let tokens = name.uppercased().split { !$0.isLetter || $0.unicodeScalars.contains { $0.value > 127 } }
        if let token = tokens.first(where: { codes.contains(String($0)) }) { return token == "UK" ? "GB" : String(token) }
        return nil
    }

    /// The flag emoji, except where macOS may not draw one (🇹🇼 shows as a crossed box on
    /// Macs set to mainland China): those are shown by their code instead.
    static func flag(for name: String) -> String? {
        code(for: name).flatMap { $0 == "TW" ? nil : $0 }.map { code in String(code.unicodeScalars.compactMap { UnicodeScalar(0x1F1E6 + $0.value - 65) }.map(Character.init)) }
    }
}
