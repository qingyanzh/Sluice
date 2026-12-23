import Combine
import AppKit
import Foundation
import NetworkExtension
import ServiceManagement
import SwiftUI

// What the app reads from the running core: stats, traffic, events, connections, policies.
extension Core {
    func setEventsConnected(_ connected: Bool) {
        guard rateSource.connected != connected else { return }
        rateSource.setConnected(connected)
        eventsConnected = connected
        // The poll loop waits longer while events flow; it takes over again at once.
        if !connected { pollNap?.cancel() }
        // Never derive a rate across a source handoff or a core counter reset.
        pollHistory = TrafficHistory()
        if connected {
            trafficPollTask?.cancel()
            trafficPollTask = nil
        }
    }

    private func sampleTraffic(_ api: APIClient) async {
        guard let lease = rateSource.lease(for: .poll) else { return }
        let generation = monitoringID
        let task = Task { try await api.traffic() }
        trafficPollTask = task
        defer { if rateSource.accepts(lease) { trafficPollTask = nil } }
        guard let now = try? await task.value, !Task.isCancelled,
              monitoringID == generation, rateSource.accepts(lease) else { return }
        let time = Date()
        let reset = traffic.map { now.up < $0.up || now.down < $0.down } ?? false
        pollHistory.record(now, at: time)
        if reset {
            rateHistory = []; statsHistory = []; policyRateHistory = []
            displayedRates = DisplayedRates()
        }
        if let sample = pollHistory.samples.last, sample.time == time {
            recordRates(up: sample.up, down: sample.down, traffic: now, at: time)
            statsHistory = pollHistory.samples
        }
        traffic = now
    }

    /// All live rates, counts and histories pass through the selected source.
    func recordRates(up: Double, down: Double, traffic: Traffic, at time: Date,
                             statsSample: TrafficStatsSample? = nil) {
        self.traffic = traffic
        readStatsWithFirstTraffic(traffic)
        displayedRates.update(up: up, down: down)
        rateHistory.append(TrafficRatePoint(time: time, up: up, down: down))
        rateHistory = Array(rateHistory.suffix(60))
        statsHistory.append(TrafficRatePoint(time: time, up: up, down: down))
        statsHistory = Array(statsHistory.filter { time.timeIntervalSince($0.time) < 600 }.suffix(600))
        if let statsSample {
            policyRateHistory = Array((policyRateHistory.filter { $0.timeMs < statsSample.timeMs } + [statsSample]).suffix(600))
        }
        if let stats {
            self.stats = TrafficStats(up: traffic.up, down: traffic.down, active: traffic.active,
                                      policies: stats.policies, nodes: stats.nodes, apps: stats.apps, history: policyRateHistory,
                                      quality: stats.quality, qualityTotal: stats.qualityTotal, run: stats.run)
        }
    }

    /// The totals come every second, the apps and the connections' quality with the poll every five:
    /// after a poll that found nothing the page wrote a rate and a total beside “暂无流量”. The first
    /// traffic is read at once; from then on both only grow.
    private func readStatsWithFirstTraffic(_ traffic: Traffic) {
        let total = ByteCount.adding(traffic.up, traffic.down)
        defer { if total == 0 { statsBeforeTraffic = true } }
        guard statsBeforeTraffic, total > 0 else { return }
        statsBeforeTraffic = false
        statsDue = true
        pollNap?.cancel()
    }

    /// `live` with the core's own samples for the seconds it lacks, oldest first.
    nonisolated static func filled(_ live: [TrafficStatsSample], from core: [TrafficStatsSample]) -> [TrafficStatsSample] {
        let have = Set(live.map(\.timeMs))
        let missing = core.filter { !have.contains($0.timeMs) }
        guard !missing.isEmpty else { return live }
        return Array((live + missing).sorted { $0.timeMs < $1.timeMs }.suffix(600))
    }

    func sampleStats(_ api: APIClient) async {
        guard !statsFallback else { return }
        let generation = monitoringID
        // Stats polls supply policy/node totals. They must never rewind live
        // counters or overwrite the history assembled from accepted traffic ticks.
        let lease = rateSource.lease(for: .poll)
        do {
            let fresh = try await api.stats()
            guard !Task.isCancelled, monitoringID == generation else { return }
            statsFallback = fresh == nil
            if let fresh {
                if let lease, rateSource.accepts(lease) {
                    // The core's raw policy history is authoritative while polling.
                    // A response crossing either handoff can supply metadata only.
                    policyRateHistory = Array(fresh.history.suffix(600))
                } else {
                    // Ticks stop while no window shows: the core kept those seconds, so the chart
                    // has them when the page is back. Only seconds no tick brought are added.
                    policyRateHistory = Self.filled(policyRateHistory, from: fresh.history)
                }
                stats = TrafficStats(up: traffic?.up ?? 0, down: traffic?.down ?? 0,
                                     active: traffic?.active ?? 0,
                                     policies: fresh.policies, nodes: fresh.nodes, apps: fresh.apps, history: policyRateHistory,
                                     quality: fresh.quality, qualityTotal: fresh.qualityTotal, run: fresh.run)
                var ledger = subscriptionTraffic
                ledger.record(nodes: fresh.nodes, run: subscriptionTrafficRun)
                if ledger != subscriptionTraffic { subscriptionTraffic = ledger; saveSubscriptionTraffic() }
            }
        } catch {
            // The next poll tries again; a core that stopped answering is reported by the status poll.
        }
    }

    private func refreshConnections(_ api: APIClient) async {
        guard usesConnectionAPI else { return }
        let generation = monitoringID
        let refreshID = UUID()
        connectionsRefreshID = refreshID
        do {
            let fresh = try await api.connections()
            guard !Task.isCancelled, state == .running, monitoringID == generation,
                  connectionsRefreshID == refreshID else { return }
            if let fresh {
                let next = Self.mergedConnections(old: connections, fresh: fresh.filter { !clearedConnectionIDs.contains($0.id) }, limit: maxLines)
                if connections != next { connections = next }
            } else {
                usesConnectionAPI = false
                connections = logs.compactMap { connection(from: $0) }
            }
            if !connectionsLoaded { connectionsLoaded = true }
        } catch { /* Preserve the last good snapshot on a transient failure. */ }
    }

    func refreshActiveConnections(_ api: APIClient) async {
        let generation = monitoringID
        let refreshID = UUID()
        activeRefreshID = refreshID
        activeSnapshotChanges = []
        activeRefreshInFlight = true
        defer {
            if activeRefreshID == refreshID {
                activeRefreshInFlight = false
                activeSnapshotChanges = []
            }
        }
        do {
            let fresh = try await api.activeConnections()
            guard !Task.isCancelled, state == .running, monitoringID == generation,
                  activeRefreshID == refreshID else { return }
            let merged = ActiveConnection.reconcile(fresh, current: activeConnections, changedIDs: activeSnapshotChanges)
            activeConnectionsAt = Date()
            if activeConnections != merged { activeConnections = merged }
            if !activeConnectionsLoaded { activeConnectionsLoaded = true }
            let now = Date()
            if connectionRatesSampleAt.map({ now.timeIntervalSince($0) >= 0.75 }) ?? true {
                displayedConnectionRates = Dictionary(uniqueKeysWithValues: merged.map { connection in
                    var rates = displayedConnectionRates[connection.id] ?? DisplayedRates()
                    rates.update(up: Double(connection.rateUp), down: Double(connection.rateDown))
                    return (connection.id, rates)
                })
                connectionRatesSampleAt = now
            }
        } catch {
            // The next poll tries again.
        }
    }

    /// Reads the core's current problems into the event list.
    func refreshProblems(_ api: APIClient) async {
        let path = configPath, generation = controlGeneration
        guard let problems = try? await api.problems(), acceptsControlReply(path: path, generation: generation) else { return }
        receiveProblems(problems)
    }

    /// The core's problems now: kept for pages that show one beside its subject, and synced
    /// into the event list.
    func receiveProblems(_ problems: [CoreProblem]) {
        if coreProblems != problems { coreProblems = problems }
        events.sync(problems: problems)
    }

    /// Why the node catalog could not be read, for the nodes and policy pages (their empty view and
    /// status line): the catalog read's own problem for the subscription its warning names, as the
    /// core classified it (“订阅「机场 Alpha」的服务器无法连接”). Not the running core's problems:
    /// another source and another moment. Without such a problem (no core binary, the page's own
    /// read, an unclassified warning) the warning is explained as it is (test VM).
    func catalogFailureText(_ failure: String) -> String { catalogFailureNotice(failure).title }

    /// The same, as a notice: its `code` says whether the failure was classified at all
    /// (`.failed` is the generic one), so a page never compares the wording.
    func catalogFailureNotice(_ failure: String) -> AppNotice {
        catalogProblem(failure).map { NoticeCatalog.notice(for: $0) } ?? NoticeCatalog.explain(failure)
    }

    /// The catalog read's classified problem for the subscription a warning names.
    private func catalogProblem(_ failure: String) -> CoreProblem? {
        catalogProblems.first { problem in
            guard let subject = problem.subject, ["subscription", "template"].contains(subject.kind),
                  problem.code.hasPrefix("fetch.") || problem.code.hasPrefix("file.") else { return false }
            return failure.split(separator: "\n").contains { $0.hasPrefix(subject.name + ": ") }
        }
    }

    /// What is wrong with a subscription (or template) by name, worded by the catalog.
    func problem(forSubscription name: String) -> AppNotice? {
        subscriptionProblem(name).map(NoticeCatalog.notice(for:))
    }

    /// The running core's problem for a subscription (or template), a download's first.
    private func subscriptionProblem(_ name: String) -> CoreProblem? {
        let mine = coreProblems.filter { ["subscription", "template"].contains($0.subject?.kind) && $0.subject?.name == name }
        return mine.first { $0.code.hasPrefix("fetch.") || $0.code.hasPrefix("file.") } ?? mine.first
    }

    /// Why a subscription's last update failed, worded once for every page: the
    /// core's classified problem for it, else the catalog's reading of the raw error. Nil when its
    /// last update did not fail. The subscription card, the status menu, the nodes page's row and
    /// inspector and the policy group that lost its nodes all read it.
    func subscriptionFailure(_ name: String) -> AppNotice? {
        guard let raw = subscriptions.first(where: { $0.group == name })?.lastError else { return nil }
        return problem(forSubscription: name) ?? catalogFailureNotice(raw)
    }

    /// The same failure as its cause in a few words, without naming the subscription (the
    /// caller already does: “订阅“A”更新失败：连接超时”), for a row, a help line or a group's
    /// detail; the raw error stays in the detail. The core's classification first
    /// (`NoticeCatalog.cause`), else the catalog's reading of the raw text (`shortReason`).
    func subscriptionFailureReason(_ name: String) -> String? {
        guard let raw = subscriptions.first(where: { $0.group == name })?.lastError else { return nil }
        return (subscriptionProblem(name) ?? catalogProblem(raw)).flatMap(NoticeCatalog.cause) ?? NoticeCatalog.shortReason(raw)
    }

    /// The subscriptions people see: a Sluice template (`sluice:`) is rules, not a subscription.
    var realSubscriptions: [SubscriptionStatus] { subscriptions.filter { !$0.isTemplate } }

    /// A reference into a template (`@<template>/group/香港`, `@<template>/node`): the template's
    /// own groups and nodes, never listed as the profile's (⌘K offered “Sluice 模板 /
    /// 香港 · 策略组” as a node and the status menu showed two groups named AI).
    func isTemplateReference(_ name: String) -> Bool {
        Self.isTemplateReference(name, templates: Set(subscriptions.filter(\.isTemplate).map(\.group)))
    }
    static func isTemplateReference(_ name: String, templates: Set<String>) -> Bool {
        PolicyOrganization.importedSource(of: name).map(templates.contains) ?? false
    }

    /// The selectable groups people choose from (⌘K, the status menu): `strategyGroups` without a
    /// template's groups that nothing of the profile's own reaches. A template group the profile
    /// routes through (an option of its own groups, directly or through another) stays, and so do
    /// every group's options: hiding them would take real choices away (smart profiles).
    var realStrategyGroups: [PolicyGroup] {
        Self.reachable(strategyGroups, templates: Set(subscriptions.filter(\.isTemplate).map(\.group)))
    }
    static func reachable(_ groups: [PolicyGroup], templates: Set<String>) -> [PolicyGroup] {
        guard !templates.isEmpty else { return groups }
        let byName = Dictionary(groups.map { ($0.group, $0) }, uniquingKeysWith: { a, _ in a })
        var reached = Set(groups.map(\.group).filter { !isTemplateReference($0, templates: templates) })
        var queue = Array(reached)
        while let name = queue.popLast() {
            for option in byName[name]?.options ?? [] where byName[option.name] != nil && reached.insert(option.name).inserted {
                queue.append(option.name)
            }
        }
        return groups.filter { reached.contains($0.group) }
    }

    private func followEvents(_ api: APIClient) async {
        var backoff: Double = 1
        let generation = monitoringID
        while !Task.isCancelled, monitoringID == generation,
              MonitoringPolicy.shouldFollowEvents(state: state, windowVisible: windowVisible) {
            let started = Date()
            do {
                try await api.events {
                    try Task.checkCancellation()
                    guard self.monitoringID == generation,
                          MonitoringPolicy.shouldFollowEvents(state: self.state, windowVisible: self.windowVisible) else { throw CancellationError() }
                    self.setEventsConnected(true)
                    // Reconcile events missed during a disconnect before consuming new frames.
                    await self.refreshConnections(api)
                    await self.refreshActiveConnections(api)
                    await self.refreshScriptNotifications(api)
                    await self.refreshProblems(api)
                    await self.refreshRouting(api)
                } receive: { frame in
                    guard self.monitoringID == generation,
                          MonitoringPolicy.shouldFollowEvents(state: self.state, windowVisible: self.windowVisible) else { throw CancellationError() }
                    try await self.receiveEvent(frame, api: api)
                }
            } catch {
                guard !Task.isCancelled, monitoringID == generation else { return }
                setEventsConnected(false)
                eventRefreshTask?.cancel()
                eventRefreshTask = nil
                requestsDirty = true
            }
            if Date().timeIntervalSince(started) > 30 { backoff = 1 }
            do { try await Task.sleep(for: .seconds(backoff)) } catch { return }
            backoff = min(backoff * 2, 30)
        }
    }

    private func receiveEvent(_ frame: SSEFrame, api: APIClient) async throws {
        try Task.checkCancellation()
        let data = Data(frame.data.utf8)
        let decoder = JSONDecoder()
        switch frame.event {
        case "connectivity":
            if let event = try? decoder.decode(CoreConnectivityEvent.self, from: data) { receiveCoreNetworkEvent(event) }
            await refreshCoreNetwork(api)
        case "notification":
            if let note = try ScriptNotification.decode(frame) { receiveScriptNotification(note) }
        case "script_updated":
            let value = try decoder.decode([String: String].self, from: data)
            events.post(NoticeCatalog.scriptUpdated(value["name"] ?? ""))
            Task { await refreshScripts() }
        case "traffic":
            guard rateSource.source == .events else { return }
            let event = try decoder.decode(TrafficEvent.self, from: data)
            guard lastEventTimeMs.map({ event.timeMs > $0 }) ?? true else { return }
            lastEventTimeMs = event.timeMs
            let time = Date(timeIntervalSince1970: Double(event.timeMs) / 1000)
            recordRates(up: Double(event.up), down: Double(event.down),
                        traffic: Traffic(up: event.totalUp, down: event.totalDown, active: event.active),
                        at: time, statsSample: TrafficStatsSample(timeMs: event.timeMs, up: event.up,
                                                                down: event.down, policies: event.policies, nodes: event.nodes))
            if !recentRateObservers.isEmpty, connections.contains(where: { $0.endMs == nil && Outbound.leaves($0.outbound) }) {
                requestsDirty = true
            }
            refreshEventSnapshots(api)
        case "conn_open":
            let connection = try decoder.decode(ActiveConnection.self, from: data)
            if activeRefreshInFlight { activeSnapshotChanges.insert(connection.id) }
            activeConnections = ActiveConnection.placing(connection, in: activeConnections)
            requestsDirty = true
        case "conn_close":
            let connection = try decoder.decode(ActiveConnection.self, from: data)
            // Its final byte totals: the exit flow counts the bytes it moved after it was last
            // seen open, and those of a connection that opened and closed between two looks.
            closedConnections.append(connection)
            if closedConnections.count > 2_000 { closedConnections.removeFirst(closedConnections.count - 2_000) }
            if activeRefreshInFlight { activeSnapshotChanges.insert(connection.id) }
            if let at = activeConnections.firstIndex(where: { $0.id == connection.id }) { activeConnections.remove(at: at) }
            displayedConnectionRates.removeValue(forKey: connection.id)
            requestsDirty = true
        case "guard":
            Task { await refreshGuardStatus() }
        case "takeover":
            receiveRouteTakeover(data)
        case "problems":
            receiveProblems(try decoder.decode([CoreProblem].self, from: data))
        case "policies":
            guard policyEventTask == nil else { return }
            let generation = monitoringID
            policyEventTask = Task {
                defer { if monitoringID == generation { policyEventTask = nil } }
                await refreshRouting(api)
            }
        case "log":
            let log = try decoder.decode(LogEvent.self, from: data)
            let time = Self.clock.string(from: Date(timeIntervalSince1970: Double(log.timeMs) / 1000))
            let line = appendLog(time: time, level: log.level, message: log.message, coalesce: log.level != "ERROR")
            // Routing decisions include rejected requests, which have no active event.
            // A log event invalidates the recent snapshot as well.
            requestsDirty = true
            if !usesConnectionAPI, let connection = connection(from: line) {
                connections.append(connection)
                if connections.count > maxLines { connections.removeFirst(connections.count - maxLines) }
            }
        default: break
        }
    }

    /// SSE carries counters at open/close only. While the activity tab is visible,
    /// fetch its rates after traffic events. Coalesce snapshot requests so a slow
    /// endpoint never blocks delivery of logs or connection events.
    private func refreshEventSnapshots(_ api: APIClient) {
        guard eventRefreshTask == nil, windowVisible, state == .running else { return }
        let generation = monitoringID
        let refreshRequests = requestsDirty
        requestsDirty = false
        eventRefreshTask = Task {
            defer { if monitoringID == generation { eventRefreshTask = nil } }
            if observingActiveConnections { await refreshActiveConnections(api) }
            if refreshRequests { await refreshConnections(api) }
        }
    }

    func observeRecentRates(_ observing: Bool, source: String) {
        if observing { recentRateObservers.insert(source) } else { recentRateObservers.remove(source) }
    }

    func observeActiveConnections(_ observing: Bool, source: String = "main") {
        if observing { activeConnectionObservers.insert(source) }
        else { activeConnectionObservers.remove(source) }
        if observing, windowVisible, state == .running, let api {
            Task { await refreshActiveConnections(api) }
        }
    }

    /// The status menu's connections and totals. With no window on screen the event stream is
    /// closed and nothing else reads them, so the menu listed what was open when the last window
    /// was. At most every `menuReadingAge` seconds.
    /// `then` runs once new readings are in; false: none were taken, and it does not run.
    @discardableResult
    func refreshForMenu(then done: (@MainActor () -> Void)? = nil) -> Bool {
        guard state == .running, !(windowVisible && eventsConnected && observingActiveConnections), let api,
              Date().timeIntervalSince(menuReadAt) >= Self.menuReadingAge - 0.5 else { return false }
        menuReadAt = Date()
        Task {
            await refreshActiveConnections(api)
            await sampleStats(api)
            done?()
        }
        return true
    }
    nonisolated static let menuReadingAge: TimeInterval = 6

    func setWindowVisible(_ visible: Bool, source: String = "main") {
        if visible { visibleWindows.insert(source) } else { visibleWindows.remove(source) }
        let anyVisible = !visibleWindows.isEmpty
        guard windowVisible != anyVisible else { return }
        windowVisible = anyVisible
        if !anyVisible {
            eventTask?.cancel()
            eventTask = nil
            eventRefreshTask?.cancel()
            eventRefreshTask = nil
            trafficPollTask?.cancel()
            setEventsConnected(false)
        }
    }

    func poll() async {
        guard MonitoringPolicy.shouldPoll(state: state) else { return }
        let generation = UUID()
        monitoringID = generation
        var tick = 0
        var lastStatsPoll = Date.distantPast
        usesConnectionAPI = true
        clearedConnectionIDs = []
        defer {
            if monitoringID == generation {
                eventTask?.cancel()
                eventTask = nil
                eventRefreshTask?.cancel()
                eventRefreshTask = nil
                setEventsConnected(false)
            }
        }
        while !Task.isCancelled, MonitoringPolicy.shouldPoll(state: state) {
            if let pid = rootPID {
                if !eventsConnected { await followLog() }
                guard monitoringID == generation, rootPID == pid else { return }
                if !Core.alive(pid) {
                    await followLog(flush: true)
                    guard rootPID == pid else { return }
                    exited(code: stopping ? 0 : 1, statusKnown: stopping)
                    return
                }
            }
            // An attached core (no process of ours to watch) is gone when its API stops answering:
            // three missed reads in a row end it as an owned core's exit does, so nothing reads
            // “运行中” or records failed tests against nodes afterwards.
            if attachment != nil, let api, state == .running, tick % 2 == 0 {
                if (try? await api.status()) == nil { attachedMisses += 1 } else { attachedMisses = 0 }
                guard monitoringID == generation else { return }
                if attachedMisses >= 3 {
                    attachedMisses = 0
                    exited(code: 1, statusKnown: false)
                    return
                }
            }
            // Keep network recovery working while all windows and the event stream are closed.
            if let api, state == .running, tick % 2 == 0 {
                await refreshCoreNetwork(api)
            }
            let maintenanceDue = MonitoringPolicy.maintenanceDue(windowVisible: windowVisible, tick: tick)
            if let api, state == .starting, let status = try? await api.status(),
               !Task.isCancelled, state == .starting, status.ready != false {
                let ownedPID = process?.processIdentifier ?? rootPID
                if networkExtensionActive || attachment != nil || ownedPID == status.pid {
                    runningSummary?.enhancedMode = status.enhancedMode
                    await restoreRoutingPreferences(api)
                    guard !Task.isCancelled, state == .starting else { return }
                    state = .running
                    if privileged { withdrawHeldKillSwitch() }
                    let listening = runningSummary ?? summary
                    events.post(NoticeCatalog.proxyListening(http: listening.httpListen, socks: listening.socksListen))
                    await refreshProblems(api)
                    refreshSystemProxy()
                    finishAdoptedTakeover()
                    // A kill switch kept from before (quit, reboot) must not block a run that does not want it.
                    Task { await self.refreshKillSwitchStatus(); await self.syncKillSwitch(); await self.refreshGuardStatus() }
                }
            }
            // Policies and the mode come with `policies` events while events flow.
            if let api, state == .running, maintenanceDue, !eventsConnected, tick % 2 == 0 {
                await refreshRouting(api)
            }
            guard !Task.isCancelled else { return }
            if let api, state == .running, tick % 10 == 0 {
                await refreshScriptNotifications(api)
                // Only for the profile and core it was asked of: a reply that arrives after a
                // profile switch must not overwrite the new profile's scripts.
                let path = configPath, generation = controlGeneration
                if let catalog = try? await api.scripts(), acceptsControlReply(path: path, generation: generation) {
                    scriptStatus = catalog.scripts; scriptingEnabled = catalog.enabled
                }
            }
            if let api, state == .running, maintenanceDue {
                if MonitoringPolicy.shouldFollowEvents(state: state, windowVisible: windowVisible), eventTask == nil {
                    eventTask = Task { await self.followEvents(api) }
                }
                if !eventsConnected { await sampleTraffic(api) }
                if windowVisible, !eventsConnected { await refreshConnections(api) }
                if windowVisible, !eventsConnected, observingActiveConnections { await refreshActiveConnections(api) }
                // Problems are state: read them whenever the live feed is not carrying them.
                if !eventsConnected, Date().timeIntervalSince(lastProblemPoll) >= 10 {
                    lastProblemPoll = Date()
                    await refreshProblems(api)
                }
                if Date().timeIntervalSince(lastSubscriptionPoll) >= 60 {
                    lastSubscriptionPoll = Date()
                    recheckRegionsIfDue()
                    let path = configPath, generation = controlGeneration
                    if let fresh = try? await api.subscriptions(), acceptsControlReply(path: path, generation: generation) { receiveSubscriptions(fresh) }
                }
                // Visible: live charts. Hidden: still sample, slowly, so daily totals stay complete.
                if statsDue || Date().timeIntervalSince(lastStatsPoll) >= (windowVisible ? 5 : 30) {
                    statsDue = false
                    await sampleStats(api)
                    lastStatsPoll = Date()
                }
            }
            tick += 1
            // Low-frequency policy/stats maintenance; live activity uses SSE. While events
            // flow the loop waits longer, and wakes at once when the stream drops.
            if eventsConnected, state == .running {
                let nap = Task { _ = try? await Task.sleep(for: Self.eventPollInterval) }
                pollNap = nap
                await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
                pollNap = nil
            } else {
                try? await Task.sleep(for: .seconds(state == .starting ? 0.1 : 1))
            }
        }
    }

    /// Reads the policy groups and the outbound mode.
    private func refreshRouting(_ api: APIClient) async {
        _ = await refreshPolicies(api)
        if !changingMode, let m = try? await api.mode(), !changingMode, mode != m { mode = m }
    }

    func refreshPolicies(_ api: APIClient) async -> Bool {
        let revision = latencyRevision
        let generation = monitoringID
        let path = configPath
        guard let fresh = try? await api.policies(), !Task.isCancelled, generation == monitoringID, configPath == path else { return false }
        updateGroups(fresh, preferTestResults: revision != latencyRevision)
        return true
    }

    func updateGroups(_ fresh: [PolicyGroup], preferTestResults: Bool = false) {
        // A request started before a test finished must not overwrite its results.
        // Keep explicit node-test measurements aligned with the detail sheet;
        // automatic group checks may measure a different URL. A group test
        // explicitly replaces those measurements for its options.
        var latencies = nodeLatencies
        let groupTestOptions = Set(fresh.filter { testingGroups.contains($0.group) }.flatMap { $0.options.map(\.name) })
        if !preferTestResults {
            for option in fresh.flatMap(\.options) {
                if !testingNodes.contains(option.name),
                   !groupTestOptions.contains(option.name),
                   nodeTests[option.name] == nil, let latency = option.latencyMs {
                    latencies[option.name] = latency
                }
            }
        }
        if nodeLatencies != latencies { nodeLatencies = latencies }
        if !policiesLoaded { policiesLoaded = true }
        let next = fresh.map { group in
            // A poll that left before the core applied a pending choice must not flash the old one back.
            let pending = pendingSelections[group.group].flatMap { choice in
                group.options.contains(where: { $0.name == choice.option }) ? choice.option : nil
            }
            return group.updated(selected: pending, options: group.options.map(measuredOption))
        }
        if groups != next { groups = next }
        scheduleAutomaticLatencyTests()
    }
}
