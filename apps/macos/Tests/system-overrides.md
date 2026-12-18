# 覆盖系统默认的登记

`DesignTokenLintTests.testSystemDefaultOverridesAreRegistered` 读这张表：代码里每一处覆盖系统默认的写法都要在这里有一行（写法、所在文件、理由），没登记的覆盖和已经不存在的登记都会失败。规则见 `docs/design-system.md` 6.3、6.8；已清理的覆盖直接删行，只保留有具体理由和退出条件的例外。

| 写法 | 文件 | 理由 |
| --- | --- | --- |
| `ignoresSafeArea(` | `CommandPalette.swift` | 命令面板（⌘K）打开时的浅遮罩铺满整个窗口、连同工具栏，表示面板是模态的，点遮罩关闭；只在面板打开时存在，关上即移除，平时不挡工具栏、侧栏的材质和滚动边缘。系统没有应用内命令面板的呈现方式（`sheet`、`popover` 都不是这种居中搜索框），只能自绘覆盖层。退出条件：系统提供这种呈现，或面板改为系统 `sheet` |
| `scrollEdgeEffectStyle(` | `ActivityView.swift` | 活动页是 `ScrollView` 上的卡片，不是 `Form`：测试虚拟机实测（2026-12-10，浅深色）工具栏下完全没有滚动边缘效果，卡片与“活动”标题、按钮直接重叠；同一窗口的 `Form` 页（出口守护）有一条带硬分隔线的模糊带。这里显式写系统同一种 `.hard`，与其他页一致，不自绘材质。退出条件：裸 `ScrollView` 在主窗口里默认得到同样的边缘效果 |
| `scrollEdgeEffectStyle(` | `ActivityInspector.swift` | 活动页检查器列（窗口检查器里的 `Form`）滚到检查器自己那段工具栏下时，测试虚拟机实测（2026-12-10）只有很淡的渐隐、没有边缘带，内容在侧栏开关下直接可读；与主列同样显式写系统的 `.hard`。退出条件：检查器列默认得到与主列 `Form` 页相同的边缘效果 |
| `scrollEdgeEffectStyle(` | `Views.swift` | 主窗口侧栏底部的“接管”栏（`safeAreaBar`）：系统默认的柔和边缘下，列表最后一项“代理服务”在窗口最矮（692 pt）时从“接管”标题后面模糊透出，读成同一行两个标题（测试虚拟机 12-17）。显式写系统的 `.hard`，与各页顶部一致，不自绘材质。退出条件：侧栏底部栏默认得到硬边缘，或列表不再滚到栏下 |
| `scrollEdgeEffectStyle(` | `WideForm.swift` | 设置类页面（DNS、重写与解密、代理服务、模块、出口守护、扩展页、配置概况）改用全宽的 `WideForm`（12-12：系统分组表单把内容限在约 630 pt，宽窗口两侧大片空白，用户要求取消限宽）。它是 `ScrollView`，与活动页一样默认没有滚动边缘，显式写系统的 `.hard`。退出条件：系统分组表单可以铺满宽度，或裸 `ScrollView` 默认得到边缘效果 |
| `scrollContentBackground(.hidden)` | `Components.swift` | 窗口检查器栏（`WindowInspectorColumn`）：系统检查器材质在浅色下是一条比页面更暗的灰带，里面的分组又比它更暗（12-15 用户：“右侧边栏背景能否和主窗口的一致”）。隐藏检查器里表单自带的底色，改铺页面同一种窗口背景。退出条件：系统检查器栏默认与内容区同底色 |
| `ignoresSafeArea(` | `Components.swift` | 同上：检查器栏的窗口背景要铺到它那段工具栏下面，否则顶部露出一条系统材质。退出条件同上 |
| `ignoresSafeArea(` | `Views.swift` | 窗口顶部一条带由应用自己画（12-18 用户：检查器上方只留折叠按钮、搜索移到侧栏顶部、侧栏开关靠右；系统工具栏把项排满整个窗口宽，每次切页增删项、整窗重排约 80 ms）。主窗口内容列与侧栏铺到空工具栏留出的标题带下，带里是 `PageBar`、侧栏带与检查器带。退出条件：系统工具栏能按分栏放项且切页不重排 |
| `ignoresSafeArea(` | `PanelView.swift` | 面板同主窗口：内容列铺到标题带下，画面板视图自己的标题栏 |
| `ignoresSafeArea(` | `PanelSidebar.swift` | 面板侧栏同主窗口：标题带里是窗口按钮和靠右的侧栏开关，下面是搜索 |
| `ignoresSafeArea(` | `SettingsViews.swift` | 设置窗口同主窗口：侧栏带与页面标题栏都在标题带里 |
