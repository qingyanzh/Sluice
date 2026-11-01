import Foundation

enum TakeoverMode: String { case off, system, enhanced }

struct TakeoverSnapshot {
    let config: String
    let running: Bool
    let enhanced: Bool
    let proxy: Bool
}

/// Network settings are an external boundary. Local lifecycle integration tests
/// replace this boundary while still starting the real bundled core and API.
@MainActor struct TakeoverSystem {
    var prepare: () async throws -> Void
    var set: (Bool, (String, Int)?, (String, Int)?) async throws -> Void
    var status: (String?, String?, Bool) async -> SystemProxy.Status
    static var live: Self {
        Self(prepare: { try await HelperClient.ensureReady() },
             set: { try await SystemProxy.set(enabled: $0, http: $1, socks: $2) }, status: SystemProxy.status)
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
    static func run(from before: TakeoverSnapshot, to target: TakeoverMode, using actions: TakeoverActions) async throws {
        if target == .off && !before.running && !before.proxy { return }
        actions.progress("正在检查辅助程序…")
        try await actions.prepare()
        let enhanced = target == .enhanced
        let next = target == .off ? before.config : ConfigText.setGeneral("enhanced-mode", enhanced ? "true" : "false", in: before.config)
        if target != .off {
            actions.progress("正在检查配置…")
            try await actions.validate(next)
        }
        var configSaved = false
        var coreTouched = false
        var proxyTouched = false
        do {
            if target == .off {
                actions.progress("正在关闭代理…")
                proxyTouched = true
                try await actions.proxy(false)
                coreTouched = before.running
                try await actions.stop()
                return
            }
            let restart = before.running && before.enhanced != enhanced
            if restart {
                actions.progress("正在切换代理模式…")
                // Keep proxy settings pointed at the local listeners during the
                // brief restart. Rewriting every network service twice causes a
                // long pause and briefly exposes traffic to direct routing.
                proxyTouched = before.proxy
                coreTouched = true
                try await actions.stop()
            }
            if next != before.config { try actions.save(next, before.config); configSaved = true }
            if !before.running || restart {
                actions.progress(enhanced ? "正在开启增强模式…" : "正在开启系统代理…")
                coreTouched = true
                try await actions.start()
            }
            actions.progress("正在应用系统代理…")
            proxyTouched = true
            try await actions.proxy(true)
        } catch {
            let originalError = error.localizedDescription
            actions.progress("切换失败，正在恢复…")
            var failures: [String] = []
            func recover(_ name: String, _ action: () async throws -> Void) async {
                do { try await action() } catch { failures.append("\(name)：\(error.localizedDescription)") }
            }
            if coreTouched { await recover("停止未完成的模式", actions.stop) }
            var configRestored = !configSaved
            if configSaved {
                do { try actions.save(before.config, next); configRestored = true }
                catch { failures.append("恢复配置：\(error.localizedDescription)") }
            }
            var runtimeRestored = !coreTouched
            if coreTouched && before.running && configRestored {
                do { try await actions.start(); runtimeRestored = true }
                catch { failures.append("恢复原代理模式：\(error.localizedDescription)") }
            }
            if proxyTouched { await recover("恢复系统代理", { try await actions.proxy(before.proxy && before.running && runtimeRestored) }) }
            throw APIError(message: originalError + (failures.isEmpty ? "" : "\n恢复未完成：" + failures.joined(separator: "；")))
        }
    }
}
