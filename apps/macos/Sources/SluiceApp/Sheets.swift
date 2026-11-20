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
        content.textFieldStyle(.plain).focused($focused)
            .font(code ? .system(size: 13, design: .monospaced) : DS.label)
            .padding(.horizontal, 12).frame(minHeight: sheetControlHeight)
            .sheetWell(focused: focused)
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

    var body: some View {
        let current = choices.first { $0.value == selection }
        VStack(alignment: .leading, spacing: 6) {
            if let label { SheetLabel(label) }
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
                    TextField("", text: $text, prompt: Text(L(prompt)).foregroundStyle(DS.ink3), axis: .vertical).lineLimit(4...8)
                        .focused($focused).accessibilityLabel(L(label))
                        .font(DS.codeField)
                } else {
                    TextField("", text: $text, prompt: Text(L(prompt)).foregroundStyle(DS.ink3))
                        .focused($focused).accessibilityLabel(L(label))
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
                Button(primary, action: action).disabled(!enabled).glassButton(prominent: true)
            }
        }
    }
}

struct AddNodeSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "server.rack", title: "添加节点",
                        detail: "支持 SOCKS5、HTTP(S)、SS、Trojan、VMess、VLESS、AnyTLS 和 Hysteria2 分享链接或代理配置")
            SheetField(label: "分享链接或代理行", prompt: "例如 HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=…",
                       text: $input, multiline: true)
            SheetFooter(error: error, example: "HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=你的密码",
                        primary: busy ? "检查中…" : "添加", enabled: !busy && !input.isEmpty, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.addNode(input)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(28).fittedSheet(width: 540)
    }
}

struct AddSubscriptionSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var filter = ""
    @State private var userAgent = ""
    @State private var intervalHours = 24
    @State private var error: String?
    @State private var busy = false
    @State private var shared = true
    @State private var library: [SubscriptionSource] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "link", title: "添加订阅", detail: "只导入节点与流量、到期信息")
            SheetField(label: "订阅地址", prompt: "https://…", text: $url)
            let used = Set(SubscriptionSource.all(in: core.readConfig(), statuses: [], library: library).map(\.name))
            let available = library.filter { !used.contains($0.name) }
            if !available.isEmpty {
                Menu("从订阅库选择") {
                    ForEach(available, id: \.name) { entry in
                        Button(entry.name) {
                            url = entry.url; name = entry.name; userAgent = entry.userAgent
                            intervalHours = max(1, entry.intervalSeconds / 3600); shared = true
                        }
                    }
                }
                .glassMenu().fixedSize()
                .appHelp("订阅库里的订阅可以在多份配置中使用，地址只需保存一次")
            }
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "名称", prompt: "Subscription", text: $name)
                SheetField(label: "节点过滤（正则，可选）", prompt: "例如 香港|HK", text: $filter)
            }
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "User-Agent（可选）", prompt: "留空使用默认值", text: $userAgent)
                SubscriptionIntervalPicker(hours: $intervalHours)
            }
            Toggle("存入订阅库，其他配置也能使用", isOn: $shared)
                .appHelp("订阅库保存地址、User-Agent 和更新间隔，修改一次，使用它的配置都会生效；节点过滤只属于这份配置")
            SheetFooter(error: error, primary: busy ? "下载中…" : "添加", enabled: !busy && !url.isEmpty, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.addSubscription(name: name, url: url, filter: filter, userAgent: userAgent, intervalHours: intervalHours, shared: shared)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(28).fittedSheet(width: 560)
        .onAppear { library = core.subscriptionLibrary.entries }
    }
}

// MARK: requests
