import SluiceMenuKit
import SwiftUI

/// The inspector's “服务” group (7.4): each checked service's result, the node it went through and
/// when. On “这台 Mac” every service, with “重新检测服务” in the title row and “添加服务” at the end;
/// in an exit's inspector only the services whose result went through that node (`node`).
/// Nothing is drawn for a core without service checks.
struct ServicesSection: View {
    @Environment(Core.self) private var core
    /// The exit's node, in an exit's inspector; nil on “这台 Mac”.
    var node: String? = nil
    @State private var addingURL = false

    var body: some View {
        let checks = core.serviceChecks
        let all = core.checkedServices
        let listed = node.map { node in all.filter { checks.results[$0.id]?.route?.outbound == node } } ?? all
        let verdict = core.networkVerdict
        if checks.unsupported != core.controlGeneration, node == nil || !listed.isEmpty {
            ServicesGroup(
                services: listed, results: checks.results, checking: checks.checking, rejected: checks.rejected,
                faded: ServiceChecks.faded(running: core.state == .running, verdict: verdict),
                failedExit: verdict.conclusion == .exitFailed ? verdict.exitNode : nil,
                recheck: node != nil ? nil : .init(
                    ready: core.state == .running && verdict.networkWorks && checks.checking.isEmpty,
                    next: checks.nextCheck(after: .distantPast),
                    waiting: core.state == .running ? verdict.waitingTitle ?? "" : "",
                    action: { Task { await core.checkServices(.manual) } }),
                addable: node != nil ? nil : ServiceCheckCatalog.presets.filter { p in !all.contains { $0.id == p.id } },
                add: { core.serviceChecks.add($0) }, addURL: { addingURL = true },
                stop: { core.serviceChecks.stop($0) })
            .sheet(isPresented: $addingURL) {
                ServiceURLSheet { core.serviceChecks.add($0) }
            }
        }
    }
}

/// The group drawn from plain values (snapshots draw it with fixed ones).
struct ServicesGroup: View {
    @PrivacySetting private var privacy
    struct Recheck {
        /// Whether a check can be asked at all (core running, network working, none out).
        var ready: Bool
        /// A minute after the newest result (`ServiceChecks.nextCheck`); before it the button waits.
        var next: Date?
        /// Why it cannot be asked while the network is down (`waitingTitle`).
        var waiting: String
        var action: () -> Void
    }
    let services: [CheckedService]
    let results: [String: ServiceCheckResult]
    var checking: Set<String> = []
    /// Entries the core refused as a request, with its words.
    var rejected: [String: String] = [:]
    /// Nothing new can be asked (the core stopped, the network not working): results read faded.
    var faded = false
    var failedExit: String?
    /// “重新检测服务” in the title row; nil in an exit's inspector.
    var recheck: Recheck?
    /// The presets “添加服务” offers; nil in an exit's inspector.
    var addable: [ServiceCheckCatalog.Preset]?
    var add: (String) -> Void = { _ in }
    var addURL: () -> Void = {}
    let stop: (String) -> Void

    var body: some View {
        Section {
            if services.isEmpty {
                Text(L("暂无检测的服务")).foregroundStyle(DS.ink2)
            }
            ForEach(services) { service in
                let result = results[service.id]
                let reading = ServiceCheckReading(result: result, checking: checking.contains(service.id),
                                                  exitUnreachable: failedExit != nil && result?.route?.outbound == failedExit,
                                                  rejected: rejected[service.id])
                ServiceRow(name: service.name, reading: reading, faded: faded, privacy: privacy) { stop(service.id) }
            }
            if let addable {
                Menu(L("添加服务")) {
                    ForEach(addable, id: \.id) { preset in Button(preset.name) { add(preset.id) } }
                    Divider()
                    Button(L("其他网址…"), action: addURL)
                }
                // A pull-down of actions: the theme capsule (design-system.md 6.1, class 3), not a link.
                .glassMenu()
            }
        } header: {
            HStack {
                Text(L("服务"))
                Spacer()
                // Only an action that can be taken now (review 12-17: a greyed capsule beside the
                // live ones read as a third button style). Waiting for the network or the core's
                // minute, the wait in words; with no core to ask, nothing.
                if let recheck, !recheck.ready, !recheck.waiting.isEmpty {
                    Text(recheck.waiting).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                } else if let recheck, recheck.ready {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        if let wait = recheck.next.flatMap({ $0 > context.date ? $0 : nil }) {
                            Text(String(format: L("%lld 秒后可重新检测"), Int(ceil(wait.timeIntervalSince(context.date)))))
                                .font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit()
                        } else {
                            Button(L("重新检测服务"), action: recheck.action).controlSize(.small)
                        }
                    }
                }
            }
        }
    }
}

/// One service: its name, the result word with its reason (red for a failure), the node it went
/// through and when; a trailing menu with “不再检测”, the same as the row's context menu, so the
/// keyboard and VoiceOver reach it.
struct ServiceRow: View {
    let name: String
    let reading: ServiceCheckReading
    var faded = false
    let privacy: PrivacyDisplay
    let stop: () -> Void

    /// The row's menu: the same command in the trailing menu and on right-click.
    static let entries: [CommandEntry] = [.command(.stopCheckingService)]

    /// “经 HK 01 · 检测于 09:41”: a result from an earlier day is written with its day
    /// (`DisplayFormat.moment` against `now`), so one left on screen overnight reads as old.
    static func detail(_ reading: ServiceCheckReading, now: Date = Date()) -> String? {
        // Only a check that ran has a route and a time: a skip routed nothing (VM round 22 read “拒绝”).
        guard let result = reading.result, result.attempted, !reading.checking else { return nil }
        let via = result.route.map { route in
            // DIRECT and REJECT by their words (“直连”, “拒绝”), never the core's name.
            Outbound.isDirect(route.outbound) || Outbound.isReject(route.outbound) ? Outbound.title(route.outbound)
                : String(format: L("经 %@"), ExitInspector.withoutFlag(subscriptionShortLabel(route.outbound)))
        }
        let at = result.checkedDate.map { L("检测于") + " " + DisplayFormat.moment($0, now: now) }
        let parts = [via, at].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        let word = [reading.word, reading.reason].compactMap { $0 }.joined(separator: " · ")
        LabeledContent {
            HStack(spacing: 4) {
                Text(verbatim: word)
                    .foregroundStyle(faded ? DS.ink2 : reading.verdict?.color ?? DS.ink2)
                    .multilineTextAlignment(.trailing)
                    .appHelp(reading.help(redact: { privacy.redact($0) }))
                Menu {
                    PullDownCommands(Self.entries, .one(.stopCheckingService, stop))
                } label: {
                    Image(systemName: "ellipsis.circle").accessibilityLabel(L("更多"))
                }
                .roundMenu()
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                // Redrawn each minute: past midnight “09:41” becomes “昨天 09:41” with no new check (no timer).
                // Only where there is a line: an empty timeline still took a row's spacing.
                if Self.detail(reading) != nil {
                    TimelineView(.everyMinute) { context in
                        Text(verbatim: Self.detail(reading, now: context.date) ?? "").font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit()
                    }
                }
            }
        }
        .contextMenu { ContextCommands(Self.entries, .one(.stopCheckingService, stop)) }
        .accessibilityElement(children: .combine)
    }
}

/// “检测网址”: an HTTPS address to check through the same core request (`ServiceChecks.add`).
struct ServiceURLSheet: View {
    let add: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "globe", title: "检测网址", detail: "该网址有响应，不代表可以登录或播放")
            SheetField(label: "网址", prompt: "https://example.com/", text: $address)
                .focused($focused).onSubmit(save)
            SheetFooter(error: error, primary: "检测", enabled: !address.trimmingCharacters(in: .whitespaces).isEmpty,
                        cancel: { dismiss() }, action: save)
        }
        .fittedSheet(width: 460)
        .onAppear { focused = true }
    }

    private func save() {
        // The core's own reason in words (VM round 22: port 0 read “网址须为 HTTPS”).
        switch ServiceChecks.checkURL(address) {
        case .success(let url): add(url); dismiss()
        case .failure(let problem): error = problem.text
        }
    }
}
