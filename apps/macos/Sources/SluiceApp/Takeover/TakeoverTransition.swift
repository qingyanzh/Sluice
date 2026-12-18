import Foundation
import SluiceHelperShared
import SluiceMenuKit

enum TakeoverMode: String { case off, system, enhanced }

enum TakeoverControl: Equatable { case systemProxy, enhancedMode }

struct PendingTakeover: Equatable {
    let id: UUID
    let control: TakeoverControl
    let target: TakeoverMode
    let keepCoreOnDisable: Bool
}

struct TakeoverSnapshot {
    let config: String
    let running: Bool
    let enhanced: Bool
    let proxy: Bool
    var proxyComplete = true
}

/// Network settings are an external boundary. Local lifecycle integration tests
/// replace this boundary while still starting the real bundled core and API.
@MainActor struct TakeoverSystem {
    var prepare: () async throws -> Void
    var set: (Bool, (String, Int)?, (String, Int)?) async throws -> Void
    var status: (String?, String?, Bool) async -> SystemProxy.Status
    var checkEnhanced: (String) async throws -> Void = { _ in }
    static var live: Self {
        Self(prepare: {
                do { try await HelperClient.ensureReady() } catch { throw HelperUnavailable.wrap(error) }
             },
             set: { enabled, http, socks in
                do { try await SystemProxy.set(enabled: enabled, http: http, socks: socks) } catch { throw HelperUnavailable.wrap(error) }
             },
             status: SystemProxy.status, checkEnhanced: EnhancedModePreflight.check)
    }
}

/// One owner drives the complete transition. No nested public toggle calls or
/// fire-and-forget restart can race the API readiness check.
@MainActor struct TakeoverActions {
    var prepare: () async throws -> Void
    var validate: (String) async throws -> Void
    var save: (String, String) throws -> Void
    var start: () async throws -> Void
    var stop: () async throws -> Void
    var proxy: (Bool) async throws -> Void
    var progress: (String) -> Void = { _ in }
}

@MainActor enum TakeoverTransition {
    @discardableResult
    static func run(from before: TakeoverSnapshot, to target: TakeoverMode, forceRestart: Bool = false,
                    keepCoreOnDisable: Bool = false, clearEnhancedModeOnStop: Bool = false, isCurrent: () -> Bool = { true },
                    using actions: TakeoverActions) async throws -> Bool {
        guard isCurrent() else { return false }
        if target == .off && !before.running && !before.proxy {
            if clearEnhancedModeOnStop && ConfigSummary(text: before.config).enhancedMode {
                let next = ConfigText.setGeneral("enhanced-mode", "false", in: before.config)
                if next != before.config { try actions.save(next, before.config) }
            }
            return true
        }
        if !forceRestart, target != .off, before.running, before.proxy, before.proxyComplete, before.enhanced == (target == .enhanced) { return true }
        actions.progress("正在检查辅助程序…")
        try await actions.prepare()
        guard isCurrent() else { return false }
        let enhanced = target == .enhanced
        let next = target == .off && !(clearEnhancedModeOnStop && ConfigSummary(text: before.config).enhancedMode) ? before.config : ConfigText.setGeneral("enhanced-mode", enhanced ? "true" : "false", in: before.config)
        // A restart must work even when the old upstream DNS is unavailable.
        // Check required listener settings before saving the mode; runtime startup
        // must succeed before the system proxy is re-enabled.
        if target != .off && next != before.config {
            actions.progress("正在检查配置…")
            try await actions.validate(next)
        }
        // A newer click may have arrived while checking the helper or config.
        // Skip this request before it changes any network state.
        guard isCurrent() else { return false }
        var configSaved = false
        var coreTouched = false
        var proxyTouched = false
        var proxyReleased = false
        func writeProxy(_ enabled: Bool) async throws {
            do {
                try await actions.proxy(enabled)
                proxyTouched = true
                proxyReleased = !enabled
            } catch let busy as SystemProxyPreferencesBusy {
                // Lock contention is reported before the helper can change anything.
                throw busy
            } catch {
                proxyTouched = true
                proxyReleased = false
                throw error
            }
        }
        do {
            if target == .off {
                actions.progress("正在关闭代理…")
                if before.proxy {
                    try await writeProxy(false)
                }
                guard isCurrent() else { return false }
                if !keepCoreOnDisable {
                    coreTouched = before.running
                    try await actions.stop()
                }
                guard isCurrent() else { return false }
                if next != before.config { try actions.save(next, before.config); configSaved = true }
                return true
            }
            let restart = before.running && (before.enhanced != enhanced || forceRestart)
            if restart {
                actions.progress("正在切换代理模式…")
                // Release proxy clients before their listeners disappear. Restore
                // them only after the replacement core has confirmed readiness.
                if before.proxy {
                    try await writeProxy(false)
                }
                guard isCurrent() else { return false }
                coreTouched = true
                try await actions.stop()
                guard isCurrent() else { return false }
            }
            if !before.running && before.proxy {
                // An orphaned system proxy must stop sending traffic to a dead
                // listener while the replacement core starts.
                try await writeProxy(false)
                guard isCurrent() else { return false }
            }
            if next != before.config { try actions.save(next, before.config); configSaved = true }
            if !before.running || restart {
                actions.progress(enhanced ? "正在开启增强模式…" : "正在开启系统代理…")
                coreTouched = true
                try await actions.start()
            }
            // A later click may have arrived while the replacement core started.
            // Let the worker reconcile that request without briefly enabling the
            // obsolete proxy mode.
            guard isCurrent() else { return false }
            actions.progress("正在应用系统代理…")
            try await writeProxy(true)
            return true
        } catch {
            let originalError = error.localizedDescription
            actions.progress("切换失败，正在恢复…")
            var failures: [String] = []
            func recover(_ name: String, _ action: () async throws -> Void) async {
                do { try await action() } catch { failures.append("\(name)：\(error.localizedDescription)") }
            }
            // An enable may have partially succeeded before reporting an error.
            // Remove that dependency before stopping or recovering the core.
            if proxyTouched && !proxyReleased {
                await recover("解除未完成的系统代理", { try await actions.proxy(false); proxyReleased = true })
            }
            var coreStopped = !coreTouched
            if coreTouched && (!proxyTouched || proxyReleased) {
                await recover("停止未完成的模式", { try await actions.stop(); coreStopped = true })
            }
            var configRestored = !configSaved
            if configSaved && coreStopped {
                do { try actions.save(before.config, next); configRestored = true }
                catch { failures.append("恢复配置：\(error.localizedDescription)") }
            }
            var runtimeRestored = !coreTouched
            if coreTouched && coreStopped && before.running && configRestored {
                do { try await actions.start(); runtimeRestored = true }
                catch { failures.append("恢复原代理模式：\(error.localizedDescription)") }
            }
            let restoreProxy = before.proxy && before.running && runtimeRestored
            if proxyTouched && (restoreProxy || !proxyReleased) {
                await recover("恢复系统代理", { try await actions.proxy(restoreProxy) })
            }
            let message = originalError + (failures.isEmpty ? "" : "\n恢复未完成：" + failures.joined(separator: "，"))
            // A rollback that did not finish leaves the network changed: that is the problem.
            throw APIError(message: message, problem: failures.isEmpty ? (error as? APIError)?.problem
                           : CoreProblem(code: NoticeCode.networkRestoreFailed.rawValue, raw: message))
        }
    }
}

/// How long each step of a switch took, for the log: "4.2秒（启动内核 3.6秒、开启系统代理 400 ms…）".
@MainActor
final class SwitchTiming {
    private var steps: [(name: String, began: ContinuousClock.Instant)]
    private let began = ContinuousClock.now

    init(start: String) { steps = [(start, began)] }

    func mark(_ step: String) {
        guard steps.last?.name != step else { return }
        steps.append((step, .now))
    }

    /// Nil when the whole switch was quicker than `seconds`: only slow switches are worth a line.
    func summary(slowerThan seconds: Double, now: ContinuousClock.Instant = .now) -> String? {
        let total = Self.seconds(now - began)
        guard total >= seconds else { return nil }
        var parts: [(String, Double)] = []
        for (index, step) in steps.enumerated() {
            let end = index + 1 < steps.count ? steps[index + 1].began : now
            parts.append((step.name, Self.seconds(end - step.began)))
        }
        let detail = parts.filter { $0.1 >= 0.05 }.sorted { $0.1 > $1.1 }
            .map { "\($0.0.trimmingCharacters(in: CharacterSet(charactersIn: "…"))) \(Self.format($0.1))" }
        return Self.format(total) + (detail.isEmpty ? "" : "（" + detail.joined(separator: "、") + "）")
    }

    nonisolated static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// A step's time as every duration reads (`DisplayFormat.elapsed`): "400 ms", "3.6秒".
    nonisolated static func format(_ seconds: Double) -> String {
        DisplayFormat.elapsed(milliseconds: Int64((seconds * 1000).rounded()))
    }
}
