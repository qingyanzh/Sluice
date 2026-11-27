import SwiftUI

struct ProblemNotice: Identifiable {
    let id: UUID
    let error: FriendlyError
}

/// Immediate attention for failures that can leave network settings unrestored.
///
/// Built like every other dialog (docs/design-language.md, "Dialogs"): the header in the
/// warning tone, what to do on one card, the raw error on a second card that can be copied,
/// then the footer. The sheet supplies its own margin.
struct ProblemNoticeView: View {
    let notice: ProblemNotice
    let dismiss: () -> Void
    let showLogs: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            remedy
            // The raw error takes the room the window has: no blank band under a short one, and a
            // long one scrolls inside its card down to the smallest window.
            if let detail = notice.error.detail { details(detail) } else { Spacer(minLength: 0) }
            HStack(spacing: 8) {
                Button("查看日志", systemImage: "doc.text.magnifyingglass", action: showLogs).glassButton()
                Spacer()
                Button("好", action: dismiss).keyboardShortcut(.defaultAction).glassButton(prominent: true)
            }
        }
        .resizableSheet(width: 600, minWidth: 460, minHeight: 360, idealHeight: 440)
    }

    /// `SheetHeader`'s layout with the tile in the warning tone: the dialog says something went
    /// wrong before a word is read.
    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: "exclamationmark.triangle", on: true, size: 36, tone: DS.warn)
            VStack(alignment: .leading, spacing: 3) {
                Text(notice.error.headline).font(DS.sheetTitle).fixedSize(horizontal: false, vertical: true)
                Text("Sluice 没能完成这一步，网络可能仍处于接管状态").font(DS.small).foregroundStyle(DS.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var remedy: some View {
        VStack(alignment: .leading, spacing: 8) {
            SheetLabel("排查与解决")
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "wrench.and.screwdriver").font(.system(size: 13, weight: .semibold)).foregroundStyle(DS.warn)
                Text(L(notice.error.hint ?? "请查看日志中的具体错误，或在设置中导出诊断信息"))
                    .font(DS.label).foregroundStyle(DS.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .groupedCard()
        }
    }

    private func details(_ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SheetLabel("错误详情")
                Spacer()
                Button {
                    copyText(detail)
                    withAnimation(DS.spring) { copied = true }
                } label: {
                    Label(copied ? L("已复制") : L("复制"), systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(DS.caption)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain).foregroundStyle(copied ? DS.ok : DS.accent)
                .actionHelp("复制详情", detail: "把完整的错误文字复制到剪贴板")
            }
            ScrollView {
                Text(verbatim: detail)
                    .font(DS.code).foregroundStyle(DS.ink2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(minHeight: 44, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .groupedCard()
        }
    }
}
