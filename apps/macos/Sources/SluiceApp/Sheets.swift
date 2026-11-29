import AppKit
import Charts
import ServiceManagement
import SwiftUI

// Every dialog is built from these parts, so they read as one family (docs/design-language.md,
// "Dialogs"): `SheetHeader` on top, `SheetLabel` over each control, text on a `sheetWell()`
// (`SheetField`, or any TextField with `.textFieldStyle(.sheet)`), choices in a `SheetPicker`
// of the same height, and `SheetFooter` at the bottom. No native bordered fields or pop-ups.

/// Header shared by every sheet: an accent tile, a title and one line on what to do; a
/// count or state may sit at the trailing edge.
struct SheetHeader: View {
    let icon: String
    let title: String
    let detail: String
    var trailing: String? = nil
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: icon, on: true, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(L(title)).font(DS.sheetTitle)
                Text(L(detail)).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
            if let trailing {
                Spacer(minLength: 12)
                Text(trailing).font(DS.small.monospacedDigit()).foregroundStyle(DS.ink2).padding(.top, 4)
            }
        }
    }
}

/// The label above a control in a sheet.
struct SheetLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(L(text)).font(DS.caption).foregroundStyle(DS.ink2) }
}

/// Height of every single-line control in a sheet: fields and pickers line up.
let sheetControlHeight: CGFloat = 38

extension View {
    /// Shared input surface; focus belongs to the actual field or menu, never this decoration.
    func sheetWell(focused: Bool = false) -> some View {
        modifier(SheetWell(focused: focused))
    }

    /// Set only when a validation message identifies this particular input.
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

private struct SheetWell: ViewModifier {
    let focused: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.sheetInputInvalid) private var invalid
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    private var emphasized: Bool { enabled && (focused || invalid) }
    private var edge: Color {
        guard enabled else { return DS.fieldStroke.opacity(0.6) }
        if invalid { return DS.fail.opacity(0.85) }
        if focused { return DS.accent.opacity(0.85) }
        return hovered || contrast == .increased ? DS.fieldHoverStroke : DS.fieldStroke
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)
        content
            .opacity(enabled ? 1 : 0.55)
            .wellSurface(DS.field.opacity(enabled ? 1 : 0.6), in: shape)
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [DS.fieldHighlight, .clear],
                                                  startPoint: .top, endPoint: .center), lineWidth: 1)
                    .allowsHitTesting(false)
                shape.strokeBorder(edge, lineWidth: emphasized || contrast == .increased ? 1.25 : 0.75)
                    .allowsHitTesting(false)
            }
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: focused)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: invalid)
    }
}

/// A text field drawn like `SheetField`, for fields laid out by hand (in rows, with a prompt).
struct SheetTextFieldStyle: TextFieldStyle {
    /// Monospaced, for values that are code (rule values, options, addresses).
    var code = false
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration.modifier(SheetTextInput(code: code))
    }
}

private struct SheetTextInput: ViewModifier {
    let code: Bool
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        let font = code ? Font.system(size: 13, design: .monospaced) : DS.label
        content.textFieldStyle(.plain).focused($focused)
            .font(font)
            .padding(.horizontal, 12).frame(minHeight: sheetControlHeight)
            .sheetWell(focused: focused)
            // A `QuietTextField` draws its resting prompt over the styled field: it takes the
            // text's inset and font from here, so the prompt sits where typed text starts.
            .preference(key: FieldPromptLayout.self, value: FieldPromptLayout.Layout(leading: 12, font: font))
    }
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
    /// One line on what the choice does. Choices with details open a list instead of a menu,
    /// so each option can say when to pick it.
    var detail: String? = nil
}

/// The input surface owns disabled styling; the native plain style would dim it a second time.
private struct SheetPickerButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// A choice in a sheet, drawn like the fields beside it (the same well and height), opening
/// a menu of the choices, grouped by section when they have one.
struct SheetPicker<Value: Hashable>: View {
    @FocusState private var focused: Bool
    var label: String? = nil
    @Binding var selection: Value
    let choices: [SheetChoice<Value>]
    var placeholder = "请选择"

    @State private var listing = false

    var body: some View {
        let current = choices.first { $0.value == selection }
        VStack(alignment: .leading, spacing: 6) {
            if let label { SheetLabel(label) }
            if choices.contains(where: { $0.detail != nil }) {
                Button { listing.toggle() } label: { well(current) }
                    .buttonStyle(SheetPickerButtonStyle())
                    .focused($focused)
                    .solidPopover(isPresented: $listing, arrowEdge: .bottom) {
                        SheetChoiceList(choices: choices, selection: selection) { selection = $0; listing = false }
                    }
                    .accessibilityLabel(L(label ?? placeholder))
                    .accessibilityValue(current.map { L($0.title) } ?? "")
            } else {
                menu(current)
            }
        }
    }

    private func well(_ current: SheetChoice<Value>?) -> some View {
        HStack(spacing: 8) {
            if let icon = current?.icon { Image(systemName: icon).font(.system(size: 13)).foregroundStyle(DS.accent) }
            Text(current.map { L($0.title) } ?? L(placeholder)).font(DS.label)
                .foregroundStyle(current == nil ? DS.ink3 : DS.ink).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 6)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(DS.ink3)
        }
        .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: sheetControlHeight)
        .sheetWell(focused: focused)
        .contentShape(Rectangle())
    }

    private func menu(_ current: SheetChoice<Value>?) -> some View {
        Group {
            Menu {
                let sections = choices.map(\.section).reduce(into: [String?]()) { if !$0.contains($1) { $0.append($1) } }
                ForEach(sections.indices, id: \.self) { index in
                    if let title = sections[index] {
                        Section(L(title)) { items(in: sections[index]) }
                    } else {
                        items(in: nil)
                    }
                }
            } label: {
                well(current)
            }
            .menuStyle(.button).buttonStyle(SheetPickerButtonStyle()).menuIndicator(.hidden)
            .focused($focused)
            .accessibilityLabel(L(label ?? placeholder))
            .accessibilityValue(current.map { L($0.title) } ?? "")
        }
    }

    @ViewBuilder private func items(in section: String?) -> some View {
        ForEach(choices.indices.filter { choices[$0].section == section }, id: \.self) { index in
            let choice = choices[index]
            Button { selection = choice.value } label: {
                if choice.value == selection { Label(L(choice.title), systemImage: "checkmark") }
                else if let icon = choice.icon { Label(L(choice.title), systemImage: icon) }
                else { Text(L(choice.title)) }
            }
        }
    }
}

/// A labelled input on a soft well, used inside sheets.
struct SheetField: View {
    @FocusState private var focused: Bool
    let label: String
    let prompt: String
    @Binding var text: String
    var multiline = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SheetLabel(label)
            Group {
                if multiline {
                    // The field's own prompt: an input method's composition hides it (a label drawn
                    // over the field stayed under the pinyin being typed).
                    QuietTextField(text: $text, prompt: Text(L(prompt)), axis: .vertical, focus: $focused).lineLimit(4...8)
                        .accessibilityLabel(L(label))
                        .font(DS.codeField)
                } else {
                    QuietTextField(text: $text, prompt: Text(L(prompt)), focus: $focused)
                        .accessibilityLabel(L(label))
                        .frame(minHeight: sheetControlHeight - 18)
                }
            }
            .textFieldStyle(.plain)
            .font(DS.label)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .sheetWell(focused: focused)
        }
    }
}

/// Sheet footer: an error line if any, then cancel and the primary action.
struct SheetFooter: View {
    let error: String?
    var example: String?
    let primary: String
    let enabled: Bool
    var cancelEnabled = true
    let cancel: () -> Void
    let action: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error { ErrorText(raw: error, example: example) }
            HStack(spacing: 8) {
                Spacer()
                Button("取消", action: cancel).keyboardShortcut(.cancelAction).disabled(!cancelEnabled).glassButton()
                // Return confirms, Esc cancels, as in every Mac dialog (multi-line editors keep Return).
                Button(primary, action: action).keyboardShortcut(.defaultAction).disabled(!enabled).glassButton(prominent: true)
            }
        }
    }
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
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "server.rack", title: "添加节点",
                        detail: way == .paste ? "粘贴分享链接、代理行，或 Clash、sing-box 的节点片段，支持多条。节点存入节点库，由所有配置共用"
                                              : "运行自己的代理程序作为节点。节点存入节点库，由所有配置共用")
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
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .bottom) {
                SheetField(label: "节点", prompt: "例如 trojan://… 或 HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=…",
                           text: $input, multiline: true)
                Button("从文件读取…", action: chooseFile).glassButton()
            }
            if let result {
                VStack(alignment: .leading, spacing: 6) {
                    if !result.added.isEmpty {
                        Label { Text(String(format: L("已添加 %lld 个：%@"), result.added.count, result.added.prefix(8).joined(separator: L("、")))).font(DS.small) }
                            icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(DS.ok) }
                    }
                    ForEach(Array(result.skipped.prefix(8).enumerated()), id: \.offset) { _, node in
                        Label { Text("\(node.name)：\(node.explanation)").font(DS.small).foregroundStyle(DS.ink2) }
                            icon: { Image(systemName: node.kept ? "info.circle.fill" : "exclamationmark.circle.fill").foregroundStyle(node.kept ? DS.ink3 : DS.warn) }
                    }
                    if result.skipped.contains(where: { $0.key == SkippedNode.externalKey }) {
                        Button("改用“外部程序”添加") { way = .external }.inlineLink()
                    }
                    if result.skipped.count > 8 { Text(String(format: L("另有 %lld 条"), result.skipped.count - 8)).font(DS.small).foregroundStyle(DS.ink3) }
                }
            }
            SheetFooter(error: error, example: "HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=你的密码",
                        primary: busy ? L("读取中…") : result == nil ? L("添加") : L("完成"), enabled: !busy && (!input.isEmpty || result != nil), cancel: { dismiss() }) {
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
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "link", title: "添加订阅", detail: "支持节点列表和 Clash、Surge、sing-box 完整配置，仅导入节点及流量和到期信息。订阅存入节点库，由所有配置共用")
            SheetField(label: "订阅地址", prompt: "https://… 或 file://…", text: $url)
            if url.trimmingCharacters(in: .whitespaces).hasPrefix("file://") {
                Text("本地文件会复制到 Sluice 的配置文件夹，之后使用这份副本；修改原文件不会生效")
                    .font(DS.small).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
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
                VStack(alignment: .leading, spacing: 6) {
                    Label { Text(String(format: L("%lld 个节点"), status.nodeCount)).font(DS.smallStrong) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(DS.ok) }
                    if let used = status.used, let total = status.total {
                        Text(String(format: L("已用 %@ / %@"), SubscriptionFormat.bytes(used), SubscriptionFormat.bytes(total))).font(DS.small).foregroundStyle(DS.ink2)
                    }
                    if let expiry = status.expiryDate { Text(SubscriptionFormat.expiry(expiry)).font(DS.small).foregroundStyle(DS.ink2) }
                    if !status.skipped.isEmpty {
                        Text(String(format: L("%lld 个节点无法使用：%@"), status.skipped.count, Array(Set(status.skipped.map(\.explanation))).sorted().joined(separator: L("；"))))
                            .font(DS.small).foregroundStyle(DS.warn)
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            }
            // Saving writes the shared node library and cannot be called back: no cancelling
            // (button, Esc or closing the sheet) once it started. Checking only reads.
            SheetFooter(error: error, primary: saving ? L("添加中…") : busy ? L("检查中…") : checked ? L("添加") : L("检查订阅"),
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
                            else if status.nodeCount == 0 { error = L("这个订阅里没有可用的节点") }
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
        .interactiveDismissDisabled(saving)
    }
}

// MARK: requests

/// The choices of a `SheetPicker` whose options carry a detail: each row shows its icon, name
/// and what it does, the current one checked.
struct SheetChoiceList<Value: Hashable>: View {
    let choices: [SheetChoice<Value>]
    let selection: Value
    let choose: (Value) -> Void
    @State private var hovered: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(choices.indices, id: \.self) { index in
                let choice = choices[index]
                let on = choice.value == selection
                Button { choose(choice.value) } label: {
                    HStack(alignment: .top, spacing: 12) {
                        IconTile(symbol: choice.icon ?? "circle", on: on, size: 30).frame(width: 30, height: 30)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L(choice.title)).font(DS.label.weight(.semibold)).foregroundStyle(DS.ink)
                            if let detail = choice.detail {
                                Text(L(detail)).font(DS.caption).foregroundStyle(DS.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                            .foregroundStyle(DS.accent).opacity(on ? 1 : 0).padding(.top, 8)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .rowHighlight(selected: on, hovering: hovered == index, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? index : (hovered == index ? nil : hovered) }
            }
        }
        .padding(8)
        .frame(width: 380)
    }
}
