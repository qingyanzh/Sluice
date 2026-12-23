import SluiceMenuKit
import SwiftUI

/// What the nodes page's inspector says with nothing selected: the nodes in use now, and each region's
/// fastest.
struct NodesOverview: Equatable {
    struct Used: Equatable, Identifiable { let id: String, name: String, groups: String; let latency: Int? }
    struct Region: Equatable, Identifiable { let code: String, name: String; let count: Int; let best: Int?; var id: String { code } }
    var total = 0, sources = 0
    var used: [Used] = []
    var regions: [Region] = []

    init() {}
    init(rows: [NodeRow], sources: Int) {
        total = rows.count
        self.sources = sources
        used = rows.filter { !$0.users.isEmpty }.map { .init(id: $0.id, name: $0.name, groups: $0.users.joined(separator: L("、")), latency: $0.latency) }
        var byRegion: [String: (count: Int, best: Int?)] = [:]
        for row in rows {
            // Without a region too, so the counts add up to the nodes above.
            let code = row.regionCode
            var region = byRegion[code] ?? (0, nil)
            region.count += 1
            if let latency = row.latency, latency >= 0, latency != LatencyValue.noRoundTrip { region.best = min(region.best ?? latency, latency) }
            byRegion[code] = region
        }
        regions = byRegion.map { .init(code: $0.key, name: $0.key.isEmpty ? L("未识别地区") : NodeRegionFilter.name($0.key), count: $0.value.count, best: $0.value.best) }
            .sorted { ($0.code.isEmpty ? 1 : 0, $0.best ?? .max, -$0.count, $0.code) < ($1.code.isEmpty ? 1 : 0, $1.best ?? .max, -$1.count, $1.code) }
    }
}

struct NodesOverviewInspector: View {
    let overview: NodesOverview
    /// Shows a node in the table and here.
    let open: (String) -> Void

    var body: some View {
        Form {
            Section {} header: {
                InspectorTitle(title: L("全部节点"), detail: String(format: L("%@ 个节点，%@ 个来源"), DisplayFormat.count(overview.total), DisplayFormat.count(overview.sources)))
            }
            Section(L("正在使用")) {
                if overview.used.isEmpty { Text(L("没有策略组在使用这些节点")).foregroundStyle(DS.ink2) }
                ForEach(overview.used) { node in
                    Button { open(node.id) } label: {
                        HStack(spacing: DS.inline) {
                            RegionFlag(name: node.name)
                            Text(verbatim: node.groups).foregroundStyle(DS.ink).lineLimit(1).layoutPriority(1)
                            Text(verbatim: NodeRow.parts(of: node.name).name).foregroundStyle(DS.ink2).lineLimit(1)
                            Spacer(minLength: DS.inline)
                            reading(node.latency)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .appHelp(node.groups + "\n" + node.name)
                }
            }
            if !overview.regions.isEmpty {
                Section {
                    ForEach(overview.regions) { region in
                        HStack(spacing: DS.inline) {
                            RegionFlag(code: region.code)
                            Text(verbatim: region.name).foregroundStyle(DS.ink).lineLimit(1)
                            Text(verbatim: DisplayFormat.count(region.count)).foregroundStyle(DS.ink2).monospacedDigit()
                            Spacer(minLength: DS.inline)
                            reading(region.best)
                        }
                    }
                } header: {
                    HStack { Text(L("地区")); Spacer(); Text(L("最快")).font(DS.footnote).foregroundStyle(DS.ink2) }
                }
            }
            // The chart and the bars are drawn, not written: what their colours mean, once, here.
            Section(L("图例")) {
                legend(L("延迟图"), L("每个点是一个节点：蓝色正在使用，灰色未使用，红色测试失败"))
                legend(L("24 小时可用率"), L("每格一小时：绿色为通过，红色为失败，浅灰为没有测试"))
                legend(L("较慢"), L("往返延迟 200 ms 及以上"))
            }
        }
        .formStyle(.cards)
    }

    private func legend(_ title: String, _ words: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title).foregroundStyle(DS.ink)
            Text(verbatim: words).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reading(_ latency: Int?) -> some View {
        let reading = LatencyReading(milliseconds: latency)
        return Text(verbatim: reading.text).monospacedDigit().foregroundStyle(reading.color).fixedSize()
    }
}

/// An inspector's own title, on the page over its cards: whose details these are.
struct InspectorTitle: View {
    let title: String
    var detail = ""
    /// The flag of the region this name points to.
    var flag: String?
    var body: some View {
        HStack(spacing: DS.gap) {
            if let flag, NodeRegion.code(for: flag) != nil { RegionFlag(name: flag, large: true) }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(DS.display).foregroundStyle(DS.ink).lineLimit(2)
                if !detail.isEmpty { Text(verbatim: detail).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1) }
            }
        }
        .padding(.top, 4)
    }
}

/// A region's flag beside its words, its letters where macOS may draw none (`NodeRegion.flag`).
struct RegionFlag: View {
    var name = ""
    var code: String?
    var large = false
    var body: some View {
        let region = code ?? NodeRegion.code(for: name) ?? ""
        Group {
            if let flag = NodeRegion.flag(for: code == nil ? name : region) {
                Text(verbatim: flag).font(large ? .largeTitle : .title3)
            } else if !region.isEmpty {
                Text(verbatim: region).font(large ? DS.captionStrong : DS.regionCode).foregroundStyle(DS.ink2)
                    .frame(width: large ? 32 : 20, height: large ? 22 : 14)
                    .background(DS.barTrack, in: RoundedRectangle(cornerRadius: 3, style: .continuous))
            }
        }
        .frame(minWidth: 22)
        .accessibilityHidden(true)
    }
}
