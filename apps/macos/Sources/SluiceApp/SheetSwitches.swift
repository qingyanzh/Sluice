import SwiftUI

// On/off choices in a dialog (docs/design-language.md, "Dialogs"): never checkboxes. Each
// choice is a settings row — the name, a grey line on what it does, the switch at the trailing
// edge — and related rows share one grouped card, parted by hairlines that start where the
// words start.

/// One on/off row in a dialog.
struct SheetSwitchRow: View {
    let title: String
    var detail: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L(title)).font(DS.label).foregroundStyle(DS.ink)
                if let detail {
                    Text(L(detail)).font(DS.caption).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            Toggle(L(title), isOn: $isOn).toggleStyle(.switch).controlSize(.small).labelsHidden().tint(DS.accent)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }
}

/// Switch rows (or any rows) on one grouped card, with inset hairlines between them.
struct SheetRowGroup<Content: View>: View {
    var label: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let label { SheetLabel(label) }
            VStack(spacing: 0) {
                _VariadicView.Tree(SheetRowDividers()) { content }
            }
            .groupedCard()
        }
    }
}

private struct SheetRowDividers: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        let last = children.last?.id
        ForEach(children) { child in
            child
            if child.id != last { Divider().padding(.leading, 16).opacity(0.6) }
        }
    }
}
