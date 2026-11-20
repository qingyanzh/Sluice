import Foundation
import SwiftUI

/// The shared subscription library: `subscriptions.library` next to the profiles, with
/// `[Subscription]` lines holding each source's address, User-Agent and update interval.
/// A profile uses one with `Name = library` (optionally followed by its own
/// `policy-regex-filter` / `policy-regex-exclude`); the core fills in the rest when it
/// loads the profile (`subscription::resolve_library`). Editing an entry changes it for
/// every profile that refers to it.
struct SubscriptionLibrary {
    static let fileName = "subscriptions.library"
    let file: URL

    init(directory: URL) { file = directory.appendingPathComponent(Self.fileName) }

    /// The library's text; empty when there is no library yet.
    func read() -> String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }

    func write(_ text: String) throws {
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    var entries: [SubscriptionSource] { Self.entries(in: read()) }

    static func entries(in text: String) -> [SubscriptionSource] {
        SubscriptionSource.all(in: text, statuses: []).filter { !$0.isLegacy && !$0.isShared }
    }

    /// A library entry's line.
    static func entryLine(name: String, url: String, filter: String = "", userAgent: String = "", intervalSeconds: Int = 86400) -> String {
        var line = "\(name) = policy-path=\"\(url)\", update-interval=\(max(3600, intervalSeconds))"
        if !filter.isEmpty { line += ", policy-regex-filter=\"\(filter)\"" }
        if !userAgent.isEmpty { line += ", user-agent=\"\(userAgent)\"" }
        return line
    }

    /// A profile's reference to the entry `name`, keeping the profile's own filters.
    static func referenceLine(name: String, filter: String = "", exclude: String = "") -> String {
        var line = "\(name) = library"
        if !filter.isEmpty { line += ", policy-regex-filter=\"\(filter)\"" }
        if !exclude.isEmpty { line += ", policy-regex-exclude=\"\(exclude)\"" }
        return line
    }

    static func isReference(_ line: String) -> Bool {
        guard let eq = line.firstIndex(of: "=") else { return false }
        let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        return value == "library" || value.hasPrefix("library,") || value.hasPrefix("library ,")
    }

    /// The entry for `url` (and `userAgent`, which can change what a provider sends) in
    /// `text`, if the library already has that source.
    static func entry(for url: String, userAgent: String = "", in text: String) -> SubscriptionSource? {
        entries(in: text).first { $0.url == url && $0.userAgent == userAgent }
    }

    /// `text` with an entry for this source, and the name the profile refers to it by:
    /// the existing entry for the same address, or a new one named `name` (numbered when
    /// the library already uses that name for another address).
    static func adding(name: String, url: String, filter: String = "", userAgent: String = "", intervalSeconds: Int = 86400, to text: String) -> (text: String, name: String) {
        if let existing = entry(for: url, userAgent: userAgent, in: text) { return (text, existing.name) }
        let taken = Set(entries(in: text).map(\.name))
        var unique = name
        var n = 2
        while taken.contains(unique) { unique = "\(name) \(n)"; n += 1 }
        let line = entryLine(name: unique, url: url, filter: filter, userAgent: userAgent, intervalSeconds: intervalSeconds)
        let base = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "# Sluice subscription library: shared by every profile that refers to an entry as `Name = library`.\n[Subscription]\n" : text
        return (ConfigText.insert(line, into: "Subscription", of: base), unique)
    }

    /// Profiles (by name, from `texts`) whose `[Subscription]` refers to the entry `name`.
    static func users(of name: String, in texts: [(profile: String, text: String)]) -> [String] {
        texts.filter { item in
            ConfigText.lines(of: "Subscription", in: item.text).contains { line in
                isReference(line) && line.split(separator: "=", maxSplits: 1).first.map { StructuredConfig.trim(String($0)) } == name
            }
        }.map(\.profile)
    }

    /// A profile's own `[Subscription]` line for `name` turned into a library reference,
    /// keeping its filters in the profile. Returns nil when the profile has no such line.
    static func referencing(_ name: String, as entryName: String, filter: String, in text: String) -> String? {
        ConfigText.replace(name, in: "Subscription", with: referenceLine(name: entryName, filter: filter), of: text)
    }
}

extension SubscriptionLibrary {
    /// A profile line that can move to the library: a plain node source with an address,
    /// not a reference, a legacy group, a managed source or a template.
    static func isMovable(_ line: String) -> Bool {
        guard !isReference(line) else { return false }
        let lower = line.lowercased().replacingOccurrences(of: " ", with: "")
        return lower.contains("policy-path=") && !lower.contains("import-groups=true") && !lower.contains("template=true")
    }

    /// The result of moving every movable subscription of one profile into the library.
    struct Migration {
        var text: String
        var library: String
        /// Local name → library name, where they differ.
        var renamed: [String: String] = [:]
        var moved = 0
        /// Sources left in the profile (a name clash), by name.
        var skipped: [String] = []
    }

    /// Moves `text`'s own subscriptions into `library`: the same address and User-Agent
    /// reuse one entry, which may rename the profile's subscription (references follow);
    /// filters stay in the profile. Pure, so the caller decides how to save.
    static func migrate(_ text: String, library: String) -> Migration {
        var result = Migration(text: text, library: library)
        let movable = ConfigText.lines(of: "Subscription", in: text).filter(isMovable)
        let sources = SubscriptionSource.all(in: text, statuses: []).filter { !$0.isLegacy && !$0.isShared }
        for line in movable {
            guard let name = line.split(separator: "=", maxSplits: 1).first.map({ StructuredConfig.trim(String($0)) }),
                  let source = sources.first(where: { $0.name == name }),
                  ["http://", "https://", "file://"].contains(where: { source.url.hasPrefix($0) }) else { continue }
            let added = adding(name: source.name, url: source.url, userAgent: source.userAgent, intervalSeconds: source.intervalSeconds, to: result.library)
            var updated = result.text
            if added.name != source.name {
                guard let renamed = try? SubscriptionChanges.rename(source.name, to: added.name, in: updated) else { result.skipped.append(source.name); continue }
                updated = renamed
            }
            guard let referenced = referencing(added.name, as: added.name, filter: source.filter, in: updated) else { result.skipped.append(source.name); continue }
            result.text = referenced
            result.library = added.text
            if added.name != source.name { result.renamed[source.name] = added.name }
            result.moved += 1
        }
        return result
    }
}

/// "订阅库": every shared subscription with the profiles that use it. Rename and edit
/// reach every one of those profiles; an entry no profile uses can be deleted; the
/// profiles' own subscriptions can be merged in.
struct SubscriptionLibrarySheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var overview: [(entry: SubscriptionSource, users: [String])] = []
    @State private var movable = 0
    @State private var busy = false
    @State private var message: String?
    @State private var error: String?
    @State private var renaming: SubscriptionSource?
    @State private var editing: SubscriptionSource?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "books.vertical", title: "订阅库",
                        detail: "多份配置共用的订阅：地址、User-Agent 和更新间隔只保存一次，节点过滤仍属于各自的配置")
            if movable > 0 {
                HStack(spacing: 12) {
                    Text("各配置里还有 \(movable) 个自己保存的订阅，合并后相同的地址只保存一份")
                        .font(DS.small).foregroundStyle(DS.ink2)
                    Spacer()
                    Button(busy ? "正在合并…" : "全部合并到订阅库") { merge() }.glassButton(prominent: true).disabled(busy || !core.canChangeProfile)
                        .appHelp("把每份配置自己的订阅移到订阅库；托管配置和模板的来源不变")
                }
            }
            if let message { Text(message).font(DS.small).foregroundStyle(DS.ink2) }
            if let error { ErrorText(raw: error) }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if overview.isEmpty {
                        Text("订阅库还是空的。新建智能配置或添加订阅时会存入这里").font(DS.small).foregroundStyle(DS.ink2)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
                    }
                    ForEach(overview, id: \.entry.name) { item in row(item.entry, users: item.users) }
                }
            }
            .frame(minHeight: 160, maxHeight: 420)
            HStack { Spacer(); Button("完成") { dismiss() }.glassButton(prominent: true).keyboardShortcut(.defaultAction) }
        }
        .padding(28).fittedSheet(width: 640).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear(perform: refresh)
        .sheet(item: $renaming, onDismiss: refresh) { LibraryRenameSheet(entry: $0) }
        .sheet(item: $editing, onDismiss: refresh) { LibraryEntrySheet(entry: $0) }
    }

    private func row(_ entry: SubscriptionSource, users: [String]) -> some View {
        HStack(spacing: 12) {
            IconTile(symbol: "link", on: !users.isEmpty, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).font(DS.smallStrong).lineLimit(1)
                Text(users.isEmpty ? L("没有配置在用") : String(format: L("在用：%@"), users.joined(separator: L("、"))))
                    .font(DS.small).foregroundStyle(users.isEmpty ? DS.ink3 : DS.ink2).lineLimit(1).truncationMode(.tail)
                Text(entry.host).font(DS.small).foregroundStyle(DS.ink3).lineLimit(1)
            }
            Spacer(minLength: 12)
            Button("编辑") { editing = entry }.glassButton()
            Menu {
                Button("修改名称…") { renaming = entry }.disabled(!core.canChangeProfile)
                Button("复制订阅地址") { copyText(entry.url) }
                Divider()
                Button("从订阅库删除", role: .destructive) { delete(entry) }.disabled(!users.isEmpty)
            } label: { Image(systemName: "ellipsis") }
                .roundMenu()
                .actionHelp("更多操作", detail: users.isEmpty ? "修改名称、复制地址或删除" : "修改名称或复制地址；有配置在用时不能删除")
        }
        .padding(12)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
    }

    private func refresh() {
        overview = core.libraryOverview()
        movable = core.profileTexts().reduce(0) { total, item in
            total + ConfigText.lines(of: "Subscription", in: item.text).filter(SubscriptionLibrary.isMovable).count
        }
    }

    private func delete(_ entry: SubscriptionSource) {
        error = core.deleteLibrarySubscription(entry.name)
        refresh()
    }

    private func merge() {
        busy = true; error = nil; message = nil
        Task {
            let result = await core.migrateSubscriptionsToLibrary()
            busy = false
            message = String(format: L("已把 %lld 个订阅合并到订阅库"), result.moved)
            if !result.problems.isEmpty { error = result.problems.joined(separator: "\n") }
            refresh()
        }
    }
}

private struct LibraryRenameSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    let entry: SubscriptionSource
    @State private var name = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "pencil", title: "修改订阅名称", detail: "同步更新所有使用它的配置里的策略组、规则和节点选择")
            SheetField(label: "订阅名称", prompt: entry.name, text: $name)
            SheetFooter(error: error, primary: busy ? "正在保存…" : "保存名称", enabled: !busy && !name.isEmpty && name != entry.name, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.renameLibrarySubscription(entry.name, to: name)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(28).fittedSheet(width: 540).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { name = entry.name }
    }
}

private struct LibraryEntrySheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    let entry: SubscriptionSource
    @State private var url = ""
    @State private var userAgent = ""
    @State private var hours = 24
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "link", title: entry.name, detail: "修改对所有使用它的配置生效")
            SheetField(label: "订阅地址", prompt: "https://…", text: $url)
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "User-Agent（可选）", prompt: "留空使用默认值", text: $userAgent)
                SubscriptionIntervalPicker(hours: $hours)
            }
            SheetFooter(error: error, primary: busy ? "正在保存…" : "保存", enabled: !busy && !url.isEmpty, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.editLibraryEntry(entry.name, url: url, userAgent: userAgent, intervalHours: hours)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(28).fittedSheet(width: 600).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { url = entry.url; userAgent = entry.userAgent; hours = max(1, entry.intervalSeconds / 3600) }
    }
}
