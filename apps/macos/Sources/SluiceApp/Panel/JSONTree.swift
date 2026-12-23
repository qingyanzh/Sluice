import SwiftUI

/// The rows of a JSON tree as drawn: a pure function of the value, what is open and what is searched.
struct JSONTreeRow: Identifiable, Equatable {
    /// The way to it from the root ("/items/0/name"), its members' names escaped; a name repeated in
    /// one object says which time it is ("/item~#2").
    let id: String
    let depth: Int
    let label: String?
    let value: JSONNode
    /// Nil where there is nothing to open.
    let open: Bool?
    let matches: Bool

    /// Everything two levels deep is open at first, unless a level is long.
    static func startsOpen(_ node: JSONNode, depth: Int) -> Bool { depth == 0 || (depth < 3 && node.children.count <= 50) }

    static func rows(of root: JSONNode, toggled: Set<String>, query: String) -> [JSONTreeRow] {
        var out: [JSONTreeRow] = []
        // What holds a match is open while searching, whatever was closed.
        func holds(_ node: JSONNode) -> Bool { node.children.contains { matches($0.label, $0.value) || holds($0.value) } }
        func matches(_ label: String?, _ node: JSONNode) -> Bool {
            guard !query.isEmpty else { return false }
            return label?.localizedCaseInsensitiveContains(query) == true || (!node.isContainer && node.summary.localizedCaseInsensitiveContains(query))
        }
        func add(_ node: JSONNode, _ label: String?, _ id: String, _ depth: Int) {
            let children = node.children
            let open = children.isEmpty ? nil : (startsOpen(node, depth: depth) != toggled.contains(id)) || (!query.isEmpty && holds(node))
            out.append(JSONTreeRow(id: id, depth: depth, label: label, value: node, open: open, matches: matches(label, node)))
            guard open == true else { return }
            // Protocol Buffers repeat a field for each item of a list, and JSON does not forbid it.
            var seen: [String: Int] = [:]
            let repeats = if case .object = node { true } else { false }
            for child in children {
                var step = child.label.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
                if repeats {
                    let times = seen[child.label, default: 0] + 1
                    seen[child.label] = times
                    if times > 1 { step += "~#\(times)" }
                }
                add(child.value, child.label, id + "/" + step, depth + 1)
            }
        }
        add(root, nil, "", 0)
        return out
    }
}

extension JSONNode {
    /// The value in one line: a container by how much it holds.
    var summary: String {
        switch self {
        case .object(let members): "{ " + Localization.count("%lld 项", members.count) + " }"
        case .array(let items): "[ " + Localization.count("%lld 项", items.count) + " ]"
        case .string(let text): text
        default: pretty()
        }
    }
}

/// A JSON body as a tree that opens and closes. Names in the second ink, values in the first: no
/// colour by type, which in this app is a verdict's.
struct JSONTree: View {
    let root: JSONNode
    let query: String
    /// The match brought into view, counted over all of them.
    let current: Int
    @Binding var matches: Int
    @State private var toggled: Set<String> = []

    var body: some View {
        let rows = JSONTreeRow.rows(of: root, toggled: toggled, query: query)
        let found = rows.filter(\.matches).map(\.id)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in line(row, isCurrent: found.indices.contains(current) && found[current] == row.id) }
                }
                .padding(.vertical, 8).padding(.horizontal, 12)
            }
            .onChange(of: found, initial: true) { _, found in matches = found.count }
            // Rows not drawn yet have a guessed height, so a far jump lands beside its row: once
            // more when those around it are laid out.
            .task(id: current) {
                guard current > 0, found.indices.contains(current) else { return }
                proxy.scrollTo(found[current], anchor: .center)
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                proxy.scrollTo(found[current], anchor: .center)
            }
        }
    }

    private func line(_ row: JSONTreeRow, isCurrent: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if let open = row.open {
                Button { toggle(row.id) } label: {
                    Image(systemName: "chevron.right").font(DS.footnote.weight(.semibold)).foregroundStyle(DS.ink2)
                        .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 16, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).accessibilityLabel(L(open ? "收起" : "展开"))
            } else { Color.clear.frame(width: 16, height: 1) }
            if let label = row.label { Text(verbatim: label + ":").foregroundStyle(DS.ink2) }
            Text(verbatim: row.value.summary).foregroundStyle(row.value.isContainer || row.value == .null ? DS.ink2 : DS.ink)
                .lineLimit(row.value.isContainer ? 1 : 6).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(DS.code)
        .padding(.leading, CGFloat(row.depth) * 16).padding(.vertical, 2)
        .background(isCurrent ? DS.rowSelected : row.matches ? DS.rowHover : .clear, in: RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous))
        .contextMenu {
            ContextCommands([.command(.copyValue), .command(.copyKey)], commands(row))
        }
    }

    private func commands(_ row: JSONTreeRow) -> CommandSet {
        var set = CommandSet()
        set.set(.copyValue) { copyText(row.value.isContainer ? row.value.pretty() : row.value.summary) }
        set.set(.copyKey, enabled: row.label != nil) { copyText(row.label ?? "") }
        return set
    }
    private func toggle(_ id: String) { if toggled.contains(id) { toggled.remove(id) } else { toggled.insert(id) } }
}
