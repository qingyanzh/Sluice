# 设计规范检查的例外登记

`DesignTokenLintTests` 与 `SpecChecklistLintTests` 逐文件核对本表处数，增加或减少都要复核：多出的是新违规，少了要把这一行调低或删掉，表只缩不涨。待整改的判定色、普通图标与徽标强调色、分散的人读日期和数字格式已清理；下表只保留 6.4 允许的选中、开关、链接、焦点、未读标记及机器格式，以及 6.9、7.2 检查里写明退出条件的例外。判定颜色只从 `Verdict` 取，显示格式只从 `DisplayFormat` 取。

| 检查 | 文件 | 处数 | 保留理由 |
| --- | --- | --- | --- |
| 强调色 | `ActivityExitFlow.swift` | 3 | 活动页分流图里出口守护的线与“已核实”，以及选中应用或出口的边（6.4、7.4）。 |
| 强调色 | `AppEvents.swift` | 2 | 通知的未读标记（6.4）。 |
| 强调色 | `Components.swift` | 2 | 开关与选中项的“开”（6.4；自绘分段已删，用系统分段）；普通图标与拖动手柄已改中性，搜索框使用系统输入。 |
| 强调色 | `DesignSystem.swift` | 1 | RowHighlight 的选中边（6.4）。 |
| 强调色 | `DesktopCards.swift` | 1 | 图钉开关的“开”（6.4）。 |
| 强调色 | `EgressGuardView.swift` | 6 | 行内展开与加入的文字链接，以及当前单选项的勾与选中边（6.4）；计数、普通图标、拦截历史与 IP 均为中性。 |
| 强调色 | `Guide.swift` | 3 | 展开步骤的选中态与指向控件的焦点圈（6.4）。 |
| 强调色 | `License.swift` | 1 | 账号输入字段的焦点（6.4）。 |
| 强调色 | `ListReorder.swift` | 2 | 拖放插入位置标记（焦点，6.4）；拖动预览的图标与计数已改中性。 |
| 强调色 | `NodeBrowser.swift` | 1 | 节点检查器“所属策略组”的组名链接（6.4 链接；分组表单的标签样式会把系统链接按钮画成正文色，所以颜色写明）。 |
| 强调色 | `NodePicker.swift` | 1 | 已选出口的勾（6.4）。 |
| 强调色 | `PolicyGroupEditor.swift` | 1 | 候选节点已加入的勾（行内加入开关，6.4）。 |
| 强调色 | `SettingsViews.swift` | 1 | 当前外观选项的选中边（6.4）。 |
| 格式 | `ClaudeCodeSessions.swift` | 2 | 机器格式：备份文件名和失败日志的 POSIX 时间戳，不给人看。 |
| 格式 | `ProfileBundle.swift` | 1 | 机器格式：导出包建议文件名的 ISO 8601 日期。 |
| 格式 | `ProfileHistory.swift` | 1 | 机器格式：历史文件名的 POSIX/UTC 日期。 |
| 格式 | `SubscriptionTraffic.swift` | 1 | 机器格式：流量账本的 POSIX 日期键；显示日期走 DisplayFormat。 |
| 显示文字比较 | `ClaudeAccountsView.swift` | 1 | 账号备注存的是显示文字，默认备注“默认账号 / Default Account”只能按文字认出。退出条件：账号档案加“是否默认备注”字段。 |
| 显示文字比较 | `Localization.swift` | 1 | 判断英文表是否装入：拿“系统代理”这个键去查，比的是键本身，不是给人看的结果。不退出。 |
| 显示文字比较 | `RequestsTable.swift` | 1 | “未识别的应用”是请求按应用分组时的分组键（哨兵值），不是显示后再比较。退出条件：分组键改成枚举（面板逐页整改时）。 |
| 百分比 | `Components.swift` | 1 | 百分比滑块的辅助功能读数，值是人设的整数阈值，不是算出来的占比。不退出。 |
| 百分比 | `QuotaAlert.swift` | 9 | 额度提醒：5 处是人设的整数阈值（“额度提醒 20%”、可设范围），不经取整；4 处“剩余 N%”自己向下取整，不写“<1%”。退出条件：扩展页逐页整改时剩余改用 `DisplayFormat.percent(_:rounding: .down)`，处数降到 5。 |
| 本机 | `RequestInspector.swift` | 1 | 请求检查器“来源”里的本机地址（发起请求的本机端口），确指这台电脑。不退出。 |
| 百分比 | `ActivityGlance.swift` | 1 | `QuotaBar` 与 `DS.quotaLow` 取 0–100 的剩余值，算出来给控件，不是给人看的文字。退出条件：`QuotaBar` 改收 0–1 的比例。 |
| 百分比 | `NodeBrowser.swift` | 2 | `QuotaBar` 与 `DS.quotaLow` 取 0–100 的剩余值，算出来给控件，不是给人看的文字。退出条件：`QuotaBar` 改收 0–1 的比例。 属节点页。 |
| 百分比 | `SubscriptionTraffic.swift` | 3 | `QuotaBar` 与 `DS.quotaLow` 取 0–100 的剩余值，算出来给控件，不是给人看的文字。退出条件：`QuotaBar` 改收 0–1 的比例。 |
| 百分比 | `Subscriptions.swift` | 2 | 订阅卡片的已用百分比手写 `Int(x * 100)`，另一处是给 `QuotaBar` 的 0–100 剩余值。属节点页（订阅视图），另一会话正在重做。退出条件：节点页整改合并后改用 `DisplayFormat.percent(_:rounding: .up)`。 |
| 列可选 | `AppTraffic.swift` | 8 | 面板“流量”视图的列还没有 `customizationID` 与存储。退出条件：面板逐页整改时按 7.2 第 2 条补上。 |
| 列可选 | `DNSView.swift` | 4 | 面板“DNS”视图，同上。 |
| 列可选 | `PanelView.swift` | 4 | 面板“客户端”视图，同上。 |
| 列可选 | `ScriptsView.swift` | 6 | 高级“脚本”页，退出条件：该页逐页整改时补上。 |

### 提示里的“请”（存量）

`SpecChecklistLintTests.testTextDoesNotSayPlease` 拦新增；下表是 12-11 的存量，大多是错误与引导句。退出条件：各页逐页整改时按第 8 节改成中性说法（写发生了什么、怎么处理），处数随之调低。

| 检查 | 文件 | 处数 | 保留理由 |
| --- | --- | --- | --- |
| 请 | `API.swift` | 3 | 存量，逐页整改时改 |
| 请 | `AccountExtensionKind.swift` | 22 | 存量，逐页整改时改 |
| 请 | `AccountManagementComponents.swift` | 1 | 存量，逐页整改时改 |
| 请 | `AccountUsageRefresh.swift` | 7 | 存量，逐页整改时改 |
| 请 | `ClaudeAccountsView.swift` | 8 | 存量，逐页整改时改 |
| 请 | `ClaudeDesktopSession.swift` | 6 | 存量，逐页整改时改 |
| 请 | `ClaudeQuotaAlert.swift` | 1 | 存量，逐页整改时改 |
| 请 | `CodexAccountLogin.swift` | 3 | 存量，逐页整改时改 |
| 请 | `CodexAccountSwitching.swift` | 7 | 存量，逐页整改时改 |
| 请 | `CodexExtensionManager.swift` | 33 | 存量，逐页整改时改 |
| 请 | `CodexQuotaAlert.swift` | 1 | 存量，逐页整改时改 |
| 请 | `CompatibilityHelper.swift` | 2 | 存量，逐页整改时改 |
| 请 | `ConfigBatchEditing.swift` | 2 | 存量，逐页整改时改 |
| 请 | `ConfigView.swift` | 1 | 存量，逐页整改时改 |
| 请 | `Core+Latency.swift` | 1 | 存量，逐页整改时改 |
| 请 | `Core+Profiles.swift` | 26 | 存量，逐页整改时改 |
| 请 | `Core+Routing.swift` | 1 | 存量，逐页整改时改 |
| 请 | `Core+SystemProxy.swift` | 2 | 存量，逐页整改时改 |
| 请 | `Core.swift` | 1 | 存量，逐页整改时改 |
| 请 | `DNSSettingsView.swift` | 2 | 存量，逐页整改时改 |
| 请 | `DesktopCards.swift` | 3 | 存量，逐页整改时改 |
| 请 | `DiagnosticsExport.swift` | 2 | 存量，逐页整改时改 |
| 请 | `EgressGuard.swift` | 2 | 存量，逐页整改时改 |
| 请 | `EgressGuardView.swift` | 2 | 存量，逐页整改时改 |
| 请 | `EnhancedModePreflight.swift` | 1 | 存量，逐页整改时改 |
| 请 | `ExtensionsView.swift` | 3 | 存量，逐页整改时改 |
| 请 | `ExternalNode.swift` | 1 | 存量，逐页整改时改 |
| 请 | `FeedbackAttachments.swift` | 3 | 存量，逐页整改时改 |
| 请 | `GroupTestStream.swift` | 2 | 存量，逐页整改时改 |
| 请 | `HTTPExchange.swift` | 2 | 存量，逐页整改时改 |
| 请 | `Helper.swift` | 13 | 存量，逐页整改时改 |
| 请 | `HelperRecovery.swift` | 1 | 存量，逐页整改时改 |
| 请 | `License.swift` | 7 | 存量，逐页整改时改 |
| 请 | `MaintenanceSettingsView.swift` | 4 | 存量，逐页整改时改 |
| 请 | `MenuKitText.swift` | 1 | 存量，逐页整改时改 |
| 请 | `MenuLatencyTestView.swift` | 1 | 存量，逐页整改时改 |
| 请 | `MitmSettings.swift` | 2 | 存量，逐页整改时改 |
| 请 | `ModuleList.swift` | 1 | 存量，逐页整改时改 |
| 请 | `NetworkExtensionController.swift` | 1 | 存量，逐页整改时改 |
| 请 | `NewProfileSheet.swift` | 1 | 存量，逐页整改时改 |
| 请 | `NodeLibrary.swift` | 12 | 存量，逐页整改时改 |
| 请 | `NodeLibraryViews.swift` | 2 | 存量，逐页整改时改 |
| 请 | `PolicyGroupEditor.swift` | 1 | 存量，逐页整改时改 |
| 请 | `PolicyOrganization.swift` | 4 | 存量，逐页整改时改 |
| 请 | `ProfileBundle.swift` | 3 | 存量，逐页整改时改 |
| 请 | `ProfileConfigSection.swift` | 1 | 存量，逐页整改时改 |
| 请 | `ProfilePageConfig.swift` | 1 | 存量，逐页整改时改 |
| 请 | `ProfileStore.swift` | 5 | 存量，逐页整改时改 |
| 请 | `ProxyChainView.swift` | 1 | 存量，逐页整改时改 |
| 请 | `ProxyServicePage.swift` | 1 | 存量，逐页整改时改 |
| 请 | `Reports.swift` | 3 | 存量，逐页整改时改 |
| 请 | `RewriteView.swift` | 1 | 存量，逐页整改时改 |
| 请 | `RuleCatalog.swift` | 5 | 存量，逐页整改时改 |
| 请 | `RuleView.swift` | 1 | 存量，逐页整改时改 |
| 请 | `Sheets.swift` | 1 | 存量，逐页整改时改 |
| 请 | `StructuredConfig.swift` | 3 | 存量，逐页整改时改 |
| 请 | `SubscriptionChanges.swift` | 2 | 存量，逐页整改时改 |
| 请 | `Subscriptions.swift` | 4 | 存量，逐页整改时改 |
| 请 | `System.swift` | 2 | 存量，逐页整改时改 |
