import AppKit
import SwiftUI
import SluiceClaudeShared

struct ClaudeAccountsView: View {
    @ObservedObject var extensionManager: CodexExtensionManager = .claude
    private typealias Profile = ClaudeAccountProfile
    private typealias UsageEntry = ClaudeAccountUsageEntry
    @ObservedObject var refresher: AccountUsageRefresh = .shared
    /// Visual review only: the account taken as open when no Claude is running.
    var previewActive: String? = nil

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
    @AppStorage("claudeDesktop.defaultLabel") private var defaultLabel = "默认账号"
    @AppStorage("claudeDesktop.directUsage") private var storedUsage = Data()
    @AppStorage(ClaudeQuotaAdvisor.thresholdKey) private var quotaThreshold = ClaudeQuotaAdvisor.defaultThreshold
    @State private var current: Destination?
    @State private var feedback: String?
    @State private var opening = false
    @State private var launchError: String?
    @State private var editing: Profile?
    @State private var removing: Destination?
    @State private var switching: Destination?
    @State private var renamingDefault = false
    @State private var label = ""
    @State private var pendingLogin: UUID?
    @ObservedObject private var tokens = TokenUsageStore.shared
    @AppStorage(OptionalFeature.accounts.key) private var accountsFeature = OptionalFeature.onByDefault
    @AppStorage(OptionalFeature.tokenUsage.key) private var tokenFeature = OptionalFeature.onByDefault

    private var profiles: [Profile] {
        (try? JSONDecoder().decode([Profile].self, from: storedProfiles)) ?? []
    }

    /// The saved account's key when there is exactly one ("default" or a profile id).
    private var soleAccountKey: String? {
        let keys = (defaultLabel.isEmpty ? [] : ["default"]) + profiles.map { $0.id.uuidString }
        return keys.count == 1 ? keys[0] : nil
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
            if accountsFeature {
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
                if enabled && extensionManager.installed, pendingLogin == nil, let advice = quotaAdvice {
                    let text = ClaudeQuotaWatch.text(advice) { displayLabel(destination(forKey: $0)) }
                    Notice(tone: advice.exhausted ? DS.fail : DS.warn, icon: "gauge.with.dots.needle.67percent",
                           title: text.title, detail: text.hint) {
                        if let target = advice.target {
                            Button(String(format: L("切换到 %@"), displayLabel(destination(forKey: target)))) {
                                switching = destination(forKey: target)
                            }.glassButton(prominent: true)
                        }
                    }
                }
                if pendingLogin != nil {
                    Notice(tone: DS.info, icon: "person.crop.circle", title: L("请在 Claude 完成登录"),
                           detail: L("登录后自动读取邮箱、套餐和额度")) {
                        Button("取消等待") { pendingLogin = nil }.glassButton()
                    }
                }

                if enabled && extensionManager.installed {
                    VStack(alignment: .leading, spacing: DS.gap) {
                        SavedAccountsHeader(openTitle: "打开 Claude", addHelp: L("添加账号会重开 Claude，请先保存工作"),
                                            refreshHelp: L(refresher.canRefreshSavedClaude ? "检查登录并刷新已保存账号的额度和重置卡" : "检查本机 Claude 登录状态"),
                                            capture: { Task { await captureAccount() } },
                                            add: { Task { await addAccount() } },
                                            refresh: { try await refreshStatus() },
                                            open: {
                                                Task {
                                                    if ClaudeDesktopSession.focusRunningApplication() {
                                                        if let active = await detectCurrent() {
                                                            _ = try? await refresher.inspectClaude(active.storageKey, allowInteraction: true)
                                                            current = active
                                                        }
                                                    } else {
                                                        await openDesktop(lastDestination, replacingCurrent: false)
                                                    }
                                                }
                                            },
                                            extra: AnyView(quotaMenu))
                        if defaultLabel.isEmpty && profiles.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("暂无已保存账号").font(DS.label)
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
                    }.disabled(pendingLogin != nil || extensionManager.blocksInput)
                }
            }
            // Read from Claude Code's own logs: shown with or without the extension.
            if tokenFeature {
                TokenUsageSection(tool: .claude, report: claudeTokens, loading: tokens.loading, loaded: tokens.updatedAt != nil)
            }
        }
        .disabled(opening)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == "com.anthropic.claudefordesktop",
                  ClaudeDesktopSession.runningPID == nil else { return }
            current = nil
            refresher.desktopClosed()
        }
        .task(id: enabled) {
            guard enabled else { return }
            guard let active = await detectCurrent(), !opening, !Task.isCancelled else { return }
            current = active
            if let status = try? await refresher.inspectClaude(active.storageKey), status.loggedIn {
                let entry = usage[active.storageKey]
                if entry?.usesCodeLogin == true || entry?.email == nil { try? await refreshUsage(active) }
            }
        }
        // The background refresh may find another account open (Claude started outside Sluice):
        // the cards follow it, not only this page's own switches.
        .onChange(of: refresher.activeClaudeProfile) { _, key in
            guard !opening, pendingLogin == nil else { return }
            current = key.map { UUID(uuidString: $0).map(Destination.saved) ?? .standard }
        }
        .onChange(of: opening) { _, value in refresher.claudeSuspended = value || pendingLogin != nil }
        .onChange(of: pendingLogin) { _, value in refresher.claudeSuspended = opening || value != nil }
        .onDisappear { refresher.claudeSuspended = false }
        .task(id: pendingLogin) {
            guard let id = pendingLogin else { return }
            await finishLogin(id)
        }
        .onChange(of: enabled) { _, enabled in
            if !enabled { pendingLogin = nil }
        }
        .sheet(item: $editing) { profile in nameSheet(profile) }
        .sheet(isPresented: $renamingDefault) {
            let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
            VStack(alignment: .leading, spacing: 18) {
                SheetHeader(icon: "pencil", title: "修改账号备注", detail: "仅在 Sluice 中显示，用于区分账号")
                SheetField(label: "账号备注", prompt: "例如 工作", text: $label)
                SheetFooter(error: nil, primary: "保存", enabled: true, cancel: { renamingDefault = false }) {
                    defaultLabel = name.isEmpty ? "默认账号" : name; renamingDefault = false
                }
            }.fittedSheet(width: 440)
        }
        .alert(String(format: L("切换到 %@"), switching.map(displayLabel) ?? ""), isPresented: Binding(get: { switching != nil }, set: { if !$0 { switching = nil } })) {
            Button("取消", role: .cancel) { switching = nil }
            Button("退出并切换") {
                guard let destination = switching else { return }
                switching = nil
                Task { await openDesktop(destination, replacingCurrent: true) }
            }
        } message: { Text("请先保存工作，Sluice 会退出并重开 Claude") }
        .alert("移除已保存账号", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { destination in
            Button("取消", role: .cancel) {}
            Button("移除账号", role: .destructive) {
                if let id = destination.id { save(profiles.filter { $0.id != id }) }
                else { defaultLabel = "" }
                var cached = usage
                cached.removeValue(forKey: destination.storageKey)
                if let data = try? JSONEncoder().encode(cached) { storedUsage = data }
                refresher.clearError(destination.storageKey)
                if lastOpened == destination.storageKey { lastOpened = "" }
            }
        } message: { _ in Text("移除列表入口，保留登录和会话文件") }
    }

    /// The account open now is past the alert line (from the cached readings).
    private var quotaAdvice: ClaudeQuotaAdvice? {
        guard let active = current?.storageKey ?? previewActive else { return nil }
        let keys = (defaultLabel.isEmpty ? [] : ["default"]) + profiles.map { $0.id.uuidString }
        return ClaudeQuotaAdvisor.advice(active: active, keys: keys, usage: usage, threshold: quotaThreshold)
    }

    private var quotaMenu: some View {
        Menu {
            Picker("额度提醒", selection: Binding(get: { quotaThreshold }, set: {
                quotaThreshold = $0
                refresher.checkQuota()
            })) {
                ForEach(ClaudeQuotaAdvisor.choices, id: \.self) { Text(String(format: L("用到 %lld%% 时"), $0)).tag($0) }
                Text("关闭").tag(0)
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            Text(quotaThreshold > 0 ? String(format: L("额度提醒 %lld%%"), quotaThreshold) : L("额度提醒已关闭"))
        }
        .glassMenu()
        .fixedSize()
        .appHelp("当前账号的五小时或周额度用到这个比例时提醒，并推荐额度最多的账号")
    }

    private func displayLabel(_ destination: Destination) -> String {
        let entry = usage[destination.storageKey]
        if entry?.usesCodeLogin == true { return L("待获取邮箱") }
        if let email = entry?.email, !email.isEmpty { return email }
        if entry?.authentication == "apiKey" { return "API Key" }
        if entry?.authentication == "console" { return "Claude API" }
        return L("待获取邮箱")
    }

    private var claudeTokens: TokenReport {
        let timeline = ClaudeAccountTimeline.load()
        return TokenReport.make(tokens.events[.claude] ?? [], tool: .claude, now: tokens.now()) { event in
            TokenUsageStore.claudeAccountKey(event, timeline: timeline, soleAccount: soleAccountKey).map { key in
                TokenLogins.email(key) ?? displayLabel(destination(forKey: key))
            }
        }
    }

    private func destination(forKey key: String) -> Destination {
        UUID(uuidString: key).map(Destination.saved) ?? .standard
    }

    /// The Claude app's Code tokens of the last 7 days while this account was the open one.
    private func claudeTokenNote(_ destination: Destination) -> String? {
        let timeline = ClaudeAccountTimeline.load()
        guard tokenFeature, tokens.updatedAt != nil else { return nil }
        let email = usage[destination.storageKey]?.email?.lowercased()
        return TokenReport.tokens(tokens.weekTotal(.claude) {
            let key = TokenUsageStore.claudeAccountKey($0, timeline: timeline, soleAccount: soleAccountKey)
            return key == destination.storageKey || (key.flatMap(TokenLogins.email) == email && email != nil)
        })
    }

    private func accountCard(destination: Destination, profile: Profile?) -> some View {
        let entry = usage[destination.storageKey].flatMap { $0.usesCodeLogin == true ? nil : $0 }
        let snapshot = entry?.snapshot
        let email = displayLabel(destination)
        let remark = profile?.label ?? defaultLabel
        let detail = remark == "默认账号" || remark == "Default Account" || remark == email ? "" : remark
        return SavedAccountCard(label: email, detail: detail, plan: entry?.plan ?? L("套餐未获取"),
                                currentBadge: current == destination && refresher.gates[destination.storageKey]?.isLoggedIn == true ? "本地登录" : nil,
                                quotas: entry?.usesAPIBilling == true ? [] : [
                                    quota(title: L("五小时额度"), window: snapshot?.session, windowMinutes: 300),
                                    quota(title: L("周额度"), window: snapshot?.week, windowMinutes: 10_080),
                                ],
                                usageNote: entry?.usesAPIBilling == true ? "API 按量计费，无五小时或周额度" : nil,
                                usageError: refresher.errors[destination.storageKey], checkedAt: snapshot?.checkedAt,
                                canSwitch: current != destination,
                                canRefresh: refresher.gates[destination.storageKey]?.canRefresh == true,
                                refreshUnavailableHelp: "请打开此账号并完成登录",
                                resetCards: entry?.resetCredits?.cards.map {
                                    .init(type: resetType($0.type), expiresAt: $0.expiresAt, count: $0.count)
                                }, resetCardCount: entry?.resetCredits?.cards.reduce(0, { $0.addingReportingOverflow($1.count).overflow ? Int.max : $0 + $1.count }),
                                tokenNote: claudeTokenNote(destination), tone: .orange,
                                refresh: { try await refreshUsage(destination) },
                                rename: {
                                    if let profile { edit(profile) }
                                    else { self.label = defaultLabel; renamingDefault = true }
                                },
                                remove: { removing = destination },
                                activate: { switching = destination })
    }

    @MainActor private func refreshStatus() async throws -> AccountRefreshResult {
        defer {
            current = refresher.activeClaudeProfile.map { key in
                UUID(uuidString: key).map(Destination.saved) ?? .standard
            }
        }
        return try await refresher.refreshSavedClaude()
    }

    @MainActor private func captureAccount() async {
        guard enabled && extensionManager.installed && !opening && !extensionManager.blocksInput else { return }
        opening = true
        defer { opening = false }
        launchError = nil
        feedback = nil
        current = await detectCurrent()
        guard let current else {
            launchError = "请先打开 Claude，再保存当前账号"
            return
        }
        if current == .standard && defaultLabel.isEmpty { defaultLabel = "默认账号" }
        lastOpened = current.storageKey
        feedback = "已保存当前账号"
        opening = false
        try? await refreshUsage(current)
    }

    private func quota(title: String, window: ClaudeUsage.Window?, windowMinutes: Int) -> SavedAccountQuota {
        SavedAccountQuota(title: title, remaining: window?.remaining,
                          resetsAt: window?.reset, windowMinutes: windowMinutes)
    }

    private func resetType(_ type: String) -> String {
        switch type {
        case "full": "五小时及周额度重置"
        case "session": "五小时额度重置"
        case "weekly": "周额度重置"
        case "fable": "Fable 额度重置"
        default: "其他重置卡"
        }
    }

    @MainActor private func refreshUsage(_ destination: Destination) async throws {
        guard enabled && extensionManager.installed && !opening && !extensionManager.busy else {
            throw ClaudeUsage.Failure(message: "操作进行中，稍后重试")
        }
        try await refresher.refreshClaude(destination.storageKey)
    }

    private func edit(_ profile: Profile) {
        label = profile.label
        editing = profile
    }

    @MainActor private func addAccount() async {
        guard enabled && extensionManager.installed && !opening && !extensionManager.blocksInput && pendingLogin == nil else { return }
        let profile = Profile(id: UUID(), label: "")
        save(profiles + [profile])
        await openDesktop(.saved(profile.id), replacingCurrent: true)
        if current == .saved(profile.id) {
            pendingLogin = profile.id
        } else {
            save(profiles.filter { $0.id != profile.id })
        }
    }

    @MainActor private func finishLogin(_ id: UUID) async {
        defer { if pendingLogin == id { pendingLogin = nil } }
        do {
            let result = try await ClaudeLoginMonitor.waitForAccount {
                try await refresher.refreshClaude(id.uuidString)
            }
            guard pendingLogin == id, profiles.contains(where: { $0.id == id }) else { return }
            refresher.record(result, for: id.uuidString)
            current = await detectCurrent()
            feedback = "账号已保存"
        } catch is CancellationError {
        } catch {
            guard pendingLogin == id else { return }
            launchError = (error as? ClaudeUsage.Failure)?.message ?? "未能读取登录信息，请点击刷新状态"
        }
    }

    private func nameSheet(_ profile: Profile) -> some View {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "pencil", title: "修改账号备注", detail: "仅在 Sluice 中显示，用于区分账号")
            SheetField(label: "账号备注", prompt: "例如 工作", text: $label)
            SheetFooter(error: nil, primary: "保存", enabled: true, cancel: { editing = nil }) {
                var updated = profiles
                guard let index = updated.firstIndex(where: { $0.id == profile.id }) else { return }
                updated[index].label = name
                save(updated)
                editing = nil
            }
        }.fittedSheet(width: 440)
    }

    private func save(_ profiles: [Profile]) {
        if let data = try? JSONEncoder().encode(profiles) { storedProfiles = data }
    }

    @MainActor private func detectCurrent() async -> Destination? {
        guard let active = await ClaudeDesktopSession.activeProfile(profiles.map(\.id)) else { return nil }
        return active.id.map(Destination.saved) ?? .standard
    }

    @MainActor private func openDesktop(_ destination: Destination, replacingCurrent: Bool) async {
        guard enabled && extensionManager.installed && !opening && !extensionManager.blocksInput else { return }
        launchError = nil
        feedback = nil
        opening = true
        defer { opening = false }

        do {
            try await ClaudeDesktopSwitch.shared.open(destination.storageKey, replacingCurrent: replacingCurrent)
            current = destination.id == nil ? await detectCurrent() : destination
        } catch {
            current = await detectCurrent()
            launchError = (error as? ClaudeDesktopSession.Failure)?.message ?? "无法打开 Claude 账号目录，请检查权限"
        }
    }
}
