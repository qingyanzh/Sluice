import SwiftUI
import SluiceMenuKit

/// Why a latency test did not answer, from the core's error: the step that failed ("连接被拒绝",
/// "连接超时", "无法解析服务器地址", "TLS 握手未完成"), else the catalog's sentence; never the
/// generic "操作未完成" when the cause is known (6.9 事实).
enum NodeTestFailure {
    static func reason(_ raw: String) -> String {
        // A chain's failure names the hop it failed at: `relay hop "X": …`.
        let prefix = "relay hop \""
        if raw.hasPrefix(prefix), let end = raw.range(of: "\":", range: raw.index(raw.startIndex, offsetBy: prefix.count)..<raw.endIndex) {
            let hop = String(raw[raw.index(raw.startIndex, offsetBy: prefix.count)..<end.lowerBound])
            let rest = raw[end.upperBound...].trimmingCharacters(in: .whitespaces)
            return String(format: L("经过「%@」时%@"), subscriptionShortLabel(hop), step(rest))
        }
        return step(raw)
    }

    private static func step(_ raw: String) -> String {
        let text = raw.lowercased()
        if text.contains("refused") { return L("连接被拒绝") }
        if text.contains("deadline has elapsed") || text.contains("timed out") || text.contains("timeout") || text.contains("超时") { return L("连接超时") }
        if text.contains("authentication") || text.contains("auth failed") || text.contains("unauthorized") { return L("代理认证未通过") }
        if text.contains("lookup") || text.contains("resolve") || text.contains("dns") || text.contains("nodename nor servname") { return L("无法解析服务器地址") }
        if text.contains("tls") || text.contains("certificate") || text.contains("handshake") { return L("TLS 握手未完成") }
        if text.contains("unreachable") || text.contains("no route") { return L("服务器不可达") }
        // Unclassified: a short sentence here, the core's words on hover.
        let notice = NoticeCatalog.explain(raw)
        let explained = notice.title
        // The catalog's generic “操作未完成” (code `.failed`) says nothing a test row can use (VM 12-15).
        return explained == raw || explained.isEmpty || notice.code == .failed ? L("测试未完成") : explained
    }
}

extension Core {
    /// The core's words for why `reference`'s reading is a failure: the app's own last test, else
    /// a group test's answer for that member; "" when the reading failed without words; nil when
    /// its reading is not a failure. Read by the 原因 row only (`NodeFailureReasonRow`).
    func failureCause(of reference: String) -> String? {
        guard LatencyClassification(milliseconds: latencyLookup.latency(reference)) == .timeout else { return nil }
        if let error = nodeTests[reference]?.error { return error }
        return policyGroups.lazy.flatMap(\.options).first { $0.name == reference && $0.error != nil }?.error ?? ""
    }
}

/// Why `reference` passed without a round trip, in the core's words (`rtt_unavailable`); nil when
/// its reading is not that.
extension Core {
    func roundTripCause(of reference: String) -> String? {
        guard LatencyClassification(milliseconds: latencyLookup.latency(reference)) == .noRoundTrip else { return nil }
        if let reason = nodeTests[reference]?.rttUnavailable { return reason }
        return policyGroups.lazy.flatMap(\.options).first { $0.name == reference && $0.rttUnavailable != nil }?.rttUnavailable ?? ""
    }
}

/// A test that passed without a round trip: the latency reads "—" and this row says why, in a few
/// words, the core's own on hover. Not a problem: no verdict colour.
struct NodeRoundTripReasonRow: View {
    @Environment(Core.self) private var core
    let reference: String

    var body: some View {
        if let cause = core.roundTripCause(of: reference) {
            LabeledContent("原因") {
                Text(verbatim: L("测试通过，但测试地址不保持连接，没有往返延迟")).foregroundStyle(DS.ink2)
                    .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
            }
            .appHelp(cause.isEmpty ? L("内核未给出原因") : cause)
        }
    }
}

/// The 原因 row of a node whose test did not pass: what went wrong in the test's own terms
/// (`NodeTestFailure`), the core's words on hover. The reading itself says only "失败" (6.4);
/// the nodes and policy inspectors show this one row.
struct NodeFailureReasonRow: View {
    @Environment(Core.self) private var core
    let reference: String

    var body: some View {
        if let cause = core.failureCause(of: reference) {
            LabeledContent("原因") {
                Text(verbatim: NodeTestFailure.reason(cause)).foregroundStyle(Verdict.problem.color)
                    .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
            }
            .appHelp(cause.isEmpty ? L("内核未给出原因") : cause)
        }
    }
}
