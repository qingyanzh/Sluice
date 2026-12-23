import SwiftUI

struct ProblemNotice: Identifiable {
    let id: UUID
    let notice: AppNotice
}

/// Immediate attention for failures that can leave network settings unrestored.
///
/// Built like every other dialog: the header in the
/// warning tone, what to do on one card, the raw error on a second card that can be copied,
/// then the footer. The sheet supplies its own margin.
struct ProblemNoticeView: View {
    let notice: ProblemNotice
    let dismiss: () -> Void
    let showLogs: () -> Void
    @State private var copied = false
    /// The words masked by the choice made now (`PrivacyDisplay.redact`); the copy carries the mask.
    @PrivacySetting private var privacy

    var body: some View {
        Group {
            // The raw error takes the room the window has and scrolls inside its card; without one
            // the dialog is as tall as its words.
            if let detail = privacy.redact(notice.notice.detail) {
                content(detail).resizableSheet(width: 600, minWidth: 460, minHeight: 360, idealHeight: 440)
            } else { content(nil).fittedSheet(width: 480) }
        }
        // It reports; it holds nothing unsaved. A sheet refuses to let the app quit otherwise.
        .background(HostWindow { $0?.preventsApplicationTerminationWhenModal = false })
    }

    private func content(_ detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            remedy
            if let detail { details(detail) }
            HStack(spacing: 8) {
                Button("查看日志", systemImage: "doc.text.magnifyingglass", action: showLogs).glassButton()
                Spacer()
                Button("好", action: dismiss).keyboardShortcut(.defaultAction).glassButton(prominent: true)
            }
        }
    }

    /// `SheetHeader`'s layout with the tile in the warning tone: the dialog says something went
    /// wrong before a word is read.
    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: "exclamationmark.triangle", on: true, size: 36, tone: Verdict.attention.color)
            VStack(alignment: .leading, spacing: 4) {
                Text(privacy.redact(notice.notice.title)).font(DS.toolbarTitle).fixedSize(horizontal: false, vertical: true)
                Text("Sluice 未能完成此步骤，网络可能仍处于接管状态").font(DS.body).foregroundStyle(DS.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var remedy: some View {
        VStack(alignment: .leading, spacing: 8) {
            SheetLabel("排查与解决")
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                // An ordinary symbol, in the text's ink: the header's symbol already says how
                // serious it is.
                Image(systemName: "wrench.and.screwdriver").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink2)
                Text(privacy.redact(notice.notice.reason) ?? L("具体原因见错误详情与日志"))
                    .font(DS.body).foregroundStyle(DS.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(12)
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
                    withMotion(DS.spring) { copied = true }
                } label: {
                    Label(copied ? L("已拷贝") : L("拷贝"), systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(DS.footnote)
                        .contentTransition(.symbolEffect(.replace))
                }
                .inlineLink()
                .actionHelp("拷贝详情", detail: "将完整的错误信息复制到剪贴板")
            }
            ScrollView {
                Text(verbatim: detail)
                    .font(DS.codeStrong).foregroundStyle(DS.ink2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(minHeight: 36, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .groupedCard()
        }
    }
}
