import Foundation
import SwiftUI

/// The configuration's three UDP choices; static node capability and measured exits are
/// separate facts supplied by the core, never inferred from connection error strings.
enum GuardUDPMode: String, CaseIterable, Identifiable {
    case block, quic, allow
    var id: String { rawValue }
    var title: String {
        switch self {
        case .block: return L("拦截 UDP，使用 TCP")
        case .quic: return L("仅 QUIC（HTTP/3）")
        case .allow: return L("允许 UDP（含语音通话）")
        }
    }
}

struct GuardUDPExit: Decodable, Equatable {
    let state: String
    var ips: [String]? = nil
    var error: String? = nil
}

struct GuardPrivacyStatus: Decodable, Equatable {
    let ech: String
    let browserState: String
    let tcpFingerprint: String
    let latency: String
    let udpExitCheck: String
    enum CodingKeys: String, CodingKey {
        case ech, latency, browserState = "browser_state", tcpFingerprint = "tcp_fingerprint", udpExitCheck = "udp_exit_check"
    }
}

enum GuardPrivacyText {
    static func ech(_ code: String) -> String {
        switch code {
        case "mitm": return L("此主机启用 HTTPS 解密，未获取 ECH 配置")
        case "proxy_https": return L("ECH 配置经守护出口获取；需增强模式、浏览器与网站支持")
        case "local_only": return L("DNS 仅本地应答，未获取 ECH 配置")
        default: return L("ECH 配置由当前 DNS 与浏览器决定")
        }
    }

    static func udp(capability: String?, exit: GuardUDPExit?) -> String {
        switch capability {
        case "unsupported": return L("节点不支持 UDP")
        case "disabled": return L("节点已禁用 UDP")
        case "quic_blocked": return L("节点已禁用 QUIC")
        case "rejected": return L("节点拒绝连接")
        case "supported": break
        default: return L("内核未提供 UDP 能力")
        }
        switch exit?.state {
        case "verified": return L("UDP 探测出口与 TCP 样本一致")
        case "mismatch": return L("UDP 出口不匹配，已拦截")
        case "unstable": return L("UDP 出口不稳定，已拦截")
        case "leak": return L("UDP 使用本机出口，已拦截")
        case "failed": return L("UDP 出口检测失败，已拦截")
        case "expired": return L("UDP 出口验证已过期")
        case "checking": return L("正在检测 UDP 出口")
        default: return L("支持 UDP，出口尚未验证")
        }
    }
}

extension GuardStatus.Node {
    var udpText: String { GuardPrivacyText.udp(capability: udpCapability, exit: udpExit) }
    var udpTone: Color {
        guard udpCapability == "supported" else { return DS.ink3 }
        switch udpExit?.state {
        case "verified": return DS.ink2
        case "mismatch", "unstable", "leak": return Verdict.problem.color
        case "failed", "expired": return Verdict.attention.color
        default: return DS.ink3
        }
    }
}

struct GuardTransportStatus: Decodable, Equatable {
    let udpCapability: String
    let udpMode: String?
    let udpExit: GuardUDPExit?
    let tcpFingerprint: String
    let ech: String
    enum CodingKeys: String, CodingKey {
        case ech, udpCapability = "udp_capability", udpMode = "udp_mode", udpExit = "udp_exit", tcpFingerprint = "tcp_fingerprint"
    }
    var udpText: String { GuardPrivacyText.udp(capability: udpCapability, exit: udpExit) }
}

/// The same rows are rendered in the guard card and isolated appearance fixtures.
struct GuardProtocolSummary: View {
    let mode: GuardUDPMode
    let nodes: [GuardStatus.Node]
    let ech: String
    /// Leading on its own; trailing as the value of a form row.
    var alignment: HorizontalAlignment = .leading
    var body: some View {
        VStack(alignment: alignment, spacing: 4) {
            Text(mode.title).font(DS.bodyStrong).foregroundStyle(DS.ink2)
            ForEach(Array(nodes.prefix(4))) { node in
                Text(subscriptionShortLabel(node.node) + " · " + node.udpText)
                    .font(DS.footnote).foregroundStyle(node.udpTone).fixedSize(horizontal: false, vertical: true)
                    .appHelp(node.udpExit?.error ?? "")
            }
            if nodes.count > 4 { Text("另有 \(nodes.count - 4) 个节点").font(DS.footnote).foregroundStyle(DS.ink3) }
            Text(ech).font(DS.footnote).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(alignment == .trailing ? .trailing : .leading)
        .frame(maxWidth: alignment == .leading ? .infinity : nil, alignment: alignment == .leading ? .leading : .trailing)
    }
}

struct GuardUDPModePicker: View {
    @Binding var mode: GuardUDPMode
    var body: some View {
        ThemePicker(title: L("UDP 与 HTTP/3"), selection: $mode,
                    choices: GuardUDPMode.allCases.map { ThemeChoice(value: $0, title: L($0.title)) })
    }
}
