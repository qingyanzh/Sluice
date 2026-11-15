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
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "square.and.pencil", title: section == "Rule" ? "批量编辑规则" : "批量编辑策略组",
                        detail: "已选 \(count) 项；只改打开的项，其他内容保持原样")
            VStack(alignment: .leading, spacing: 14) {
                if section == "Rule" {
                    field("修改策略", enabled: $changePolicy) {
                        SheetPicker(selection: $policy, choices: policies.map { SheetChoice(value: $0, title: subscriptionNodeLabel($0)) })
                    }
                    field("修改选项", enabled: $changeOptions) {
                        TextField("留空会清除所选规则的选项", text: $options).textFieldStyle(.sheetCode)
                    }
                } else {
                    field("修改类型", enabled: $changeType) {
                        SheetPicker(selection: $groupType, choices: [
                            SheetChoice(value: "select", title: "手动选择", icon: "hand.tap"),
                            SheetChoice(value: "url-test", title: "自动测速", icon: "bolt"),
                            SheetChoice(value: "fallback", title: "故障转移", icon: "arrow.triangle.branch"),
                            SheetChoice(value: "load-balance", title: "负载均衡", icon: "scale.3d"),
                            SheetChoice(value: "smart", title: "智能策略", icon: "sparkles"),
                        ])
                    }
                    field("修改测速地址", enabled: $changeURL) {
                        TextField("留空使用默认地址", text: $url).textFieldStyle(.sheet)
                    }
                    field("修改测试间隔（秒）", enabled: $changeInterval) {
                        TextField("留空使用默认间隔", text: $interval).textFieldStyle(.sheet)
                    }
                }
            }
            SheetFooter(error: error, primary: "更新草稿", enabled: !patch.isEmpty, cancel: { dismiss() }) {
                if let failure = apply(patch) { error = failure } else { dismiss() }
            }
        }
        .padding(28).fittedSheet(width: 560)
    }

    /// One field to change: a switch says whether to change it, the control below what to.
    private func field<Content: View>(_ title: String, enabled: Binding<Bool>, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L(title)).font(DS.label).foregroundStyle(enabled.wrappedValue ? DS.ink : DS.ink2)
                Spacer()
                Toggle("", isOn: enabled).toggleStyle(.switch).controlSize(.small).labelsHidden().tint(DS.accent)
            }
            content().disabled(!enabled.wrappedValue).opacity(enabled.wrappedValue ? 1 : 0.55)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14).groupedCard()
    }
}
