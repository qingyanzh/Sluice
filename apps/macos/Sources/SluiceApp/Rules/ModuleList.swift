import AppKit
import Foundation
import SwiftUI

/// One `[Module]` line: `名称 = 路径或地址[, enabled=false][, argument="k=v&k=v"][, update-interval=秒]`.
/// The core merges each enabled module's rules, rewrites, hosts and MITM host names in
/// front of the profile's own when it loads (`src/module.rs`); the file is not changed.
struct ModuleEntry: Identifiable, Equatable {
    var name: String
    var location: String
    var enabled = true
    var arguments: [(String, String)] = []
    var updateInterval = 86400
    var id: String { name }

    static func == (a: ModuleEntry, b: ModuleEntry) -> Bool {
        a.name == b.name && a.location == b.location && a.enabled == b.enabled && a.updateInterval == b.updateInterval
            && a.arguments.map { "\($0.0)=\($0.1)" } == b.arguments.map { "\($0.0)=\($0.1)" }
    }

    var problem: String? {
        guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !["#", ";", "//", "["].contains(where: name.hasPrefix),
              !name.contains(where: { $0.isNewline || "=,\"\r\n".contains($0) }) else {
            return L("名称不能为空，不能以注释或节标题开头，不能包含等号、逗号、双引号或换行")
        }
        guard !location.isEmpty, !location.contains(where: { $0.isNewline || "\"\r\n".contains($0) }) else {
            return L("模块地址不能包含双引号或换行")
        }
        return nil
    }

    var isRemote: Bool { location.hasPrefix("http://") || location.hasPrefix("https://") }

    static func parse(_ line: String) -> ModuleEntry? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let name = line[..<eq].trimmingCharacters(in: .whitespaces)
        var parts = split(String(line[line.index(after: eq)...]))
        guard !name.isEmpty, !parts.isEmpty else { return nil }
        var entry = ModuleEntry(name: name, location: unquote(parts.removeFirst()))
        for part in parts {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = part[..<eq].trimmingCharacters(in: .whitespaces)
            let value = unquote(String(part[part.index(after: eq)...]))
            switch key {
            case "enabled": entry.enabled = !["false", "0"].contains(value)
            case "argument": entry.arguments = parseArguments(value)
            case "update-interval": entry.updateInterval = Int(value) ?? 86400
            default: break
            }
        }
        return entry
    }

    var line: String {
        var line = "\(name) = \(location.contains(where: { ", \"".contains($0) }) ? "\"\(location)\"" : location)"
        if !enabled { line += ", enabled=false" }
        let given = arguments.filter { !$0.0.isEmpty }
        if !given.isEmpty {
            line += ", argument=\"" + given.map { "\(Self.encode($0.0))=\(Self.encode($0.1))" }.joined(separator: "&") + "\""
        }
        if updateInterval != 86400 { line += ", update-interval=\(updateInterval)" }
        return line
    }

    static func parseArguments(_ text: String) -> [(String, String)] {
        text.split(separator: "&").map { pair in
            // Form encoding, as the core reads it: `+` is a space, `%2B` a plus.
            let parts = pair.split(separator: "=", maxSplits: 1).map { part in
                let spaced = String(part).replacingOccurrences(of: "+", with: " ")
                return spaced.removingPercentEncoding ?? spaced
            }
            return (parts.first ?? "", parts.count > 1 ? parts[1] : "")
        }
    }

    static func encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~|")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    static func split(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        var quoted = false
        for c in text {
            if c == "\"" { quoted.toggle(); current.append(c); continue }
            if c == ",", !quoted { out.append(current.trimmingCharacters(in: .whitespaces)); current = ""; continue }
            current.append(c)
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { out.append(current.trimmingCharacters(in: .whitespaces)) }
        return out
    }

    private static func unquote(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("\"") && t.hasSuffix("\"") && t.count >= 2 ? String(t.dropFirst().dropLast()) : t
    }
}

enum ModuleConfig {
    static func entries(in text: String) -> [ModuleEntry] {
        ConfigText.lines(of: "Module", in: text).compactMap(ModuleEntry.parse)
    }

    /// `text` with its `[Module]` section holding exactly `entries`, in order; comments and
    /// every other section stay as they are. No entries removes the section.
    static func setting(_ entries: [ModuleEntry], in text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        if let header = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[Module]" }) {
            var end = lines[(header + 1)...].firstIndex { $0.trimmingCharacters(in: .whitespaces).hasPrefix("[") } ?? lines.count
            while end > header + 1 && lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty { end -= 1 }
            let kept = lines[(header + 1)..<end].filter { let t = $0.trimmingCharacters(in: .whitespaces); return t.hasPrefix("#") || t.hasPrefix(";") }
            if entries.isEmpty && kept.isEmpty {
                lines.removeSubrange(header..<end)
            } else {
                lines.replaceSubrange((header + 1)..<end, with: kept + entries.map(\.line))
            }
            return lines.joined(separator: "\n")
        }
        guard !entries.isEmpty else { return text }
        return text.trimmingCharacters(in: .newlines) + "\n\n[Module]\n" + entries.map(\.line).joined(separator: "\n") + "\n"
    }

    /// A name for a new module that no other `[Module]` line uses.
    static func uniqueName(_ base: String, in entries: [ModuleEntry]) -> String {
        let base = base.trimmingCharacters(in: .whitespaces).isEmpty ? "模块" : base.replacingOccurrences(of: "=", with: " ").replacingOccurrences(of: ",", with: " ")
        var name = base
        var n = 2
        while entries.contains(where: { $0.name == name }) { name = "\(base) \(n)"; n += 1 }
        return name
    }
}

/// What the core reports for one `[Module]` line (`GET /v1/modules`, `sluice catalog`).
struct ModuleStatus: Decodable, Equatable {
    let name: String
    let location: String
    let enabled: Bool
    var title: String?
    var description: String?
    var arguments: [[String]] = []
    var lines: Int = 0
    var error: String?
    var skipped: String?
    /// The latest download failed or was not a module: the last usable copy applies.
    var stale: String?
    /// Lines left out (unsupported, or for something this profile lacks), each with its reason.
    var ignored: [String] = []

    enum CodingKeys: String, CodingKey { case name, location, enabled, title, description, arguments, lines, error, skipped, stale, ignored }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        location = try c.decode(String.self, forKey: .location)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        arguments = try c.decodeIfPresent([[String]].self, forKey: .arguments) ?? []
        lines = try c.decodeIfPresent(Int.self, forKey: .lines) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error)
        skipped = try c.decodeIfPresent(String.self, forKey: .skipped)
        stale = try c.decodeIfPresent(String.self, forKey: .stale)
        ignored = try c.decodeIfPresent([String].self, forKey: .ignored) ?? []
    }
}

/// `sluice module-preview`: a module's name, description, declared arguments and sections.
struct ModulePreview: Decodable {
    var title: String?
    var description: String?
    var arguments: [[String]]
    var sections: [String]
    var lines: Int
}

extension Core {
    /// Saves the profile at `path`, which they were read from, with `entries` as its `[Module]`
    /// section, checked by the core.
    func saveModules(_ entries: [ModuleEntry], path: String) async -> String? {
        if let moved = movedOn(from: path) { return moved }
        guard canChangeProfile else { return L("内核正在应用配置，稍后重试") }
        if let problem = entries.compactMap(\.problem).first { return problem }
        let text = readConfig()
        let updated = ModuleConfig.setting(entries, in: text)
        guard updated != text else { return nil }
        let error = Core.explain(await saveConfig(updated, expected: text), as: "模块未保存，配置未修改")
        if error == nil { await refreshModules() }
        return error
    }

    /// One remote module downloaded now and the profile reloaded; the error in words, or nil.
    func updateModule(_ name: String) async -> String? {
        guard state == .running, let api else { return L("模块在内核运行时更新") }
        do { try await api.updateModule(name: name); return nil }
        catch { return Core.explain(error.localizedDescription, as: L("模块未更新，已保留原有内容")) }
    }

    func refreshModules() async {
        if state == .running, let api {
            let path = configPath, generation = controlGeneration
            guard let modules = try? await api.modules(), acceptsControlReply(path: path, generation: generation) else { return }
            moduleStatus = modules
        } else {
            await loadNodeCatalog(force: true)
        }
    }

    func previewModule(_ location: String) async throws -> ModulePreview {
        guard let binary = coreBinary else { throw APIError(message: L("找不到 Sluice 内核")) }
        let dir = URL(fileURLWithPath: configPath).deletingLastPathComponent().path
        let (status, output) = await runDownloadTool(binary.path, ["module-preview", location, dir])
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return try JSONDecoder().decode(ModulePreview.self, from: Data(output.utf8))
    }
}

/// The rules page's tabs: the profile's rules, and the modules that add to them.
enum RulesPage: String {
    case rules, modules, ruleSets, scripts, rewrites
    static let key = "rules.page"
}

struct ModulesView: View {
    @Environment(Core.self) var core
    @State private var entries: [ModuleEntry] = []
    /// The profile `entries` are read from.
    @State private var path = ""
    @State private var editing: Edit?
    @State private var error: String?
    @State private var busy = false
    /// A drag reordering the modules (`ListReorder`).
    @State private var drag = ReorderState()

    private func status(_ entry: ModuleEntry) -> ModuleStatus? { core.moduleStatus.first { $0.name == entry.name } }

    /// The modules as one system grouped list, earlier ones first (they win): each row its state,
    /// switch and menu, dragged above or below another to reorder.
    var body: some View {
        Group {
            if entries.isEmpty {
                EmptyState(icon: Pane.modules.icon, title: "暂无模块", detail: "添加 .sgmodule 文件或地址，将其规则和重写叠加到此配置", mainAction: true) {
                    Button(L("添加模块…")) { add() }.disabled(!core.canChangeProfile)
                }
                // On the grey the page has once it lists modules (it was white while empty).
                .background(PageSurface())
            } else {
                // One list across the window (`WideForm`), the order is its meaning; what modules
                // are and how their order counts is the page's one line.
                WideForm {
                    PageLead(text: L("模块按配置启用，叠加在本配置的规则之前，不修改配置文件；列表中靠前的模块优先。"))
                    moduleList
                }
            }
        }
        .disabled(busy)
        .paneHeader {
            PaneHeader(title: Pane.modules.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
        }
        .sheet(item: $editing) { edit in
            if let entry = edit.entry {
                ModuleArgumentsSheet(entry: entry, status: status(entry)) { updated in
                    if let moved = core.movedOn(from: edit.path) { return moved }
                    guard let index = entries.firstIndex(where: { $0.name == entry.name }) else { return L("配置已被修改，关闭后重新打开") }
                    set(index) { $0 = updated }
                    return nil
                }
            } else {
                AddModuleSheet(existing: entries) { entry in
                    if let moved = core.movedOn(from: edit.path) { return moved }
                    save(entries + [entry])
                    return nil
                }
            }
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") {
            guard !core.reloading else { return }
            read()
            await core.refreshModules()
        }
    }

    /// A module to add (nil) or to change, in the profile it was opened on.
    private struct Edit: Identifiable {
        let id = UUID()
        let entry: ModuleEntry?
        let path: String
    }
    private func add() { editing = Edit(entry: nil, path: core.configPath) }
    private func read() { path = core.configPath; entries = ModuleConfig.entries(in: core.readConfig()) }

    @ViewBuilder private var moduleList: some View {
        Section {
                if let error { ErrorText(raw: error) }
                // Earlier modules win: a row is dragged above or below another (`reorderRow`).
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    ModuleCard(entry: entry, status: status(entry), running: core.state == .running,
                               toggle: { set(index) { $0.enabled.toggle() } },
                               commands: commands(index, entry))
                        .reorderRow(list: "modules", id: index, index: index, count: entries.count, state: $drag,
                                    accepts: entries.count > 1 && core.canChangeProfile && !busy,
                                    moving: { [index] }, allows: { ids, gap in ListReorder.reordered(Array(entries.indices), moving: ids, gap: gap) != nil },
                                    perform: { ids, gap in
                                        guard let order = ListReorder.reordered(Array(entries.indices), moving: ids, gap: gap) else { return false }
                                        let current = entries
                                        withMotion(DS.spring) { entries = order.map { current[$0] } }
                                        save(entries)
                                        return true
                                    },
                                    preview: { _ in ReorderPreview(title: entry.name, count: 1) })
                }
        }
    }

    @ViewBuilder private var toolbarItems: some View {
        PageItem("modules.refresh") {
            Button { Task { await core.refreshModules() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                .actionHelp("刷新", detail: "重新读取模块，远程模块按更新间隔下载")
        }
        PageItem("modules.add") {
            Button { add() } label: { Label("添加模块", systemImage: "plus") }
                .actionHelp("添加模块", detail: "从文件或地址添加 .sgmodule 模块")
                .disabled(!core.canChangeProfile)
        }
    }

    /// A module's menu, the row's “…” and its right-click alike.
    static let rowMenu: [CommandEntry] = [
        .command(.edit), .command(.updateNow), .separator,
        .command(.moveUp), .command(.moveDown), .separator,
        .command(.copyLocation), .separator,
        .command(.delete),
    ]

    private func commands(_ index: Int, _ entry: ModuleEntry) -> CommandSet {
        var set = CommandSet()
        let editable = core.canChangeProfile && !busy, shown = path
        set.set(.edit, enabled: editable, title: L("参数和更新间隔…")) { editing = Edit(entry: entry, path: path) }
        set.set(.moveUp, enabled: editable && index > 0) { move(index, by: -1) }
        set.set(.moveDown, enabled: editable && index < entries.count - 1) { move(index, by: 1) }
        set.set(.copyLocation) { copyText(entry.location) }
        // A remote module downloaded now, whatever its interval; a local file is read on every reload.
        let remote = entry.location.hasPrefix("http://") || entry.location.hasPrefix("https://")
        set.set(.updateNow, enabled: core.state == .running && !busy && remote && entry.enabled,
                title: remote ? nil : L("立即更新（本地模块每次重载时读取）")) {
            busy = true
            Task {
                error = await core.updateModule(entry.name)
                await core.refreshModules()
                busy = false
            }
        }
        set.set(.delete, enabled: editable, title: L("移除模块"),
                confirm: .alert(.init(title: String(format: L("移除模块「%@」"), entry.name),
                                      message: L("模块添加的规则和重写将从此配置中移除，模块文件不会删除"), button: L("移除")))) {
            // Asked about this module in this profile: another may be in use by the answer.
            error = core.movedOn(from: shown)
            if error == nil { save(entries.filter { $0.id != entry.id }) }
        }
        return set
    }

    private func set(_ index: Int, _ change: (inout ModuleEntry) -> Void) {
        var updated = entries
        change(&updated[index])
        save(updated)
    }

    private func move(_ index: Int, by offset: Int) {
        let target = index + offset
        guard entries.indices.contains(target) else { return }
        var updated = entries
        updated.swapAt(index, target)
        save(updated)
    }

    private func save(_ updated: [ModuleEntry]) {
        let path = path
        busy = true
        Task {
            error = await core.saveModules(updated, path: path)
            read()
            busy = false
        }
    }
}

private struct ModuleCard: View {
    let entry: ModuleEntry
    let status: ModuleStatus?
    let running: Bool
    let toggle: () -> Void
    let commands: CommandSet
    @State private var showingIgnored = false

    private var state: (String, Color) {
        if !entry.enabled { return (L("已停用"), DS.ink2) }
        if let error = status?.error, !error.isEmpty { return (L("未应用"), Verdict.problem.color) }
        if status?.skipped != nil { return (L("不适用于本机"), DS.ink2) }
        if let status { return (String(format: L("已应用 %lld 行"), status.lines), DS.ink2) }
        // Enabled in the profile; the core applies it when it runs.
        return (running ? L("正在应用") : L("Sluice 运行后应用"), DS.ink2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(entry.name).font(DS.bodyStrong).lineLimit(1)
                        if let title = status?.title, title != entry.name { Text(title).font(DS.body).foregroundStyle(DS.ink2).lineLimit(1) }
                        StatusWords(text: state.0, tone: state.1)
                    }
                    Text(entry.isRemote ? (URL(string: entry.location)?.host ?? entry.location) : entry.location)
                        .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: Binding(get: { entry.enabled }, set: { _ in toggle() })).sluiceSwitch().labelsHidden()
                    .appHelp(entry.enabled ? "停用此模块" : "启用此模块")
                Menu {
                    ContextCommands(ModulesView.rowMenu, commands)
                } label: { Label(L("更多"), systemImage: "ellipsis").labelStyle(.iconOnly) }
                    .roundMenu()
                    .actionHelp("更多操作", detail: "调整参数、顺序，或移除模块")
            }
            if let description = status?.description, !description.isEmpty {
                Text(description).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
            let arguments = status?.arguments ?? []
            if !arguments.isEmpty {
                Text(arguments.compactMap { $0.count == 3 ? "\($0[0]) = \($0[2])" : nil }.joined(separator: L("，")))
                    .font(DS.codeSmall).foregroundStyle(DS.ink2).lineLimit(2)
            }
            // A stale download keeps the last version (`FetchHealth`, the rule sets' words).
            if entry.enabled, status?.error == nil, let stale = status?.stale, !stale.isEmpty {
                let health = FetchHealth(failure: stale, hasContent: true)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: health.verdict.mark).foregroundStyle(health.verdict.fill)
                    Text(String(format: L("%@，仍在使用上次下载的版本：%@"), health.word ?? "", health.reason ?? "")).font(DS.body).foregroundStyle(DS.ink2)
                        .fixedSize(horizontal: false, vertical: true).appHelp(stale)
                }
            }
            if entry.enabled, status?.error == nil, let ignored = status?.ignored, !ignored.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Button { withMotion(DS.spring) { showingIgnored.toggle() } } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle").foregroundStyle(DS.ink2)
                            Text(String(format: L("已忽略 %lld 行，其余正常生效"), ignored.count)).font(DS.body).foregroundStyle(DS.ink2)
                            Image(systemName: showingIgnored ? "chevron.up" : "chevron.down").font(.caption2).foregroundStyle(DS.ink2)
                        }
                    }.buttonStyle(.plain)
                    if showingIgnored {
                        ForEach(Array(ignored.enumerated()), id: \.offset) { _, line in
                            Text(line).font(DS.codeSmall).foregroundStyle(DS.ink2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if entry.enabled, let message = status?.error ?? status?.skipped, !message.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: status?.error != nil ? Verdict.problem.mark : "info.circle").foregroundStyle(status?.error != nil ? Verdict.problem.color : DS.ink2)
                    // The catalogue's sentence; the core's raw text (an HTML page at times) on hover.
                    Text(status?.error != nil ? NoticeCatalog.shortReason(message) : message).font(DS.body).foregroundStyle(DS.ink2)
                        .fixedSize(horizontal: false, vertical: true).appHelp(message)
                }
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .contextMenu { ContextCommands(ModulesView.rowMenu, commands) }
    }
}

struct AddModuleSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    let existing: [ModuleEntry]
    /// Why it was not taken, said in the sheet.
    let add: (ModuleEntry) -> String?
    @State private var location = ""
    @State private var name = ""
    @State private var preview: ModulePreview?
    @State private var values: [String: String] = [:]
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "puzzlepiece.extension", title: L("添加模块"), detail: L("模块的规则和重写位于本配置的规则之前，仅能引用本配置已有的策略组和节点"))
            HStack(alignment: .bottom, spacing: 12) {
                SheetField(label: "模块地址或文件", prompt: "https://…/example.sgmodule", text: $location)
                Button("选择文件…", action: chooseFile).glassButton()
            }
            if let preview {
                VStack(alignment: .leading, spacing: 8) {
                    Text(preview.title ?? L("未命名模块")).font(DS.bodyStrong)
                    if let description = preview.description { Text(description).font(DS.body).foregroundStyle(DS.ink2) }
                    Text(String(format: L("%lld 行：%@"), preview.lines, preview.sections.joined(separator: L("、")))).font(DS.body).foregroundStyle(DS.ink2)
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                SheetField(label: "名称", prompt: preview.title ?? L("模块"), text: $name)
                ForEach(preview.arguments.filter { !$0.isEmpty }, id: \.self) { argument in
                    SheetField(label: argument[0], prompt: argument.count > 1 && !argument[1].isEmpty ? argument[1] : L("留空使用默认值"),
                               text: Binding(get: { values[argument[0]] ?? "" }, set: { values[argument[0]] = $0 }))
                }
            }
            SheetFooter(error: error, primary: busy ? L("正在读取…") : (preview == nil ? L("读取模块") : L("添加")), enabled: !busy && !location.trimmingCharacters(in: .whitespaces).isEmpty, cancel: { dismiss() }) {
                if preview == nil { read() } else { finish() }
            }
        }
        .fittedSheet(width: 600).disabled(busy)
        .onChange(of: location) { preview = nil; error = nil }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { location = url.path }
    }

    private func read() {
        busy = true
        Task {
            do {
                let found = try await core.previewModule(location.trimmingCharacters(in: .whitespaces))
                preview = found
                if name.isEmpty { name = ModuleConfig.uniqueName(found.title ?? URL(fileURLWithPath: location).deletingPathExtension().lastPathComponent, in: existing) }
                error = nil
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }

    private func finish() {
        let finalName = name.trimmingCharacters(in: .whitespaces)
        if let problem = ModuleEntry(name: finalName, location: location.trimmingCharacters(in: .whitespaces)).problem { error = problem; return }
        guard !existing.contains(where: { $0.name == finalName }) else { error = L("此配置中已有同名模块"); return }
        let arguments = (preview?.arguments ?? []).compactMap { argument -> (String, String)? in
            guard let key = argument.first, let value = values[key]?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
            return (key, value)
        }
        error = add(ModuleEntry(name: finalName, location: location.trimmingCharacters(in: .whitespaces), arguments: arguments))
        if error == nil { dismiss() }
    }
}

struct ModuleArgumentsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let entry: ModuleEntry
    let status: ModuleStatus?
    /// Why it was not taken, said in the sheet.
    let save: (ModuleEntry) -> String?
    @State private var error: String?
    @State private var values: [String: String] = [:]
    @State private var hours = 24

    private var declared: [[String]] { status?.arguments.filter { !$0.isEmpty } ?? [] }
    /// The entry as it opened, as it would be saved (`updated`): save waits for a change.
    @State private var opened: ModuleEntry?

    /// The entry as saving writes it: declared arguments from the fields (empty ones left out),
    /// undeclared ones kept, and the update interval.
    static func updated(_ entry: ModuleEntry, declared: [[String]], values: [String: String], hours: Int) -> ModuleEntry {
        var updated = entry
        let known = Set(declared.compactMap(\.first))
        let kept = entry.arguments.filter { !known.contains($0.0) }
        updated.arguments = kept + declared.compactMap { argument in
            guard let key = argument.first, let value = values[key]?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
            return (key, value)
        }
        updated.updateInterval = SubscriptionSource.intervalSeconds(hours: hours)
        return updated
    }
    private var edited: ModuleEntry { Self.updated(entry, declared: declared, values: values, hours: hours) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "slider.horizontal.3", title: entry.name, detail: L("参数替换模块中的 {{{名称}}}，留空则使用模块的默认值"))
            if declared.isEmpty {
                Text("此模块未声明参数").font(DS.body).foregroundStyle(DS.ink2)
            }
            ForEach(declared, id: \.self) { argument in
                SheetField(label: argument[0], prompt: argument.count > 1 && !argument[1].isEmpty ? argument[1] : L("留空使用默认值"),
                           text: Binding(get: { values[argument[0]] ?? "" }, set: { values[argument[0]] = $0 }))
            }
            if entry.isRemote { SubscriptionIntervalPicker(hours: $hours) }
            SheetFooter(error: error, primary: L("保存"), enabled: EditedForm.canSave(edited, opened: opened, isNew: false, valid: true),
                        cancel: { dismiss() }) {
                error = save(edited)
                if error == nil { dismiss() }
            }
        }
        .fittedSheet(width: 540)
        .onAppear {
            values = Dictionary(entry.arguments, uniquingKeysWith: { first, _ in first })
            hours = max(1, entry.updateInterval / 3600)
            opened = Self.updated(entry, declared: declared, values: values, hours: hours)
        }
    }
}
