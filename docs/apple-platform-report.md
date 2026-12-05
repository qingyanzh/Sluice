# Apple 平台研究与静态审计（2026-12-04 快照）

本页保留当次研究的来源、SDK 核实与静态审计，不是当前整改进度或另一份界面标准。当前规则见 `design-system.md`，当前状态见 `development.md`；本轮文档整理未重新访问外部页面或重做 SDK/实窗实验。

本报告建议把“跟随系统升级”落实为一条开发规则：**先选择系统容器和控件，让系统负责外观与交互；覆盖默认行为时，必须说明具体问题、覆盖范围和退出条件。** 单纯使用系统字体、SF Symbols，再自行绘制背景、选中、表头和控件，仍会错过系统升级带来的细节。

本次只读检查了仓库与本机 SDK，没有修改文件、构建或启动 Sluice，也没有操作本机网络。源码判断基于当前工作区，包含用户已有的未提交改动；“可能遮挡”“建议替换”属于静态分析，不能当成实窗验证结果。

本机核实环境：

- Xcode **27.2，Build 27B52**。
- `xcrun --show-sdk-path` 返回 `/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk`。
- 该 SDK 的 `SDKSettings.json` 标明 **macOS 27.2**。
- API 可用版本来自声明中的 `@available` 或 `API_AVAILABLE`，不是根据 SDK 文件夹名称推测。

**首先纠正滚动边缘问题**

`scrollEdgeEffectStyle(.hard, for: .all)` 并非“关闭全部滚动边缘效果”，而是强制使用**更不透明、有明确直线边界的硬边缘**；`.soft` 提供柔和模糊过渡；真正移除效果的是 `scrollEdgeEffectHidden(_:for:)`。三者在本机 SDK 均已找到。[ScrollEdgeEffectStyle 文档](https://developer.apple.com/documentation/swiftui/scrolledgeeffectstyle)

Apple 当前 HIG 要求优先使用 `.automatic`，由系统根据平台和上下文决定样式。
WWDC26 进一步说明：macOS 27 遇到窗口标题等浮动文字时，自动样式可能选择硬边缘。
因此，当次建议的修复方向是**撤掉全局强制 `.hard`，恢复系统选择，再逐页核对**，不能全局改成 `.soft`。
[HIG：Scroll views](https://developer.apple.com/design/human-interface-guidelines/scroll-views)、[《Modernize your AppKit app》，WWDC26，14:24](https://developer.apple.com/videos/play/wwdc2026/289/?time=864)

---

<!-- toc -->
- [1. Apple 提供的资源，各自解决什么问题](#1-apple-提供的资源各自解决什么问题)
- [2. 从 HIG 到系统组件，再到代码的开发流程](#2-从-hig-到系统组件再到代码的开发流程)
- [3. macOS 26/27 部件与接口对照表](#3-macos-2627-部件与接口对照表)
- [26. 与 27 的实际开发差异](#26-与-27-的实际开发差异)
- [4. 最容易无意中挡掉系统效果的写法](#4-最容易无意中挡掉系统效果的写法)
- [5. 应用到 Sluice：源码审计](#5-应用到-sluice源码审计)
- [6. 建议的实施顺序与验收边界](#6-建议的实施顺序与验收边界)
<!-- /toc -->

## 1. Apple 提供的资源，各自解决什么问题

| 资源 | 管什么 | 开发时怎么用 | 权威边界 |
|---|---|---|---|
| **Human Interface Guidelines，HIG** | 任务、信息层级、组件选择、交互惯例、可访问性和平台差异 | 决定“这里应该是表格、菜单、检查器还是弹出框” | 设计依据；通常不规定某个 SwiftUI 调用，也不是所有建议都属于审核硬性要求 |
| **Apple Design Resources：macOS Figma / Sketch UI Kit** | 官方组件的设计表达、布局参考、原型 | 讨论页面结构、比较组件组合、检查设计稿是否采用平台惯例 | 官方设计参考；不是运行时行为、API 可用性或所有状态的完整说明 |
| **SF Symbols 应用** | 符号名称、变体、字重、比例、渲染模式、动画能力与系统可用性 | 先在应用里选符号并检查最低系统，再用名称调用 | 符号资源依据；某个名称受支持，不代表所有动画、渲染能力也受支持 |
| **SF 字体资源** | SF Pro、SF Mono 等字体及设计使用资源 | 设计工具中使用；应用中优先调用系统字体和文字样式 | 字体资源与授权依据；下载字体不意味着应用应按字体文件名硬编码 |
| **开发者文档** | 类型、参数、默认行为、可用版本、限制和组合方式 | 从 HIG 的组件进入 SwiftUI/AppKit 文档，选接口及重载 | API 契约的主要依据 |
| **本机 SDK** | 当前编译环境实际公开的声明、平台限制和可用性 | 核对接口拼写、参数、所在模块与系统版本 | 判断“这套工具链是否声明了该接口”的直接证据；不能证明实际显示正确 |
| **官方示例代码** | 多个 API 如何组成可运行界面 | 提取容器、修饰符位置和数据流，做最小复现 | 官方实现范例；示例的业务结构、尺寸和配色不应直接变成产品规范 |
| **WWDC 讲座** | 设计动机、迁移策略、系统默认变化、示例演示 | 优先观看相关章节和代码，再回文档、SDK 核实 | 官方解释；有年份和上下文，不能代替最新文档及本机声明 |
| **访达、系统设置等系统应用** | 当前系统上的真实表现 | 同系统版本、同设置、同交互状态并排对照 | 行为参照；不保证其全部实现都有公开 API |

来源：[HIG](https://developer.apple.com/design/human-interface-guidelines/)、[Apple Design Resources](https://developer.apple.com/design/resources/)、[SF Symbols](https://developer.apple.com/sf-symbols/)、[Fonts](https://developer.apple.com/fonts/)、[Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)。

本次访问的 Design Resources 页面提供 **macOS 27 的 Figma、Sketch UI Kit**；macOS 26 历史模板的当前下载入口**未核实**。不能把 27 的模板默认为 26 的精确规格。[Apple Design Resources](https://developer.apple.com/design/resources/)

发生冲突时，按问题类型处理：

- **组件是否适合任务**：看 HIG。
- **接口如何调用、有哪些限制**：看开发者文档和本机 SDK。
- **当前系统实际如何显示**：做最小复现，在目标系统实窗验证。
- **截图与系统组件不一致**：先检查截图年份、系统版本和状态，不为追截图立即自绘。
- **产品已有明确决定**：在该决定内采用系统能力。Sluice 的配色、类别图标、主窗口侧栏属于这个范围。

这里的分工是本报告的工程建议，依据是 Apple 对标准组件、背景覆盖和升级适配的迁移指导。[Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)

**建议优先阅读的官方材料**

| 材料 | 用途 | 本次核实状态 |
|---|---|---|
| [《Meet Liquid Glass》，WWDC25](https://developer.apple.com/videos/play/wwdc2025/219/) | 理解玻璃的层级和视觉目的 | 官方页面已查阅 |
| [《Get to know the new design system》，WWDC25](https://developer.apple.com/videos/play/wwdc2025/356/) | 理解导航、内容、形状和工具栏分组 | 官方页面已查阅 |
| [《Build a SwiftUI app with the new design》，WWDC25](https://developer.apple.com/videos/play/wwdc2025/323/) | 容器、工具栏、搜索、控件和玻璃迁移 | 官方页面及文字稿已查阅 |
| [《Build an AppKit app with the new design》，WWDC25](https://developer.apple.com/videos/play/wwdc2025/310/) | AppKit 窗口、分栏、控件迁移 | 官方页面已查阅 |
| [《Modernize your AppKit app》，WWDC26](https://developer.apple.com/videos/play/wwdc2026/289/) | macOS 27 默认变化、状态栏键盘交互、圆角适配 | 官方文字稿已查阅；相关新 API 另经 SDK 核实 |
| [《What’s new in SF Symbols 7》，WWDC25](https://developer.apple.com/videos/play/wwdc2025/337/) | 符号的新渲染与动画能力 | 官方页面已查阅；没有逐项核实其全部 API |
| [Landmarks: Building an app with Liquid Glass](https://developer.apple.com/documentation/swiftui/landmarks-building-an-app-with-liquid-glass) | 学习系统组件的组合和修饰符位置 | 示例说明页已查阅；未下载、编译示例工程 |

---

## 2. 从 HIG 到系统组件，再到代码的开发流程

以下流程适合直接用于页面开发和评审。

1. **写出用户任务。** 例如“在请求中筛选目标，选中一行后查看决定链”。先确定信息关系，再讨论外观。
2. **找 HIG 主题。** 此例对应 Lists and tables、Search fields、Split views、Toolbars。
3. **选择系统结构。** 多列数据优先 `Table`；关联详情优先 `.inspector`；搜索优先 `.searchable`；页面操作进 `.toolbar`。
4. **实现最少修饰符的版本。** 暂不加自绘表面、行高、表头、玻璃、阴影、隐藏背景或全局边缘样式。
5. **查 API 文档，再核对 SDK。** 同名类型可能有多个重载；尤其检查平台限制和 26.0、26.1、27.0 的差别。
6. **用真实数据状态检查。** 空、加载、出错、长文本、多选、滚动中、失焦窗口和窄窗口都要出现。
7. **只针对证据覆盖。** 每个覆盖写清：系统默认具体哪里不能满足任务、最小复现、受影响状态、何时可删除。
8. **做系统升级检查。** 新 SDK、新系统首先检查既有覆盖是否仍有必要。

这是根据 HIG 与官方迁移指南整理的开发流程，不是 Apple 提供的固定八步方法。
[HIG：Lists and tables](https://developer.apple.com/design/human-interface-guidelines/lists-and-tables)、[HIG：Search fields](https://developer.apple.com/design/human-interface-guidelines/search-fields)、[Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)

例如，请求页的起点应类似下面的结构，而不是先画一个“像访达”的表格：

```swift
// 结构示意；rows、selection、query、showInspector 由页面提供。
Table(rows, selection: $selection) {
    TableColumn("目标", value: \.target)
    TableColumn("策略", value: \.policy)
}
.navigationTitle("请求")
.searchable(text: $query)
.toolbar {
    Button("检查器", systemImage: "sidebar.right") {
        showInspector.toggle()
    }
}
.inspector(isPresented: $showInspector) {
    RequestDetailView()
        .inspectorColumnWidth(min: 260, ideal: 340, max: 520)
}
```

这里自动获得的是系统表格、搜索、工具栏和检查器的基础行为；**筛选数据、选择后的内容、业务命令和持久化仍由应用实现**。`.inspector` 的展示状态有框架管理的恢复行为，但不能据此推断所有业务状态都会恢复。[inspector 文档](https://developer.apple.com/documentation/swiftui/view/inspector(ispresented:content:))

若确实需要固定的自定义栏，macOS 26 起应检查 `safeAreaBar`，它会协调安全区与滚动边缘；不要只在 `ZStack` 顶部盖一块颜色。普通布局留位可以使用 `safeAreaInset`，两者作用不完全相同。[safeAreaBar 文档](https://developer.apple.com/documentation/swiftui/view/safeareabar(edge:alignment:spacing:content:))；本机 SDK：`S` 的 `safeAreaBar`、`C` 的 `safeAreaInset`。

**“先用默认”如何成为可执行规则**

每个覆盖应有一条可评审记录，例如：

> 覆盖：请求页检查器暂用手工分栏。原因：当前容器组合下系统检查器导致表头被工具栏压住。验证：待最小复现。范围：仅请求页。退出条件：系统容器布局恢复后，复验 `.inspector`。

相反，“看着更清楚”“像访达”“HIG 要这样”不够，除非附上具体条款或复现。当次源码中的 `sharpScrollEdges` 正是反例：注释把全局硬边缘解释成 HIG 要求，而当前 HIG 明确优先自动样式。来源：[Components.swift](../apps/macos/Sources/SluiceApp/Components.swift) · `sharpScrollEdges`、[HIG：Scroll views](https://developer.apple.com/design/human-interface-guidelines/scroll-views)。

**核对工具各负责什么**

| 工具或方法 | 用途 | 不能替代什么 |
|---|---|---|
| Xcode Preview、Live、Resizable、Variants | 快速检查布局、交互、浅深色、对比度和窗口尺寸 | 目标系统实窗中的完整合成、焦点、菜单栏及跨应用行为 |
| Accessibility Inspector | 检查名称、角色、值、焦点、截断、文字和对比度问题 | 实际键盘与 VoiceOver 使用 |
| 同版本访达、系统设置并排对照 | 核对滚动、选中、失焦、菜单、控件尺寸和辅助设置响应 | API 文档；不能从截图反推出私有实现 |
| Xcode View Debugger | 查不透明覆盖层、重复背景、安全区和容器层级 | 最终视觉验收 |
| 目标系统真实窗口 | 检查玻璃、活跃/非活跃、滚动边缘、系统设置响应 | 自动回归检查 |
| 页面快照 | 检查版式、文本、静态颜色的意外变化 | 交互过程、窗口服务器合成和系统动态效果 |

来源：[Xcode：Interacting with previews in the canvas](https://developer.apple.com/documentation/xcode/interacting-with-previews-in-the-canvas)、[Accessibility Inspector](https://developer.apple.com/documentation/accessibility/accessibility-inspector)、仓库 [engineering.md](engineering.md) 第 6 节关于离屏快照的验证边界。
上述工具本次没有实际运行。

---

## 3. macOS 26/27 部件与接口对照表

为让 SDK 出处可复查，下面使用三个明确的文件缩写：

```text
SDK =
/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/
Developer/SDKs/MacOSX.sdk

S =
$SDK/System/Library/Frameworks/SwiftUI.framework/Modules/
SwiftUI.swiftmodule/arm64e-apple-macos.swiftinterface

C =
$SDK/System/Library/Frameworks/SwiftUICore.framework/Modules/
SwiftUICore.swiftmodule/arm64e-apple-macos.swiftinterface

A/文件名 =
$SDK/System/Library/Frameworks/AppKit.framework/Headers/文件名
```

**表中列出的接口均已在本机相应文件找到，除明确写“未找到”的项目。** “已核实”只表示公开声明存在，未做编译或运行验证。旧 AppKit 声明没有标注初始版本时，写“初始版本未核实”，不凭记忆补年份。

| 部件 | HIG／官方要求 | 默认组件提供什么 | SwiftUI 接口与 SDK 文件 | AppKit 接口与 SDK 文件 | 起始 macOS 版本 |
|---|---|---|---|---|---|
| **窗口工具栏** | 常用、本页相关命令；避免拥挤，允许系统溢出；少覆盖背景。[Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars) | 平台布局、交互状态、溢出与相应系统背景；自定义需要配置 | `.toolbar`、`ToolbarItem`、`.windowToolbarStyle`、`ToolbarSpacer`：**S** | `NSToolbar`：**A/NSToolbar.h**；`NSWindow.toolbarStyle`：**A/NSWindow.h** | SwiftUI 基础 **11**；`ToolbarSpacer` **26**；AppKit `toolbarStyle` **11**，`NSToolbar` 初始版本未核实 |
| **侧栏与分栏** | 用分栏表达关联层级，保留当前路径与选择。[Sidebars](https://developer.apple.com/design/human-interface-guidelines/sidebars)、[Split views](https://developer.apple.com/design/human-interface-guidelines/split-views) | 系统分栏、侧栏布局、相应材质与显示行为；应用提供选择模型 | `NavigationSplitView`、`.navigationSplitViewColumnWidth`：**S**；`List` + `.sidebar`：**S** | `NSSplitViewController`：**A/NSSplitViewController.h**；`NSSplitViewItem.sidebarWithViewController:`：**A/NSSplitViewItem.h** | `NavigationSplitView` **13**；SwiftUI 侧栏样式 **10.15**；AppKit sidebar 工厂 **10.11** |
| **检查器** | 辅助当前内容、显示选择对象的信息；不混成主导航。[Split views](https://developer.apple.com/design/human-interface-guidelines/split-views) | 检查器呈现、宽度管理及部分展示状态恢复 | `.inspector`、`.inspectorColumnWidth`：**S** | `NSSplitViewItem.inspectorWithViewController:`：**A/NSSplitViewItem.h** | SwiftUI **14**；AppKit inspector 工厂 **11** |
| **表格** | 多列适合比较属性；列名清楚，合理支持选择和编辑。[Lists and tables](https://developer.apple.com/design/human-interface-guidelines/lists-and-tables) | 表头、选择、列布局与原生交互；排序数据处理仍需应用配合 | `Table`、`TableColumn`：**S**；`.alternatingRowBackgrounds`、`TableColumnCustomization`：**S** | `NSTableView`、`rowSizeStyle`、`usesAlternatingRowBackgroundColors`：**A/NSTableView.h** | `Table` **12**；交替背景与列定制 **14**；AppKit `rowSizeStyle` **10.7**，其余初始版本未核实 |
| **列表** | 简洁、可扫描；选择反馈与导航或选项语义一致。[Lists and tables](https://developer.apple.com/design/human-interface-guidelines/lists-and-tables) | 系统行、选择、焦点和样式相关布局 | `List`、`.listStyle(.sidebar)`／`.inset`：**S** | `NSTableView`／`NSOutlineView`：**A/NSTableView.h、NSOutlineView.h** | `List`、sidebar **10.15**；inset **11**；AppKit 基础初始版本未核实 |
| **表单** | 标签明确、逻辑分组、焦点顺序合理；具体分组样式由 Form 文档定义。[Text fields](https://developer.apple.com/design/human-interface-guidelines/text-fields)、[Form](https://developer.apple.com/documentation/swiftui/form) | 平台适配的标签、控件布局和组间关系 | `Form`、`Section`、`.formStyle(.grouped)`：**S** | `NSGridView`、`NSStackView` 组合系统控件；没有核实到与 SwiftUI grouped Form 一对一的自动组件：**A/NSGridView.h、NSStackView.h** | `Form` **10.15**；grouped **13**；`NSGridView` **10.12**、`NSStackView` **10.9** |
| **搜索** | 清楚说明范围；适合时边输入边搜索；提供合理的建议和筛选。[Search fields](https://developer.apple.com/design/human-interface-guidelines/search-fields) | 搜索图标、清除、焦点与平台样式；不自动实现查询逻辑 | `.searchable`：**S** | `NSSearchField`：**A/NSSearchField.h**；`NSSearchToolbarItem`：**A/NSSearchToolbarItem.h** | `.searchable` **12**；`NSSearchToolbarItem` **11**；`NSSearchField` 初始版本未核实 |
| **滚动边缘效果** | 优先自动；仅用于滚动内容与上层元素的分离。[Scroll views](https://developer.apple.com/design/human-interface-guidelines/scroll-views) | 按平台和上下文选择过渡；不是保证所有页面都柔边 | `.scrollEdgeEffectStyle`、`.scrollEdgeEffectHidden`、`ScrollEdgeEffectStyle`：**S** | `NSScrollEdgeEffectStyle`：**A/NSScrollEdgeEffect.h**；附件的 `preferredScrollEdgeEffectStyle`：**A/NSTitlebarAccessoryViewController.h、NSSplitViewItemAccessoryViewController.h** | SwiftUI **26**；上述 AppKit 样式与属性 **26.1** |
| **自定义固定栏** | 需要滚动内容经过自定义栏时，使用系统的安全区与边缘协调能力。[safeAreaBar](https://developer.apple.com/documentation/swiftui/view/safeareabar(edge:alignment:spacing:content:)) | 自动调整安全区，并协调受影响滚动视图的边缘效果 | `.safeAreaBar`：**S**；普通留位 `.safeAreaInset`：**C** | 标题栏／分栏附件控制器；**不是任意 NSView 的同名一对一接口**：上述两个附件头文件 | `safeAreaBar` **26**；`safeAreaInset` **12**；分栏附件类 **26** |
| **Liquid Glass 自定义效果** | 用于必要的功能层；不要给所有内容铺玻璃。[Materials](https://developer.apple.com/design/human-interface-guidelines/materials) | `glassEffect` 处理玻璃背景及前景效果；不会自动把视图变成按钮 | `.glassEffect(_:in:)`、`Glass.regular/clear`、`.tint`、`.interactive`：**C** | `NSGlassEffectView` 的 `contentView`、`style`、`tintColor`：**A/NSGlassEffectView.h** | 基础 **26**；AppKit `effectIsInteractive` **27** |
| **多个玻璃元素** | 多个自定义效果应协调渲染和变形。[GlassEffectContainer](https://developer.apple.com/documentation/swiftui/glasseffectcontainer) | 合批渲染，按距离融合；ID 支持变形关联 | `GlassEffectContainer`、`.glassEffectID`、`.glassEffectUnion`：**C** | `NSGlassEffectContainerView`：**A/NSGlassEffectView.h** | **26** |
| **玻璃按钮** | 使用系统按钮表达动作与层级；优先按钮样式而非自己给按钮拼玻璃。[Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons)、[glass](https://developer.apple.com/documentation/swiftui/primitivebuttonstyle/glass) | 系统按钮的上下文外观、禁用、悬停与按压表现 | `.buttonStyle(.glass)`／`.glassProminent`：**S** | `NSButton.bezelStyle` 配合 `NSBezelStyleGlass`；`tintProminence`、`borderShape`：**A/NSButton.h、NSButtonCell.h** | **26**；`GlassButtonStyle.init(_ glass:)` **26.1** |
| **背景延伸** | 在适合的背景上建立侧栏／检查器后的连续视觉，不是所有内容的必需装饰。[backgroundExtensionEffect](https://developer.apple.com/documentation/swiftui/view/backgroundextensioneffect()) | 把边缘镜像、模糊后延伸到可用安全区 | `.backgroundExtensionEffect()`／`isEnabled:`：**S** | `NSBackgroundExtensionView`、`contentView`、`automaticallyPlacesContentView`：**A/NSBackgroundExtensionView.h** | **26** |
| **标准材质** | 按语义和使用位置选材质，不按截图颜色选。[Materials](https://developer.apple.com/design/human-interface-guidelines/materials) | 标准模糊、混合和相关环境适配；不等同 Liquid Glass | `Material`、`.regularMaterial`／`.thinMaterial` 等：**C** | `NSVisualEffectView.material`、`blendingMode`、`state`：**A/NSVisualEffectView.h** | SwiftUI Material **12**；AppKit 材质体系 **10.10**，sidebar **10.11**、contentBackground **10.14** |
| **菜单** | 命令命名、分组、快捷键和状态应符合惯例。[Menus](https://developer.apple.com/design/human-interface-guidelines/menus) | 原生菜单布局、跟踪、键盘交互和状态显示；自定义菜单项视图会减少自动负责的部分 | `Menu`：**S** | `NSMenu`、`NSMenuItem`：**A/NSMenu.h、NSMenuItem.h** | `Menu` **11**；AppKit 基础初始版本未核实；`NSMenuItem.view` **10.5** |
| **弹出选择菜单** | 单选值用 pop-up；动作列表用 pull-down，避免语义混淆。[Pop-up buttons](https://developer.apple.com/design/human-interface-guidelines/pop-up-buttons) | 当前值、选择语义、系统指示器和菜单 | `Picker` + `.pickerStyle(.menu)`：**S** | `NSPopUpButton`：**A/NSPopUpButton.h** | `Picker` **10.15**；menu picker style **11**；AppKit 初始版本未核实 |
| **MenuBarExtra** | 菜单栏额外项提供常用、相关功能。[The menu bar](https://developer.apple.com/design/human-interface-guidelines/the-menu-bar) | 系统状态栏入口；菜单样式或包含控件的窗口样式 | `MenuBarExtra`、`.menuBarExtraStyle(.menu/.window)`：**S** | `NSStatusBar`、`NSStatusItem.menu/button`：**A/NSStatusBar.h、NSStatusItem.h** | SwiftUI **13**；AppKit button **10.10**；自定义展开会话 API **27** |
| **弹框：Sheet** | 用于与当前窗口紧密相关、范围明确的任务。[Sheets](https://developer.apple.com/design/human-interface-guidelines/sheets) | 原生模态关系、呈现和系统外壳；内容中的业务按钮仍需定义 | `.sheet`：**S**；`.presentationSizing`：**S** | `NSWindow.beginSheet:completionHandler:`：**A/NSWindow.h** | `.sheet` **10.15**；presentationSizing **15**；现代 AppKit beginSheet **10.9** |
| **提示框：Alert／确认** | 仅用于需要及时处理的重要信息，避免打断可撤回的常见操作。[Alerts](https://developer.apple.com/design/human-interface-guidelines/alerts) | 系统提示布局、动作角色和模态行为 | 现代 `.alert`、`.confirmationDialog`：**S** | `NSAlert`、`beginSheetModalForWindow:completionHandler:`：**A/NSAlert.h** | 上述 SwiftUI 现代重载 **12**；AppKit sheet completion API **10.9** |
| **弹出框：Popover** | 短暂、少量、与锚点有关；不要级联弹出框。[Popovers](https://developer.apple.com/design/human-interface-guidelines/popovers) | 锚定、箭头、系统外壳及相应关闭行为 | `.popover`：**S** | `NSPopover`：**A/NSPopover.h** | SwiftUI **10.15**；AppKit **10.7** |
| **控件尺寸** | 保持可读、可操作与同组一致；不要把一次测量当永久系统规格。[Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons) | 各尺寸类别下的系统度量与布局 | `.controlSize`、`ControlSize`：**C** | `NSControl.controlSize`：**A/NSControl.h**；枚举：**A/NSCell.h** | SwiftUI 基础 **10.15**、large **11**、extraLarge **14**；AppKit 属性 **10.10**、large **11**、extraLarge **26** |
| **文字样式** | 建立可读层级，检查各种显示环境。[Typography](https://developer.apple.com/design/human-interface-guidelines/typography) | 系统字体选择、文字样式及字形度量；不保证任意固定布局都自动适应字号变化 | `Font.body/headline/subheadline/title`、`.title2/.title3`、`.font`：**C** | `NSFont.preferredFontForTextStyle:options:`：**A/NSFont.h** | SwiftUI 基础 **10.15**；title2/title3 **11**；AppKit preferredFont **11** |
| **SF Symbols 渲染** | 符号配合文字，按含义选择单色、层级、调色板或多色。[SF Symbols](https://developer.apple.com/design/human-interface-guidelines/sf-symbols) | 系统字重、比例与符号层次；具体符号能力因系统而异 | `.symbolRenderingMode(.monochrome/.hierarchical/.palette/.multicolor)`：**C** | `NSImage(systemSymbolName:accessibilityDescription:)`、`NSImage.SymbolConfiguration`：**A/NSImage.h** | AppKit 系统符号 **11**；SwiftUI 四模式 **12**；AppKit 层级／调色板／多色配置 **12**、显式 monochrome 配置 **13** |
| **SF Symbols 动画** | 动效应解释状态和动作，不作持续装饰。[SF Symbols](https://developer.apple.com/design/human-interface-guidelines/sf-symbols) | 符号层级感知的动画；是否支持某效果还要检查符号 | `.symbolEffect`：**C** | `NSImageView` 的 `addSymbolEffect:…`：**A/NSImageView.h** | **14**；较新的动画分别检查，不能统一写 14 |
| **语义颜色与强调色** | 颜色含义一致；检查浅深色和增强对比度。[Color](https://developer.apple.com/design/human-interface-guidelines/color) | 语义色根据环境变化；系统控件自行处理部分活跃、禁用和选中状态 | `Color.primary/secondary/accentColor`、`.foregroundStyle`、`.tint`：**C** | `NSColor.labelColor/secondaryLabelColor/controlAccentColor` 等：**A/NSColor.h** | SwiftUI 基础色 **10.15**；foregroundStyle/tint **12**；AppKit label **10.10**、controlAccent **10.14** |
| **空状态** | 说明为什么没有内容、提供适当下一步；具体组件由开发者文档推荐。[ContentUnavailableView](https://developer.apple.com/documentation/swiftui/contentunavailableview) | 标题、图标、说明、动作区域和系统布局 | `ContentUnavailableView`、`.search`：**S** | AppKit 头文件未找到同名直接对应组件；可用 `NSHostingView` 承载：**S** | `ContentUnavailableView` **14**；`NSHostingView` **10.15** |
| **悬停帮助 `.help`** | 帮助应简洁、与任务相关，避免解释标准控件本身。[Offering help](https://developer.apple.com/design/human-interface-guidelines/offering-help) | 系统工具提示；不代替控件名称、错误信息或完整帮助入口 | `View.help`：**S** | `NSView.toolTip`：**A/NSView.h** | SwiftUI **11**；AppKit 初始版本未核实 |

几点容易查错的地方：

- `GlassEffectContainer`、`glassEffect` 位于本机 **SwiftUICore** 接口文件；仅搜索 SwiftUI 文件会漏掉。
- `NSGlassEffectContainerView` 与 `NSGlassEffectView` **同在 `NSGlassEffectView.h`**，没有单独找到前者的头文件。
- `NSImage.SymbolConfiguration` 的 Objective-C 声明在 **`NSImage.h`**，没有找到独立 `NSImageSymbolConfiguration.h`。
- 本机 `NSScrollView.h` 没有找到可供照抄的通用 `topEdgeEffect` 等属性；不要把 UIKit 的接口移植成 AppKit 接口名。已核实的 AppKit 调整入口是表内的附件控制器属性。
- SwiftUI `.extraLarge` 的声明可用版本与 AppKit `NSControlSizeExtraLarge` 不同，不能相互推导。

以上均来自本机文件检查。

## 26. 与 27 的实际开发差异

macOS 27 的一部分改变来自运行时默认行为：自动滚动边缘的选择、侧栏延伸到窗口边缘、侧栏选择的文字强调等。
新增 API 则要单独做版本判断，例如 `NSGlassEffectView.effectIsInteractive`、`NSStatusItem.expandedInterfaceDelegate` 和 `NSView.cornerConfiguration` 都在本机头文件标为 **27.0**。
来源：**A/NSGlassEffectView.h、NSStatusItem.h、NSView.h**；[《Modernize your AppKit app》，WWDC26](https://developer.apple.com/videos/play/wwdc2026/289/)。

这意味着，不应为 26 和 27 分别维护一套“仿系统皮肤”。应共享系统组件，仅对确实新增的功能做 availability 分支。

---

## 4. 最容易无意中挡掉系统效果的写法

下面是审查规则，不是“一命中就删除”的黑名单。搜索结果必须结合容器、调用条件和用户决定判断。

| 写法 | 会挡掉或接管什么 | 搜索方式 | 优先正确写法 |
|---|---|---|---|
| 整窗自绘底色、渐变、反光 | 如果进入导航层，会遮住材质、背景延伸与系统层次 | `Backdrop`、`backgroundColor`、`LinearGradient`、`ignoresSafeArea` | 品牌底色留在内容区；工具栏、分栏、sheet 外壳交系统 |
| 全局 `.hard` | 固定系统原本按上下文选择的边缘，消除可能的柔和过渡 | `scrollEdgeEffectStyle`、`sharpScrollEdges` | 首先删除覆盖；需要指定时局部使用 `.automatic`，有实证才选 hard/soft |
| `.scrollEdgeEffectHidden(true)` | 真正移除边缘效果 | `scrollEdgeEffectHidden` | 只在没有上层浮动元素或有明确设计理由时使用 |
| 隐藏工具栏背景 | 接管系统栏背景与边缘关系 | `toolbarBackground`、`toolbarBackgroundVisibility` | 保留默认；隐藏标题与隐藏背景分开处理 |
| 隐藏窗口内部 effect view | 直接移除系统材质；还依赖框架内部层级 | `NSVisualEffectView`、`effect.isHidden`、`contentView?.superview` | 不遍历删除系统外壳；通过公开呈现接口组织自己的内容 |
| 自绘不透明表头 | 自己决定遮挡、分隔和截断位置，可能盖住系统过渡 | `NSTableHeaderCell`、`draw(withFrame`、`pinnedViews`、`rulesHeader` | 使用 `Table`／标准 `NSTableHeaderView`；必要的自定义表头交系统栏容器协调 |
| 根容器 `.ignoresSafeArea()` | 改变内容和系统栏的相交关系；可能压住内容 | `ignoresSafeArea`、`fullSizeContentView` | 先保留安全区；装饰背景可以延伸，交互内容不跟着忽略 |
| 隐藏滚动内容背景后铺实色 | 丢掉 List、Form 等容器的默认表面 | `scrollContentBackground(.hidden)` | 没有具体原因时保留；确需透明时核对背后的实际表面 |
| 固定字体点数、行高、控件高度 | 锁住当前系统度量，产生截断和升级错位 | `.system(size:`、`NSFont.*ofSize`、`rowHeight`、`frame(height:` | 文字样式、`.controlSize`、原生行度量；保留经批准的固定徽标例外 |
| 自绘输入框、radio、checkbox、slider | 自己承担焦点、禁用、按压、键盘、辅助功能及新系统交互 | `TextFieldStyle`、`ButtonStyle`、`DragGesture`、`checkmark.square`、`focusEffectDisabled` | `TextField`、`Picker`、`Toggle`、`Slider`；保留业务标签与说明 |
| 把系统玻璃当普通模糊背景拼按钮 | 只用了材质，却继续自定按钮布局和状态 | `glassEffect` 与 `Menu`／`Button` 的组合 | 标准按钮先用 `.glass`／`.glassProminent`；菜单先保留标准呈现 |
| 固定禁用透明度、选中文字纯白 | 取代系统对活跃、非活跃、强调色和对比度的处理 | `.opacity(enabled`、`selected ? .white`、`isEmphasized` | 标准控件 `.disabled`；原生行选中；自绘内容只补必要状态 |
| `.scrollIndicators(.never)` | 隐藏位置和长度反馈，不尊重部分用户预期 | `scrollIndicators`、`nestedScroll` | 默认 `.automatic`；优先给滚动条留空间 |
| 全局强制 overlay scroller | 绕过用户“始终显示滚动条”等偏好 | `scrollerStyle = .overlay`、`autohidesScrollers` | 让 AppKit 选择；修复布局以容纳两种滚动条 |
| 自绘工具提示窗口 | 接管系统 tooltip 的延迟、定位、外观和生命周期 | `ActionHelp`、`toolTip`、`NSPanel`、`NSTrackingArea` | SwiftUI `.help`、AppKit `toolTip`；复杂帮助使用明确的帮助入口 |
| 给系统玻璃叠加 brightness、描边、阴影 | 改写系统材质的对比和状态效果 | `brightness`、`strokeBorder`、`shadow` 与 glass 相邻 | 系统控件不补光学外壳；内容图表、品牌图形另行判断 |

来源分别为：[HIG：Scroll views](https://developer.apple.com/design/human-interface-guidelines/scroll-views)、[Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars)、[Materials](https://developer.apple.com/design/human-interface-guidelines/materials)、[Typography](https://developer.apple.com/design/human-interface-guidelines/typography)、[Color](https://developer.apple.com/design/human-interface-guidelines/color)、[Offering help](https://developer.apple.com/design/human-interface-guidelines/offering-help)，以及表内 SDK 声明。

其中“强制 overlay 绕过系统选择”还有直接的 SDK 注释依据：**A/NSScrollView.h** 明确说明，AppKit 会根据用户的显示滚动条设置和输入设备自动设置 `scrollerStyle`。

可直接执行的只读搜索：

```bash
rg -n \
'scrollEdgeEffect|sharpScrollEdges|scrollIndicators|nestedScroll|scrollerStyle' \
apps/macos/Sources/SluiceApp

rg -n \
'toolbarBackground|sharedBackgroundVisibility|NSVisualEffectView|effect\.isHidden|ignoresSafeArea|fullSizeContentView' \
apps/macos/Sources/SluiceApp

rg -n \
'TextFieldStyle|ButtonStyle|focusEffectDisabled|checkmark\.square|DragGesture|ActionHelp|NSTableHeaderCell|drawSelection|isEmphasized' \
apps/macos/Sources/SluiceApp

rg -n \
'\.system\(size:|NSFont\..*ofSize:|rowHeight|selected.*white|scrollContentBackground|presentationBackground' \
apps/macos/Sources/SluiceApp
```

**每页上线前的检查清单**

以下是由官方要求转成的验收步骤；Sluice 应在隔离夹具或测试虚拟机中执行，不启动接管本机网络的路径。

- [ ] **组件检查**：本页每个表格、列表、搜索、表单、菜单、检查器都已检查系统对应组件；自绘例外有具体原因。
- [ ] **覆盖检查**：执行上述搜索；每个命中已归为必要覆盖、兼容分支、用户保留项或待移除项。
- [ ] **滚动检查**：慢慢滚过顶边、底边和固定表头；观察内容经过工具栏及列标题时的连续变化，不只看静止截图。
- [ ] **系统参照**：同版本访达或系统设置并排，对比相同状态；不跨系统版本比较像素。
- [ ] **浅深色**：两种模式都检查，尤其是玻璃、分隔、占位文字和选中文字。
- [ ] **窗口失焦**：切到另一应用，观察标题、按钮、选择、焦点环和材质；不能仍强制显示前台选择。
- [ ] **透明度与对比度**：分别打开减少透明度、增强对比度，再组合打开；系统控件和自绘内容都可读。
- [ ] **减少动态效果**：检查自定义动画；不能只依赖系统替自绘动画处理。
- [ ] **滚动条偏好**：自动与始终显示两种设置都检查；末列、行尾按钮和计数不被遮住。
- [ ] **窗口尺寸**：最窄、常用、最大尺寸；工具栏图标模式与图标加文字模式；检查系统溢出菜单。
- [ ] **控件状态**：静止、悬停、按压、键盘焦点、禁用、选中；禁用原因可被发现。
- [ ] **输入**：Tab／Shift-Tab 顺序、Return、Escape、中文输入法组合文字、清除搜索和长文本。
- [ ] **数据状态**：空、无匹配、加载、失败、长名称、很多行、多选。
- [ ] **辅助功能**：Accessibility Inspector 检查角色、名称、值、选中和禁用状态；再实际使用键盘及 VoiceOver。
- [ ] **两代系统**：macOS 26 与 27 各做实窗检查；SDK 声明核实不能代替这一项。
- [ ] **验收材料**：静态前后对比之外，保留滚动、失焦和辅助设置的观察结果；用户确认观感后再推进下一页。

依据：[Accessibility Inspector](https://developer.apple.com/documentation/accessibility/accessibility-inspector)、[Xcode Previews](https://developer.apple.com/documentation/xcode/interacting-with-previews-in-the-canvas)、[Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)、Sluice [design-system.md](design-system.md) 第 7–9 节和 [engineering.md](engineering.md) 第 6 节。

---

## 5. 应用到 Sluice：源码审计

以下按**共享实现所有者＋调用点**列出，避免把一个公共问题重复报成几十个独立问题。风险是本报告根据依赖范围作出的评估。

严格遵守 [design-system.md](design-system.md) 第 7 节：

- 保留清澈／墨蓝石板配色，不建议整套换语义色。
- 保留彩色线条类别图标。
- 保留主窗口侧栏结构与竖条加浮起底选中。
- 保留已决定的分段选择取舍；不因审计重新提被否决方案。
- 业务图表、路由连线和状态数据图形，没有一一对应的系统组件，不能仅因使用 `Path`、渐变或形状就要求删除。

### 5.1 直接影响系统容器和滚动行为的覆盖

| 文件 · 符号 | 现状与影响 | 建议接口／处理 | 风险 |
|---|---|---|---|
| [Components.swift](../apps/macos/Sources/SluiceApp/Components.swift) · `sharpScrollEdges` | macOS 26 起对 `.all` 强制 `.hard`；其“HIG 要求密集表格这样做”的注释不符合当前 HIG | 移除全局覆盖，让 `.automatic` 生效；逐页检查，不能全局强制 soft。依据：S、HIG Scroll views | **高影响范围，改动本身小**；可能改变多个页面的顶底边缘 |
| 同文件 · `hidingSystemToolbarTitle` | 同时移除标题和隐藏工具栏背景；两个不同目的被绑在一个帮助函数里 | 分开处理；确需自定标题时保留该决定，工具栏背景恢复默认后实窗验证。依据：S、HIG Toolbars | **中高**；工具栏与内容安全区可能变化 |
| 同文件 · `OverlayScrollerHost.apply` | 遍历窗口视图树，把全部 `NSScrollView` 改为 `.overlay` 并自动隐藏滚动条 | 撤掉全局滚动条样式干预，修复页面对常驻滚动条的容纳。依据：A/NSScrollView.h | **高**；许多现有布局建立在 overlay 假设上 |
| 同文件 · `OverlayScrollerHost.configure`、`WindowGlass` | 设置窗口不透明性和底色；还包含隐藏 sheet 外壳 `NSVisualEffectView` 的代码 | 停止检查并隐藏系统内部 effect view；窗口表面尽量交公开容器管理 | **需区分路径**：本次找到的 `WindowGlass` 调用都传 `vivid: false`，隐藏 sheet 材质的 `vivid && isSheet` 分支当前未发现启用调用，不能报成已发生的遮挡 |
| 同文件 · `Backdrop` | 不透明渐变、径向高光，根部忽略安全区；内容底色与导航层边界容易混在一起 | 保留既定配色，把自有底色限制在内容层；不要因此移除用户配色。依据：HIG Materials、S/C 安全区接口 | **高**；需要真实窗口比较，不能批量删背景 |
| [ResizableSheet.swift](../apps/macos/Sources/SluiceApp/ResizableSheet.swift) · `resizableSheet`、`FittedSheet` | sheet 根内容铺 `DS.sheet`，并有手工窗口尺寸跟随 | 优先保留系统 sheet 外壳，使用 `.presentationSizing`；仅在复现尺寸问题后保留窗口级补丁。依据：S、HIG Sheets | **高**；影响大量编辑器、长表单和窗口大小保持 |
| [PolicyBrowserView.swift](../apps/macos/Sources/SluiceApp/PolicyBrowserView.swift) · `GlobalOutboundPicker` | popover 内容和 `presentationBackground` 都铺 `DS.surface`，内部还有自绘搜索框 | popover 外壳交系统；搜索用 `NSSearchField` 或 `.searchable`，保留业务内容。依据：S、A/NSSearchField.h、HIG Popovers | **中** |
| [UpdateWindow.swift](../apps/macos/Sources/SluiceApp/UpdateWindow.swift) · 窗口创建代码；[License.swift](../apps/macos/Sources/SluiceApp/License.swift) · 账户窗口创建代码 | `.fullSizeContentView`、透明标题栏、自定窗口底色组合，接管标题栏与内容关系 | 用标准标题栏窗口作基准，验证哪些设置仍有必要；不以截图相似为保留理由。依据：A/NSWindow.h | **中高**；窗口拖动、安全区和尺寸需复验 |

`sharpScrollEdges()` 的直接调用点已找到：

| 文件 | 符号 |
|---|---|
| `Views.swift` | `MainView` |
| `AdvancedConfigWindow.swift` | `AdvancedConfigWindow` |
| `DashboardView.swift` | `DashboardView` |
| `PolicyFlow.swift` | `PolicyFlowWindow` |
| `AppPicker.swift` | `AppPicker` |
| `NodePicker.swift` | `ExitFinder`、`RouteNodePicker` |
| `DesktopCards.swift` | `AccountList` |
| `EgressGuardView.swift` | `EgressGuardEditor` |
| `StructuredConfigEditors.swift` | `RuleConfigSheet` |

`hidingSystemToolbarTitle()` 的调用点是 `MainView`、`SettingsWindow`、`AdvancedConfigWindow`、`DashboardView`、`PolicyFlowWindow`。这些也是优先检查全局背景与边缘影响的窗口。

### 5.2 表格、选择和检查器

| 文件 · 符号 | 现状与挡掉的行为 | 建议接口／处理 | 风险 |
|---|---|---|---|
| [NativeLogTable.swift](../apps/macos/Sources/SluiceApp/NativeLogTable.swift) · `LogHeaderCell.draw`、`drawInterior`、`highlight` | 自绘实色表头、分隔线、文字与高亮；固定表头高度 | 优先标准 `NSTableHeaderCell`／`NSTableHeaderView`；保留列名和列宽数据。依据：A/NSTableHeaderCell.h、HIG Lists and tables | **中高**；对齐与滚动交界会变化 |
| 同文件 · `LogRowView` | `isEmphasized` 永远为 true；自绘选中圆角与斑马纹 | 恢复 `NSTableRowView` 的系统选中和强调状态；斑马纹依现有产品决定处理。依据：A/NSTableRowView.h 明确区分强调／非强调选中 | **高优先级**；这是明确阻止失焦表现的代码 |
| 同文件 · `LogCell.apply` | 强调状态下把整段文字改为纯白 | 让原生单元格与背景语义配合；确需富文本时逐状态验证，不能假设选中永远蓝底白字 | **中**；需检查不同强调色和增强对比度 |
| 同文件 · `NativeLogTable.makeNSView`、`Coordinator` | `rowHeight = 28`、表头 32、间距和多处 NSFont 点数固定 | 先试 `rowSizeStyle`、系统字体样式；长日志的变高和性能逻辑可保留，不必为“全 SwiftUI”重写 | **中高**；需保留大量日志性能和阅读位置 |
| [RuleView.swift](../apps/macos/Sources/SluiceApp/RuleView.swift) · `rulesHeader`、行渲染及选择处理 | `ScrollView + LazyVStack` 模拟多列表格；自绘表头、列宽、斑马纹、选中形状和白色文字 | 评估 `Table`；若拖动排序或批量编辑确有差距，使用自己拥有的 `NSTableView`，避免继续扩展模拟表格 | **高**；现有多选、键盘、拖动和定位都需保留 |
| [ResizableColumns.swift](../apps/macos/Sources/SluiceApp/ResizableColumns.swift) · `ColumnResizeHandle`、`ColumnSizing` | 自绘列分隔、光标、拖动与双击恢复 | 原生 `TableColumn`／`NSTableColumn` 负责用户调整；业务默认列宽可保留 | **中高**；与规则页迁移联动 |
| [RuleSetsView.swift](../apps/macos/Sources/SluiceApp/RuleSetsView.swift) · `RuleSetTable`、`RuleSetRow`、`SourceTable` | 名为 Table，实际是固定宽度 HStack 与 ForEach，未获得原生多列表格语义 | 多列比较部分改 `Table`；无需表格交互的说明内容不必强塞表格 | **中** |
| [DashboardView.swift](../apps/macos/Sources/SluiceApp/DashboardView.swift) · `DashboardRequestsView` | 请求表格已用系统 `Table`，但应用栏与检查器由 `ResizablePane` 手工拼接 | 保留现状作为基准，先复现代码注释所述“系统 inspector 压住表头”；解决容器问题后再试 `.inspector` | **高**；有明确避错理由，不应直接机械替换 |
| [Components.swift](../apps/macos/Sources/SluiceApp/Components.swift) · `ResizablePane` | 自绘分隔拖柄、光标、双击恢复和持久化宽度 | 检查器优先 `.inspector`；普通分栏优先系统 split view。业务宽度偏好可保留 | **中高** |
| [TableColumnFit.swift](../apps/macos/Sources/SluiceApp/TableColumnFit.swift) · `TableColumnFitter.Probe` | 搜索 SwiftUI 内部的 NSTableView，监听列宽，并反复关闭自动列宽、写回宽度 | 首选公开 `TableColumn.width`、列定制；不足时拥有一张 AppKit 表格，而不是修改 SwiftUI 管理的内部表格 | **高**；不能宣称简单删掉就能解决现有窄窗口问题 |
| [SemanticColors.swift](../apps/macos/Sources/SluiceApp/SemanticColors.swift) · `OnSelection`、`CellForeground`；[RequestsView.swift](../apps/macos/Sources/SluiceApp/RequestsView.swift) · `OutboundTag`；[DashboardRequests.swift](../apps/macos/Sources/SluiceApp/DashboardRequests.swift) · `ProtocolBadge`、`RequestStatusDot` | 用 `backgroundProminence == .increased` 统一切纯白；没有在这些实现中区分非活跃窗口 | 保留类别色定义；把“系统选择时的前景表现”交系统，必要的富文本补丁按活动／非活动分别验证 | **中高**；这是选择表现问题，不是要求修改类别配色 |

这一组建议依据：表中 SDK 的 `Table`、AppKit 表格头文件、[HIG：Lists and tables](https://developer.apple.com/design/human-interface-guidelines/lists-and-tables)、[inspector 文档](https://developer.apple.com/documentation/swiftui/view/inspector(ispresented:content:))。

### 5.3 搜索、表单与自绘控件

| 文件 · 符号 | 现状与接管内容 | 建议接口／处理 | 风险 |
|---|---|---|---|
| [Components.swift](../apps/macos/Sources/SluiceApp/Components.swift) · `SearchField` | HStack 拼图标、普通 TextField、清除按钮、玻璃、过滤描边和固定高度 | 复用现有 `SystemSearchField`，或用 `.searchable`；过滤状态放在筛选结果及明确控件状态中 | **中**；需保留 ⌘F、Escape、即时筛选 |
| 同文件 · `QuietTextField`、`FieldPromptLayout` | 未聚焦时隐藏原生 prompt，再绘制一份占位文本 | 优先原生 `TextField` prompt；先复现并确认当初占位颜色问题是否仍存在 | **中高**；中文输入法和焦点曾有修复，不能粗暴删 |
| [SettingsViews.swift](../apps/macos/Sources/SluiceApp/SettingsViews.swift) · `SettingsWindow` 搜索行 | 又一套图标、QuietTextField、清除按钮和玻璃外壳 | 使用 `NSSearchField`，保留位置与设置页结构 | **中** |
| [PolicyBrowserView.swift](../apps/macos/Sources/SluiceApp/PolicyBrowserView.swift) · `GlobalOutboundPicker` 搜索行 | 普通 TextField 外拼搜索和清除符号 | 同上 | **低中** |
| [Sheets.swift](../apps/macos/Sources/SluiceApp/Sheets.swift) · `SheetWell`、`SheetTextInput`、`SheetTextFieldStyle`、`SheetField` | `.plain` 输入框，自绘填充、描边、焦点、悬停、禁用及统一 30 高度 | `Form` 中使用标准 TextField/SecureField；错误说明保留为业务内容，避免重画整个输入框 | **高**；共享面广 |
| 同文件 · `SheetPicker`、`SheetPickerButtonStyle` | Menu 伪装选择器，自绘上下箭头、勾号、表面；有说明时改成自定义弹出列表 | 普通单选用 `Picker`；需要搜索和多行说明的丰富选择器可保留 popover，但内部优先 `List(selection:)` | **高**；富选择器不能无损缩成普通菜单 |
| [NewProfileSheet.swift](../apps/macos/Sources/SluiceApp/NewProfileSheet.swift) · `FormSection`、`FormDivider` | 自定表单组背景、边框、间距和分隔 | `Form + Section`，保留现有标签、说明和内容图标 | **中高** |
| 同文件 · `RadioRow`、`CheckRow` | Button 与符号模拟 radio／checkbox；部分点击单独靠手势 | `Picker(.radioGroup)`、`Toggle(.checkbox)`；保留行说明及类别图标 | **高**；需比较键盘和辅助功能语义 |
| 同文件 · `ProfileKindCard`；[StructuredConfigEditors.swift](../apps/macos/Sources/SluiceApp/StructuredConfigEditors.swift) · `RuleChoiceStyle`、`RuleChoiceBody`；[PolicyGroupSection.swift](../apps/macos/Sources/SluiceApp/PolicyGroupSection.swift) · `OptionChip` | 自绘选择卡片／选项样式 | 先判断是否普通单选；适合时用 Picker／List。复杂内容可作为自定义 label，不能丢失业务信息 | **中高**；类别图标不在更改范围 |
| [Components.swift](../apps/macos/Sources/SluiceApp/Components.swift) · `AccentSlider`；[QuotaAlert.swift](../apps/macos/Sources/SluiceApp/QuotaAlert.swift) · `QuotaAlertEditor` | 手画轨道、拇指、拖动、刻度、焦点，且调用 `.focusEffectDisabled()` | 优先 `Slider`；AppKit `NSSlider` 可表达刻度及离散取值。保留阈值业务和提交时机 | **中高** |
| [DesignSystem.swift](../apps/macos/Sources/SluiceApp/DesignSystem.swift) · `MoreIconStyle`、`InlineIconStyle`、`InlineLinkStyle` | 自定义尺寸、亮度、按压和禁用透明度 | 标准动作先用上下文中的系统 Button；链接区分 `Link` 与原地动作。只保留确有必要的命中范围布局 | **中** |
| 同文件 · `PressableStyle`、`TileButtonStyle`、`RowButtonStyle`、`pressFeedback`、`RowHighlight` | 接管行与卡片的悬停、缩放和选中 | 普通列表交 `List`；内容卡片没有一对一系统替代时可保留。**主侧栏及已决定的选中样式豁免** | **高**；不能全局替换共享样式 |

依据：[HIG：Search fields](https://developer.apple.com/design/human-interface-guidelines/search-fields)、[Text fields](https://developer.apple.com/design/human-interface-guidelines/text-fields)、[Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons)，本机 `S` 的 Picker、Toggle、Slider 声明及 **A/NSSlider.h**。

`SearchField` 的使用不只在主页面，还出现在 `AppPicker`、`ExitFinder`、`GroupConfigSheet`、`GroupMembersSheet`、`RuleConfigSheet`、`PolicyFlowWindow`，以及节点、规则、规则集、脚本、DNS、日志、请求的部分页面／兼容分支。应改共享实现并逐调用点确认，避免再造第三种搜索框。

### 5.4 玻璃、表面、菜单与帮助

| 文件 · 符号 | 现状与影响 | 建议接口／处理 | 风险 |
|---|---|---|---|
| [SystemGlass.swift](../apps/macos/Sources/SluiceApp/SystemGlass.swift) · `SystemGlassButton`、`GlassButtonSize` | 已用系统 `.glass/.glassProminent`，这是正确方向；但继续固定内容框 16、字体、形状和尺寸假设 | 保留系统样式，逐项检查度量覆盖是否必要；注释中的“测得高度”不能当长期 API 契约 | **中** |
| 同文件 · `SystemGlassMenu` | borderless Menu 加自定 padding、胶囊 `glassEffect`、tint 和禁用透明度；仍是自行组合的控件外壳 | 工具栏保留系统 Menu；表单单选用 Picker；其他菜单先验证标准呈现能否满足 | **中高** |
| 同文件 · `toolbarGlass`；[Components.swift](../apps/macos/Sources/SluiceApp/Components.swift) · `WindowTitle` | 自定义玻璃通知表面；标题项隐藏共享背景 | 不一概删除。非按钮信息使用玻璃要有层级理由；标题隐藏共享背景可能是有意分组，单独验证 | **中** |
| [DesignSystem.swift](../apps/macos/Sources/SluiceApp/DesignSystem.swift) · `CardSurface`；[Components.swift](../apps/macos/Sources/SluiceApp/Components.swift) · `glass`、`groupedCard`、`glassPanel` | `.glass()` 名称容易误导：当前 `CardSurface` 实际是实色、渐变、边框、阴影，**不是系统 Liquid Glass**；`glassPanel` 还隐藏滚动背景 | 主工作页按已定规则平铺；需要表单分组用 Form。不要因为名称叫 glass 就认为已接入系统材质 | **高**；共享面广 |
| [DesktopCards.swift](../apps/macos/Sources/SluiceApp/DesktopCards.swift) · `DesktopCardSurface`；[DashboardView.swift](../apps/macos/Sources/SluiceApp/DashboardView.swift) · `DashboardView` | 桌面卡片最终调用上述实色 `.glass()`；面板窗口仍使用自有 Backdrop | 按用户第 7 节已定方向，桌面浮层试用系统 `glassEffect` 或 `NSGlassEffectView`；块少而大，实窗核对可读性 | **高**；不要把整页内容也改成玻璃 |
| [Components.swift](../apps/macos/Sources/SluiceApp/Components.swift) · `GlassSurfaceModifier` | 深色 matte 模式主动关闭 raw glass | 本次相关调用主要落在 legacy 实现，不能算成 26/27 全面关闭玻璃；未来避免用深色模式直接代替“减少透明度”设置 | **低，主要是旧路径审查** |
| 同文件 · `GlassLens`、`StateOrb`、`StatusOrb` | 渐变、径向光、边缘与扫光模拟玻璃；注释明确为保留非活动窗口状态色而不用系统玻璃 | 状态图形不是按钮，不必强塞 `.glass`。保留状态色和符号，可简化仿玻璃光学；若试系统材质，先核对失焦状态 | **中**；不改类别图标与状态含义 |
| [DesignSystem.swift](../apps/macos/Sources/SluiceApp/DesignSystem.swift) · `EmptyState` | 自排标题、说明、动作，使用 `GlassLens` 空状态圆片 | 使用 `ContentUnavailableView`，保留现有中文说明和次要按钮原则 | **低中** |
| [ActionControls.swift](../apps/macos/Sources/SluiceApp/ActionControls.swift) · `actionHelp`、`appHelp`、`ActionHelpPresenter`、`ActionHelpBubble` | TrackingArea＋无边框 NSPanel＋手工测字绘制，整套替代系统 tooltip | 优先 `.help`／`toolTip`；复杂帮助改为明确可打开的帮助内容。先验证禁用控件帮助这一原有需求 | **高**；调用面广、涉及生命周期 |
| [MenuBar.swift](../apps/macos/Sources/SluiceApp/MenuBar.swift) · `MenuBarStatusItem.sectionTitle`、自定义列的菜单行、测速项（原写的 applyColumns 在仓库历史中不存在，2026-12-05 更正） | `NSMenu` 本身是系统的，但大量 `NSMenuItem.view` 换成自定义行，标题、右列、行高由应用绘制 | 普通动作／选择先保留标准 NSMenuItem 的 title、image、state、shortcut；丰富实时界面再评估 MenuBarExtra `.window` | **高**；全屏、测速、子菜单与辅助进程需专项验证 |
| 同文件 · `readableInfo` | 使用 attributedTitle 强制字体和颜色 | 信息项确有可读性需要时局部保留，不扩展成全菜单样式；默认标题优先 | **低中** |
| [CommandPalette.swift](../apps/macos/Sources/SluiceApp/CommandPalette.swift) · `CommandPalette` | 自定义遮罩、卡片、搜索、结果和事件监视 | macOS 没有在本次核实到完整替代该业务命令面板的单一公开组件；可保留外层，内部搜索和结果优先系统控件 | **中高**；不能承诺换一个 API 就完全原生 |

依据：[glassEffect 文档](https://developer.apple.com/documentation/swiftui/view/glasseffect(_:in:))、[GlassEffectContainer 文档](https://developer.apple.com/documentation/swiftui/glasseffectcontainer)、[MenuBarExtra 文档](https://developer.apple.com/documentation/swiftui/menubarextra)、[HIG：Offering help](https://developer.apple.com/design/human-interface-guidelines/offering-help)，以及对应 SDK 文件。

菜单栏有一个可用于下一次调查的 **27 专用接口**：`NSStatusItem.expandedInterfaceDelegate`／`expandedInterfaceSession`，用于告诉系统自定义展开界面的生命周期。SDK 已核实，WWDC26 也有演示；**它是否解决 Sluice 的其他应用全屏场景，未核实**，不能据此直接删除辅助进程。[《Modernize your AppKit app》，WWDC26，5:51 起](https://developer.apple.com/videos/play/wwdc2026/289/?time=351)

### 5.5 隐藏滚动条和滚动背景的完整直接命中

下列清单不包含帮助函数定义，列的是业务调用点。

| 覆盖 | 文件 · 符号 | 建议与风险 |
|---|---|---|
| 直接 `.scrollIndicators(.never)` | `NodeBrowser.swift` · `NodeRegionFilter`、`NodeSourceList`；`SettingsViews.swift` · `SettingsWindow`；`EgressGuardView.swift` · `BlockFeed` | 优先恢复 automatic，解决行尾空间；**中风险** |
| 通过 `.nestedScroll()` 隐藏 | `AppEvents.swift` · `AppEventsView`；`CommandPalette.swift` · `CommandPalette`；`DesktopCards.swift` · `AccountList`；`EgressGuardView.swift` · `AddGuardList`、`BlockFeed`、`EgressGuardEditor`；`ProfileConfigSection.swift` · `ProfileConfigSection` | 不应把“嵌套列表”自动等同“隐藏滚动条”；逐个检查可发现性；**中风险** |
| `.scrollContentBackground(.hidden)` | `Views.swift` · `Sidebar`；`AdvancedConfigWindow.swift` · `AdvancedConfigWindow`；`DNSView.swift` · `DNSCacheView`；`DashboardView.swift` · `DashboardRequestsView`、`DashboardClientsView`；`LogsView.swift` · `glassPanelIf`；`PolicyGroupEditor.swift` · `GroupConfigSheet`；`Reports.swift` · `SendDiagnosticsSheet`；`TrafficStatsView.swift` · `TrafficStatsView`；`Components.swift` · `glassPanel` | 是明确的默认背景覆盖，但不全是问题。侧栏保留用户样式；编辑器透明可能合理；表格应核对实际底层表面；**中高风险** |

来源：上述源码；系统依据为 **A/NSScrollView.h**、`S` 的 `scrollIndicators` 与 `scrollContentBackground`、[HIG：Scroll views](https://developer.apple.com/design/human-interface-guidelines/scroll-views)。

### 5.6 自绘表单／卡片的页面影响清单

这些位置使用共享 `.glass()`、`.groupedCard()`、`.heroCard()` 或手工表单分组。它们不是新的材质 API。统一处理原则是：**设置用 Form，列表用 List，多列比较用 Table；普通业务内容可保留布局；主工作页按已有平铺决定推进，浮动桌面表面按系统玻璃方案单独验证。**

| 文件 · 符号 | 现状 | 建议与风险 |
|---|---|---|
| `SettingsViews.swift` · `SettingsGroup`、`SettingsRow`、`DividedRows` | 手工设置分组、行对齐与分隔 | 分页迁移 `Form(.grouped)`；**高** |
| `SheetSwitches.swift` · `SheetRowGroup`、`SheetRowDividers`、`SheetSwitchRow` | Toggle 是系统的，外层组是自绘 | 保留 Toggle，组交 Form/Section；**中** |
| `DNSSettingsView.swift` · `DNSSettingsView`；`ProxyServicePage.swift` · `ProxyServicePage`；`RewriteView.swift` · `RewriteMitmSection` | 设置内容放自有卡片／hero 表面 | 系统 Form、必要列表；**中高** |
| `EgressGuardView.swift` · `EgressGuardView`、`EgressGuardEditor`、`GuardHeroSurface` | 多处卡片与手工字段组 | 按已有待办逐页改列表／Form；状态摘要保留业务表达；**高** |
| `ConfigView.swift` · `ConfigView`、`ProfilePartsList`；`ProfileConfigSection.swift` · `ProfileConfigSection` | 配置列表、编辑区使用自有表面 | 列表系统化；文本编辑器保留 AppKit；**高** |
| `NodeBrowser.swift` · `NodeSectionSurface`、`NodeDetailSheet`、`NodeSourceList` | 版本分支下的卡片及自绘来源行 | 26/27 已平铺的路径保留；详细信息用 Form/List；**中高** |
| `ModuleList.swift` · `ModuleSurface`；`ScriptsView.swift` · `ScriptsSurface`；`RuleView.swift` · `RulesSurface`；`RuleSetsView.swift` · `RuleSetSurface` | 部分条件分支仍包卡片 | 分清主页与面板／兼容路径，不批量展开全部分支；**中** |
| `ActivityView.swift` · `DashboardSurface`；`DashboardView.swift` · `RequestsSurface`、`DashboardClientsView`；`DNSView.swift` · `DNSCacheSurface` | 同一数据界面按场景切表面 | 主页面与浮动面板分别验收；**高** |
| `PolicyGroupSection.swift` · `PolicyGroupCard`、`GroupCardSurface`；`PolicyBrowserView.swift` · `ExecutionSurface` | 策略摘要、成员和选项用自有组 | 成员选项优先 List/Picker；策略链没有一对一系统组件可保留；**高** |
| `AccountManagementComponents.swift` · `AccountManagementCard`、`WalletCard`；`ClaudeAccountsView.swift` · `ClaudeAccountsView`；`TokenUsageView.swift` · `TokenUsageSection` | 账号及用量内容使用 card/hero | 遵守现有待确认方案，不借本次审计重新设计；**高** |
| `ProfileOverview.swift` · `ProfileOverviewCard`；`Subscriptions.swift` · `SubscriptionCard` | 业务摘要卡片 | 不因自绘就判错；列表数据与摘要层次分别处理；**中** |
| `AppPicker.swift` · `PickerSection`；`NodeLibraryViews.swift` · `LibraryRemovalSheet`；`ProfileHistory.swift` · `ProfileHistorySheet`；`ConfigBatchEditSheet.swift` · `ConfigBatchEditSheet`；`ProxyChainView.swift` · `ProxyChainEditor` | 弹框内的手工分组 | 优先 Form/Section/List，保留任务步骤和信息；**中高** |
| `StructuredConfigEditors.swift` · `StructuredConfigEditors`、`RuleConfigSheet`、`ExampleChips`；`PolicyGroupEditor.swift` · `GroupConfigSheet` | 表单、类型选择、例值按钮混合自有表面 | 输入与单选使用系统控件；例值动作仍可为按钮；**高** |
| `ProblemNotice.swift` · `ProblemNoticeView`；`License.swift` · `AccountSignInView`；`ExtensionsView.swift` · `ExtensionsView`；`Guide.swift` · `GuideWindow` | 说明、错误详情或账号内容包自有卡片 | 简单确认用 alert；长错误详情／复杂登录保留 sheet，再简化外壳；**中高** |
| `PolicyFlow.swift` · `PolicyFlowCanvas`；`Theme.swift` · `HeroCard` | 业务关系图及其内容表面 | 关系图自绘合理；不要把它当系统控件仿制品；**不建议为原生化重写图形** |

以上是源码位置清单；组件选择依据见第 3 节。它们需要逐页判断，不能把“原生化”变成另一轮统一卡片样式工程。

### 5.7 配色、字体、图标与兼容分支的处理边界

| 文件 · 符号 | 核实结论 | 建议 |
|---|---|---|
| `DesignSystem.swift` · `DS.dynamic`、`ink2`、`ink3`、`sidebarWash`；`Theme.swift` · `ThemeRoot` | 颜色主要区分浅深色；本次未看到这些颜色提供独立的增强对比度变体。ThemeRoot 还支持用户选择外观 | **保留配色和外观选择**；补测增强对比度及系统外观跟随，不整套换色。依据：HIG Color |
| `DesignSystem.swift` · 字体令牌 | 多数正文已采用文字样式；仍有经规范批准的导航、徽标等固定值 | 保留批准例外；重点清理 AppKit 中散落的普通文本点数 |
| `NativeLogTable.swift` · 普通文本；`SemanticColors.swift` · `RoutingLog`；`ConfigView.swift` · `ConfigEditor`、`LineNumberRuler`；`ActionControls.swift` · `ActionHelpBubble`；`MenuBar.swift` · 菜单文字 | 存在显式 NSFont 点数 | 普通文字优先 `preferredFontForTextStyle`；代码编辑器允许等宽字体与行号度量，但应集中管理并验证 |
| `Components.swift` · `IconTile`；`Theme.swift` · `ThemedGlyph`；`ProfileSwitcher.swift` · `ProfileBadge`；`EgressGuardView.swift` · `GuardIcon`；`ExtensionsView.swift` · `AccountTool` | 有图块尺寸相关的固定字号和自有类别表现 | **用户保留项／既有尺寸例外，不列为更换目标** |
| `Components.swift` · `GlassSegmented`；`RequestInspector.swift` · 分段选择 | 使用系统 segmented Picker，再指定 controlColor tint | **保留既有取舍**；它覆盖默认强调色，但属于明确产品决定，不是遗漏 |
| `NewProfileSheet.swift` · `CompactSegmented`；`DesignSystem.swift` · `Legacy…Style` | 26 起已有系统分支，旧自绘分支主要服务较早系统 | 不把旧分支算成 26/27 运行中的自绘；删除旧系统支持需另行决定 |
| `SettingsViews.swift` · `SidebarMaterial` | 使用 `.sidebar`、`.behindWindow`、`.followsWindowActiveState` 的 NSVisualEffectView | 是合理的系统材质调用，**不建议重画** |
| `Components.swift` · `SystemSearchField` | 使用 NSSearchField，并开启即时发送搜索文本 | 是已有可复用原生入口；无需强行改成纯 SwiftUI |
| `E2ELaunch.swift` · 审查窗口设置 | 有测试窗口背景和透明性设置 | 属夹具路径，不能当生产界面问题 |
| `HTTPExchange.swift` · `isOpaque` | 指数据正文是否可解码，并非窗口不透明 | 排除，避免关键词误报 |

字体建议依据：[HIG Typography](https://developer.apple.com/design/human-interface-guidelines/typography)、**C** 的 Font 声明、**A/NSFont.h**。配色建议依据：[HIG Color](https://developer.apple.com/design/human-interface-guidelines/color)。用户保留边界来自 [design-system.md](design-system.md) 第 7 节。

---

## 6. 建议的实施顺序与验收边界

这次审计不建议直接进行全局替换。可按以下顺序进入开发，每一步仍遵守仓库“一次一页、前后对比、用户确认”的流程。

1. **先做一张系统默认的隔离对照页。** 使用真实窗口工具栏、Table、搜索、检查器，不加自有外壳；在 26/27 上记录滚动和失焦表现。它将成为诊断基准，而不是新的视觉稿。
2. **优先修容器级阻断。** 先在一页撤掉 `sharpScrollEdges` 和隐藏工具栏背景，查清实际变化；再处理强制 overlay。避免一次改变所有窗口。
3. **修明确的状态错误。** 日志 `isEmphasized == true`、自绘选中与固定白字应优先，因为它们直接接管非活动窗口表现。
4. **复用已有原生入口。** 搜索先复用 `SystemSearchField`；按钮继续用系统样式；表单从共享输入框、Picker、radio、checkbox、slider 开始迁移。
5. **分开处理主工作页和桌面浮层。** 主页保持已定平铺；桌面卡片、面板再试系统玻璃，保留配色和业务图形。
6. **最后处理高风险替代。** 请求页 `.inspector`、表格列宽探测、菜单栏辅助进程，都先做最小复现和功能对照，再决定迁移范围。

上述顺序是工程建议，依据是本次发现的影响范围，不代表已完成验证。**本次完成的验证等级是“源码与本机 SDK 声明核对＋官方资料查阅”；macOS 26/27 实窗、辅助功能、全屏菜单栏和用户观感均未验证。**
