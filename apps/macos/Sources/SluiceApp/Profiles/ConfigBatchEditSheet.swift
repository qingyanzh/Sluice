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
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "square.and.pencil", title: section == "Rule" ? "批量编辑规则" : "批量编辑策略组",
                        detail: "已选 \(count) 项，仅修改已开启的项，其他内容保持不变")
            VStack(alignment: .leading, spacing: 12) {
                if section == "Rule" {
                    field("修改策略", enabled: $changePolicy) {
                        SheetPicker(selection: $policy, choices: policies.map { SheetChoice(value: $0, title: subscriptionNodeLabel($0)) })
                    }
                    field("修改选项", enabled: $changeOptions) {
                        TextField("留空将清除所选规则的选项", text: $options).accessibilityLabel(L("修改选项")).textFieldStyle(.sheetCode)
                    }
                } else {
                    field("修改类型", enabled: $changeType) {
                        SheetPicker(selection: $groupType, choices: [
                            SheetChoice(value: "select", title: "手动选择", icon: "checklist"),
                            SheetChoice(value: "url-test", title: "最低延迟", icon: "speedometer"),
                            SheetChoice(value: "fallback", title: "故障转移", icon: "list.number"),
                            SheetChoice(value: "load-balance", title: "负载均衡", icon: "scale.3d"),
                            SheetChoice(value: "smart", title: "智能策略", icon: "cpu"),
                        ])
                    }
                    field("修改延迟测试地址", enabled: $changeURL) {
                        TextField("留空使用默认地址", text: $url).accessibilityLabel(L("修改延迟测试地址")).textFieldStyle(.sheet)
                    }
                    field("修改测试间隔（秒）", enabled: $changeInterval) {
                        TextField("留空使用默认间隔", text: $interval).accessibilityLabel(L("修改测试间隔（秒）")).textFieldStyle(.sheet)
                    }
                }
            }
            SheetFooter(error: error, primary: "更新草稿", enabled: !patch.isEmpty, cancel: { dismiss() }) {
                if let failure = apply(patch) { error = failure } else { dismiss() }
            }
        }
        .fittedSheet(width: 560)
    }

    /// One field to change: a switch says whether to change it, the control below what to.
    private func field<Content: View>(_ title: String, enabled: Binding<Bool>, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L(title)).font(DS.body).foregroundStyle(enabled.wrappedValue ? DS.ink : DS.ink2)
                Spacer()
                Toggle("", isOn: enabled).sluiceSwitch().labelsHidden().tint(DS.accent)
            }
            content().disabled(!enabled.wrappedValue)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12).groupedCard()
    }
}
