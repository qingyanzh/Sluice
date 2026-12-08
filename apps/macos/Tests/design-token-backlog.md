# 颜色与格式的待整改名单


`DesignTokenLintTests` 读这张表：每行是一个文件里还没整改的处数，检查只允许处数不增加；整改后处数变少，检查要求把这一行改小，整改完删行。“写法粗分”按每处的写法自动归类，只作整改时的线索，逐处以 6.4、6.7 为准。“机器格式”是文件名、日志戳这类不给人看的格式，按名单保留。

| 检查 | 文件 | 处数 | 写法粗分：符号 |
| --- | --- | --- | --- |
| 判定色 | `AccountExtensionCard.swift` | 1 | 视图里判定 1：`AccountExtensionCard.body` |
| 判定色 | `AccountManagementComponents.swift` | 3 | 视图里判定 3：`AccountRefreshButton.body`、`SavedAccountCard.body` |
| 判定色 | `ActivityView.swift` | 1 | 视图里判定 1：`TrafficCard.routeShares` |
| 判定色 | `AppEvents.swift` | 6 | 视图里判定 4、状态映射 2：`AppEventLevel.color`、`AppEventsButton.body`、`AppEventsView.body`、`NoticeStrip.toolbarLabel` |
| 判定色 | `ClaudeAccountsView.swift` | 2 | 提示与错误文字 2：`ClaudeAccountsView.body` |
| 判定色 | `Components.swift` | 14 | 视图里判定 7、状态映射 6、用量与阈值 1：`Core.tone`、`StatusOrb.color`、`StateOrb.lens`、`TogglePill.body`、`AnyButtonStyle.latencyStyle`、`LatencyBadge.body`、`SystemProxyToolbarSwitch.body`、`SidebarTakeover.row`、`AccentSlider.body` |
| 判定色 | `ConfigView.swift` | 5 | 视图里判定 4、提示与错误文字 1：`ConfigView.body`、`DotLabelStyle.drawHashMarksAndLabels`、`ConfigEditor.updateNSView` |
| 判定色 | `DNSView.swift` | 2 | 视图里判定 2：`DNSCacheView.body` |
| 判定色 | `DesignSystem.swift` | 1 | 视图里判定 1：`ErrorText.body` |
| 判定色 | `DesktopCards.swift` | 7 | 视图里判定 7：`AccountRowButton.body`、`AccountsDesktopCard.singleService`、`AccountsDesktopCard.column`、`AccountsDesktopCard.section`、`AccountsDesktopCard.codexSummary`、`AccountsDesktopCard.claudeSummary` |
| 判定色 | `EgressGuardPresentation.swift` | 12 | 视图里判定 12：`EgressGuardPresentation`、`EgressGuardPresentation.overall`、`EgressGuardPresentation.badge` |
| 判定色 | `EgressGuardView.swift` | 28 | 视图里判定 14、提示与错误文字 10、徽标 4：`EgressGuardView.body`、`EgressGuardView.hero`、`EgressGuardView.monitorTile`、`EgressGuardView.enhancedOnlyBadge`、`EgressGuardView.killSwitchBadge`、`EgressGuardView.dualStackNotice`、`EgressGuardView.exitRow`、`BlockFeed.detail`、`BlockDetail.body`、`EgressGuardEditor.exitsSection`、`EgressGuardEditor.exitOption`、`EgressGuardEditor.footer` |
| 判定色 | `ExtensionsView.swift` | 2 | 提示与错误文字 2：`ExtensionsView.codexContent`、`ExtensionsView.accountsSection` |
| 判定色 | `ExternalNode.swift` | 1 | 提示与错误文字 1：`ExternalNodeForm.body` |
| 判定色 | `GettingStarted.swift` | 1 | 视图里判定 1：`GettingStartedRows.body` |
| 判定色 | `GuardPrivacy.swift` | 3 | 状态映射 3：`GuardStatus.udpTone` |
| 判定色 | `Guide.swift` | 4 | 视图里判定 3、用量与阈值 1：`GuideWindow.body`、`GuideWindow.card` |
| 判定色 | `HTTPExchange.swift` | 1 | 视图里判定 1：`ScriptExecutionDetails.body` |
| 判定色 | `IPInfoView.swift` | 1 | 视图里判定 1：`IPAddressTile.body` |
| 判定色 | `LANDevices.swift` | 1 | 徽标 1：`LANDevicesSection.content` |
| 判定色 | `License.swift` | 8 | 视图里判定 5、状态映射 3：`AccountSettingsCard.body`、`AccountSettingsCard.signedIn`、`AccountSettingsCard.badge`、`AccountSignInView.body` |
| 判定色 | `MaintenanceSettingsView.swift` | 8 | 状态映射 4、视图里判定 2、徽标 2：`HelperSettingsCard.tone`、`DiagnosticsSettingsCard.body`、`DiagnosticsSettingsCard.fileLabel`、`CoreCapabilitiesCard.body` |
| 判定色 | `MitmSettings.swift` | 4 | 视图里判定 3、提示与错误文字 1：`MitmPopover.body`、`MitmPopover.certificateRow` |
| 判定色 | `ModuleList.swift` | 6 | 视图里判定 6：`ModuleCard.state`、`ModuleCard.body` |
| 判定色 | `NodeBrowser.swift` | 1 | 提示与错误文字 1：`NodeDetailSheet.body`（节点页 12-07 已改，剩详情弹框） |
| 判定色 | `NodeLibraryViews.swift` | 3 | 视图里判定 3：`LibraryRemovalSheet.body` |
| 判定色 | `NodePicker.swift` | 4 | 视图里判定 3、提示与错误文字 1：`ExitFinder.footer`、`ExitFinderResults.resultRow` |
| 判定色 | `NodeQuality.swift` | 5 | 用量与阈值 5：`NodeQualityBadge.body`、`NodeQualityDetail.body` |
| 判定色 | `PolicyFlow.swift` | 6 | 策略动作 6：`PolicyFlowWindow.body`、`PolicyFlowCanvas.color`、`PolicyFlowCanvas.style` |
| 判定色 | `PolicyGroupEditor.swift` | 3 | 提示与错误文字 2、徽标 1：`GroupConfigSheet.library`、`GroupConfigSheet.memberRow`、`GroupConfigSheet.footer` |
| 判定色 | `ProblemNotice.swift` | 3 | 视图里判定 3：`ProblemNoticeView.header`、`ProblemNoticeView.remedy`、`ProblemNoticeView.details` |
| 判定色 | `ProfileHistory.swift` | 4 | 视图里判定 4：`ChangeCount.body`、`DiffLine.body` |
| 判定色 | `ProxyServicePage.swift` | 1 | 徽标 1：`ProxyServicePage.hero` |
| 判定色 | `QuotaAlert.swift` | 3 | 视图里判定 3：`QuotaAlertNotice.body`、`QuotaAlertEditor.body` |
| 判定色 | `Reports.swift` | 3 | 视图里判定 2、提示与错误文字 1：`ReportsSettingsCard.body`、`SendDiagnosticsSheet.body` |
| 判定色 | `RewriteView.swift` | 3 | 视图里判定 2、徽标 1：`RewriteMitmSection.body`、`RewriteMitmSection.fact` |
| 判定色 | `RuleSetsView.swift` | 1 | 视图里判定 1：`RuleSetRow.body` |
| 判定色 | `ScriptsView.swift` | 1 | 提示与错误文字 1：`ScriptsView.body` |
| 判定色 | `SemanticColors.swift` | 3 | 状态映射 2、策略动作 1：`Semantic.outbound`、`LogLevel.color` |
| 判定色 | `SettingsViews.swift` | 2 | 视图里判定 2：`LoginItemCard.body`、`SettingsSectionContent.takeoverStatus` |
| 判定色 | `Sheets.swift` | 5 | 视图里判定 5：`SheetWell.edge`、`AddNodeSheet.pasteForm`、`AddSubscriptionSheet.body` |
| 判定色 | `StructuredConfigEditors.swift` | 2 | 视图里判定 2：`StructuredConfigEditors.body`、`RuleConfigSheet.problemLine` |
| 判定色 | `SubscriptionTraffic.swift` | 1 | 用量与阈值 1：`SubscriptionTrafficLayout.single` |
| 判定色 | `Subscriptions.swift` | 10 | 视图里判定与阈值：`SubscriptionNoticeBanner.body`、`SubscriptionCard.body`、`SubscriptionCard.expiryTone`、`SubscriptionCard.trafficTile`、`SkippedNodesRow.body`（订阅健康 12-07 收成 `SubscriptionHealth`） |
| 判定色 | `Theme.swift` | 4 | 视图里判定 4：`ThemedGlyph.body` |
| 判定色 | `TrafficStatsView.swift` | 1 | 视图里判定 1：`TrafficStatsView.liveBody` |
| 判定色 | `UpdateWindow.swift` | 4 | 状态映射 4：`UpdateView.tint`、`UpdateView.badge` |
| 判定色 | `Views.swift` | 1 | 提示与错误文字 1：`MainView.body` |
| 强调色 | `AccountManagementComponents.swift` | 5 | 胶囊或徽标 3、其他 1、标签文字 1：`SavedAccountQuota.tint`、`SavedAccountCard.body` |
| 强调色 | `ActivityOverview.swift` | 1 | 选中或开关 1：`RouteChoiceLink.body` |
| 强调色 | `ActivityView.swift` | 1 | 圆点 1：`TrafficCard.routeShares` |
| 强调色 | `AppEvents.swift` | 6 | 状态映射 1、选中或开关 1、胶囊或徽标 1、其他 1、圆点 1、原地文字按钮 1：`AppEventLevel.color`、`AppEventsButton.body`、`NoticeStrip.toolbarLabel`、`NoticeStrip.bell`、`NoticeStrip.message` |
| 强调色 | `AppPicker.swift` | 2 | 选中或开关 1、原地文字按钮 1：`PickerRow.body`、`AppPicker.body` |
| 强调色 | `CommandPalette.swift` | 1 | 选中或开关 1：`CommandPalette.row` |
| 强调色 | `Components.swift` | 11 | 选中或开关 7、胶囊或徽标 2、其他 2：`IconTile.tone`、`TogglePill.body`、`SearchField.body`、`GlassSegmented.legacy`、`ResizablePane.body`、`PageStateButton.body`、`SystemProxyToolbarSwitch.body`、`SidebarTakeover.row`、`AccentSlider.body` |
| 强调色 | `ConfigView.swift` | 2 | 其他 1、选中或开关 1：`ConfigEditor.updateNSView`、`ConfigPageProfileList.body` |
| 强调色 | `RequestsTable.swift` | 2 | 选中或开关 2：`DashboardRequestsView.actions` |
| 强调色 | `DesignSystem.swift` | 8 | 描边或光晕 4、其他 2、选中或开关 2：`CardSurface.body`、`CardSurface.lit`、`LegacyRoundIconStyle.makeBody`、`TileButtonStyle.makeBody`、`LegacyPrimaryCapsuleStyle.makeBody`、`LegacyTintedCapsuleStyle.makeBody`、`RowHighlight.body` |
| 强调色 | `DesktopCards.swift` | 3 | 普通图标 1、其他 1、标签文字 1：`DesktopCardRoot.body`、`CardTag.tone`、`AccountList.row` |
| 强调色 | `EgressGuardView.swift` | 12 | 选中或开关 6、原地文字按钮 3、胶囊或徽标 2、标签文字 1：`EgressGuardView.killSwitchBadge`、`EgressGuardView.card`、`BlockFeed.body`、`EgressGuardEditor.exitOption`、`EgressGuardEditor.choice`、`EgressGuardEditor.coverageSection` |
| 强调色 | `ExtensionsView.swift` | 1 | 普通图标 1：`AccountTool.icon` |
| 强调色 | `GettingStarted.swift` | 1 | 选中或开关 1：`GettingStartedRows.body` |
| 强调色 | `Guide.swift` | 4 | 选中或开关 2、描边或光晕 2：`GuideWindow.card`、`GuideRing.body` |
| 强调色 | `License.swift` | 2 | 选中或开关 1、普通图标 1：`AccountSignInView.field`、`AccountSignInView.benefit` |
| 强调色 | `ListReorder.swift` | 5 | 描边或光晕 2、胶囊或徽标 2、普通图标 1：`InsertionMarker.body`、`ReorderPreview.body` |
| 强调色 | `MaintenanceSettingsView.swift` | 1 | 胶囊或徽标 1：`UpdateSettingsCard.body` |
| 强调色 | `ModuleList.swift` | 2 | 其他 1、选中或开关 1：`ModuleCard.state`、`ModuleCard.body` |
| 强调色 | `NewProfileSheet.swift` | 12 | 选中或开关 7、原地文字按钮 1、普通图标 1、标签文字 1、胶囊或徽标 1、描边或光晕 1：`ProfileNodeScopeSection.body`、`RadioRow.body`、`CheckRow.body`、`ProfileKindCard.body`、`KindCardFill.body` |
| 强调色 | `NodeBrowser.swift` | 1 | 选中或开关 1：`NodesView.filterMenu`（筛选生效时工具栏符号用强调色，9.3 用户已定） |
| 强调色 | `NodePicker.swift` | 2 | 原地文字按钮 1、选中或开关 1：`NodeChecklist.section`、`ExitFinderResults.familyLine` |
| 强调色 | `PolicyFlow.swift` | 2 | 其他 2：`PolicyFlowWindow.body`、`PolicyFlowCanvas.color` |
| 强调色 | `PolicyGroupEditor.swift` | 2 | 选中或开关 1、其他 1：`GroupConfigSheet.library`、`FlowChips.body` |
| 强调色 | `ProblemNotice.swift` | 1 | 原地文字按钮 1：`ProblemNoticeView.details` |
| 强调色 | `ProfileSwitcher.swift` | 5 | 其他 2、描边或光晕 1、选中或开关 1、普通图标 1：`ProfileBadge.badge`、`ProfileSwitcher.list` |
| 强调色 | `ProxyChainView.swift` | 1 | 标签文字 1：`ProxyChainEditor.body` |
| 强调色 | `ProxyServicePage.swift` | 1 | 胶囊或徽标 1：`ProxyServicePage.hero` |
| 强调色 | `QuotaAlert.swift` | 3 | 胶囊或徽标 2、选中或开关 1：`QuotaChoiceStyle.makeBody` |
| 强调色 | `SemanticColors.swift` | 3 | 状态映射 3：`Semantic.outbound`、`Semantic.ruleType`、`LogLevel.color` |
| 强调色 | `SettingsViews.swift` | 4 | 选中或开关 2、胶囊或徽标 2：`FeatureCard.body`、`SettingsSectionContent.takeoverStatus`、`AppearancePicker.body`、`AppearancePicker.window` |
| 强调色 | `Sheets.swift` | 3 | 选中或开关 2、普通图标 1：`SheetWell.edge`、`SheetPicker.well`、`SheetChoiceList.body` |
| 强调色 | `StructuredConfigEditors.swift` | 1 | 原地文字按钮 1：`RuleConfigSheet.conditionEditor` |
| 强调色 | `SubscriptionTraffic.swift` | 1 | 其他 1：`SubscriptionTrafficLayout.body` |
| 强调色 | `Subscriptions.swift` | 3 | 普通图标 1、描边或光晕 1、选中或开关 1：`SubscriptionNoticeBanner.body`、`SubscriptionCard.body` |
| 强调色 | `Theme.swift` | 1 | 其他 1：`ThemedGlyph.body` |
| 强调色 | `TokenUsageView.swift` | 1 | 选中或开关 1：`TokenUsageSection.chart` |
| 强调色 | `TrafficStatsView.swift` | 3 | 其他 3：`TrafficStatsView.rateChart` |
| 强调色 | `UndoToast.swift` | 1 | 原地文字按钮 1：`UndoToast.body` |
| 强调色 | `UpdateWindow.swift` | 6 | 状态映射 2、胶囊或徽标 2、标签文字 1、圆点 1：`UpdateView.tint`、`UpdateView.badge`、`UpdateView.chip`、`UpdateView.content` |
| 强调色 | `Views.swift` | 2 | 选中或开关 2：`SidebarSelection.body`、`SidebarRow.body`（主窗口与设置窗口侧栏共用） |
| 格式 | `AccountManagementComponents.swift` | 7 | 日期时间 5、百分比 2：`SavedAccountCard.body`、`SavedAccountCard.compactDate`、`QuotaBar.body`、`SavedAccountQuotaRow.body` |
| 格式 | `AppEvents.swift` | 2 | 日期时间 2：`AppEventsView.body` |
| 格式 | `ClaudeCodeSessions.swift` | 2 | 机器格式 2（备份文件名与失败记录的时间戳）：`ClaudeCodeSessions.stamp`、`ClaudeSessionSaveLog.failures` |
| 格式 | `Core.swift` | 2 | 时间戳 1、字节 1：`shortTime`、`formatBytes` |
| 格式 | `CoreModels.swift` | 4 | 延迟或耗时 3、日期时间 1：`ConnectionNote.text`、`Connection` |
| 格式 | `DesktopCards.swift` | 6 | 百分比 3、小数 2、日期时间 1：`QuotaRing.body`、`QuotaLine.body`、`QuotaLine.reset`、`QuotaGauge.body` |
| 格式 | `EgressGuardView.swift` | 2 | 日期时间 2：`BlockDetail.body`、`BlockDetail.summary` |
| 格式 | `HTTPExchange.swift` | 1 | 延迟或耗时 1：`Core.replay` |
| 格式 | `Latency.swift` | 1 | 延迟或耗时 1：`latencyText` |
| 格式 | `License.swift` | 2 | 日期时间 2：`AccountSettingsCard.statusLine`、`AccountSettingsCard.deviceLine` |
| 格式 | `MaintenanceSettingsView.swift` | 1 | 日期时间 1：`UpdateSettingsCard.lastCheck` |
| 格式 | `NodeBrowser.swift` | 2 | 延迟或耗时 2：`NodeDetailSheet.body` |
| 格式 | `NodeQuality.swift` | 2 | 日期时间 1、延迟或耗时 1：`NodeQualityDetail.body` |
| 格式 | `NoticeCatalog.swift` | 3 | 日期时间 3：`NoticeCatalog.cachePhrase`、`NoticeCatalog.dateText` |
| 格式 | `ProfileBundle.swift` | 2 | 机器格式 1、日期时间 1：`ProfileBundle.exportInteractively`、`ProfileBundle.restoreInteractively` |
| 格式 | `ProfileHistory.swift` | 1 | 机器格式 1（历史文件名）：`ProfileHistory.directory` |
| 格式 | `RequestActions.swift` | 1 | 日期时间 1：`RequestFacts.httpID` |
| 格式 | `RuleSetsView.swift` | 2 | 数字 2：`RuleSetRow.body` |
| 格式 | `Scripts.swift` | 1 | 延迟或耗时 1：`ScriptRunStatus.detailTitle` |
| 格式 | `ScriptsView.swift` | 2 | 日期时间 2：`ScriptsView.body` |
| 格式 | `SubscriptionTraffic.swift` | 1 | 机器格式 1（流量账本的日期键）：`SubscriptionTrafficLedger.rename` |
| 格式 | `Subscriptions.swift` | 4 | 日期时间 2、字节 1、数字 1：`SubscriptionFormat.bytes`、`SubscriptionFormat.expiry`、`SubscriptionFormat.relative`、`SubscriptionCard.detailTiles` |
| 格式 | `TakeoverTransition.swift` | 1 | 小数 1：`TakeoverTransition.format` |
| 格式 | `TokenUsage.swift` | 1 | 小数 1：`TokenReport.amount` |
| 格式 | `TokenUsageView.swift` | 2 | 百分比 2：`TokenUsageSection.summary`、`TokenUsageSection.percent` |
| 格式 | `TrafficStatsView.swift` | 1 | 百分比 1：`TrafficStatsView.totalsTable` |
| 格式 | `UpdateWindow.swift` | 1 | 字节 1：`showUpdateFound` |
| 提示灰控件 | `AppEvents.swift` | 1 | 文字按钮用 ink3 1：`NoticeStrip` 的“查看日志” |
| 提示灰控件 | `EgressGuardView.swift` | 1 | 文字按钮用 ink3 1：`EgressGuardEditor` 的“全部清除” |
