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
            VStack(alignment: .leading, spacing: 6) {
                importPoint("link", "节点作为订阅导入，随来源自动更新")
                if nodesOnly {
                    importPoint("square.stack.3d.up", "创建可选节点的默认出口，来源的策略组和规则不导入")
                    importPoint("gearshape", "沿用本机网络与 DNS 设置，来源的其他设置不导入")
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
                if let issues = importIssueSummary(prepared.text) {
                    Label("部分项目未转换：\(issues)", systemImage: "exclamationmark.triangle")
                        .font(DS.small).foregroundStyle(DS.warn)
                }
            }
            SheetFooter(error: error, primary: busy ? "处理中…" : prepared == nil ? "读取并检查" : "创建配置", enabled: !busy && !source.isEmpty && !name.isEmpty,
                        cancel: { dismiss() }, action: submit)
        }
        .padding(28).fittedSheet(width: 600).disabled(busy).interactiveDismissDisabled(busy)
        .onChange(of: source) { prepared = nil; error = nil }
        .onChange(of: name) { prepared = nil; error = nil }
        .onChange(of: nodesOnly) { prepared = nil; error = nil }
    }

    private func importPoint(_ icon: String, _ text: String) -> some View {
        Label { Text(L(text)).font(DS.small).foregroundStyle(DS.ink2) } icon: {
            Image(systemName: icon).foregroundStyle(DS.accent).frame(width: 16)
        }
    }

    private func importIssueSummary(_ profile: String) -> String? {
        let prefix = "# sluice-import-issues: "
        guard let line = profile.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }),
              let data = String(line.dropFirst(prefix.count)).data(using: .utf8),
              let issues = try? JSONSerialization.jsonObject(with: data) as? [String: Int] else { return nil }
        let labels: [(String, String)] = [("node:", "节点"), ("group:missing-member", "组成员"),
                                          ("group:", "策略组"), ("rule:", "规则"), ("rule-provider:", "规则集")]
        let items = labels.compactMap { prefix, label in
            let count = issues.filter { $0.key.hasPrefix(prefix) && !(prefix == "group:" && $0.key == "group:missing-member") }.values.reduce(0, +)
            return count > 0 ? "\(label) \(count)" : nil
        }
        return items.isEmpty ? nil : items.joined(separator: "、")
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
                else { prepared = try await core.prepareProfileImport(source, name: name, nodesOnly: nodesOnly) }
            } catch { self.error = error.localizedDescription }
        }
    }
}
