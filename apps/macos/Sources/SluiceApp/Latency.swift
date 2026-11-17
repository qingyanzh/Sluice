func latencyText(_ milliseconds: Int?) -> String {
    guard let milliseconds else { return "未测试" }
    return milliseconds < 0 ? "失败" : "\(milliseconds) ms"
}
