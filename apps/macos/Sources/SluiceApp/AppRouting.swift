import AppKit
import SwiftUI

/// Where whole apps go — direct, a policy group, or nowhere — without writing rules by hand.
/// Kept as a block of `PROCESS-BUNDLE` rules at the top of `[Rule]`, between two marker
/// comments, so it wins over the hand-written rules below it and leaves them untouched.
struct AppRoutingSettings: Equatable {
    struct Entry: Identifiable, Equatable {
        var bundleID: String
        var policy: String
        var id: String { bundleID }
    }
    var entries: [Entry] = []

    static let begin = "# >>> Sluice 应用分流（由 Sluice 管理，在“应用分流”页修改）"
    static let end = "# <<< Sluice 应用分流"
    static let ruleType = "PROCESS-BUNDLE"

    init(entries: [Entry] = []) { self.entries = entries }

    init(_ text: String) {
        var inside = false
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == Self.begin { inside = true; continue }
            if line == Self.end { inside = false; continue }
            guard inside else { continue }
            let parts = line.split(separator: ",", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 3, parts[0].uppercased() == Self.ruleType, !parts[1].isEmpty, !parts[2].isEmpty,
                  !entries.contains(where: { $0.bundleID == parts[1].lowercased() }) else { continue }
            entries.append(Entry(bundleID: parts[1].lowercased(), policy: parts[2]))
        }
    }

    /// `text` with the block replaced: right after the `[Rule]` header, gone when empty.
    func applied(to text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        // Drop the old block (and a stray half of one).
        var kept: [String] = []
        var inside = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == Self.begin { inside = true; continue }
            if trimmed == Self.end { inside = false; continue }
            if !inside { kept.append(line) }
        }
        lines = kept
        guard !entries.isEmpty else { return lines.joined(separator: "\n") }
        let block = [Self.begin] + entries.map { "\(Self.ruleType),\($0.bundleID),\($0.policy)" } + [Self.end]
        if let header = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "[rule]" }) {
            lines.insert(contentsOf: block, at: header + 1)
        } else {
            if lines.last?.isEmpty == false { lines.append("") }
            lines += ["[Rule]"] + block + ["FINAL,DIRECT"]
        }
        return lines.joined(separator: "\n")
    }

    /// Apps worth sending direct, offered when the list is empty (only the installed ones show).
    static let suggestions: [(bundleID: String, note: String)] = [
        ("com.tencent.meeting", "音视频会议"), ("com.tencent.xinwechat", "聊天与文件"), ("com.tencent.qq", "聊天与文件"),
        ("com.electron.lark", "办公协作"), ("com.alibaba.dingtalkmac", "办公协作"), ("com.netease.163music", "音乐"),
        ("com.tencent.qqmusicmac", "音乐"), ("com.baidu.baidunetdisk", "网盘下载"), ("com.xunlei.thunder", "下载"),
        ("com.kingsoft.wpsoffice.mac", "文档"), ("tv.danmaku.bilibili", "视频"),
    ]
}

extension Core {
    /// The `[Rule]` block the app routing page manages, parsed once per version of the config.
    var appRouting: AppRoutingSettings {
        let attributes = try? FileManager.default.attributesOfItem(atPath: configPath)
        let stamp = GuardSettingsCache.Stamp(path: configPath, modified: attributes?[.modificationDate] as? Date,
                                             size: (attributes?[.size] as? NSNumber)?.intValue)
        if let cached = AppRoutingCache.value, AppRoutingCache.stamp == stamp, stamp.modified != nil { return cached }
        let settings = AppRoutingSettings(readConfig())
        AppRoutingCache.stamp = stamp
        AppRoutingCache.value = settings
        return settings
    }

    /// Changes the app routing block and applies the config; an error message, or nil.
    func updateAppRouting(_ change: (inout AppRoutingSettings) -> Void) async -> String? {
        guard canChangeProfile else { return L("内核正在启动或应用配置，请稍后再试") }
        let original = readConfig()
        var settings = AppRoutingSettings(original)
        change(&settings)
        let text = settings.applied(to: original)
        guard text != original else { return nil }
        return await saveConfig(text, expected: original)
    }

    /// Where a request's app goes from now on (the request menu's "应用分流").
    func routeApp(executable path: String, policy: String) async {
        guard let id = GuardableApp.bundleID(forExecutable: path) else { lastActionError = L("没有找到这个进程所属的应用"); return }
        if let error = await updateAppRouting({ settings in
            if let index = settings.entries.firstIndex(where: { $0.bundleID == id }) { settings.entries[index].policy = policy }
            else { settings.entries.append(.init(bundleID: id, policy: policy)) }
        }) { lastActionError = L("没有保存应用分流：\(error)") }
    }

    /// What a route can be: direct, rejected, or one of the policy groups.
    var appRoutingPolicies: [String] { strategyGroups.map(\.group) }
}

@MainActor enum AppRoutingCache {
    static var stamp: GuardSettingsCache.Stamp?
    static var value: AppRoutingSettings?
}

/// The app routing page: apps and where each goes.
struct AppRoutingPage: View {
    @EnvironmentObject private var core: Core
    @State private var picking = false
    @State private var error: String?

    var body: some View {
        let settings = core.appRouting
        ScrollView {
            VStack(alignment: .leading, spacing: DS.sectionGap) {
                if let error {
                    Notice(tone: DS.fail, icon: "exclamationmark.triangle", title: L("应用分流没有保存"), detail: error) {
                        Button("关闭") { self.error = nil }.glassButton()
                    }
                }
                if !core.summary.enhancedMode && !settings.entries.isEmpty {
                    Notice(tone: DS.info, icon: "info.circle", title: L("部分应用需要增强模式"),
                           detail: L("只开系统代理时，不遵循代理设置的应用（如会议软件的音视频）不经过 Sluice，也就无法按应用分流")) {
                        Button("开启增强模式") { Task { if let e = await core.setEnhancedMode(true) { error = L(e) } } }.glassButton()
                    }
                }
                if settings.entries.isEmpty { emptyCard } else { list(settings) }
                Text("这些规则写在配置 [Rule] 的最前面，优先于其他规则；在规则页可以看到它们。应用的辅助进程也按同一走向。")
                    .font(DS.small).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
            .pageScrollContent()
        }
        .fadeScrollTop()
        .paneHeader {
            PaneHeader(title: Pane.appRouting.title, subtitle: Pane.appRouting.subtitle) {
                Button { picking = true } label: { Label("添加应用", systemImage: "plus") }
                    .adaptiveAction("添加应用", help: "选择应用，指定它直连、走策略组或拒绝")
                    .disabled(!core.canChangeProfile)
                    .popover(isPresented: $picking, arrowEdge: .bottom) {
                        AppPicker(title: "添加要分流的应用", multiple: true, taken: Set(settings.entries.map(\.bundleID))) { apps in
                            picking = false
                            add(apps.map(\.bundleID))
                        }
                    }
            }
        }
    }

    private func add(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        Task {
            error = await core.updateAppRouting { s in
                for id in ids where !s.entries.contains(where: { $0.bundleID == id }) { s.entries.append(.init(bundleID: id, policy: "DIRECT")) }
            }
        }
    }

    private var emptyCard: some View {
        let installed = AppRoutingSettings.suggestions.compactMap { suggestion -> (GuardableApp, String)? in
            guard let url = AppLookup.url(for: suggestion.bundleID) else { return nil }
            return (GuardableApp(bundleID: suggestion.bundleID, name: AppNames.appName(at: url), path: url.path), suggestion.note)
        }
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                IconTile(symbol: "arrow.triangle.branch", size: 40, tint: DS.teal)
                VStack(alignment: .leading, spacing: 4) {
                    Text("按应用决定流量走向").font(DS.heading)
                    Text("国内的会议、聊天、下载软件可以直连，省流量也更快；不用写规则和策略组")
                        .font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            if !installed.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("常用直连应用").font(DS.smallStrong).foregroundStyle(DS.ink3)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 8)], spacing: 8) {
                        ForEach(installed, id: \.0.bundleID) { app, note in
                            Button { add([app.bundleID]) } label: {
                                HStack(spacing: 10) {
                                    Image(nsImage: AppLookup.icon(app.path)).resizable().frame(width: 26, height: 26)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: app.name).font(DS.small).foregroundStyle(DS.ink).lineLimit(1)
                                        Text(L(note)).font(DS.caption).foregroundStyle(DS.ink3)
                                    }
                                    Spacer(minLength: 4)
                                    Image(systemName: "plus.circle.fill").foregroundStyle(DS.accent)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 9)
                                .background(DS.well, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
                                .contentShape(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(L("直连 \(app.name)"))
                        }
                    }
                }
            }
        }
        .padding(DS.cardPadding)
        .card()
        .disabled(!core.canChangeProfile)
    }

    private func list(_ settings: AppRoutingSettings) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(settings.entries.enumerated()), id: \.element.id) { index, entry in
                row(entry)
                if index < settings.entries.count - 1 { Divider().padding(.leading, 62).opacity(0.6) }
            }
        }
        .glass()
    }

    private func row(_ entry: AppRoutingSettings.Entry) -> some View {
        let url = AppLookup.url(for: entry.bundleID)
        let name = url.map(AppNames.appName(at:)) ?? entry.bundleID
        return HStack(spacing: 12) {
            Group {
                if let url { Image(nsImage: AppLookup.icon(url.path)).resizable() }
                else { Image(systemName: "app.dashed").font(.system(size: 20)).foregroundStyle(DS.ink3) }
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name).font(DS.labelStrong).lineLimit(1)
                Text(verbatim: url == nil ? L("未安装 · \(entry.bundleID)") : entry.bundleID).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
            }
            Spacer(minLength: 12)
            routeMenu(entry)
            Button { remove(entry) } label: { Image(systemName: "trash") }
                .buttonStyle(.plain).foregroundStyle(DS.ink3).help(L("移除，这个应用回到普通规则"))
        }
        .padding(.horizontal, DS.cardPadding).padding(.vertical, 12)
    }

    private func routeMenu(_ entry: AppRoutingSettings.Entry) -> some View {
        Menu {
            Button { set(entry, "DIRECT") } label: { Label("直连", systemImage: "arrow.right") }
            Button { set(entry, "REJECT") } label: { Label("拒绝", systemImage: "nosign") }
            let groups = core.appRoutingPolicies
            if !groups.isEmpty {
                Section(L("策略组")) {
                    ForEach(groups, id: \.self) { group in Button(subscriptionNodeLabel(group)) { set(entry, group) } }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(Self.tone(entry.policy)).frame(width: 7, height: 7)
                Text(verbatim: Self.title(entry.policy))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(DS.ink3)
            }
        }
        .glassMenu()
        .menuIndicator(.hidden)
        .help(L("这个应用的全部连接走向"))
    }

    /// DIRECT and REJECT are the only coloured routes, as everywhere else (`Semantic`).
    static func tone(_ policy: String) -> Color {
        switch policy { case "DIRECT": DS.ok; case "REJECT": DS.fail; default: DS.accent }
    }
    static func title(_ policy: String) -> String {
        switch policy { case "DIRECT": L("直连"); case "REJECT": L("拒绝"); default: subscriptionNodeLabel(policy) }
    }

    private func set(_ entry: AppRoutingSettings.Entry, _ policy: String) {
        Task { error = await core.updateAppRouting { s in
            if let i = s.entries.firstIndex(where: { $0.bundleID == entry.bundleID }) { s.entries[i].policy = policy }
        } }
    }

    private func remove(_ entry: AppRoutingSettings.Entry) {
        Task { error = await core.updateAppRouting { s in s.entries.removeAll { $0.bundleID == entry.bundleID } } }
    }
}
