# 颜色与格式的例外登记

`DesignTokenLintTests` 逐文件核对本表处数，增加或减少都要复核。待整改的判定色、普通图标与徽标强调色、分散的人读日期和数字格式已清理；下表只保留 6.4 允许的选中、开关、链接、焦点、未读标记及机器格式。判定颜色只从 `Verdict` 取，显示格式只从 `DisplayFormat` 取。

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
