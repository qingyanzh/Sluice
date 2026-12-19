import Combine
import AppKit
import Foundation
import NetworkExtension
import ServiceManagement
import SwiftUI

// Outbound mode, the global exit, connections, regions, reload and route tests.
extension Core {
    func closeConnection(_ id: UInt64) {
        guard state == .running, let api else { return }
        Task {
            do {
                try await api.closeConnection(id)
                if activeRefreshInFlight { activeSnapshotChanges.insert(id) }
                activeConnections.removeAll { $0.id == id }
                displayedConnectionRates.removeValue(forKey: id)
                lastActionError = nil
            } catch { fail(L("断开连接"), error) }
        }
    }

    func closeAllConnections() {
        guard state == .running, let api else { return }
        Task {
            do {
                try await api.closeAllConnections()
                await refreshActiveConnections(api)
                lastActionError = nil
            } catch { fail(L("全部断开"), error) }
        }
    }

    func testAll() {
        guard canTestNodes, testingNodes.isEmpty, testingGroups.isEmpty else { return }
        cancelAutomaticLatencyTests()
        automaticMeasuredAt = [:]
        automaticLatencyEnabled = true
        scheduleAutomaticLatencyTests(force: true, userStarted: true)
    }

    func setMode(_ m: String) {
        guard OutboundMode(rawValue: m) != nil, canChangeRouting, mode != m else { return }
        let path = configPath
        let previous = mode
        mode = m
        preferences.set(m, forKey: "routing.mode." + configPath)
        guard state == .running, let api else { return }
        changingMode = true
        Task {
            defer { changingMode = false }
            do {
                try await api.setMode(m)
                guard configPath == path else { return }
                lastActionError = nil
                if let global = try? await api.globalRoute(), configPath == path { globalRoute = global }
            } catch {
                guard configPath == path else { return }
                mode = previous; preferences.set(previous, forKey: "routing.mode." + path)
                fail(L("切换出站模式"), error)
            }
        }
    }

    /// Node names in [Proxy]. Views ask on every redraw, so the file is parsed
    /// again only after it has changed on disk.
    private func localProxyNames() -> [String] {
        let attributes = try? FileManager.default.attributesOfItem(atPath: configPath)
        let stamp = LocalProxyNames.Stamp(path: configPath, modified: attributes?[.modificationDate] as? Date,
                                          size: (attributes?[.size] as? NSNumber)?.int64Value)
        if let cached = localProxyNamesCache, cached.stamp == stamp { return cached.names }
        let text = readConfig()
        let names = ConfigText.lines(of: "Proxy", in: text).compactMap { line in
            line.firstIndex(of: "=").map { String(line[..<$0]).trimmingCharacters(in: .whitespaces) }
        }.filter { !$0.isEmpty && !Outbound.isReject($0) }
        localProxyNamesCache = LocalProxyNames(stamp: stamp, names: names, scope: NodeScope.read(text))
        return names
    }

    var menuGlobalRoute: GlobalRoute {
        if state == .running, let globalRoute { return globalRoute }
        let groups = policyGroups
        let names = MenuPolicyPresentation.testCandidates(groups: groups, nodes: catalogNodes, preferred: [])
        let localNodes = localProxyNames()
        let scope = localProxyNamesCache?.scope
        let permitted = scope.map { scope in scope.picked(in: catalogNodes).union(catalogNodes.filter { scope.subscriptions.contains($0.source) }.map(\.id)) }
        let candidates = (names + localNodes).filter { permitted?.contains($0) ?? true }
        let final = summary.finalPolicy
        let finalIsPolicy = groups.contains { $0.group == final && $0.type != "relay" }
        let fallback = final == "DIRECT" || permitted == nil || permitted?.contains(final) == true || finalIsPolicy ? final : "REJECT"
        let options = Array(Set(candidates + ["DIRECT", fallback])).sorted()
        let saved = preferences.string(forKey: "routing.global." + configPath)
        return GlobalRoute(selected: saved.flatMap { options.contains($0) ? $0 : nil } ?? fallback, options: options)
    }

    func selectGlobal(_ name: String) {
        let route = menuGlobalRoute
        guard route.options.contains(name), canChangeRouting, route.selected != name else { return }
        let path = configPath
        let previous = route
        let previousPreference = preferences.string(forKey: "routing.global." + path)
        globalRoute = GlobalRoute(selected: name, options: route.options)
        preferences.set(name, forKey: "routing.global." + path)
        guard state == .running, let api else { return }
        changingGlobalRoute = true
        Task {
            defer { changingGlobalRoute = false }
            do { try await api.selectGlobal(name); if configPath == path { lastActionError = nil } }
            catch { if configPath == path { globalRoute = previous; preferences.set(previousPreference, forKey: "routing.global." + path); fail(L("切换全局出口"), error) } }
        }
    }

    func restoreRoutingPreferences(_ api: APIClient) async {
        let path = configPath
        if let global = try? await api.globalRoute() {
            guard configPath == path, !Task.isCancelled else { return }
            let saved = preferences.string(forKey: "routing.global." + path)
            if let saved, global.options.contains(saved), (try? await api.selectGlobal(saved)) != nil {
                guard configPath == path, !Task.isCancelled else { return }
                globalRoute = GlobalRoute(selected: saved, options: global.options)
            } else { globalRoute = global }
        }
        guard configPath == path, !Task.isCancelled else { return }
        let saved = preferences.string(forKey: "routing.mode." + path) ?? mode
        if OutboundMode(rawValue: saved) != nil {
            do { try await api.setMode(saved); if configPath == path { mode = saved } }
            catch { if configPath == path { appendLog(level: "ERROR", message: "恢复出站模式失败：\(error.localizedDescription)"); fail(L("恢复出站模式"), error) } }
        }
    }

    /// "每周自动复查出口地区": off unless turned on. While a smart profile runs, its exit
    /// regions are confirmed again once they are a week old, without asking.
    var autoRecheckRegions: Bool {
        get { access(keyPath: \.autoRecheckRegions); return preferences.bool(forKey: "regions.autoRecheck") }
        set { withMutation(keyPath: \.autoRecheckRegions) { preferences.set(newValue, forKey: "regions.autoRecheck") } }
    }
    nonisolated static let regionRecheckInterval: TimeInterval = 7 * 86400

    private var regionCheckKey: String { "regions.lastCheck." + configPath }

    /// Whether a weekly recheck is due now, as a pure rule for tests.
    nonisolated static func regionRecheckDue(enabled: Bool, running: Bool, smart: Bool, busy: Bool, lastCheck: Date?, now: Date = Date()) -> Bool {
        guard enabled, running, smart, !busy else { return false }
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= regionRecheckInterval
    }

    func recheckRegionsIfDue() {
        let smart: Bool
        if case .smart = profileKinds[activeProfileName ?? ""] ?? .custom { smart = true } else { smart = false }
        let last = preferences.object(forKey: regionCheckKey) as? Date
        guard Self.regionRecheckDue(enabled: autoRecheckRegions, running: state == .running, smart: smart, busy: confirmingRegions != nil, lastCheck: last) else { return }
        // Recorded first, so a failing recheck waits a week like a successful one.
        preferences.set(Date(), forKey: regionCheckKey)
        Task {
            let summary = await confirmNodeRegions()
            events.post(NoticeCatalog.regionsRechecked(summary))
        }
    }

    /// Asks each subscription node for its exit address (through that node, as the IP
    /// page does) and records the exit region by node identity in
    /// `<profile>.node-regions.json`, which a smart profile's region groups follow.
    /// Returns a summary, or why it could not run.
    func confirmNodeRegions() async -> String {
        guard state == .running, let api else { return L("Sluice 运行后才能确认出口地区") }
        guard confirmingRegions == nil else { return L("正在确认出口地区") }
        let nodes = catalogNodes.compactMap { node -> (String, String)? in
            guard let kind = node.kind, let server = node.server, let port = node.port else { return nil }
            return (node.id, "\(kind.lowercased())|\(server.lowercased())|\(port)")
        }
        guard !nodes.isEmpty else { return L("无可确认的订阅节点") }
        let path = configPath
        let generation = monitoringID
        let checkKey = regionCheckKey
        let file = URL(fileURLWithPath: path).appendingPathExtension("node-regions.json")
        var regions = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
        confirmingRegions = (0, nodes.count)
        defer { confirmingRegions = nil }
        var confirmed = 0, failed = 0
        // A few at a time, like the core's own exit checks.
        for batch in stride(from: 0, to: nodes.count, by: 4).map({ Array(nodes[$0..<min($0 + 4, nodes.count)]) }) {
            let results = await withTaskGroup(of: (String, String?).self) { group in
                for (id, identity) in batch {
                    group.addTask { (identity, try? await api.ipInfo(policy: id, family: .ipv4, language: "en").countryCode) }
                }
                var collected: [(String, String?)] = []
                for await result in group { collected.append(result) }
                return collected
            }
            guard !Task.isCancelled, state == .running, configPath == path, monitoringID == generation else {
                return L("代理或配置已改变，重新确认出口地区")
            }
            for (identity, code) in results {
                if let code, code.count == 2 { regions[identity] = code.uppercased(); confirmed += 1 } else { failed += 1 }
            }
            confirmingRegions = (min((confirmingRegions?.done ?? 0) + batch.count, nodes.count), nodes.count)
        }
        do { try JSONEncoder().encode(regions).write(to: file, options: .atomic) }
        catch { return L("无法保存出口地区：") + error.localizedDescription }
        preferences.set(Date(), forKey: checkKey)
        if confirmed > 0 { reload() }
        return failed == 0 ? String(format: L("已确认 %lld 个节点的出口地区"), confirmed)
            : String(format: L("已确认 %lld 个节点的出口地区，%lld 个节点查询失败"), confirmed, failed)
    }

    func reload() {
        guard state == .running, !reloading, !takeoverBusy else { return }
        Task {
            do { try await reloadAndWait(); lastActionError = nil }
            catch { fail(L("重载配置"), error) }
        }
    }

    func reloadAndWait() async throws {
        guard let api else { throw APIError(message: "未配置控制 API") }
        reloading = true
        defer { reloading = false }
        refreshSummary()
        if summary.requiresRestart(comparedTo: runningSummary ?? summary) {
            restart()
            return
        }
        try await api.reload()
        refreshSummary()
        if summary.requiresRestart(comparedTo: runningSummary ?? summary) { restart() }
        else { runningSummary = summary }
        _ = await refreshPolicies(api)
        if let route = try? await api.globalRoute() { globalRoute = route }
    }

    func route(_ target: String) async throws -> RouteResult {
        guard let api, state == .running else { throw APIError(message: "Sluice 未运行") }
        return try await api.route(target)
    }
}
