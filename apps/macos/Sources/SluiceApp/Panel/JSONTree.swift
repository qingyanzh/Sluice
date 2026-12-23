import SwiftUI

/// Where a JSON tree holds what is searched, found in one pass over every value: which match and
/// which have a match under them, by their place in reading order.
struct JSONTreeSearch: Sendable {
    let query: String
    /// Matches at most, as in a text (`CodeText.limit`); past it nothing more is opened.
    let count: Int
    fileprivate let matches: [Bool], holds: [Bool]
    /// How many places a value takes with everything under it.
    fileprivate let sizes: [Int32]

    /// Nil when the task it runs in was cancelled: the next letter is typed.
    init?(_ root: JSONNode, query: String) {
        var matches: [Bool] = [], holds: [Bool] = [], sizes: [Int32] = [], count = 0, stopped = false
        func visit(_ label: String?, _ node: JSONNode) -> Bool {
            let place = matches.count
            if place & 0xFFF == 0, Task.isCancelled { stopped = true }
            guard !stopped else { return false }
            let found = count < CodeText.limit && (label?.localizedCaseInsensitiveContains(query) == true || (!node.isContainer && node.summary.localizedCaseInsensitiveContains(query)))
            if found { count += 1 }
            matches.append(found); holds.append(false); sizes.append(1)
            var under = false
            switch node {
            case .object(let members): for member in members where visit(member.key, member.value) { under = true }
            case .array(let items): for (index, item) in items.enumerated() where visit(String(index), item) { under = true }
            default: break
            }
            holds[place] = under; sizes[place] = Int32(matches.count - place)
            return found || under
        }
        _ = visit(nil, root)
        guard !stopped else { return nil }
        self.query = query; self.count = count; self.matches = matches; self.holds = holds; self.sizes = sizes
    }
}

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

    static func rows(of root: JSONNode, toggled: Set<String>, search: JSONTreeSearch? = nil) -> [JSONTreeRow] {
        var out: [JSONTreeRow] = []
        func add(_ node: JSONNode, _ label: String?, _ id: String, _ depth: Int, _ place: Int) {
            let children = node.children
            // What holds a match is open while searching, whatever was closed.
            let open = children.isEmpty ? nil : (startsOpen(node, depth: depth) != toggled.contains(id)) || search?.holds[place] == true
            out.append(JSONTreeRow(id: id, depth: depth, label: label, value: node, open: open, matches: search?.matches[place] == true))
            guard open == true else { return }
            // Protocol Buffers repeat a field for each item of a list, and JSON does not forbid it.
            var seen: [String: Int] = [:], next = place + 1
            let repeats = if case .object = node { true } else { false }
            for child in children {
                var step = child.label.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
                if repeats {
                    let times = seen[child.label, default: 0] + 1
                    seen[child.label] = times
                    if times > 1 { step += "~#\(times)" }
                }
                add(child.value, child.label, id + "/" + step, depth + 1, next)
                if let search { next += Int(search.sizes[next]) }
            }
        }
        add(root, nil, "", 0, 0)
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
    /// Another number for another `root`: comparing two trees of megabytes takes long.
    var version = 0
    /// The rows it opens on, when whoever read the body has them.
    var opening: [JSONTreeRow]?
    let query: String
    /// The match brought into view, counted over all of them.
    let current: Int
    @Binding var matches: Int
    @State private var toggled: Set<String> = []
    /// Kept, not made while drawing: the rows of a long list take longer than a frame.
    @State private var rows: [JSONTreeRow] = []
    @State private var found: [String] = []
    /// The search the rows show; the last one stays until the next is done.
    @State private var search: JSONTreeSearch?
    @State private var searches = 0

    private struct Asked: Equatable { let version: Int, query: String }
    private struct Goal: Equatable { let searches: Int, current: Int }
    /// People type on: a search starts once they stop for this long.
    private static let pause = Duration.milliseconds(150)

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in line(row, isCurrent: found.indices.contains(current) && found[current] == row.id) }
                }
                .padding(.vertical, 8).padding(.horizontal, 12)
            }
            .onChange(of: version, initial: true) {
                search = nil
                if toggled.isEmpty, let opening { show(opening) } else { show() }
            }
            .task(id: Asked(version: version, query: query)) { await look() }
            // The first match as well as those stepped to. Rows not drawn yet have a guessed height,
            // so a far jump lands beside its row: once more when those around it are laid out.
            .task(id: Goal(searches: searches, current: current)) {
                guard search != nil, found.indices.contains(current) else { return }
                proxy.scrollTo(found[current], anchor: .center)
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                guard found.indices.contains(current) else { return }
                proxy.scrollTo(found[current], anchor: .center)
            }
        }
    }

    private func show(_ made: [JSONTreeRow]? = nil) {
        rows = made ?? JSONTreeRow.rows(of: root, toggled: toggled, search: search)
        found = search == nil ? [] : rows.filter(\.matches).map(\.id)
    }

    private func look() async {
        guard !query.isEmpty else {
            if search != nil { search = nil; show() }
            matches = 0
            return
        }
        do { try await Task.sleep(for: Self.pause) } catch { return }
        let work = Task.detached(priority: .userInitiated) { [root, query, toggled] in
            JSONTreeSearch(root, query: query).map { (search: $0, rows: JSONTreeRow.rows(of: root, toggled: toggled, search: $0)) }
        }
        let before = toggled
        guard let done = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() }), !Task.isCancelled else { return }
        search = done.search
        show(before == toggled ? done.rows : nil)
        searches += 1; matches = done.search.count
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
    private func toggle(_ id: String) {
        if toggled.contains(id) { toggled.remove(id) } else { toggled.insert(id) }
        show()
    }
}
