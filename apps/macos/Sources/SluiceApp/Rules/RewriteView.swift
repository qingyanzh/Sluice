import SluiceMenuKit
import SwiftUI

/// The rewrite page: where HTTPS decryption stands and what to do next, then every rewrite in one
/// table, grouped by kind in the order a request meets them.
struct RewriteView: View {
    var certificateState: () -> MitmCertificate.State = MitmCertificate.state
    @Environment(Core.self) private var core
    @Environment(\.pageActive) private var pageActive
    @State private var text = ""
    @State private var rows: [RewriteRow] = []
    @State private var selection: Set<RewriteRow.ID> = []
    @State private var filter = ""
    @State private var sheet: RewriteSheet?
    @State private var certificate = MitmCertificate.State.missing
    @State private var decryptionShown = false
    @State private var busy = false
    @State private var error: String?
    @StoredData("rewrite.columns") private var savedColumns

    private enum RewriteSheet: Identifiable {
        case edit(RewriteEdit), test
        var id: String {
            switch self { case .edit(let edit): edit.id.uuidString; case .test: "test" }
        }
    }

    private var editable: Bool { core.canChangeProfile && !busy }
    /// What the search leaves, with the heads of the kinds that have any of it, each counting those.
    private var shown: [RewriteRow] { Self.shown(rows, search: filter) }
    static func shown(_ rows: [RewriteRow], search: String) -> [RewriteRow] {
        guard !search.isEmpty else { return rows }
        let found = rows.filter { !$0.isHead && ($0.raw.localizedCaseInsensitiveContains(search) || $0.entry?.detail.localizedCaseInsensitiveContains(search) == true) }
        return rows.compactMap { row in
            guard row.isHead else { return found.contains(row) ? row : nil }
            var head = row
            head.count = found.count { $0.kind == row.kind }
            return head.count > 0 ? head : nil
        }
    }

    var body: some View {
        let shown = shown
        VStack(spacing: 0) {
            decryption
            if let error { ErrorText(raw: error).padding(.horizontal, DS.pageMargin).padding(.vertical, DS.gap) }
            table(shown)
                .overlay { if shown.isEmpty { emptyState } }
                .tablePage { count(shown) }
        }
        .background(PageSurface())
        .paneHeader {
            PaneHeader(title: Pane.rewrite.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
                .background(PageSearch(id: "rewrite", prompt: "搜索重写", text: $filter))
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .edit(let edit): RewriteEditorSheet(edit: edit, saved: reload)
            case .test: RewriteTestSheet()
            }
        }
        // Read as the page appears, so it is drawn once, with its rows; then after each change.
        .onAppear { reload() }
        .onChange(of: "\(core.configPath)|\(core.reloading)|\(core.state)|\(core.configRevision)") { if !core.reloading { reload() } }
        // Trusting happens in Keychain Access: read again when people come back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in certificate = certificateState() }
        .onChange(of: decryptionShown) { _, open in if !open { reload() } }
        .onChange(of: shown.map(\.id)) { _, ids in selection.formIntersection(ids) }
        .escapeClearsSelection(!selection.isEmpty) { selection = [] }
        .focusedSceneValue(\.pageCommands, pageCommands)
    }

    private func reload() {
        text = core.readConfig()
        rows = RewriteRules.rows(in: text)
        certificate = certificateState()
    }

    // MARK: decryption

    private var decryption: some View {
        HStack(spacing: 12) {
            MitmReadinessRow(readiness: MitmReadiness(RewriteMitmConfig.settings(in: text), certificate: certificate), busy: busy,
                             addHost: { decryptionShown = true }) { change in
                busy = true; error = nil
                Task { error = await change(); busy = false; reload() }
            }
            Button(L("解密设置…")) { decryptionShown = true }.glassButton()
                .appHelp(L("开关、解密的主机与 HTTP 抓包"))
                .solidPopover(isPresented: $decryptionShown, arrowEdge: .bottom) {
                    MitmPopover(settings: core.mitmSettings, suggestedHost: nil).environment(core)
                }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .formCardSurface()
        .padding(.horizontal, DS.pageMargin).padding(.vertical, 12)
    }

    // MARK: table

    private var columns: [CardColumn<RewriteRow>] {
        [
            CardColumn("enabled", "启用", width: 72, min: 72, max: 72, interactive: true) { row in
                Toggle(L("启用重写"), isOn: Binding(get: { row.enabled }, set: { set([row], on: $0) }))
                    .sluiceSwitch().labelsHidden().disabled(!editable)
            },
            CardColumn("pattern", "URL 正则", width: 200, min: 160, fills: true) { row in
                Text(verbatim: row.entry?.pattern ?? row.raw).font(DS.code).foregroundStyle(row.enabled ? DS.ink : DS.ink2)
                    .lineLimit(1).truncationMode(.middle).appHelp(row.raw)
            },
            CardColumn("detail", "操作", width: 320, min: 140, max: 600) { row in
                let detail = row.entry?.detail ?? L("无法在此编辑，需在配置文件中修改")
                Text(verbatim: detail).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle).appHelp(detail)
            },
        ]
    }

    /// A kind's line: its name, how many it has, and how several matches are taken.
    private static func head(_ row: RewriteRow) -> some View {
        HStack(spacing: DS.inline) {
            Text(verbatim: row.kind.title).font(DS.captionStrong).fixedSize()
            Text(verbatim: DisplayFormat.count(row.count)).monospacedDigit().fixedSize()
            Text(verbatim: order(row.kind)).lineLimit(1).truncationMode(.tail)
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }

    /// How several matches of one kind are taken (`Rewrites` in `src/rewrite.rs`).
    private static func order(_ kind: RewriteEntry.Kind) -> String {
        kind == .url || kind == .local ? L("自上而下，仅首条匹配的生效") : L("匹配的全部按顺序生效")
    }

    private func table(_ shown: [RewriteRow]) -> some View {
        CardTable(name: "rewrite", label: "重写", rows: shown, columns: columns, selection: $selection, savedColumns: $savedColumns, active: pageActive,
                  isGroup: \.isHead, head: { AnyView(Self.head($0)) },
                  move: CardRowMove(canDrag: { id in filter.isEmpty && editable && rows.contains { $0.id == id && !$0.isHead } },
                                    text: { id in rows.first { $0.id == id }?.raw ?? "" },
                                    accepts: { RewriteRules.moved($0, to: $1, rows: rows, in: text) != nil },
                                    drop: { ids, gap in RewriteRules.moved(ids, to: gap, rows: rows, in: text).map { save($0, undo: "移动重写") } }),
                  typeSelect: { $0.entry?.pattern ?? "" },
                  menu: { ids in
                      let chosen = entries(ids)
                      return chosen.isEmpty ? (Self.addMenu, addCommands) : (Self.rowMenu, commands(chosen))
                  },
                  open: { ids in commands(entries(ids))[.edit].map { if $0.enabled { $0.perform() } } },
                  delete: { commands(entries(selection))[.delete].map { if $0.enabled { $0.perform() } } },
                  copy: {
                      let lines = entries(selection).map(\.raw)
                      return lines.isEmpty ? nil : lines.joined(separator: "\n")
                  })
    }

    private func entries(_ ids: Set<RewriteRow.ID>) -> [RewriteRow] { rows.filter { ids.contains($0.id) && !$0.isHead } }

    @ViewBuilder private var emptyState: some View {
        if !filter.isEmpty {
            ContentUnavailableView {
                EmptyLabel(L("暂无匹配的重写"), "magnifyingglass")
            } description: {
                Text(L("尝试其他关键词，或清除搜索")).foregroundStyle(DS.ink2)
            } actions: {
                Button(L("清除搜索")) { filter = "" }.glassButton()
            }
        } else {
            ContentUnavailableView {
                EmptyLabel(L("暂无重写"), "pencil.line")
            } description: {
                Text(L("改写请求的地址、头和正文，或用本地文件应答")).foregroundStyle(DS.ink2)
            } actions: {
                Button { add(.local) } label: { CommandLabel(.mapLocal) }.glassButton().disabled(!editable)
                Button { add(.url, remote: true) } label: { CommandLabel(.mapRemote) }.glassButton().disabled(!editable)
            }
        }
    }

    private func count(_ shown: [RewriteRow]) -> some View {
        Text(verbatim: Self.count(shown, of: rows)).monospacedDigit().appHelp(core.profileScope)
    }
    /// “8 条重写 · 2 条已停用”; “显示 1 / 8 条重写” while a search leaves fewer.
    static func count(_ shown: [RewriteRow], of rows: [RewriteRow]) -> String {
        let all = rows.count { !$0.isHead }, left = shown.count { !$0.isHead }, off = shown.count { !$0.isHead && !$0.enabled }
        return (left == all ? Localization.count("%lld 条重写", all) : String(format: L("显示 %@ / %@ 条重写"), DisplayFormat.count(left), DisplayFormat.count(all)))
            + (off > 0 ? " · " + String(format: L("%@ 条已停用"), DisplayFormat.count(off)) : "")
    }

    // MARK: commands

    @ViewBuilder private var toolbarItems: some View {
        PageItem("rewrite.test") {
            Button { sheet = .test } label: { CommandLabel(.testRewrite) }
                .actionHelp(AppCommand.testRewrite.shortTitle, detail: "输入地址，查看哪些重写匹配、按什么顺序、结果是什么")
        }
        PageItem("rewrite.add") {
            Menu { PullDownCommands(Self.addMenu, addCommands, icons: true) } label: { Label("添加", systemImage: "plus") }
                .toolbarMenu(indicator: false).disabled(!editable)
                .actionHelp("添加", detail: "添加本地映射、远程映射或其他重写")
        }
    }

    static let addMenu: [CommandEntry] = [
        .command(.mapLocal), .command(.mapRemote), .separator,
        .command(.addURLRewrite), .command(.addHeaderRewrite), .command(.addBodyRewrite),
    ]
    static let rowMenu: [CommandEntry] = [
        .command(.edit), .command(.toggleEnabled), .separator,
        .command(.moveUp), .command(.moveDown), .separator,
        .command(.revealInFinder), .command(.delete),
    ]

    private var addCommands: CommandSet {
        var set = CommandSet()
        set.set(.mapLocal, enabled: editable) { add(.local) }
        set.set(.mapRemote, enabled: editable) { add(.url, remote: true) }
        set.set(.addURLRewrite, enabled: editable) { add(.url) }
        set.set(.addHeaderRewrite, enabled: editable) { add(.header) }
        set.set(.addBodyRewrite, enabled: editable) { add(.body) }
        return set
    }

    private func commands(_ chosen: [RewriteRow]) -> CommandSet {
        var set = CommandSet()
        guard let first = chosen.first else { return set }
        let allOn = chosen.allSatisfy(\.enabled)
        set.set(.toggleEnabled, enabled: editable, title: chosen.count > 1
                ? String(format: L(allOn ? "停用 %lld 条重写" : "启用 %lld 条重写"), chosen.count) : L(allOn ? "停用" : "启用")) { self.set(chosen, on: !allOn) }
        if chosen.count > 1 {
            set.set(.delete, enabled: editable, title: String(format: L("删除所选 %lld 条重写"), chosen.count),
                    confirm: .alert(.init(title: String(format: L("删除 %lld 条重写"), chosen.count),
                                          message: L("将从当前配置中移除所选重写。可通过“编辑 > 撤销”恢复"), button: L("删除")))) { delete(chosen) }
            return set
        }
        set.set(.delete, enabled: editable, confirm: .undoable) { delete(chosen) }
        set.set(.edit, enabled: editable && first.entry != nil) {
            if let entry = first.entry { sheet = .edit(RewriteEdit(line: first.line, entry: entry, snapshot: text, path: core.configPath)) }
        }
        for (command, step) in [(AppCommand.moveUp, -1), (.moveDown, 1)] {
            let moved = filter.isEmpty ? RewriteRules.stepped(first.id, by: step, rows: rows, in: text) : nil
            set.set(command, enabled: editable && moved != nil) { if let moved { save(moved, undo: "移动重写") } }
        }
        if first.kind == .local, first.entry?.dataType == "file", let file = ScriptsView.fileURL(first.entry?.data ?? "", profile: core.configPath) {
            set.set(.revealInFinder) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
        }
        return set
    }

    private var pageCommands: CommandSet {
        var set = commands(entries(selection)).merging(addCommands)
        set[.delete] = nil // 编辑 → 删除 (⌫) deletes the selection
        set.set(.newItem, enabled: editable, title: AppCommand.mapLocal.title) { add(.local) }
        return set
    }

    private func add(_ kind: RewriteEntry.Kind, remote: Bool = false) {
        sheet = .edit(RewriteEdit(entry: RewriteEntry(kind: kind), snapshot: text, path: core.configPath, remote: remote))
    }

    private func set(_ rows: [RewriteRow], on: Bool) {
        save(RewriteRules.setting(rows, on: on, in: text), undo: on ? "启用重写" : "停用重写")
    }

    private func delete(_ rows: [RewriteRow]) {
        let after = RewriteRules.removing(rows, in: text)
        save(after, undo: "删除重写") {
            core.offerUndo(rows.count == 1 ? "已删除重写" : L("已删除 \(rows.count) 条重写"), after: after)
        }
    }

    /// The rows show the change at once; a save that fails puts them back.
    private func save(_ next: String, undo: String, then: @escaping @MainActor () -> Void = {}) {
        let before = text
        text = next; rows = RewriteRules.rows(in: next)
        busy = true; error = nil
        Task {
            error = await core.saveConfig(next, expected: before, undo: .named(undo))
            busy = false
            reload()
            if error == nil { then() }
        }
    }
}
