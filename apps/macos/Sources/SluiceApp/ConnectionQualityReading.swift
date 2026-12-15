import SluiceMenuKit
import SwiftUI

/// One outbound's real connections over five minutes (K1), in words and a colour: the only place
/// the activity page writes them (`design-system.md` 6.9 “同源”). The judgement is the core's
/// `verdict` (`stats::quality`, its 300/500 ms and 90/98% bounds); nothing here compares a
/// figure with a bound. Both figures are written together, since the core does not say which
/// one decided.
struct ConnectionQualityReading: Equatable {
    let quality: ConnectionQuality
    /// Whether the network below the exit is proven (`NetworkVerdictPresentation.networkWorks`,
    /// not confirming): until then a node's figures are evidence only and read in neutral ink.
    var judged = true

    /// The core's verdict as the page's vocabulary; nil without one (under ten connections), and
    /// neutral for a name a newer core adds.
    var coreVerdict: Verdict? {
        switch quality.verdict {
        case nil: nil
        case "ok": .ok
        case "attention": .attention
        case "problem": .problem
        default: .neutral
        }
    }

    /// The colour of the reading: the core's verdict while the network is proven, else neutral.
    var verdict: Verdict { judged ? coreVerdict ?? .neutral : .neutral }

    var hasConnections: Bool { quality.total > 0 }

    private var rate: String { DisplayFormat.percent(quality.successRate, rounding: .down) }
    /// The setup time, when there is a reading: none is written as nothing, never “—” in a sentence.
    private var setup: String? { quality.connectMs.map { DisplayFormat.latency(milliseconds: Int($0.rounded())) } }

    /// The inspector's reading: “成功率 97% · 建立耗时 240 ms”, or “暂无连接”.
    var text: String {
        guard hasConnections else { return L("暂无连接") }
        // Only target failures: no rate to write (it leaves them out), the count instead.
        guard quality.successRate != nil else { return String(format: L("目标失败 %lld 次"), quality.targetFailures) }
        return setup.map { String(format: L("成功率 %@ · 建立耗时 %@"), rate, $0) } ?? String(format: L("成功率 %@"), rate)
    }

    /// The card's exception (7.4 ③): only when the core judged attention or problem, the network
    /// is proven and the exit layer has not already failed on this node; never for DIRECT.
    func exception(isDirect: Bool, exitFailed: Bool) -> (String, Verdict)? {
        guard judged, !isDirect, !exitFailed, let verdict = coreVerdict, verdict == .attention || verdict == .problem else { return nil }
        let text = setup.map { String(format: L("近 5 分钟成功率 %@ · 建立耗时 %@"), rate, $0) } ?? String(format: L("近 5 分钟成功率 %@"), rate)
        return (text, verdict)
    }

    /// The hover text: the three counts and how the rate is counted.
    var help: String {
        String(format: L("成功 %lld 次，节点失败 %lld 次，目标失败 %lld 次。成功率不计目标失败，少于 10 次连接不作判定"),
               quality.success, quality.nodeFailures, quality.targetFailures)
    }
}

/// The inspector's row “近 5 分钟真实连接” (exit inspector's node group, this Mac's default route):
/// the reading coloured by the core's verdict (one object: no dot, 4.2), the counts on hover.
struct ConnectionQualityRow: View {
    let reading: ConnectionQualityReading
    var body: some View {
        LabeledContent(L("近 5 分钟真实连接")) {
            Text(verbatim: reading.text).monospacedDigit()
                .foregroundStyle(reading.hasConnections ? (reading.verdict == .neutral ? DS.ink2 : reading.verdict.color) : DS.ink3)
        }
        .appHelp(reading.hasConnections ? reading.help : "")
    }
}
