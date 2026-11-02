import Foundation
import SwiftUI

struct ApplicationVisibility: Equatable {
    static let menuBarKey = "showMenuBarIcon"
    static let dockKey = "showDockIcon"
    let menuBar: Bool
    let dock: Bool

    init(menuBar: Bool = true, dock: Bool = true) {
        self.menuBar = menuBar || !dock
        self.dock = dock
    }
    init(defaults: UserDefaults) {
        self.init(menuBar: defaults.object(forKey: Self.menuBarKey) as? Bool ?? true,
                  dock: defaults.object(forKey: Self.dockKey) as? Bool ?? true)
    }
    func settingMenuBar(_ enabled: Bool) -> Self {
        Self(menuBar: enabled, dock: dock || !enabled)
    }
    func settingDock(_ enabled: Bool) -> Self {
        Self(menuBar: menuBar || !enabled, dock: enabled)
    }
    func save(to defaults: UserDefaults) {
        defaults.set(menuBar, forKey: Self.menuBarKey)
        defaults.set(dock, forKey: Self.dockKey)
    }
}

struct ApplicationVisibilitySettingsCard: View {
    @EnvironmentObject var core: Core
    @AppStorage(ApplicationVisibility.menuBarKey) private var showMenuBar = true
    @AppStorage(ApplicationVisibility.dockKey) private var showDock = true
    var body: some View {
        VStack(spacing: 0) {
            SettingsRow(icon: "menubar.rectangle", title: "显示菜单栏图标", detail: "在屏幕顶部保留代理状态和快捷操作入口") {
                Toggle("显示菜单栏图标", isOn: Binding(get: { showMenuBar }, set: {
                    ApplicationVisibility(defaults: core.preferences).settingMenuBar($0).save(to: core.preferences)
                })).labelsHidden().toggleStyle(.switch)
            }
            Divider().padding(.leading, 64)
            SettingsRow(icon: "dock.rectangle", title: "显示 Dock 图标", detail: "在 Dock 中显示 Sluice，方便打开主窗口") {
                Toggle("显示 Dock 图标", isOn: Binding(get: { showDock }, set: {
                    ApplicationVisibility(defaults: core.preferences).settingDock($0).save(to: core.preferences)
                })).labelsHidden().toggleStyle(.switch)
            }
            Text("至少保留一个入口；关闭最后一个时会自动显示另一个")
                .font(DS.small).foregroundStyle(DS.ink3).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.bottom, 16)
        }.tint(DS.accent)
    }
}
