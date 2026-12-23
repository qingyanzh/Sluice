import AppKit
import Charts
import ServiceManagement
import SwiftUI

// Shared labels and controls for sheets. Input backgrounds,
// focus rings, menus, disabled states and keyboard traversal all come from the system.

/// Header shared by every sheet: an accent tile, a title and one line on what to do; a
/// count or state may sit at the trailing edge.
struct SheetHeader: View {
    let icon: String
    let title: String
    let detail: String
    var trailing: String? = nil
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: icon, on: true, size: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(L(title)).font(DS.toolbarTitle)
                Text(L(detail)).font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
            if let trailing {
                Spacer(minLength: 12)
                Text(trailing).font(DS.body.monospacedDigit()).foregroundStyle(DS.ink2).padding(.top, 4)
            }
        }
    }
}

/// The label above a control in a sheet.
struct SheetLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(L(text)).font(DS.footnote).foregroundStyle(DS.ink2) }
}

extension View {
    /// Carries input validity to the shared system field style. The error itself stays beside
    /// the input, as text, instead of replacing the system's focus ring with a coloured border.
    func sheetInvalid(_ invalid: Bool) -> some View {
        environment(\.sheetInputInvalid, invalid)
    }
}

private struct SheetInputInvalidKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var sheetInputInvalid: Bool {
        get { self[SheetInputInvalidKey.self] }
        set { self[SheetInputInvalidKey.self] = newValue }
    }
}

/// A system input, optionally monospaced for addresses and other machine values.
struct SheetTextFieldStyle: TextFieldStyle {
    var code = false
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration.modifier(SheetTextInput(code: code))
    }
}

private struct SheetTextInput: ViewModifier {
    let code: Bool
    @Environment(\.sheetInputInvalid) private var invalid
    @Environment(\.onFormCard) private var onFormCard

    func body(content: Content) -> some View {
        Group {
            if onFormCard { content.modifier(FormCardField()) } else { content.textFieldStyle(.roundedBorder) }
        }
        .font(code ? DS.code : DS.body)
        .accessibilityHint(invalid ? L("输入无效") : "")
    }
}

/// A field on a form's white card: the system's rounded field drew
/// the text background, near black in dark mode, a hole in the lighter card. Drawn here instead:
/// the card's tone one step up, the separator's edge, the system's focus colour as the ring.
struct FormCardField: ViewModifier {
    /// From the field's edge to its words.
    static let inset: CGFloat = 8
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous)
        // The typed value is editable, so it reads in `ink`. Set here, nearest the text:
        // a row's value side gives `ink2` to read-only values and would otherwise reach the field.
        content.textFieldStyle(.plain)
            .foregroundStyle(enabled ? DS.ink : DS.inkFaint)
            .focused($focused)
            .padding(.horizontal, Self.inset).padding(.vertical, 4)
            .background(DS.formField, in: shape)
            .overlay(shape.strokeBorder(focused ? SystemMark.focus : DS.fieldStroke, lineWidth: focused ? 2 : 1))
    }
}

/// Any text field in a `WideForm` that names no style of its own. Styles are applied on the main
/// actor; the protocol predates that annotation, hence `@preconcurrency`.
@MainActor struct FormCardFieldStyle: @preconcurrency TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View { configuration.modifier(FormCardField()) }
}

extension EnvironmentValues {
    /// Inside a `WideForm` card: fields draw as `FormCardField`.
    @Entry var onFormCard = false
}

extension TextFieldStyle where Self == SheetTextFieldStyle {
    static var sheet: SheetTextFieldStyle { SheetTextFieldStyle() }
    static var sheetCode: SheetTextFieldStyle { SheetTextFieldStyle(code: true) }
}

/// One choice in a `SheetPicker`: what it sets, its name, and optionally an icon and the
/// section of the menu it appears under.
struct SheetChoice<Value: Hashable> {
    let value: Value
    let title: String
    var icon: String? = nil
    var section: String? = nil
    /// One line on what the choice does, shown with the selected value and in menu help.
    var detail: String? = nil
}

/// The system popup owns selection, focus, keyboard traversal and the disabled appearance.
/// A choice's explanation is available in help and under the current choice when it has one.
struct SheetPicker<Value: Hashable>: View {
    var label: String? = nil
    @Binding var selection: Value
    let choices: [SheetChoice<Value>]
    var placeholder = "未选择"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let label { SheetLabel(label) }
            ThemePicker(title: L(label ?? placeholder), selection: $selection,
                        choices: choices.map { ThemeChoice(value: $0.value, title: L($0.title), icon: $0.icon, section: $0.section.map(L),
                                                           help: L($0.detail ?? $0.title)) },
                        placeholder: L(placeholder))
            if let detail = choices.first(where: { $0.value == selection })?.detail {
                Text(L(detail)).font(DS.footnote).foregroundStyle(DS.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A labelled system input; multiline values grow with their text up to eight lines.
struct SheetField: View {
    let label: String
    let prompt: String
    @Binding var text: String
    var multiline = false
    /// The text as the system's secure field draws it (a hidden subscription address, `PrivacyDisplay`):
    /// still pasted and edited, never shown.
    var secure = false
    /// The sheet opens with the keyboard here; otherwise the system gives it to the first control.
    var startsFocused = false
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SheetLabel(label)
            if secure {
                SecureField(L(label), text: $text, prompt: Text(L(prompt)).foregroundStyle(DS.ink2)).accessibilityLabel(L(label))
                    .textFieldStyle(.sheet)
            } else if multiline {
                // The code face for what is typed only: the prompt is words.
                TextField(L(label), text: $text, prompt: Text(L(prompt)).foregroundStyle(DS.ink2), axis: .vertical).accessibilityLabel(L(label))
                    .lineLimit(4...8).textFieldStyle(SheetTextFieldStyle(code: !text.isEmpty))
            } else {
                TextField(L(label), text: $text, prompt: Text(L(prompt)).foregroundStyle(DS.ink2)).accessibilityLabel(L(label))
                    .textFieldStyle(.sheet).focused($focused)
                    // Not in `onAppear`: the sheet's window then gives the keyboard away once more.
                    .task { if startsFocused { focused = true } }
            }
        }
    }
}

/// The button that leaves a dialog as it was, by Esc too. Its word says what leaving does: 取消
/// where what was typed or chosen is dropped, 关闭 where the dialog's action can be run again and
/// again and has taken effect already, 完成 (`SheetDoneFooter`) where there was only something to see.
struct SheetCancelButton: View {
    var title = "取消"
    let action: () -> Void
    var body: some View { Button(L(title), action: action).keyboardShortcut(.cancelAction).glassButton() }
}

/// The one button a dialog is for, by Return too (multi-line editors keep Return).
struct SheetMainButton: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) { self.title = title; self.action = action }
    var body: some View { Button(L(title), action: action).keyboardShortcut(.defaultAction).glassButton(prominent: true) }
}

/// A dialog's last line: what belongs to the whole dialog at the left, then at the right 取消 and,
/// last, the main button.
struct SheetButtons<Leading: View, Buttons: View>: View {
    @ViewBuilder let leading: Leading
    @ViewBuilder let buttons: Buttons
    var body: some View {
        HStack(spacing: DS.inline) {
            leading
            Spacer(minLength: DS.inline)
            buttons
        }
    }
}

/// Sheet footer: an error line if any, then cancel and the primary action.
struct SheetFooter<Leading: View>: View {
    let error: String?
    var example: String?
    let primary: String
    let enabled: Bool
    var cancelEnabled = true
    /// 关闭 for a dialog whose action leaves it open (`SheetCancelButton`).
    var cancelTitle = "取消"
    /// The action deletes: red words and no Return, as in every question that deletes
    /// (`Confirmation.ask`).
    var destructive = false
    let cancel: () -> Void
    let action: () -> Void
    @ViewBuilder let leading: Leading
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error { ErrorText(raw: error, example: example) }
            SheetButtons { leading } buttons: {
                SheetCancelButton(title: cancelTitle, action: cancel).disabled(!cancelEnabled)
                if destructive { Button(L(primary), role: .destructive, action: action).glassButton().disabled(!enabled) }
                else { SheetMainButton(primary, action: action).disabled(!enabled) }
            }
        }
    }
}

extension SheetFooter where Leading == EmptyView {
    init(error: String?, example: String? = nil, primary: String, enabled: Bool, cancelEnabled: Bool = true, cancelTitle: String = "取消", destructive: Bool = false, cancel: @escaping () -> Void, action: @escaping () -> Void) {
        self.init(error: error, example: example, primary: primary, enabled: enabled, cancelEnabled: cancelEnabled, cancelTitle: cancelTitle, destructive: destructive, cancel: cancel, action: action) { EmptyView() }
    }
}

/// The footer of a dialog that only shows something: one button that closes it, by Return or Esc.
struct SheetDoneFooter: View {
    let done: () -> Void
    var body: some View {
        SheetButtons {} buttons: { SheetMainButton("完成", action: done) }
            // Esc too: an invisible button (a hidden one takes no shortcut).
            .background { Button("", action: done).keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true) }
    }
}

extension View {
    /// The edges of a footer under a list that runs to the dialog's own.
    func sheetFooterEdges() -> some View { padding(.horizontal, DS.sheetInset).padding(.top, DS.gap).padding(.bottom, DS.sheetInset) }
}

/// "添加节点": pasted share links, node lines, or a Clash/sing-box snippet, read by the
/// core (`sluice import-nodes`) into the node library. Shows what was added and why
/// anything was skipped.
struct AddNodeSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var error: String?
    @State private var busy = false
    @State private var result: (added: [String], skipped: [SkippedNode])?
    /// Pasted nodes, or a program of the user's (`ExternalNode`).
    enum Way: Hashable { case paste, external }
    @State private var way = Way.paste

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: Symbols.node, title: "添加节点",
                        detail: way == .paste ? "粘贴分享链接、代理行，或 Clash、sing-box 的节点片段，支持多条。节点存入节点库，由所有配置共用"
                                              : "运行自定义代理程序作为节点。节点存入节点库，由所有配置共用")
            GlassSegmented(options: [(Way.paste, "粘贴节点", nil), (.external, "外部程序", nil)], selection: $way)
                .frame(width: 240).accessibilityLabel("添加方式").disabled(busy)
            if way == .external {
                ExternalNodeForm(original: nil, done: { dismiss() }, cancel: { dismiss() })
            } else {
                pasteForm
            }
        }
        .fittedSheet(width: 600).disabled(busy)
    }

    private var pasteForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .bottom) {
                SheetField(label: "节点", prompt: "例如 trojan://… 或 HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=…",
                           text: $input, multiline: true)
                Button("从文件读取…", action: chooseFile).glassButton()
            }
            if let result {
                VStack(alignment: .leading, spacing: 8) {
                    if !result.added.isEmpty {
                        Label { Text(String(format: L("已添加 %lld 个：%@"), result.added.count, result.added.prefix(8).joined(separator: L("、")))).font(DS.body) }
                            icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(Verdict.ok.color) }
                    }
                    ForEach(Array(result.skipped.prefix(8).enumerated()), id: \.offset) { _, node in
                        Label { Text("\(node.name)：\(node.explanation)").font(DS.body).foregroundStyle(DS.ink2) }
                            icon: { Image(systemName: node.kept ? "info.circle.fill" : Verdict.attention.mark).foregroundStyle(node.kept ? DS.ink2 : Verdict.attention.color) }
                    }
                    if result.skipped.contains(where: { $0.key == SkippedNode.externalKey }) {
                        Button("改用“外部程序”添加") { way = .external }.inlineLink()
                    }
                    if result.skipped.count > 8 { Text(String(format: L("另有 %lld 条"), result.skipped.count - 8)).font(DS.body).foregroundStyle(DS.ink2) }
                }
            }
            SheetFooter(error: error, example: "HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=密码",
                        primary: busy ? L("正在读取…") : result == nil ? L("添加") : L("完成"), enabled: !busy && (!input.isEmpty || result != nil), cancel: { dismiss() }) {
                if result != nil, input.isEmpty { dismiss(); return }
                busy = true
                Task {
                    let outcome = await core.addManualNodes(from: input)
                    busy = false
                    error = outcome.error
                    if outcome.error == nil {
                        result = (outcome.added, outcome.skipped)
                        if outcome.skipped.isEmpty { dismiss() } else { input = "" }
                    }
                }
            }
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Off the main thread and bounded: a huge file or a slow volume must not freeze the
        // window. Node lists are small; anything over 8 MB is not one.
        Task {
            let text = await Task.detached { () -> String? in
                guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8 << 20 else { return nil }
                return try? String(contentsOf: url, encoding: .utf8)
            }.value
            if let text { input = text }
        }
    }
}

/// "添加订阅": checked before it is saved (nodes, what cannot be used, traffic), then
/// added to the node library for every profile. The same address and User-Agent is the
/// subscription already there.
struct AddSubscriptionSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var exclude = ""
    @State private var userAgent = ""
    @State private var intervalHours = 24
    @State private var error: String?
    @State private var saving = false
    @State private var busy = false
    /// The checked subscription, for the address and User-Agent it was checked with.
    @State private var preview: (url: String, userAgent: String, status: SubscriptionStatus)?

    private var checked: Bool { preview?.url == url.trimmingCharacters(in: .whitespaces) && preview?.userAgent == userAgent.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "link", title: "添加订阅", detail: "支持节点列表和 Clash、Surge、sing-box 完整配置，仅导入节点及流量和到期信息。订阅存入节点库，由所有配置共用")
            SheetField(label: "订阅地址", prompt: "https://… 或 file://…", text: $url)
            if url.trimmingCharacters(in: .whitespaces).hasPrefix("file://") {
                Text("本地文件将复制到 Sluice 的配置文件夹并使用该副本；修改原文件不会生效")
                    .font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "名称", prompt: "留空使用地址的主机名", text: $name)
                SheetField(label: "排除节点（正则，可选）", prompt: "例如 到期|官网|倍率", text: $exclude)
            }
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "User-Agent（可选）", prompt: "留空使用默认值", text: $userAgent)
                SubscriptionIntervalPicker(hours: $intervalHours)
            }
            if let preview, checked {
                let status = preview.status
                VStack(alignment: .leading, spacing: 8) {
                    Label { Text(String(format: L("%lld 个节点"), status.nodeCount)).font(DS.bodyStrong) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(Verdict.ok.color) }
                    if let used = status.used, let total = status.total {
                        Text(String(format: L("已用 %@ / %@"), SubscriptionFormat.bytes(used), SubscriptionFormat.bytes(total))).font(DS.body).foregroundStyle(DS.ink2)
                    }
                    if let expiry = status.expiryDate { Text(SubscriptionFormat.expiry(expiry)).font(DS.body).foregroundStyle(DS.ink2) }
                    if !status.leftOut.isEmpty {
                        Text(String(format: L("%lld 个节点无法使用：%@"), status.leftOut.count, Array(Set(status.leftOut.map(\.explanation))).sorted().joined(separator: L("；"))))
                            .font(DS.body).foregroundStyle(Verdict.attention.color)
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            }
            // Saving writes the shared node library and cannot be called back: no cancelling
            // (button, Esc or closing the sheet) once it started. Checking only reads.
            SheetFooter(error: error, primary: saving ? L("正在添加…") : busy ? L("正在检查…") : checked ? L("添加") : L("检查订阅"),
                        enabled: !busy && !url.trimmingCharacters(in: .whitespaces).isEmpty,
                        cancelEnabled: !saving, cancel: { dismiss() }) {
                busy = true
                saving = checked
                Task {
                    defer { busy = false; saving = false }
                    if !checked {
                        error = nil
                        do {
                            let submittedURL = url.trimmingCharacters(in: .whitespaces)
                            let submittedAgent = userAgent.trimmingCharacters(in: .whitespaces)
                            let status = try await core.previewSubscription(url: submittedURL, userAgent: submittedAgent)
                            preview = (submittedURL, submittedAgent, status)
                            if let failure = status.lastError { error = failure; preview = nil }
                            else if status.nodeCount == 0 { error = L("此订阅中无可用节点") }
                        } catch { self.error = error.localizedDescription }
                        return
                    }
                    let added = await core.addLibrarySubscription(name: name, url: url, filter: exclude, userAgent: userAgent, intervalHours: intervalHours)
                    error = added.error
                    if added.error == nil { dismiss() }
                }
            }
        }
        .fittedSheet(width: 600)
        .disabled(saving).interactiveDismissDisabled(saving)
    }
}
