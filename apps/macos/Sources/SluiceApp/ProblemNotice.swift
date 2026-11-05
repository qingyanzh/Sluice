import SwiftUI

struct ProblemNotice: Identifiable {
    let id: UUID
    let error: FriendlyError
}

/// One shared sheet for failures from the window, menu bar and automatic recovery.
struct ProblemNoticeView: View {
    let notice: ProblemNotice
    let dismiss: () -> Void
    let showLogs: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(notice.error.headline, systemImage: "exclamationmark.triangle.fill")
                .font(.title2.bold()).foregroundStyle(DS.warn)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("排查与解决").font(.headline)
                    Text(notice.error.hint ?? "请查看日志中的具体错误，或在设置中导出诊断信息。")
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = notice.error.detail {
                        Text("错误详情").font(.headline)
                        Text(detail).font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            HStack {
                if let detail = notice.error.detail {
                    Button("复制详情") { copyText(detail) }
                }
                Button("查看日志", action: showLogs)
                Spacer()
                Button("知道了", action: dismiss).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .resizableSheet(width: 600, minWidth: 460, minHeight: 360, idealHeight: 460)
    }
}
