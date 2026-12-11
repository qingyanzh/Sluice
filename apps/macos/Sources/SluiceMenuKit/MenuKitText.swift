/// Translation supplied by the host before creating menu views. Defaults to the source text.
public enum MenuKitText {
    public static let controlKeys = ["测试延迟", "正在测试… 请稍候", "测试失败 · 点按重试", "测试完成 · 重新测试", "超时", "失败", "未测试", "正在测试…"]
    public static func configure(translations: [String: String]) {
        translate = { translations[$0] ?? $0 }
    }
    nonisolated(unsafe) public static var translate: (String) -> String = { $0 }
}
