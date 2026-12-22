import SluiceMenuKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The latest refused requests, newest first, in a short scrolling list.
struct BlockFeed: View {
    let blocks: [GuardStatus.Block]
    let running: Bool
    /// The owner's verdict: only layers 1–3 hold unverified connections.
    var network: NetworkVerdictPresentation = .allFine
    private var waiting: String? { network.networkDown ? network.waitingTitle : nil }
    private var networkUnavailable: Bool { waiting != nil }
    @PrivacySetting private var privacy
    @State private var showConnectivityHistory = false
    @State private var open: String?
    private var shownBlocks: [GuardStatus.Block] {
        blocks.filter { !networkUnavailable || showConnectivityHistory || !$0.heldForConnectivity }
    }

    /// Repeats folded into one row with a count; newest first.
    private var rows: [(block: GuardStatus.Block, count: Int)] {
        var order: [String] = [], groups: [String: (GuardStatus.Block, Int)] = [:]
        for block in shownBlocks {
            if let g = groups[block.groupKey] { groups[block.groupKey] = (g.0, g.1 + 1) }
            else { groups[block.groupKey] = (block, 1); order.append(block.groupKey) }
        }
        return order.compactMap { groups[$0] }.map { (block: $0.0, count: $0.1) }
    }

    var body: some View {
        if networkUnavailable {
            HStack(spacing: 8) {
                Text(EgressGuardPresentation.pausedLine(waiting ?? "")).font(DS.footnote).foregroundStyle(DS.ink2)
                Spacer(minLength: 4)
                if blocks.contains(where: \.heldForConnectivity) {
                    Button(showConnectivityHistory ? "收起记录" : "查看记录") { showConnectivityHistory.toggle() }
                        .inlineLink()
                }
            }.padding(.vertical, 8)
        }
        if shownBlocks.isEmpty && !networkUnavailable {
            HStack(spacing: 8) {
                Image(systemName: running ? "checkmark.shield" : "pause.circle").foregroundStyle(DS.ink2)
                Text(L(running ? "暂无被拦截的请求" : "Sluice 运行后显示")).font(DS.body).foregroundStyle(DS.ink2)
            }
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .center)
        } else if !shownBlocks.isEmpty {
            let rows = rows
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.block.id) { index, row in
                        Button { open = row.block.id } label: { line(row.block, count: row.count).contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .solidPopover(isPresented: Binding(get: { open == row.block.id }, set: { if !$0 { open = nil } }), arrowEdge: .trailing) {
                                BlockDetail(block: row.block, count: row.count)
                            }
                        if index < rows.count - 1 { Divider().opacity(0.4) }
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: min(CGFloat(rows.count), 3.5) * 46)
            .nestedScroll()
            .animation(.easeOut(duration: 0.2), value: blocks.first?.id)
        }
    }

    private func line(_ block: GuardStatus.Block, count: Int) -> some View {
        HStack(spacing: 12) {
            Group {
                // An app's own icon; a command-line program or an unknown process one tile, the
                // same for all (they showed the system's grey document and a dashed square).
                if let url = block.appURL, url.pathExtension == "app" {
                    Image(nsImage: AppLookup.icon(url.path)).resizable()
                } else {
                    RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous).fill(.quaternary)
                        .overlay {
                            Image(systemName: block.appURL == nil ? "questionmark" : "terminal")
                                .font(DS.footnote).imageScale(.small).foregroundStyle(DS.ink2)
                        }
                }
            }
            .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(block.host).font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                    if count > 1 {
                        Text("×\(count)").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2)
                            .padding(.horizontal, 4).quietPanel(in: Capsule())
                    }
                }
                detail(block).font(DS.footnote).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Text(block.time).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2)
            Image(systemName: "chevron.right").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink2.opacity(0.7))
        }
        .frame(height: 38)
        .appHelp(ConnectionNote.guardText(block.reason) + (block.node.map { "\n" + subscriptionNodeLabel($0) } ?? ""))
    }

    /// "Safari · 经 HK 01 · 出口 1.2.3.4", or "Safari · UDP 已拦截".
    private func detail(_ block: GuardStatus.Block) -> Text {
        var text = Text(verbatim: block.appName ?? L("未知来源")).foregroundStyle(DS.ink2)
        if let node = block.node {
            text = Text("\(text)\(Text(verbatim: " · " + L("经 \(subscriptionShortLabel(node))")).foregroundStyle(DS.ink2))" as LocalizedStringKey)
            if let ip = block.ips.first { text = Text("\(text)\(Text(verbatim: " · " + L("出口 ")).foregroundStyle(DS.ink2))\(Text(verbatim: privacy.exitIP(ip)).foregroundStyle(DS.ink2))" as LocalizedStringKey) }
        } else {
            text = Text("\(text)\(Text(verbatim: " · " + L(block.short)).foregroundStyle(DS.ink2))" as LocalizedStringKey)
        }
        return text
    }
}

/// Everything known about one refused request: when, which app and process, where to, through
/// what, and why.
struct BlockDetail: View {
    let block: GuardStatus.Block
    let count: Int
    @Environment(Core.self) private var core
    @PrivacySetting private var privacy
    /// The exits as shown and copied: masked while 出口 IP is hidden (`PrivacyDisplay`).
    private var exits: String { block.ips.map(privacy.exitIP).joined(separator: ", ") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if let url = block.appURL {
                    Image(nsImage: AppLookup.icon(url.path)).resizable().frame(width: 32, height: 32)
                } else {
                    Image(systemName: "app.dashed").font(DS.toolbarTitle).foregroundStyle(DS.ink2).frame(width: 32, height: 32)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: DS.inline) {
                        Text(block.host).font(DS.heading).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer(minLength: DS.inline)
                        PrivacyEyeButton(kind: .exitIP)
                    }
                    Text(ConnectionNote.guardText(block.reason)).font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                row("时间", DisplayFormat.dateTime(block.date) + (count > 1 ? L("（最近一次，共 \(count) 次）") : ""))
                row("应用", block.appName ?? L("未知"))
                row("进程", [block.process, block.pid.map { "PID \($0)" }].compactMap { $0 }.joined(separator: " · "))
                if let path = block.processPath { row("路径", path, code: true) }
                row("目标", block.target, code: true)
                if let network = block.network { row("协议", network) }
                row("节点", block.node.map(subscriptionNodeLabel) ?? "—")
                row("出口 IP", block.ips.isEmpty ? "—" : exits, code: true)
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            HStack {
                Button("在面板中显示") {
                    core.requestFocus = RequestFocus(requestID: block.requestID, host: block.host)
                    core.showPanel(.recent)
                }
                .glassButton()
                .appHelp(L(block.requestID == nil ? "在面板的最近请求中搜索此主机" : "打开面板并选中最近请求中的此项"))
                Spacer()
                Button("拷贝详情") { copyText(summary) }.glassButton()
            }
        }
        .padding(16).frame(width: 420)
    }

    private var summary: String {
        [L("时间：\(DisplayFormat.dateTime(block.date))"), L("应用：\(block.appName ?? "—")"),
         L("进程：\(block.process ?? "—")\(block.pid.map { " (PID \($0))" } ?? "")"), L("路径：\(block.processPath ?? "—")"),
         L("目标：\(block.target)"), L("协议：\(block.network ?? "—")"), L("节点：\(block.node.map(subscriptionNodeLabel) ?? "—")"),
         L("出口 IP：\(exits)"), L("原因：\(ConnectionNote.guardText(block.reason))")].joined(separator: "\n")
    }

    private func row(_ label: String, _ value: String, code: Bool = false, tone: Color? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(L(label)).font(DS.body).foregroundStyle(DS.ink2).frame(width: 56, alignment: .leading)
            Text(value.isEmpty ? "—" : value).font(code ? DS.code : DS.body).foregroundStyle(tone ?? DS.ink)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
    }
}
