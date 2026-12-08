# 覆盖系统默认的登记

`DesignTokenLintTests.testSystemDefaultOverridesAreRegistered` 读这张表：代码里每一处覆盖系统默认的写法都要在这里有一行（写法、所在文件、理由），没登记的覆盖和已经不存在的登记都会失败。规则见 `docs/design-system.md` 6.3；“待整改”的行在改到那一页时去掉。

| 写法 | 文件 | 理由 |
| --- | --- | --- |
| `ignoresSafeArea(` | `CommandPalette.swift` | 命令面板的浅遮罩铺满窗口，点遮罩关闭；是临时覆盖层，不挡系统表面 |
| `ignoresSafeArea(` | `Components.swift` | `Backdrop` 整窗不透明底。待整改（第 2 类） |
| `ignoresSafeArea(` | `NewProfileSheet.swift` | 弹框自铺 `DS.sheet` 底。待整改（第 4 类） |
| `ignoresSafeArea(` | `PolicyFlow.swift` | `Backdrop` 整窗底。待整改（第 2 类） |
| `ignoresSafeArea(` | `SettingsViews.swift` | 侧栏洗色与 `Backdrop`。待整改（第 2 类） |
| `ignoresSafeArea(` | `Views.swift` | 主窗口侧栏洗色与详情栏 `Backdrop`。待整改（第 2 类，侧栏洗色单独复核） |
| `effect.isHidden` | `Components.swift` | `WindowGlass` 遍历隐藏弹框的系统材质。待整改（第 2 类） |
| `scrollContentBackground(.hidden)` | `ActivityView.swift` | 活动页宽窗两栏：每栏一张按内容定高的分组表单放进同一个滚动视图，表单自带底会在矮的一栏下留灰块，改由滚动视图铺窗口底色。待复核：系统没有并排分组的容器 |
| `scrollContentBackground(.hidden)` | `Components.swift` | `glassPanel()` 玻璃容器里的表格与列表。待整改（表格页铺满后不再需要） |
| `scrollContentBackground(.hidden)` | `PanelView.swift` | 面板“客户端”视图的表。待整改（同上） |
| `scrollContentBackground(.hidden)` | `DNSView.swift` | DNS 表。待整改（同上） |
| `scrollContentBackground(.hidden)` | `LogsView.swift` | 日志表不在卡片里时去底。待整改（同上） |
| `scrollContentBackground(.hidden)` | `PolicyGroupEditor.swift` | 策略组成员列表。待整改（第 4 类） |
| `scrollContentBackground(.hidden)` | `Reports.swift` | `TextEditor` 去底放进自绘输入框 `sheetWell`。待整改（第 5 类） |
| `scrollContentBackground(.hidden)` | `TrafficStatsView.swift` | 策略流量表。待整改 |
| `scrollContentBackground(.hidden)` | `Views.swift` | 侧栏列表（`SidebarList`，主窗口与设置窗口共用），侧栏用自定样子（3.1） |
| `selectionHighlightStyle = .none` | `Views.swift` | `SidebarTableHighlight`：关掉侧栏 `List` 背后系统表格的选中底，只留自绘选中（3.1 实验结论）。依赖 SwiftUI 用 `NSTableView` 画侧栏列表，`SidebarTableTests` 找不到表即失败，升级 Xcode 或系统大版本后跑一次。只关侧栏自己的表：macOS 26 起内容区延伸到浮动侧栏下面，页面里的系统 `Table` 也盖住侧栏中心，取包含该点的最小那张（2026-12-07 规则页的选中高亮曾被误关，`testAPageTableUnderTheSidebarKeepsTheSystemHighlight` 守住）。退出条件：SwiftUI 提供不画列表选中底的公开接口，或用户改为接受系统选中底 |
| `isEmphasized: Bool { get { true }` | `NativeLogTable.swift` | `LogRowView` 恒为强调，窗口失焦时选中行仍是蓝底白字。待整改（第 3 类） |
