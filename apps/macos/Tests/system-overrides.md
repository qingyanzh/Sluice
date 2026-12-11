# 覆盖系统默认的登记

`DesignTokenLintTests.testSystemDefaultOverridesAreRegistered` 读这张表：代码里每一处覆盖系统默认的写法都要在这里有一行（写法、所在文件、理由），没登记的覆盖和已经不存在的登记都会失败。规则见 `docs/design-system.md` 6.3、6.8；已清理的覆盖直接删行，只保留有具体理由和退出条件的例外。

| 写法 | 文件 | 理由 |
| --- | --- | --- |
| `ignoresSafeArea(` | `CommandPalette.swift` | 命令面板（⌘K）打开时的浅遮罩铺满整个窗口、连同工具栏，表示面板是模态的，点遮罩关闭；只在面板打开时存在，关上即移除，平时不挡工具栏、侧栏的材质和滚动边缘。系统没有应用内命令面板的呈现方式（`sheet`、`popover` 都不是这种居中搜索框），只能自绘覆盖层。退出条件：系统提供这种呈现，或面板改为系统 `sheet` |
| `method_exchangeImplementations(` | `Theme.swift` | 应用自己的强调色换成主题蓝（`ThemeAccent`：`NSColor.controlAccentColor`、`selectedContentBackgroundColor`）：侧栏聚焦时的蓝色选中由 AppKit 用系统强调色画，SwiftUI 的 `.tint` 管不到，规范 6.4 要求主题蓝、不随系统强调色（2026-12-09 用户定）。只在本进程内，不改系统设置。退出条件：系统提供应用级强调色且不受用户系统强调色覆盖的公开接口 |
| `scrollEdgeEffectStyle(` | `ActivityView.swift` | 活动页是 `ScrollView` 上的卡片，不是 `Form`：测试虚拟机实测（2026-12-10，浅深色）工具栏下完全没有滚动边缘效果，卡片与“活动”标题、按钮直接重叠；同一窗口的 `Form` 页（出口守护）有一条带硬分隔线的模糊带。这里显式写系统同一种 `.hard`，与其他页一致，不自绘材质。退出条件：裸 `ScrollView` 在主窗口里默认得到同样的边缘效果 |
| `scrollEdgeEffectStyle(` | `ActivityInspector.swift` | 活动页检查器列（窗口检查器里的 `Form`）滚到检查器自己那段工具栏下时，测试虚拟机实测（2026-12-10）只有很淡的渐隐、没有边缘带，内容在侧栏开关下直接可读；与主列同样显式写系统的 `.hard`。退出条件：检查器列默认得到与主列 `Form` 页相同的边缘效果 |
