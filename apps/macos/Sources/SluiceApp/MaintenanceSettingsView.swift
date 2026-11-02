import AppKit
import SwiftUI

struct UpdateSettingsCard: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(icon: "arrow.down.circle", title: "软件更新",
                        detail: "\(updater.info.version) · \(L(updater.info.channel))") { checkButton }
            if updater.lastCheck != nil || updater.sessionInProgress {
                lastCheck.padding(.leading, 64).padding(.trailing, 20).padding(.bottom, 14)
            }
        }
    }

    private var checkButton: some View {
        Button("检查更新…", systemImage: "arrow.down.circle") { updater.checkForUpdates() }
            .glassButton(prominent: true)
            .disabled(!updater.canCheck)
            .help(updater.isAvailable ? "打开软件更新窗口" : "此构建未配置软件更新")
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
        SettingsRow(icon: "lock.shield", title: "代理辅助程序", detail: "为系统代理和增强模式提供权限支持") {
            HStack(spacing: 12) {
                StatusBadge(text: helper.status.title, tone: tone).fixedSize()
                Button("卸载", role: .destructive) { helper.uninstall() }
                    .glassButton().foregroundStyle(DS.fail)
                    .disabled(helper.busy || core.takeoverBusy || core.isActive || !helper.canUninstall)
                    .help(core.isActive ? "维护辅助程序前，请先关闭系统代理和增强模式" : "卸载辅助程序")
                Button(helper.busy ? "正在处理…" : helper.status.action) { helper.performAction() }
                    .glassButton(prominent: helper.status != .ready)
                    .disabled(helper.busy || core.takeoverBusy || core.isActive)
                    .help(core.isActive ? "维护辅助程序前，请先关闭系统代理和增强模式" : helper.status.detail)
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
        case .ready: DS.ok
        case .failed: DS.fail
        }
    }
}

struct DiagnosticsSettingsCard: View {
    @EnvironmentObject private var core: Core
    @ObservedObject private var exporter = DiagnosticsExporter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(icon: "stethoscope", title: "诊断信息",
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
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 20) { fileLabel(file); Spacer(minLength: 8); revealButton(file) }
                    VStack(alignment: .leading, spacing: 20) { fileLabel(file); revealButton(file) }
                }
            case .failed(let message):
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("导出失败").font(DS.label.weight(.medium))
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
    }

    private var exportButton: some View {
        Button(exporter.state.isExporting ? "正在导出…" : "导出诊断信息…", systemImage: "square.and.arrow.up") {
            if core.lastActionError?.hasPrefix("导出诊断信息失败：") == true { core.lastActionError = nil }
            Task {
                await exporter.export(api: core.state == .running ? core.api : nil,
                                      binary: core.coreBinary, configPath: core.configPath)
            }
        }
        .glassButton(prominent: true).disabled(exporter.state.isExporting)
    }

    private func fileLabel(_ file: URL) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(DS.ok)
            VStack(alignment: .leading, spacing: 4) {
                Text("已导出 · \(file.lastPathComponent)").font(DS.label).lineLimit(2).textSelection(.enabled)
                Text(file.deletingLastPathComponent().path).font(DS.caption).foregroundStyle(DS.ink3)
                    .lineLimit(1).truncationMode(.middle).help(file.path)
            }
        }
    }

    private func revealButton(_ file: URL) -> some View {
        Button("在 Finder 中显示", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            .glassButton()
    }
}
