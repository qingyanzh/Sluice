import AppKit
import SluiceMenuKit
import SwiftUI

/// A poor network for the HTTP requests the core reads. Of this session: the core drops it when
/// the panel no longer reads it.
struct NetworkConditions: Codable, Equatable {
    var pattern = ""
    var latencyMs = 0
    /// Bytes a second; 0 is no limit.
    var down = 0
    var up = 0
    var failPercent = 0
    enum CodingKeys: String, CodingKey { case pattern, down, up; case latencyMs = "latency_ms", failPercent = "fail_percent" }

    var changesNothing: Bool { latencyMs == 0 && down == 0 && up == 0 && failPercent == 0 }

    struct Preset: Identifiable { let id: String, conditions: NetworkConditions }
    static let presets = [
        Preset(id: "3G", conditions: .init(latencyMs: 200, down: 96_000, up: 40_000)),
        Preset(id: "慢速网络", conditions: .init(latencyMs: 400, down: 30_000, up: 30_000)),
        Preset(id: "高延迟", conditions: .init(latencyMs: 1_000)),
        Preset(id: "丢包严重", conditions: .init(latencyMs: 500, down: 125_000, up: 40_000, failPercent: 10)),
    ]

    var summary: String {
        var parts: [String] = []
        if latencyMs > 0 { parts.append(String(format: L("延迟 %lld 毫秒"), latencyMs)) }
        if down > 0 { parts.append("↓ \(down / 1000) KB/s") }
        if up > 0 { parts.append("↑ \(up / 1000) KB/s") }
        if failPercent > 0 { parts.append(String(format: L("%@ 失败"), DisplayFormat.percent(Double(failPercent) / 100, rounding: .up))) }
        return parts.joined(separator: " · ")
    }
}

@MainActor @Observable final class NetworkShaping {
    private(set) var current: NetworkConditions?
    var error: String?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var keeping: Task<Void, Never>?

    func set(_ conditions: NetworkConditions?, api: @escaping @MainActor () -> APIClient?) async {
        guard let client = api() else { error = L("Sluice 未运行"); return }
        do {
            _ = try await client.requestData("POST", "/v1/conditions", body: JSONEncoder().encode(conditions))
            current = conditions; error = nil
        } catch { self.error = error.localizedDescription; return }
        keeping?.cancel(); keeping = nil
        guard conditions != nil else { return }
        keeping = Task { [weak self] in
            while true {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, let client = api() else { break }
                guard window?.isVisible == true else { _ = try? await client.requestData("POST", "/v1/conditions", body: Data("null".utf8)); break }
                // The core restarted, or was not read in time: it says so with `null`.
                if let data = try? await client.requestData("GET", "/v1/conditions", timeout: 5), data == Data("null".utf8) { break }
            }
            guard !Task.isCancelled else { return }
            self?.current = nil; self?.keeping = nil
        }
    }
}

struct NetworkConditionsSheet: View {
    @Environment(Core.self) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var draft: NetworkConditions
    init(current: NetworkConditions?) { _draft = State(initialValue: current ?? NetworkConditions.presets[0].conditions) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "tortoise", title: "弱网模拟", detail: "仅影响 Sluice 可读取的 HTTP 请求与已解密的 HTTPS 请求，关闭面板后恢复")
            HStack(spacing: DS.inline) {
                ForEach(NetworkConditions.presets) { preset in
                    Button(preset.id) { let pattern = draft.pattern; draft = preset.conditions; draft.pattern = pattern }.glassButton().controlSize(.small)
                }
            }
            HStack(alignment: .top, spacing: DS.gap) {
                number("延迟（毫秒）", $draft.latencyMs, 0...60_000)
                number("失败比例（%）", $draft.failPercent, 0...100)
            }
            HStack(alignment: .top, spacing: DS.gap) {
                number("下载（KB/s，0 为不限）", kilobytes($draft.down), 0...1_000_000)
                number("上传（KB/s，0 为不限）", kilobytes($draft.up), 0...1_000_000)
            }
            SheetField(label: "仅限地址包含", prompt: "留空则应用于全部", text: $draft.pattern)
            if let error = core.shaping.error { Text(verbatim: error).font(DS.footnote).foregroundStyle(Verdict.problem.color) }
            HStack(spacing: DS.inline) {
                if core.shaping.current != nil { Button("停止模拟") { apply(nil) }.glassButton() }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).glassButton()
                Button("开始模拟") { apply(draft) }.keyboardShortcut(.defaultAction).disabled(draft.changesNothing || draft == core.shaping.current).glassButton(prominent: true)
            }
        }
        .fittedSheet(width: 480)
    }

    private func number(_ label: String, _ value: Binding<Int>, _ range: ClosedRange<Int>) -> some View {
        SheetField(label: label, prompt: "0", text: Binding(get: { value.wrappedValue == 0 ? "" : String(value.wrappedValue) },
                                                            set: { value.wrappedValue = min(max(Int($0.filter(\.isASCII).filter(\.isNumber)) ?? 0, range.lowerBound), range.upperBound) }))
    }
    private func kilobytes(_ bytes: Binding<Int>) -> Binding<Int> { Binding(get: { bytes.wrappedValue / 1000 }, set: { bytes.wrappedValue = $0 * 1000 }) }
    private func apply(_ conditions: NetworkConditions?) {
        Task { await core.shaping.set(conditions) { core.api }; if core.shaping.error == nil { dismiss() } }
    }
}

/// Over the list while it is on: a slow app is otherwise blamed on the network itself.
struct ShapingBar: View {
    @Environment(Core.self) private var core
    let open: () -> Void
    var body: some View {
        if let current = core.shaping.current {
            HStack(spacing: DS.inline) {
                Image(systemName: "tortoise").foregroundStyle(Verdict.attention.color)
                Text(verbatim: L("弱网模拟中") + " · " + current.summary).font(DS.body).foregroundStyle(DS.ink).lineLimit(1)
                Spacer()
                Button("调整…", action: open).glassButton().controlSize(.small)
                Button("停止模拟") { Task { await core.shaping.set(nil) { core.api } } }.glassButton().controlSize(.small)
            }
            .padding(.horizontal, 12).frame(height: 36)
            .overlay(alignment: .bottom) { Divider() }
        }
    }
}
