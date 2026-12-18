import SluiceMenuKit
import AppKit
import SwiftUI

struct UpdateSettingsCard: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        // Rows of the settings form, each its own.
        Group {
            SettingsRow(title: "软件更新",
                        detail: updater.info.version) {
                HStack(spacing: 12) {
                    if let version = updater.availableVersion {
                        StatusWords(text: updater.availableReady ? String(format: L("%@ 已下载"), version) : String(format: L("新版本 %@"), version), tone: DS.ink2)
                            .transition(.float)
                    }
                    checkButton
                }
            }
            .appHelp(updater.info.build.map { String(format: L("构建号：%@"), $0) } ?? "")
            if updater.lastCheck != nil || updater.sessionInProgress { lastCheck }
            SettingsRow(title: "自动更新",
                        detail: updater.automaticUpdates ? "在后台下载新版本，下次退出 Sluice 时自动安装" : "发现新版本时在应用内提示，手动选择安装时机") {
                Toggle("自动更新", isOn: $updater.automaticUpdates).labelsHidden().sluiceSwitch().tint(DS.accent)
                    .disabled(!updater.isAvailable)
            }
        }
        .animation(DS.spring, value: updater.availableVersion)
    }

    private var checkButton: some View {
        // Words only, as every content button (the main window's have no icons; user 12-17).
        Button(updater.availableVersion == nil ? "检查更新…" : "查看更新…") { updater.checkForUpdates() }
            .glassButton(prominent: true)
            .disabled(!updater.canCheck)
            .appHelp(updater.isAvailable ? "打开软件更新窗口" : "此构建未配置软件更新")
    }

    private var lastCheck: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let date = updater.lastCheck {
                Text("上次检查：\(DisplayFormat.moment(date))").monospacedDigit()
            } else {
                Text("尚未检查更新")
            }
            if updater.sessionInProgress { Text("软件更新正在进行，查看更新窗口") }
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
    }
}

struct HelperSettingsCard: View {
    @Environment(Core.self) private var core
    @StateObject private var helper = HelperSettings()

    var body: some View {
        // Held while a takeover uses the helper, as the words say; the core merely running (an
        // attached core, no takeover) is not that (VM 12-15: “维护前先关闭…” under 未接管).
        // A core the helper started as root counts too: maintaining the helper would stop it.
        let takingOver = core.displayedSystemProxyOn || core.displayedEnhancedModeOn || core.rootPID != nil
        let blocked = helper.busy || core.takeoverBusy || takingOver
        SettingsRow(title: "代理辅助程序",
                    detail: takingOver ? "维护前先关闭系统代理和增强模式" : "为系统代理和增强模式提供权限",
                    status: (helper.status.title, tone)) {
            HStack(spacing: 8) {
                // The one thing to do, prominent only while it is needed and possible.
                Button(helper.busy ? "正在处理…" : helper.status.action) { helper.performAction() }
                    .glassButton(prominent: helper.status != .ready && !blocked)
                    .disabled(blocked)
                    .appHelp(takingOver ? "维护辅助程序前，先关闭系统代理和增强模式" : helper.status.detail)
                Menu {
                    Button("卸载辅助程序…", role: .destructive) { helper.uninstall() }
                        .disabled(blocked || !helper.canUninstall)
                } label: { Image(systemName: "ellipsis") }
                    .roundMenu().actionHelp("更多操作", detail: "")
            }.fixedSize(horizontal: true, vertical: false)
        }
        .onAppear { helper.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in helper.refresh() }
        .onChange(of: core.state) { _, _ in helper.refresh() }
    }

    private var tone: Color {
        switch helper.status {
        case .notInstalled: DS.ink2
        case .needsApproval: Verdict.attention.color
        case .needsUpdate: Verdict.attention.color
        case .ready: DS.ink2
        case .failed: Verdict.problem.color
        }
    }
}

struct DiagnosticsSettingsCard: View {
    @Environment(Core.self) private var core
    @ObservedObject private var exporter: DiagnosticsExporter

    init(exporter: DiagnosticsExporter? = nil) {
        self.exporter = exporter ?? .shared
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: "诊断信息",
                        detail: "收集日志、崩溃报告、已脱敏的配置与网络快照，保存为本地 ZIP 文件，分享前检查文件内容") {
                exportButton
            }
            Group {
            switch exporter.state {
            case .idle:
                EmptyView()
            case .exporting:
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text("正在收集并打包诊断信息…").font(DS.body).foregroundStyle(DS.ink2)
                }
                .accessibilityElement(children: .combine)
            case .exported(let file):
                VStack(spacing: 12) {
                    // A gap above and full width, as the rows' separators (VM 12-15: it touched the text).
                    Divider().padding(.top, 4)
                    HStack(alignment: .top, spacing: 12) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 12) { fileLabel(file); Spacer(minLength: 8); revealButton(file) }
                            VStack(alignment: .leading, spacing: 12) {
                                fileLabel(file)
                                revealButton(file).frame(maxWidth: .infinity, alignment: .trailing)
                            }
                        }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        Button(action: exporter.dismiss) {
                            Image(systemName: "xmark").font(DS.footnote).fontWeight(.semibold)
                                .foregroundStyle(DS.ink2).frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless).foregroundStyle(DS.ink2).actionHelp("关闭提示", detail: "关闭导出成功提示，保留已保存的文件")
                    }
                }
            case .failed(let message):
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("导出失败").font(DS.bodyStrong)
                        Text(message).font(DS.body).textSelection(.enabled)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .foregroundStyle(Verdict.problem.color).fixedSize(horizontal: false, vertical: true)
            }
            }.padding(.horizontal, DS.cardPadding)
        }
        .padding(.bottom, exporter.state == .idle ? 0 : 16)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private var exportButton: some View {
        Button(exporter.state.isExporting ? "正在导出…" : "导出诊断信息…", systemImage: "square.and.arrow.up") {
            if core.lastActionError?.hasPrefix("导出诊断信息失败：") == true { core.lastActionError = nil }
            Task {
                await exporter.export(api: core.state == .running ? core.api : nil,
                                      binary: core.coreBinary, configPath: core.configPath,
                                      report: AppDiagnosticsReport.text(core: core))
            }
        }
        .glassButton(prominent: true).disabled(exporter.state.isExporting)
        // Whole at the narrowest window: the row's description wraps instead (VM 12-15: “导出…”).
        .fixedSize()
    }

    private func fileLabel(_ file: URL) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Verdict.ok.color).frame(width: 30).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text("已导出 · \(file.lastPathComponent)").font(DS.body).lineLimit(2).truncationMode(.middle).textSelection(.enabled).appHelp(file.lastPathComponent)
                    .fixedSize(horizontal: false, vertical: true)
                Text(file.deletingLastPathComponent().path).font(DS.footnote).foregroundStyle(DS.ink2)
                    .lineLimit(1).truncationMode(.middle).appHelp(file.path)
            }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    private func revealButton(_ file: URL) -> some View {
        Button("在访达中显示", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            .glassButton()
    }
}

/// The core's own account of what it ended up doing (`capabilities` in `/v1/status`): whether
/// scripts run sandboxed, gateway forwarding, the MITM CA, where upstream DNS comes from.
struct CoreCapabilitiesCard: View {
    @Environment(Core.self) private var core
    @State private var capabilities: [String: CoreCapability] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: L("内核实际状态"),
                        detail: capabilities.isEmpty ? L("内核运行时显示脚本、权限、增强模式、网关、HTTPS 解密、上游 DNS 和虚拟地址表的实际情况")
                                                     : L("内核报告的实际状态，诊断信息中亦包含")) {
                // Symbol only: borderless, neutral ink (design-system.md 6.1, class 7).
                Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).foregroundStyle(DS.ink2)
                    .actionHelp("刷新", detail: "").disabled(core.state != .running)
            }
            // A grid: the states line up in one column whatever the titles' lengths (fixed 96 pt
            // wrapped “Enhanced / Mode”; titles at their own width broke the column, VM 12-15).
            if !capabilities.isEmpty {
                // Name on the left, state on the right, as every other settings row reads; the
                // detail, when there is one, under the name (a grid of three left-aligned columns
                // sat apart from the rows around it, user 12-17).
                VStack(spacing: 8) {
                    ForEach(capabilities.keys.sorted(), id: \.self) { name in
                        let item = capabilities[name]!
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L(CoreCapability.title(name))).font(DS.body).lineLimit(1)
                                if let detail = item.readableDetail, !detail.isEmpty {
                                    Text(detail).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2).textSelection(.enabled)
                                }
                            }
                            Spacer(minLength: 12)
                            Text(L(item.stateText)).font(DS.body)
                                .foregroundStyle(item.needsAttention ? Verdict.attention.color : DS.ink2)
                        }
                        .appHelp(item.detail ?? "")
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .task(id: core.state == .running) { await refresh() }
    }

    private func refresh() async {
        guard core.state == .running, let api = core.api, let status = try? await api.status() else { capabilities = [:]; return }
        capabilities = status.capabilities ?? [:]
    }
}
