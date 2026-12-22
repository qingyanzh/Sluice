import AppKit
import SluiceMenuKit
import SwiftUI

struct SubscriptionIntervalPicker: View {
    @Binding var hours: Int
    static let choices = [1, 3, 6, 12, 24, 72, 168]
    var body: some View {
        SheetPicker(label: "自动更新", selection: $hours,
                    choices: (Self.choices.contains(hours) ? Self.choices : (Self.choices + [hours]).sorted()).map { value in
                        SheetChoice(value: value, title: value % 24 == 0 ? "每 \(value / 24) 天" : "每 \(value) 小时")
                    })
    }
}

struct SubscriptionEditSheet: View {
    @Environment(Core.self) var core
    @PrivacySetting private var privacy
    @Environment(\.dismiss) private var dismiss
    let source: SubscriptionSource
    @State private var name = ""
    @State private var path = ""
    @State private var url = ""
    @State private var filter = ""
    @State private var userAgent = ""
    @State private var hours = 24
    @State private var error: String?
    @State private var busy = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "link", title: source.name, detail: L("修改后会立即重新下载订阅"))
            SheetField(label: "订阅名称", prompt: "例如 工作、旅行", text: $name)
            SheetField(label: "订阅地址", prompt: "https://…", text: $url, secure: privacy.isHidden(.subscription))
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "节点过滤（正则，可选）", prompt: "例如 香港|HK", text: $filter)
                SubscriptionIntervalPicker(hours: $hours)
            }
            SheetField(label: "User-Agent（可选）", prompt: "留空使用默认值", text: $userAgent)
            SheetFooter(error: error, primary: busy ? "正在保存…" : "保存", enabled: !busy && !url.isEmpty, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.editSubscription(source, url: url, filter: filter, userAgent: userAgent, intervalHours: hours, name: name, expectedPath: path)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .fittedSheet(width: 600).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear {
            name = source.name
            path = core.configPath
            url = source.url; filter = source.filter; userAgent = source.userAgent
            hours = max(1, source.intervalSeconds / 3600)
        }
    }
}

struct SubscriptionRenameSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    let source: SubscriptionSource
    @State private var name = ""
    @State private var path = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "pencil", title: "修改订阅名称", detail: L("同步更新策略组和规则中的引用，订阅地址保持不变"))
            SheetField(label: "订阅名称", prompt: source.name, text: $name)
            SheetFooter(error: error, primary: busy ? "正在保存…" : "保存名称", enabled: !busy && !name.isEmpty && name != source.name,
                        cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.renameSubscription(source, to: name, expectedPath: path)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }.fittedSheet(width: 540).disabled(busy).interactiveDismissDisabled(busy)
            .onAppear { name = source.name; path = core.configPath }
    }
}

/// Editing a library subscription's source for every profile that uses it.
struct LibrarySubscriptionEditSheet: View {
    @Environment(Core.self) var core
    @PrivacySetting private var privacy
    @Environment(\.dismiss) private var dismiss
    let source: SubscriptionSource
    @State private var url = ""
    @State private var exclude = ""
    @State private var userAgent = ""
    @State private var hours = 24
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "link", title: source.name, detail: "节点库中的订阅，修改对所有配置生效，保存后重新下载")
            SheetField(label: "订阅地址", prompt: "https://…", text: $url, secure: privacy.isHidden(.subscription))
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "排除节点（正则，可选）", prompt: "例如 到期|官网|倍率", text: $exclude)
                SubscriptionIntervalPicker(hours: $hours)
            }
            SheetField(label: "User-Agent（可选）", prompt: "留空使用默认值", text: $userAgent)
            SheetFooter(error: error, primary: busy ? "正在保存…" : "保存", enabled: !busy && !url.isEmpty && core.canChangeProfile, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.editLibrarySubscription(source.name, url: url, exclude: exclude, userAgent: userAgent, intervalHours: hours)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .fittedSheet(width: 600).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear {
            url = source.url; userAgent = source.userAgent; hours = max(1, source.intervalSeconds / 3600)
            exclude = ConfigText.lines(of: "Subscription", in: core.nodeLibrary.read())
                .first { $0.split(separator: "=", maxSplits: 1).first.map { StructuredConfig.trim(String($0)) } == source.name }
                .flatMap { line in StructuredConfig.Group(line: "\(source.name) = select, " + (line.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""))?.parameter("policy-regex-exclude") }?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"")) ?? ""
        }
    }
}
