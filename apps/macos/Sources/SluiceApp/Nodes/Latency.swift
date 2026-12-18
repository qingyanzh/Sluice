import SluiceMenuKit

/// A latency in words for a badge and its spoken label: the figure as `DisplayFormat.latency`
/// writes it ("120 ms"), or what stands for it when there is none.
func latencyText(_ milliseconds: Int?) -> String {
    switch LatencyClassification(milliseconds: milliseconds) {
    case .untested: return "未测试"
    case .timeout: return "失败"
    case .noRoundTrip: return DisplayFormat.none
    default: return DisplayFormat.latency(milliseconds: milliseconds)
    }
}
