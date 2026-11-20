import AppKit
import SwiftUI

struct PreparedProfileImport {
    let text: String
    let nodes: Int
    let groups: Int
    let rules: Int
}

struct IndependentProfileImportSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var source = ""
    @State private var nodesOnly = false
    @State private var managed = true
    @State private var prepared: PreparedProfileImport?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "doc.badge.plus", title: "导入配置", detail: nodesOnly ? L("从订阅节点创建一份新配置") : L("导入节点、策略组和规则，生成一份新配置，当前配置保持不变"))
            SheetField(label: "配置名称", prompt: "例如 工作、旅行", text: $name)
            Text("导入的订阅默认使用相同名称，之后可在订阅页修改，原生配置保留已有订阅名称")
                .font(DS.small).foregroundStyle(DS.ink2)
            HStack(alignment: .bottom) {
                SheetField(label: "订阅或配置地址", prompt: "https://… 或 file://…", text: $source)
                Button("选择文件…", action: chooseFile).glassButton()
            }
            Toggle("仅导入节点", isOn: $nodesOnly)
                .appHelp("导入节点订阅，沿用本机网络设置，使用新的默认出口，不导入来源的 DNS、策略组和规则")
            if !nodesOnly {
                Toggle("策略组和规则随来源更新", isOn: $managed)
                    .appHelp("托管配置：每次更新订阅时重新读取来源的策略组和规则。关闭后只复制一次，之后可以自由编辑")
            }
            VStack(alignment: .leading, spacing: 6) {
                importPoint("link", "节点作为订阅导入，随来源自动更新")
                if nodesOnly {
                    importPoint("square.stack.3d.up", "创建可选节点的默认出口，来源的策略组和规则不导入")
                    importPoint("gearshape", "沿用本机网络与 DNS 设置，来源的其他设置不导入")
                } else if managed {
                    importPoint("square.stack.3d.up", "策略组和规则随来源更新；自己的规则写在 SUBSCRIPTION-RULES 之前或之后")
                    importPoint("gearshape", "监听端口和增强模式沿用本机，DNS 和 Host 随配置导入一次")
                } else {
                    importPoint("square.stack.3d.up", "策略组和规则复制为你自己的，可以随意编辑")
                    importPoint("gearshape", "监听端口和增强模式沿用本机，DNS、Host、重写设置随配置导入")
                }
            }
            if let prepared {
                HStack(spacing: 20) {
                    Text("\(prepared.nodes) 个节点")
                    Text("\(prepared.groups) 个策略组")
                    Text("\(prepared.rules) 条规则")
                }.font(DS.label).foregroundStyle(DS.accent)
                Text("检查通过，创建后可在配置列表中切换使用").font(DS.small).foregroundStyle(DS.ink2)
                let summary = ImportIssues(profile: prepared.text)
                if let lost = summary.lost {
                    Label("部分项目未转换：\(lost)", systemImage: "exclamationmark.triangle")
                        .font(DS.small).foregroundStyle(DS.warn)
                }
                if summary.degraded > 0 {
                    Text("\(summary.degraded) 项性能参数未使用，节点和策略组照常导入").font(DS.small).foregroundStyle(DS.ink2)
                }
            }
            SheetFooter(error: error, primary: busy ? "处理中…" : prepared == nil ? "读取并检查" : "创建配置", enabled: !busy && !source.isEmpty && !name.isEmpty,
                        cancel: { dismiss() }, action: submit)
        }
        .padding(28).fittedSheet(width: 600).disabled(busy).interactiveDismissDisabled(busy)
        .onChange(of: source) { prepared = nil; error = nil }
        .onChange(of: name) { prepared = nil; error = nil }
        .onChange(of: nodesOnly) { prepared = nil; error = nil }
        .onChange(of: managed) { prepared = nil; error = nil }
    }

    private func importPoint(_ icon: String, _ text: String) -> some View {
        Label { Text(L(text)).font(DS.small).foregroundStyle(DS.ink2) } icon: {
            Image(systemName: icon).foregroundStyle(DS.accent).frame(width: 16)
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.title = "选择配置或订阅文件"
        if panel.runModal() == .OK, let url = panel.url {
            source = url.absoluteString
            if name.isEmpty { name = url.deletingPathExtension().lastPathComponent }
        }
    }
    private func submit() {
        busy = true; error = nil
        Task {
            defer { busy = false }
            do {
                try ProfileStore.validateName(name)
                if let prepared { try await core.importProfile(name: name, text: prepared.text); dismiss() }
                else { prepared = try await core.prepareProfileImport(source, name: name, nodesOnly: nodesOnly, managed: managed && !nodesOnly) }
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// The importer's `# sluice-import-issues:` counters, grouped for the preview.
struct ImportIssues {
    let counts: [String: Int]

    init(profile: String) {
        let prefix = "# sluice-import-issues: "
        let line = profile.split(separator: "\n").first { $0.hasPrefix(prefix) }
        let data = line.flatMap { String($0.dropFirst(prefix.count)).data(using: .utf8) }
        counts = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Int] } ?? [:]
    }

    private func family(_ key: String) -> String { String(key.prefix { $0 != ":" }) }

    /// Items left out, by kind: "节点 2、策略组 1".
    var lost: String? {
        let labels: [(String, String)] = [("节点", "node"), ("组成员", "member"), ("策略组", "group"), ("订阅", "provider"), ("规则", "rule")]
        let kinds = counts.compactMap { key, count -> (String, Int)? in
            let family = family(key)
            guard !family.hasSuffix("-degraded") else { return nil }
            if key == "group:missing-member" { return ("member", count) }
            if family.hasPrefix("rule-provider") { return ("rule", count) }
            return ["node", "group", "provider", "rule"].first { family.hasPrefix($0) }.map { ($0, count) }
        }
        let items = labels.compactMap { label, kind in
            let count = kinds.filter { $0.0 == kind }.map(\.1).reduce(0, +)
            return count > 0 ? "\(label) \(count)" : nil
        }
        return items.isEmpty ? nil : items.joined(separator: "、")
    }

    /// Options left out that do not change where traffic goes.
    var degraded: Int { counts.filter { family($0.key).hasSuffix("-degraded") }.values.reduce(0, +) }

    var rules: Int? { counts["count:rules"] }
}
