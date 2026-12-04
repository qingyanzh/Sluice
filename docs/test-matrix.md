# Sluice 测试清单

本文分五部分：自动化测试覆盖了什么、手工测试的环境和夹具、发版前必须在真机上手工验证的项目、验证边界，以及开发机的测试命令、约束、环境的坑与代码审查方法。验证等级的说法见 `engineering.md` 第 2 节。能用自动化测试覆盖的行为不在手工清单里重复列出。

源码列写“文件 · 符号”（类型.成员或函数名），不写行号；移动或重命名代码时同步更新。手工清单的“结果”栏在每次发版前执行后填写结果和日期，未执行的保持空白，不以编译、扫描或帮助输出代替。

本轮归属/生命周期回归：`TokenLoginTests`、`TokenUsageTests` 验证旧聚合多账号、磁盘日志保留时重启、未知证据稳定、workspace 冲突、续接副本排序、Codex 截去累计前缀与事件重数；`ClaudeRestoreLifetimeTests` 用挂起点和临时目录验证 stop 后无延迟动作、旧代退出前不开始新 key、检查进程后取消不会写身份或移动目录。H2 的 `config::tests::h2_switch_is_a_strict_boolean` 和 `yaml_nodes::tests::h2_options_are_typed_and_unknown_keys_are_reported` 覆盖严格类型及报告/往返。仅本地夹具，未运行真实账号切换。

## 1. 自动化测试

| 命令 | 范围 |
| --- | --- |
| `cargo test` | 内核单元与本地套接字测试：配置解析、规则与路由、fake IP 的统一还原与持久化（`fakeip::tests`、`router::destination::tests`，以及 `inbound`、`tun` 里各入口经代理和隧道连 fake IP 的用例）、出口守护（`guard::tests`、`router::guard_tests`）、DNS（含 IPv6 开关）、各协议握手与 UDP 转发（Shadowsocks、VLESS、VMess、Trojan、AnyTLS、TUIC、Hysteria2、Snell、WireGuard、TrustTunnel、MASQUE、H2 CONNECT），Shadowsocks 2022（含多用户身份头）与旧式流加密、ShadowTLS v3、ShadowsocksR（含 auth_chain_b 与 UDP）的帧格式和本地模拟服务端、链式代理、订阅与规则集缓存、热重载、MITM（含 HTTP/3 重写）、ICMP、整份配置导入。 |
| `cargo clippy --all-targets -- -D warnings` | 内核静态检查。 |
| `cd apps/macos && swift test` | 应用逻辑：接管事务（`TakeoverTransitionTests`、`TakeoverLifecycleTests`、`TakeoverInteractionTests`）、系统代理状态（`SystemTests`）、辅助程序提示与恢复（`HelperPromptTests`、`HelperRecoveryTests`）、菜单布局与测速状态（`MenuColumnLayoutTests`、`MenuPresentationTests`、`MenuLatencyControlTests`、`MenuBarTests`）、配置编辑与往返（`StructuredConfigTests`、`StructuredEditorRoundTripTests`、`ConfigBatchEditingTests`）、本地配置管理（`ProfileStoreTests`、`ProfileDirectoryMonitorTests`）、订阅与策略组、链式节点（`ProxyChainTests`）、IP 检测与 IPv6（`NetworkFeatureTests`）、应用可见性、许可证、问题提示、性能与大列表（`AppPerformanceTests`、`RulesLogsPageTests`）。 |
| 属性测试（`cargo test` 内，`proptest`） | 随机输入对照简单模型：规则索引与逐条检查（`the_rule_index_agrees_with_checking_in_order_on_random_rules`）、fake IP 表与最近最少使用映射（`the_table_is_a_least_recently_used_map`）、守护复核与路由判断（`the_audit_agrees_with_routing_on_random_connections`）。`PROPTEST_CASES` 可加大用例数。 |
| `scripts/fuzz.sh [秒数] [语料目录]` | 模糊测试 `fuzz/` 的六个目标：订阅正文与粘贴文本、分享链接（接受的再打印成配置行读回）、YAML 节点、配置与节点行、模块、`.mrs`/`.srs` 规则集。需 nightly 与 `cargo-fuzz`；关闭 ASan（QuickJS 的 C 代码由 Apple clang 编译，其 ASan 运行时与 Rust 的不匹配），panic、调试断言溢出与超时照样能发现；崩溃输入留在 `fuzz/artifacts/<目标>/`。 |
| 截图对照（`swift test` 内，`PageSnapshotTests`、`DialogSnapshotTests`） | 现有页面与表单的浅深色固定样例，对照本机 `Snapshots/macos-<大版本>/` 中的 1x 基准（目录已忽略）。容差为 0.1%，单通道差值 24 以内视为抗锯齿；失败时实际图和差异图写入临时 `sluice-snapshots/`。无基准时默认不渲染；显式导出仍渲染。先保留旧基准、看原始 2x 图并确认差异原因，才用 `SLUICE_RECORD_SNAPSHOTS=1` 重录；不能只为测试通过而提高容差或重录。 |
| `python3 -I scripts/ci/icon_buttons.py` | 只有图标的按钮、菜单、开关必须有无障碍名称（`accessibilityLabel`、`actionHelp` 或 `adaptiveAction`；`appHelp` 只给提示）。CI 与 `scripts/local-check.sh`（`a11y`）都跑。 |
| `cd server && cargo test` | 账户服务与网关：注册登录、验证码、设备与席位、许可证令牌签名、订单与退款、管理后台、限流、数据库升级。 |
| `scripts/local-check.sh` | 离线综合检查，依赖须已缓存；`--help` 列出各项。 |


截图在 `apps/macos` 中运行，输出目录由调用者创建；以下路径均为隔离临时目录：

```sh
mkdir -p /tmp/sluice-ui /tmp/sluice-ui-narrow /tmp/sluice-ui-states
SLUICE_RETINA_SNAPSHOTS=/tmp/sluice-ui swift test --filter '^SluiceAppTests.(PageSnapshotTests|DialogSnapshotTests)/'
SLUICE_RETINA_SNAPSHOTS=/tmp/sluice-ui-narrow SLUICE_SNAPSHOT_WIDTH=620 swift test --filter '^SluiceAppTests.PageSnapshotTests/'
SLUICE_RETINA_SNAPSHOTS=/tmp/sluice-ui-states swift test --filter 'AcceptanceSnapshotTests|RichPageSnapshotTests'
```

Liquid Glass 只有窗口服务器合成后才看得到，基准图（`cacheDisplay`）画不出。`SLUICE_LIVE_CAPTURE=<目录>` 让 `PageSnapshotTests` 把每个夹具放进同一个屏幕上的审查窗口并用 `screencapture -l` 截图；进程没有屏幕录制权限时窗口会停住，`<目录>/current` 写出夹具名与窗口号，外部截图工具截完后创建 `<目录>/<夹具名>.done` 继续（每个最多等 180 秒）。挂起时窗口处理事件，人点一下即成为前台窗口，可看活动外观与悬停（测试进程自己不能抢前台）；仅供人工审查，不做比较。夹具根部带应用同样的 `.tint(DS.accent)`（系统会用继承的强调色给玻璃按钮染色，缺了它审查结果与应用不同；`SnapshotEnvironmentTests` 检查）。基准图由离屏渲染生成，系统玻璃（按钮外形、玻璃底）画不出，只剩文字；按钮外观的验收以实窗审查为准。

`SLUICE_SNAPSHOT_FILTER` 可按逗号分隔的夹具名限制页面/表单。普通页面默认为 820 pt，多数据节点/策略页默认为 1100 pt，可用同一宽度变量检查 620 pt；设置窗口保留自己的 860 pt 最小宽度。`AcceptanceSnapshotTests` 导出节点/策略的空、加载、错误状态，以及请求、日志、订阅、DNS 缓存空状态，组合 620/820 pt 与浅深色。多数据与状态图仅供原图验收，AppKit 动画进度不作为确定性基准；整窗图含部分系统读数，也只导出。页面/对话框渲染通过独立 XCTest 子进程隔离全量测试的 AppKit/SwiftUI 缓存及偏好，父测试核对执行标记与退出状态，超时终止并保留日志。`SnapshotEnvironmentTests` 验证传统滚动条先初始化后的布局及偏好恢复，`NodesLayoutTests` 验证窄来源摘要分行；语言资源回归见 `ConfigurationPagesLocalizationTests`。夹具使用私有配置、偏好和固定数据，MITM 页注入证书状态，不运行真实代理/账号操作。

CI（`.github/workflows/ci.yml`）定义了推送时的内核测试、clippy、`scripts/ci/api_security.py`、`swift test` 和 server 测试；实际启用与运行状态见 `development.md`“当前状态”，有工作流不代表已执行通过。手动触发时可运行 `scripts/ci/` 下的 e2e（API 与界面截图）、interop（与 shadowsocks-rust、xray、hysteria（v2 和 v1.3.5）、sing-box、mihomo 等参考实现互通，含 sing-box 的 ShadowTLS v3、原版 Python ShadowsocksR、shadowsocks-rust 的 Shadowsocks 2022 与流加密，以及 Xray 的 Shadowsocks 2022 多用户服务端）、tun、helper、rules、mitm、subscription 套件。

发布流程回归：`python3 scripts/ci/test-appcasts.py` 检查仅有两份原生安装包、空旧源及后续签名失败时保留全部旧源；`python3 scripts/ci/test-server-build.py` 检查服务端缓存复用、源码/依赖/工具链/产物变化时重验、强制重验、失败与验证中源码变化不写成功记录。`python3 scripts/ci/test-site-release.py` 用伪安装包与签名器验证实际发布脚本默认不发布模板、不拷通用包、缺少原生包时不发布更新源；官网 Node 测试确认只有 Apple 芯片与 Intel 下载入口、更新日志读取原生源。

自动化测试中的系统网络写入由测试边界替代，不等于管理员安装、真实 TUN 接管或生产代理服务器验证；这些见第 3 节。

`KillSwitchTests` 验证断网保护规则先在回环接口以任意 TCP 标志、无状态方式放行 TCP/UDP，再只放行 Helper 内核自己的 utun 网卡（没有内核时不放行任何隧道，不按 198.18.0.0/15 地址放行），再检查本地网络与用户进程的外网拦截；`TunnelOwner` 从进程自己的 utun 控制套接字读出网卡；本机监听器的 SYN-ACK 不能依赖 pf 的回环状态匹配。修改该规则时，真机上还需核对 IPv4/IPv6 TCP 双向通信与 UDP 回包、桌面登录回调、本机后台启动，以及绑定物理网卡的用户进程外网连接仍被拒绝。

`netstate::tests` 覆盖离线/已连接/已联网与代次、唤醒开始新代次而同一网络不再开始、一分钟后无证实也就绪、探测退避、只有公网地址算证实、本机网络层错误与网络标记优先于其他代码；`ruleset::tests::a_download_the_network_kept_from_running_keeps_the_cache_without_counting_as_a_failure`、`a_slow_download_that_keeps_sending_is_not_a_timeout` 与 `guard::tests::a_check_the_network_kept_from_measuring_records_nothing` 覆盖网络造成的失败不算资源或出口失败、手动更新仍报告、慢而持续的下载不超时。`NetworkHealthTests` 覆盖连接正常但外网不可用、宽限期内恢复不提示、唤醒后更长的宽限期、连续失败阈值、多网卡汇总、认证重定向与错误页、沿用代理路由、重复提醒去重、恢复、休眠、同网卡换网的过期结果与并发检测，以及断网时保留真实出口异常和直连拒绝。测试使用注入的探测结果，不切断本机网络。

`NodeLibraryCoreTests · testNewProfilesKeepTheChosenScopeBeforeTemplateExpansion` 用本地订阅和真实内核核对节点范围在模板展开前保存；配置的原有界面保持不变。

`DashboardTests` 用 240 条请求在 960、1280、1640 点宽度间来回缩放，断言原生表格不超出滚动视口（含纵向滚动条）。`RequestTableTests` 验证未变化的行对象复用与列的收缩/隐藏顺序。`HelperPromptTests` 验证设置和接管共用修复、失败后可重试、等待操作只在确认就绪后重试，以及取消密码后不再追问。`AppEventsTests` 用临时日志验证事件和恢复记录落盘；测试进程的共享事件列表不写用户日志。

`RequestListMergeTests` 验证最近请求在部分、乱序和较旧快照中保留编号与顺序、原行更新流量和结束状态，以及内核重启复用编号时保留历史。`RulesLogsPageTests` 验证长日志生成横向滚动范围，跟随新日志时保留横向位置，同时保持选中记录、列宽和完整复制。

`MenuPeerIdentityTests` 验证同包双向路径、签名团队、符号链接逃逸、实际 Mach 请求/回复的内核 audit trailer，以及未打包发送者无法执行处理器。`MenuBarBridgeTests` 的接管模拟只在打包测试宿主中运行，重连须经身份校验的 ping 回复；真正启动辅助进程的外观测试额外要求 `SLUICE_E2E_MENUBAR_HELPER=1`。本次仅执行纯模型与测试进程自己的 Mach 交换，不启动主应用或菜单辅助程序。

`EntitlementBoundaryTests` 验证供应商流量计数溢出饱和及零台数授权不可用；`LicenseRefreshTests` 用纯内存凭据/偏好和 URLProtocol，覆盖新登录先完成、旧成功/401 后到，以及旧反激活不得清除新登录。它们不读取或改写账号钥匙串、Sluice 偏好或真实 HTTP。

`sysnet::tests::dns_journal_rejects_links_writable_files_and_oversized_input_without_clobbering` 与 `DNSRestoreTests` 验证 DNS 备份/锁的符号链接、硬链接、权限、FIFO、大小边界和不覆盖目标；恢复失败/换代/正在运行的内核仍保留原有保护。`CoreValidationTests` 用稀疏文件验证超大内核在复制前拒绝并清空本次暂存。这些测试不调用真实 DNS setter、pfctl 或接管。

`tunnel_ffi::tests::stopping_blocks_restart_until_the_worker_has_finished_without_running_a_tunnel` 用模拟线程阻塞清理，验证重启被拒绝、并发 stop 等待及 NE 不向宿主发信号；`quic_pipe::tests::waking_queue_waiters_allows_immediate_poller_reentry` 验证唤醒不持有 poller 锁。QUIC v1/v2 Initial、relay 跳端口与 ICMP 真实错误转译使用内存夹具。

`E2ELaunchTests` 用本地控制 API 验证 `ready=false` 时保持启动中，`ready=true` 后才显示运行中。`ProblemNoticeTests` 验证唤醒后延迟到达的错误保持静默，手动启动的错误仍显示。`ReportCenterTests` 覆盖诊断包与同名附件的 ZIP 内容、无附件兼容路径、超限文件及非普通文件拒绝。

`HelperSystemProxyTests` 验证系统网络偏好设置锁忙时用新会话重试、达到等待上限后停止，以及权限错误立即返回。`ProxyLeaseTests` 和 `TakeoverTransitionTests` 验证未取得锁时保留现有代理租约，以及模式切换已有步骤完成时仍能恢复原模式。

`Core` 默认不发现本机进程，只有正式应用入口显式启用启动清理。`CoreProfileTests · testIsolatedModelDoesNotDiscoverProcessesOrReplaceLicenseOwner` 验证隔离实例不注册启动发现任务且保留应用许可证回调；`TakeoverLifecycleTests · testSystemProxyActionStartsAndStopsRealCoreAndReleasesItsPort` 还验证创建同 API 端口的第二个状态实例不会关闭测试自有的内核，系统代理操作仍由模拟边界替代。

Codex 扩展的离线逻辑测试：`cd apps/macos && swift test --filter Codex`。`CodexAccountTests` 使用临时目录和内存凭据存储，验证 ChatGPT/API Key 往返切换、添加账号前备份与登录准备失败保护、登录方式限制、API 密钥不进入元数据、运行中拦截、凭据不匹配、钥匙串失败、同账号令牌保留、工作区限制、并发锁、损坏元数据保护、符号链接保护及会话文件逐字节保留；`CodexRPCTests` 用本地假服务验证官方登录地址限制、登录完成事件、接口错误脱敏和拒绝轮换令牌；`CodexExtensionTests` 验证下载来源限制、签名程序安装、篡改后拒绝启动、无效文件拒绝、未安装时不运行及卸载保留账号；`CodexLocationTests` 验证自定义目录持久化、迁移与恢复默认、失败保持原安装、符号链接拒绝、其他文件保留及原目录重装；`CodexQuotaPresentationTests` 验证五小时/周额度依实际周期命名，未知周期不误标，以及两页共用的额度颜色边界、重置倒计时单位、分钟进位、整分钟刷新时间比真实时间早导致五小时多一分钟的回归、过期等待与缺失时间。`CodexAccountSwitchingTests` 用模拟桌面验证运行中可选其他账号、正常退出→写入→重开的顺序、拒绝退出、后台退出等待、持续存活的后台/独立 CLI 拦截、取消、写入结果不匹配及打开失败。`CodexExtensionTests` 还验证双账号在常用宽度下的布局高度。`CodexAccountLoginTests` 验证正常退出→备份并准备登录→重开→自动捕获、重复登录同一账号、独立 CLI 拦截、取消等待与打开失败恢复。测试不退出真实 Codex，不切换真实个人账号、不读取真实钥匙串，也不发起模型请求。

桌面卡片布局回归：`swift test --filter DesktopCardsTests` 覆盖中/大尺寸的双应用、仅 ChatGPT、仅 Claude 及读取失败状态，检查内容高度；设置 `SLUICE_ACTION_SNAPSHOTS` 导出截图，`SLUICE_APPEARANCE=dark` 复核深色。单应用中卡片应为完整账号和并排额度，大卡片应为上下两条全宽额度及底部用量。`PageSnapshotTests` 的 `live-traffic-narrow` / `live-traffic` / `live-traffic-wide` 覆盖 320、336、480 点流量卡片，检查数值、应用速率和路由比例均在卡片内。

Claude 额度的离线测试运行 `cd apps/macos && swift test --filter ClaudeUsageTests`，使用临时账号资料与模拟响应验证有效登录的请求头、过期登录在请求前拦截、401 提示、账号组织变更拦截，以及五小时和全模型周额度解析。

`SheetInputTests` 在浅色和深色的真实 AppKit 编辑器中验证共用表单控件的输入绑定、Tab 切换和禁用状态。设置 `SLUICE_ACTION_SNAPSHOTS` 为已有目录时，会保存带焦点、错误与禁用状态的表单截图；`PageSnapshotTests` 同时输出两种外观的弹窗，可用 `SLUICE_SNAPSHOT_FILTER`（逗号分隔的名称，如 `add-subscription,rule-geoip,group-new`）缩小预览范围。

`ClaudeDesktopUsageTests` 验证桌面会话解密、Cookie 域名与有效期过滤，以及按选定组织查询额度、真实邮箱和官方套餐。测试使用临时数据库和模拟响应。`ClaudeLoginMonitorTests` 验证等待登录后读取资料、取消轮询和权限错误直接报告。`ClaudeDesktopAPITests` 使用临时桌面配置和模拟凭据，验证 API Key/Console 识别、加密字段绑定、只读当前选定配置、忽略其他账号与未选中配置、Console 到期拦截、安全存储解密、API 账号不查询订阅 Cookie 或网络，以及密钥不进入通信元数据。

`AccountUsageRefreshTests` 验证三分钟调度、手动更新延后自动查询、只刷新当前实际打开的 Claude 桌面档案、客户端关闭或未登录时手动/自动查询均被拦截、被拒绝凭据不重复请求、重新登录后恢复，以及账号操作时暂停。重置卡解析测试区分官方有效期、已使用/过期卡、缺失详情与空列表；没有兑换或消耗重置卡的请求。

`resource_cache::tests` 验证配置所属用户的缓存定位、失败与取消不覆盖旧数据、候选缓存可供同一构建读取、成功提交后的 `0600` 权限和符号链接拒绝。`reload::tests::downloaded_nodes_do_not_replace_cache_until_router_validation_succeeds` 验证新节点下载成功但完整配置无效时保留旧缓存；已被切换配置取代的后台下载也不得提交缓存。`subscription::tests::remote_empty_or_notice_only_responses_are_not_valid_replacements` 验证远程空白、注释和通知不覆盖节点，明确空列表和用户清空本地文件保留既有语义。`resource_cache::tests::privileged_writer_keeps_cache_readable_by_the_profile_owner` 默认忽略，需 root 与 `SUDO_UID` 执行；仅使用独立临时目录验证 root 写入及修复旧所有权后普通用户仍可读取，不接管网络。

### 独立协议服务端与真实订阅

Muse 云电脑的完整执行顺序、源码身份、Linux 采样适配及独立 24／72 小时跟进见 [Linux 执行手册](muse-linux-testing.md)。交接不等于测试已运行。

长跑资源采样回归：`rustc --edition=2021 --test tests/soak_sampling.rs -o /absolute/private/soak-sampling-tests` 后运行该二进制；也随 `cargo test --test soak_sampling` 执行。Linux 主入口核对 `/proc` 状态与 task 目录，macOS 保留 ps；真实子进程资源增量、无效读数与超时回收均有回归。平台和结果分别记录，开发机短测不替代 Muse Linux 原生验收。24/72 小时由 Muse 全程每 15 分钟检查，掉线按执行手册恢复。

Rust单元测试的电源适配器使用确定的awake输入，避免宿主显示器/Power Nap阻塞回环后台夹具；`netstate::tests::isolated_background_work_does_not_wait_for_the_hosts_display`验证实际等待及显式dark门闸。正式二进制仍经IOKit读取电源，真实睡眠/暗唤醒按专用机验收；不能用单元替代。启动刷新取消夹具的listener.accept有2秒截止，不允许无界挂起。

**当前覆盖口径（2026-12-02 校准）**：以下是不同源码/二进制和用例集合的证据，不相加成一个“全部协议通过”。本轮新增完整协议批次与早期截图批次分开记账，最新结果见development.md开发记录。

| 证据 | 已验证范围 | 不能据此声称 |
| --- | --- | --- |
| macOS 2026-12-02，内核 SHA-256 `bdb004a06a726e4e554bbcad460509bdb71b4008ad91a3c195aded273ee3501b` | 两轮各 140 PASS；SSR、用户态 WireGuard/MASQUE、TrustTunnel、v2ray-plugin 等已补；该矩阵内 Snell 4/5 缺本机参考 | 优先级 1、2 修改后的工作区已重跑；Hysteria v1、juicity、sing-box 服务端的 sing-mux 或 Brutal 吞吐已由这 140 项覆盖 |
| AnyTLS UDP 追加重复关联 | 有超时及逐包证据，官方客户端源码对照不启动 Sluice 也复现 | 稳定性已通过，或已排除独立内核问题；仍待独立 Linux 复核 |
| 此前 Linux 138/138 | 仅证明下述历史批次与当时的参考集合 | 本轮源码、Linux 专用网络拓扑或公网环境已验收 |
| 本轮已提交源码2.1.9，当前内核身份见 `dev-log.md` | 最终两轮159行：153PASS/4FAIL/2缺参考、152PASS/5FAIL/2缺参考；H1/MASQUE正负及隔离后WG通过 | 所有协议稳定性已过；juicity大包与其他UDP/并发异常仍待结案，完整失败见development.md |
| 当前工作区 | 最新本地单元、API 与生命周期回归见 `dev-log.md` | 单元夹具等同独立参考互通、原生 NE 或 24/72 小时长跑 |

服务端历史边界：`visits::tests::scheduled_sweep_expires_identifiers_without_a_new_visit` 与 `guard::tests::scheduled_sweep_expires_inactive_guard_details` 验证无流量时的跨日/30 天清理、当前日保留与 400 天聚合到期。`gateway::body_deadline_tests` 用 `Router.oneshot`、Channel Body 和暂停时钟验证普通/报告正文永不完成、持续小块也会在总期限后返回 408/request_timeout，并释放接收端；不访问网络，正常转发与原大小上限沿用 `server/tests/flows.rs`。

本地配置与配置包的故障检查使用临时文件（`ProfileStoreTests`、`ProfileBundleTests`）：复制目标遗留 sidecar 拒绝覆盖；复制/删除逐步写入失败后原配置与选择文件保留；恢复校验期间当前或输入文件集合、字节改变时拒绝覆盖；同一秒连续恢复产生独立 UUID 备份；替换失败保留备份，撤回失败不得宣称已还原。不得操作实际用户配置或节点库。

`scripts/ci/protocol_interop.py` 在隔离 Linux 测试机上运行独立参考实现，所有代理、源站和 OpenSSH 监听仅限 loopback。本机也可使用相同固定版本的原生参考程序，但必须使用支持 TLS 1.3 的 Python；旧 LibreSSL 运行时会在启动前拒绝。源站逐连接握手并限时，测试 CA/服务端/客户端证书带 AKI/SKI 等完整扩展，保持严格校验。OpenSSH 用实际 UID 对应的用户，不以 root 身份运行日用机器的测试。`test_protocol_interop.py` 验证半握手不能堵住后续连接、坏握手隔离及证书严格校验。WireGuard 使用 wireguard-go + gVisor，MASQUE 使用 connect-ip-go / Go HTTP/2 + gVisor，不创建主机接口或路由。每个普通正向用例验证两轮 1 MiB 下载、上传 SHA-256、4 个同时请求及多种大小的 UDP 回包，另有错误密码、证书、REALITY short ID、SSH 主机密钥与 mTLS 身份的拒绝用例。每个负向用例立即先确认同一服务的正确凭据能返回预期内容，控制路径失败不得计作拒绝成功。Snell v5 原生 QUIC 单独验证 HTTP/3 下载。缺失参考实现或失败均不计作通过。

```sh
python3 scripts/ci/download_protocol_refs.py --output /absolute/private/test-root
(cd scripts/ci/protocol-peer && GOCACHE=/absolute/private/go-cache GOPATH=/absolute/private/go-path go build -mod=readonly -o /absolute/private/test-root/tools/protocol-peer .)
python3 scripts/ci/protocol_interop.py --core /absolute/path/sluice --tools /absolute/private/test-root/tools --output /absolute/private/results --ssr-source /absolute/path/original-shadowsocksr
python3 scripts/ci/subscription_live.py --core /absolute/path/sluice --sources /absolute/private/urls.json --output /absolute/private/live-results --reference /absolute/private/test-root/tools/sing-box
```

本轮新参考含 Hysteria v1.3.5（`hysteria1`，同版本 `hashes.txt` 校验）、juicity v0.5.0 及 sing-box 1.14.4 H1/sing-mux。空过滤或全部缺参考非零退出，初始化/清理异常仍保存结果，负向请求失败后再次检查参考存活。每项结果包含 `udp_sizes`、`udp_parallel`、`tcp_parallel`、`phase` 与 `case_round`；默认一轮，`--case-rounds N`对同一内核/参考重复并保存每项结果（不覆盖失败）；所有正向用例继续验证 32/1024/4096（既有明示参考限制除外），不通过改为小包消除失败。

UDP 守护的队列/代次回归在 `router::privacy::tests`、`guard::udp::tests` 与 `inbound::tests`：先占满实际 transport 通道，再撤销 TCP、换网/relay、刷新 TCP/UDP 证据或关闭客户端，恢复等待后旧包不得移交；正常许可仍可发送。挂起 SOCKS 建关联再换网应拒绝并关闭控制连接；过期证据不能提交；两个守护同出口/目标键隔离。它们验证内核移交边界，不证明已提交 OS 数据可撤回，也不证明所有目标公网出口一致。说明文案的浅深色、正常/窄宽度已复用 `guard-protocols` 夹具。

SS/SS2022/SSR 的 `owner_close_cancels_blocked_udp_send` 直接占满256槽上游通道，确认当前线程runtime中的worker已消费业务包并等待发送，再关闭整个app或仅接收端（保留发送端）。不释放队列空间也须100ms内结束，排空只能见原占位包；覆盖普通AEAD/旧流、2022三个kind及SSR五种protocol。它们验证协议worker的关闭传播，不证明历史TUIC握手超时或外网稳定性已修。
`inbound::tests::closing_socks_control_cancels_a_blocked_udp_worker_and_its_reply_task` 用真实SOCKS TCP/UDP与测试专用raw pipe串起这条取消链：活动流建立后确认协议消费业务包，再关闭控制连接，不释放上游槽仍须释放下游；回复任务随关联的JoinSet结束，完成句柄随清理轮回收。
SOCKS闲置关联回归同在 `inbound::tests`：实际TCP/UDP加Tokio暂停/推进/恢复时钟，61秒只淘汰未刷新的目标，92秒仍可持续下行且该目标保留在连接列表，再隔31秒仍在列，关闭后不再回包，随后双向静默61秒才回收并可重开。alias分别关闭，共享通道在一个目标空闲后仍能回包；显式关闭最后引用则不受近期活动续期，冻结时钟确保下一包走入口关闭分支而非清理tick；还有共享其他引用的保留检查。另测完整guard键独立回收/关闭标记保留、4096关联边界只拒新key、首send失败无新flow/接收任务、失效通道替换后旧任务关闭。测试不真实等一分钟，不把主循环常规清理说成独立于阻塞发送的绝对60秒销毁期限。

早期新增设施批次17项中13通过、4失败：H1-singbox含4096UDP、8项sing-mux及新增拒绝验证通过；当时旧H1/obfs的大包阻塞和juicity/cubic的2048截断均保留FAIL。后续H1专项通过独立广告/接收上限并保留大队列修复；官方plain/obfs补32/1024/4096/32及四路并发关联，完整当前批次见 `dev-log.md`，juicity参考截断仍保留FAIL。测试设施已补齐不等于全部协议通过；Linux与原生NE、公网及长跑分别验收。下载可用 `--only hysteria1,juicity/juicity` 只取新增参考；`--only apernet/hysteria` 同时取v1/v2，二者文件名不冲突。

模板服务地区回归位于config/profile_import/subscription/reload/ruleset：确认地区覆盖误名、独立倍率过滤、两个模板、手动节点和relay末跳、旧选择失效、空候选/空范围拒绝、取消托管保留动态参数、旧2.1.8拒绝新模板；check-templates.py使用实际GeoSite检查两模板共67个主机。地区筛选不证明公网服务解锁。H1 vendor补丁的独立队列容量、原始帧边界与恶意加密peer回归运行 `cargo test --manifest-path vendor/quinn-proto/Cargo.toml --locked --lib`，主CI已登记，远端账单/停用状态单列。

TLS源站阶段证据写入 `tls-origin-evidence.jsonl`：接受处理、握手成功/失败、单调时间、回环peer与处理开始时冻结的case/phase观察标签（不单独证明请求归属）。TUIC错误链区分QUIC握手、认证、TCP开流，原时限不变；历史偶发的根因仍按实际证据结案。

参考版本固定在下载脚本中，明确支持 Linux/amd64 与 macOS/arm64，未知平台拒绝下载；Snell 4/5 没有对应 macOS 资产时记录缺失。`reference-versions.json` 保存该次调用的来源与 SHA-256：有上游发布摘要则核对，没有则明确记为官方 HTTPS 来源与本地摘要，不冒充上游校验；使用 `--only` 重试应另用目录并保留原清单。`test_protocol_refs.py` 覆盖平台映射、摘要不符不覆盖程序、压缩包重名拒绝、弱校验标记及失效正向控制不能产生负向 PASS。

WireGuard的IPv4/IPv6两个独立节点必须使用独立peer密钥与参考服务器，防止旧节点keepalive抢同一服务器endpoint；来源参数隔离回归先红后绿，实际完整矩阵另验。

Go 依赖由 `go.mod` / `go.sum` 固定。SSR 使用原版 shadowsocksrr 的 `b365980a82d7309f4ed368c6bd958ee080cdd37b`，子进程使用运行矩阵的 Python；只在启动器内兼容 `collections.MutableMapping` 和 OpenSSL legacy provider，并显式允许测试用 loopback 目标。macOS 的系统 libcrypto 是终止进程的兼容桩，须通过 `--ssr-libcrypto /absolute/path/libcrypto.dylib` 显式指定可用的 OpenSSL 共享库；原版 ChaCha20 另需 libsodium，可用 `--ssr-libsodium /absolute/path/libsodium.dylib` 指定。记录库版本/来源与实际摘要，不修改上游协议源码，不自动搜宿主路径。启动器回归用真实 Python 子进程确认选库生效、源文件不变。Snell v1/v2/v3 使用 Mihomo 独立实现，v4/v5 使用官方二进制。

Snell TCP故障可用 `--core-log 'sluice=info,sluice::snell=debug'` 查看匿名trace、version/obfs模式、上传/下载方向、盐/长度帧/正文读取及认证阶段和数字拒绝码；不记密钥、盐、nonce、正文或远端错误文字。客户端drop可以直接取消任务，没有worker-ended日志不能反推成功；UDP的worker错误传播仍需单独定位。帧截断与认证破坏的阶段回归在 `snell::tests::frame_errors_retain_the_read_and_authentication_stage`。

当前固定mihomo参考（build revision `0455d0d28c4526937380505153e65a843d8612e8`）已在不启动Sluice的独立控制中证实合法拆帧缺陷：raw Snell v3客户端随机盐，参考端经受控SOCKS上游拨号；完整加密帧先到再放行拨号时ping/pong成功，若先发18字节认证长度、在预读等待正文时放行拨号、再发原正文，服务端返回Command2/code101，目标收到0字节。两组独立编译控制均复现；原矩阵FAIL保留，不靠合包、延时、缩负载或修改上游代码改PASS。源码的预读取消deadline与AEAD记录读取进度丢失是具体机制证据；仍需健康的独立参考/官方服务端重新验收，并不能据此解释UDP首包或其他协议握手。各批身份和失败前置控制见 `dev-log.md`。

结果目录须为空，已有证据不会被覆盖。重复探测用 `--filter '^anytls-go$' --udp-rounds 180 --core-log sluice=debug`；每次建立新的 UDP 关联，出现一次失败即失败，不自动重试为 PASS。UDP 负载每关联带独立 nonce，`udp-evidence.jsonl` 固定用例、轮次并记录单调时间、发送、源站地址、回包来源与超时；`echo_received` 只证明收到，`echo_sent` 才证明完整交给源站OS发送，仍不证明对端收到。源站异常、短写或证据写入失败传回主用例，结果标 `failure_kind=fixture`，不得充作协议丢包或PASS。旧 `echo` 在sendto之前记录，仅证明源站收到。只记录回环测试数据。完整矩阵单次通过不等于重复探测稳定。

真实订阅输入是权限 `0600` 的 URL JSON 数组，输出只写来源编号和节点编号，不写真实 URL、节点名或凭据。每个来源独立缓存并逐节点选择，验证 HTTPS 内容、1 MiB 下载和并发；来源的 `udp=false` 如实保留，不把禁用 UDP 计作成功转发。JSON 出站可另用 sing-box 原始配置对照；其官方版本不接受供应商自定义 AnyTLS `padding_scheme` 时，对照会明确记录去掉该扩展，不能据此声称完整配置被无损转换。测试后停止所属进程、删除私有临时配置，并比较网关 PID/健康、监听、路由和防火墙基线。

**macOS 本机对照（2026-11-27）**：用 Homebrew 的 Xray 26.11.9、mihomo 1.19.34、Hysteria 2.13.0 作参考实现（`--tools` 目录放这三个程序的链接），去掉 REALITY 与 Vision 的 57 个用例中 55 个通过。本次新增并通过真实服务端互通：VMess TCP + HTTP 头伪装（Xray `tcpSettings.header`，`vmess-http-header`）、sing-mux 的 h2mux、smux、带填充三种（mihomo Shadowsocks 监听）和 VMess + sing-mux（mihomo），mieru TCP 与会话内 UDP（mihomo `type: mieru` 监听）以及错误密码被拒。两个未通过的是环境原因：`ssh-openssh` 在 macOS 上以普通用户运行的 sshd 无法切换到测试用户（认证已成功）；`snell-v2-obfs-tls` 三次中两次通过，失败的一次 TCP 已通过、出错在测试源站。macOS 自带的 Python 3.9（LibreSSL）不能要求 TLS 1.3，REALITY 用例在它上面必然失败并会拖住测试源站，要在本机跑 REALITY 需另装 Python。Hysteria v1、juicity、sing-box 服务端本机没有，仍只在 CI 的 interop 任务或 Linux 矩阵里验证。

**macOS 本轮复核（2026-12-01，本地未发布）**：使用支持 TLS1.3 的 Python 3.13 与按官方摘要核对的原生参考程序；最终 WebSocket 修补内核的独立矩阵 **102 PASS、0 FAIL**，另有 6 类缺失参考（原版 SSR、protocol-peer、Snell 4/5、TrustTunnel、v2ray-plugin），未记为通过。涵盖 REALITY/Vision、Shadowsocks、VMess/VLESS/Trojan、TUIC、AnyTLS、Hysteria2、Snell 1/2/3、SSH 与三条链路等现有用例。先前一轮链式 WebSocket 读超时在单独和整批重跑未复现，缺 flush 另由 BufStream 确定复现并修复，不将两者强行归因。该结果不代替六类缺口、旧 Linux 矩阵的本轮重跑或真实公网验证。

**macOS 补齐参考（2026-12-02，本地未发布）**：SSR、用户态 WireGuard/MASQUE、TrustTunnel 与 v2ray-plugin 已实际运行；完整矩阵两轮均 **140 PASS、0 FAIL**，仅 Snell 4/5 缺参考。另做重复关联时 AnyTLS UDP 仍失败；逐包证据证明首包已到源站（旧echo记于sendto之前，不能证明回送），官方 v0.0.13 客户端源码对照（未启动 Sluice）也在第 39 次超时。参考实现/共享夹具/本机回环条件根因未定，不能据此彻底排除独立内核问题，或以单次完整矩阵通过代替稳定性验收，保留独立 Linux 复核。工具身份、各轮失败与取证范围见 `dev-log.md`。

已执行的独立 Linux 矩阵为 **138/138 通过**，包含上述协议、SSR 20 个组合、VMess none/zero 与 legacy、Snell v5 HTTP/3、IPv4/IPv6 大包、mTLS 及五条链式出口。每个用例只采用修复后最后一次结果；初次失败不计作通过。内核 Linux 回归 400 通过、1 个特权所有权用例保持忽略；3 个依赖 macOS `ditto` / 扩展属性的用例在 Linux 过滤，macOS 的诊断测试 14 项全部通过。相关 Swift 测试执行 57 项、1 项跳过、0 失败；`cargo clippy --all-targets -- -D warnings` 通过。

订阅只取节点（2026-11-28 起不再有完整配置导入）。各协议节点的读取与构建由 `yaml_nodes::tests`、`subscription::tests` 覆盖。

`transport::tests::websocket_commits_short_data_and_pong_over_a_buffered_wire` 用带缓冲的双工流验证短数据与 Ping/Pong 不依赖下一次写入，修复前会确定超时。

`yaml_nodes::tests::stream_tls_options_and_udp_policy_survive_every_supported_layer` 覆盖 TCP、WS、HTTPUpgrade、gRPC、XHTTP 的 TLS 参数与 UDP 开关。`tuic::tests::memory_peer_verifies_v5_exporter_and_relays_tcp_and_both_udp_modes` 使用内存 QUIC 链路验证 TUIC v5 的 exporter 认证、TCP 和两种 UDP 模式；不涉及本机接管。Hysteria v1：`hysteria::peer_tests::relays_tcp_and_fragmented_udp_with_and_without_xplus` 用内存 QUIC 链路和按上游 v1.3.5 `core/cs` 逐字节实现的服务端，验证版本 3 握手、速率字段、TCP 请求、UDP 会话与分片、xplus 混淆；`wrong_auth_and_wrong_obfs_fail` 验证认证失败（含服务端回复后立刻以代码 2 关闭的竞争）和混淆密码不符；`hysteria::parse_tests` 验证原生行、Clash YAML、`hysteria://` 链接和 sing-box 四种写法得到同一个节点，以及端口跳跃、非 udp 的 `protocol` 和缺少速率时的拒绝；`salamander::tests::xplus_matches_the_v1_layout` 按上游 `XPlusObfuscator` 核对混淆格式。与官方 v1.3.5 服务端的真实互通在 CI 的 interop 任务里（`Hysteria1`、`Hy1-Obfs` 节点，`scripts/ci/install-hysteria1.sh` 按发布的 hashes.txt 校验后安装）；该句所属早期批次未运行本机官方服务端；当前H1官方参考结果见本节最新覆盖与开发记录。 `profile_import::tests::template_rules_expand_sub_rules_inline_providers_and_mrs_sets` 覆盖模板规则里的 `SUB-RULE`、inline 规则集和 meta-rules-dat 的 `.mrs`；`rule::tests` 覆盖 `DOMAIN-WILDCARD` 等规则的匹配与回写。

节点与 mihomo 对照：`scripts/ci/node_compat.py <目录> <工作目录> [--baseline scripts/ci/node-compat-baseline.json]`，需要本机安装 mihomo，只用 Python 标准库。每个文件交给 `sluice import-nodes`，同时把 `proxies:` 的每个条目单独交给 `mihomo -t`，再把 mihomo 接受的条目整体载入、从 Unix 套接字读取 `/proxies`，逐节点比较：mihomo 接受而 Sluice 跳过（`skipped`）、Sluice 接受而 mihomo 拒绝（`lenient`）、协议不同（`type`）、`dialer-proxy` 没有变成链路（`chain`）。除了 `scripts/ci/node-compat-corpus.json` 列出的公开文件（`fetch_compat_corpus.py` 下载，含 mihomo 官方 `docs/config.yaml`），总会加上 `scripts/ci/node-compat-fixture.yaml`（各协议和传输的典型写法，文档地址段，不连接任何地方）。分享链接列表另走一条路：语料目录里的 `*.txt` 和 `scripts/ci/node-compat-links.txt`（按 V2Board、Xboard、SSPanel 常见写法自备的 30 条链接，含 SIP002、旧式 base64 SS、SSR、VMess JSON、VLESS、Trojan、Hysteria v1/v2、TUIC、AnyTLS、SOCKS、HTTP），以及它的 base64 形式（面板常这样返回），由 mihomo 作为文件型 proxy provider 读入，逐节点与 `sluice import-nodes` 比较；mihomo 读不了的链接直接不出现。只忽略了部分参数、节点照常使用的条目（`kept`）不算差异。2026-11-27 首次加入时找到并修复：TUIC 链接写作 `udp_relay_mode` 等带下划线的参数被丢掉（`subscription::tests::share_link_parameters_match_what_mihomo_reads`）；YAML 节点里 mihomo 认作同一键的 `skip_cert_verify` 这类下划线写法被整个跳过（`yaml_nodes::dash_keys`）；Trojan 的 `security=tls` 与 gRPC 的 `mode=gun` 被误报为忽略；不支持的 SS 插件（jls、shadow-tls v2）和传输被报成 `client-fingerprint` 或 `node:invalid`。有基线时只在出现新差异时失败，消失的差异列为已修复；`.github/workflows/node-compat.yml` 每周一和手动触发时用最新的 Homebrew mihomo 运行，产物里的 `baseline-now.json` 用来更新基线。同一工作流先取 mihomo `Meta` 分支源码运行 `scripts/ci/mihomo_options.py --check resources/mihomo-node-options.json`：mihomo 各类节点读取的参数（顶层和各选项表）有任何增减都会失败，在 Sluice 里归类（实现、作为性能参数、或保持“暂不支持”）后用 `--write` 更新文件。2026-11-21 用 mihomo 1.19.34 运行：自备样本 24 个条目全部一致；官方示例 55 个条目中 mihomo 接受 47 个，Sluice 取 22 个，其余 25 个是 Sluice 不支持的协议或选项（tailscale、openvpn、SSR `auth_sha1_v4`、VMess `h2-opts`/`mkcp` 等），记入基线。这次对照修好了文字形式的 VMess/VLESS `uuid`（`vless::tests`）和 VMess `network: http`（`transport::tests::http_header_camouflage_sends_one_request_head_and_drops_one_response_head`、`yaml_nodes::tests::vmess_http_camouflage_keeps_its_path_host_and_headers_through_the_node_line`，链接写法在 `subscription::tests::to_line_roundtrips`）。

节点库：`subscription::tests` 覆盖节点库载入与名称冲突、`use=*`、链路、`[Node Scope]`、provider 节点与 `dialer-proxy` 链路，以及节点库订阅下载失败只算这条订阅的错误；应用侧 `NodeLibraryTests`、`NodeScopeTests`、`NodeLibraryCoreTests` 覆盖增删改、改名同步全部配置、删除影响分析和写入前的内核检查；`NodeLibraryMigrationTests` 与 `NodeLibraryMigrationCoreTests`（真实内核）覆盖升级迁移前后 `sluice route` 一致、已选节点跟着改名、只迁移一次、恢复，以及完整导入转为自定义和转不了时原样保留。智能配置：`profile_import::tests::smart_profiles_show_only_regions_that_have_nodes_and_leave_out_high_rates`、`smart_profiles_hold_up_with_one_node_unknown_names_and_many_nodes`、`smart_profiles_list_the_subscription_entries_they_cannot_use`、`confirmed_exit_regions_place_nodes_whatever_their_names_say`，取消托管 `cancelling_management_of_a_smart_profile_leaves_its_rules_on_every_node`。签名模板与分批推送：`ruleset::tests`。节点改名后的选择：`reload::tests::a_renamed_node_stays_chosen_by_its_server`。`mrs::tests` 覆盖 `.mrs` 域名与 IP 两种格式的读取和损坏文件的拒绝。界面没有截图确认。

`router::tests::balance_preview_and_guard_paths_do_not_consume_extra_connections` 验证路由预览、守护健康候选与真实连接不重复消耗轮询；`router::tests::guarded_sticky_sessions_use_the_client_source_address` 验证守护路由按客户端地址保持粘性。

当前导入兼容回归在 macOS 上验证了 YAML 节点 24 项、完整/节点导入 24 项、原生配置 23 项、订阅 45 项和 TUIC v5 内存 QUIC 互通 5 项；DNS 回退使用注入的上游响应验证完整查询路径。该轮未执行真实节点网络互通或本机网络接管。完整 `cargo test` 在本机回环 TCP 连接超时的环境下未能跑完，不能视为全套通过。

早前的逐节点实际链路检查通过每节点五轮 HTTPS、1 MiB 下载和四并发。三个 Clash 来源明确关闭 UDP。两个 JSON 来源的四个节点对 `1.1.1.1`、`8.8.8.8`、`9.9.9.9` 的 UDP DNS 均超时，同一节点用官方 sing-box 测得相同结果。

参考服务端边界也须保留：[v2fly 的 Mux 数据报读取上限为 2048 字节](https://github.com/v2fly/v2ray-core/blob/master/common/mux/reader.go)，该参考用例按此测试；Sluice 的 VMess 4096 字节数据报另与 sing-box 验证。[Hysteria 官方服务端的 UDP 回复缓冲区](https://github.com/apernet/hysteria/blob/master/core/server/udp.go) 对包含头部后的大包有额外限制；官方参考验证到 3072 字节，4096 字节另与 sing-box 验证。不能把参考实现丢包通过降低所有用例大小隐藏起来。

`guard::tests::status_keeps_node_state_and_dual_stack_types_and_exposes_running_checks` 验证守护状态中的节点状态、双栈布尔值和检测进度；`router::guard_tests::manual_checks_follow_watch_rules_and_preserve_the_selected_node` 验证无固定策略的仅验证守护能按当前规则执行手动检查，且不更改节点选择。`EgressGuardTests` 覆盖检测中、状态读取失败、无候选节点，以及模拟系统规则撤销失败与再次成功；不操作本机 pf。`ActionControlsTests` 覆盖隐藏页面与指针移出后的悬停提示清理，`NodePickerTests` 的可选截图覆盖守护页宽窄布局和重复出口的检测结果。

该组本地回归中，Rust 守护相关 51 项通过，Swift 相关 33 项通过，`cargo clippy --all-targets -- -D warnings` 通过，并检查了守护页宽窄布局及出口结果截图。入口测试 `inbound::tests::a_proxy_request_for_a_bare_address_is_guarded_by_the_name_it_sends` 两次在建立 loopback TCP 连接时超时，独立 Python TCP 连接同样超时，该项未通过。断网保护撤销使用模拟 Helper 响应验证，本轮未执行真实 pf、系统代理或 TUN 接管。

## 2. 执行环境与本地夹具

**本机 macOS 虚拟机**（2026-11-28 起）：没有专用测试机时，Helper、增强模式、断网保护和崩溃恢复在本机的 Tart 虚拟机里测。虚拟机有自己的路由表、DNS、pf 和 utun，测试只改虚拟机，不碰宿主机网络。

- `scripts/vm/prepare.sh`：第一次运行时安装 Tart、下载 macOS 27 镜像（约 32 GB，默认 `ghcr.io/cirruslabs/macos-golden-gate-base`；tart 只走系统代理，下载慢或卡住时检查本机代理），建虚拟机 `sluice-test`（默认 20 GB 内存、10 核、80 GB 磁盘，可用 `SLUICE_VM_MEMORY_GB`、`SLUICE_VM_CPUS`、`SLUICE_VM_DISK_GB` 调整），经 Tart 的 guest agent 放入 `~/.ssh/sluice-vm` 公钥（不输入密码），关掉休眠，最后复制一份干净的 `sluice-test-clean`。
- `scripts/vm/run-t86.sh --test privacy`：只运行 T-86 的出口隐私检查，不要求公网可达。虚拟机 en0 抓包验证普通 UDP 后追加的 STUN 不外发，API 验证未知/原生客户端 TCP 与 UDP 的标准端口探测均拒绝；同时验证无具体守护时热重载开关。基础转发夹具显式关闭 STUN 防护，以免把预期拒绝误当成 UDP 故障。
- `scripts/vm/run-t86.sh --test network`：测试虚拟机内运行最简与守护两份配置，真实改变 DNS、断开并恢复 en0，核对内核网络代次、离线/恢复及结构化主服务状态；出口不依赖公网可达。退出恢复网卡与原 DNS，不安装或启动宿主机 Helper。脚本需 runner 显式提供 guest 标记。此用例不是 Linux 路由器的丢包/MTU/强制门户实验室，也不替代 NE 验收。
- `scripts/vm/run-t86.sh --test ipv6`：T-87（`scripts/vm/ipv6.sh`），用手动 IPv6 配置与 `ifconfig` 增删地址造出几种 IPv6 网络，检查增强模式的 IPv6 跟随网络。“断开后外网可用”一项在虚拟机里总是失败（宿主机的代理给虚拟机的 DNS 返回 fake IP，不开 Sluice 时也连不上外网），不算改动的失败。计划中的网络实验室见 `engineering.md` 第 6 节。
- `scripts/vm/run-t86.sh [--fresh] [--no-build]`：在宿主机构建内核和 Helper（不打包），复制进虚拟机，在虚拟机里后台运行 `scripts/vm/t86.sh`（SSH 断开也不中断，15 分钟看门狗会恢复虚拟机网络），日志取回到 `ci-logs/vm-t86/`，退出码是失败项数。`--fresh` 从干净副本开始。
- 虚拟机只有一块 NAT 虚拟网卡：Wi-Fi 换网、SSID、真实休眠唤醒和 Network Extension 仍要真机。
- 虚拟机的 NAT 流量经过宿主机的路由表，宿主机开着代理的增强模式时会被它接管（DNS 返回 fake IP，直连 1.1.1.1、8.8.8.8 不通）。所以 T-86 的配置以虚拟机 DHCP 给的 DNS（192.168.64.1）作上游，fake IP 段用 100.100.0.0/16，跳过加密 DNS 与按 IP 访问，ping 宿主机的局域网地址；每项隧道检查先在 root 单进程跑一遍，只在降权时失败的才算失败。不要用 Tart 的桥接网络：桥接到宿主机正在用的网卡时，宿主机会断网。

`ActionControlsTests` 验证工具栏窄→宽→窄切换时文字自动收起与恢复、按钮不越界、连续悬停 1.5 秒后显示完整说明、等待期间刷新不重新计时、换按钮后重新等待、禁用控件仍能显示提示、空提示不创建窗口，以及提示不拦截点击、控件移除后清理。另用浅色与深色的多行说明和长列表检查提示窗口高度，并反复显示、更新和关闭提示以验证短说明不换行、原生浮窗没有 hosting-controller 布局约束反馈。离开控件、关闭窗口、应用失活或移除控件均取消未显示的提示。`NodePickerTests` 验证取消或替换选择后清除规则选中说明，以及迟到的查询不恢复旧选择。`NodesLayoutTests` 覆盖节点页宽窄布局及各页面最小宽度，`ConfigLayoutTests` 覆盖长配置编辑器布局。共用实现：`apps/macos/Sources/SluiceApp/ActionControls.swift` · `AdaptiveToolbar`、`ActionHelpPresenter`。 本轮相关 Swift 回归共 38 项通过，浅色、深色的完整说明、短说明及 18 行清单截图均已检查。`MenuBarBridgeTests` · `testHelperAppearanceNotificationsDoNotStartARedrawLoop` 使用独立 PID 的 Mach 端口启动辅助进程，更新速度与模式并检查其 CPU 时间；图像赋值引起的外观通知不得清空缓存并反复重绘。相同隔离夹具下，修复前静置 CPU 为 97–98%，修复后为 0.0%；本轮不修改系统代理、Helper 或 TUN。

- “需外网”表示该行指定的测试是否需要公网；“否”不表示可以在装有其他代理软件的机器上改动系统网络。“需无其他代理软件的机器”是执行条件，不能以关闭界面代替隔离机器。涉及系统代理、增强模式/TUN、辅助程序安装，或真实代理节点/公网订阅的测试必须带此标记执行。
- 本地只用 DIRECT/REJECT 出站、loopback、`python3 -m http.server 18080 --bind 127.0.0.1 --directory <临时目录>` 和 `file://` 订阅；HTTP API 请求显式使用 `curl --noproxy '*'`，避免环境代理。配置、日志、证书与导出文件放临时目录；测试不得改动个人配置。依赖安装/构建联网不计入用例“需外网”。
- 普通本地基线：HTTP `127.0.0.1:18081`、SOCKS5 `127.0.0.1:18082`、API `127.0.0.1:18083`，无 enhanced-mode、无系统代理。端口占用时统一改为其他空闲 loopback 端口。所有组的 `url` 必须显式指向 loopback，包含手动组；否则默认健康检查地址在公网。

```ini
[General]
http-listen = 127.0.0.1:18081
socks5-listen = 127.0.0.1:18082
api-listen = 127.0.0.1:18083
[Proxy Group]
Local = select, DIRECT, REJECT, url=http://127.0.0.1:18080/, interval=600
Auto = url-test, DIRECT, REJECT, url=http://127.0.0.1:18080/, interval=600
[Rule]
DOMAIN,blocked.test,REJECT
IP-CIDR,127.0.0.0/8,Local,no-resolve
FINAL,REJECT
```

- 第二份 `.conf` 保持相同监听，将 FINAL 改为 DIRECT；用于切换/热重载对照。规则上下文测试可用 `tests/fixtures/local-check/rules.conf` 及同目录规则集；所有出站仍为 DIRECT/REJECT。
- 本地订阅文件可只含 `[Proxy]`、`DIRECT = direct`、`REJECT = reject`。当前解析器会跳过这两个内置类型，因此预期导入 **0 个真实节点**、无内联成员的订阅组回退 REJECT；不得把这当成真实节点导入成功。非空代理列表、代理类别、真实节点详情及公网连通成功在需无其他代理软件的机器上验证。`convert` 的假凭据 loopback 分享链接只做离线解析，不运行生成的节点配置。
- DNS 测试用独立 loopback DNS 服务（可参考 `scripts/ci/e2e_api.py` 的 DNSHandler），配置 `dns-server = 127.0.0.1:<本地DNS端口>`，仅解析测试域名到 loopback。不要为填充缓存查询公网。活动连接用本地大文件限速下载或保持 TCP 流；普通快速 HTTP 响应通常不足以留住连接。
- GUI 单节点测速没有 URL 输入，会使用 API 默认公网地址 `http://www.gstatic.com/generate_204`；即使组 URL 已改为 loopback，也不能据此把单节点成功测试列为纯本地。组测速可以使用配置内的 loopback URL。API 单节点测速必须显式传 `url=` 才能本地成功测试。
- 本地读界面可参考 E2E 附着模式，它不拥有内核且抑制部分系统操作，因此不能验证真实启动/停止、更新、系统代理、TUN 或 helper 成功。不要设置伪造的 CI 环境变量运行仓库限定 CI 的网络脚本。
- 增强模式启动当前会尝试 `apple.com` 的出站自检（`src/main.rs` `egress_self_test`）；本表该类功能本身不要求公网成功，因此标“否”，在需无其他代理软件的机器上允许自检失败并核对警告；如需验证自检成功则需外网。

### 隔离 Linux 路由器实验室

部署预检入口为 `scripts/network-lab/preflight.py <隔离配置.json>`：默认只生成依赖、拓扑和 root-owned marker 的可审阅计划，不联网；`--apply` 仅通过 SSH 读取两端实际状态，不安装依赖、不创建 marker、不改网桥、地址、路由或 forwarding。预检核对独立管理路径、数据路由、IPv4/IPv6 forwarding、原始 qdisc、服务/控制端口冲突、内核摘要与现存会话；失败须先完成隔离 guest 配置。生成的 marker 脚本只能在明确指定的专用 guest 上显式执行。预检通过不代表故障矩阵通过。

控制器在 `scripts/network-lab/lab.py`，配置示例为同目录 `example.json`。默认 dry-run，`plan` 不连接 SSH、不改网络。`python3 -I scripts/network-lab/lab.py <隔离配置.json> matrix --apply --core target/release/sluice --output <临时结果.json>` 才运行两份配置的场景矩阵：最简，以及本轮涉及的守护/脚本/模块同时开启（不是全部产品功能）。场景为 baseline、断网、DNS 超时/劫持、20% 丢包、200 ms 延迟、1280 MTU、只通告路由不通告前缀、HTTP 强制门户。每个用例先在 baseline 启动内核并取得 `core_ready` 检查点，再施加故障并确认 `fault_observed`，最后在同一个运行中的内核恢复 baseline 并确认业务恢复；不能先断网再把启动失败当作运行中故障验收。

先准备专用 Linux 路由器和独立 macOS 测试机，两者必须有独立管理通道。macOS 的数据接口只连路由器 LAN，默认网关为配置的 gateway；不得桥接宿主机正在使用的网卡。Linux 需已启用 IPv4/IPv6 转发并安装 `ip`、`tc`、`nft`、`dnsmasq`、`radvd`，LAN 是无其他业务、无自定义 qdisc 的专用接口。控制器不安装软件、不配置宿主桥接、不修改路由器上联网卡/默认路由或全局防火墙。

两端的 `/etc/sluice-network-lab.json` 必须为 root 所有且非组/其他人可写的普通文件。路由器标记为 `{"role":"router","interface":"eth1","wan":"eth0"}`；macOS 标记为 `{"role":"client","interface":"en1","service":"Lab","core":"/opt/sluice-lab/sluice","uid":501}`，与实际配置一致。测试内核为 root 所有不可由普通用户改写、摘要与本地 `--core` 一致；客户端已有 Sluice 进程时拒绝操作。示例里的文档网段、接口名与 DNS 均为占位，须在隔离拓扑中配置后使用。

控制器读取真实接口、qdisc、防火墙，客户端核对 DNS 回答、IPv6 地址/路由器和经真实内核的 HTTP 正文/门户重定向，再通过检查点允许撤回故障；不能把“命令返回成功”当验收。`prepare` 保存原 MTU/链路及本次新增地址归属，手动后续操作需同一 `--session`；异常先撤故障再收客户端，恢复失败保留归属记录。输出的 passed 只代表实际跑过的矩阵；Python mock/生成器测试不代表 Linux/NE 实测。无专用拓扑时该矩阵仍为待执行。

路由持续复核追加到 T-87：删除 Held 的 IPv6 半区后，维护器应在无网络变化时恢复并保留 BLACKHOLE；状态中的 `self_checks.tunnel-routes` 不得仍报告旧的通过。T-86 隐私入口应验 pf 关闭、锚点清空、父规则失去调用时的报告与恢复；另注入非 `lo0` 接口 skip，核对不误报生效、不擅自修改他方 skip，撤回夹具后再确认正常。未知或不完整接口输出不计为通过；明确 release 后不能自行重开。新增 skip 场景的实际结果以开发记录为准，不以静态解析测试代替 VM 验收。

## 3. 发版前手工验证

除标明“需外网”的项目外，全部使用第 2 节的本地夹具。涉及系统代理、辅助程序和增强模式的项目会改动本机网络，必须在没有其他代理软件的机器上执行，关闭界面不能代替隔离机器。

### 内核启停与系统代理

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-01 | 在活动页、侧栏底部和菜单栏分别启动、停止 Sluice | 状态依次显示启动中、运行中、已停止；停止后监听端口释放 | 否 | `apps/macos/Sources/SluiceApp/ActivityView.swift` `ActivityView.hero`<br>`apps/macos/Sources/SluiceApp/MenuBar.swift` `MenuBarStatusItem.menuNeedsUpdate` |  |
| T-02 | 重新载入配置（按钮和 ⌘R）、重启内核 | 重载不断开已有连接；重启后手动选择保留 | 否 | `apps/macos/Sources/SluiceApp/Core.swift` `Core.restart` |  |
| T-03 | 在工具栏和菜单栏开关系统代理，并查看设置窗口“网络接管”的当前接管状态 | `networksetup -getwebproxy/-getsecurewebproxy/-getsocksfirewallproxy` 与开关一致；三处状态同步 | 否 | `apps/macos/Sources/SluiceApp/Views.swift` `MainView.topPills`<br>`apps/macos/Sources/SluiceApp/SettingsViews.swift` `SettingsSectionContent.body` |  |
| T-04 | 系统代理开启时关闭接管 | 先恢复系统代理再停止内核，网络服务的代理设置恢复到开启前 | 否 | `apps/macos/Sources/SluiceApp/TakeoverTransition.swift` |  |
| T-05 | 系统代理开启时退出应用（菜单和 ⌘Q） | 退出前恢复系统代理，内核不残留 | 否 | `apps/macos/Sources/SluiceApp/Core.swift` `Core.stopForQuit` |  |
| T-06 | 系统代理开启时用 `kill -9` 结束内核 | 菜单栏提示“系统代理已开启，内核未运行”；在设置中可关闭残留代理 | 否 | `apps/macos/Sources/SluiceApp/Core.swift` `Core.refreshSystemProxy` |  |
| T-07 | 先用 `networksetup` 设置其他代理，再打开应用 | 显示其他代理的说明，开启 Sluice 不静默覆盖 | 否 | `apps/macos/Sources/SluiceApp/MenuBar.swift` `MenuBarStatusItem.menuNeedsUpdate` |  |
| T-08 | 快速连续点击系统代理和增强模式开关 | 界面显示最后一次选择，后台按顺序完成；失败时恢复实际状态并提示错误 | 否 | `apps/macos/Sources/SluiceApp/Core.swift` `Core.requestTakeover` |  |

### 辅助程序与增强模式

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-11 | 全新机器首次开启系统代理或增强模式 | 直接进入安装修复；需要权限时只有系统的一次管理员授权，后续切换不再要密码；取消后可从事件重试 | 否 | `apps/macos/Sources/SluiceApp/Helper.swift` `HelperPrompt.ask` |  |
| T-12 | 在系统设置的登录项中拒绝、再批准辅助程序 | 设置页依次显示待批准、就绪；“打开系统设置”“刷新状态”“重试”可用 | 否 | `apps/macos/Sources/SluiceApp/Helper.swift` `HelperStatus.action` |  |
| T-13 | 开启、关闭增强模式 | 创建 utun 和 `0.0.0.0/1`、`128.0.0.0/1` 路由，DNS 指向 `198.18.0.2`；关闭后用 `scripts/tun-check.sh after` 确认路由和 DNS 恢复 | 否 | `apps/macos/Sources/SluiceApp/Views.swift` `MainView.topPills` |  |
| T-14 | 增强模式下验证不走系统代理的程序 | TCP、UDP、fake-IP DNS 和域名规则生效；Sluice 自身连接不回环 | 否 | `src/tun.rs` |  |
| T-15 | 有可用 IPv6（有路由器，且有链路本地以外的地址）的网络开启增强模式 | 额外捕获 `::/1`、`8000::/1`，隧道带 `fdfe:dcba:9876::1`；AAAA 为空；直连 IPv6 地址经过 Sluice；“内核实际状态”的 IPv6 为“经隧道” | 是 | `src/ipv6net.rs` · `usable`<br>`src/sysnet.rs` · `Ipv6Routes::follow` |  |
| T-16 | 增强模式运行中强制结束内核，再次启动 | 下次启动从 `/var/tmp/sluice-dns-backup` 恢复 DNS | 否 | `src/sysnet.rs` |  |
| T-17 | 增强模式下睡眠、唤醒，切换 Wi-Fi 和有线 | 休眠前后系统代理和增强模式一直保持（唤醒后立即访问网页，请求页里没有直连、出口不是真实 IP）；唤醒回到同一网络时增强模式不重启，换网后重启并恢复流量，不残留错误路由；全程不弹窗；通知列表里没有订阅、规则集、数据库的更新失败，没有“出口检测失败”，网络 30 秒内恢复时也没有“网络不可用/已恢复”；日志有 `network connected (generation N, after sleep)` 和随后的 `network online`，过期资源在其后各下载一次 | 否 | `apps/macos/Sources/SluiceApp/Core+SystemProxy.swift` `Core.systemWillSleep` `Core.systemDidWake` `Core.networkEnvironmentChanged`<br>`apps/macos/Sources/SluiceApp/SluiceApp.swift` · `SleepPaths.isNewNetwork` |  |
| T-18 | 已签名构建启用 Network Extension 模式 | 系统扩展批准、VPN 配置建立和断开正常；ICMP 可用 | 否 | `apps/macos/Sources/SluiceApp/NetworkExtensionController.swift` `NetworkExtensionController` |  |
| T-19 | 连着另一个全局 VPN（公司 VPN 或其他代理的 Network Extension）时开启增强模式，再先后反过来启动一次 | 两种顺序下 Sluice 自身连接都走物理网卡（`lsof` 看本端地址）；`direct, interface=<VPN 的 utun>, dns-follow-interface=true` 的策略经该 VPN 访问内网并用它的 DNS；退出后限定该网卡的默认路由被删除 | 否 | `src/policy.rs` `physical_network`<br>`src/direct.rs` `BoundDirect`<br>`src/sysnet.rs` `ensure_bound_scoped_default` |  |

地址冲突的离线测试：`EnhancedModePreflightTests` 覆盖默认/自定义 fake-IP 网段、地址归一化和接口识别；`TakeoverLifecycleTests` 在模拟系统边界下验证冲突前不安装辅助程序、不保存配置、不切换系统代理，并保留正在运行的普通内核及 PID。测试不创建真实 TUN、不改动本机网络。源码：`apps/macos/Sources/SluiceApp/EnhancedModePreflight.swift` · `EnhancedModePreflight.conflict`，`apps/macos/Sources/SluiceApp/Core+Profiles.swift` · `Core.changeTakeover`。

事件提示的离线测试：`NoticeCatalogTests` 检查每个问题代码在内核、`resources/problem-codes.txt` 与目录三处一致、每条文案符合 design-language“Copy → Notices”，并覆盖订阅无节点、动作失败取内核原因、命令行 `@problem` 行和网络未恢复；`AppEventsTests` 覆盖历史容量、合并、未读、清除、内核问题按状态同步与“已恢复”、延迟执行操作和小窗口布局；`ProblemNoticeTests`、`SleepWakeTests` 验证普通失败仅入事件、日志行不生成事件、网络未恢复仍弹窗、休眠不弹窗；`HelperPromptTests`、`ReportCenterTests` 验证辅助程序修复只触发一次、取消后不追问及崩溃报告等待用户点击，后台更新不会自动打开窗口。内核侧 `problem::tests` 验证分类只看类型（最内层 `Cause`、HTTP 状态、I/O、TLS）、分区整体替换后旧问题消失、配置问题带缓存日期。源码：`src/problem.rs` · `Code`、`classify`、`Board`、`of_config`，`apps/macos/Sources/SluiceApp/NoticeCatalog.swift` · `NoticeCatalog`，`apps/macos/Sources/SluiceApp/AppEvents.swift` · `AppEvents.sync`，`apps/macos/Sources/SluiceApp/Core.swift` · `Core.report`、`Core.fail`。

### 应用、菜单栏与更新

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-21 | 设置中打开“登录时打开”，注销后重新登录 | 应用自动启动，菜单栏图标出现；上次退出时主窗口已关闭的，登录后也会打开主窗口；之后点按程序坞或访达里的图标能显示主窗口；关闭开关后不再启动；待批准状态有提示 | 否 | `apps/macos/Sources/SluiceApp/SettingsViews.swift` `LoginItemCard.body`；`apps/macos/Sources/SluiceApp/SluiceApp.swift` `AppDelegate.showMainWindow` |  |
| T-22 | 依次使用三种菜单栏显示模式 | 图标和速度、仅图标、仅速度显示正确，宽度稳定不跳动 | 否 | `apps/macos/Sources/SluiceMenuKit/MenuBar.swift` · `MenuBarLabel.image` |  |
| T-23 | 打开“未接管时显示灰色图标”，分别在浅色和深色菜单栏下开关接管 | 未接管时图标变灰，接管后恢复；两种外观都清晰 | 否 | `apps/macos/Sources/SluiceApp/SettingsViews.swift` `MenuBarSettingsCard.body` |  |
| T-24 | 菜单打开时持续有流量和测速 | 菜单不闪烁、不重排，键盘可进入子菜单；关闭菜单后状态更新 | 否 | `apps/macos/Sources/SluiceApp/MenuBar.swift` `MenuBarStatusItem.menuNeedsUpdate` |  |
| T-25 | 分别隐藏菜单栏图标和 Dock 图标 | 立即生效；隐藏最后一个入口时另一个自动显示；重启应用后保持 | 否 | `apps/macos/Sources/SluiceApp/ApplicationVisibility.swift` `ApplicationVisibilitySettingsCard` |  |
| T-26 | 设置和菜单栏中“检查更新…” | Sparkle 读取 appcast，签名校验通过，能下载并安装新版本 | 是 | `apps/macos/Sources/SluiceApp/Updater.swift` `CheckForUpdatesButton.body` |  |
| T-27 | 打包安装旧版本并开着，发布更高构建号的更新源；分别在关、开自动更新时观察，点按系统通知 | 约 10 分钟内收到一次系统通知，点按打开更新内容（自动更新时先询问再安装重启）；同一版本不再重复通知 | 否 | `apps/macos/Sources/SluiceApp/ReleaseHint.swift` · `ReleaseHintObserver`<br>`server/src/gateway.rs` · `announce_release` |  |
| T-27 | 导出诊断信息（设置和菜单栏） | 生成的文件包含日志和配置摘要，不含节点凭据 | 否 | `apps/macos/Sources/SluiceApp/DiagnosticsExport.swift` `DiagnosticsExporter` |  |
| T-28 | 账户登录、席位占满、离线超过令牌有效期 | 登录占用席位；席位满时提示；许可证失效后关闭接管 | 是 | `apps/macos/Sources/SluiceApp/License.swift` `LicenseManager` |  |
| T-29 | 在 macOS 26 保持 Sluice 的 Dock 图标可见，让另一个应用全屏，点 Sluice 菜单栏图标并切换菜单栏显示模式；退出 Sluice；重新打开后用 `kill -9` 结束 SluiceMenuBar | 全屏应用上方正常显示菜单，所选显示模式生效；退出 Sluice 后图标消失；辅助程序被结束后主应用自己的图标恢复，辅助程序重启成功后由它继续显示 | 否 | `apps/macos/Sources/SluiceMenuBar/main.swift` · `MenuBarHelper.menuNeedsUpdate`、`MenuBarHelper.perform`、`MenuBarHelper.applicationDidFinishLaunching`<br>`apps/macos/Sources/SluiceApp/MenuBarBridge.swift` · `MenuBarBridge.checkHelper`<br>`apps/macos/Sources/SluiceApp/MenuBar.swift` · `MenuBarStatusItem.helperConnectionChanged` |  |

### 真实节点与外部服务

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-31 | 添加真实订阅地址并手动更新 | 节点、用量和到期时间正确；更新后提示新增和删除的节点 | 是 | `apps/macos/Sources/SluiceApp/Sheets.swift` `AddSubscriptionSheet.body` |  |
| T-32 | 对真实节点单个测速和整组测速 | 延迟合理；失败节点显示错误；自动组按结果选择 | 是 | `apps/macos/Sources/SluiceApp/PolicyGroupSection.swift` `GroupSection.body` |  |
| T-33 | 首页 IP 检测，切换出口节点 | IPv4 和 IPv6 出口地址、位置、ISP 正确；热门中文名称与“埼玉”“大阪”正确；10 个优先国家固定代码覆盖不退化，本地表不超过 512 条/24 KiB；未收录英文地名异步在线翻译，失败不阻塞 IP，缓存跨启动且有上限，切换出口后旧译名不覆盖新结果；跨国代码不误配，英文保留服务原文；切换后刷新 | 是 | `apps/macos/Sources/SluiceApp/IPInfoView.swift` `IPInfoCard`、`PublicIPInfo.location`；`apps/macos/Sources/SluiceApp/IPRegionNames.swift` `IPRegionNames.chinese`；`apps/macos/Sources/SluiceApp/IPRegionTranslator.swift` `IPRegionTranslator.translate` |  |
| T-34 | 生成 CA 并在钥匙串信任，开启指定主机的 MITM | 浏览器访问目标站点无证书警告；重写规则生效；未匹配主机不解密 | 是 | `src/mitm.rs` |  |

### Codex 桌面账号扩展

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-41 | 下载当前架构扩展；下载中断或修改包内容后安装 | 原扩展可继续使用；来源、大小、摘要或签名不匹配时拒绝安装 | 是 | `apps/macos/Sources/SluiceApp/CodexExtensionManager.swift` · `CodexExtensionManager.download`、`CodexExtensionManager.install` |  |
| T-42 | 保存当前账号，通过桌面官方登录页添加 ChatGPT 或 API Key；另测拒绝退出、打开失败与取消等待 | 先备份最新登录，再重开官方登录页；完成后自动保存；打开失败尝试恢复原账号；取消或超时可手动保存；本地会话文件不变 | 是 | `apps/macos/Sources/SluiceApp/CodexAccountLogin.swift` · `CodexAccountLogin.run`<br>`apps/macos/Sources/SluiceCodexExtension/CodexAccounts.swift` · `CodexAccountStore.beginDesktopLogin` |  |
| T-43 | 桌面运行时点击另一账号“切换”，确认退出并切换；另测独立 CLI 未结束的情况 | 正常退出桌面后保存最新原凭据，再替换登录并重开；独立 CLI 仍拦截；实际身份正确，原会话文件不变 | 是 | `apps/macos/Sources/SluiceApp/CodexAccountSwitching.swift` · `CodexAccountSwitching.run`<br>`apps/macos/Sources/SluiceCodexExtension/CodexAccounts.swift` · `CodexAccountStore.activate` |  |
| T-44 | 跨个人、团队、API Key 账号切换并打开原会话；刷新有效和过期订阅账号用量 | 记录实际续接边界；不同工作区不混淆；按服务数据显示窗口；API Key 仅显示按量计费；授权过期提示重新登录 | 是 | `apps/macos/Sources/SluiceCodexExtension/CodexServer.swift` · `CodexAccountServer.useReadOnlyToken`、`CodexAccountServer.quotas` |  |
| T-45 | 停用；卸载后重装；勾选清除账号再卸载；拒绝钥匙串访问 | 停用不运行；默认保留账号，勾选才删除 Sluice 凭据；Codex 登录与会话保持原样；拒绝授权可重试 | 否 | `apps/macos/Sources/SluiceApp/CodexExtensionManager.swift` · `CodexExtensionManager.setEnabled`、`CodexExtensionManager.uninstall` |  |
| T-46 | 安装前选择目录；安装后更改位置、重启应用、恢复默认；尝试非空或无写权限目录 | 安装位置正确保留，账号与凭据保持原位；迁移失败保留原安装；卸载保留其他文件；路径可截断与复制 | 否 | `apps/macos/Sources/SluiceApp/CodexExtensionManager.swift` · `CodexExtensionManager.chooseInstallationDirectory`、`CodexExtensionManager.changeInstallationDirectory`、`CodexExtensionManager.restoreDefaultDirectory` |  |
| T-47 | 常用宽度下查看双账号卡片，展开“更多”和“扩展设置”，查看已缓存的 300/10080 分钟额度 | 两页共用双列卡片与层级间距；套餐位于账号名右侧；“打开 ChatGPT”文案正确；额度纵向排列，剩余低于 40% 为正红色、40% 及以上为标准蓝色；两种主题下红色随额度减少略微加深；五小时额度按小时/分钟、周额度按天/小时/分钟倒计时，每分钟更新，时间已到显示等待重置，悬停显示完整日期；当前账号显示绿色“本地登录” | 否 | `apps/macos/Sources/SluiceApp/AccountManagementComponents.swift` · `SavedAccountCard`、`SavedAccountQuota.tint`<br>`apps/macos/Sources/SluiceApp/ExtensionsView.swift` · `ExtensionsView` |  |
| T-48 | 切换时拒绝桌面退出、在写入前取消；模拟重开失败 | 拒绝退出或取消不写凭据；已退出时尝试恢复桌面；写入后打开失败提示手动打开 | 否 | `apps/macos/Sources/SluiceApp/CodexAccountSwitching.swift` · `LocalCodexDesktopSession.quitAndWait`、`CodexAccountSwitching.run` |  |

| T-49 | 在扩展页添加两个 Claude 账户，无需备注，登录后往返切换，再切回原账户；另测取消等待、拒绝退出与未安装 | 各卡片打开自己的桌面登录和历史，原账户打开原有登录；登录完成后自动读取邮箱、套餐、额度；可选填或清空备注；拒绝退出或未安装时显示提示 | 是 | `apps/macos/Sources/SluiceApp/ClaudeAccountsView.swift` · `ClaudeAccountsView.openDesktop`、`ClaudeAccountsView.finishLogin`<br>`apps/macos/Sources/SluiceApp/ClaudeDesktopSession.swift` · `ClaudeDesktopSession.open` |  |
| T-50 | 已登录 Claude 桌面端时刷新卡片，切换组织后再次刷新；另测 API Key/Console 登录、登录过期与旧版 Claude Code 关联缓存迁移 | 卡片标题显示真实邮箱及套餐，不显示默认账户或组织名；额度按对应桌面档案和组织查询；旧缓存自动补齐资料；旧关联改为桌面登录，无关联入口或 CLI 登录要求；API 账号显示按量计费，不显示订阅额度或缺失登录；API 模式的相邻 -3p 目录可被识别；过期时提示重新登录 | 是 | `apps/macos/Sources/SluiceClaudeExtension/ClaudeDesktopUsage.swift` · `ClaudeDesktopUsage.query`<br>`apps/macos/Sources/SluiceClaudeExtension/ClaudeDesktopAPI.swift` · `ClaudeDesktopAPI.read`<br>`apps/macos/Sources/SluiceApp/ClaudeAccountsView.swift` · `ClaudeAccountsView.refreshUsage` |  |

| T-51 | 在线或从文件安装 Claude 扩展，自定义安装目录后迁移、恢复默认、停用、卸载再装 | 两个扩展安装记录和下载来源隔离；迁移与卸载保留账号数据；未安装或停用时不运行 Claude 查询进程 | 是 | `apps/macos/Sources/SluiceApp/CodexExtensionManager.swift` · `CodexExtensionManager.executeClaude`、`CodexExtensionManager.changeInstallationDirectory`<br>`apps/macos/Sources/SluiceClaudeExtension/Entry.swift` · `ClaudeExtensionMain.main` |  |

| T-52 | 两页分别点击“刷新状态”“刷新用量”，展开“额度重置卡”；等待三分钟；关闭 Claude、打开登录窗口、完成登录并切换档案；拒绝钥匙串授权 | 手动刷新在按钮原位显示进度和结果，刷新时布局稳定；重置卡默认折叠，展开后显示类型、数量和到期时间；ChatGPT 手动刷新所有订阅账号，后台按三分钟调度；Claude 关闭或未登录时只做本机检查，已登录时手动刷新有效账号，后台仅刷新当前档案；关闭时停止联网；后台不弹授权窗口；失败保留缓存 | 是 | `apps/macos/Sources/SluiceApp/AccountUsageRefresh.swift` · `AccountUsageRefresh.tick`、`AccountUsageRefresh.refreshClaude`<br>`apps/macos/Sources/SluiceApp/AccountManagementComponents.swift` · `SavedAccountCard`<br>`apps/macos/Sources/SluiceCodexExtension/CodexServer.swift` · `CodexAccountServer.resetCredits`<br>`apps/macos/Sources/SluiceClaudeExtension/ClaudeDesktopUsage.swift` · `ClaudeDesktopUsage.loginStatus`、`ClaudeDesktopUsage.resetCredits` |  |

### 出口守护

改动本机网络（断网保护的 pf 规则、增强模式），只在没有其他代理软件的机器上测试。

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-53 | 为 ChatGPT 添加两个允许的出口，路由方式选“指定出口”，策略组含一个出口已验证和一个不符的节点；选中不符的节点后访问 chatgpt.com；再把直连规则放到最前 | 卡片的“允许的出口”列出出口落在其中的节点，不符的节点不逐个列出；选中不符节点时改用已验证节点，没有已验证节点时请求被拒绝，“最近拦截”滚动显示该请求、节点出口 IP，请求页显示 `GUARD` 规则和中文原因；直连规则、直连模式和全局模式都不会让它直连 | 是 | `src/router.rs` · `Router::guard_route`<br>`src/guard.rs` · `Guard::record_block`<br>`apps/macos/Sources/SluiceApp/EgressGuardView.swift` · `EgressGuardView.card`、`BlockFeed` |  |
| T-54 | 节点出口变更或轮换（换节点服务商的出口、改用轮换住宅 IP）后等待一个有效期；点“立即检测” | 有效期内复检发现变化，已建立的受守护连接断开，事件页提示出口异常；轮换出口记为“出口不固定”并拦截；恢复后提示已恢复 | 是 | `src/guard.rs` · `Guard::check`、`Guard::close_guarded` |  |
| T-55 | Helper 后端开启增强模式和严格模式后，用 `sudo pfctl -a com.apple/250.SluiceGuard -s rules` 查看规则；分别正常停止、`kill -9` 内核、重启电脑、退出时选择保留或解除 | 规则与 `KillSwitch.rules` 一致；内核被结束或崩溃时浏览器和 ChatGPT 都无法联网，局域网和本机服务正常；重启后规则仍在；正常停止或“解除并退出”后恢复联网；`pfctl -s info` 不因 Sluice 关闭其他程序启用的 pf | 是 | `apps/macos/Sources/SluiceHelper/KillSwitch.swift` · `KillSwitch.engage`、`KillSwitch.restoreAtLaunch`<br>`apps/macos/Sources/SluiceApp/EgressGuard.swift` · `Core.engageKillSwitchIfWanted`、`Core.releaseKillSwitch` |  |
| T-56 | 在受守护的应用里使用 QUIC、语音通话（UDP）和 IPv6；在浏览器里开启安全 DNS 后访问受守护域名 | UDP 与 IPv6 被拦截并回退到 TCP/IPv4；安全 DNS 解析出的地址仍按 TLS/QUIC 中的域名受守护 | 是 | `src/tun.rs` · `handle_tcp`、`handle_udp` |  |
| T-57 | 增强模式下用 `dig chatgpt.com HTTPS @<假 IP DNS>`、`dig chatgpt.com AAAA`；在 Chrome 打开“使用安全 DNS”（Cloudflare）后访问 chatgpt.com；配置一个 WireGuard 节点作为守护策略 | HTTPS/AAAA 查询无记录且上游 DNS 没有收到查询；安全 DNS 请求被拒绝，请求页显示 `GUARD-DNS`，Chrome 改用系统 DNS，chatgpt.com 仍受守护；WireGuard 节点的域名解析经节点完成，本机上游 DNS 没有 chatgpt.com 查询 | 是 | `src/dns.rs` · `FakeDns::handle_guarded`<br>`src/guard.rs` · `encrypted_dns`、`resolve_through`<br>`src/router.rs` · `Router::encrypted_dns_decision`、`Router::open` |  |
| T-58 | 添加“邮件与 Safari 网页内容”守护后，在“邮件”中打开含远程图片的 OpenAI 邮件、点其中的链接；收一封新邮件；在请求页右键一个跟踪域名“加入出口守护 › ChatGPT”；用“保护正在运行的应用”添加一个浏览器 | 图片、像素和链接请求经指定出口（请求页规则为 `GUARD,mail`），IMAP/SMTP 照常；右键加入后该主机出现在 ChatGPT 的域名里；所选浏览器的全部连接受守护 | 是 | `src/guard.rs` · `bundle_identifier`、`Guard::matches`<br>`apps/macos/Sources/SluiceApp/EgressGuardView.swift` · `EgressGuardView.addMenu`<br>`apps/macos/Sources/SluiceApp/RequestActions.swift` · `RequestMenu.guardEntries` |  |
| T-59 | ChatGPT 守护用“仅验证”，规则把 chatgpt.com 分到含相符和不符节点的组：选已验证节点、选不符节点、改为直连模式；再改为“指定出口” | 仅验证时路径与规则一致，选不符节点或直连时被拦截且不改用其他节点；指定出口时不看规则，改用组内已验证节点；未受守护的流量路径不变 | 是 | `src/router.rs` · `Router::guard_watch`、`Router::guard_route` |  |
| T-60 | 守护选“固定出口节点”，加入一个策略组和一个单个节点并调整先后；用“从节点获取 › 某策略组 › 组内全部节点”填写出口；为 ChatGPT 预设查看保护对象 | 出口节点按顺序使用，组成员变化后自动跟随；一次加入组内全部节点的出口并提示检测与新增数量；ChatGPT 只显示本机已安装的一行，未安装的版本收在说明里；卡片出口超过 4 个时可展开 | 是 | `src/router/guard.rs` · `Router::guard_route_nodes`<br>`src/api.rs` · `/v1/guard/exits`<br>`apps/macos/Sources/SluiceApp/EgressGuardView.swift` · `EgressGuardEditor.exitsSection`<br>`apps/macos/Sources/SluiceApp/NodePicker.swift` · `ExitFinder`<br>`apps/macos/Sources/SluiceApp/EgressGuard.swift` · `GuardApps` |  |
| T-61 | 让另一个程序占用系统代理、替换为旧版辅助程序后开启增强模式；在各页面查看通知条，再缩窄窗口 | 通知条在窗口工具栏右侧，各页第一行左边是筛选和搜索、右边是操作按钮，先显示系统代理被占用，再显示“辅助程序需要更新”及“更新”按钮，修复期间只有系统的一次管理员授权；点通知条打开全部事件；窗口变窄时通知条文字截短，页面按钮不被挤掉 | 否 | `apps/macos/Sources/SluiceApp/AppEvents.swift` · `NoticeStrip`<br>`apps/macos/Sources/SluiceApp/Components.swift` · `PageHeaderRow`<br>`apps/macos/Sources/SluiceApp/Helper.swift` · `HelperClient.ensureReady` |  |
| T-62 | 在 Codex 中保持一段对话；把守护所在的组切到出口不匹配的节点后继续发送；再切回、改为全局模式、修改允许的出口后重载；用旧版辅助程序开启增强模式 | 切换后旧连接被断开，继续发送时请求被拦截并出现在“最近拦截”（带 ChatGPT 图标和名称）；切回已验证节点后恢复；每次模式、全局出口和配置变化都让受守护的连接重新检查；把 ChatGPT 从守护中移除后，进行中的对话不断开；辅助程序版本过旧时进入同一次修复，只有系统询问一次管理员密码 | 是 | `src/router.rs` · `Router::reroute_guarded`、`Router::reroute_after_reload`<br>`src/reload.rs` · `Reloader::reload`<br>`apps/macos/Sources/SluiceApp/EgressGuardView.swift` · `BlockFeed`<br>`apps/macos/Sources/SluiceApp/Helper.swift` · `HelperPrompt.ask` |  |
| T-63 | 同时运行 Surge（或其他代理软件）时开启增强模式和断网保护；在守护页反复拨动四个保护选项；为 ChatGPT 编辑页“一并添加”邮件与 Safari 后修改 ChatGPT 的出口；覆盖安装新版 Sluice 后打开 | 检测到其他代理软件时断网保护照样开启，通知写明“Surge 正在运行，断网保护会拦截它自己发出的流量”，观察 Surge 是否因重试造成网络负载；拨动开关立即生效，受守护的连接不中断、请求页不出现直连；邮件卡片的出口不随 ChatGPT 改变；新版首次打开时辅助程序自动重新登记或进入同一次修复，需要密码时只由系统询问一次 | 是 | `apps/macos/Sources/SluiceApp/EgressGuard.swift` · `Core.engageKillSwitchIfWanted`、`Core.otherProxyApp`<br>`src/router.rs` · `Router::routes_like`<br>`apps/macos/Sources/SluiceApp/Helper.swift` · `HelperUpgrade.refreshAfterAppUpdate` |  |
| T-64 | 用其他用户的进程和局域网另一台设备分别经 Sluice 发请求；Surge 与 ClashX 同时运行时开启断网保护；在守护页点一条“最近拦截”的“在面板中显示”；让辅助程序登记被系统拒绝后点“更新” | 请求页显示进程名或“设备 IP”，不显示“未识别应用”；冲突提示写出“Surge、ClashX”；面板打开最近请求并选中那一条；只弹出一个辅助程序对话框，随后改用兼容安装，失败时原因留在通知条 | 是 | `src/process.rs` · `lookup_owner_asked`<br>`apps/macos/Sources/SluiceApp/AppNames.swift` · `AppNames.remoteDevice`<br>`apps/macos/Sources/SluiceApp/EgressGuard.swift` · `OtherProxyApps`、`DashboardFocus`<br>`apps/macos/Sources/SluiceApp/Helper.swift` · `HelperPrompt.ask` |  |
| T-65 | 在“设置 → 桌面卡片”和出口守护页、扩展页的“桌面卡片”开关分别打开两张卡片，切换中、大，拖到系统小组件或另一张卡片旁边松开、拔掉外接显示器后重开 Sluice；用 Safari 打开 chatgpt.com；在账号卡片切换 ChatGPT 与 Claude 账号；点守护卡片的“最近拦截” | 两个开关互不影响，页面开关与设置同步；中、大卡片与系统中、大小组件同宽同高，内容不被截断；松开时与系统小组件或另一张卡片对齐并留 16 点间距；卡片在桌面图标之上、窗口之下，位置和大小重开后保留，屏幕拔掉后回到主屏幕；Safari 的请求受 ChatGPT 守护；切换前先确认并重开对应桌面端；点“最近拦截”打开面板并选中那条请求 | 否 | `apps/macos/Sources/SluiceApp/DesktopCards.swift` · `DesktopCards`、`GuardDesktopCard`、`AccountsDesktopCard`<br>`apps/macos/Sources/SluiceApp/SettingsViews.swift` · `DesktopCardsSettingsCard` |  |
| T-66 | 出口守护用“固定出口节点”时点“立即检测”；切换 Wi-Fi 后等待 10 秒；在守护页“选择应用…”搜索并选中应用、在编辑页一次添加多个应用；系统代理被其他程序占用时连续产生几条新通知；只开系统代理时让系统服务（如推送）经 Sluice 联网 | 立即检测覆盖列出的出口节点并刷新本机 IP；换网后自动重新检测，旧警告消失；选择应用的窗口不会自行关闭，可搜索、可多选；通知条每 6 秒轮换并显示“第几条/共几条”，新消息立刻显示；系统服务的请求显示为“系统进程”并有说明 | 否 | `src/router/guard.rs` · `Router::guard_def_nodes`<br>`apps/macos/Sources/SluiceApp/EgressGuard.swift` · `Core.networkChangedForGuard`<br>`apps/macos/Sources/SluiceApp/AppPicker.swift` · `AppPicker`<br>`apps/macos/Sources/SluiceApp/AppEvents.swift` · `NoticeStrip.shown`<br>`src/process.rs` · `sees_all_processes` |  |
| T-67 | 请求页右键为某应用“新建规则：应用 X”；规则页添加 `PROCESS-BUNDLE` 规则并“选择应用…”；守护编辑页“检测出口 IP…”检测几个节点；“指定出口”下分别选已有策略组和“自定义节点组”（加节点、选故障转移）后保存，再打开编辑 | 生成的规则是 `PROCESS-BUNDLE`，应用的辅助进程也按它走，规则列表显示应用图标和名称；检测出口 IP 先显示结果再加入；“自定义节点组”保存后配置里出现策略组「服务名-出口」，再次编辑时读回原来的节点和方式；组内当前节点出口不匹配时换用组内下一个已验证节点 | 否 | `apps/macos/Sources/SluiceApp/RequestActions.swift` · `RequestMenu.ruleEntries`<br>`src/rule.rs` · `Matcher::ProcessBundle`<br>`apps/macos/Sources/SluiceApp/NodePicker.swift` · `ExitFinder`、`RouteNodePicker`<br>`apps/macos/Sources/SluiceApp/EgressGuardView.swift` · `EgressGuardEditor` |  |
| T-68 | 面板最近请求选中一行；侧栏查看分组间距；菜单栏“功能”子菜单；守护编辑页把自定义节点组改名后保存；桌面卡片点图钉；断网后启动 Sluice，再联网等待一天或手动清除 `guard.presetFeed.fetchedAt` | 选中行的文字和标签变为白色；分组之间不留大空白；功能子菜单是常用页面、显示和维护三段，文字左对齐；原策略组被重命名，配置里不会多出一个组；卡片在窗口上方与桌面层之间切换并记住；在线域名清单读取后由预设建立的守护补上新增域名并提示 | 否 | `apps/macos/Sources/SluiceApp/SemanticColors.swift` · `OnSelection`<br>`apps/macos/Sources/SluiceApp/MenuBar.swift` · `MenuBarStatusItem`<br>`apps/macos/Sources/SluiceApp/DesktopCards.swift` · `DesktopCardPanel.setFloating`<br>`apps/macos/Sources/SluiceApp/GuardPresetFeed.swift` · `GuardPresetFeed` |  |
| T-69 | 在“节点”→“添加节点”分别粘贴 `wireguard://`（含不带前缀的地址和 base64 `reserved`）、`ssh://`（`hk` 为 OpenSSH 主机公钥）、`snell://` 链接；再添加一个由这些链接 base64 编码而成的订阅，其中混入一条缺少公钥的 WireGuard 链接 | 三种链接各生成一行与手写配置等价的 `[Proxy]` 定义，SSH 主机公钥换算为 `SHA256:` 指纹；订阅导入三个节点，缺少公钥的那条被列为跳过并写明原因；带私钥的 SSH 链接或未知参数直接报错 | 否 | `src/subscription.rs` · `parse_wireguard`、`parse_ssh_link`、`parse_snell_link` |  |
| T-70 | 守护 ChatGPT（仅验证不接管，规则让其余流量直连）后用浏览器打开 chatgpt.com，再用另一个浏览器访问使用 Datadog 或 Statsig 的其他网站；新装一个包标识符以 `com.openai.` 开头的应用后等待 6 小时（或重启 Sluice 后等 1 分钟）；让在线清单去掉一个此前列出的域名后等 24 小时（或清除 `guard.presetFeed.fetchedAt`） | 第一个浏览器里页面的统计、验证请求显示为受守护并走守护出口，另一个浏览器访问同样地址不受影响；新应用自动加入 ChatGPT 守护并有通知；被去掉的域名从由预设建立的守护中移除并有通知，内置域名不受影响 | 否 | `src/guard.rs` · `Guard::matches_at`、`GuardDef::companions`<br>`apps/macos/Sources/SluiceApp/GuardAppScan.swift` · `GuardAppScan.scan`<br>`apps/macos/Sources/SluiceApp/GuardPresetFeed.swift` · `GuardPresetFeed.accept`、`GuardPresetFeed.reconciled` |  |
| T-71 | 两台 Mac 连同一服务器：在 A 上装一个 `com.openai.` 开头的新应用并等待扫描；在服务器后台把某个域名设为废弃；断开服务器后重启 Sluice；用一个写死 IP、TLS 握手带 `chatgpt.com` 的客户端访问；用任意程序连接 Telegram 的地址段 | A 本机立即加入并提交，B 在 10 分钟内读到并自动加入；废弃的域名从两台的守护中移除，报告不会把它加回；服务器不可用时改读静态清单、守护不受影响；写死 IP 的连接显示为受守护；连接 Telegram 地址段的请求受守护 | 否 | `server/src/guard.rs` · `record_reports`、`feed`<br>`apps/macos/Sources/SluiceApp/GuardPresetFeed.swift` · `GuardPresetFeed.refresh`<br>`apps/macos/Sources/SluiceApp/GuardAppScan.swift` · `GuardReporter`<br>`src/router.rs` · `Router::guard_match`<br>`src/guard.rs` · `GuardDef::ips` |  |
| T-72 | 守护 Claude（仅验证）后，运行一个不在预设里、由 Anthropic 签名的程序（如从别处复制的 Claude Code），再运行一个未签名的自制命令行程序：先只抓取一次 claude.ai 的网页，再每 15 秒访问一次 `api.anthropic.com`、同时访问一个无关地址；在守护页对后者分别选“加入守护”和“忽略”；用 Safari 和 `curl` 访问 claude.ai | 签名程序的全部请求按 Claude 守护；只抓取一次网页时只有那几条连接按域名守护、不出现提示；反复访问约 30 秒后，它此前直连的连接被断开、走代理的保持不变，它访问无关地址也受守护，通知条和守护页出现“已临时守护”；加入后配置里出现 `exe:` 条目，忽略后不再提示、不再按 Claude 守护；Safari、`curl` 和其他开发者签名的应用（如 Telegram）不被视为疑似应用 | 否 | `src/guard.rs` · `Guard::app_match`、`Guard::suspect`、`team_identifier`、`never_suspect`、`close_direct_of`<br>`src/api.rs` · `/v1/guard/suspects/dismiss`<br>`apps/macos/Sources/SluiceApp/EgressGuard.swift` · `Core.confirmSuspect`、`Core.dismissSuspect`、`EgressGuardState.receive` |  |
| T-73 | 守护 Telegram，只开系统代理、不开增强模式时启动 Telegram；再开增强模式但关闭断网保护，运行一个绑定物理网卡（`IP_BOUND_IF`）直连 Telegram 地址段的程序；同时用浏览器正常上网 | 约 10 秒内通知条和守护页报“未经过 Sluice 连接了 Telegram”，第一种情况提供“开启增强模式”，第二种提示开启断网保护；浏览器经 Sluice 的连接不报警；“全机监测”显示未发现泄漏或泄漏数，与守护无关的绕过只计数 | 否 | `src/guard.rs` · `Guard::sweep`、`Guard::leak_guard`、`leaves_for_internet`<br>`src/process.rs` · `flows`<br>`src/router/health.rs` · `Router::spawn_health_checks`<br>`apps/macos/Sources/SluiceApp/EgressGuard.swift` · `EgressGuardState.receive`、`GuardStatus.Monitor` |  |
| T-74 | 守护 Claude（仅验证、严格模式、断网保护关闭）：先让一个程序连接 Datadog，再让它访问 claude.ai；在守护检测出某节点出口不匹配时保持一个经该节点的长连接；只开系统代理时让 Telegram 直连 | 第一个程序访问 claude.ai 后 4 秒内，它之前连 Datadog 的连接被断开并提示“已断开不符合 Claude 守护的连接”；经出口不匹配节点的长连接被断开；Telegram 直连被发现后自动开启增强模式和断网保护，之后不再出现泄漏 | 否 | `src/guard.rs` · `Guard::audit`、`Guard::expected_guard`、`Guard::close_guarded`<br>`src/router/health.rs` · `Router::spawn_health_checks`<br>`src/router.rs` · `Router::reroute_guarded`<br>`apps/macos/Sources/SluiceApp/EgressGuard.swift` · `Core.lockDown` |  |
| T-75 | 守护 ChatGPT：只开系统代理，用 `curl -x http://127.0.0.1:端口 --resolve chatgpt.com:443:<IP> https://chatgpt.com` 与 SOCKS 方式各访问一次；`curl --connect-to` 请求一个无关域名但握手名为 chatgpt.com；以系统扩展运行 Sluice 时让 Telegram 绕过隧道 | 代理请求按握手里的名字受守护；无关域名带 chatgpt.com 握手名的请求受守护、仍发往原地址；系统扩展下“全机监测”照常发现泄漏 | 否 | `src/inbound.rs` · `names_first`、`open_after_name`<br>`src/router.rs` · `Router::guard_match`<br>`src/tun.rs` · `handle_tcp`<br>`src/guard.rs` · `Guard::sweep_fed`<br>`apps/macos/Sources/SluiceApp/GuardFlowFeed.swift` · `SocketFlows`、`GuardFlowFeed` |  |
| T-76 | 增强模式在没有 IPv6 的网络启动，换到双栈网络（同一网卡），再换回；开、关“阻止 IPv6 绕行”各一次 | 开启时，没有 IPv6 的网络上 `::/1`、`8000::/1` 是隧道上的阻断路由（标志含 `B`）；换到双栈网络约 10 秒后改为接管，IPv6 网站走 Sluice（请求页可见）；换回后立即恢复阻断；都不重启增强模式。`[General] ipv6 = false` 时双栈网络上也是阻断，应用立即改用 IPv4。关闭时，没有 IPv6 的网络上没有这两条路由。退出增强模式后 IPv6 路由全部删除 | 否 | `src/sysnet.rs` · `Ipv6Routes::follow`、`reconcile_ipv6`<br>`src/main.rs` · `start_tun` |  |
| T-77 | 增强模式下，规则把 `stun.l.google.com` 分到直连，用 Chrome 打开 WebRTC 泄漏检测页；再用腾讯会议发起通话 | 检测页只看到节点出口，请求页里 Chrome 的 UDP 19302 显示规则 `WEBRTC`、已拒绝；腾讯会议的 STUN 按原规则直连，通话正常；关闭“防 WebRTC 泄漏”后 Chrome 的 STUN 恢复直连 | 否 | `src/router.rs` · `Router::webrtc_would_leak`<br>`src/guard.rs` · `is_webrtc_discovery`、`is_browser` |  |
| T-78 | 守护 ChatGPT（指定出口，允许的出口只有某固定节点的 IPv4，配置 `ipv6 = false`），节点服务器同时有 IPv4 和 IPv6；先选“自动”，再点卡片上的“改为仅 IPv4”；另用“检测出口 IP”检测该节点 | 自动时卡片和通知条写“节点以 IPv6 出站”、说明本机地址未泄露，请求被拦截；改为仅 IPv4 后配置写入 `exit-family=ipv4`，检测相符，ChatGPT 正常使用，test-ipv6 一类页面经该节点只看到 IPv4；检测出口 IP 显示实际出口、IPv4、IPv6 三项并标“双栈” | 否 | `src/guard.rs` · `ExitFamily`、`resolve_through`、`dual_stack`、`Guard::measure_families`<br>`src/router.rs` · `Router::open_as`、`REMOTE_V6`<br>`apps/macos/Sources/SluiceApp/EgressGuard.swift` · `DualStackExit`、`Core.forceExitFamily`、`Core.allowExit`<br>`apps/macos/Sources/SluiceApp/NodePicker.swift` · `ExitFinder` |  |
| T-79 | 保持 Wi-Fi 连接，让上游网络不可用或失去认证；反复访问守护服务，再恢复网络；另制造一个不符合允许范围的出口 | 连续两轮失败后显示联网不可用，重复检测不重复提醒；守护页和卡片等待联网，检测失败记录折叠且可查看；真实出口异常仍显示。恢复后重新检测出口，未验证前不放行，pf / 隧道保护不中断 | 是 | `apps/macos/Sources/SluiceApp/NetworkHealth.swift` · `Core.checkNetworkHealth`、`NetworkHealthProbe.check`<br>`apps/macos/Sources/SluiceApp/EgressGuard.swift` · `EgressGuardPresentation.badge`、`Core.networkChangedForGuard`<br>`apps/macos/Sources/SluiceApp/EgressGuardView.swift` · `BlockFeed` |  |
| T-80 | 严格模式和断网保护开启、Sluice 停止时，在配置里打开 MITM 但不指定 `ca-cert`，开启增强模式；再让增强模式因其他原因启动失败（如另一个程序占用 fake IP 地址）；最后关闭增强模式 | 增强模式正常启动并解密（root 内核读到配置所属用户的 CA）；启动失败时断网保护开启并保持，绑定物理网卡的用户进程外网连接被拒绝，通知条显示“增强模式没有运行，断网保护保持开启”；关闭增强模式后断网保护解除 | 是 | `src/resource_cache.rs` · `user_home`、`profile_path`<br>`src/mitm.rs` · `default_dir`<br>`apps/macos/Sources/SluiceApp/EgressGuard.swift` · `KillSwitchPolicy`、`Core.settleKillSwitchAfterSwitch`、`Core.announceHeldKillSwitch`<br>`apps/macos/Sources/SluiceApp/Core+Profiles.swift` · `Core.changeTakeover`<br>`apps/macos/Sources/SluiceApp/Core.swift` · `Core.startPrivileged` |  |
| T-81 | 断网保护开启时：先停止 Sluice，启动另一个使用 198.18.0.0/15 隧道的代理（如 Surge 增强模式）；再开启 Sluice 增强模式；然后结束 Sluice 内核进程 | 第一步受守护和普通用户进程的外网连接都被拒绝，不会经另一个隧道出去；开启后 `pfctl -a com.apple/250.SluiceGuard -sr` 只放行 Sluice 内核持有的那块 utun；内核结束后该放行立即消失 | 是 | `apps/macos/Sources/SluiceHelper/KillSwitch.swift` · `KillSwitch.rules`、`KillSwitch.adopt`、`TunnelOwner.utun`<br>`apps/macos/Sources/SluiceHelper/main.swift` · `CoreRunner.watchTunnel` |  |
| T-82 | Sluice 增强模式运行、断网保护开启：启动 Surge 并开启它的系统代理和增强模式；在“网络”设置里手动打开 PAC；`kill -9` Sluice 应用后重新打开；`kill -9` 内核进程 | 系统代理 1 秒内改回，通知写出 Surge；PAC 被关闭并改回；路由被覆盖时 4 秒内改回或提示“路由比 Sluice 更具体”，期间受守护应用的外网连接被拒绝；应用被结束后代理、路由和断网保护不变，重新打开后直接接管原内核（PID 不变）；内核被结束后按原模式自动重启 | 是 | `apps/macos/Sources/SluiceApp/TakeoverKeeper.swift` · `Core.reclaimSystemProxy`、`RouteTakeoverEvent`<br>`src/sysnet.rs` · `reclaim_routes`<br>`apps/macos/Sources/SluiceHelper/ProxyLease.swift` · `ProxyLease.adopt`、`ProxyLease.coreEnded`<br>`apps/macos/Sources/SluiceHelper/main.swift` · `CoreRunner.adopt`<br>`apps/macos/Sources/SluiceApp/Core.swift` · `Core.adoptHelperCore` |  |
| T-83 | 新建智能配置（中国大陆与其他地区各一份，订阅含香港、美国、日本节点）；把模板发布到测试站点（`SLUICE_TEMPLATE_BASE`）：先发版本号更高、带 `# sluice-template-renames: Telegram=社交` 的模板，再发一份签名有效但版本更低的模板；最后发 `geosite.dat` 后改坏它的签名 | 说明卡显示模板版本和“在线更新”；旧“Telegram”组里选的节点出现在“社交”；ChatGPT 走 AI 且不经香港，Telegram 客户端（按 IP 连接）走社交，YouTube 的 UDP 443 被拒绝后视频正常；低版本模板不被使用、说明卡版本不变；GeoSite 签名坏时日志写明改用公开数据库，分流不变 | 否 | `src/ruleset.rs` · `template`、`template_version`、`template_renames`、`sluice_geosite`<br>`src/router.rs` · `Router::follow_renames`<br>`scripts/check-templates.py` · `VARIANTS`<br>`apps/macos/Sources/SluiceApp/ProfileOverview.swift` · `ProfileOverviewCard` |  |
| T-84 | 打包安装新版（ad-hoc），更新辅助程序；开启严格模式与断网保护后重启电脑，登录前后观察；登录后让 Telegram 随登录启动；另用 `DYLD_INSERT_LIBRARIES=<任意 dylib> /Applications/Sluice.app/Contents/MacOS/Sluice --helper status`；再把 App 换成未带 runtime 的旧版本体后打开 | `launchctl print system/dev.sluice.Sluice.helper` 显示开机即运行，登录前 `pfctl -a com.apple/250.SluiceGuard -sr` 已有规则，Telegram 在 Sluice 打开前连不上外网；注入的库不运行；旧本体连不上辅助程序（日志写明不是带 hardened runtime 的版本），设置里提示更新辅助程序；Sluice 的自动更新（Sparkle）照常，安装退出不提示解除保护，退出到重开期间原有断网保护保持；普通退出默认保留 | 否 | `apps/macos/Helper/dev.sluice.Sluice.helper.plist` · `RunAtLoad`<br>`apps/macos/Sources/SluiceApp/CompatibilityHelper.swift` · `Plan`<br>`apps/macos/Sources/SluiceHelper/CoreValidation.swift` · `hardenedCDHash`<br>`scripts/build-app.sh` · `hardened` |  |
| T-85 | 开启增强模式（同时开着系统代理）：在 Gemini 桌面应用登录 Google 账号；用 `dscacheutil -q host -a name <域名>` 得到它的 fake IP，再 `curl -x http://127.0.0.1:6252 --connect-to <域名>:443:<fake IP>:443 https://<域名>/`（curl 对代理发 `CONNECT <fake IP>:443`，握手里仍是域名）；重启内核后重复一次；最后 `curl -x socks5://127.0.0.1:6253 https://198.18.0.250/` | Gemini 登录完成，请求列表里它的连接显示域名而不是 198.18.x.x，有上下行数据；curl 经代理连 fake IP 成功，日志显示域名；内核重启后同一 fake IP 仍可用，“内核实际状态”的虚拟地址表为“跨重启保留”；表里没有的地址立即失败，`GET /v1/status` 的 `fake_ip.stale_refused` 增加，`dial_refused` 保持 0 | 是 | `src/router/destination.rs` · `Router::destination`、`Router::refuse_fake_dial`<br>`src/fakeip.rs` · `Pool`、`install`<br>`src/inbound.rs` · `open_after_name`、`socks5_udp_associate`<br>`src/tun.rs` · `handle_tcp`、`handle_udp` |  |
| T-86 | 自动执行：`scripts/vm/run-t86.sh`（本机虚拟机，见第 2 节）。安装协议 9 的辅助程序，用户自己的配置开启增强模式（开着断网保护）；`ps -o user,group,pid,ppid,command -ax \| grep 'sluice run'`；访问网页、ping 一个外网地址、用 `hping3 --icmp-ts` 发一次 Timestamp 查询；查看“内核实际状态”；再 `sudo kill -9` 内核本体（子进程），之后另做一次 `sudo kill -9` netops；最后正常停止 | 两个进程：`run --as-owner` 为 root，`run --netops-child` 为当前用户、组为 1397506885；网页正常，局域网地址的 DNS 上游可用（降权内核的出站套接字由 netops 建立），断网保护下 Sluice 自己的连接不被拦，当前用户、root（`sudo curl`）和系统账户（`sudo -u nobody curl`）绑定网卡的直连都被拒绝；Timestamp 查询有回应；“权限”为 user，进程识别能看到 root 的系统服务；杀掉内核本体后 netops 恢复 DNS（`scutil --dns` 不再指向 fake IP）和路由并退出，杀掉 netops 后内核本体随即退出；`core.log` 里有 `sluice netops:` 的恢复记录 | 是 | `src/privileged.rs` · `prepare`、`split`（netops 的有效组）、`become_user`、`serve`、`serve_sockets`、`egress_socket`、`Ledger::undo`<br>`src/util.rs` · `egress_socket`<br>`src/sysnet.rs` · `journal`<br>`src/process.rs` · `Query`、`answer`<br>`apps/macos/Sources/SluiceHelper/KillSwitch.swift` · `KillSwitch.rules`、`TunnelOwner.core` |  |
| T-87 | 自动执行：`scripts/vm/run-t86.sh --test ipv6`（本机虚拟机）。手动配置虚拟机网卡的 IPv6，用 `ifconfig` 去掉、加回地址，造出“有路由没地址”“可用”“完全没有”三种网络，开着增强模式依次切换；让地址在 10 秒内出现又消失一次；另用 `ipv6 = false` 的配置在有 IPv6 的网络上开启 | 有路由没地址、完全没有时：IPv6 为“已阻断”，两段是隧道上的阻断路由，隧道只有 `fe80::1`，除回环外没有网卡带链路本地以外的 IPv6 地址，连微信 IPv6 服务器的 TCP 与 UDP 在 200 ms 内得到 `EHOSTUNREACH`；地址出现约 10 秒后改为“经隧道”（两段指向隧道，隧道带 `fdfe:dcba:9876::1`，有限定 en0 的 IPv6 默认路由）；地址消失后 6 秒内恢复阻断并删去这些；短暂出现的地址不改变状态；`ipv6 = false` 时有 IPv6 也阻断；切换过程中连续采样两个 IPv6 半区，始终指向隧道；成功后不留临时 `/2` 阻断，停止后不留 IPv6 路由；netops 没有拒绝命令 | 是 | `src/ipv6net.rs` · `usable`、`Tracker`<br>`src/sysnet.rs` · `Ipv6Routes`、`reconcile_ipv6`<br>`src/privileged.rs` · `check`<br>`scripts/vm/ipv6.sh` |  |
| T-88 | 隔离内核的 HTTPS/SVCB、STUN 与回环 SOCKS UDP 夹具；`scripts/vm/run-t86.sh --test privacy`。公网/专用机另核对启用 ECH 的浏览器与 HTTP/3 | ECH 默认关闭；开启后仅经原守护出口查询，保留 ECH、不下发真实地址 hints；失败无物理 DNS 补查，跨域/别名及解密主机安全回退。UDP 三次采样匹配 TCP，错配/旧代次/过期不发送，后续 STUN 不能借 QUIC 流发出；旧配置/未知内核/窄窗口/浅深色可用。VM 抓包无守护域名 DNS 外发，HTTP-only 节点 QUIC 被拒绝；空范围重载后全局只剩 DIRECT，API 拒绝选择范围外节点，撤回配置后恢复 | 是（离线夹具与 VM）；公网浏览器待验 | `src/dns/https.rs`、`src/guard/udp.rs`、`src/router/privacy.rs`、`GuardPrivacyTests`、页面快照 |  |

### JavaScript 脚本

自动测试不依赖回环套接字：`src/script/mod.rs` · `tests`、`phase_two_tests`、`boundary_tests`、`capability_limit_tests` 验证严格参数/引用、首次 `$done`、异常（含未处理 Promise）、超时和内存炸弹后恢复、Realm 隔离、存储的作用域/持久化/1 MiB 单键与 16 MiB 总上限、64 个定时器/20 个 HTTP 回调、200 并发/满队列、取消执行、cron 固定时钟及通知防递归。`tests/fixtures/scripts/` 是本仓库原创的客户端检测、嵌套回调/Promise、JSON 改写、存储、DNS 与通知样例。

`src/mitm_script.rs` · `tests`、`integration_tests` 使用内存正文和 `tokio::io::duplex` 验证 URL/头/正文顺序、模拟响应、gzip、超限原样继续、二进制/多值头、非法返回不产生部分修改、内部请求跳过及 abort 关闭连接并保留记录。`src/script/http_client.rs` · `tests::script_http_client_routes_internal_callbacks_and_validates_policies_without_sockets` 验证真实 HTTP/1.1 回调、JSON POST、策略组、Cookie、原域名与 no-resolve 分流、内部标记和本地/无效策略拒绝；`cookie_tests` 验证 Cookie 的主机/路径/Secure/到期限制。只有出站流替换成内存流，没有访问本机 HTTP 服务。

`src/dns.rs` · `script_tests::script_dns_addresses_cache_only_with_ttl_and_internal_queries_bypass` 验证 DNS 线包、显式 TTL 缓存、无 TTL 不缓存及引导/节点/内部排除条件；返回地址、上游与 `{}` 的类型和排他性另由 `src/script/mod.rs` · `phase_two_tests::script_dns_answers_are_exclusive_and_typed_and_cron_uses_fixed_clock` 验证。`src/api.rs` · `script_tests::script_api_lists_runs_and_disables_cron_over_a_duplex_stream` 验证列表、缓冲通知、POST 鉴权、手动执行、开关及 404/409。模块前置顺序、路径重定位与远程本地文件拒绝见 `src/module.rs` · `script_tests`；Surge 风格脚本/Host/SCRIPT 与路径、generic/webview 拒绝见 `src/profile_import.rs` · `script_tests`。

应用的 `ScriptTests` 验证保留引用参数的配置编辑、状态与 HTTP 执行记录解码、旧内核兼容、通知 SSE/缓冲去重、只允许用户点击打开 Web 链接，以及命令面板的 cron 状态筛选；相关 `ModuleConfigTests`、`CommandPaletteTests`、`HTTPExchangeTests` 一起运行。不申请系统通知权限、不运行应用、不写用户 Library。

复现：`cargo test --lib -- script --skip reload:: --skip api::tests::subscriptions_endpoint`（本机已知回环测试见 development）；另跑 `cargo test --lib config::tests`、`rule::tests`、`module::tests` 和 clippy。Swift：`swift build`、`swift test --filter 'ScriptTests|CommandPaletteTests|ModuleConfigTests|HTTPExchangeTests'`。NE 只编译/链接：先按 macOS 14 的 C/Rust deployment target 构建 staticlib，再用 `SLUICE_BUILD_EXTENSION=1 SLUICE_CORE_LIB_DIR=<target/release 的绝对路径> swift build --product SluiceTunnel`；外部静态库变化时须让 Tunnel 源码重新编译以触发链接。

以下运行边界仍须在满足本节网络前提的真机上验证，自动测试和链接成功不代表已经执行：

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| S-01 | Helper 和 NE 后端分别启用二十个脚本，覆盖六种触发，并连续制造超时/内存超限 | 内核不崩溃，后续脚本正常；记录实际常驻内存和 NE 系统限制，无异常退出 | 是 | `src/script/mod.rs` · `ScriptHost::new`、`run` |  |
| S-02 | 保持独立内核运行，退出应用后产生通知，再重新连接应用；断开/恢复事件流 | 最近五十条按 ID 去重补发；通知条和系统通知正常，未授权时仍在通知条可见，用户点击才打开 Web 链接 | 否 | `src/script/events.rs` · `notifications`；`apps/macos/Sources/SluiceApp/Scripts.swift` · `Core.receiveScriptNotification`、`ScriptNotificationPresenter` |  |
| S-03 | cron 临近触发时睡眠，错过多次后唤醒；再切换配置 | 错过的触发不补跑；下一次正常运行；旧配置的 cron 不再触发，network-changed/profile-reloaded 正确 | 否 | `src/script/events.rs` · `ScriptHost::start_cron`；`src/router.rs` · `set_network_environment`；`src/reload.rs` · `Reloader::install` |  |
| S-04 | 更新远程脚本并等更新周期；再模拟下载失败 | 成功后显示新 BLAKE3 和更新事件；下载失败使用可用缓存或只让脚本报错，不中断配置 | 是 | `src/script/mod.rs` · `load`；`src/reload.rs` · `Reloader::install` |  |
| S-05 | 在窄窗口和中英文下打开“高级配置”窗口的脚本页、开关脚本、运行 cron、查看 HTTP 脚本详情 | 控件不拥挤，开关失败回退，按钮原位显示进度，错误/耗时/notes 可见；模块开关的运行期范围明确 | 否 | `apps/macos/Sources/SluiceApp/ScriptsView.swift` · `ScriptsView`<br>`apps/macos/Sources/SluiceApp/HTTPExchange.swift` · `ScriptExecutionDetails` |  |

## 4. 验证边界

以下内容尚未验证，不能从本地测试推断：

- Codex 账号扩展的正式下载源部署、真实 OAuth、钥匙串授权、真实账号用量，以及跨账号重启桌面后的实际登录与原会话续接。保留文件的离线测试不能证明原对话在另一个账号下可继续，也不能证明云端历史可用。

- Network Extension 的签名激活、真实 VPN 路由、与其他 VPN 共存，以及睡眠和唤醒后的行为。
- 出口守护的断网保护（pf 规则与 `user` 匹配）尚未在真实机器上验证，Network Extension 的 `includeAllNetworks` 同样依赖签名激活；本地测试只覆盖规则文本、配置解析、出口判定和路由选择。
- 与 Cloudflare 真实设备账号的 MASQUE 互通；通用 CONNECT-IP / mTLS 测试不能证明某个厂商账户服务兼容。旧版 Snell v1/v2/v3 的官方历史安装包未取得，使用独立 Mihomo 服务端验证，不标为官方二进制验证。
- QUIC v2 的原生终结和 ECH 隐藏的 SNI；MITM 不会绕过 ECH。
- 与其他代理客户端的同机速度、稳定性和功耗对比。
- 合成性能测试（20,000 个选项、10,002 条规则、2,000 行日志）只说明索引和复用正确，不代表应用帧率或端到端性能。

## 5. 开发机：测试命令、约束、环境的坑与代码审查

### 测试命令

- 提交前跑与改动相关的测试，常用命令见 `AGENTS.md`“构建与测试”。性能对比 `python3 -I scripts/perf-check.py`（基线在 `scripts/perf-baseline.json`），长时间运行 `cargo bench --bench soak -- --minutes <分钟>`（只用 127.0.0.1；跑长的时候把 `soak` 二进制复制到临时目录单独运行，避免占住 Cargo 的构建锁）。
- 导入与节点库相关的内核测试：`cargo test --lib -- profile_import subscription:: yaml_nodes rule:: config:: dns::tests mrs:: geosite ruleset::tests::templ reload::tests::a_renamed hysteria salamander tuic`；应用 `swift test --filter 'NodeLibrary|NodeScope|SubscriptionSkipped|PolicyGroupNote'`。
- 用真实内核的应用测试（`NodeLibraryCoreTests` 等）找 `SLUICE_CORE` 或 `target/release/sluice`，都没有时跳过：在 `apps/macos` 里 `SLUICE_CORE=$PWD/../../target/debug/sluice swift test --filter NodeLibrary`（内核先 `cargo build`）。
- mihomo 节点对照：`brew install mihomo`，`python3 -I scripts/ci/fetch_compat_corpus.py scripts/ci/node-compat-corpus.json <目录>`，再 `python3 -I scripts/ci/node_compat.py <目录> <工作目录> --baseline scripts/ci/node-compat-baseline.json`（退出码 1 表示有新差异，整批约 3 秒）。结果与基线的说明见 `docs/test-matrix.md`。
- 真实 GeoSite 路由抽查：`sluice smart-profile` 生成配置后用 `sluice route <配置> <主机>`。
- 截图：原图、窄窗口与状态导出命令统一见 `test-matrix.md` 的“截图对照”；先固定渲染条件、保留旧图、看原始 2x 图，再决定是否更新本机基准。悬停看 `sheet-interaction-states`。
- 只在本机、被忽略的测试数据：截图基准图 `apps/macos/Tests/SluiceAppTests/Snapshots/`（`SnapshotBaseline` 比较用）、模糊测试语料 `fuzz/corpus/`（`scripts/fuzz.sh` 用）。
- E2E 启动：`GITHUB_ACTIONS=true SLUICE_E2E=1 SluiceApp -SluiceE2EAPI … -SluiceE2EConfig … -SluiceE2EPane …`，偏好设置和配置目录都是独立的。

### 本机约束（用户 2026-11-25 要求）

这台机器是用户日常使用的电脑，正在运行已安装的 Sluice（Helper 运行的内核）和其他代理软件。

- 不要在本机开启系统代理或增强模式，不要启动、停止或接管内核，不要安装或更新 Helper。真实的系统代理、增强模式、TUN 和 Helper 测试只在没有其他代理软件的机器上做（见 `docs/test-matrix.md`）。
- 开发版（截图、测 CPU）可以启动，前提是不改动本机网络：启动前核对 `-SluiceE2EPane` 是 `E2ELaunch.destinations` 里的名称（例如出口守护是 `guard`，不是 `egressGuard`）。名称不对时开发版按普通实例启动，与已安装的应用共用 Helper，会停掉用户正在用的内核。
- 只看性能时，可以对用户已在运行的进程做只读采样（`sample <pid>`、`top -pid`）。
- 不为验收切断当前工作的网络；联网状态与守护提示的验收在专用测试网络按 T-79 做。
- 本机的 macOS 虚拟机可以用（用户 2026-11-28 同意）：真实的 Helper、增强模式、断网保护测试在 `scripts/vm/` 的 Tart 虚拟机里做，改动只在虚拟机里。见 `docs/test-matrix.md` 第 2 节。

### 本机环境的坑

- 旧版 Helper 的 pf 断网保护用默认 SYN-only 有状态规则放行本地地址，回环监听器的 SYN-ACK 可能落入用户进程拒绝规则，表现为本机回环超时；`lo0` 无状态放行后恢复。不要把所有回环超时都归因于其他代理；其他 TUN 仍可能影响 DNS（198.18.x.x 也可能是 Sluice 自己的 fake IP）。
- 测试和 `swift build` 共用 `target` 目录时，不要在另一个 worktree 里用同一个 `CARGO_TARGET_DIR` 编译：会让当前目录的测试二进制变成旧代码编出来的，需要 `touch src/lib.rs` 再编。
- 截不到开发版窗口：终端没有屏幕录制权限，桌面控制只认已安装的 Sluice。要截图，需要给终端开屏幕录制权限，或在用户要求时打包。
- 本机任何程序进入命名沙盒都被 SIGKILL，脚本子进程的沙盒只能在别的机器上确认。
- zsh 里不要用 `path` 作变量名，它会覆盖 PATH。
- 系统自带的 Python 3.9 读不了含很长中文行的脚本源码（报 `Non-UTF-8 code`）：改文档时把中文正文放在单独的数据文件里读入，或用 `python3 -X utf8` 跑只含短行的脚本。
- `target/` 会涨得很大（debug 缓存曾到 175 GB）。清理前确认没有构建或测试在跑（包括其他会话）。

### 代码审查

- 2026-11-21–25 用 codex CLI 按 `.codex-brief/review/shards.txt` 把源码分 28 片做了全量只读审查，发现都已核实处理；脚本与报告在 `.codex-brief/`（被 `.gitignore` 忽略，只在本机）。未修的发现以 `.codex-brief/review/deferred.md` 为准，只剩需要真机或真实服务端验证的条目。
- **CLI 历史标记**：`review/last-reviewed` 仍是 `3ab1c6b`，不能当作本轮进度。2026-11-27 先人工审了 `3ab1c6b..53b7b8d` 的高风险部分；后续批次见开发记录。本轮补查剩余业务与任务路径，具体范围见 `dev-log.md`；未运行旧 CLI 分片，也没有伪造其完成标记。
- **codex CLI**：ChatGPT.app 自带一份（`/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex`，2026-11-27 为 0.171），`run.sh`、`diff.sh` 先找 PATH 里的 `codex`，没有就用它。`diff.sh` 按 `JOBS`（默认 4）并行跑分片。2026-11-27 对 `3ab1c6b` 以来的改动分出 33 片，33 片同时启动后很快用完账号额度，只审完 D16、D28、D33（无发现）；用户决定先不跑，太费额度。以后继续：`JOBS=2 zsh .codex-brief/review/diff.sh 3ab1c6b`（已完成的分片会跳过）。
- 方法不变：按约 4 千行分块，界面、展示、CI 脚本、网站、打包看正确性，内核、服务端、Helper、Tunnel、菜单 IPC 还要看安全边界；每条发现读代码核实后再改，改完跑相关测试，并和审查开始前的提交对比失败清单。
