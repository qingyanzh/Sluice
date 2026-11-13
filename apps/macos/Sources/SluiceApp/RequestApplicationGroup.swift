import SwiftUI

/// Stable application sections preserve request order inside each application.
/// Both the picker and the section use the same key, including helper processes.
struct RequestApplicationGroup<Row>: Identifiable {
    let id: String
    let rows: [Row]

    static func group(_ rows: [Row], process: (Row) -> String?,
                      key: (String?) -> String = ApplicationRequestFilter.key) -> [Self] {
        let groups = Dictionary(grouping: rows) { key(process($0)) }
        return groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { Self(id: $0, rows: groups[$0] ?? []) }
    }
}

struct RequestApplicationHeader: View {
    let name: String
    let process: String?
    let count: Int
    let collapsed: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(DS.ink2).frame(width: 12)
                Image(nsImage: AppNames.icon(process)).resizable().frame(width: 24, height: 24)
                Text(verbatim: name == "未识别应用" ? L(name) : name)
                    .font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Text("\(count) 个请求").font(DS.small.monospacedDigit()).foregroundStyle(DS.ink2)
            }
            .padding(.horizontal, 12).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Pinned while scrolling, so it rounds its own corners to sit inside the panel.
            .surfaceFill(DS.surface, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            // A drawn hairline: a Divider here would take the row's horizontal stack and stand upright.
            .overlay(alignment: .bottom) { Rectangle().fill(DS.hairline).frame(height: 0.5).padding(.horizontal, 10) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(collapsed ? L("已折叠") : L("已展开"))
    }
}
