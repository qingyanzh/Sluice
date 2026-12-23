import SluiceMenuKit
import SwiftUI

/// How a run ended and how long it took, in one line.
struct ScriptRunSummary: View {
    let run: ScriptRunStatus
    var body: some View {
        HStack(spacing: 4) {
            if run.error != nil { Circle().fill(Verdict.problem.fill).frame(width: 7, height: 7) }
            Text(verbatim: "\(run.outcomeLabel) · \(DisplayFormat.elapsed(milliseconds: Int64(clamping: run.ms)))").monospacedDigit()
        }
        .font(DS.footnote).foregroundStyle(run.error != nil ? Verdict.problem.color : DS.ink2).lineLimit(1)
    }
}

/// Why a run failed, and the way to the line at fault.
struct ScriptFailure: View {
    @PrivacySetting private var privacy
    let run: ScriptRunStatus
    let go: (Int) -> Void
    var body: some View {
        if let reason = run.reason {
            HStack(alignment: .firstTextBaseline, spacing: DS.inline) {
                Text(verbatim: privacy.redact(reason)).font(DS.code).foregroundStyle(Verdict.problem.color).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let line = run.line {
                    Button(String(format: L("第 %lld 行"), line)) { go(line) }.inlineLink().appHelp("在源码中显示此行")
                }
            }
        }
    }
}

/// What the script wrote to `console`.
struct ScriptConsole: View {
    @PrivacySetting private var privacy
    let lines: [ScriptConsoleLine]
    var dropped = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: DS.inline) {
                    if let mark = Self.mark(line.level) {
                        Image(systemName: mark.mark).foregroundStyle(mark.fill).font(DS.footnote).accessibilityLabel(line.level)
                    }
                    Text(verbatim: privacy.redact(line.text)).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if dropped > 0 { Text(String(format: L("另有 %lld 行未保留"), dropped)).font(DS.footnote).foregroundStyle(DS.ink2) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    static func mark(_ level: String) -> Verdict? {
        switch level {
        case "error": .problem
        case "warn": .attention
        default: nil
        }
    }
}

struct ScriptConsolePane: View {
    let run: ScriptRunStatus?
    let placeholder: String
    var body: some View {
        if let run, let lines = run.console, !lines.isEmpty {
            ScrollView { ScriptConsole(lines: lines, dropped: run.console_dropped ?? 0).padding(DS.gap) }
        } else {
            ScriptOutputHint(text: run == nil ? placeholder : L("脚本没有写入 console"))
        }
    }
}

struct ScriptOutputHint: View {
    let text: String
    var body: some View {
        Text(verbatim: text).font(DS.body).foregroundStyle(DS.ink2).multilineTextAlignment(.center).padding(DS.gap)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What the last trial came to: in a sentence, what it changed, and what it would have done.
struct ScriptResultPane: View {
    @PrivacySetting private var privacy
    let model: ScriptEditorModel

    var body: some View {
        if let failure = model.trialFailure {
            ScrollView { ErrorText(raw: failure).padding(DS.gap).frame(maxWidth: .infinity, alignment: .leading) }
        } else if let trial = model.trial {
            ScrollView {
                VStack(alignment: .leading, spacing: DS.gap) {
                    if trial.matches == false {
                        Label(L("样例地址与“网址匹配”不符，正式运行时不会运行此脚本"), systemImage: Verdict.attention.mark)
                            .font(DS.body).foregroundStyle(Verdict.attention.color).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(verbatim: Self.sentence(trial, kind: model.script.kind)).font(DS.bodyStrong).foregroundStyle(DS.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    ScriptFailure(run: trial.run) { model.go(to: $0) }
                    ForEach(trial.differences) { difference in ScriptDifferenceRow(difference: difference) }
                    if trial.effect == "mock", let after = trial.after {
                        block(L("返回的响应"), after.headers.map { $0.joined(separator: ": ") }.joined(separator: "\n") + "\n\n" + ScriptTrial.preview(after.data))
                    }
                    effects(trial)
                    if let value = trial.value, trial.effect != "failed" || value != "{\n\n}" { block(L("$done 的内容"), value) }
                    if trial.value_omitted == true { Text(L("$done 的内容过长，未显示")).font(DS.footnote).foregroundStyle(DS.ink2) }
                }
                .padding(DS.gap).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ScriptOutputHint(text: L("试运行后显示返回结果、改动和错误。源码无需保存"))
        }
    }

    @ViewBuilder private func effects(_ trial: ScriptTrial) -> some View {
        list(L("写入的数据（未保存）"), trial.writes.map { "\($0.key) = \($0.value ?? L("（删除）"))" })
        list(L("通知（未发送）"), trial.notifications.map { [$0.title, $0.subtitle, $0.body].filter { !$0.isEmpty }.joined(separator: " · ") })
        list(L("网络请求"), trial.requests.map(Self.words))
        list(L("更改（未执行）"), trial.changes.map(Self.words))
    }
    @ViewBuilder private func list(_ title: String, _ items: [String]) -> some View {
        if !items.isEmpty { block(title, items.joined(separator: "\n")) }
    }
    private func block(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SheetLabel(title)
            Text(verbatim: privacy.redact(text.trimmingCharacters(in: .newlines))).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    /// Whether it went out, and why there was no answer when there was none.
    static func words(_ request: ScriptTrial.Attempt) -> String {
        ["\(request.method) \(request.url)", request.sent ? L("已发出") : L("未发出"), request.error.flatMap(CoreReason.text)].compactMap { $0 }.joined(separator: " · ")
    }
    static func words(_ change: ScriptTrial.Change) -> String {
        switch change.operation {
        case "select": String(format: L("策略组「%@」切换到「%@」"), change.target, change.value)
        case "set-mode": String(format: L("出站模式切换到 %@"), OutboundMode(rawValue: change.target)?.title ?? change.target)
        default: String(format: L("测试策略组「%@」的延迟"), change.target)
        }
    }

    /// The core's word for what the run came to, said for its kind.
    static func sentence(_ trial: ScriptTrial, kind: ScriptKind) -> String {
        switch trial.effect {
        case "message":
            let count = trial.differences.count
            return count == 0 ? L("未作修改") : String(format: L("修改了 %lld 处"), count)
        case "mock": return String(format: L("直接返回响应 %lld，不访问服务器"), trial.after?.status ?? 200)
        case "abort": return kind == .httpResponse ? L("中止响应，客户端收不到结果") : L("中止请求，不访问服务器")
        case "matched": return L("匹配，使用规则指定的策略")
        case "unmatched": return L("不匹配，继续检查后面的规则")
        case "addresses": return L("返回脚本给出的地址")
        case "servers": return L("交给脚本指定的 DNS 服务器解析")
        case "fallback": return L("使用普通 DNS 解析")
        case "failed":
            switch kind {
            case .httpRequest where trial.run.outcome == "skipped": return L("未运行，正式运行时请求会被中止")
            case .httpRequest, .httpResponse: return L("失败，正式运行时按原样放行")
            case .rule: return L("失败，正式运行时视为不匹配")
            case .dns: return L("失败，正式运行时使用普通 DNS 解析")
            case .cron, .event: return L("运行失败")
            }
        default: return L("已完成")
        }
    }
}

struct ScriptDifferenceRow: View {
    @PrivacySetting private var privacy
    let difference: ScriptTrial.Difference
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SheetLabel(difference.part)
            row("minus", difference.before, L("原来"))
            row("plus", difference.after, L("修改后"))
        }
    }
    @ViewBuilder private func row(_ symbol: String, _ text: String?, _ name: String) -> some View {
        if let text {
            HStack(alignment: .firstTextBaseline, spacing: DS.inline) {
                Image(systemName: symbol).font(DS.footnote).foregroundStyle(DS.ink2).accessibilityLabel(name)
                Text(verbatim: text.isEmpty ? L("（空）") : privacy.redact(text)).font(DS.code).foregroundStyle(symbol == "plus" ? DS.ink : DS.ink2).textSelection(.enabled)
                    .lineLimit(12).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The script's latest runs, and the one looked at: what set it off, its failure and its console.
struct ScriptRunsPane: View {
    @PrivacySetting private var privacy
    let runs: [ScriptRunStatus]
    @Binding var chosen: UInt64?
    /// Whether the script is in the profile, so runs of it can be on record.
    let recorded: Bool
    let running: Bool
    let go: (Int) -> Void

    var body: some View {
        if runs.isEmpty {
            ScriptOutputHint(text: !recorded ? L("保存后，运行记录会出现在这里") : running ? L("暂无运行记录") : L("Sluice 未运行，暂无运行记录"))
        } else {
            HStack(spacing: 0) {
                PickList(items: runs, id: \.key, selection: $chosen) { run in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(verbatim: DisplayFormat.moment(run.date)).font(DS.body).monospacedDigit()
                            Spacer(minLength: 0)
                            ScriptRunSummary(run: run)
                        }
                        if let trigger = run.trigger {
                            Text(verbatim: privacy.redact(trigger)).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .appHelp(run.trigger ?? "")
                }
                .frame(width: 260).accessibilityLabel(L("运行记录"))
                Divider()
                ScrollView {
                    if let run = runs.first(where: { $0.key == chosen }) { detail(run).padding(DS.gap) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
    private func detail(_ run: ScriptRunStatus) -> some View {
        VStack(alignment: .leading, spacing: DS.gap) {
            if let trigger = run.trigger {
                Text(verbatim: privacy.redact(trigger)).font(DS.code).foregroundStyle(DS.ink2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            ScriptFailure(run: run, go: go)
            let extra = (run.console ?? []).isEmpty ? run.notes : []
            if let lines = run.console, !lines.isEmpty { ScriptConsole(lines: lines, dropped: run.console_dropped ?? 0) }
            else if !extra.isEmpty { ScriptConsole(lines: extra.map { ScriptConsoleLine(level: "log", text: $0) }) }
            else { Text(L("脚本没有写入 console")).font(DS.body).foregroundStyle(DS.ink2) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
