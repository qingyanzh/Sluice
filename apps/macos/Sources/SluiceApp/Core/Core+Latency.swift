import Combine
import AppKit
import Foundation
import SluiceMenuKit
import NetworkExtension
import ServiceManagement
import SwiftUI

// Choosing nodes and testing their latency, one group, one node or a batch.
extension Core {
    private func perform(_ what: String, _ body: @escaping (APIClient) async throws -> Void) {
        guard let api else { return }
        Task {
            do {
                try await body(api)
                lastActionError = nil
                _ = await refreshPolicies(api)
            } catch {
                fail(what, error)
            }
        }
    }

    func select(group: String, option: String) {
        guard state == .running, !reloading, !restarting, !updatingProxyChain,
              groups.contains(where: { $0.group == group && $0.isSelectable && $0.options.contains(where: { $0.name == option }) }) else { return }
        guard let api, let index = groups.firstIndex(where: { $0.group == group }) else { return }
        // Show the choice at once; the core confirms in the background and a
        // failure restores the previous selection.
        let previous = pendingSelections[group]?.previous ?? groups[index].selected
        let token = UUID()
        pendingSelections[group] = PendingSelection(option: option, previous: previous, token: token)
        if groups[index].selected != option { groups[index].selected = option }
        let path = configPath
        Task {
            do {
                try await api.select(group: group, option: option)
                guard pendingSelections[group]?.token == token else { return }
                pendingSelections[group] = nil
                if configPath == path { lastActionError = nil }
            } catch {
                guard pendingSelections[group]?.token == token else { return }
                pendingSelections[group] = nil
                guard configPath == path else { return }
                if let index = groups.firstIndex(where: { $0.group == group }), groups[index].selected == option {
                    groups[index].selected = previous
                }
                fail(L("切换到 \(option)"), error)
            }
            _ = await refreshPolicies(api)
        }
    }

    func test(group: String) {
        guard canTestNodes else {
            appendLog(level: "INFO", message: "配置正在更新，暂不测试策略组延迟")
            return
        }
        guard !testingGroups.contains(group) else { return }
        cancelAutomaticLatencyTests()
        // A foreground group test takes priority over queued automatic/batch work.
        // Already-running node probes finish before the new group request starts.
        cancelBatchNodeTest()
        cancelAutomaticLatencyTests()
        let path = configPath
        let liveAPI = state == .running ? api : nil
        let token = UUID()
        let current = policyGroups.first { $0.group == group }
        let options = current?.type == "relay" ? [group] : current?.options.map(\.name) ?? []
        let optionCount = options.count
        groupTestTokens[group] = token
        groupPendingOptions[group] = Set(options)
        groupTestCounts[group] = nil
        lastActionError = nil
        unfinishedGroupTests.remove(group)
        testingGroups.insert(group)
        let binary = coreBinary
        groupTestTasks[group] = Task.detached(priority: .userInitiated) { [self] in
            do {
                while true {
                    let readiness = await InteractiveMainActor.run {
                        (self.configPath == path && self.groupTestTokens[group] == token, self.canTestNodes, self.testingNodes.isEmpty)
                    }
                    guard readiness.0 else { return }
                    guard readiness.1 else { throw APIError(message: "配置正在更新，测试已中止，可重试") }
                    if readiness.2 { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                let receive: @Sendable (GroupTestEvent) async throws -> Void = { event in
                    let valid = await InteractiveMainActor.run {
                        guard self.configPath == path, self.groupTestTokens[group] == token else { return false }
                        if case .result(let option, let url, let count) = event { self.receiveGroupProgress(option, url: url, count: count, group: group) }
                        return true
                    }
                    if !valid { throw CancellationError() }
                }
                let result: GroupTestResult
                if let liveAPI { result = try await liveAPI.testGroupStream(group, optionCount: optionCount, receive: receive) }
                else {
                    guard let binary else { throw APIError(message: "找不到 Sluice 内核") }
                    result = try await GroupProbeStream.run(binary: binary, config: path, group: group, receive: receive)
                }
                await InteractiveMainActor.run {
                    guard self.configPath == path, self.groupTestTokens[group] == token else { return }
                    defer { self.finishGroupTest(group, token: token) }
                    self.latencyRevision += 1
                    // Options a progress frame has not published yet; never over a newer
                    // individual retest of an option already published.
                    for option in result.results where self.groupPendingOptions[group]?.contains(option.name) == true {
                        self.recordMeasurement(NodeTestResult(option, testURL: result.testURL), for: option.name)
                    }
                    self.updateGroups(self.groups.map { current in
                        current.updated(selected: current.group == result.tested ? result.selected : current.selected)
                    }, preferTestResults: true)
                    self.catalogGroups = self.catalogGroups.map { current in
                        current.updated(selected: current.group == result.tested ? result.selected : current.selected)
                    }
                    self.updateCatalogMeasurements()
                    self.lastActionError = nil
                }
            } catch {
                await InteractiveMainActor.run {
                    guard self.configPath == path, self.groupTestTokens[group] == token else { return }
                    if !(error is CancellationError) {
                        self.appendLog(level: "WARN", message: "测试 \(group) 未完成：\(error.localizedDescription)")
                        for name in self.groupPendingOptions[group] ?? [] {
                            self.recordMeasurement(NodeTestResult(node: name, outbound: nil, ok: false, connectMs: nil, latencyMs: nil,
                                                                  status: (error as? APIError)?.status, error: error.localizedDescription), for: name)
                        }
                        self.updateGroups(self.groups, preferTestResults: true)
                        self.updateCatalogMeasurements()
                        self.unfinishedGroupTests.insert(group)
                    }
                    self.finishGroupTest(group, token: token)
                }
            }
        }
    }

    private func finishGroupTest(_ group: String, token: UUID) {
        guard groupTestTokens[group] == token else { return }
        groupTestTasks.removeValue(forKey: group)
        testingGroups.remove(group); groupTestTokens.removeValue(forKey: group)
        groupPendingOptions.removeValue(forKey: group)
        groupTestCounts.removeValue(forKey: group)
    }

    private func receiveGroupProgress(_ option: GroupOption, url: String?, count: LatencyTestProgress?, group: String) {
        // The core's count, whether or not this option is one the app listed (a subnet group is
        // tested as a whole; the app's option list can be older than the running core's).
        if let count { groupTestCounts[group] = count }
        guard groupPendingOptions[group]?.contains(option.name) == true else { return }
        recordMeasurement(NodeTestResult(option, testURL: url), for: option.name)
        groupPendingOptions[group]?.remove(option.name)
        latencyRevision += 1
        updateGroups(groups, preferTestResults: true)
        updateCatalogMeasurements()
    }

    /// How far a running test of this group has come ("正在测试… 12/60"), as the core counts it;
    /// nil when the group is not being tested, before the first result, or for one option alone.
    func groupTestProgress(_ group: String) -> LatencyTestProgress? {
        guard testingGroups.contains(group), let count = groupTestCounts[group] else { return nil }
        return LatencyTestProgress.shown(done: count.done, total: count.total)
    }

    func isTesting(group: String, option: String) -> Bool {
        PolicyGroupContext.isTesting(group: group, option: option, testingGroups: testingGroups, pending: groupPendingOptions)
    }

    func isTesting(node: String) -> Bool {
        PolicyGroupContext.isTesting(node: node, groups: policyGroups, testingNodes: testingNodes,
                                     testingGroups: testingGroups, pending: groupPendingOptions)
    }

    func test(node: String) {
        cancelAutomaticLatencyTests()
        guard canTestNodes, !isTesting(node: node) else { return }
        let path = configPath
        let token = UUID()
        nodeTestTokens[node] = token
        let liveAPI = state == .running ? api : nil
        testingNodes.insert(node)
        let binary = coreBinary, probe = nodeProbe
        Task.detached(priority: .userInitiated) { [self] in
            do {
                let result: NodeTestResult
                // The core picks the URL (`Router::test_url`): the group's own URL, or for
                // DIRECT under the default one a site reachable without a proxy. Forcing
                // `directProbeURL` here would ignore a URL the user set on the group.
                let url: String? = nil
                if let liveAPI { result = try await liveAPI.test(node: node, url: url) }
                else {
                    guard let binary else { throw APIError(message: "找不到 Sluice 内核") }
                    result = try await probe(binary, path, node, url)
                }
                let entry = NodeResultEntry(node: node, token: token, path: path, result: result, warning: nil, date: Date())
                await InteractiveMainActor.run { self.queueNodeResult(entry) }
            } catch {
                let entry: NodeResultEntry
                if error is CancellationError {
                    entry = NodeResultEntry(node: node, token: token, path: path, result: nil, warning: nil, date: Date())
                } else {
                    entry = NodeResultEntry(node: node, token: token, path: path,
                        result: NodeTestResult(node: node, outbound: nil, ok: false, connectMs: nil, latencyMs: nil,
                                               status: (error as? APIError)?.status, error: Self.testFailure(error)),
                        warning: "测试 \(subscriptionNodeLabel(node)) 未完成：\(Self.testFailure(error))", date: Date())
                }
                await InteractiveMainActor.run { self.queueNodeResult(entry) }
            }
        }
    }

    /// Why a latency test did not finish, said plainly (nodes page): a timeout is
    /// "连接超时", not the system's generic "操作未完成"; other errors keep their own text.
    nonisolated static func testFailure(_ error: Error) -> String {
        if let url = error as? URLError, url.code == .timedOut { return L("连接超时") }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorTimedOut { return L("连接超时") }
        return error.localizedDescription
    }

    /// The core's state for the pages that show its readings and commands (nodes, policy), in
    /// the glossary's words: nil while it runs. `state` is the one judge;
    /// pages write this, they do not read `state` to word it themselves.
    var coreAbsence: String? {
        switch state {
        case .running: nil
        case .starting: L("正在启动 Sluice")
        case .stopped, .failed: L("Sluice 未运行")
        }
    }

    /// Why 测试延迟 cannot run now; nil when it can. A stopped core still tests (the core binary
    /// probes each node offline), so only starting, reloading and a missing core stop it.
    var testLatencyBlocked: String? {
        guard !canTestNodes else { return nil }
        if state == .running && (reloading || restarting) { return L("正在重载配置") }
        return coreAbsence ?? L("Sluice 未运行")
    }

    /// A latency command's title while it cannot run, with why: “测试延迟（正在启动内核）”, the same
    /// in the toolbar's help, a right-click menu and the main menu. `title`: its own title
    /// when it has one (“测试此来源的节点延迟”).
    func testLatencyTitle(_ title: String? = nil) -> String? {
        guard let reason = testLatencyBlocked else { return title }
        return String(format: L("%@（%@）"), title ?? L(AppCommand.testLatency.title), reason)
    }

    var canTestNodes: Bool { state != .starting && !reloading && !restarting && (state == .running || coreBinary != nil) }
    var policyGroups: [PolicyGroup] { groups.isEmpty ? catalogGroups : groups }
    var strategyGroups: [PolicyGroup] { policyGroups.filter { $0.type != "relay" } }
    var latencyLookup: PolicyLatencyLookup {
        PolicyLatencyLookup(groups: policyGroups, measurements: nodeLatencies, explicitTests: Set(nodeTests.keys))
    }
    var currentPolicyReference: String {
        switch mode {
        case "direct": "DIRECT"
        case "global": menuGlobalRoute.selected
        default: summary.finalPolicy
        }
    }
    var networkLatency: Int? { latencyLookup.latency(currentPolicyReference) }
    /// A node's reading (or a group's, by the node it uses now): `latencyLookup.latency`, the one
    /// lookup every page uses. Pass one `latencyLookup` for a whole table.
    func nodeLatency(_ name: String) -> Int? { latencyLookup.latency(name) }
    /// Shows a policy group selected on the policy page.
    func reveal(policyGroup name: String) {
        requestedPolicyGroup = name
        requestedPane = .policy
    }
    /// Shows a rule set selected on the rule sets page.
    func reveal(ruleSet id: String) {
        requestedRuleSet = id
        requestedPane = .ruleSets
    }
    var currentOutboundReference: String { latencyLookup.leaf(currentPolicyReference) ?? currentPolicyReference }

    func savePresentation() {
        if presentations.count >= 16, presentations[configPath] == nil { presentations.removeValue(forKey: presentations.keys.sorted().first!) }
        presentations[configPath] = Presentation(groups: groups, catalogGroups: catalogGroups, nodes: catalogNodes,
            latencies: nodeLatencies, tests: nodeTests, measuredAt: automaticMeasuredAt, subscriptions: subscriptions, global: globalRoute, mode: mode)
    }

    func enableAutomaticLatencyTesting() {
        guard !automaticLatencyEnabled else { return }
        automaticLatencyEnabled = true
        Task { await loadNodeCatalog(); scheduleAutomaticLatencyTests() }
    }

    func cancelAutomaticLatencyTests() {
        automaticLatencyGeneration = UUID()
        automaticLatencyTask?.cancel(); automaticLatencyTask = nil
        for name in automaticTestingNames { automaticMeasuredAt.removeValue(forKey: name) }
        testingNodes.subtract(automaticTestingNames); automaticTestingNames = []
        automaticLatencyTotal = 0; automaticLatencyRemaining = 0; automaticLatencyUserStarted = false
    }

    /// `userStarted`: the person asked (测试全部); its nodes show as testing and hold the test
    /// buttons. A periodic run in the background tests quietly: its nodes stay out of
    /// `testingNodes`, which the toolbar, status bar and menus read as "a test you started is
    /// running" (failed nodes are retried every minute with 10 s timeouts, so a page with a few
    /// unreachable nodes read "正在测试延迟" and kept the test button disabled almost always).
    func scheduleAutomaticLatencyTests(force: Bool = false, userStarted: Bool = false) {
        guard automaticLatencyEnabled, automaticLatencyTask == nil, canTestNodes, !takeoverBusy, testingGroups.isEmpty, testingNodes.isEmpty else { return }
        let path = configPath
        let preferred = [currentPolicyReference]
        let names = MenuPolicyPresentation.testCandidates(groups: policyGroups, nodes: catalogNodes, preferred: preferred).filter {
            force || Date().timeIntervalSince(automaticMeasuredAt[$0] ?? .distantPast) >= (nodeLatencies[$0] == -1 ? 60 : Self.automaticRetestInterval)
        }
        guard !names.isEmpty else { return }
        let liveAPI = state == .running ? api : nil
        let binary = coreBinary, probe = nodeProbe
        let urls = MenuPolicyPresentation.probeURLs(groups: policyGroups)
        automaticLatencyTotal = names.count; automaticLatencyRemaining = names.count
        automaticLatencyUserStarted = userStarted
        let generation = UUID()
        automaticLatencyGeneration = generation
        automaticLatencyTask = Task {
            defer {
                if automaticLatencyGeneration == generation {
                    for name in automaticTestingNames { automaticMeasuredAt.removeValue(forKey: name) }
                    testingNodes.subtract(automaticTestingNames); automaticTestingNames = []; automaticLatencyTask = nil
                    automaticLatencyRemaining = 0; automaticLatencyTotal = 0; automaticLatencyUserStarted = false
                }
            }
            for start in stride(from: 0, to: names.count, by: 4) {
                guard !Task.isCancelled, configPath == path, canTestNodes, !takeoverBusy else { return }
                let batch = Array(names[start..<min(start + 4, names.count)])
                for name in batch {
                    if userStarted { testingNodes.insert(name) }
                    automaticTestingNames.insert(name); automaticMeasuredAt[name] = Date()
                }
                let results = await withTaskGroup(of: (String, NodeTestResult).self, returning: [(String, NodeTestResult)].self) { tasks in
                    for name in batch {
                        tasks.addTask {
                            do {
                                let result: NodeTestResult
                                if let liveAPI { result = try await liveAPI.test(node: name, url: urls[name], source: userStarted ? .manual : .background) }
                                else if let binary { result = try await probe(binary, path, name, urls[name]) }
                                else { throw APIError(message: "找不到内核") }
                                return (name, result)
                            } catch {
                                return (name, NodeTestResult(node: name, outbound: nil, ok: false, connectMs: nil, latencyMs: nil, status: nil, error: error.localizedDescription))
                            }
                        }
                    }
                    var result: [(String, NodeTestResult)] = []
                    for await value in tasks { result.append(value) }
                    return result
                }
                guard !Task.isCancelled, configPath == path, automaticLatencyGeneration == generation, !takeoverBusy else { return }
                for (name, result) in results { testingNodes.remove(name); automaticTestingNames.remove(name); recordMeasurement(result, for: name) }
                automaticLatencyRemaining = max(0, automaticLatencyRemaining - batch.count)
                latencyRevision += 1
                updateGroups(groups, preferTestResults: true); updateCatalogMeasurements(); savePresentation()
            }
        }
    }

    func recordMeasurement(_ result: NodeTestResult, for reference: String, at date: Date = Date()) {
        nodeTests[reference] = result
        automaticMeasuredAt[reference] = date
        nodeLatencies[reference] = result.shownLatency
    }

    func measuredOption(_ option: GroupOption) -> GroupOption {
        let error: String?
        if let measurement = nodeTests[option.name] { error = measurement.error }
        else { error = option.error }
        let test = nodeTests[option.name]
        return GroupOption(name: option.name, latencyMs: nodeLatencies[option.name] ?? option.latencyMs, error: error,
                           connectMs: test?.connectMs.map { Int(clamping: $0) } ?? option.connectMs,
                           firstResponseMs: test?.firstResponseMs ?? option.firstResponseMs,
                           rttUnavailable: test.map(\.rttUnavailable) ?? option.rttUnavailable)
    }

    func updateCatalogMeasurements() {
        let next = catalogGroups.map { group in
            group.updated(options: group.options.map(measuredOption))
        }
        // Assigning an equal value still notifies every observer.
        if catalogGroups != next { catalogGroups = next }
    }

    nonisolated static func probe(binary: URL, config: String, node: String, url: String? = nil) async throws -> NodeTestResult {
        let args = ["probe", config, node] + (url.map { [$0] } ?? [])
        let (status, output) = await runTool(binary.path, args)
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return try JSONDecoder().decode(NodeTestResult.self, from: Data(output.utf8))
    }

    var testingGlobalNodes: Bool { !batchPendingNodes.isEmpty }
    func isGlobalNodeTesting(_ name: String) -> Bool { batchPendingNodes.contains(name) || isTesting(node: name) }

    func cancelBatchNodeTest() {
        batchQueue = []
        batchPendingNodes = []
        batchTotal = 0
        batchTestUnfinished = false
    }

    /// Another profile, or a test that was carried out: nothing is left to try again.
    func forgetUnfinishedTests() {
        unfinishedGroupTests = []
        batchTestUnfinished = false
    }

    /// How far a test the person started has come ("正在测试 9/24"): a batch of nodes, or 测试全部
    /// (the automatic run started by hand); nil when none is running or it is one node alone.
    var nodeTestProgress: (done: Int, total: Int)? {
        if let batch = batchTestProgress { return (batch.done, batch.total) }
        if automaticLatencyUserStarted, automaticLatencyTotal > 1 { return (automaticLatencyTotal - automaticLatencyRemaining, automaticLatencyTotal) }
        return nil
    }

    /// How far a batch of nodes has come (the global exit's test in the status menu, a multi-node
    /// selection): nil when no batch of more than one node runs.
    var batchTestProgress: LatencyTestProgress? {
        batchPendingNodes.isEmpty ? nil : LatencyTestProgress.shown(done: batchTotal - batchPendingNodes.count, total: batchTotal)
    }

    /// A test of several nodes the person started and can stop (the nodes page's 停止测试).
    var canStopNodeTests: Bool { !batchPendingNodes.isEmpty || (automaticLatencyUserStarted && automaticLatencyTask != nil) }

    /// Stops what the person started: nothing more starts; results of tests already under way
    /// still arrive (each node's test is one request, not cut off half way).
    func stopNodeTests() {
        cancelBatchNodeTest()
        if automaticLatencyUserStarted { cancelAutomaticLatencyTests() }
    }

    /// How often the app tests every node again in the background (`scheduleAutomaticLatencyTests`;
    /// a node that failed is tried again after a minute). The nodes page's conclusion names it.
    nonisolated static let automaticRetestInterval: TimeInterval = 300

    /// At most this many node tests run at once; a batch starts the next one as each finishes.
    static let concurrentNodeTests = 16

    func testNodes(_ names: [String]) {
        guard canTestNodes, testingGroups.isEmpty, batchQueue.isEmpty, batchPendingNodes.isEmpty else { return }
        cancelAutomaticLatencyTests()
        var seen = Set<String>()
        let names = names.filter { seen.insert($0).inserted }
        batchPath = configPath
        batchQueue = names.reversed()
        batchPendingNodes = Set(names)
        batchTotal = names.count
        batchAnswered = false
        batchTestUnfinished = false
        startQueuedNodeTests()
    }

    /// Starts queued batch tests up to the concurrency limit. Called when a batch starts and
    /// whenever results are applied, so nothing polls for a free slot.
    private func startQueuedNodeTests() {
        guard !batchQueue.isEmpty else { return }
        guard configPath == batchPath, canTestNodes else {
            // The batch no longer applies (another profile, core restarting): drop what has not started.
            batchQueue = []
            batchPendingNodes.formIntersection(testingNodes)
            return
        }
        while testingNodes.count < Self.concurrentNodeTests, let name = batchQueue.popLast() {
            test(node: name)
            if !testingNodes.contains(name) { batchPendingNodes.remove(name) }
        }
    }

    struct NodeResultEntry {
        let node: String
        let token: UUID
        let path: String
        /// Nil when the test was cancelled: the node only stops being shown as testing.
        let result: NodeTestResult?
        let warning: String?
        let date: Date
    }

    /// Queues a finished test. Each published change redraws every view observing `Core`,
    /// so results arriving together (a batch finishes up to 16 at a time) are applied in one
    /// pass rather than several writes and a full group recomputation per node.
    func queueNodeResult(_ entry: NodeResultEntry) {
        pendingNodeResults.append(entry)
        guard nodeResultFlush == nil else { return }
        nodeResultFlush = Task.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            await InteractiveMainActor.run { self?.flushNodeResults() }
        }
    }

    func flushNodeResults() {
        nodeResultFlush = nil
        let entries = pendingNodeResults.filter { configPath == $0.path && nodeTestTokens[$0.node] == $0.token }
        pendingNodeResults = []
        guard !entries.isEmpty else { return }
        var tests = nodeTests, measuredAt = automaticMeasuredAt, latencies = nodeLatencies
        var measured = false, succeeded = false
        for entry in entries {
            if let warning = entry.warning { appendLog(level: "WARN", message: warning) }
            guard let result = entry.result else { continue }
            measured = true
            if entry.warning == nil { succeeded = true }
            tests[entry.node] = result
            measuredAt[entry.node] = entry.date
            latencies[entry.node] = result.shownLatency
        }
        if measured {
            latencyRevision += 1
            if nodeTests != tests { nodeTests = tests }
            automaticMeasuredAt = measuredAt
            if nodeLatencies != latencies { nodeLatencies = latencies }
            updateGroups(groups, preferTestResults: true)
            updateCatalogMeasurements()
        }
        if succeeded {
            lastActionError = nil
            forgetUnfinishedTests()
        }
        let batch = entries.filter { batchPendingNodes.contains($0.node) }
        if batch.contains(where: { $0.result != nil && $0.warning == nil }) { batchAnswered = true }
        var testing = testingNodes, pending = batchPendingNodes
        for entry in entries {
            nodeTestTokens.removeValue(forKey: entry.node)
            testing.remove(entry.node); pending.remove(entry.node)
        }
        testingNodes = testing
        if batchPendingNodes != pending { batchPendingNodes = pending }
        startQueuedNodeTests()
        if batchPendingNodes.isEmpty, !batchAnswered, batch.contains(where: { $0.warning != nil }) { batchTestUnfinished = true }
    }
}
