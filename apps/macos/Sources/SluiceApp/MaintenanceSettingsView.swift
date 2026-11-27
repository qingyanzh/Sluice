import AppKit
import SwiftUI

struct UpdateSettingsCard: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(icon: updater.availableVersion == nil ? "arrow.down.circle" : "arrow.down.circle.fill", title: "软件更新",
                        detail: "\(updater.info.version) · \(L(updater.info.channel))") {
                HStack(spacing: 10) {
                    if let version = updater.availableVersion {
                        StatusBadge(text: updater.availableReady ? String(format: L("%@ 已下载"), version) : String(format: L("新版本 %@"), version), tone: DS.accent)
                            .transition(.scale.combined(with: .opacity))
                    }
                    checkButton
                }
            }
            if updater.lastCheck != nil || updater.sessionInProgress {
                lastCheck.padding(.leading, 64).padding(.trailing, 20).padding(.bottom, 14)
            }
            Divider().padding(.leading, 64).opacity(0.6)
            SettingsRow(icon: "arrow.triangle.2.circlepath", title: "自动更新",
                        detail: updater.automaticUpdates ? "在后台下载新版本，下次退出 Sluice 时自动安装" : "发现新版本时在应用内提示，由你决定何时安装") {
                Toggle("自动更新", isOn: $updater.automaticUpdates).labelsHidden().toggleStyle(.switch).tint(DS.accent)
                    .disabled(!updater.isAvailable)
            }
        }
        .animation(DS.spring, value: updater.availableVersion)
    }

    private var checkButton: some View {
        Button(updater.availableVersion == nil ? "检查更新…" : "查看更新…", systemImage: "arrow.down.circle") { updater.checkForUpdates() }
            .glassButton(prominent: true)
            .disabled(!updater.canCheck)
            .appHelp(updater.isAvailable ? "打开软件更新窗口" : "此构建未配置软件更新")
    }

    private var lastCheck: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let date = updater.lastCheck {
                Text("上次检查：\(date.formatted(date: .abbreviated, time: .shortened))").monospacedDigit()
            } else {
                Text("尚未检查更新")
            }
            if updater.sessionInProgress { Text("软件更新正在进行，请查看更新窗口") }
        }
        .font(DS.caption).foregroundStyle(DS.ink3)
    }
}

struct HelperSettingsCard: View {
    @EnvironmentObject private var core: Core
    @StateObject private var helper = HelperSettings()

    var body: some View {
        let blocked = helper.busy || core.takeoverBusy || core.isActive
        SettingsRow(icon: "lock.shield", title: "代理辅助程序",
                    detail: core.isActive ? "维护前请先关闭系统代理和增强模式" : "为系统代理和增强模式提供权限",
                    status: (helper.status.title, tone == DS.off ? DS.ink3 : tone)) {
            HStack(spacing: 8) {
                // The one thing to do, prominent only while it is needed and possible.
                Button(helper.busy ? "正在处理…" : helper.status.action) { helper.performAction() }
                    .glassButton(prominent: helper.status != .ready && !blocked)
                    .disabled(blocked)
                    .appHelp(core.isActive ? "维护辅助程序前，请先关闭系统代理和增强模式" : helper.status.detail)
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
        case .notInstalled: DS.off
        case .needsApproval: DS.warn
        case .needsUpdate: DS.warn
        case .ready: DS.ok
        case .failed: DS.fail
        }
    }
}

struct DiagnosticsSettingsCard: View {
    @EnvironmentObject private var core: Core
    @ObservedObject private var exporter: DiagnosticsExporter

    init(exporter: DiagnosticsExporter? = nil) {
        self.exporter = exporter ?? .shared
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(icon: "doc.zipper", title: "诊断信息",
                        detail: "收集日志、崩溃报告、已脱敏的配置与网络快照，保存为本地 ZIP 文件，分享前请检查文件内容") {
                exportButton
            }
            Group {
            switch exporter.state {
            case .idle:
                EmptyView()
            case .exporting:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在收集并打包诊断信息…").font(DS.label).foregroundStyle(DS.ink2)
                }
                .accessibilityElement(children: .combine)
            case .exported(let file):
                VStack(spacing: 12) {
                    Divider().padding(.leading, 44)
                    HStack(alignment: .top, spacing: 12) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 16) { fileLabel(file); Spacer(minLength: 8); revealButton(file) }
                            VStack(alignment: .leading, spacing: 12) {
                                fileLabel(file)
                                revealButton(file).frame(maxWidth: .infinity, alignment: .trailing)
                            }
                        }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        Button(action: exporter.dismiss) {
                            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(DS.ink3).frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).actionHelp("关闭提示", detail: "关闭导出成功提示，保留已保存的文件")
                    }
                }
            case .failed(let message):
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("导出失败").font(DS.labelStrong)
                        Text(message).font(DS.small).textSelection(.enabled)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .foregroundStyle(DS.fail).fixedSize(horizontal: false, vertical: true)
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
    }

    private func fileLabel(_ file: URL) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(DS.ok).frame(width: 30).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text("已导出 · \(file.lastPathComponent)").font(DS.label).lineLimit(2).truncationMode(.middle).textSelection(.enabled).appHelp(file.lastPathComponent)
                    .fixedSize(horizontal: false, vertical: true)
                Text(file.deletingLastPathComponent().path).font(DS.caption).foregroundStyle(DS.ink3)
                    .lineLimit(1).truncationMode(.middle).appHelp(file.path)
            }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    private func revealButton(_ file: URL) -> some View {
        Button("在 Finder 中显示", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            .glassButton()
    }
}

/// The core's own account of what it ended up doing (`capabilities` in `/v1/status`): whether
/// scripts run sandboxed, gateway forwarding, the MITM CA, where upstream DNS comes from.
struct CoreCapabilitiesCard: View {
    @EnvironmentObject private var core: Core
    @State private var capabilities: [String: CoreCapability] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(icon: "checklist", title: L("内核实际状态"),
                        detail: capabilities.isEmpty ? L("内核运行时显示脚本、权限、增强模式、网关、HTTPS 解密、上游 DNS 和虚拟地址表的实际情况")
                                                     : L("内核报告的实际情况，诊断信息里也有一份")) {
                Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .glassButton().actionHelp("刷新", detail: "").disabled(core.state != .running)
            }
            ForEach(capabilities.keys.sorted(), id: \.self) { name in
                let item = capabilities[name]!
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(L(CoreCapability.title(name))).font(DS.label).frame(width: 96, alignment: .leading)
                    StatusBadge(text: L(item.stateText), tone: item.needsAttention ? DS.warn : DS.ok)
                    Text(item.detail ?? "").font(DS.small).foregroundStyle(DS.ink2).lineLimit(2).textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 44).padding(.vertical, 4)
            }
        }
        .task(id: core.state == .running) { await refresh() }
    }

    private func refresh() async {
        guard core.state == .running, let api = core.api, let status = try? await api.status() else { capabilities = [:]; return }
        capabilities = status.capabilities ?? [:]
    }
}
