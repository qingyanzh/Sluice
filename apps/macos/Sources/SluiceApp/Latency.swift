import SluiceMenuKit

/// A latency in words for a badge and its spoken label: the figure as `DisplayFormat.latency`
/// writes it ("120 ms"), or what stands for it when there is none.
func latencyText(_ milliseconds: Int?) -> String {
    guard let milliseconds else { return "未测试" }
    return milliseconds < 0 ? "失败" : DisplayFormat.latency(milliseconds: milliseconds)
}
