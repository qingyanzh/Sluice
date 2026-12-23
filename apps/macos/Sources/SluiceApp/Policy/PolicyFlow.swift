import SluiceMenuKit
import SwiftUI

/// The reference graph as a flow, left to right: the policies rules choose (each with how many
/// rules choose it), the groups they reach, and the exits traffic finally leaves by. Links stay
/// quiet until a box is hovered or chosen; then its whole path lights up and the rest fades.
struct PolicyFlowWindow: View {
    @Environment(Core.self) var core
    @State private var rules: [RuleRow] = []
    /// The profile's groups as loaded with its rules; the live list until that load finishes.
    @State private var loadedGroups: [PolicyGroup]?
    @State private var error: String?
    @State private var focus: String?
    /// One line chosen on its own; a box or the search takes its place.
    @State private var link: PolicyFlowLayout.Link?
    @State private var query = ""
    @State private var viewport: CGFloat = 0
    @State private var loading = true
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        let groups = loadedGroups ?? core.policyGroups
        let layout = PolicyFlowLayout(groups: groups.map { ($0.group, $0.type, $0.options.map(\.name)) },
                                      rules: rules.map { ($0.id, $0.type.uppercased(), $0.policy) })
        // The main window's frame: the title and counts in the toolbar over the page colour (no
        // system title band), the search and legend as the page's first row.
        VStack(spacing: 0) {
            if let error { ErrorText(raw: error).padding(.horizontal, DS.gutter).padding(.bottom, 12) }
            if !loading && layout.columns.isEmpty {
                EmptyState(icon: "point.3.connected.trianglepath.dotted", title: L("暂无引用"),
                           detail: L("此配置暂无规则和策略组"), action: nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    PolicyFlowCanvas(layout: layout, focus: $focus, link: $link, boxWidth: PolicyFlowCanvas.boxWidth(for: viewport, columns: layout.columns.count))
                        .padding(.horizontal, DS.gutter).padding(.top, 8).padding(.bottom, 20)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewport = $0 }
                // Opens at the top-left corner, where the first column and its heading are.
                .defaultScrollAnchor(.topLeading)
                .overlay { if loading { ProgressView() } }
            }
        }
        .onChange(of: focus) { _, box in if box != nil { link = nil } }
        // Esc first clears a highlighted group or line, then closes the window.
        .background(EscapeKey(active: true) {
            if focus != nil || link != nil { focus = nil; link = nil } else { dismissWindow(id: "policy-flow") }
        })
        .paneHeader {
            PaneHeader(title: "引用关系", subtitle: String(format: L("%lld 个策略组 · %lld 条规则"), groups.count, rules.count)) {
                SearchField(prompt: L("节点或策略组"), text: $query)
                    .frame(width: 240)
                    .onChange(of: query) { _, text in
                        let match = layout.first(matching: text)
                        withMotion(DS.spring) { focus = match }
                    }
                // Category colours only: groups and nodes by their hue; DIRECT and REJECT are
                // policy actions, which take no colour.
                HStack(spacing: 12) {
                    legend("signpost.right", PolicyGroupKind.tint("select"), "策略组")
                    legend(Symbols.node, DS.iconRest, "节点")
                    legend(Symbols.direct, DS.ink2, "直连")
                    legend("nosign", DS.ink2, "拒绝")
                    // The boxes' own capsule with a letter for the number: “3 规则数” read as a count.
                    Text("N 条规则").font(DS.footnote).foregroundStyle(DS.ink2)
                        .padding(.horizontal, 8).frame(height: 18).background(.fill.tertiary, in: Capsule())
                        .appHelp("直接选中该项的规则数量")
                }
                .padding(.leading, 8)
            } trailing: {
                // How to use the graph, in the row rather than floating over it; once a path is
                // pinned, the way back.
                if focus != nil || link != nil {
                    Button(L("显示全部")) { withMotion(DS.spring) { focus = nil; link = nil; query = "" } }
                        .transition(.opacity)
                }
            }
        }
        .frame(minWidth: 980, minHeight: 600)
        .hidingSystemToolbarTitle()
        // Opens on the graph, not with a caret in the search field, as the settings
        // window does; ⌘F still puts the caret there.
        .task {
            try? await Task.sleep(for: .milliseconds(80))
            if query.isEmpty, let window = NSApp.keyWindow, window.firstResponder is NSText { window.makeFirstResponder(nil) }
        }
        // No backdrop of its own: the window keeps the system's background.
        .task(id: core.configPath) {
            do { (rules, loadedGroups) = try await core.loadedRulesAndGroups(path: core.configPath) } catch { self.error = error.localizedDescription }
            loading = false
        }
    }

    private func legend(_ icon: String, _ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(DS.footnote).fontWeight(.semibold).foregroundStyle(color)
            Text(L(text)).font(DS.footnote).foregroundStyle(DS.ink2)
        }
    }
}

/// Boxes in columns and the links between them, worked out once from groups and rules.
struct PolicyFlowLayout {
    enum Kind: Hashable { case group(String), node, nodes, direct, reject }
    struct Box: Identifiable, Hashable {
        let id: String
        let title: String
        let detail: String
        let kind: Kind
        var column: Int
        /// Rules that choose this box, and their types in first-use order.
        var rules = 0
        var ruleTypes: [String] = []
        var final = false
        /// Full names, for help text and search.
        var names: [String] = []
    }
    struct Link: Hashable { let from: String; let to: String }

    private(set) var columns: [[Box]] = []
    private(set) var links: [Link] = []

    /// More nodes than this under one group are one "N 个节点" box.
    static let nodeLimit = 4

    init(groups: [(name: String, type: String, members: [String])], rules: [(number: Int, type: String, policy: String)]) {
        let byName = Dictionary(groups.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var boxes: [String: Box] = [:]
        var order: [String] = []
        func add(_ box: Box) { if boxes[box.id] == nil { boxes[box.id] = box; order.append(box.id) } }
        func exitID(_ name: String) -> String {
            Outbound.isDirect(name) ? "exit:DIRECT" : Outbound.isReject(name) ? "exit:REJECT" : "node:" + name
        }
        func addExit(_ name: String) -> String {
            let id = exitID(name)
            switch id {
            case "exit:DIRECT": add(Box(id: id, title: Outbound.title(Outbound.direct), detail: "DIRECT", kind: .direct, column: -1, names: ["DIRECT"]))
            case "exit:REJECT": add(Box(id: id, title: Outbound.title(Outbound.reject), detail: "REJECT", kind: .reject, column: -1, names: ["REJECT"]))
            default: add(Box(id: id, title: subscriptionShortLabel(name), detail: Self.source(of: name) ?? L("节点"), kind: .node, column: -1, names: [name]))
            }
            return id
        }

        // The policies rules choose, in the order rules first choose them; each carries its rules.
        var depth: [String: Int] = [:]
        var chosen: [String] = []
        var ruleCounts: [String: (Int, [String], Bool)] = [:]
        for rule in rules {
            let id = byName[rule.policy] != nil ? rule.policy : exitID(rule.policy)
            if byName[rule.policy] != nil {
                if depth[rule.policy] == nil { depth[rule.policy] = 0; chosen.append(rule.policy) }
            } else {
                _ = addExit(rule.policy)
            }
            ruleCounts[id, default: (0, [], false)].0 += 1
            if rule.type == "FINAL" { ruleCounts[id]!.2 = true }
            else if !ruleCounts[id]!.1.contains(rule.type) { ruleCounts[id]!.1.append(rule.type) }
        }
        // Every group a chosen policy reaches, at the deepest level a path puts it on.
        func visit(_ name: String, _ level: Int, _ path: Set<String>) {
            guard !path.contains(name), level < 12 else { return }
            depth[name] = max(depth[name] ?? 0, level)
            guard let group = byName[name] else { return }
            for member in group.members where byName[member] != nil { visit(member, level + 1, path.union([name])) }
        }
        for name in chosen { visit(name, 0, []) }
        let reached = depth.keys.sorted { (depth[$0]!, chosen.firstIndex(of: $0) ?? .max, $0) < (depth[$1]!, chosen.firstIndex(of: $1) ?? .max, $1) }
        for name in reached {
            guard let group = byName[name] else { continue }
            let leaves = group.members.filter { byName[$0] == nil }
            let nodes = leaves.filter { !Outbound.isBuiltIn($0) }
            // As the policy table writes a group: its way and how many members (all of them).
            // The count and its unit kept together: a wrap put "个" alone on a line.
            let detail = L(PolicyGroupKind.label(group.type)) + " · " + L("\(DisplayFormat.count(group.members.count)) 个").replacingOccurrences(of: " ", with: "\u{00A0}")
            add(Box(id: name, title: subscriptionShortLabel(name), detail: detail, kind: .group(group.type), column: depth[name]!, names: [name]))
            for member in group.members where byName[member] != nil { links.append(Link(from: name, to: member)) }
            for leaf in leaves where !nodes.contains(leaf) { links.append(Link(from: name, to: addExit(leaf))) }
            if nodes.count > Self.nodeLimit {
                // Groups listing the same nodes share one box, so "全部节点" and "自动选择" meet there.
                let id = "nodes:" + nodes.sorted().joined(separator: "\u{1F}")
                let sources = Array(Set(nodes.compactMap(Self.source(of:)))).sorted()
                add(Box(id: id, title: String(format: L("%lld 个节点"), nodes.count),
                        detail: (sources.count == 1 ? sources[0] + " · " : "") + subscriptionShortLabel(nodes.sorted()[0]) + L(" 等"),
                        kind: .nodes, column: -1, names: nodes))
                links.append(Link(from: name, to: id))
            } else {
                for node in nodes { links.append(Link(from: name, to: addExit(node))) }
            }
        }
        links = Array(NSOrderedSet(array: links)) as? [Link] ?? links

        // Exits all stand in the last column, so every column means one thing.
        let exitColumn = (boxes.values.filter { $0.column >= 0 }.map(\.column).max() ?? -1) + 1
        for id in order where boxes[id]!.column < 0 { boxes[id]!.column = exitColumn }
        for (id, count) in ruleCounts {
            boxes[id]?.rules = count.0
            boxes[id]?.ruleTypes = count.1
            boxes[id]?.final = count.2
        }
        var grid = (0...max(exitColumn, 0)).map { column in order.compactMap { boxes[$0] }.filter { $0.column == column } }
        grid = Self.untangle(grid, links: links)
        columns = grid.filter { !$0.isEmpty }
    }

    /// "@Airport/HK 01" → "Airport"; plain names have no source.
    static func source(of reference: String) -> String? {
        guard reference.hasPrefix("@"), let slash = reference.firstIndex(of: "/") else { return nil }
        return String(reference[reference.index(after: reference.startIndex)..<slash]).removingPercentEncoding
    }

    /// Orders each column by where its neighbours sit (the barycentre method), a few sweeps each
    /// way, so links cross less. The first column keeps rule order: it says what matches first.
    static func untangle(_ grid: [[Box]], links: [Link]) -> [[Box]] {
        var grid = grid
        guard grid.count > 1 else { return grid }
        var parents: [String: [String]] = [:], children: [String: [String]] = [:]
        for link in links { parents[link.to, default: []].append(link.from); children[link.from, default: []].append(link.to) }
        func positions() -> [String: Double] {
            var out: [String: Double] = [:]
            for column in grid { for (i, box) in column.enumerated() { out[box.id] = Double(i) / Double(max(column.count - 1, 1)) } }
            return out
        }
        func sort(_ c: Int, by neighbours: [String: [String]]) {
            let at = positions()
            grid[c] = grid[c].enumerated().sorted { a, b in
                func centre(_ box: Box, _ fallback: Int) -> Double {
                    let ps = (neighbours[box.id] ?? []).compactMap { at[$0] }
                    return ps.isEmpty ? (at[box.id] ?? Double(fallback)) : ps.reduce(0, +) / Double(ps.count)
                }
                let ca = centre(a.element, a.offset), cb = centre(b.element, b.offset)
                return ca == cb ? a.offset < b.offset : ca < cb
            }.map(\.element)
        }
        for _ in 0..<3 {
            for c in 1..<grid.count { sort(c, by: parents) }
            for c in stride(from: grid.count - 2, through: 1, by: -1) { sort(c, by: children) }
        }
        for c in 1..<grid.count { sort(c, by: parents) }
        return grid
    }

    /// Every box on a path through `id`, upstream and downstream.
    func path(through id: String) -> Set<String> {
        var lit: Set<String> = [id]
        var down = [id], up = [id]
        while let next = down.popLast() { for link in links where link.from == next && lit.insert(link.to).inserted { down.append(link.to) } }
        while let next = up.popLast() { for link in links where link.to == next && lit.insert(link.from).inserted { up.append(link.from) } }
        return lit
    }

    /// The first box whose name contains `text`, groups before exits.
    func first(matching text: String) -> String? {
        let words = text.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty else { return nil }
        return columns.joined().first { box in
            box.title.localizedCaseInsensitiveContains(words) || box.names.contains { subscriptionShortLabel($0).localizedCaseInsensitiveContains(words) }
        }?.id
    }

    func box(_ id: String) -> Box? { columns.joined().first { $0.id == id } }
}

private struct BoxFrames: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

struct PolicyFlowCanvas: View {
    let layout: PolicyFlowLayout
    @Binding var focus: String?
    var link: Binding<PolicyFlowLayout.Link?> = .constant(nil)
    @State private var hovered: String?
    @State private var hoveredLink: PolicyFlowLayout.Link?

    /// The boxes share the window's width, 216–360 pt each: at a fixed 216 pt a wide window was
    /// half empty while names wrapped to three or four lines.
    var boxWidth: CGFloat = 236
    static func boxWidth(for viewport: CGFloat, columns: Int) -> CGFloat {
        guard viewport.isFinite, viewport > 0, columns > 0 else { return 216 }
        let room = viewport - 2 * DS.gutter - 32 * CGFloat(columns - 1)
        return min(360, max(216, (room / CGFloat(columns)).rounded(.down)))
    }

    var body: some View {
        let shown = focus ?? hovered
        // A box lights every path through it; one line, chosen or under the pointer, only itself.
        let single = link.wrappedValue ?? (shown == nil ? hoveredLink : nil)
        let lit = single.map { [$0.from, $0.to] } ?? shown.map(layout.path(through:))
        let kinds = Dictionary(layout.columns.joined().map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        HStack(alignment: .top, spacing: 32) {
            ForEach(Array(layout.columns.enumerated()), id: \.offset) { index, column in
                VStack(alignment: .leading, spacing: 12) {
                    columnTitle(index, of: layout.columns.count, count: column.count)
                    ForEach(column) { box in
                        boxView(box, lit: lit)
                            .anchorPreference(key: BoxFrames.self, value: .bounds) { [box.id: $0] }
                    }
                }
                .frame(width: boxWidth)
            }
        }
        .backgroundPreferenceValue(BoxFrames.self) { anchors in
            GeometryReader { proxy in
                // Quiet links first, the lit path on top of them.
                let lights = { (one: PolicyFlowLayout.Link) -> Bool in single.map { $0 == one } ?? on(one, lit) }
                let ordered = layout.links.filter { !lights($0) } + layout.links.filter(lights)
                let frames = anchors.mapValues { proxy[$0] }
                let routes = Self.routes(layout.links, columns: layout.columns.map { $0.map(\.id) }, frames: frames)
                ForEach(ordered, id: \.self) { link in
                    if let route = routes[link] {
                        let active = lights(link)
                        Path { path in
                            path.move(to: route[0])
                            // Between two columns a curve; past a column straight, in the gap between its boxes.
                            for (index, end) in route.enumerated().dropFirst() {
                                let start = route[index - 1]
                                if index.isMultiple(of: 2) { path.addLine(to: end); continue }
                                let bend = (end.x - start.x) * Self.bend
                                path.addCurve(to: end, control1: CGPoint(x: start.x + bend, y: start.y), control2: CGPoint(x: end.x - bend, y: end.y))
                            }
                        }
                        .stroke(active ? color(for: link, kinds: kinds) : lit == nil ? DS.ink.opacity(0.16) : DS.ink.opacity(0.05),
                                style: StrokeStyle(lineWidth: active ? 1.8 : 1, lineCap: .round, lineJoin: .round))
                    }
                }
                // Over the lines, under the boxes: the line nearest the pointer, since those that
                // share a gap run two points apart.
                Color.clear.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        let next: PolicyFlowLayout.Link? = switch phase {
                        case .active(let point): Self.link(at: point, routes: routes, frames: frames)
                        case .ended: nil
                        }
                        if hoveredLink != next { hoveredLink = next }
                    }
                    .onTapGesture(coordinateSpace: .local) { point in
                        let chosen = Self.link(at: point, routes: routes, frames: frames)
                        withMotion(DS.spring) {
                            if chosen != nil { focus = nil }
                            link.wrappedValue = chosen == link.wrappedValue ? nil : chosen
                        }
                    }
            }
        }
        .motion(DS.highlight, value: shown)
        .motion(DS.highlight, value: single)
    }

    /// Where each link runs: from its box to the next column's edge, then, for every column it only
    /// passes, in at one side and out at the other through the gap between boxes nearest its way.
    /// Drawn straight, it went under the box in between and read as that box's own link.
    static func routes(_ links: [PolicyFlowLayout.Link], columns: [[String]], frames: [String: CGRect]) -> [PolicyFlowLayout.Link: [CGPoint]] {
        var place: [String: Int] = [:]
        for (index, column) in columns.enumerated() { for id in column { place[id] = index } }
        var taken: [String: Int] = [:]
        var out: [PolicyFlowLayout.Link: [CGPoint]] = [:]
        for link in links {
            guard let from = frames[link.from], let to = frames[link.to], let first = place[link.from], let last = place[link.to] else { continue }
            let start = CGPoint(x: from.maxX, y: from.midY), end = CGPoint(x: to.minX, y: to.midY)
            var route = [start]
            for index in first + 1..<max(first + 1, last) {
                let boxes = columns[index].compactMap { frames[$0] }.sorted { $0.minY < $1.minY }
                guard let top = boxes.first, let bottom = boxes.last else { continue }
                let share = end.x > start.x ? (top.midX - start.x) / (end.x - start.x) : 0.5
                let way = start.y + (end.y - start.y) * share
                let gaps = [top.minY - 6] + zip(boxes, boxes.dropFirst()).map { ($0.maxY + $1.minY) / 2 } + [bottom.maxY + 6]
                let gap = gaps.indices.min { abs(gaps[$0] - way) < abs(gaps[$1] - way) } ?? 0
                // Links sharing a gap run side by side: 0, 2, -2, 4, -4 points from its middle.
                let lane = taken["\(index)/\(gap)", default: 0] % 5
                taken["\(index)/\(gap)", default: 0] += 1
                let y = gaps[gap] + CGFloat((lane + 1) / 2 * 2 * (lane.isMultiple(of: 2) ? -1 : 1))
                route += [CGPoint(x: top.minX, y: y), CGPoint(x: top.maxX, y: y)]
            }
            out[link] = route + [end]
        }
        return out
    }

    /// The line under a point, the nearest within `reach`; none over a box.
    static func link(at point: CGPoint, routes: [PolicyFlowLayout.Link: [CGPoint]], frames: [String: CGRect], reach: CGFloat = 6) -> PolicyFlowLayout.Link? {
        guard !frames.values.contains(where: { $0.contains(point) }) else { return nil }
        func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            let dx = b.x - a.x, dy = b.y - a.y, length = dx * dx + dy * dy
            let t = length == 0 ? 0 : min(1, max(0, ((point.x - a.x) * dx + (point.y - a.y) * dy) / length))
            return hypot(point.x - a.x - t * dx, point.y - a.y - t * dy)
        }
        return routes.compactMap { link, route -> (link: PolicyFlowLayout.Link, away: CGFloat)? in
            let drawn = zip(route, route.dropFirst()).enumerated().flatMap { index, pair -> [CGPoint] in
                index.isMultiple(of: 2) ? (0...16).map { curve(pair.0, pair.1, at: CGFloat($0) / 16) } : [pair.0, pair.1]
            }
            return zip(drawn, drawn.dropFirst()).map(distance).min().map { (link, $0) }
        }
        .filter { $0.away <= reach }
        .min { ($0.away, $0.link.from, $0.link.to) < ($1.away, $1.link.from, $1.link.to) }?.link
    }
    /// How far along a curve between two columns its handles reach.
    private static let bend: CGFloat = 0.75
    private static func curve(_ a: CGPoint, _ b: CGPoint, at t: CGFloat) -> CGPoint {
        let reach = (b.x - a.x) * bend, u = 1 - t
        func mix(_ p: CGFloat, _ c1: CGFloat, _ c2: CGFloat, _ q: CGFloat) -> CGFloat { u * u * u * p + 3 * u * u * t * c1 + 3 * u * t * t * c2 + t * t * t * q }
        return CGPoint(x: mix(a.x, a.x + reach, b.x - reach, b.x), y: mix(a.y, a.y, b.y, b.y))
    }

    private func on(_ link: PolicyFlowLayout.Link, _ lit: Set<String>?) -> Bool {
        lit.map { $0.contains(link.from) && $0.contains(link.to) } ?? false
    }

    private func columnTitle(_ index: Int, of count: Int, count items: Int) -> some View {
        let title = index == count - 1 ? L("出口") : index == 0 ? L("规则选中的策略组") : count > 3 ? String(format: L("第 %lld 层成员"), index) : L("成员策略组")
        return HStack(spacing: 8) {
            Text(title).font(DS.captionStrong).foregroundStyle(DS.ink2)
            Text("\(items)").font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit()
        }
        .padding(.leading, 4).padding(.bottom, 2)
    }

    /// A lit link takes the colour of the box it leads into.
    private func color(for link: PolicyFlowLayout.Link, kinds: [String: PolicyFlowLayout.Kind]) -> Color {
        guard let kind = kinds[link.to] else { return DS.ink2.opacity(0.8) }
        return style(kind).1.opacity(0.8)
    }

    /// Each kind's symbol and colour: groups in their type's hue, nodes in teal; DIRECT and
    /// REJECT are policy actions and take the secondary ink, no green or red.
    private func style(_ kind: PolicyFlowLayout.Kind) -> (String, Color) {
        switch kind {
        case .group(let type): (PolicyGroupKind.icon(type), PolicyGroupKind.tint(type))
        case .node: (Symbols.node, DS.iconRest)
        case .nodes: (Symbols.nodes, DS.iconRest)
        case .direct: (Symbols.direct, DS.ink2)
        case .reject: ("nosign", DS.ink2)
        }
    }

    private func boxView(_ box: PolicyFlowLayout.Box, lit: Set<String>?) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)
        let selected = focus == box.id
        let dimmed = lit.map { !$0.contains(box.id) } ?? false
        let (icon, tint) = style(box.kind)
        return Button { withMotion(DS.spring) { focus = selected ? nil : box.id } } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(DS.body).fontWeight(.semibold).foregroundStyle(tint)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    // Names are not cut: a long one wraps in the box.
                    Text(box.title).font(DS.bodyStrong).foregroundStyle(DS.ink).fixedSize(horizontal: false, vertical: true)
                    // Two lines at most beside a wide badge (one line cut it: "手动选择 · 8…").
                    Text(box.detail).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                }
                Spacer(minLength: 0)
                if box.rules > 0 {
                    // A count, in the text colours (counts are not coloured).
                    Text(box.final && box.rules == 1 ? L("最终规则") : Localization.count("%lld 条规则", box.rules))
                        .font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit()
                        .padding(.horizontal, 8).frame(height: 18)
                        .background(.fill.tertiary, in: Capsule())
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(width: boxWidth, alignment: .leading)
            .groupedCard(radius: 12)
            .overlay(shape.strokeBorder(selected ? tint : .clear, lineWidth: 1.5))
            .scaleEffect(hovered == box.id && !selected ? 1.02 : 1)
            .opacity(dimmed ? 0.32 : 1)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { inside in hovered = inside ? box.id : (hovered == box.id ? nil : hovered) }
        .appHelp(help(box))
    }

    private func help(_ box: PolicyFlowLayout.Box) -> String {
        var lines = [box.names.count > 1 ? box.title : (box.names.first.map(subscriptionNodeLabel) ?? box.title), box.detail]
        if box.rules > 0 {
            let types = box.ruleTypes.prefix(4).joined(separator: L("、")) + (box.ruleTypes.count > 4 ? L(" 等") : "")
            lines.append(String(format: L("%lld 条规则选择此组"), box.rules) + (types.isEmpty ? "" : "：" + types) + (box.final ? L("，含最终规则") : ""))
        }
        if box.names.count > 1 { lines.append(box.names.prefix(8).map(subscriptionShortLabel).joined(separator: L("、")) + (box.names.count > 8 ? L(" 等") : "")) }
        // How to use the graph, on hover (it was a line always on the screen, 4.6).
        lines.append(L("点按以固定经过此项的路径，再次点按取消；连线也可单独点按"))
        return lines.joined(separator: "\n")
    }
}
