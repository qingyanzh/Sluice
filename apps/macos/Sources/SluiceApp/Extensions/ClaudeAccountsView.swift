import SluiceMenuKit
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
    /// The extension this view is (`ExtensionPart`).
    var part: ExtensionPart = .accounts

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
    @Environment(\.quotaClock) private var clock
    @PrivacySetting private var privacy
    private var enabled: Bool { extensionManager.enabled }
    /// Whether the default account is listed, and the note people gave it ("" shows the
    /// interface's own words, `ClaudeDefaultAccount`).
    @AppStorage(ClaudeDefaultAccount.savedKey) private var defaultSaved = true
    @AppStorage(ClaudeDefaultAccount.noteKey) private var defaultNote = ""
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
    @State private var noteDraft = AccountNoteDraft(note: "", privacy: .init())
    @State private var pendingLogin: UUID?
    @State private var showingSettings = false
    @ObservedObject private var tokens = TokenUsageStore.shared
    @AppStorage(OptionalFeature.accounts.key) private var accountsFeature = OptionalFeature.onByDefault

    private var profiles: [Profile] {
        DecodedJSON.value([Profile].self, from: storedProfiles, slot: "claudeDesktop.profiles") ?? []
    }

    /// The saved account's key when there is exactly one ("default" or a profile id).
    private var soleAccountKey: String? {
        let keys = (defaultSaved ? ["default"] : []) + profiles.map { $0.id.uuidString }
        return keys.count == 1 ? keys[0] : nil
    }

    private var usage: [String: UsageEntry] {
        DecodedJSON.value([String: UsageEntry].self, from: storedUsage, slot: "claudeDesktop.directUsage") ?? [:]
    }

    /// Everything that tells whose the Claude app's tokens are: the token figures are worked out
    /// again only when it (or the token logs) changes, not on every redraw of this page.
    private var attributionKey: String {
        var hasher = Hasher()
        hasher.combine(storedProfiles); hasher.combine(storedUsage); hasher.combine(defaultSaved); hasher.combine(defaultNote)
        hasher.combine(UserDefaults.standard.data(forKey: ClaudeAccountTimeline.key))
        return String(hasher.finalize())
    }

    private var lastDestination: Destination {
        if let id = UUID(uuidString: lastOpened), profiles.contains(where: { $0.id == id }) {
            return .saved(id)
        }
        return .standard
    }

    var body: some View {
        // The system's grouped form, as the ChatGPT page (`ExtensionsView`).
        // The page's width is the window's (`WideForm`), not the grouped form's 630 pt.
        WideForm { sections }
        .disabled(opening)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == "com.anthropic.claudefordesktop",
                  ClaudeDesktopSession.runningPID == nil else { return }
            current = nil
            refresher.desktopClosed()
        }
        .task(id: enabled && part == .accounts) {
            if enabled && part == .accounts && !extensionManager.previewMode { await tokens.keepFresh() }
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
        .sheet(isPresented: $showingSettings) {
            AccountExtensionSettingsSheet(manager: extensionManager, tool: .claude) { showingSettings = false }
        }
        .sheet(item: $editing) { profile in nameSheet(profile) }
        .sheet(isPresented: $renamingDefault) {
            // The choice read when the sheet is drawn and saved (`AccountNoteDraft`).
            let name = noteDraft.saved(label, privacy: privacy)
            VStack(alignment: .leading, spacing: 16) {
                SheetHeader(icon: "pencil", title: "修改账号备注", detail: "仅在 Sluice 中显示，用于区分账号")
                // No note: the field starts empty and its prompt is the label shown in its place.
                SheetField(label: "账号备注", prompt: defaultNote.isEmpty ? "默认账号" : noteDraft.prompt(privacy), text: $label)
                Button("清除备注") { defaultNote = ""; renamingDefault = false }
                    .inlineLink().disabled(defaultNote.isEmpty)
                SheetFooter(error: nil, primary: "保存", enabled: true, cancel: { renamingDefault = false }) {
                    defaultNote = name; renamingDefault = false
                }
            }.fittedSheet(width: 440)
        }
        // The account's name (email, else its note), as the quota alert names it.
        .alert(String(format: L("切换到 %@"), switching.map { ClaudeAccountNames.label($0.storageKey, defaults: PrivacyDisplay.store) } ?? ""), isPresented: Binding(get: { switching != nil }, set: { if !$0 { switching = nil } })) {
            Button("取消", role: .cancel) { switching = nil }
            Button("退出并切换") {
                guard let destination = switching else { return }
                switching = nil
                Task { await openDesktop(destination, replacingCurrent: true) }
            }
        } message: { Text("先保存工作，Sluice 将退出并重新打开 Claude") }
        .alert("移除已保存账号", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { destination in
            Button("取消", role: .cancel) {}
            Button("移除账号", role: .destructive) {
                if let id = destination.id { save(profiles.filter { $0.id != id }) }
                else { defaultSaved = false; defaultNote = "" }
                var cached = usage
                cached.removeValue(forKey: destination.storageKey)
                if let data = try? JSONEncoder().encode(cached) { storedUsage = data }
                refresher.clearError(destination.storageKey)
                if lastOpened == destination.storageKey { lastOpened = "" }
            }
        } message: { _ in Text("移除列表入口，保留登录和会话文件") }
    }

    @ViewBuilder private var sections: some View {
        if part == .accounts {
            AccountExtensionCard(manager: extensionManager, tool: .claude, feedback: feedback, operationInProgress: opening)
            if let error = extensionManager.error {
                Section {
                    FormNotice(verdict: .problem, icon: "exclamationmark.triangle.fill", title: L("扩展操作未完成"), detail: L(error)) {
                        Button("关闭") { extensionManager.error = nil }
                    }
                }
            }
            if let launchError {
                Section {
                    FormNotice(verdict: .problem, icon: "exclamationmark.triangle.fill", title: L("扩展操作未完成"), detail: L(launchError)) {
                        Button("关闭") { self.launchError = nil }
                    }
                }
            }
            if pendingLogin != nil {
                Section {
                    FormNotice(verdict: .neutral, icon: "person.crop.circle", title: L("在 Claude 中完成登录"),
                               detail: L("登录后自动读取邮箱、套餐和额度")) {
                        Button("取消等待") { pendingLogin = nil }
                    }
                }
            }
            if enabled && extensionManager.installed {
                if let active = current?.storageKey ?? previewActive, let entry = usage[active],
                   entry.usesCodeLogin != true, !entry.usesAPIBilling {
                    currentCard(active, entry)
                }
                SavedAccountsHeader(openTitle: "打开 Claude", addHelp: L("添加账号将重新打开 Claude，先保存工作"),
                                    refreshHelp: L(refresher.canRefreshSavedClaude ? "检查登录并刷新已保存账号的额度和重置卡" : "检查本机 Claude 登录状态"),
                                    count: (defaultSaved ? 1 : 0) + profiles.count, summary: alertLine ?? summary, alerting: alertLine != nil, compact: current != nil || previewActive != nil,
                                    capture: { Task { await captureAccount() } },
                                    add: { Task { await addAccount() } },
                                    refresh: { try await refreshStatus() },
                                    open: { openClaude() },
                                    extra: AnyView(quotaMenu),
                                    checkUpdate: { Task { await extensionManager.checkForUpdate() } },
                                    settings: { showingSettings = true })
                    .disabled(pendingLogin != nil || extensionManager.blocksInput)
                // All accounts in one list under its column titles (`SavedAccountsGrid`).
                SavedAccountsGrid(showRecent: true) {
                    if defaultSaved {
                        accountCard(destination: .standard, profile: nil)
                    }
                    ForEach(profiles) { profile in
                        accountCard(destination: .saved(profile.id), profile: profile)
                    }
                }
                .disabled(pendingLogin != nil || extensionManager.blocksInput)
            }
        }
        // Read from Claude Code's own logs: shown with or without the accounts extension.
        if part == .tokens {
            TokenUsageSection(tool: .claude, report: claudeTokens, loading: tokens.loading, loaded: tokens.updatedAt != nil, titled: false)
        }
    }

    /// The page's one line: the account open now and what its five hours have left.
    private var summary: String? {
        guard let current else { return nil }
        // A name, not a state: “当前 未获取邮箱” said nothing; the account's card says it.
        guard let name = knownLabel(current).map(privacy.account) else { return nil }
        guard let entry = usage[current.storageKey], entry.usesAPIBilling != true, let session = entry.snapshot?.session else {
            return String(format: L("当前 %@"), name)
        }
        let quota = SavedAccountQuota(title: L("五小时额度"), remaining: session.remaining)
        return String(format: L("当前 %@，五小时额度%@"), name, quota.leftDescription)
    }

    /// The account open now past the alert line, said as the page's line.
    private var alertLine: String? {
        guard pendingLogin == nil, let advice = quotaAdvice else { return nil }
        return advice.general.sentence(label: privacy.account(displayLabel(destination(forKey: advice.account))))
    }

    /// Brings Claude forward (reading which account it has open), or opens it on the last one.
    private func openClaude() {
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
    }

    /// The account open now is past the alert line (from the cached readings).
    private var quotaAdvice: ClaudeQuotaAdvice? {
        guard let active = current?.storageKey ?? previewActive else { return nil }
        let keys = (defaultSaved ? ["default"] : []) + profiles.map { $0.id.uuidString }
        return ClaudeQuotaAdvisor.advice(active: active, keys: refresher.candidates(keys), usage: usage, threshold: quotaThreshold, now: clock ?? .now)
    }

    private var quotaMenu: some View {
        QuotaAlertMenu(threshold: $quotaThreshold, storageKey: ClaudeQuotaAdvisor.thresholdKey) { refresher.checkQuota() }
    }

    private func displayLabel(_ destination: Destination) -> String { knownLabel(destination) ?? L("未获取邮箱") }
    /// The account's address or kind, nil until it has been read.
    private func knownLabel(_ destination: Destination) -> String? {
        let entry = usage[destination.storageKey]
        if entry?.usesCodeLogin == true { return nil }
        if let email = entry?.email, !email.isEmpty { return email }
        if entry?.authentication == "apiKey" { return "API Key" }
        if entry?.authentication == "console" { return "Claude API" }
        return nil
    }

    private var claudeTokens: TokenReport {
        let timeline = ClaudeAccountTimeline.current, sole = soleAccountKey
        // Told apart by account only while the accounts extension is on (totals only otherwise).
        let attribute = accountsFeature
        return tokens.report(.claude, key: attributionKey + (attribute ? "" : "|off")) { event in
            guard attribute else { return nil }
            return TokenUsageStore.claudeAccountKey(event, timeline: timeline, soleAccount: sole).map { key in
                TokenLogins.email(key) ?? displayLabel(destination(forKey: key))
            }
        }
    }

    private func destination(forKey key: String) -> Destination {
        UUID(uuidString: key).map(Destination.saved) ?? .standard
    }

    private func windows(_ entry: UsageEntry?) -> [SavedAccountQuota] {
        if entry?.usesAPIBilling == true { return [] }
        func reading(_ title: String, _ window: ClaudeUsage.Window?, _ minutes: Int) -> SavedAccountQuota {
            .init(title: L(title), remaining: window?.remaining, resetsAt: window?.reset, windowMinutes: minutes,
                  warning: entry?.details?.warning, critical: entry?.details?.critical)
        }
        return [reading("五小时额度", entry?.snapshot?.session, 300), reading("周额度", entry?.snapshot?.week, 10_080)]
    }

    private var timeline: ClaudeAccountTimeline {
        extensionManager.previewMode ? .init() : .current
    }

    private func recent(_ key: String) -> String {
        if key == (current?.storageKey ?? previewActive) { return L("使用中") }
        let marks = timeline.marks
        guard let index = marks.lastIndex(where: { $0.account == key }) else { return DisplayFormat.none }
        return DisplayFormat.moment(marks[min(index + 1, marks.count - 1)].date)
    }

    /// A desktop profile key identifies one account even when several profiles share an email.
    private func todayTokens(_ key: String, email: String) -> Int? {
        guard !extensionManager.previewMode, tokens.updatedAt != nil else { return nil }
        let history = timeline, sole = soleAccountKey
        let unique = usage.values.filter { $0.email?.caseInsensitiveCompare(email) == .orderedSame }.count == 1
        let report = tokens.report(.claude, key: attributionKey + "|profiles") { event in
            TokenUsageStore.claudeAccountKey(event, timeline: history, soleAccount: sole)
        }
        let accounts = report.buckets(.day).last?.breakdown.accounts ?? []
        var total = TokenCounts()
        for line in accounts where line.name == key || (unique && TokenLogins.email(line.name)?.caseInsensitiveCompare(email) == .orderedSame) {
            total += line.counts
        }
        return total.total
    }

    private func currentCard(_ key: String, _ entry: UsageEntry) -> some View {
        let details = entry.details ?? ClaudeAccountDetails()
        let email = displayLabel(destination(forKey: key))
        let today = todayTokens(key, email: email)
        let extra = details.extraEnabled == false ? L("未开启") :
            details.extraPercent.map { DisplayFormat.percent($0 / 100, rounding: .down) } ?? (details.extraEnabled == true ? L("已开启") : nil)
        let status = details.billing?.status == "active" ? L("有效") : details.billing?.status
        let cards = entry.resetCredits?.cards
        let fields: [(String, String?)] = [
            ("订阅", CurrentAccountCard.join(entry.plan, CurrentAccountCard.period(details.billing?.interval), status)),
            ("续费", details.billing?.appStore == true ? L("由 App Store 管理") : details.billing?.renewalText),
            ("超额用量", extra),
            ("额度重置券", CurrentAccountCard.credits(entry.creditCount, expiry: cards?.map(\.expiresAt).min())),
            ("登录方式", "Claude Desktop"),
            ("今日用量", today.map { DisplayFormat.large($0) + " tokens" }),
            ("本次使用", nil),
            ("账号创建", details.created.map { DisplayFormat.billingDate($0, year: true) })
        ]
        let session = refresher.session
        let advice = quotaAdvice
        return CurrentAccountCard(email: privacy.account(email), plan: entry.plan, checked: entry.snapshot?.checkedAt,
            quotas: windows(entry), claude: details, session: !extensionManager.previewMode && session.key == key ? session : nil,
            fields: fields, advice: advice?.general,
            target: advice?.target.map { privacy.account(displayLabel(destination(forKey: $0))) })
    }

    private func accountCard(destination: Destination, profile: Profile?) -> some View {
        let entry = usage[destination.storageKey].flatMap { $0.usesCodeLogin == true ? nil : $0 }
        let snapshot = entry?.snapshot
        let email = displayLabel(destination)
        // A remark people gave (none for the default account without a note), none that repeats
        // the address.
        let remark = profile?.label ?? defaultNote
        let detail = remark == email ? "" : remark
        return SavedAccountCard(label: email, detail: detail, plan: entry?.plan,
                                // The account open now says so on both services' pages (review 12-18: a faded 切换 here,
                                // 当前登录 on ChatGPT's); 当前账号 while its sign-in is not confirmed yet.
                                currentBadge: current == destination ? (refresher.gates[destination.storageKey]?.isLoggedIn == true ? "当前登录" : "当前账号") : nil,
                                quotas: windows(entry),
                                usageNote: entry?.usesAPIBilling == true ? "API 按量计费，无五小时或周额度" : nil,
                                usageError: refresher.errors[destination.storageKey], checkedAt: snapshot?.checkedAt,
                                renewal: entry?.details?.billing?.renewalText, recent: recent(destination.storageKey),
                                canSwitch: current != destination,
                                canRefresh: refresher.gates[destination.storageKey]?.canRefresh == true,
                                refreshUnavailableHelp: "打开此账号并完成登录",
                                resetCards: entry?.resetCredits?.cards.map {
                                    .init(type: resetType($0.type), expiresAt: $0.expiresAt, count: $0.count)
                                }, resetCardCount: entry?.creditCount,
                                tone: .orange,
                                refresh: { try await refreshUsage(destination) },
                                rename: {
                                    if let profile { edit(profile) }
                                    else {
                                        noteDraft = AccountNoteDraft(note: defaultNote, privacy: privacy)
                                        self.label = noteDraft.text; renamingDefault = true
                                    }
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
            launchError = "先打开 Claude，再保存当前账号"
            return
        }
        if current == .standard && !defaultSaved { defaultSaved = true; defaultNote = "" }
        lastOpened = current.storageKey
        feedback = "已保存当前账号"
        opening = false
        try? await refreshUsage(current)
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
            throw ClaudeUsage.Failure(message: "正在执行其他操作，稍后重试")
        }
        try await refresher.refreshClaude(destination.storageKey)
    }

    private func edit(_ profile: Profile) {
        noteDraft = AccountNoteDraft(note: profile.label, privacy: privacy)
        label = noteDraft.text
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
            launchError = (error as? ClaudeUsage.Failure)?.message ?? "未能读取登录信息，点按刷新状态"
        }
    }

    private func nameSheet(_ profile: Profile) -> some View {
        // An empty field over a masked note keeps the note; the choice read now (`AccountNoteDraft`).
        let name = noteDraft.saved(label, privacy: privacy)
        return VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "pencil", title: "修改账号备注", detail: "仅在 Sluice 中显示，用于区分账号")
            SheetField(label: "账号备注", prompt: noteDraft.prompt(privacy), text: $label)
            // Clearing is its own action: the row then reads the account's email.
            Button("清除备注") {
                var updated = profiles
                guard let index = updated.firstIndex(where: { $0.id == profile.id }) else { return }
                updated[index].label = ""
                save(updated)
                editing = nil
            }
            .inlineLink().disabled(profile.label.isEmpty)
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
        // A preview shows the default account in use, whatever Claude this Mac is running.
        if extensionManager.previewMode { return .standard }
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
            launchError = (error as? ClaudeDesktopSession.Failure)?.message ?? "无法打开 Claude 账号目录，检查权限"
        }
    }
}

/// The default Claude account's entry in the saved list: whether it is listed, and the note
/// people gave it. No note is an empty note, shown as the interface's own words (`label`), so
/// the label is never stored as words that a save in another language would turn into a note
/// ("Default Account" kept as a remark, review 12-14).
struct ClaudeDefaultAccount: Equatable {
    static let savedKey = "claudeDesktop.defaultSaved"
    static let noteKey = "claudeDesktop.defaultNote"
    /// Before 12-14 one string: "" for removed, and for no note the stored words "默认账号", or
    /// "Default Account" when the English field was saved unedited.
    static let legacyKey = "claudeDesktop.defaultLabel"
    static let legacyDefaultWords: Set<String> = ["默认账号", "Default Account"]

    var saved = true
    var note = ""

    init(saved: Bool = true, note: String = "") {
        self.saved = saved
        self.note = note
    }

    /// The stored entry, read through the old string while it has not been moved yet.
    init(_ defaults: UserDefaults) {
        if defaults.object(forKey: Self.savedKey) == nil, let legacy = defaults.string(forKey: Self.legacyKey) {
            self = Self(legacy: legacy)
            return
        }
        saved = defaults.object(forKey: Self.savedKey) as? Bool ?? true
        note = defaults.string(forKey: Self.noteKey) ?? ""
    }

    init(legacy: String) {
        let text = legacy.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(saved: !text.isEmpty, note: Self.legacyDefaultWords.contains(text) ? "" : text)
    }

    /// What the account is called where no email is known.
    var label: String { note.isEmpty ? L("默认账号") : note }

    func save(to defaults: UserDefaults) {
        defaults.set(saved, forKey: Self.savedKey)
        defaults.set(note, forKey: Self.noteKey)
    }

    /// Moves the old string to the two keys (at launch, before any view reads them).
    static func migrate(_ defaults: UserDefaults) {
        guard defaults.object(forKey: legacyKey) != nil else { return }
        Self(defaults).save(to: defaults)
        defaults.removeObject(forKey: legacyKey)
    }
}

private extension ClaudeAccountUsageEntry {
    var creditCount: Int? { resetCredits?.cards.reduce(0, { $0.addingReportingOverflow($1.count).overflow ? Int.max : $0 + $1.count }) }
}
