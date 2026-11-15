import SwiftUI

struct ConfigBatchEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    let section: String
    let count: Int
    let policies: [String]
    let apply: (StructuredConfig.BatchPatch) -> String?
    @State private var changePolicy = false
    @State private var policy = "DIRECT"
    @State private var changeOptions = false
    @State private var options = ""
    @State private var changeType = false
    @State private var groupType = "select"
    @State private var changeURL = false
    @State private var url = ""
    @State private var changeInterval = false
    @State private var interval = "600"
    @State private var error: String?

    private var patch: StructuredConfig.BatchPatch {
        if section == "Rule" {
            return .init(policy: changePolicy ? policy : nil, options: changeOptions ? options : nil)
        }
        return .init(groupType: changeType ? groupType : nil, url: changeURL ? url : nil,
                     interval: changeInterval ? interval : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(section == "Rule" ? "批量编辑规则" : "批量编辑策略组").font(DS.title)
            Text("已选 \(count) 项；仅修改勾选的字段，其他内容保持原样")
                .font(DS.small).foregroundStyle(DS.ink2)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if section == "Rule" {
                        field("修改策略", enabled: $changePolicy) {
                            Picker("策略", selection: $policy) {
                                ForEach(policies, id: \.self) { Text($0).tag($0) }
                            }.labelsHidden()
                        }
                        field("修改选项", enabled: $changeOptions) {
                            TextField("留空会清除所选规则的选项", text: $options)
                        }
                    } else {
                        field("修改类型", enabled: $changeType) {
                            Picker("类型", selection: $groupType) {
                                Text("手动选择").tag("select")
                                Text("自动测速").tag("url-test")
                                Text("故障转移").tag("fallback")
                                Text("负载均衡").tag("load-balance")
                                Text("智能策略").tag("smart")
                            }.labelsHidden()
                        }
                        field("修改测速地址", enabled: $changeURL) {
                            TextField("留空使用默认地址", text: $url)
                        }
                        field("修改测试间隔（秒）", enabled: $changeInterval) {
                            TextField("留空使用默认间隔", text: $interval)
                        }
                    }
                }.textFieldStyle(.roundedBorder).padding(2)
            }.scrollBarRoom()
            if let error { ErrorText(raw: error) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).glassButton()
                Button("更新草稿") {
                    if let failure = apply(patch) { error = failure } else { dismiss() }
                }.keyboardShortcut(.defaultAction).glassButton(prominent: true).disabled(patch.isEmpty)
            }
        }
        .font(DS.label).padding(28)
        .resizableSheet(width: 580, minHeight: section == "Rule" ? 340 : 420,
                        idealHeight: section == "Rule" ? 380 : 460)
    }

    private func field<Content: View>(_ title: String, enabled: Binding<Bool>, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(title, isOn: enabled).toggleStyle(.checkbox)
            content().disabled(!enabled.wrappedValue).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
