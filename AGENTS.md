# 工作约定

- 开始开发前先读 `docs/development.md`（进度、规划、关键设计、验证方法和本机环境的坑），不必回看对话历史；每次开发结束时更新它：“开发记录”最上面加一条，“当前状态”和“规划”按实际调整。它是唯一的进度文档，不另建按日期或按改动划分的报告。
- 每次部署服务器前，先检查磁盘空间和正在运行的构建任务，清理已确认无用的失败构建残留、过期编译缓存和传输临时文件；保留当前及回滚版本、数据库与备份、下载包和扩展文件。不要在构建运行时清理其缓存。清理后核对磁盘占用和服务状态。
- 只有用户明确要求打包时，才运行应用包或 DMG 打包脚本。修复代码、合并分支后不要自动打包；正常的构建检查和测试可以执行。
- 行为变化时同步更新 `README.md` 和 `docs/` 中已有的文档；不要新建按日期或按改动划分的报告。
- 提交前跑与改动相关的测试（见下文）。界面文案以中文为主，英文放在 `apps/macos/Localization/`。

# 开发说明

## 产品定位

Sluice 是功能强大的专业网络代理软件。主线是自定义配置，策略组、规则、DNS、MITM、重写等能力按专业用户的需要做完整；智能配置是给新手的兼容选项（规则由 Sluice 托管，可取消托管）。导入只取节点，节点全局共享。详见 `docs/development.md`。

## 仓库结构

| 路径 | 内容 |
| --- | --- |
| `src/` | Rust 内核（crate `sluice`）：入站、各出站协议、规则与路由、DNS、TUN、MITM、订阅、控制 API。`main.rs` 是命令行入口，`api.rs` 顶部注释列出全部 API 端点，`config.rs` 是配置解析的唯一依据。诊断 `diag::bundle_servers` 同时读取配置、节点库和已缓存订阅，缓存目录与异步载入共用 `resource_cache::directory_for_profile` 的所有者判定；配置里写的用户路径（MITM CA 等）用 `resource_cache::user_home` / `profile_path` 按配置所属用户和配置文件夹解析，不读 `HOME` 或工作目录（Helper 的 root 内核没有 `HOME`）。`router.rs` 的实现分在 `src/router/`（`relay` 链路、`rules` 规则匹配、`guard` 守护、`health` 测速与健康检查及两组测试）；规则匹配先查 `rule_index`（`DOMAIN`/`DOMAIN-SUFFIX`/`IP-CIDR` 的首个命中），再按序检查其前的其他规则，改匹配语义时同步 `RuleIndex` 并在 `the_rule_index_picks_the_same_rule_as_checking_in_order` 加用例。`capability` 记录各能力的实际状态（`/v1/status`、`capabilities.json`）。`problem` 是需要告诉用户的问题：在出错处用 `Cause` 标原因代码，`Board` 按分区保存当前问题（重载整体替换），`/v1/problems` 读取；不要让应用从日志或错误文字推断原因。fake IP 只有一张表 `fakeip::Pool`（增强模式运行时 `fakeip::install`，跨重启保存在配置所属用户缓存的 `fake-ip.tsv`），客户端给出的目标一律经 `Router::destination`（`src/router/destination.rs`）还原：隧道、HTTP/SOCKS5（含 UDP）、ICMP、系统扩展都走它，`decide_with`/`dispatch_with`/`route_udp_decision_with` 也再走一遍，`Router::refuse_fake_dial` 拒绝任何发往 fake IP 的连接；新增入口不要自己转换 fake IP，先调 `destination`（表里没有时用 `needs_name` 判断要先读名字）。改动系统的命令（路由、DNS、转发、utun 地址）都经 `sysnet::sh` → `privileged`：root 时直接执行，`run --privileged-fd` 时交给 `sluice netops` 按 `privileged::check` 白名单执行；新增这类命令要同时放进白名单和它的测试。订阅节点以 mihomo 为参照：YAML 节点经 `yaml_nodes::import`，按 `resources/mihomo-node-options.json`（`scripts/ci/mihomo_options.py` 从 mihomo 源码生成，每周 `--check`）判断——mihomo 不读的键忽略并上报，mihomo 读而 Sluice 不支持的让节点“暂不支持”；分享链接由 `Query` 记录读过的参数，没读的上报；不要再加悄悄去参数的兜底。`udp::DatagramFragments` 为 Hysteria v1/v2 共用的有界分片重组，限制条目、字节与存活时间，调用前先检查会话仍有效。控制 API 除 `GET`/`HEAD /v1/status`（未带令牌时只报就绪）外全部要令牌，新增接口不要开例外，调用它的脚本和测试都要带令牌。脚本经 `script::worker` 的 `Bridge` 访问内核：`sluice run` 调 `enable_process_host` 后脚本在 `sluice script-worker` 子进程（降权、纯计算沙盒）里跑，调用经管道由 `LocalBridge` 回答；NE 或子进程起不来时在进程内执行。新增给脚本的能力要加在 `Bridge` 上，不要在 `run` 里直接用 router 或 store。内核的锁一律用 `parking_lot`（`clippy.toml` 禁止 std `Mutex`/`RwLock`/`Condvar`：std 锁被一次 panic 毒化后，此后每次加锁都会失败）。worker 启动先关掉继承来的全部描述符（`close_inherited`），内核自己打开的敏感描述符（utun 见 `tun::close_on_exec`）也要设 `FD_CLOEXEC`。 |
| `apps/macos/` | SwiftUI 应用（Swift Package）。`SluiceApp` 是界面，`SluiceHelper` 是特权辅助程序（系统代理、root 内核），`SluiceTunnel` 是 Network Extension，`SluiceHelperShared` 是两者共用的 XPC 协议。 |
| `server/` | 独立 Rust 项目：账户服务 `sluice-account` 与网关 `sluice-gateway`（许可证、订单、管理后台）。不参与内核构建。`entitlement.rs` 保存只追加的授权流水与重放，`licenses` 是事务内更新的投影；旧订单不能可靠重建时标 `manual_review`，不能自动退款。 |
| `website/` | 官网，纯 HTML/CSS/JS，无构建步骤。API 约定见 `website/AUTH.md`。 |
| `deploy/` | 服务器部署（Docker、Caddy、systemd）与升级手册。 |
| `scripts/` | 打包、发布、本地检查和 CI 脚本（`scripts/ci/`）。 |
| `vendor/h3/`、`vendor/h3-quinn/` | 打过补丁的 h3 与 h3-quinn（`finish` 等对端确认上传），补丁说明见各自的 `SLUICE-PATCH.md`。 |
| `resources/` | 内置 GeoIP 数据库与 Sparkle 公钥，来源和校验值见 `resources/README.md`。 |
| `docs/` | 用户指南、Helper、发布、测试矩阵、设计语言。 |

## macOS 应用代码分布（`apps/macos/Sources/SluiceApp/`）

- `Core` 分在四个文件：`Core.swift`（状态、生命周期、操作、输出解析）、`Core+Profiles.swift`（配置文件、编辑与订阅）、`Core+SystemProxy.swift`（系统代理与增强模式接管）、`CoreModels.swift`（日志、连接、配置摘要等数据类型）。写系统代理的路径都经 `Core.takeoverSystem`，测试设 `takeoverSystemOverride` 就不会碰真实 Helper。
- `Core.swift`：应用状态核心（`Core` 类），负责内核进程、Helper、系统代理与增强模式接管、配置切换。接管流程的状态机在 `TakeoverTransition.swift`。被其他程序抢占时的夺回在 `TakeoverKeeper.swift`：`SystemProxyWatch` 监听全局代理变化，`Core.proxyClaimed` 为真时立即改回（`ProxyReclaimPacer` 只限每秒一次，不留等待空档；PAC 与自动发现也算被占用）；内核的 `takeover` 事件（`sysnet::reclaim_routes`）报告被覆盖的隧道路由。应用崩溃时 Helper 保留内核与为它保留的系统代理（`ProxyLease.kept`），重新打开的应用经 `Core.adoptHelperCore` / XPC `adopt` 接管，不要再改回“应用退出就停内核”。网络变化时 `networkEnvironmentChanged` 先问内核 `POST /v1/network/refresh`（`sysnet::refresh_pinned`）：同一网卡只改路由不重启，换了网卡才重启增强模式。最近请求由 `Core.mergedConnections` 与内核快照合并（应用保留 2000 条，跨内核重启不清空；列表按 ID 有序，刷新时按二分查找原地更新）。策略组与模式靠事件：内核在手动选择、自动选择、测速结果、出站模式或全局出口变化时发 `policies` 事件（`live::policies_changed`，250 ms 内合并为一个），应用收到后读取；事件流连着时 `Core.poll` 每 5 秒一轮（断开立即恢复每秒一轮），另每 30 秒兜底读一次策略组，照顾 Helper 保留下来的旧内核。改变这些状态的新代码要调 `policies_changed`。 子进程 stdout 按原始字节交给 `CoreLogLines`，完整行才解码 UTF-8；出口地区批量检查绑定配置路径与监控代次，过期结果不写回。`Core` 是 `@Observable`：视图用 `@Environment(Core.self)` 取得它，只在 body 读到的属性变化时重绘；视图以外要跟随 Core 的变化用 `ObservationWatch`（`ObservationWatch.swift`），不要再用 Combine；Core 从 UserDefaults 读出的值在 getter 里调 `access(keyPath:)`、写入时包在 `withMutation(keyPath:)` 里，否则界面不会刷新。不在应用包里运行时（`swift run`、测试）内核由 `Core.developmentCore` 决定：`SLUICE_CORE`，否则取 `target/release` 与 `target/debug` 中较新的一个；测试要用真实内核时调它，不要自己拼路径。日志、连接和流量等高频数据放在 `Core.live`（`LiveFeed`）；页面读取这些数据时，要把 `body` 包在 `LiveScope(core.live) { … }` 里，否则不会随数据刷新。
- `Views.swift`：`Pane` 侧栏枚举、`Sidebar`、`MainView`。`MainView.keptAlive`（活动、请求）打开后常驻、切换时只显示或隐藏，其余页面每次重建；隐藏的页面 `pageActive` 为假，`LiveScope` 暂停实时刷新，需要随页面显隐开关的工作用 `onPageVisibility`，不要用 `onAppear`/`onDisappear`。各页面分在 `ActivityView`、`RequestsView`、`PolicyBrowserView`、`Subscriptions`、`NodeBrowser`、`RuleView`、`LogsView`、`DNSView`、`ConfigView`、`RuleSetsView`、`ModuleList`、`ScriptsView`、`RewriteView` 等文件。侧栏见 `Pane.sections`：只放日常去处，三组带名称：概览（活动、请求、日志）、代理（策略、节点、规则、出口守护）、扩展（账号切换），不嵌套不折叠；规则集、模块、脚本、重写与解密、DNS、代理服务是 `Pane.advanced`，在 `AdvancedConfigWindow.swift` 的“高级配置”窗口（`Window` id `advanced`，选中页存 `advanced.pane`），`MainView` 收到这些页时改为打开该窗口；“配置”页由顶部的配置切换行进入（打开时该行显示选中，`SidebarSelection` 三个窗口共用）；底部是“高级配置”“面板”“设置”三行；侧栏顶部只有配置切换行（名称下显示运行状态和类型，没有单独的状态行），搜索是工具栏的放大镜按钮（⌘K）。DNS 页只放设置，缓存在面板的“DNS 缓存”。设计理由见 `docs/design-language.md`“Pages and windows”。设置窗口是 `SettingsViews.swift` 的 `SettingsWindow`：与主窗口同样的侧栏行（系统侧栏材质 `SidebarMaterial`）、左上角标题和卡片，左侧可搜索的分类（`SettingsWindowPane`），右侧由 `SettingsSectionContent` 组合原有分区，在 `SluiceApp.swift` 的 `Settings` 场景里；只放应用级设置，属于配置的监听端口、局域网共享和网关模式在主窗口的“代理服务”页（`ProxyServicePage.swift`）。不要再把设置塞回主窗口的页面。功能不同的界面各用一页或一个窗口（`openWindow`），不要用标签挤在一页。
- `NewProfileSheet.swift`：新建配置（两张类型卡片 + 名称、规则、使用节点三组行，两种类型行数相同）；`ProfileNodeChoice` / `ProfileNodeScopeSection` 是“使用节点”的模型和行，`NodeScopeSheet` 复用；`FormSection`、`RadioRow`、`CheckRow` 是分组表单部件。`ProfileSwitcher.swift` 是侧栏的配置切换行与弹出列表（`ProfileBadge`），`ProfileOverview.swift` 是“配置”页的当前配置说明卡。`NodeRegion` 按节点名给出地区旗帜（台湾用文字，避免中国区系统显示方框）。
- `Theme.swift`：两种界面风格只由外观决定，没有单独的风格设置：浅色是“清澈”（`InterfaceTheme.minimal`），深色是“墨蓝石板”（`.vivid`，`InterfaceTheme.current` 按应用实际外观判断，`themeRoot()` 应用“设置 → 外观”）。深色的配色是 `DS.dynamic` 的第三个参数；`heroCard`、`ThemedGlyph`、`onHero` 是主卡、图标和卡内控件，规范见 `docs/design-language.md`“Styles”。
- `URLCommand.swift`：`sluice://` 链接（快捷指令、`open`）。`URLCommand.parse` 是纯逻辑，有单元测试；除打开页面外的操作在 `urlControl.allowed` 关闭时逐次询问。`LANDevices.swift`：“代理服务”页的局域网设备，按连接来源地址汇总（`LANDevice.summarize`），设备名和 MAC 在后台查。
- `ProfileHistory.swift`：每次保存前把被替换的版本留在 `.history/<配置文件名>/`（`Core.persistConfig`、`ProfileStore.replace` 调 `ProfileHistory.record`，新的写配置路径也要调），“配置”页的“历史版本”窗口显示差异并经 `saveConfig` 恢复。`ProfileBundle.swift`：配置包导出与恢复（替换整套，不合并；先 `sluice check --structure` 逐份检查，再备份到 `.backup-<时间>`；收配置、节点库、节点选择和节点库订阅读取的本地文件（`subscription-files/`，恢复时改写节点库地址），不含 CA）。`RouteTrace.swift`：请求菜单的“路由追踪…”，读内核 `GET /v1/trace`（`src/router/trace.rs`）。`NodeQuality.swift`：从 `Core.nodeLatencies` 的变化按小时记录节点可用率与延迟（`node-quality.json`，14 天），节点详情显示。
- `CommandPalette.swift`：命令面板（⌘K）。`CommandPaletteModel` 是纯逻辑（按当前状态列出命令、按关键词过滤），有单元测试；新增全局操作时在这里加一条命令。
- `NetworkHealth.swift`：物理连接与实际联网状态分开，运行时经实际 HTTP 监听器做限时 HTTPS 探测，连续失败后集中提示，恢复后复检守护出口。检测绑定配置、控制和网络代次，休眠暂停；只折叠检测失败的重复展示，不改守护、路由和断网保护。隔离测试和附着模式不自动联网。
- `../SluiceMenuKit/`：共用菜单绘制（`MenuColumnView`、`MenuLatencyTestView`、`MenuBarLabel`、`MenuPalette`）与 Mach 端口协议 `MenuBridgeProtocol.swift`；`MenuPeerIdentity.swift` 配合 `../SluiceMenuIPC/` 的 C 消息封装按每条消息的 audit token 校验同一外层应用包与签名团队（含回复），重连先验证 ping 回复；`../SluiceMenuBar/` 和 `MenuBarBridge.swift` 让菜单能在其他应用全屏时显示，避开 macOS 26 对有 Dock 图标应用的限制。主应用的 `MenuBarStatusItem` 构建菜单，`MenuSerializer` 转成行数据发送给辅助程序，辅助程序绘制并回传选中行；辅助程序缺失（如 `swift run`）或退出时回退到主应用自己的状态栏图标。
- `SubscriptionLibrary.swift`：订阅库第一版只剩迁移用的读取（`entries(in:)`、`isReference`）。节点库在 `NodeLibrary.swift`（数据与写入）、`NodeLibraryViews.swift`（表单）、`NodeLibraryMigration.swift`（升级迁移）；`ProfileStore.swift` 的 `ProfileFileEdits` 在迁移、恢复和选择文件改名时预先准备全部字节、复核原文件并在写入失败时撤回，设计见 `docs/development.md`“关键设计 → 节点库与配置”。
- `Scripts.swift` / `ScriptsView.swift`：“规则 → 脚本”的状态模型、配置开关、cron 运行、通知解码/去重与系统通知；内核宿主在 `src/script/`（QuickJS worker、桥接、存储、HTTP 客户端、DNS 返回、事件/cron），HTTP 钩子在 `src/mitm_script.rs`，分流在 `Router::eval`，DNS 接入在 `Resolver::query`。`ConnInfo.internal`、脚本任务标记与 DNS 引导/节点解析标记共同防止重入；修改时同步测试内存 origin 和控制 API 双工夹具。
- `RuleSetsView.swift`：“规则集”页（`Pane.ruleSets`），一张表（`RuleSetTable`），数据来自内核 `GET /v1/rulesets`（`Router::rule_set_usage`、`RuleSet::status`/`hits`）。
- `ModuleList.swift`：模块（`[Module]`）。`ModuleEntry`/`ModuleConfig` 读写 `[Module]` 行，`ModulesView` 是“模块”页（`Pane.modules`），添加前经 `sluice module-preview` 读取；合并规则在内核 `src/module.rs`，`[Script]` 与其他前置段一起合并，相对资源按模块来源定位，远程模块不能引用本地文件。
- `PolicyFlow.swift`：引用关系窗口（`Window` id `policy-flow`），规则与策略组经 `Core.loadedRulesAndGroups` 同一次载入。`PolicyFlowLayout` 把规则条数记在被选中的方块上（不另画规则列）、策略组按深度分列、出口（直连、拒绝、节点）统一在最后一列且各只一个，多于四个节点的组收成“N 个节点”（节点相同的组共用），`untangle` 按重心法排序以减少交叉；`PolicyFlowCanvas` 用锚点画贝塞尔连线，悬停预览、点按固定上下游。
- `NodeBrowser.swift` 的 `NodeSource` / `NodeSourceList`：节点页左侧的来源列表（`nodes.source` 记住选择），选中订阅时右侧嵌入 `SubscriptionsView(only:)`。首页订阅流量只列当前配置的策略组用到的订阅，排版在 `SubscriptionTraffic.swift` 的 `SubscriptionTrafficLayout`（按 1、2、3、更多个订阅分别排版）。
- `RequestActions.swift`：请求的共用部分。`RequestFacts` 统一最近请求、活动连接和面板行的数据；`RequestMenu` 把菜单生成为数据（`RequestMenuEntry`），右键菜单和详情面板 `DashboardDetailPanel` 都从它渲染；`RequestRules` 负责“从请求新建规则”的文本改动。三处请求列表新增操作时只改这里。
- `DashboardRequests.swift`：请求行（`DashboardRequest`）、表格单元格和底部详情面板 `DashboardDetailPanel`。主窗口“请求”页（`RequestsView`）和面板窗口共用 `DashboardView.swift` 的 `DashboardRequestsView`（主窗口传入 `mode` 切换最近/活动），改请求界面只改这一处。不在应用包里的程序图标由 `AppNames.standInIcon` 选代表应用（`serviceIcons`）。进程图标和名称由 `AppNames` 按内核上报的可执行文件路径解析，`AppNames.client` 在解码连接时登记路径；Sluice 自己的请求用 `AppNames.internalClient` 表示。
- `MitmSettings.swift`：面板里的 MITM 设置（`MitmPopover`）。`MitmSettings` 只改写 `[MITM]` 的 `hostname`、`enable`、`http-capture` 三个键，其余行原样保留；`MitmCertificate` 检查 `sluice mitm gen-ca` 生成的证书是否受信任。
- `HTTPExchange.swift`：请求的 HTTP 详情（方法、URL、请求头与响应头）、cURL 导出和重放，数据来自内核 `src/conns.rs` 的 `HttpExchange`（MITM 转发时在 `src/mitm.rs` 记录：头完整保留，正文边转发边抄下开头 32 KB，不缓存）。
- `EgressGuard.swift` / `EgressGuardView.swift`：出口守护（侧栏“代理”下的独立页 `Pane.egressGuard`，`EgressGuardPage`）。`EgressGuardSettings` 整节重写配置里的 `[Egress Guard]`，`EgressGuardState` 保存内核 `/v1/guard` 的状态和断网保护状态；刷新按 Core 的 `controlGeneration`/配置路径与请求顺序丢弃旧响应，通知去重只保留当前快照，`Core.engageKillSwitchIfWanted` / `releaseKillSwitch` 在 Helper 后端开关 pf 断网保护（`SluiceHelper/KillSwitch.swift`），规则只放行 Helper 内核自己的 utun（`TunnelOwner` 从内核进程的 utun 控制套接字读出，内核退出即撤销，不按地址放行）；何时开关只由 `KillSwitchPolicy` 决定：只有用户的操作解除，启动失败或切换被撤回时保持（严格模式下还会开启），不要在失败路径里直接调用 `releaseKillSwitch`。拦截本身在内核 `src/guard.rs` 和 `Router::guard_watch`（只守护，默认）/ `Router::guard_route`（接管路由）。
- `AppPicker.swift` 是选择应用的停留式窗口（搜索、正在运行与已安装、可多选），规则编辑的 `PROCESS-BUNDLE` 和出口守护都用它；`NodePicker.swift` 是节点目录 `NodeCatalog`、可搜索的节点清单 `NodeChecklist`、获取出口 IP 的 `ExitFinder` 和出口节点选择 `RouteNodePicker`。挑选应用和节点都用这些窗口，不用多层子菜单。出口守护的“接管路由”只有一个“出口”列表：已有策略组，或“自定义节点组”（保存时写成策略组，默认名「服务名-出口」，可改名）。预设不分类：常用的（`EgressGuardPreset.commonIDs`）直接列出，其余收在“更多服务”里；共享清单存在服务器数据库（`server/src/guard.rs`，`/api/v1/guard/presets`、`/api/v1/guard/reports`，启动时合并 `website/guard/presets.json`）。`GuardPresetFeed` 每 10 分钟带 ETag 读取（失败时读静态 `/guard/presets.json`），内容有应用、域名、伴随地址（`companions`，只对刚用过该服务的程序守护，内核 `GuardDef::companions`）、地址段（`ips`）、开发者 Team ID（`teams`，只用于全部产品都属于该服务的厂商）、厂商包标识符前缀和废弃项，守护随之增删；`GuardAppScan` 每 6 小时按厂商前缀查找未守护的应用并加入，`GuardReporter` 把发现提交给服务器。没被列出却访问了守护域名的程序是“疑似应用”（内核 `Guard::suspect`，`/v1/guard` 的 `suspects`）：临时守护它的全部连接，`EgressGuardState.receive` 发通知，`Core.confirmSuspect` / `dismissSuspect` 加入或忽略。最后两层是复核与兜底（`Router::spawn_health_checks` 每 4 秒）：`Guard::audit` 用独立的 `expected_guard` 重新判断 Sluice 转发的每条连接（`ConnMeta::guard` 记录实际由哪个守护转发），不合规的断开并记入 `monitor.violations`；`Guard::sweep` 用 `process::flows` 检查本机所有已连接套接字，不在 Sluice 连接列表里的外网连接算绕过，守护相关的进 `monitor.leaks`，严格模式下 `Core.lockDown` 自动开启增强模式和断网保护。内核在系统扩展沙盒里看不到其他进程时，应用的 `GuardFlowFeed`（`SocketFlows` 读 libproc）把套接字发到 `/v1/guard/flows`。改动守护判断时，`expected_guard` 要同步，并在 `the_audit_and_the_routing_decision_agree` 测试里加上新情况，否则复核会断开正常连接。疑似应用要在 10 分钟内反复访问（`SUSPECT_CONTACTS`、`SUSPECT_SPREAD`）才成立，只访问一次只按域名守护。改内置预设时同步更新 `website/guard/presets.json`。
- `TokenUsage.swift` / `TokenUsageView.swift`：“账号切换”页（侧栏“扩展”分组，`Pane.extensions`）的 Token 用量。`TokenLogScanner` 读 `~/.codex/sessions` 与 `~/.claude/projects`，只解码带用量的行，之后只读追加部分；读到的用量按会话文件名记入 `TokenLedger`（`~/Library/Application Support/Sluice/token-usage.json`，5 分钟一格，Claude 另存消息 id 去重），日志删除或移动后仍从这里计入；`TokenUsageStore.startRecording` 从启动起每 5 分钟记录一次；`TokenReport` 按日（近 30 天）、周（近 12 周，周一起算）、月（近 6 个月）分柱汇总来源、模型和账号（日志读取范围 `TokenReport.horizon`，190 天），`TokenReport.tokens` 按大小选 M、B、T。Codex 按会话的 `creator_account_id` 对应已保存账号的 `workspace`；Claude 按 `ClaudeAccountTimeline`（`AccountUsageRefresh` 每 15 秒记录桌面端打开的账号）归属 `claude-desktop` 的用量。
- `ClaudeDesktopRestore.swift` / `ClaudeDataLayout.swift`：正在用的 Claude 账号以真实文件夹放在 Claude 自己的 `Application Support/Claude`（和 `Claude-3p`）；其他账号在旁边的 `Application Support/Claude Accounts/`（原有登录为 `Default`，已保存账号按 UUID；旧版放在 `Sluice/ClaudeDesktop/` 的会移过来），不在 Sluice 的数据里。切换时 `ClaudeDataLayout.activate` 把当前账号的文件夹移出、目标的移入：只在同一磁盘上改名（不复制），先检查全部目标、有冲突或有进程（含从文件夹里运行的 Claude Code，`processUses`）就一步不动，每个账号文件夹带身份标记 `.sluice-account`（记录丢失也认得出，标记与名称不符不移入），`.active` 记录当前账号且写在移出与移入之间，中断后下次切换接着完成；移出、移入前各确认 Claude 没在运行，并用 `lsof` 查存储锁；账号没变时不移动；不删除任何东西。切换（`ClaudeDesktopSession.open`，不带参数启动并按存储锁核对）、Claude 退出和应用启动（`ClaudeDesktopRestore.align`）时在 Claude 关闭后移动，所以从程序坞等处直接打开就是上次的账号（`claudeDesktop.lastOpened`，可用 `claudeDesktop.restoreLast` 关闭，关闭后换回原有登录）。移动不了时这次用 `--user-data-dir` 打开，从程序坞打开的实例才由旧的退出重开兜底。
- `ClaudeCodeSessionShare.swift`：Claude 各账号共用一份 Code 会话列表。Claude 只列出 `claude-code-sessions/<账号>/<组织>/`（`local_<id>.json`、`deleted_<id>`、`archived-sessions.idx` 等）里当前账号和组织的会话，对话记录本来就在共用的 `~/.claude/projects`；Claude 关闭时（`ClaudeDesktopSession.open` 切换前、`makeDefault` 即 Claude 退出和 Sluice 启动时），把全部账号文件夹（`ClaudeDataLayout.accountFolders`）里的每个这样的目录合并进 `Claude Accounts/.code-sessions` 并换成指向它的绝对符号链接，之后由 Claude 自己读写。同名项：目录逐项合并、归档索引与 `scheduled-tasks.json`（`scheduledTasks` 按 `id`、`recordedSkips`）取并集（`mergedList`，形状不符时按普通文件处理）、会话条目留最后活动更新的、其他文件留较新的，有项被移到一旁时发 `app.claude_sessions_set_aside`；没留下的移到 `Claude Accounts/.code-sessions-set-aside/<时间>/`，不删除；每个目录第一次合并前完整复制到 `.code-sessions-set-aside/before-sharing/<账号>/<组织>`（之后被改回普通目录再合并时不覆盖这份）；动手前和对调文件夹一样用 `ClaudeDataLayout.processUses` 检查每个账号文件夹，有进程在用就一步不动（`shareCodeSessions` 最多等 10 秒）；被 Claude 改回普通目录的下次重新合并；指向别处 `Claude Accounts/.code-sessions` 且目标已不存在的链接（换 Mac、改用户名，`isStale`）改指当前共用目录，目标仍存在的别处链接不碰；`config.json` 里有 `lastKnownAccountUuid` 但还没有会话目录的账号，按 `dxt:allowlistEnabled:<组织>` 预先建好链接（`expectedPlaces`）。`claudeDesktop.shareCodeSessions` 设为 false 时 `unshare` 把每个链接换回含共用内容副本的普通目录，共用目录保留。
- `ClaudeQuotaAlert.swift`：Claude 桌面账号的额度提醒。`ClaudeQuotaAdvisor` 是纯逻辑（过线判断与推荐账号），`ClaudeQuotaWatch` 在当前账号有新读数时发事件和系统通知；`ClaudeDesktopSwitch` 是账号页、桌面卡片和提醒共用的打开/切换入口。
- `DesktopCards.swift`：桌面卡片（出口守护卡片、账号卡片）。`DesktopCards` 按“设置 → 桌面卡片”里各自的开关（`desktopCard.<id>.enabled`）显示或隐藏 `DesktopCardPanel`（桌面图标之上、窗口之下的无边框面板），大小和位置按卡片分别记住；卡片里打开 Sluice 窗口经 `AppWindows`。守护状态的文字和配色来自 `EgressGuardPresentation`，与守护页共用。
- `NoticeCatalog.swift` / `Notice.swift`：提示文字的唯一来源。内核问题（`src/problem.rs`，代码表 `resources/problem-codes.txt`，经 `/v1/problems`、事件 `problems`、`catalog` 输出和 stderr 末行 `@problem`）与应用自己的事件都按代码在这里写成 `AppNotice`；`events.post` 只收 `AppNotice`，动作失败用 `Core.fail`，日志不生成事件。新增问题时内核加 `Code` 并在源头标 `Cause`，代码表与目录同步加，规范见 `docs/design-language.md`“Copy → Notices”。
- `AppEvents.swift`：事件（`AppEvents`，内核问题经 `sync` 按状态同步，结束的标“已恢复”）与通知条 `NoticeStrip`。通知条在窗口工具栏右侧、系统代理和增强模式按钮左边，不占页面的行；每页第一行 `PageHeaderRow`（`Components.swift`，由 `PaneHeader` 的 `leading`/`trailing` 生成）左边放筛选和搜索、右边放操作按钮；通知条平时只是铃铛（有未读时带一个点），只有警告、错误或持续存在的情况才显示文字（`NoticeStrip.speaks`），全部事件在点开的列表里；需要用户动手才能继续的问题（如辅助程序安装、批准、更新）由 `HelperPrompt` 用对话框询问。
- `SemanticColors.swift`：信息类别的配色（`Semantic`：出站、规则类型、协议；`LogLevel`：日志级别）和共用的 `RuleTypeTag`、路由日志解析 `RoutingLog`。日志、规则、请求和面板显示这些信息时都从这里取色，不要另写颜色。
- `Components.swift`：通用控件（状态点、按钮样式、`PaneHeader`、卡片、数字格式化、`ResizablePane`）。`PaneResize` 共用拖动起点与边界计算，宽度面板和请求详情高度都用它，避免重复累加手势的累计位移。`Sheets.swift` 是表单公共部件，`DesignSystem.swift` 里的 `DS` 是布局、颜色和字体令牌（规范见 `docs/design-language.md`）。新页面、表单和弹出框的按钮（`glassButton`、`glassMenu`）、图标容器（`IconTile`、`StateOrb`）、表面层级、配色和动效按该文档“Controls, colour hierarchy and motion”一节使用，不另写颜色、圆角或按钮样式。
- `API.swift` / `LiveAPI.swift`：控制 API 客户端与 SSE 事件流。`License.swift` 是许可证校验（零台数不可用；同步绑定请求代次与当前凭据，凭据、偏好和 HTTP 可注入隔离测试），`Updater.swift` 是 Sparkle 更新。

## 构建与测试

```bash
cargo build --release                 # 内核
cargo test                            # 内核单元测试
cargo clippy --all-targets -- -D warnings
cargo deny check                      # 依赖的安全公告、许可证与来源（deny.toml；服务端在 server/ 里另跑一次）
scripts/fuzz.sh 300                   # 六个解析器的模糊测试，各 300 秒（需 nightly 与 cargo-fuzz）
(cd apps/macos && swift build)        # 应用
(cd apps/macos && swift test)         # 应用测试
(cd server && cargo test && cargo clippy --all-targets -- -D warnings)
scripts/local-check.sh --help         # 离线综合检查（依赖须已缓存）
python3 -I scripts/perf-check.py      # 性能基线对比（benches/perf.rs；--save 记录本机基线）
cargo bench --bench soak -- --minutes 60   # 长时间运行查泄漏（只用 127.0.0.1）
```

- 网站预览：`.claude/launch.json` 里的 `website` 配置（端口 8765，演示模式）。要看后台管理或真实 API，先启动 `account`（端口 8081，管理员是 `admin@sluice.test`，验证码写在它的日志里，数据库在 `server/target/dev-accounts.db`），再启动 `gateway`（端口 8080）。
- `scripts/build-app.sh` 和 `scripts/build-dmg.sh` 属于打包，按上面的约定，用户要求时才运行。
- CI（`.github/workflows/ci.yml`）每次推送都跑 `build`（依赖审计、内核测试、clippy、安全检查、带真实内核的 `swift test`）和 `server`（依赖审计、测试、clippy）。工作流目前在 GitHub 上停用：账户付款失败时任务根本不会启动，恢复后用 `gh workflow enable CI` 启用。`e2e`、`interop`、`tun`、`helper`、`rules`、`mitm`、`subscription` 只在手动触发时运行。`.github/workflows/node-compat.yml` 每周一和手动触发时拉最新 mihomo 和公开文件，用 `scripts/ci/node_compat.py` 逐节点对照，与 `scripts/ci/node-compat-baseline.json` 比较（见 `docs/test-matrix.md`）。
- 系统代理、Helper 安装和真实 TUN 接管会改动本机网络，只在没有其他代理软件的机器上测试。用例和验证边界见 `docs/test-matrix.md`。

## 版本与发布

- 版本号以根目录 `Cargo.toml` 为准；`apps/macos/Tunnel/Info.plist` 要与它一致。打包时 `VERSION` 环境变量可以覆盖。
- 内核版本由 `build.rs` 从 `SLUICE_VERSION`（`scripts/build-app.sh` 打包时戳入，回退到 `Cargo.toml`）读取，崩溃报告/UA 会与应用一致——改动版本号不需要另外同步内核版本串。
- 发布一个版本的完整可执行清单见 `docs/release.md` 第 0 节（改版本号 → 验证 → 打包三条 DMG → `site-release` → 部署到网关 → 验证）。`scripts/site-release.sh` 会更新网站版本号、下载链接和 appcast；服务器升级见 `deploy/UPGRADE-GUIDE.zh.md`。

## 已知的未完成项

- 发布包目前只有 ad-hoc 签名，没有公证；配置 Developer ID 的方法见 `docs/release.md`。
- 订单靠管理员在后台手动确认付款（`server/src/admin.rs` 的 `mark_paid`），没有接入支付回调。
- 尚未支持的能力（WebView 脚本、媒体通知、iOS/Ponte 等）列在 `docs/user-guide.md` 第 10 节。
- SSR 的 origin、auth_aes128_md5/sha1、auth_chain_a/b 与四种 obfs 的 20 个组合已通过原版独立服务端的 TCP/UDP 互通；复现入口和验证边界见 `docs/test-matrix.md` 的独立协议服务端部分。Shadowsocks 2022 多用户的 UDP 只和 Xray 验证过；shadowsocks-rust 1.25 的服务端在 UDP 上不处理多用户。
- `docs/test-matrix.md` 的用例结果栏全部待执行。它的源码列只写“文件 · 符号”，不写行号；移动或重命名代码时同步更新对应符号。
