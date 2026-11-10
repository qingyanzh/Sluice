import AppKit
import SwiftUI
import SluiceClaudeShared

struct ClaudeAccountsView: View {
    @ObservedObject var extensionManager: CodexExtensionManager = .claude
    private struct Profile: Codable, Identifiable {
        let id: UUID
        var label: String
    }

    private struct UsageEntry: Codable {
        let source: ClaudeUsage.Source?
        var snapshot: ClaudeUsage.Snapshot?
        var email: String?
        var plan: String?
        var usesCodeLogin: Bool?
    }

    private enum Destination: Equatable, Identifiable {
        case standard
        case saved(UUID)

        var id: UUID? {
            if case let .saved(id) = self { return id }
            return nil
        }

        var storageKey: String { id?.uuidString ?? "default" }
    }

    @AppStorage("claudeDesktop.profiles") private var storedProfiles = Data()
    @AppStorage("claudeDesktop.lastOpened") private var lastOpened = ""
    private var enabled: Bool { extensionManager.enabled }
    @AppStorage("claudeDesktop.defaultLabel") private var defaultLabel = "默认账户"
    @AppStorage("claudeDesktop.directUsage") private var storedUsage = Data()
    @State private var current: Destination?
    @State private var feedback: String?
    @State private var opening = false
    @State private var launchError: String?
    @State private var editing: Profile?
    @State private var removing: Destination?
    @State private var switching: Destination?
    @State private var linking: Destination?
    @State private var pendingSource: ClaudeUsage.Source?
    @State private var sourceError: String?
    @State private var checkingSource = false
    @State private var usageErrors: [String: String] = [:]
    @State private var renamingDefault = false
    @State private var label = ""

    private var profiles: [Profile] {
        (try? JSONDecoder().decode([Profile].self, from: storedProfiles)) ?? []
    }

    private var usage: [String: UsageEntry] {
        (try? JSONDecoder().decode([String: UsageEntry].self, from: storedUsage)) ?? [:]
    }

    private var lastDestination: Destination {
        if let id = UUID(uuidString: lastOpened), profiles.contains(where: { $0.id == id }) {
            return .saved(id)
        }
        return .standard
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.sectionGap) {
            AccountExtensionCard(manager: extensionManager, tool: .claude,
                                 feedback: feedback, operationInProgress: opening)
            if let error = extensionManager.error {
                Notice(tone: DS.fail, icon: "exclamationmark.triangle", title: L("扩展操作未完成"), detail: L(error)) {
                    Button("关闭") { extensionManager.error = nil }.glassButton()
                }
            }

            if let launchError {
                Notice(tone: DS.fail, icon: "exclamationmark.triangle", title: L("扩展操作未完成"), detail: L(launchError)) {
                    Button("关闭") { self.launchError = nil }.glassButton()
                }
            }

            if enabled && extensionManager.installed {
                VStack(alignment: .leading, spacing: DS.gap) {
                    SavedAccountsHeader(openTitle: "打开 Claude",
                                        capture: { Task { await refreshStatus(capture: true) } },
                                        add: { edit(Profile(id: UUID(), label: "")) },
                                        refresh: { Task { await refreshStatus(capture: false) } },
                                        open: {
                                            Task {
                                                if ClaudeDesktopSession.focusRunningApplication() {
                                                    await refreshStatus(capture: false)
                                                } else {
                                                    await openDesktop(lastDestination, replacingCurrent: false)
                                                }
                                            }
                                        })
                    if defaultLabel.isEmpty && profiles.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("还没有保存账号").font(DS.label)
                            Text("保存当前账号，或登录其他账号").font(DS.small).foregroundStyle(DS.ink2)
                        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).glass()
                    }
                    SavedAccountsGrid {
                        if !defaultLabel.isEmpty {
                            accountCard(destination: .standard, profile: nil)
                        }
                        ForEach(profiles) { profile in
                            accountCard(destination: .saved(profile.id), profile: profile)
                        }
                    }
                }
            }
        }
        .disabled(opening)
        .task(id: enabled) {
            guard enabled else { return }
            let active = await detectCurrent()
            if !opening && !Task.isCancelled { current = active }
            let destinations: [Destination] = (defaultLabel.isEmpty ? [] : [.standard]) + profiles.map { .saved($0.id) }
            for destination in destinations {
                guard enabled && !Task.isCancelled else { return }
                if let entry = usage[destination.storageKey], entry.snapshot != nil,
                   entry.email == nil, entry.usesCodeLogin != true {
                    await refreshUsage(destination)
                }
            }
        }
        .sheet(item: $editing) { profile in nameSheet(profile) }
        .sheet(item: $linking) { destination in linkSheet(destination) }
        .sheet(isPresented: $renamingDefault) {
            let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
            VStack(alignment: .leading, spacing: 16) {
                Text("修改账号备注").font(DS.heading)
                TextField("账号备注", text: $label).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { renamingDefault = false }.glassButton().keyboardShortcut(.cancelAction)
                    Button("保存") { defaultLabel = name; renamingDefault = false }
                        .glassButton(prominent: true).keyboardShortcut(.defaultAction).disabled(name.isEmpty)
                }
            }.padding(DS.gutter).frame(width: 420)
        }
        .alert(String(format: L("切换到 %@？"), switching.map(displayLabel) ?? ""), isPresented: Binding(get: { switching != nil }, set: { if !$0 { switching = nil } })) {
            Button("取消", role: .cancel) { switching = nil }
            Button("退出并切换") {
                guard let destination = switching else { return }
                switching = nil
                Task { await openDesktop(destination, replacingCurrent: true) }
            }
        } message: { Text("请先保存工作，Sluice 会退出并重开 Claude") }
        .alert("移除已保存账号？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { destination in
            Button("取消", role: .cancel) {}
            Button("移除账号", role: .destructive) {
                if let id = destination.id { save(profiles.filter { $0.id != id }) }
                else { defaultLabel = "" }
                var cached = usage
                cached.removeValue(forKey: destination.storageKey)
                if let data = try? JSONEncoder().encode(cached) { storedUsage = data }
                usageErrors.removeValue(forKey: destination.storageKey)
                if lastOpened == destination.storageKey { lastOpened = "" }
            }
        } message: { _ in Text("移除列表入口，保留登录和会话文件") }
    }

    private func displayLabel(_ destination: Destination) -> String {
        let entry = usage[destination.storageKey]
        return entry?.email ?? (entry?.usesCodeLogin == true ? entry?.source?.identity.emailAddress : nil) ?? L("待获取邮箱")
    }

    private func accountCard(destination: Destination, profile: Profile?) -> some View {
        let entry = usage[destination.storageKey]
        let snapshot = entry?.snapshot
        let email = displayLabel(destination)
        let remark = profile?.label ?? defaultLabel
        let detail = remark == "默认账户" || remark == "Default Account" || remark == email ? "" : remark
        return SavedAccountCard(label: email, detail: detail, plan: entry?.plan ?? L("套餐未获取"),
                                currentBadge: current == destination ? "本地登录" : nil,
                                quotas: [
                                    quota(title: L("五小时额度"), window: snapshot?.session),
                                    quota(title: L("周额度"), window: snapshot?.week),
                                ],
                                usageError: usageErrors[destination.storageKey], checkedAt: snapshot?.checkedAt,
                                refresh: { Task { await refreshUsage(destination) } },
                                rename: {
                                    if let profile { edit(profile) }
                                    else { self.label = defaultLabel; renamingDefault = true }
                                },
                                remove: { removing = destination },
                                activate: { switching = destination },
                                linkUsage: { startLink(destination) })
    }

    @MainActor private func refreshStatus(capture: Bool) async {
        guard enabled && extensionManager.installed && !opening && !extensionManager.busy else { return }
        opening = true
        defer { opening = false }
        launchError = nil
        feedback = nil
        current = await detectCurrent()
        guard capture else { return }
        guard let current else {
            launchError = "请先打开 Claude，再保存当前账户"
            return
        }
        if current == .standard && defaultLabel.isEmpty { defaultLabel = "默认账户" }
        lastOpened = current.storageKey
        feedback = "已保存当前账户"
        opening = false
        await refreshUsage(current)
    }

    private func quota(title: String, window: ClaudeUsage.Window?) -> SavedAccountQuota {
        SavedAccountQuota(title: title, remaining: window?.remaining,
                          resetText: window?.reset.map { L("重置：") + SavedAccountCard.compactDate($0) },
                          resetHelp: window?.reset?.formatted(date: .complete, time: .shortened))
    }

    private func startLink(_ destination: Destination) {
        pendingSource = nil
        sourceError = nil
        linking = destination
        if let source = usage[destination.storageKey]?.source {
            Task { await selectSource(source.directory) }
        }
    }

    private func linkSheet(_ destination: Destination) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("关联 Claude Code 登录").font(DS.heading)
            Text("请选择与这张桌面账号卡片相同的 Claude Code 账号")
                .font(DS.small).foregroundStyle(DS.ink2)
            HStack {
                Button("使用默认登录") { Task { await selectSource(ClaudeUsage.defaultDirectory) } }
                    .glassButton().disabled(checkingSource)
                Button("选择配置目录…") {
                    Task {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.showsHiddenFiles = true
                        panel.directoryURL = pendingSource?.directory ?? ClaudeUsage.defaultDirectory
                        if await panel.begin() == .OK, let url = panel.url { await selectSource(url) }
                    }
                }.glassButton().disabled(checkingSource)
            }
            if checkingSource {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("检查登录…").font(DS.small).foregroundStyle(DS.ink2)
                }
            }
            if let pendingSource {
                Text(pendingSource.identity.detail.isEmpty ? pendingSource.directory.path : pendingSource.identity.detail)
                    .font(DS.small).textSelection(.enabled)
            }
            if let sourceError { Text(L(sourceError)).font(DS.small).foregroundStyle(DS.warn) }
            HStack {
                Button("使用桌面登录") {
                    var updated = usage
                    updated[destination.storageKey] = UsageEntry(source: nil)
                    if let data = try? JSONEncoder().encode(updated) { storedUsage = data }
                    linking = nil
                    Task { await refreshUsage(destination) }
                }.glassButton().disabled(checkingSource)
                Spacer()
                Button("取消") { linking = nil }.glassButton().keyboardShortcut(.cancelAction)
                Button("关联并刷新") {
                    guard let pendingSource else { return }
                    var updated = usage
                    if updated[destination.storageKey]?.source != pendingSource {
                        updated[destination.storageKey] = UsageEntry(source: pendingSource)
                    }
                    updated[destination.storageKey]?.usesCodeLogin = true
                    if let data = try? JSONEncoder().encode(updated) { storedUsage = data }
                    linking = nil
                    Task { await refreshUsage(destination) }
                }.glassButton(prominent: true).keyboardShortcut(.defaultAction).disabled(pendingSource == nil || checkingSource)
            }
        }.padding(DS.gutter).frame(width: 460)
    }

    @MainActor private func selectSource(_ directory: URL) async {
        guard !checkingSource, let destination = linking else { return }
        checkingSource = true
        defer { checkingSource = false }
        pendingSource = nil
        sourceError = nil
        do {
            let reply = try await extensionManager.executeClaude(ClaudeExtensionRequest(.resolveSource, directory: directory))
            guard let source = reply.source else { throw ClaudeUsage.Failure.missing }
            guard linking == destination else { return }
            pendingSource = source
        } catch {
            guard linking == destination else { return }
            sourceError = (error as? ClaudeUsage.Failure)?.message ?? "未找到 Claude Code 登录"
        }
    }

    @MainActor private func refreshUsage(_ destination: Destination) async {
        guard enabled && extensionManager.installed && !opening && !extensionManager.busy else { return }
        let key = destination.storageKey
        opening = true
        defer { opening = false }
        usageErrors.removeValue(forKey: key)
        do {
            var updated = usage
            if var entry = updated[key], entry.usesCodeLogin == true, let source = entry.source {
                let reply = try await extensionManager.executeClaude(ClaudeExtensionRequest(.codeUsage, source: source))
                guard let snapshot = reply.usage else { throw ClaudeUsage.Failure.invalidResponse }
                entry.snapshot = snapshot
                entry.email = source.identity.emailAddress
                updated[key] = entry
            } else {
                let directory = try ClaudeDesktopSession.dataDirectory(profile: destination.id)
                let reply = try await extensionManager.executeClaude(ClaudeExtensionRequest(.desktopUsage, directory: directory))
                guard let result = reply.desktopUsage else { throw ClaudeUsage.Failure.invalidResponse }
                updated[key] = UsageEntry(source: nil, snapshot: result.snapshot, email: result.email, plan: result.plan)
            }
            if let data = try? JSONEncoder().encode(updated) { storedUsage = data }
        } catch {
            usageErrors[key] = (error as? ClaudeUsage.Failure)?.message ?? "未能刷新 Claude 用量"
        }
    }

    private func edit(_ profile: Profile) {
        label = profile.label
        editing = profile
    }

    private func nameSheet(_ profile: Profile) -> some View {
        let existing = profiles.contains { $0.id == profile.id }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 16) {
            Text(L(existing ? "修改账号备注" : "添加账号…")).font(DS.heading)
            TextField("账号备注", text: $label).textFieldStyle(.roundedBorder)
            if !existing {
                Text("请先保存工作。Sluice 会重开 Claude，在新窗口中登录")
                    .font(DS.small).foregroundStyle(DS.ink2)
            }
            HStack {
                Spacer()
                Button("取消") { editing = nil }.glassButton().keyboardShortcut(.cancelAction)
                Button(L(existing ? "保存" : "添加并打开")) {
                    var updated = profiles
                    if let index = updated.firstIndex(where: { $0.id == profile.id }) { updated[index].label = name }
                    else { updated.append(Profile(id: profile.id, label: name)) }
                    save(updated)
                    editing = nil
                    if !existing { Task { await openDesktop(.saved(profile.id), replacingCurrent: true) } }
                }.glassButton(prominent: true).keyboardShortcut(.defaultAction).disabled(name.isEmpty)
            }
        }.padding(DS.gutter).frame(width: 420)
    }

    private func save(_ profiles: [Profile]) {
        if let data = try? JSONEncoder().encode(profiles) { storedProfiles = data }
    }

    @MainActor private func detectCurrent() async -> Destination? {
        guard let active = await ClaudeDesktopSession.activeProfile(profiles.map(\.id)) else { return nil }
        return active.id.map(Destination.saved) ?? .standard
    }

    @MainActor private func openDesktop(_ destination: Destination, replacingCurrent: Bool) async {
        guard enabled && extensionManager.installed && !opening && !extensionManager.busy else { return }
        launchError = nil
        feedback = nil
        opening = true
        defer { opening = false }

        do {
            try await ClaudeDesktopSession.open(profile: destination.id, replacingCurrent: replacingCurrent)
            lastOpened = destination.storageKey
            current = destination.id == nil ? await detectCurrent() : destination
        } catch {
            current = await detectCurrent()
            launchError = (error as? ClaudeDesktopSession.Failure)?.message ?? "无法打开 Claude 账户目录，请检查权限"
        }
    }
}
