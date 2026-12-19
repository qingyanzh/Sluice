import Combine
import AppKit
import Foundation
import NetworkExtension
import ServiceManagement
import SwiftUI

/// Profile files, configuration edits and subscriptions of the running core.
extension Core {
    // MARK: config editing

    func requestAutoStart(actions: TakeoverActions? = nil) {
        guard !discovering, autoStart, !autoStarted, !isActive, attachment != nil || LicenseManager.shared.allowsUse else { return }
        // A manual request already owns startup. Never schedule a competing
        // unreserved transaction or replace the user's last click.
        autoStarted = true
        guard canToggleTakeover else { return }
        let previous = preferences.string(forKey: "takeover.lastMode").flatMap(TakeoverMode.init(rawValue:))
        let target: TakeoverMode = previous == .enhanced || (previous == nil && summary.enhancedMode) ? .enhanced : .system
        _ = requestTakeover(target, control: target == .enhanced ? .enhancedMode : .systemProxy, actions: actions)
    }

    func startValidated(resetProblemHistory: Bool = true, check: (URL?, String) async -> String? = ConfigValidation.check) async {
        guard !isActive, !validatingStart else { return }
        if resetProblemHistory { resetProblemsForUserAction() }
        lastActionError = nil
        validatingStart = true
        defer { validatingStart = false }
        let path = configPath
        let error = await check(coreBinary, path)
        guard configPath == path, !isActive else { return }
        if let error {
            let message = "启动失败：\(error)"
            appendLog(level: "ERROR", message: message)
            lastActionError = message
            report(NoticeCatalog.actionFailed(L("启动"), coreOutput: error))
            return
        }
        lastActionError = nil
        start(resetProblemHistory: false)
    }

    /// Copy the editor contents to the selected destination, never to the source.
    /// Restore the destination if validation/hot reload fails, leaving the draft available.
    func copyDraftAndSwitch(to name: String, text: String,
                            check: (String) async -> String?) async throws {
        try requireProfileChange()
        let store = try profiles()
        guard name != store.activeName else { return }
        let sourcePath = configPath
        let original = try store.read(name)
        if let error = await check(text) { throw APIError(message: error) }
        try requireProfileChange()
        guard configPath == sourcePath else { throw APIError(message: "当前配置文件已切换，可重试") }
        try store.replace(name, contents: text, expected: original)
        do { try await switchProfile(to: name) }
        catch {
            try store.replace(name, contents: original, expected: text)
            throw error
        }
    }

    func copyDraftAndSwitch(to name: String, text: String) async throws {
        try await copyDraftAndSwitch(to: name, text: text, check: { await self.validate($0) })
    }

    func profiles() throws -> ProfileStore {
        guard let profileStore else { throw APIError(message: "配置目录不可用，检查权限后重新打开应用") }
        return profileStore
    }

    /// `refreshProfiles` off the main thread, for what calls it often (the profile page appearing,
    /// the app coming to the front, the profile folder changing): it reads every profile to tell
    /// its kind, and on the main thread that was the profile page's slowest part, 300 samples of
    /// a page switch in the VM's release build (12-19).
    func refreshProfilesInBackground() {
        guard let store = profileStore else { return }
        let reader = ProfileReader(store: store)
        Task { [weak self] in
            let read = await Task.detached(priority: .userInitiated) { reader.namesAndKinds() }.value
            guard let self, let (names, kinds) = read else { return }
            if profileNames != names { profileNames = names }
            if profileKinds != kinds { profileKinds = kinds }
        }
    }

    func refreshProfiles() {
        do {
            let store = try profiles()
            let names = try store.names()
            if profileNames != names { profileNames = names }
            let kinds = Dictionary(uniqueKeysWithValues: names.map { ($0, ((try? store.read($0)).map(ProfileKind.of)) ?? .custom) })
            if profileKinds != kinds { profileKinds = kinds }
        }
        catch { fail(L("刷新配置列表"), error) }
    }

    func profilePolicySnapshot(_ name: String) async throws -> ProfilePolicySnapshot {
        let store = try profiles()
        let text = try store.read(name)
        let path = store.url(for: name).path
        guard let binary = coreBinary else { throw APIError(message: "找不到 Sluice 内核") }
        let (status, output) = await runDownloadTool(binary.path, ["catalog", path])
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard try store.read(name) == text else { throw APIError(message: "配置已更新，重新展开后查看") }
        return ProfilePolicySnapshot(name: name, path: path, text: text,
                                     catalog: try JSONDecoder().decode(SubscriptionCatalog.self, from: Data(output.utf8)))
    }

    func savePolicyGroup(_ group: StructuredConfig.Group, originalName: String?, usage: PolicyGroupUse,
                         path: String, expected: String, knownGroups: [PolicyGroup]) async -> String? {
        guard canChangeProfile, configPath == path else { return "当前配置已切换或正在应用修改，重新打开编辑器" }
        guard StructuredConfig.Group.strategyTypes.contains(group.type.lowercased()) else { return "链路节点须在首页或节点页管理" }
        do {
            var text = try PolicyChanges.upsert(group, originalName: originalName, usage: usage, in: expected, knownGroups: knownGroups)
            if usage.mode == .defaultExit, !ProfileKind.of(expected).followed.isEmpty {
                text = try PolicyChanges.overridingManagedFinal(in: text, rules: await loadedRules(path: path))
            }
            guard configPath == path else { return "当前配置已切换，刷新后重试" }
            if let error = await saveConfig(text, expected: expected) { return error }
            await loadNodeCatalog(force: true)
            return nil
        } catch { return error.localizedDescription }
    }

    /// Deletes a group nothing uses, at once, with undo.
    func deletePolicyGroup(_ name: String, path: String, expected: String) async -> String? {
        guard canChangeProfile, configPath == path else { return L("当前配置已切换或正在应用修改，刷新后重试") }
        do {
            let text = try PolicyChanges.removing(name, in: expected)
            if let error = await saveConfig(text, expected: expected) { return error }
            offerUndo(String(format: L("已删除策略组「%@」"), name), before: expected, after: text)
            await loadNodeCatalog(force: true)
            return nil
        } catch { return error.localizedDescription }
    }

    func makeDefaultPolicy(_ name: String, path: String, expected: String) async -> String? {
        guard canChangeProfile, configPath == path, policyGroups.contains(where: { $0.group == name }) else {
            return "当前配置或策略组已变化，刷新后重试"
        }
        do {
            var text = PolicyChanges.setDefault(name, in: expected)
            if !ProfileKind.of(expected).followed.isEmpty {
                text = try PolicyChanges.overridingManagedFinal(in: text, rules: await loadedRules(path: path))
            }
            guard configPath == path else { return "当前配置已切换，刷新后重试" }
            if let error = await saveConfig(text, expected: expected) { return error }
        } catch { return error.localizedDescription }
        await loadNodeCatalog()
        return nil
    }

    /// Adds a rule made from a request: `type,value,policy` at the top of [Rule], so it
    /// applies to the next connection whatever the older rules say. `policy` is a policy
    /// group, DIRECT or REJECT. Returns an error to show, or nil.
    func addRequestRule(type: String, value: String, policy: String) async -> String? {
        guard canChangeProfile else { return "内核正在启动或应用配置，稍后重试" }
        guard policy == "DIRECT" || policy == "REJECT" || policyGroups.contains(where: { $0.group == policy }) else {
            return "策略「\(policy)」已不存在，刷新后重试"
        }
        let original = readConfig()
        do {
            let text = try RequestRules.adding(type: type, value: value, policy: policy, to: original)
            if let error = await saveConfig(text, expected: original) { return error }
            appendLog(level: "APP", message: "已新建规则：\(type),\(value),\(policy)")
            return nil
        } catch let existing as RuleAlreadyExists {
            // Already routed this way: say so and show the rule, rather than report a failure.
            events.post(NoticeCatalog.ruleExists(existing.rule, policy: subscriptionNodeLabel(existing.policy)),
                        action: AppEventAction(title: L("查看规则")) { [weak self] in
                            UserDefaults.standard.set(RulesPage.rules.rawValue, forKey: RulesPage.key)
                            self?.focusedRule = existing.rule
                            self?.requestedPane = .rule
                        })
            return nil
        } catch { return error.localizedDescription }
    }

    func linkPolicyRule(_ name: String, usage: PolicyGroupUse, path: String, expected: String) async -> String? {
        guard canChangeProfile, configPath == path, policyGroups.contains(where: { $0.group == name }) else {
            return "当前配置或策略组已变化，刷新后重试"
        }
        do {
            let text = try PolicyChanges.associate(name, usage: usage, in: expected)
            if let error = await saveConfig(text, expected: expected) { return error }
            await loadNodeCatalog(force: true)
            return nil
        } catch { return error.localizedDescription }
    }

    /// Every local profile's text, by name.
    func profileTexts() -> [(profile: String, text: String)] {
        guard let store = try? profiles() else { return [] }
        return profileNames.compactMap { name in (try? store.read(name)).map { (name, $0) } }
    }

    /// Saves `updated` as profile `name`: through the core when it is the active profile
    /// (validated and reloaded), otherwise straight to its file. `choices` maps old
    /// group and option names to new ones, so saved node choices follow a rename.
    func saveProfileText(_ name: String, _ updated: String, expected: String, choices: ((String) -> String)?) async -> String? {
        guard updated != expected else { return nil }
        let renamed = choices != nil
        let map = choices ?? { $0 }
        do {
            let store = try profiles()
            if name == activeProfileName {
                let selected = groups.filter(\.isSelectable).map { ($0.group, $0.selected) }
                if let error = await saveConfig(updated, expected: expected) { return error }
                if renamed {
                    if state == .running, let api {
                        for (group, option) in selected where map(group) != group || map(option) != option {
                            if groups.contains(where: { $0.group == map(group) && $0.options.contains(where: { $0.name == map(option) }) }) {
                                try? await api.select(group: map(group), option: map(option))
                            }
                        }
                        if let fresh = try? await api.policies() { updateGroups(fresh) }
                    } else {
                        do { try SelectionFiles(config: URL(fileURLWithPath: configPath)).rename(map) }
                        catch {
                            // As for other profiles: the saved text goes back, so a withdrawn
                            // rename leaves this profile as it was.
                            if let restore = await saveConfig(expected, expected: updated) {
                                throw APIError(message: "\(error.localizedDescription)\n" + L("配置未能恢复：") + restore)
                            }
                            throw error
                        }
                    }
                }
            } else {
                try store.replace(name, contents: updated, expected: expected)
                if renamed {
                    do { try SelectionFiles(config: store.url(for: name)).rename(map) }
                    catch {
                        // The profile and its saved choices change together or not at all: a
                        // caller that withdraws the rename must not find this file renamed.
                        try? store.replace(name, contents: expected, expected: updated)
                        throw error
                    }
                }
            }
            return nil
        } catch { return error.localizedDescription }
    }

    /// A smart profile (for beginners): rules managed by the Sluice template, nodes from
    /// the node library. Addresses are added to the library first. Apply an
    /// explicit node scope before validation and template expansion.
    func createSmartProfile(name: String, template: SmartTemplate, addresses: [String], scope: NodeScope? = nil) async throws {
        guard let binary = coreBinary else { throw APIError(message: L("找不到 Sluice 内核")) }
        let store = try profiles()
        try store.validateAvailableName(name)
        for address in addresses {
            let address = address.hasPrefix("/") ? URL(fileURLWithPath: address).absoluteString : address
            let added = await addLibrarySubscription(name: "", url: address)
            if let error = added.error { throw APIError(message: error) }
        }
        let library = NodeLibrary.contents(of: nodeLibrary.read())
        guard !library.subscriptions.isEmpty || !library.nodes.isEmpty || !library.chains.isEmpty else { throw APIError(message: L("节点库暂无节点，填写订阅地址")) }
        let (status, output) = await runDownloadTool(binary.path, ["smart-profile", configPath, template.rawValue])
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let text = NodeScope.write(scope, in: output)
        if let error = await validate(text) { throw APIError(message: error) }
        try store.create(name: name, contents: text)
        refreshProfiles()
    }

    /// Where a new custom profile starts.
    enum CustomStart: Hashable {
        /// `默认出口 = select, use=*` and `FINAL,默认出口`.
        case blank
        /// A copy of a Sluice template's groups and rules as the profile's own, not managed.
        case sluiceRules(SmartTemplate)
    }

    /// A custom profile with this device's settings, from a blank start or from a copy of
    /// Sluice's rules (a smart profile detached at once: its groups and rules become local).
    func createCustomProfile(name: String, start: CustomStart, scope: NodeScope? = nil) async throws {
        let store = try profiles()
        try store.validateAvailableName(name)
        let general = ConfigText.lines(of: "General", in: readConfig())
        var text = "# Custom profile\n[General]\n" + general.joined(separator: "\n") + "\n\n[Proxy Group]\n默认出口 = select, use=*\n\n[Rule]\nFINAL,默认出口\n"
        if case .sluiceRules(let template) = start {
            guard let binary = coreBinary else { throw APIError(message: L("找不到 Sluice 内核")) }
            let (status, smart) = await runDownloadTool(binary.path, ["smart-profile", configPath, template.rawValue])
            guard status == 0 else { throw APIError(message: smart.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
            let draft = dir.appendingPathComponent(".sluice-start-\(UUID().uuidString).conf")
            try NodeScope.write(scope, in: smart).write(to: draft, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: draft) }
            let (detached, json) = await runDownloadTool(binary.path, ["detach-profile", draft.path])
            struct Detached: Decodable { let text: String }
            guard detached == 0, let local = try? JSONDecoder().decode(Detached.self, from: Data(json.utf8)) else {
                throw APIError(message: json.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            text = local.text.replacingOccurrences(of: "# Smart profile: groups and rules follow the Sluice template; nodes come from the node library.", with: "# Custom profile, started from Sluice's rules")
        }
        text = NodeScope.write(scope, in: text)
        if let error = await validate(text) { throw APIError(message: error) }
        try store.create(name: name, contents: text)
        refreshProfiles()
    }

    func createProfile(name: String, contents: String) throws {
        try profiles().create(name: name, contents: contents)
        refreshProfiles()
    }

    /// A node's share link from its proxy line, or nil when it has none: the core makes it and
    /// reads it back (`sluice share-link`, `src/share_link.rs`). Synchronous: 编辑 › 拷贝 answers
    /// at once; the core's own start is a few milliseconds and nothing is downloaded.
    func shareLink(_ line: String) -> String? {
        guard let binary = coreBinary else { return nil }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["share-link", line]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let link = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return link.contains("://") ? link : nil
    }

    func runDownloadTool(_ path: String, _ args: [String], timeout: TimeInterval? = nil) async -> (Int32, String) {
        var environment: [String: String] = [:]
        if state == .running, let listener = (runningSummary ?? summary).httpListen,
           let (host, port) = SystemProxy.split(listener) {
            let endpoint = host == "::" || host == "0.0.0.0" || host == "*" ? "127.0.0.1" : host
            if endpoint == "127.0.0.1" || endpoint == "::1" || endpoint == "localhost" {
                environment["SLUICE_DOWNLOAD_PROXY"] = endpoint == "::1" ? "[::1]:\(port)" : "127.0.0.1:\(port)"
            }
        }
        return await runTool(path, args, environment: environment, timeout: timeout)
    }

    func duplicateProfile(_ name: String, as newName: String) throws {
        try profiles().duplicate(name, as: newName)
        refreshProfiles()
    }

    func renameProfile(_ name: String, to newName: String) async throws {
        let store = try profiles()
        let wasActive = store.activeName == name
        if wasActive { try requireProfileChange() }
        try store.rename(name, to: newName)
        if wasActive {
            reloading = true
            defer { reloading = false }
            do {
                if state == .running, let api { try await api.switchProfile(path: store.url(for: newName).path) }
                applyProfilePath(store)
            } catch {
                try? store.rename(newName, to: name)
                refreshProfiles()
                throw error
            }
        }
        refreshProfiles()
    }

    /// Stops following a managed profile's sources: its groups and rules become local
    /// entries (the core's `detach-profile`), and saved choices move to the new names.
    func detachProfile(_ name: String) async throws {
        struct Detached: Decodable { let text: String; let renames: [String: String] }
        let store = try profiles()
        let text = try store.read(name)
        guard let binary = coreBinary else { throw APIError(message: "找不到 Sluice 内核") }
        let (status, output) = await runDownloadTool(binary.path, ["detach-profile", store.url(for: name).path])
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let detached = try JSONDecoder().decode(Detached.self, from: Data(output.utf8))
        guard try store.read(name) == text else { throw APIError(message: "配置已被其他操作修改，未作更改，可重试") }
        let files = SelectionFiles(config: store.url(for: name))
        let back = Dictionary(detached.renames.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        // Choices are renamed first, so the reload that follows restores them.
        try files.rename { detached.renames[$0] ?? $0 }
        if name == activeProfileName {
            if let error = await saveConfig(detached.text, expected: text) {
                try? files.rename { back[$0] ?? $0 }
                throw APIError(message: error)
            }
        } else {
            do { try store.replace(name, contents: detached.text, expected: text) }
            catch { try? files.rename { back[$0] ?? $0 }; throw error }
        }
        refreshProfiles()
    }

    func deleteProfile(_ name: String) throws {
        try profiles().delete(name)
        refreshProfiles()
    }

    /// Makes `name` the active profile. A stopped core only changes the active file.
    /// A running core either restarts (listen/TUN settings changed) or hot-switches
    /// through the API; in both cases the new profile is validated first, so a bad
    /// profile leaves the old one active.
    func switchProfile(to name: String) async throws {
        try requireProfileChange()
        let store = try profiles()
        guard name != store.activeName else { return }
        try ProfileStore.validateName(name)
        guard try store.names().contains(name) else { throw ProfileStore.StoreError.missingProfile }
        cancelAutomaticLatencyTests()
        cancelBatchNodeTest()
        for task in groupTestTasks.values { task.cancel() }; groupTestTasks = [:]
        groupTestTokens = [:]; groupPendingOptions = [:]; groupTestCounts = [:]; testingGroups = []; testingTotal = 0
        reloading = true; switchingProfile = name
        appendLog(level: "APP", message: "切换配置：\(store.activeName) → \(name)")
        let timing = SwitchTiming(start: "读取配置")
        defer {
            reloading = false; switchingProfile = nil
            if let summary = timing.summary(slowerThan: 1.5) { appendLog(level: "APP", message: "切换配置耗时 \(summary)") }
            // The newly active profile's guards take what the preset list added or retired
            // while another profile was active.
            if E2ELaunch.current == nil { Task { await GuardPresetFeed.shared.updateGuards() } }
        }
        let path = store.url(for: name).path
        let snapshot = try await ProfileSnapshotLoader.shared.load(path)
        let next = snapshot.summary
        let previousName = store.activeName
        let proxyWasOn = systemProxyOn
        savePresentation()
        enum Route { case stopped, restart, hotSwitch }
        let route: Route = state != .running ? .stopped
            : next.requiresRestart(comparedTo: runningSummary ?? summary) ? .restart : .hotSwitch
        switch route {
        case .restart:
            timing.mark("检查配置")
            if let error = await validate(snapshot.text, preferCached: true) { throw APIError(message: error) }
            if next.enhancedMode, !(runningSummary ?? summary).enhancedMode {
                try await EnhancedModePreflight.check(snapshot.text)
            }
            if next.enhancedMode, next.networkExtension { try await NetworkExtensionController.shared.prepare() }
            else if next.enhancedMode {
                do { try await HelperClient.ensureReady() } catch { throw HelperUnavailable.wrap(error) }
            }
            timing.mark("停止内核")
            try await stopAndWait(holdingKillSwitch: true)
            // Settled by how the switch ended: a failure never lifts the kill switch.
            var switched = false
            defer { Task { await self.settleKillSwitchAfterSwitch(to: next.enhancedMode ? .enhanced : .system, succeeded: switched) } }
            do {
                try activate(name, in: store)
                timing.mark("启动 Sluice")
                try await ensureCoreRunning()
                if proxyWasOn { try await writeSystemProxy(true, using: takeoverSystem) }
                switched = true
            } catch {
                let failure = error
                try? await stopAndWait()
                try activate(previousName, in: store)
                try await ensureCoreRunning()
                if proxyWasOn { try await writeSystemProxy(true, using: takeoverSystem) }
                throw failure
            }
        case .hotSwitch:
            guard let api else { throw APIError(message: "未配置控制 API") }
            timing.mark("内核载入")
            try await api.switchProfile(path: path)
            try activate(name, in: store)
            runningSummary = next
            if networkExtensionActive {
                // The extension recovers (wake, network change) from its own copy of the path.
                do { try await NetworkExtensionController.shared.updateProfilePath(path) }
                catch {
                    appendLog(level: "WARN", message: "system tunnel kept the old profile path (\(error.localizedDescription)); restarting it")
                    restart()
                }
                // The new profile may want the tunnel's own kill switch on or off.
                reconfigureNetworkExtensionIfNeeded()
            }
            timing.mark("刷新策略")
            async let restore: Void = restoreRoutingPreferences(api)
            async let policies: Bool = refreshPolicies(api)
            _ = await (restore, policies)
        case .stopped:
            try activate(name, in: store)
        }
        if automaticLatencyEnabled { Task { await loadNodeCatalog(); scheduleAutomaticLatencyTests() } }
    }

    private func activate(_ name: String, in store: ProfileStore) throws {
        try store.activate(name)
        applyProfilePath(store)
    }

    private func stopAndWait(holdingKillSwitch: Bool = false) async throws {
        holdKillSwitchThroughStop = holdingKillSwitch
        defer { holdKillSwitchThroughStop = false }
        stop()
        let deadline = ContinuousClock.now + .seconds(20)
        while isActive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        guard !isActive else { throw APIError(message: "旧内核停止超时，当前配置未切换") }
    }

    private func requireProfileChange() throws {
        guard canChangeProfile else { throw APIError(message: "内核正在启动或应用配置，稍后重试") }
    }

    private func applyProfilePath(_ store: ProfileStore) {
        let path = store.url(for: store.activeName).path
        guard configPath != path else { return }
        savePresentation(); cancelAutomaticLatencyTests()
        pendingSelections = [:]
        configPath = path
        recentProblems = [:]
        catalogRevision = UUID(); catalogError = nil; loadingCatalog = false; catalogLoadedAt = nil
        cancelBatchNodeTest()
        nodeTestTokens = [:]; testingNodes = []
        for task in groupTestTasks.values { task.cancel() }; groupTestTasks = [:]
        groupTestTokens = [:]; groupPendingOptions = [:]; groupTestCounts = [:]; testingGroups = []; testingTotal = 0
        let cached = presentations[path]
        groups = cached?.groups ?? []; catalogGroups = cached?.catalogGroups ?? []; catalogNodes = cached?.nodes ?? []
        nodeTests = cached?.tests ?? [:]; nodeLatencies = cached?.latencies ?? [:]; automaticMeasuredAt = cached?.measuredAt ?? [:]
        subscriptions = cached?.subscriptions ?? []; globalRoute = cached?.global
        mode = cached?.mode ?? preferences.string(forKey: "routing.mode." + path) ?? "rule"
        refreshSummary()
    }

    func readConfig() -> String {
        (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? ""
    }

    /// Runs `sluice check` on `text` (as a sibling temp file, so relative paths still
    /// resolve); returns the error message, or nil if the config is valid.
    func validate(_ text: String, preferCached: Bool = false) async -> String? {
        guard let binary = coreBinary else { return "找不到 Sluice 内核，重新安装应用" }
        let validationKey = (preferCached ? "cached\n" : "strict\n") + configPath + "\n" + ConfigText.setGeneral("enhanced-mode", "false", in: text)
        if let last = validatedConfigs[validationKey], Date().timeIntervalSince(last) < 300 { return nil }
        let dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".sluice-check-\(UUID().uuidString).conf")
        do { try text.write(to: tmp, atomically: true, encoding: .utf8) } catch { return error.localizedDescription }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (status, out) = await runDownloadTool(binary.path, preferCached ? ["check", "--cached", tmp.path] : ["check", tmp.path], timeout: 30)
        // First line is for people; the core's own message follows as detail.
        if status == 0 {
            if validatedConfigs.count >= 8 { validatedConfigs.removeAll(keepingCapacity: true) }
            validatedConfigs[validationKey] = Date()
            return nil
        }
        let detail = out.replacingOccurrences(of: "error: ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let line = Self.errorLine(in: detail) { return "第 \(line) 行有错误，配置未保存\n" + detail }
        return "配置检查未通过，未保存\n" + detail
    }

    /// The line a `sluice check` message points at ("line 17: …"), if any.
    nonisolated static func errorLine(in message: String) -> Int? {
        guard let r = message.range(of: #"line (\d+)"#, options: .regularExpression) else { return nil }
        return Int(message[r].dropFirst(5))
    }

    /// Validates, saves and (if running) reloads. Returns an error message on failure.
    @discardableResult
    func saveConfig(_ text: String, expected: String? = nil) async -> String? {
        guard !takeoverBusy else { return "正在切换代理模式，完成后再修改配置" }
        let destination = configPath
        if let err = await validate(text) { return err }
        return await persistConfig(text, destination: destination, expected: expected)
    }

    /// A namespace-only rename preserves all endpoints and rules. The structured
    /// rewrite validates names/references locally; avoid a second network-capable
    /// CLI build before the running core validates its transactional reload.
    func saveSubscriptionRename(from old: String, to new: String, expected: String) async -> String? {
        guard canChangeProfile else { return "内核正在应用配置，稍后重试" }
        do {
            let text = try SubscriptionChanges.rename(old, to: new, in: expected)
            return await persistConfig(text, destination: configPath, expected: expected, rollbackOnFailure: true)
        } catch { return error.localizedDescription }
    }

    func resetSubscriptionTraffic() async -> String? {
        guard !resettingSubscriptionTraffic else { return nil }
        resettingSubscriptionTraffic = true
        defer { resettingSubscriptionTraffic = false }
        let generation = monitoringID
        do {
            var baseline: [TrafficTotal]?
            if state == .running, let api { baseline = try await api.stats()?.nodes }
            guard generation == monitoringID else { return "代理状态已变化，可重试" }
            // Invalidate every stats request started before this reset completed.
            subscriptionTrafficRevision = UUID()
            subscriptionTraffic.reset(nodes: baseline, run: subscriptionTrafficRun)
            saveSubscriptionTraffic()
            return nil
        } catch { return error.localizedDescription }
    }

    /// A deleted subscription leaves the pages, the menu and the notices at once: its status
    /// came from the core and stayed until the core had reloaded and was asked again, so the
    /// nodes page kept an empty 机场 Alpha row for up to half a minute (user 12-17: “删除不彻底”).
    func forgetSubscription(_ name: String) {
        removedSubscriptions.insert(name)
        subscriptions.removeAll { $0.group == name }
        subscriptionNotices.removeAll { $0.source == name }
        subscriptionTraffic.remove(name)
        saveSubscriptionTraffic()
    }

    /// An undone deletion: the core's reports of it count again.
    func rememberSubscription(_ name: String) { removedSubscriptions.remove(name) }

    func saveSubscriptionTraffic() {
        if let data = try? JSONEncoder().encode(subscriptionTraffic) { preferences.set(data, forKey: "subscriptionTraffic.v1") }
    }

    func renameSubscriptionTraffic(from old: String, to new: String) {
        subscriptionTraffic.rename(old, to: new)
        subscriptions = subscriptions.map { status in
            guard status.group == old else { return status }
            return SubscriptionStatus(group: new, url: status.url, upload: status.upload, download: status.download,
                                      total: status.total, expire: status.expire, lastFetch: status.lastFetch,
                                      lastError: status.lastError, nodeCount: status.nodeCount, change: status.change,
                                      skippedEntries: status.skippedEntries, template: status.template, filtered: status.filtered)
        }
        saveSubscriptionTraffic()
    }

    private func persistConfig(_ text: String, destination: String, expected: String?, rollbackOnFailure: Bool = false) async -> String? {
        guard configPath == destination else { return "当前配置文件已切换，重新保存" }
        if let expected, readConfig() != expected {
            return "配置文件已被其他操作修改，未覆盖，载入磁盘版本，或复制当前草稿以保留修改"
        }
        // The version being replaced stays restorable from the profile's history.
        ProfileHistory.record(previous: readConfig(), of: URL(fileURLWithPath: configPath))
        do {
            try text.write(toFile: configPath, atomically: true, encoding: .utf8)
        } catch {
            return error.localizedDescription
        }
        // A saved edit can change node definitions under the same names. Do not
        // reuse the old catalog's freshness or let its in-flight load publish.
        cancelAutomaticLatencyTests()
        catalogRevision = UUID(); loadingCatalog = false; catalogLoadedAt = nil
        automaticMeasuredAt = [:]
        if state != .running { groups = []; globalRoute = nil }
        refreshSummary()
        if state == .running {
            do { try await reloadAndWait() }
            catch {
                if rollbackOnFailure, configPath == destination, readConfig() == text, let expected {
                    do { try expected.write(toFile: destination, atomically: true, encoding: .utf8); refreshSummary() }
                    catch { return "恢复原配置失败\n\(error.localizedDescription)" }
                    return "订阅没有保存\n\(error.localizedDescription)"
                }
                return "配置已保存，但未能应用，重新载入配置\n\(error.localizedDescription)"
            }
        }
        if automaticLatencyEnabled { Task { await loadNodeCatalog() } }
        return nil
    }

    func saveProxyChain(_ group: StructuredConfig.Group, originalName: String?, path: String, expected: String) async -> String? {
        guard canChangeProfile, !takeoverBusy, !updatingProxyChain, configPath == path else { return "正在应用配置，稍后重试" }
        updatingProxyChain = true
        defer { updatingProxyChain = false }
        do {
            try ProxyChainChanges.validate(group)
            let localNodes = Set(ConfigText.lines(of: "Proxy", in: expected).map { NodeRecord(line: $0, id: $0).name })
            if !Set(group.members).isSubset(of: localNodes) {
                let catalog = try await subscriptionCatalog(in: expected)
                guard Set(group.members).isSubset(of: localNodes.union(catalog.nodes.map(\.id))) else {
                    return "链路中只能使用实际代理节点，不能包含策略组或其他链路"
                }
            }
            let text = try PolicyChanges.upsert(group, originalName: originalName, usage: PolicyGroupUse(), in: expected, knownGroups: policyGroups)
            if let error = await validate(text) { return error }
            let renamed = originalName != nil && originalName != group.name
            let renamedGlobal = renamed && menuGlobalRoute.selected == originalName
            let selectedParents = renamed ? policyGroups.filter { $0.isSelectable && $0.selected == originalName }.map(\.group) : []
            if let error = await persistConfig(text, destination: path, expected: expected, rollbackOnFailure: true) { return error }
            do {
                if state == .running, let api {
                    for parent in selectedParents { try await api.select(group: parent, option: group.name) }
                    if renamedGlobal { try await api.selectGlobal(group.name) }
                    if !selectedParents.isEmpty { _ = await refreshPolicies(api) }
                }
                if renamedGlobal {
                    globalRoute = GlobalRoute(selected: group.name, options: menuGlobalRoute.options.map { $0 == originalName ? group.name : $0 })
                    preferences.set(group.name, forKey: "routing.global." + path)
                }
            } catch {
                _ = await persistConfig(expected, destination: path, expected: text, rollbackOnFailure: true)
                if state == .running, let api, let originalName {
                    for parent in selectedParents { try? await api.select(group: parent, option: originalName) }
                    if renamedGlobal { try? await api.selectGlobal(originalName) }
                    _ = await refreshPolicies(api)
                }
                return "链路节点未保存：\(error.localizedDescription)"
            }
            await loadNodeCatalog(force: true)
            return nil
        } catch { return error.localizedDescription }
    }

    func setEnhancedMode(_ on: Bool) async -> String? {
        await changeTakeover(to: on ? .enhanced : enhancedModeReturnTarget, restoreFromEnhanced: !on)
    }

    static let enhancedModeReturnKey = "takeover.beforeEnhanced"
    var enhancedModeReturnTarget: TakeoverMode {
        if let saved = preferences.string(forKey: Self.enhancedModeReturnKey).flatMap(TakeoverMode.init(rawValue:)), saved != .enhanced {
            return saved
        }
        // Older installations did not record the prior mode. Do not turn the
        // system proxy on merely because an enhanced core is still alive.
        return isActive && !(runningSummary ?? summary).enhancedMode && systemProxyOn ? .system : .off
    }

    @discardableResult
    func requestEnhancedMode(_ on: Bool, actions: TakeoverActions? = nil,
                             system: TakeoverSystem? = nil) -> Task<Void, Never>? {
        let target: TakeoverMode = on ? .enhanced : enhancedModeReturnTarget
        return requestTakeover(target, control: .enhancedMode, actions: actions, system: system)
    }

    func requestTakeover(_ target: TakeoverMode, control: TakeoverControl, keepCoreOnDisable: Bool = false,
                                 actions: TakeoverActions? = nil, system: TakeoverSystem? = nil) -> Task<Void, Never>? {
        guard canRequestTakeover else { return nil }
        if target != .off, attachment == nil, !LicenseManager.shared.allowsUse {
            let manager = LicenseManager.shared
            if case .stale = manager.status {
                // A stale license only needs to sync, which the app does on its own.
                // Refresh first; ask the user only if it still can't come back online.
                Task { @MainActor in
                    await manager.refresh()
                    if manager.allowsUse {
                        _ = self.requestTakeover(target, control: control, keepCoreOnDisable: keepCoreOnDisable, actions: actions, system: system)
                    } else {
                        manager.explainBlocked()
                    }
                }
                return nil
            }
            manager.explainBlocked()
            return nil
        }
        // The helper switches system proxy and enhanced mode. Ask for it up front instead of
        // failing halfway with "proxy not switched"; the switch retries once it's ready.
        if target != .off, attachment == nil, actions == nil, system == nil,
           !(target == .enhanced && summary.networkExtension), HelperClient.bundled,
           let state = HelperPrompt.blockingState() {
            HelperPrompt.ask(state) { [weak self] in
                _ = self?.requestTakeover(target, control: control, keepCoreOnDisable: keepCoreOnDisable)
            }
            return nil
        }
        resetProblemsForUserAction()
        let pending = PendingTakeover(id: UUID(), control: control, target: target,
                                      keepCoreOnDisable: keepCoreOnDisable)
        pendingTakeover = pending
        requestedTakeoverActions = actions
        requestedTakeoverSystem = system
        takeoverProgress = switch control {
        case .enhancedMode: target == .enhanced ? "正在开启增强模式…" : "正在关闭增强模式…"
        case .systemProxy: target == .off ? "正在关闭系统代理…" : "正在开启系统代理…"
        }
        lastActionError = nil
        if let takeoverWorker { return takeoverWorker }
        let worker = Task {
            while let requested = pendingTakeover {
                let actions = requestedTakeoverActions
                let system = requestedTakeoverSystem
                // Decide whether a normal core can stay warm when this request
                // actually runs; the mode may have changed since the click.
                let keepCore = requested.control == .systemProxy && requested.target == .off &&
                    isActive && !(runningSummary ?? summary).enhancedMode
                let error = await changeTakeover(to: requested.target, keepCoreOnDisable: keepCore,
                                                 reservation: requested.id, restoreFromEnhanced: requested.control == .enhancedMode && requested.target != .enhanced,
                                                 actions: actions, system: system)
                // A preflight guard can fail before the transaction's defer runs.
                if pendingTakeover?.id == requested.id {
                    pendingTakeover = nil; takeoverProgress = nil
                    if let error, lastActionError == nil { fail(L("切换代理模式"), message: error) }
                }
            }
            requestedTakeoverActions = nil
            requestedTakeoverSystem = nil
            takeoverWorker = nil
        }
        takeoverWorker = worker
        return worker
    }

    /// A single transaction owns configuration, process lifetime and proxy state.
    /// Pending presentation is separate from confirmed runtime state and rolls back
    /// when the transaction fails.
    func changeTakeover(to target: TakeoverMode, forceRestart: Bool = false, keepCoreOnDisable: Bool = false,
                        reservation: UUID? = nil, restoreFromEnhanced: Bool = false, actions injected: TakeoverActions? = nil,
                        system injectedSystem: TakeoverSystem? = nil, silent: Bool = false) async -> String? {
        guard attachment == nil else { return "界面预览模式下无法修改本机代理设置" }
        guard canBeginTakeover, pendingTakeover?.id == reservation else { return "正在切换代理模式，稍后重试" }
        cancelAutomaticLatencyTests()
        let wasSuppressingPopups = suppressProblemPopup
        if silent { suppressProblemPopup = true }
        settingSystemProxy = true
        settingEnhancedMode = target == .enhanced || (isActive && (runningSummary ?? summary).enhancedMode)
        systemProxyRefreshID = UUID()
        defer {
            suppressProblemPopup = wasSuppressingPopups
            settingSystemProxy = false; settingEnhancedMode = false; takeoverProgress = nil
            if pendingTakeover?.id == reservation { pendingTakeover = nil }
            refreshSystemProxy()
            scheduleAutomaticLatencyTests()
        }
        let path = configPath
        let system = injectedSystem ?? takeoverSystem
        var proxyComplete = systemProxyOn
        if injected == nil {
            let config = isActive ? (runningSummary ?? summary) : summary
            let status = await system.status(config.httpListen, config.socksListen, state == .running)
            guard status.isAvailable else { return "无法读取系统代理状态，稍后重试" }
            systemProxyOn = status.hasSluiceProxy
            proxyComplete = status.isSluice
            otherSystemProxy = status.otherProxy
        }
        let before = TakeoverSnapshot(config: readConfig(), running: isActive,
                                      enhanced: isActive && (runningSummary ?? summary).enhancedMode, proxy: systemProxyOn, proxyComplete: proxyComplete)
        // The kill switch follows how the switch ended, not the profile it rolled back to:
        // nil when a newer request superseded this one and will settle it itself.
        var switched: Bool?
        defer { if let switched { Task { await self.settleKillSwitchAfterSwitch(to: target, succeeded: switched) } } }
        if injected == nil, target == .enhanced, !before.enhanced {
            do { try await system.checkEnhanced(before.config) }
            catch {
                let message = "增强模式启动失败：\(error.localizedDescription)"
                appendLog(level: "WARN", message: message)
                report(NoticeCatalog.actionFailed(L("启动增强模式"), error))
                switched = false
                return message
            }
        }
        if target == .enhanced, !before.enhanced, preferences.object(forKey: Self.enhancedModeReturnKey) == nil {
            preferences.set((before.running && before.proxy ? TakeoverMode.system : .off).rawValue, forKey: Self.enhancedModeReturnKey)
        }
        // Each progress message starts a step; a slow switch says which step took the time.
        let timing = SwitchTiming(start: "准备")
        let actions = injected ?? TakeoverActions(
            prepare: {
                if target == .enhanced, self.summary.networkExtension { try await NetworkExtensionController.shared.prepare() }
                else { try await system.prepare() }
            },
            validate: { text in
                let config = ConfigSummary(text: text)
                guard config.apiPort != nil else { throw APIError(message: "配置中缺少 api-listen，无法控制代理服务") }
                guard config.httpListen != nil || config.socksListen != nil else { throw APIError(message: "配置中没有 http-listen 或 socks5-listen") }
                // A takeover changes only enhanced-mode. Full strict checks may
                // download subscriptions; the core itself must reach API readiness
                // before this transaction enables the system proxy.
            },
            save: { text, expected in
                guard self.configPath == path, self.readConfig() == expected else { throw APIError(message: "配置已被其他操作修改，可重试") }
                try text.write(toFile: path, atomically: true, encoding: .utf8)
                self.refreshSummary()
            },
            start: { try await self.ensureCoreRunning() },
            // Stopping on the way to another running mode is a restart: keep the kill switch on.
            stop: { try await self.stopAndWait(holdingKillSwitch: target != .off) },
            proxy: { on in try await self.writeSystemProxy(on, using: system) },
            progress: { step in
                self.takeoverProgress = step
                timing.mark(step)
            })
        defer {
            if let summary = timing.summary(slowerThan: 1.5) {
                appendLog(level: "APP", message: "代理模式切换耗时 \(summary)")
            }
        }
        do {
            let applied = try await TakeoverTransition.run(from: before, to: target, forceRestart: forceRestart,
                                                           keepCoreOnDisable: keepCoreOnDisable,
                                                           clearEnhancedModeOnStop: restoreFromEnhanced,
                                                           isCurrent: { reservation == nil || self.pendingTakeover?.id == reservation },
                                                           using: actions)
            lastActionError = nil
            recoveryGate.noteSuccess()
            switched = applied ? true : nil
            if applied {
                proxyClaimed = target != .off
                if target == .off { proxyReclaimPacer = ProxyReclaimPacer() }
                if target != .enhanced { preferences.removeObject(forKey: Self.enhancedModeReturnKey) }
                if target != .off || restoreFromEnhanced { preferences.set(target.rawValue, forKey: "takeover.lastMode") }
            }
            return nil
        } catch {
            switched = false
            appendLog(level: "ERROR", message: "代理模式未切换：\(error.localizedDescription)")
            // A helper problem gets its fix, then the same switch again, not an error banner.
            if !silent, injected == nil, injectedSystem == nil, HelperPrompt.handle(error, retry: { [weak self] in
                _ = self?.requestTakeover(target, control: target == .enhanced || restoreFromEnhanced ? .enhancedMode : .systemProxy)
            }) { return nil }
            let message = "代理模式未切换：\(error.localizedDescription)"
            let notice = NoticeCatalog.actionFailed(L("切换代理模式"), error)
            if !silent, reservation == nil || pendingTakeover?.id == reservation { lastActionError = error.localizedDescription; report(notice) }
            // A rollback that left the network changed is said even during silent recovery.
            else if notice.level == .critical { report(notice) }
            return message
        }
    }

    /// Wait for the control API, not just a spawned process. Never point macOS at
    /// listeners whose startup or validation failed.
    private func ensureCoreRunning() async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while discovering || restarting || validatingStart || (stopping && isActive) {
            guard ContinuousClock.now < deadline else { throw APIError(message: "等待内核就绪超时") }
            try await Task.sleep(for: .milliseconds(50))
        }
        if state != .running, state != .starting { await startValidated(resetProblemHistory: false, check: { _, _ in nil }) }
        while state == .starting || restarting {
            guard ContinuousClock.now < deadline else { throw APIError(message: "内核启动超时，系统代理未开启") }
            try await Task.sleep(for: .milliseconds(50))
        }
        if case .failed(let why) = state { throw APIError(message: why) }
        guard state == .running else { throw APIError(message: lastActionError ?? "内核未能启动：\(state.label)") }
    }

    /// Removes a node (`[Proxy]`) or a subscription (`[Subscription]`) and every reference
    /// to it in other groups. Rules that still use it make the check fail, and then nothing
    /// is changed.
    func removeEntry(_ name: String, isSubscription: Bool) async -> String? {
        let text = readConfig()
        let updated = ConfigText.remove(name, from: isSubscription ? "Subscription" : "Proxy", of: text)
        guard updated != text else { return "配置中找不到「\(name)」" }
        let error = Core.explain(await saveConfig(updated, expected: text),
                                 as: "「\(name)」未删除，仍有规则直接引用它，需先在配置中修改这些规则")
        if error == nil {
            if isSubscription { forgetSubscription(name) }
            let path = configPath
            offerUndo("已删除「\(name)」") { [weak self] in
                guard let self else { return nil }
                guard self.configPath == path else { return L("已切换到其他配置，无法撤销") }
                guard self.readConfig() == updated else { return L("配置在删除后又被修改，无法撤销") }
                if isSubscription { self.rememberSubscription(name) }
                return await self.saveConfig(text, expected: updated)
            }
        }
        return error
    }

    func browserRules(path: String, text: String) async throws -> [RuleRow] {
        if !ProfileKind.of(text).followed.isEmpty || !ConfigText.lines(of: "Module", in: text).isEmpty {
            return try await loadedRules(path: path)
        }
        return try await RulePageLoader.shared.load(path: path)
    }

    /// The rules of the profile at `path` as the core loads them, managed sources included.
    func loadedRules(path: String) async throws -> [RuleRow] { try await loadedRulesAndGroups(path: path).rules }

    /// The profile's rules and groups from one load, so the two always describe the same profile.
    func loadedRulesAndGroups(path: String) async throws -> (rules: [RuleRow], groups: [PolicyGroup]) {
        guard let binary = coreBinary else { throw APIError(message: "找不到 Sluice 内核") }
        let (status, out) = await runDownloadTool(binary.path, ["catalog", path])
        guard status == 0 else { throw APIError(message: out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let catalog = try JSONDecoder().decode(SubscriptionCatalog.self, from: Data(out.utf8))
        let rules = catalog.rules ?? []
        return (rules.enumerated().map { index, rule in
            let parts = StructuredConfig.splitRule(rule.rule)
            let type = parts.first ?? ""
            return RuleRow(id: index + 1, type: type, value: type.uppercased() == "FINAL" ? "" : (parts.count > 1 ? parts[1] : ""),
                           policy: rule.policy, options: parts.dropFirst(2).joined(separator: ","),
                           source: rule.origin?.source, sourceID: rule.origin?.id, sourceKind: rule.origin?.kind)
        }, catalog.groups)
    }

    func subscriptionCatalog(in text: String) async throws -> SubscriptionCatalog {
        guard let binary = coreBinary else { throw APIError(message: "找不到 Sluice 内核") }
        let dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".sluice-nodes-\(UUID().uuidString).conf")
        try text.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (status, out) = await runDownloadTool(binary.path, ["catalog", tmp.path])
        guard status == 0 else { throw APIError(message: out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return try JSONDecoder().decode(SubscriptionCatalog.self, from: Data(out.utf8))
    }

    func loadNodeCatalog(force: Bool = false) async {
        guard !loadingCatalog else { return }
        if !force, let loaded = catalogLoadedAt, Date().timeIntervalSince(loaded) < 300 { scheduleAutomaticLatencyTests(); return }
        guard let binary = coreBinary else { catalogError = "找不到 Sluice 内核"; return }
        let path = configPath
        let revision = UUID()
        catalogRevision = revision
        loadingCatalog = true
        defer { if catalogRevision == revision { loadingCatalog = false } }
        do {
            // Read to the end whoever asked: the page that did may be left meanwhile, and a read
            // cancelled with it left “操作已取消” as an error on the next page's status line (12-19).
            let (status, output) = await Task { await runDownloadTool(binary.path, ["catalog", path]) }.value
            guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let catalog = try JSONDecoder().decode(SubscriptionCatalog.self, from: Data(output.utf8))
            guard configPath == path, catalogRevision == revision else { return }
            catalogNodes = catalog.nodes; catalogGroups = catalog.groups
            let profileText = readConfig()
            nodeRecords = Self.nodeRecords(subscription: catalog.nodes, profile: profileText, library: nodeLibrary.read())
            // The servers a raw error may name, for `PrivacyDisplay.redact`.
            KnownServers.set(nodeRecords.values.filter { $0.external == nil && !$0.isSubscription }.map(\.endpoint))
            groupDefinitions = Dictionary(StructuredConfig(profileText).groups.map { ($0.value.name, $0.value) }, uniquingKeysWith: { a, _ in a })
            scopeMissing = catalog.node_scope_missing ?? 0
            if state != .running || moduleStatus.isEmpty { moduleStatus = catalog.modules ?? [] }
            if state != .running { scriptStatus = catalog.scripts ?? ScriptProfile.entries(in: readConfig()); scriptingEnabled = catalog.scripting ?? ScriptProfile.enabled(in: readConfig()) }
            catalogLoadedAt = Date()
            if let fresh = catalog.subscriptions, state != .running { receiveSubscriptions(fresh) }
            if let problems = catalog.problems, state != .running { receiveProblems(problems) }
            for (reference, result) in Array(nodeTests) { recordMeasurement(result, for: reference, at: automaticMeasuredAt[reference] ?? .distantPast) }
            updateCatalogMeasurements()
            savePresentation(); scheduleAutomaticLatencyTests()
            catalogError = catalog.warnings.flatMap { $0.isEmpty ? nil : $0.joined(separator: "\n") }
            catalogProblems = catalog.problems ?? []
        } catch {
            if configPath == path, catalogRevision == revision { catalogError = error.localizedDescription; catalogProblems = [] }
        }
    }

    /// See `nodeRecords`. A subscription's node wins a name it shares with a local one.
    static func nodeRecords(subscription: [SubscriptionNode], profile: String, library: String) -> [String: NodeRecord] {
        var out: [String: NodeRecord] = [:]
        for node in subscription {
            let record = NodeRecord(subscription: node)
            if out[node.id] == nil { out[node.id] = record }
            if out[node.name] == nil { out[node.name] = record }
        }
        for line in ConfigText.lines(of: "Proxy", in: profile) {
            let name = line.split(separator: "=", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? line
            if out[name] == nil { out[name] = NodeRecord(line: line, id: "Proxy:" + name, section: "Proxy") }
        }
        for node in NodeLibrary.contents(of: library).nodes where out[node.name] == nil {
            var record = NodeRecord(line: node.line, id: "Library:" + node.name, section: "Proxy")
            record.inLibrary = true
            out[node.name] = record
        }
        return out
    }

    // MARK: subscriptions

    /// Downloads every subscription now (or the one named, `only`): through the running core,
    /// or with the catalog tool when the core is stopped (which refreshes all of them).
    func updateSubscriptions(only: String? = nil) async -> String? {
        guard !updatingSubscriptions else { return nil }
        updatingSubscriptions = true
        defer { updatingSubscriptions = false }
        if state == .running, let api {
            let path = configPath, generation = controlGeneration
            // The statuses are read again whether or not the update landed: a refused update
            // still has failures to show (VM 12-12: the old statuses stayed after an error).
            var failure: String?
            do { try await api.updateSubscriptions(name: only) } catch {
                // The core refuses a name it does not know (the list changed since the inspector
                // was drawn): said in the app's words, not the core's English.
                failure = only != nil && error.localizedDescription.hasPrefix("unknown subscription")
                    ? L("未找到此订阅，订阅列表已变化") : error.localizedDescription
            }
            if let fresh = try? await api.subscriptions(), acceptsControlReply(path: path, generation: generation) {
                receiveSubscriptions(fresh)
                _ = await refreshPolicies(api)
            }
            if let failure { return failure }
            await loadNodeCatalog(force: true)
            return nil
        }
        guard let binary = coreBinary else { return "找不到 Sluice 内核" }
        let (status, output) = await runDownloadTool(binary.path, ["catalog", configPath, "--refresh"])
        guard status == 0 else { return output.trimmingCharacters(in: .whitespacesAndNewlines) }
        await loadNodeCatalog(force: true)
        return nil
    }

    /// A template renamed a group the user has a local version of: the local version moves to
    /// the new name (with its references), so the change the user made keeps applying. Each
    /// profile and rename is tried once per launch; a failure is reported, not retried in a loop.
    func followTemplateRenames(_ fresh: [SubscriptionStatus]) {
        let renames = fresh.compactMap(\.template).flatMap { $0.renamedOverrides ?? [] }
        guard !renames.isEmpty else { return }
        let path = configPath
        let pending = renames.filter { templateRenamesTried.insert("\(path)|\($0.from)|\($0.to)").inserted }
        guard !pending.isEmpty else { return }
        Task { @MainActor in
            guard path == configPath, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
            var updated = text
            var moved: [TemplateInfo.RenamedOverride] = []
            for rename in pending {
                guard let next = PolicyChanges.followingTemplateRename(from: rename.from, to: rename.to, in: updated) else { continue }
                updated = next; moved.append(rename)
            }
            guard !moved.isEmpty else { return }
            // Events word `@source/group/name` references for people (`readableNodeReferences`).
            let names = moved.map { String(format: L("「%@」→「%@」"), $0.from, $0.to) }.joined(separator: L("，"))
            if let error = await saveConfig(updated, expected: text) {
                events.post(NoticeCatalog.templateRenameFailed(names, raw: error))
            } else {
                events.post(NoticeCatalog.templateRenamed(names))
            }
        }
    }

    func dismissSubscriptionNotice(_ notice: SubscriptionNotice) {
        subscriptionNotices.removeAll { $0 == notice }
    }

    /// Takes the latest status and announces node changes not seen before.
    /// The first sighting of a source only records its last change, so launching
    /// the app does not replay old notices.
    func receiveSubscriptions(_ fresh: [SubscriptionStatus]) {
        // A subscription deleted here stays gone while the core, still reloading, reports it.
        removedSubscriptions.formIntersection(fresh.map(\.group))
        // Which sources filter their nodes, from their lines (`SubscriptionStatus.filtered`).
        let filtered = SubscriptionSource.filtered(library: nodeLibrary.read(), profile: readConfig())
        let fresh = fresh.filter { !removedSubscriptions.contains($0.group) }
            .map { status in var status = status; status.filtered = filtered.contains(status.group); return status }
        // The running core fetched a subscription itself (its own schedule, the control API): the
        // catalog the pages list and word failures from is read again, as after an update asked
        // here. Without it the nodes page kept the first failure's words and the old nodes after
        // the source failed otherwise, and after it recovered (VM 12-17).
        if state == .running, catalogLoadedAt != nil, Self.catalogOutdated(by: fresh, was: subscriptions) {
            Task { await loadNodeCatalog(force: true) }
        }
        if subscriptions != fresh { subscriptions = fresh }
        followTemplateRenames(fresh)
        var seen = preferences.dictionary(forKey: "subscriptions.seenChanges.v1") as? [String: UInt64] ?? [:]
        let key = { (s: SubscriptionStatus) in "\(s.group)|\(s.url)" }
        var announced: [SubscriptionNotice] = []
        for status in fresh {
            guard let change = status.change else { continue }
            defer { seen[key(status)] = change.at }
            guard let last = seen[key(status)], change.at > last else { continue }
            var notice = SubscriptionNotice(source: status.group, change: change)
            if !change.added.isEmpty {
                let scope = (try? String(contentsOfFile: configPath, encoding: .utf8)).flatMap(NodeScope.read)
                notice.newNodesLeftOut = scope?.leavesOutNewNodes(of: status.group, catalog: catalogNodes) ?? false
            }
            announced.append(notice)
        }
        preferences.set(seen, forKey: "subscriptions.seenChanges.v1")
        if !announced.isEmpty {
            subscriptionNotices = (announced + subscriptionNotices).prefix(6).map { $0 }
            for notice in announced {
                events.post(NoticeCatalog.subscriptionUpdated(notice.source, summary: notice.summary, leftOut: notice.newNodesLeftOut))
            }
        }
        let counts = SkippedNode.reportCounts(fresh)
        if !counts.isEmpty { Task { await ReportCenter.shared.submitSubscriptionIssues(counts) } }
    }

    /// Whether a subscription was fetched again or failed otherwise since `old`: what the catalog
    /// holds of it (its nodes, the failure it words) is then out of date. A source new to the list
    /// counts; one that is gone does not (the profile changed, which reads the catalog itself).
    nonisolated static func catalogOutdated(by fresh: [SubscriptionStatus], was old: [SubscriptionStatus]) -> Bool {
        let before = Dictionary(old.map { ($0.group, $0) }, uniquingKeysWith: { a, _ in a })
        return fresh.contains { status in
            guard let was = before[status.group] else { return true }
            return was.lastFetch != status.lastFetch || was.lastError != status.lastError
        }
    }

    /// Replaces the generic first line of a check failure with one that fits the action,
    /// keeping the core's message as the detail.
    static func explain(_ error: String?, as headline: String) -> String? {
        guard let error else { return nil }
        if error.hasPrefix("配置已保存") { return error }
        let detail = error.split(separator: "\n", maxSplits: 1).dropFirst().first.map(String.init) ?? error
        return headline + "\n" + detail
    }

    static func isSubscriptionURL(_ url: String) -> Bool {
        ["http://", "https://", "file://"].contains { url.hasPrefix($0) }
    }
}


/// Reads a profile store's names and kinds off the main thread. `@unchecked Sendable`: it only
/// lists and reads files in the store's directory (`names`, `read`), never its active name or
/// defaults, so it does not race the main thread's writes to those.
struct ProfileReader: @unchecked Sendable {
    let store: ProfileStore
    func namesAndKinds() -> ([String], [String: ProfileKind])? {
        guard let names = try? store.names() else { return nil }
        return (names, Dictionary(uniqueKeysWithValues: names.map { ($0, ((try? store.read($0)).map(ProfileKind.of)) ?? .custom) }))
    }
}
