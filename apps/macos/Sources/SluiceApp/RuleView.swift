import AppKit
import Charts
import ServiceManagement
import SwiftUI

struct RuleRow: Identifiable, Sendable, Equatable {
    let id: Int
    let type: String
    let value: String
    /// How the core names this rule in route results: "TYPE,value", or just "FINAL".
    var matchKey: String { value.isEmpty ? type.uppercased() : "\(type.uppercased()),\(value)" }
    let policy: String
    let options: String
}

struct RuleView: View {
    @EnvironmentObject var core: Core
    @Binding var pane: Pane?
    @ObservedObject var draft: ConfigDraft
    @AppStorage("tableColumnShares") private var columnData = Data()
    @State private var rules: [RuleRow] = []
    @State private var rulesLoaded = false
    @State private var loadedPath = ""
    @State private var rulesLoadError: String?
    @State private var filter = ""
    @State private var target = "www.google.com"
    @State private var result: RouteResult?
    @State private var offline = false
    @State private var error: String?
    @State private var testing = false

    var body: some View {
        let rows = rules.filter {
            filter.isEmpty || $0.value.localizedCaseInsensitiveContains(filter) || $0.policy.localizedCaseInsensitiveContains(filter)
                || $0.type.localizedCaseInsensitiveContains(filter)
        }
        GeometryReader { _ in
            ScrollView {
                VStack(alignment: .leading, spacing: DS.gap) {
                    routeTest.entrance(0)
                    if let rulesLoadError { ErrorText(raw: rulesLoadError) }
                    HStack(alignment: .lastTextBaseline) {
                        SectionTitle(text: filter.isEmpty ? "规则 (\(rules.count))" : "规则 (\(rows.count) / \(rules.count))")
                        Spacer()
                        Text("添加、编辑和排序请在配置中修改").font(DS.small).foregroundStyle(DS.ink3)
                    }
                    // The list is only as tall as its rules: a short list stays short.
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            if !rulesLoaded && rulesLoadError == nil {
                                ProgressView("正在加载规则…").font(DS.small).frame(height: 180)
                            } else if rulesLoaded && rows.isEmpty {
                                EmptyState(icon: "line.3.horizontal.decrease.circle", title: rules.isEmpty ? "没有规则" : "没有匹配的规则",
                                           detail: rules.isEmpty ? "规则决定流量交给哪个策略组；在配置中添加第一条规则" : "试试其他关键词，或清除搜索查看全部规则",
                                           action: rules.isEmpty ? ("在配置中添加", { draft.editorMode = "规则"; pane = .profile }) : ("清除搜索", { filter = "" }))
                                    .frame(height: 180)
                            }
                            // Every other row a shade darker instead of lines between them.
                            ForEach(Array(rows.enumerated()), id: \.element.id) { index, rule in
                                ruleRow(rule).background(index % 2 == 1 ? DS.zebra : .clear)
                            }
                        } header: { rulesHeader }
                    }
                    .glass()
                }
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
            }
        }
        .paneHeader {
            PaneHeader(title: "规则", subtitle: Pane.rule.subtitle) {
                SearchField(prompt: "搜索规则", text: $filter)
            } trailing: {
                Button { draft.editorMode = "规则"; pane = .profile } label: { Label("在配置中编辑", systemImage: "square.and.pencil") }
                    .glassButton().adaptiveAction("在配置中编辑", help: "打开配置编辑器修改路由规则")
            }
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") {
            guard !core.reloading else { return }
            if loadedPath != core.configPath {
                rules = []; rulesLoaded = false; rulesLoadError = nil
                loadedPath = core.configPath
            }
            await load()
            result = nil; error = nil
        }
        .onChange(of: target) { result = nil; error = nil; offline = false }
    }

    private let defaultColumns: [CGFloat] = [0.06, 0.20, 0.50, 0.24]
    private var ruleColumns: [CGFloat] { ColumnSizing.shares(in: columnData, key: "RulesBrowser", fallback: defaultColumns) }

    private var rulesHeader: some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - 32 - 36)
            HStack(spacing: 12) {
                ForEach(Array(["序号", "类型", "匹配目标 / 选项", "出站策略"].enumerated()), id: \.offset) { index, title in
                    Text(title).font(DS.caption).foregroundStyle(DS.ink2)
                        .frame(width: (width * ruleColumns[index]).rounded(), alignment: .leading)
                        .overlay(alignment: .trailing) {
                            if index < 3 {
                                ColumnResizeHandle { delta in
                                    columnData = ColumnSizing.saving(ColumnSizing.resize(ruleColumns, divider: index, delta: delta, available: width), key: "RulesBrowser", in: columnData)
                                } reset: {
                                    columnData = ColumnSizing.saving(defaultColumns, key: "RulesBrowser", in: columnData)
                                }.offset(x: 12)
                            }
                        }
                }
            }.padding(.horizontal, 16).frame(height: 36)
        }.frame(height: 36)
        // A pinned header draws on its own layer, outside the card's clip, so it carries the
        // card's rounded top corners itself.
        .surfaceFill(DS.surface, in: UnevenRoundedRectangle(topLeadingRadius: DS.radius, topTrailingRadius: DS.radius, style: .continuous))
    }

    private func ruleRow(_ rule: RuleRow) -> some View {
        let hit = result.map { $0.rule.caseInsensitiveCompare(rule.matchKey) == .orderedSame } ?? false
        return GeometryReader { geometry in
            let width = max(0, geometry.size.width - 32 - 36)
            HStack(spacing: 12) {
                Text("\(rule.id)").font(DS.codeSmall).foregroundStyle(hit ? Color.white.opacity(0.8) : DS.ink3)
                    .frame(width: (width * ruleColumns[0]).rounded(), alignment: .leading)
                // The type as a quiet monospaced label, the same as in requests and the dashboard.
                RuleTypeTag(type: rule.type)
                    .frame(width: (width * ruleColumns[1]).rounded(), alignment: .leading).clipped()
                // One line in one type family: the value in monospaced ink, its options after it
                // in the same face, quieter.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // A whole app reads as the app: its icon and name, the identifier as the tooltip.
                    if rule.type.uppercased() == "PROCESS-BUNDLE", let url = AppLookup.url(for: rule.value) {
                        HStack(spacing: 6) {
                            Image(nsImage: AppLookup.icon(url.path)).resizable().frame(width: 16, height: 16).alignmentGuide(.firstTextBaseline) { $0.height - 3 }
                            Text(verbatim: AppNames.appName(at: url)).font(DS.small.weight(hit ? .semibold : .regular)).lineLimit(1)
                                .foregroundStyle(hit ? Color.white : DS.ink)
                        }.help(rule.value)
                    } else if rule.value.isEmpty {
                        Text("其余所有请求").font(DS.small).foregroundStyle(hit ? Color.white : DS.ink2).lineLimit(1)
                    } else {
                        Text(verbatim: rule.value).font(hit ? DS.codeStrong : DS.code)
                            .foregroundStyle(hit ? Color.white : DS.ink).lineLimit(1).truncationMode(.middle).help(rule.value)
                    }
                    if !rule.options.isEmpty {
                        Text(verbatim: rule.options).font(DS.codeSmall).foregroundStyle(hit ? Color.white.opacity(0.8) : DS.ink3).lineLimit(1).layoutPriority(-1)
                    }
                }.frame(width: (width * ruleColumns[2]).rounded(), alignment: .leading)
                HStack(spacing: 4) {
                    if hit { Text("命中").font(DS.captionStrong).foregroundStyle(.white) }
                    OutboundTag(name: rule.policy)
                }.frame(width: (width * ruleColumns[3]).rounded(), alignment: .leading).clipped()
            }
            .padding(.horizontal, 16).frame(height: 36)
            // The matched rule is selected like a row in the requests table: blue, white text;
            // the type and policy tags switch to their selected look (`backgroundProminence`).
            .background {
                if hit {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(nsColor: .selectedContentBackgroundColor))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                }
            }
            .environment(\.backgroundProminence, hit ? .increased : .standard)
        }.frame(height: 36)
    }

    /// The rule test as one compact toolbar row; its answer sits on the same line.
    private var routeTest: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "scope").font(.system(size: 12, weight: .semibold)).foregroundStyle(DS.ink2)
                    .accessibilityHidden(true)
                // The field's own prompt, hidden by an input method's composition.
                TextField("", text: $target, prompt: Text(L("测试主机，如 www.google.com")).foregroundStyle(DS.ink3))
                    .textFieldStyle(.plain).font(DS.label).onSubmit(check)
                    .accessibilityLabel("测试主机")
                    .padding(.horizontal, 10).frame(height: DS.controlHeight)
                    .surfaceFill(DS.surface, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous).strokeBorder(DS.stroke, lineWidth: 1))
                    .frame(minWidth: 180, maxWidth: .infinity)
                Button(testing ? "测试中…" : "测试", action: check).glassButton(prominent: true).disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || testing)
                    .help(target.isEmpty ? "先输入要测试的主机" : "查看目标会匹配哪条规则，不会真正建立连接")
                Spacer(minLength: 8)
                Text(core.state == .running ? "内核判定" : "离线匹配")
                    .font(DS.caption).foregroundStyle(DS.ink2)
                    .help(core.state == .running ? "由运行中的内核判定" : "内核未运行：按配置自上而下离线匹配，策略组的实际选择以运行时为准")
            }
                if let result {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(DS.ink3)
                        Text(result.rule).font(DS.smallStrong).lineLimit(1).truncationMode(.middle)
                        Text("·").foregroundStyle(DS.ink3)
                        Text(subscriptionNodeLabel(result.policy)).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1)
                        OutboundTag(name: result.outbound)
                    }
                    .transition(.opacity)
                }
            if offline {
                Text("离线预览会跳过 GEOSITE、GEOIP、规则集和需要 DNS 解析的规则；实际路由以启动后的内核结果为准")
                    .font(DS.caption).foregroundStyle(DS.warn).fixedSize(horizontal: false, vertical: true)
            }
            if let error, result == nil { ErrorText(raw: error) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glass()
        .animation(DS.spring, value: result?.rule)
    }

    private func load() async {
        let path = core.configPath
        do {
            let loaded = try await RulePageLoader.shared.load(path: path)
            guard !Task.isCancelled, core.configPath == path else { return }
            rules = loaded
            rulesLoaded = true
            rulesLoadError = nil
        } catch {
            guard !Task.isCancelled, core.configPath == path else { return }
            rulesLoadError = "无法读取规则：\(error.localizedDescription)"
        }
    }

    private func check() {
        guard !testing else { return }
        let submitted = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !submitted.isEmpty else { return }
        result = nil
        error = nil
        if core.state != .running {
            testing = true
            let path = core.configPath
            Task {
                defer { testing = false }
                await load()
                guard core.configPath == path, target.trimmingCharacters(in: .whitespacesAndNewlines) == submitted else { return }
                offline = true
                guard rulesLoadError == nil else { error = rulesLoadError; return }
                if let hit = RuleMatcher.match(submitted, in: rules) {
                    result = RouteResult(target: submitted, rule: hit.matchKey, policy: hit.policy, outbound: hit.policy)
                } else { error = "没有规则命中这个目标，且配置里没有 FINAL 规则" }
            }
            return
        }
        offline = false
        testing = true
        Task {
            defer { testing = false }
            do {
                let answer = try await core.route(submitted)
                if target.trimmingCharacters(in: .whitespacesAndNewlines) == submitted { result = answer; error = nil }
            } catch {
                if target.trimmingCharacters(in: .whitespacesAndNewlines) == submitted { result = nil; self.error = "规则测试失败\n\(error.localizedDescription)" }
            }
        }
    }
}

/// Offline rule matching for the common rule types, used while the core is stopped.
/// Types it can't judge without the core (GEOIP, PROCESS-NAME, …) are skipped.
enum RuleMatcher {
    static func match(_ target: String, in rules: [RuleRow]) -> RuleRow? {
        let host = hostPart(target).lowercased()
        for r in rules {
            let v = r.value.lowercased()
            switch r.type.uppercased() {
            case "DOMAIN": if host == v { return r }
            case "DOMAIN-SUFFIX": if host == v || host.hasSuffix("." + v) { return r }
            case "DOMAIN-KEYWORD": if host.contains(v) { return r }
            case "IP-CIDR": if let ip = ipv4(host), let (net, bits) = cidr(v), bits <= 32, bits == 0 || (ip ^ net) >> (32 - bits) == 0 { return r }
            case "FINAL": return r
            default: continue
            }
        }
        return nil
    }

    private static func hostPart(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("["), let end = t.firstIndex(of: "]") { return String(t[t.index(after: t.startIndex)..<end]) }
        if t.filter({ $0 == ":" }).count == 1, let c = t.lastIndex(of: ":"), Int(t[t.index(after: c)...]) != nil {
            return String(t[..<c]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func ipv4(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let p = parts.compactMap { UInt32($0) }
        guard p.count == 4, p.allSatisfy({ $0 < 256 }) else { return nil }
        return p.reduce(0) { $0 << 8 | $1 }
    }

    private static func cidr(_ s: String) -> (UInt32, UInt32)? {
        let parts = s.split(separator: "/")
        guard parts.count == 2, let ip = ipv4(String(parts[0])), let bits = UInt32(parts[1]) else { return nil }
        return (ip, bits)
    }
}

// MARK: logs
