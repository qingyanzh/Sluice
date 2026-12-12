/// Translation supplied by the host before creating menu views. Defaults to the source text.
public enum MenuKitText {
    public static let controlKeys = ["测试延迟", "正在测试… 请稍候", "测试失败 · 点按重试", "测试完成 · 重新测试", "失败", "未测试", "正在测试…",
                                     "测试通过，无往返延迟"]
    /// Between the parts of a spoken label: the Chinese comma, or “, ” in a translated interface.
    public static var listSeparator: String { translate("测试延迟") == "测试延迟" ? "，" : ", " }
    public static func configure(translations: [String: String]) {
        translate = { translations[$0] ?? $0 }
    }
    nonisolated(unsafe) public static var translate: (String) -> String = { $0 }
}
