# Sluice 界面部件与实现约定

本页是部件选用与实现目录。用户任务、页面结构、视觉标准和已定取舍由 `design-system.md` 持有；本页不再维护另一套尺寸、调色板或页面方案。文案词汇与提示结构保留在 Copy；其余章节说明部件在哪里、怎样复用及已知边界。评审按 `design-review.md`，执行按 `engineering.md` 第 6 节。

**使用顺序**：先读标准对应条款，再从本页选择现有部件，最后查源码。代码中仍存在的自绘、强制滚动条、纯白选中文字等写法是待整改实现，不能因在此列出就视为标准许可；覆盖默认的登记统一在 `design-system.md` 6.3，整改种类在 6.8。

<!-- toc -->
- [Copy](#copy)
- [Layout](#layout)
- [Type and contrast](#type-and-contrast)
- [Styles: Clear and Dark](#styles-clear-and-dark)
- [Pages and windows](#pages-and-windows)
- [Colour and surfaces](#colour-and-surfaces)
- [Controls, colour hierarchy and motion](#controls-colour-hierarchy-and-motion)
- [Dialogs](#dialogs)
- [Desktop cards](#desktop-cards)
- [Browsing and editing](#browsing-and-editing)
- [Menu bar](#menu-bar)
- [Icon](#icon)
- [Independent dashboard](#independent-dashboard)
- [实现核对入口](#实现核对入口)
<!-- /toc -->

## Copy

Use short Chinese phrases for labels, status messages and guidance. Omit full stops
from titles, buttons and brief hints; separate necessary instructions with a comma
or line break. Keep permissions, consequences and recovery actions clear. Hide
internal identifiers unless people need them to complete an action. Name quota
periods using the actual service window, such as “五小时额度” and “周额度”.

The voice is a professional tool's: neutral, exact, no second person and no chatty phrasing.
One term per concept, everywhere (UI, help, notifications, docs):

| Concept | Use | Never |
| --- | --- | --- |
| Routing through something | 经代理, 使用默认出口 | 走代理, 走默认出口 |
| The `FINAL` rule | 最终规则 | 兜底, 其余所有请求 |
| Rule position | 规则开头 / 最终规则之前 | 最前面, 最后面 |
| `DOMAIN` / `DOMAIN-SUFFIX` / `URL-REGEX` | 完整域名 / 域名后缀 / URL 正则 | 精确域名, 域名及子域名, 网址正则 |
| Sluice's own login | 账户 (Sluice 账户, 账户密钥) | — |
| ChatGPT / Claude logins | 账号 | 账户 |
| Removing this Mac's licence | 取消授权 | 反激活 |
| Empty list | 暂无… | 还没有…, 没有… |
| Work in progress | 正在… (正在保存…) | …中… (保存中…) |
| Acknowledging a notice | 好 | 知道了 |
| A smart profile | 托管 (badge), 规则由 Sluice 托管 | 推荐新手, 开箱即用 |
| Suggesting another search | 尝试其他关键词 | 试试… |

`DesignTokenLintTests.testCopyFollowsTheGlossary` fails on a word from the "Never" column, on 你/您/我们 and on “…中…”.
No 你/你的/帮你/我们 in interface text: say what happens (“仅在 Sluice 中显示，用于区分账号”, not
“帮你分辨各个账号”). Titles, including dialog and alert titles, are statements of the action or
state, never questions: “删除订阅「香港」”, “取消这台 Mac 的授权”, “放弃未保存的修改”; the button
repeats the verb and the line under the title says the consequence. A single-sentence message
ends without “。”; full stops only separate sentences inside longer guidance.

### Notices

Every event, notice-strip message and problem dialog is written in one place,
`NoticeCatalog.swift`, and only from a code: the core's problem codes
(`resources/problem-codes.txt`) and the app's own (`NoticeCode`). No text is derived from log
lines or error wording.

- **Title**: the subject and its outcome — “订阅「测试」未返回可用节点”, “端口 6252 已被占用”,
  “切换配置未完成”. At most 20 characters besides names, no full stop, no 请.
- **Reason**: one sentence, at most 40 characters: what was done about it first, then why —
  “已沿用 11月26日 的缓存，订阅链接可能已失效”. No instruction to wait, no list of steps.
- **Action**: one button, a 2–4 character verb that goes where it is fixed (编辑订阅, 重试,
  改用系统代理). None when nothing can be done.
- **Detail**: fields (对象, HTTP 状态, 缓存, …) then 原始错误. English from the core or the
  system appears only there.
- A failed action is “<action>未完成”; when the core classified the failure, its words are
  the reason. A condition that ends is marked 已恢复 in the list, not posted again.
- Only a notice that leaves the Mac's network changed opens a dialog.

## Layout

| 场景 | 入口 | 使用与边界 |
| --- | --- | --- |
| 主窗口、页面与窗口导航 | `Views.swift`、`AdvancedConfigWindow.swift`、`SettingsViews.swift` | 导航归属见标准第 2、3 节；每页只声明自己的操作 |
| 页面工具栏 | `PageToolbar`、`PageItem`、`PageChoice`、`PageSearch`、`PageStateButton` | macOS 26.1 起使用系统工具栏；旧系统的回退只用于兼容，不成为新页面的默认布局 |
| 页面容器 | `PaneHeader`、`Backdrop` | 不裁切工具栏下方内容；整窗底色与安全区覆盖须按登记表复核 |
| 列表与表格 | SwiftUI `Table`、AppKit `NSTableView` | 系统表头、选中、交替行与滚动边缘；内容不再包自绘卡片 |
| 自定义分栏 | `ResizablePane`、`PaneResize` | 保留明确的系统容器问题与使用范围；请求检查器现有例外见标准模板 B |
| 旧系统操作行 | `AdaptiveToolbar`、`adaptiveAction` | 仅回退路径；按可用宽度合并收起标题，文字不随加载旋转 |

尺寸、字号及间距只在标准 6.6 定义，代码经 `DS` 使用。本页不复制点数、十六进制颜色或另一份行高表。

## Type and contrast

- 文字按语义取 `DS` 的系统文字样式；数值与单位分层。代码、IP、端口和规则值才使用等宽字。
- 名称和主要值使用 `ink`，描述使用 `ink2`，时间和次要元数据使用 `ink3`；禁用状态与普通说明文字分开。
- 当前实现位于 `DesignSystem.swift`、`SemanticColors.swift`、`URLText` 与数字格式化部件。
- `DesignTokenLintTests` 检查令牌、视图字号和间距；`ContrastTests` 检查配置中的对比度。它们不能代替系统实窗的失焦、透明度、窄窗口和长文本检查。

## Styles: Clear and Dark

外观由 `Theme.swift`、`InterfaceTheme`、`themeRoot()` 跟随系统或应用设置。保留用户已定的清澈与墨蓝石板配色；深浅色不改变信息结构。具体值以 `DS` 为准，不维护第二份配色表。

系统容器和控件负责材质及非活动窗口表现；主窗口列表、概览分组和桌面浮层的表面分别按标准 6.3、6.8、第 7 节选用。旧卡片、自绘阴影和“所有内容层都不使用玻璃”等一概而论的旧规则已撤下。

## Pages and windows

- 页面与窗口的唯一归属表是标准第 2 节和第 5 节；活动页只执行 9.4 的当前方案，不沿用旧的“四张卡片”布局。
- 配置级行为放配置或高级配置窗口，应用级偏好放设置窗口。`CommandPalette`（⌘K）只列当前可执行动作，离开页面不丢编辑草稿。
- 窗口可见性由所属窗口管理；关闭主窗口不停止面板、桌面卡片或代理。页面隐藏时取消页面读取，已明确提交的保存/导入按其操作所有者收尾。
- 表格提供系统键盘、多选和右键操作；与某条规则或策略有关的事实打开相应位置，不在多个页面重复解释。

## Colour and surfaces

| 信息 | 共享实现 |
| --- | --- |
| 状态与异常 | `Verdict`、`StatusBadge`、`RequestStatusDot`；状态必须来自实际读数 |
| 出站 | `OutboundTag`、`Semantic.outbound`；名称保持文字层级，颜色表达含义 |
| 规则与协议 | `RuleTypeTag`、`ProtocolBadge`；完整名称放帮助或详情 |
| 目标地址 | `URLText`；区分主机与 URL 的次要部分 |
| 图表 | `DS.series`、`trafficDown`、`trafficUp`；类别与状态色分开 |
| 额度 | `QuotaBar`、`DS.quotaTrack`；读取服务返回的窗口和重置时间 |

语义、颜色用量与用户保留的类别图标只按标准 6.4、6.6、6.7 和第 7 节。日志行整行着色、强制斑马纹及失焦时强制白字都是已登记的旧实现，不能继续扩散。系统选中状态优先由系统提供。

额度显示使用当前渲染时间，未到整分钟向上取整；五小时窗口与每周窗口使用不同的时间单位，帮助显示准确日期。重置时间已过但尚未刷新时显示等待状态。账号额度与订阅用量共用条形部件；具体阈值读共享实现，不在页面另定。

## Controls, colour hierarchy and motion

| 用途 | 首选部件 | 注意事项 |
| --- | --- | --- |
| 普通操作 | 系统 Button；现有共享入口 `glassButton()` | 普通按钮保持中性；唯一实心接管动作按标准第 7 节 |
| 菜单与分段 | 系统 Menu/Picker；共享入口 `glassMenu()`、`GlassSegmented` | 声明可访问名称，保留系统键盘与禁用状态 |
| 行内动作 | `InlineIconStyle`、行右键菜单 | 图标有明确名称和命中区域；不铺满每行操作按钮 |
| 行或选项点击 | `RowButtonStyle`、`TileButtonStyle` | 保留可发现的导航与详情关系；不把旧卡片布局推广到表格 |
| 开关与表单 | 系统 `Toggle`、`TextField`、`Picker`、`Slider` | 现有自绘包装按标准 6.8 逐步替换；新功能不照抄旧覆盖 |
| 辅助说明 | 系统 `.help` | `appHelp`/`actionHelp` 是现有自绘实现，按标准 6.8 复核，不再要求全应用使用同一自绘工具提示 |
| 图标与空状态 | `IconTile`、`StateOrb`、`EmptyState` | 保留已定类别图标；自绘状态标记的适用理由不等于任意控件可自绘 |

自定义 ButtonStyle 的悬停/禁用状态放其返回的私有 View 中，避免包装样式未安装 SwiftUI 动态属性。控件根部 tint 和共享样式的中性 tint 分开处理；可访问名称不依赖工具提示出现。

### Motion

- 系统控件保留系统反馈；自绘兼容部件的按压走 `pressFeedback`，悬停和高亮走 `DS.highlight`，导航选择走 `DS.slide`。
- 数值变化走 `liveFigure`，加载走 `LoadingRows`/`LoadingCards`；后台刷新保留已有内容，不用清空和闪烁表示工作。
- 出现/离开复用 `.reveal`、`.float`、`.opacity`，重排复用 `reorderRow`；不在页面各定一套动画。
- 尊重减少动态效果；状态常驻不持续逐帧脉动。操作期间原地显示进度，保留标题、尺寸及禁用原因。
- `DesignTokenLintTests` 的反馈、数字与过渡检查防止重复实现；实际流畅度仍需目标机器验证。

## Dialogs

| 职责 | 现有入口 |
| --- | --- |
| 弹框外壳与尺寸 | `resizableSheet`、`fittedSheet`、`DS.sheet` |
| 标题、标签与底部操作 | `SheetHeader`、`SheetLabel`、`SheetFooter` |
| 输入与选项 | `SheetField`、`SheetPicker`、`sheetWell`、`sheetInvalid` |
| 开关分组 | `SheetSwitchRow`、`SheetRowGroup` |
| 错误详情 | `ProblemNoticeView` |

这是现有部件目录。系统表单、原生字段与弹框材质优先；旧文档“禁止原生下拉/复选框”“所有弹框再铺自绘卡片”“保存必须用显著主按钮”等规则不再有效。替换现有包装时逐页核对焦点、Return/Esc、多行编辑、禁用及错误状态。

尺寸由内容和系统布局决定；现有 resizable/fitted 包装只保留确有必要的最小边界。切换字段不重置用户窗口尺寸，外壳和内容不重复添加边距。现有默认覆盖的退出条件见标准 6.3。

## Desktop cards

`DesktopCards.swift`、`DashboardCard` 与 `EgressGuardPresentation` 持有卡片显示与数据。桌面卡片是浮层，按用户已定方向采用系统 Liquid Glass；减少透明度时提供相应回退。此方向不授权把工作页重新包进自绘卡片。

中、大尺寸有独立布局，内容须在固定边界内完整显示。单一账号服务利用整块宽度，双服务并列时保持对应额度和元数据对齐；`DesktopCardsTests` 与快照覆盖布局，实窗核对背景、拖动与非活动状态。拖动、网格吸附及设置保持现有用户行为，修改它们另按任务定范围。

桌面卡片与页面读取同一业务呈现模型，不新增出口、守护或网络状态判断。

## Browsing and editing

- 列表选择、上下键、⌘/⇧多选、⌘A、Esc、Return、删除按系统习惯；右键与主操作入口一致。
- 自定义重排用 `reorderRow`、`ReorderSlot`、`InsertionMarker`、`ReorderPreview`，把插入位置与当前选择整体表达清楚。
- 可撤销删除使用 `UndoToast`/`UndoOffer`；恢复前核对对象与配置没有改变。影响其他配置的节点库删除先说明影响，不能用撤销掩盖依赖关系。
- `ConfigDraft` 保留未保存文本；写入前检测外部变化。保存成功与应用成功分开显示，过期异步回复不能覆盖当前配置。
- 搜索提供焦点和清除动作；暂无内容与筛选无结果分别表达。请求页暂停更新只暂停显示，不暂停流量。
- 节点详情不暴露密码或带令牌的订阅地址；原始错误只在相应详情中出现。

## Menu bar

状态项由 `SluiceMenuBar` 与 `SluiceMenuKit` 管理；AppKit 负责菜单跟踪、键盘和子菜单关系，`MenuColumnView` 绘制业务行。菜单更新保留跟踪中的行高、布局与操作对象，不重建整棵树造成子菜单关闭。

图标/速率显示模式与单位是用户行为，见 `user-guide.md`；颜色和延迟分级读共享 `LatencyClassification` 与菜单绘制实现。菜单选中由系统画，不能把固定矩形覆盖在原生材质上。主应用与辅助程序通信的安全边界见 `helper.md`。

## Icon

应用图标的源码是 `apps/macos/Icon/make-icon.swift`；状态项中的 `SluiceMark` 使用相同的分流标记。图标资源与应用内类别图标不是同一层；既有配色和类别图标决定仍以标准第 7 节为准。

## Independent dashboard

面板窗口与主窗口共用 Core/API 数据。关闭一方不改变另一方的更新订阅或网络接管；每个窗口持有自己的可见性与读取任务。请求、流量、策略、DNS 等入口见 `user-guide.md`“面板窗口”，页面职责不在本页重复。

## 实现核对入口

- 令牌与共有样式：`DesignSystem.swift`、`SystemGlass.swift`、`SemanticColors.swift`。
- 布局、外壳与字段：`Components.swift`、`Sheets.swift`、`ActionControls.swift`。
- 页面与任务生命周期：`Views.swift`、`Core.swift`、`Core+Profiles.swift`，模块约定见 `codemap.md`。
- 自动检查和实窗边界：`test-matrix.md`；一次一页的执行与截图核对见 `engineering.md` 第 6 节。
