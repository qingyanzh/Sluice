# 代码地图与模块约定

每个模块在哪、怎么分工、改它时必须遵守的约定和禁忌。本页定位源码，不提供一套重复的产品行为或界面规格；长期事实归属见 `architecture.md`，使用方法见 `user-guide.md`，界面标准见 `design-system.md`。改某个模块前读它在这里的那一段，再读 `design-notes.md` 里相关的设计。代码结构或约定变了，改这里（`README.md` 第 3 节）。源码引用写“文件 · 符号”，不写行号。

<!-- toc -->
- [1. 仓库结构](#1-仓库结构)
- [2. 内核（`src/`）](#2-内核src)
- [3. macOS 应用（`apps/macos/Sources/SluiceApp/`）](#3-macos-应用appsmacossourcessluiceapp)
- [4. 已知限制](#4-已知限制)
<!-- /toc -->

## 1. 仓库结构

| 路径 | 内容 |
| --- | --- |
| `src/` | Rust 内核（crate `sluice`）：入站、各出站协议、规则与路由、DNS、TUN、MITM、订阅、控制 API。各模块的约定见第 2 节。 |
| `apps/macos/` | SwiftUI 应用（Swift Package）。`SluiceApp` 是界面，`SluiceHelper` 是特权辅助程序（系统代理、root 内核），`SluiceTunnel` 是 Network Extension，`SluiceHelperShared` 是两者共用的 XPC 协议。 |
| `server/` | 独立 Rust 项目：账户服务 `sluice-account` 与网关 `sluice-gateway`（许可证、订单、管理后台）。不参与内核构建。`entitlement.rs` 保存只追加的授权流水与重放，`licenses` 是事务内更新的投影；旧订单不能可靠重建时标 `manual_review`，不能自动退款。 |
| `website/` | 官网，纯 HTML/CSS/JS，无构建步骤。API 约定见 `website/AUTH.md`。后台逻辑在 `assets/admin.js`，仅 `admin.html` 加载；通过 `window.SluiceSite` 复用站点工具。后台样式独立在 `assets/admin.css`，不加载 `site.css`；不要再往 `site.js` / `site.css` 加后台页面逻辑或规则。 |
| `deploy/` | 服务器部署（Docker、Caddy、systemd）与升级手册。 |
| `scripts/` | 打包、发布、本地检查和 CI 脚本（`scripts/ci/`）；界面改动的影响清单、截图比对与提交前门禁在 `scripts/ui/`（流程见 `docs/engineering.md` 第 6 节）。 |
| `vendor/h3/`、`vendor/h3-quinn/`、`vendor/ipstack/`、`vendor/quinn-proto/` | 打过补丁的 h3 与 h3-quinn（`finish` 等对端确认上传）、ipstack（先连上游再回 SYN-ACK，丢弃即 RST，UDP 可回 ICMP 不可达）、quinn-proto（H1独立DATAGRAM广告上限，保留大接收队列；其他协议默认不变），补丁说明见各自的 `SLUICE-PATCH.md`。 |
| `resources/` | 内置 GeoIP 数据库与 Sparkle 公钥，来源和校验值见 `resources/README.md`。 |
| `docs/` | 全部文档；地图与维护规则见 `docs/README.md`。 |

## 2. 内核（`src/`）

### 2.1 入口与配置

- `main.rs` 是命令行入口，`api.rs` 顶部注释列出全部 API 端点，`config.rs` 是配置解析的唯一依据。
- 诊断 `diag::bundle_servers` 同时读取配置、节点库和已缓存订阅，缓存目录与异步载入共用 `resource_cache::directory_for_profile` 的所有者判定；配置里写的用户路径（MITM CA 等）用 `resource_cache::user_home` / `profile_path` 按配置所属用户和配置文件夹解析，不读 `HOME` 或工作目录（Helper 的 root 内核没有 `HOME`）。

### 2.2 路由

- `router.rs` 的实现分在 `src/router/`（`relay` 链路、`rules` 规则匹配、`guard` 守护、`health` 测速与健康检查及两组测试）；规则匹配先查 `rule_index`（`DOMAIN`/`DOMAIN-SUFFIX`/`IP-CIDR` 的首个命中），再按序检查其前的其他规则，改匹配语义时同步 `RuleIndex` 并在 `the_rule_index_picks_the_same_rule_as_checking_in_order` 加用例。

### 2.3 网络事实

- 出口网络（接口、路由器、SSID、地址）由 `policy::NetworkEnvironment::capture` / `physical_network` 经 `sysconfig`（SystemConfiguration 动态存储与 `getifaddrs`，进程内读取）得到，读不到返回未知、保留上次读数，不要改回启动 `scutil`/`ifconfig` 或把空结果当成没有网络。
- `capability` 记录各能力的实际状态（`/v1/status`、`capabilities.json`）。
- 后台联网是否就绪只由 `netstate` 判定（离线/已连接/已联网、代次、暗唤醒，`/v1/status` 的 `connectivity`）：后台联网工作（订阅、规则集、数据库、测速、守护出口检测）先 `netstate::wait_ready`，失败经 `netstate::Attempt` 判断是不是网络造成的（是就不算资源失败），应用侧的后台请求经 `NetworkGate`；不要再按自己的计时器联网。
- 网络有没有可用的 IPv6 只由 `ipv6net` 判定（有 IPv6 路由器，且网卡有链路本地以外的地址；`Tracker` 让失去立即生效、获得稳定 10 秒才生效）：增强模式的 IPv6 由 `sysnet::Ipv6Routes` 跟随它原地切换（接管 / 阻断 / 不动，`reconcile_ipv6` 每轮核对），系统扩展经 `sluice_ipv6_reach` 决定隧道的 IPv6 设置；不要再凭 IPv6 默认路由判断，`ipv6net::tests::the_ipv6_answer_has_one_source` 会报出。

### 2.4 问题提示

- `problem` 是需要告诉用户的问题：在出错处用 `Cause` 标原因代码，`Board` 按分区保存当前问题（重载整体替换），`/v1/problems` 读取；不要让应用从日志或错误文字推断原因。

### 2.5 fake IP

- fake IP 只有一张表 `fakeip::Pool`（增强模式运行时 `fakeip::install`，跨重启保存在配置所属用户缓存的 `fake-ip.tsv`），客户端给出的目标一律经 `Router::destination`（`src/router/destination.rs`）还原：隧道、HTTP/SOCKS5（含 UDP）、ICMP、系统扩展都走它，`decide_with`/`dispatch_with`/`route_udp_decision_with` 也再走一遍，`Router::refuse_fake_dial` 拒绝任何发往 fake IP 的连接；新增入口不要自己转换 fake IP，先调 `destination`（表里没有时用 `needs_name` 判断要先读名字）。

### 2.6 改动系统与降权

- 改动系统的命令（路由、DNS、转发、utun 地址）都经 `sysnet::sh` → `privileged`：root 时直接执行，内核连着 netops 时交给它按 `privileged::check` 白名单执行；新增这类命令要同时放进白名单和它的测试。
- Helper 以 `run --as-owner` 启动内核，`privileged::prepare` 在 `main` 一开始把进程拆成 root 的 netops 和降为配置所属用户的内核本体（有效组 `privileged::CORE_GID`，断网保护按它放行；netops 起内核后也把自己的有效组设为它（仍是 root），配置文件属于 root 而不拆分时，单进程的 root 内核同样设为这个组（Helper 的 `TunnelOwner.core` 按进程的有效组认出），它代建的出站套接字因此带这个组——macOS 按进程而不是线程记录套接字的身份）；DNS 恢复记录（`sysnet::journal`）、其他进程的套接字（`process::Query`）和 raw ICMP 也经 netops，netops 记下未撤销的路由与转发，内核没恢复就退出时由它恢复。
- 只有 root 能做的新操作加成 `privileged::Op`，不要在内核里判断 `is_root` 后自己做。
- 内核的出站 TCP/UDP 套接字一律经 `util::egress_socket` 建立，降权时由 netops 描述符 5 的通道（`privileged::egress_socket`）给出：开着隧道时，macOS 的“本地网络”隐私会拒绝普通用户进程自己建的套接字连接局域网。
- 新增出站连接用 `connect_tcp`/`udp_socket`，不要直接 `TcpSocket::new`/`UdpSocket::bind`。

### 2.7 订阅、节点与外部程序

- 订阅节点以 mihomo 为参照：YAML 节点经 `yaml_nodes::import`，按 `resources/mihomo-node-options.json`（`scripts/ci/mihomo_options.py` 从 mihomo 源码生成，每周 `--check`）判断——mihomo 不读的键忽略并上报，mihomo 读而 Sluice 不支持的让节点“暂不支持”；分享链接由 `Query` 记录读过的参数，没读的上报；不要再加悄悄去参数的兜底。
- 外部程序节点（`external`，`src/external.rs`）：内核按需启动用户写的程序、经它在 127.0.0.1 的 SOCKS5 端口转发（`Upstream::with_program`），`reload` 时 `external::retain` 结束不再使用的程序，`main` 退出时 `stop_all`；只在严格解析（本地配置、节点库）里接受，订阅（宽松解析）和模块不能带入，不要放宽。
- 子进程要解除内核主线程屏蔽的终止信号（`pre_exec`），否则结束不了。
- 程序自己的连接按可执行文件（`Router::external_programs`）判为直连（规则名 `EXTERNAL-PROGRAM`），否则增强模式下会绕回它自己；清理只在新配置生效后（`Reloader::install`）做，构建失败或被拒绝时不动旧配置的程序。
- `udp::DatagramFragments` 为 Hysteria v1/v2 共用的有界分片重组，限制条目、字节与存活时间，调用前先检查会话仍有效。

### 2.8 控制 API 与脚本

- 控制 API 除 `GET`/`HEAD /v1/status`（未带令牌时只报就绪）外全部要令牌，新增接口不要开例外，调用它的脚本和测试都要带令牌。
- 脚本经 `script::worker` 的 `Bridge` 访问内核：`sluice run` 调 `enable_process_host` 后脚本在 `sluice script-worker` 子进程（降权、纯计算沙盒）里跑，调用经管道由 `LocalBridge` 回答；NE 或子进程起不来时在进程内执行。
- 新增给脚本的能力要加在 `Bridge` 上，不要在 `run` 里直接用 router 或 store。

### 2.9 通用约定：锁与描述符

- 内核的锁一律用 `parking_lot`（`clippy.toml` 禁止 std `Mutex`/`RwLock`/`Condvar`：std 锁被一次 panic 毒化后，此后每次加锁都会失败）。
- worker 启动先关掉继承来的全部描述符（`close_inherited`），内核自己打开的敏感描述符（utun 见 `tun::close_on_exec`）也要设 `FD_CLOEXEC`。

### 2.10 隐私与协议兼容

- 隐私与协议兼容：`src/router/privacy.rs` 是 UDP 静态能力、守护发送和远端加密 DNS 的所有者；TUN（含 NE）与 SOCKS UDP 业务一律走 `open_udp_decided`，裸 `open_udp` 仅供协议、relay 和内部探测。
  `src/guard/udp.rs` 独立验证 UDP 出口，后台提前续验，未过期业务不等待续验锁；relay 选择改变必须撤销其旧检测与 DNS 缓存。
  `src/dns/https.rs` 仅在 `ech=true` 时经已验证出口重建 HTTPS 记录，保留 fake IP 域名归属，移除地址 hints/未知语义参数，不能安全处理的别名/跨域/解密主机回退空记录；缓存受网络代次和睡眠时间约束。
  应用 `GuardPrivacy.swift` 只解码状态与展示，不再自建协议判断。
  配置范围只有缺省才是全部，空 `[Node Scope]` 必须保留；`subscription::AllNodes` 解析一次并写入 `scoped_node_options`，全局候选与 `use=*` 共用它，不能再直接枚举整个节点库。

### 2.11 网络任务与 UDP

- 网络自检只收所有者证据：sysnet 比较自有路由（接口及 BLACKHOLE/REJECT）、SystemGuard 的 DNS 与 ForwardingGuard 的转发值；`capability::record_check` 提供鉴权状态和诊断，不再造策略判断。
  先 add 再 change，避免精确路由丢失时修改 fallback；停止先撤当前会话审计令牌。
  规则集后台刷新必须经 Router.Maintenance 运行，连接保留旧资源也不能让旧任务继续发布。
  Helper 断网保护意图文件不代表 pf 生效，串行检查 Enabled/规则/local 表/父挂载；pfctl 走 BoundedTool 限时读写；显式解除必须送达 Helper，即使当时 enforcement=false。
- 网络任务审查门禁：`scripts/ci/network_inventory.py` 对生产异步/定时/网络/系统操作登记归属与闭包指纹；变更须先复核生命周期再更新 `resources/network-audit.json`。它是审查索引，不能冒充全部安全证明。Linux 实验室见 `docs/test-matrix.md`，默认只生成计划，只有显式 apply 且两端标记匹配才改专用测试网络。
- 后台任务归属盘点见 `docs/architecture.md` 7.3。脚本事件与脚本发起的异步测速归 Router.Maintenance，连接内钩子随请求；新增 detached 工作须把取消传到实际入口，并在 await 后复核取消/许可/代次。外部程序清理不能先回收 leader 再向旧组号发信号；限时 TERM/KILL 与回收不得占全局管理锁。
- SOCKS UDP回复任务归控制关联的JoinSet，关联结束即取消，清理轮回收完成句柄；flow同处持完整关联键与最后成功上行时间，关联条目Drop取消对应回复任务，无活跃引用且双向空闲才回收，持续下行不能被flow上行期限切断；最后引用显式关闭仍须退休，共享全锥有其他活跃引用须保留，关联map硬限4096。SS/SS2022/SSR UDP的客户端关闭监听包住整个worker，包含已进入分支的队列等待；只在顶层select监听关闭不能取消分支内部await。
- UDP 守护许可只由 `guard::udp::DatagramPermit` 持有：异步解析/建关联后复核证据，每包先 reserve，再在 `with_datagram_permit` 的代次锁内同步移交通道；不得检查后再 await send。包准备须监听客户端关闭，SOCKS 关联键含守护身份，不能跨守护/旧网络复用。已移交 transport/OS 的数据不能追溯撤回；STUN 采样不代表所有业务目标的出口证明。


- 网络事实统一：NE 的物理 DNS 经 `sluice_physical_dns`，恢复决定经 `sluice_network_changed`，生命周期首尾调 `sluice_network_reset`；不要新增 NE 动态存储或网卡前缀副本。应用运行时读 connectivity 事件与 netstate 代次，NWPath 仅为启动/旧内核后备；主服务经 `primary_service`，API 不可用时才读 SystemProxy 后备。手动 DNS 在 Setup，DHCP DNS 在 State，由 policy 共用读取；自身 fake DNS 不能成为上游。

## 3. macOS 应用（`apps/macos/Sources/SluiceApp/`）

### 3.1 状态核心、接管与联网

- `Core` 分在四个文件：`Core.swift`（状态、生命周期、操作、输出解析）、`Core+Profiles.swift`（配置文件、编辑与订阅）、`Core+SystemProxy.swift`（系统代理与增强模式接管）、`CoreModels.swift`（日志、连接、配置摘要等数据类型）。写系统代理的路径都经 `Core.takeoverSystem`，测试设 `takeoverSystemOverride` 就不会碰真实 Helper。
- `Core.swift`：应用状态核心（`Core` 类），负责内核进程、Helper、系统代理与增强模式接管、配置切换。
  接管流程的状态机在 `TakeoverTransition.swift`。
  被其他程序抢占时的夺回在 `TakeoverKeeper.swift`：`SystemProxyWatch` 监听全局代理变化，`Core.proxyClaimed` 为真时立即改回（`ProxyReclaimPacer` 只限每秒一次，不留等待空档；PAC 与自动发现也算被占用）；内核的 `takeover` 事件（`sysnet::reclaim_routes`）报告被覆盖的隧道路由。
  应用崩溃时 Helper 保留内核与为它保留的系统代理（`ProxyLease.kept`），重新打开的应用经 `Core.adoptHelperCore` / XPC `adopt` 接管，不要再改回“应用退出就停内核”。
  网络变化时 `networkEnvironmentChanged` 先问内核 `POST /v1/network/refresh`（`sysnet::refresh_pinned`）：同一网卡只改路由不重启，换了网卡才重启增强模式。
  最近请求由 `Core.mergedConnections` 与内核快照合并（应用保留 2000 条，跨内核重启不清空；列表按 ID 有序，刷新时按二分查找原地更新）。
  策略组与模式靠事件：内核在手动选择、自动选择、测速结果、出站模式或全局出口变化时发 `policies` 事件（`live::policies_changed`，250 ms 内合并为一个），应用收到后读取；事件流连着时 `Core.poll` 每 5 秒一轮（断开立即恢复每秒一轮），改变这些状态的新代码要调 `policies_changed`。
  子进程 stdout 按原始字节交给 `CoreLogLines`，完整行才解码 UTF-8；出口地区批量检查绑定配置路径与监控代次，过期结果不写回。
  `Core` 是 `@Observable`：视图用 `@Environment(Core.self)` 取得它，只在 body 读到的属性变化时重绘；视图以外要跟随 Core 的变化用 `ObservationWatch`（`ObservationWatch.swift`），不要再用 Combine；Core 从 UserDefaults 读出的值在 getter 里调 `access(keyPath:)`、写入时包在 `withMutation(keyPath:)` 里，否则界面不会刷新。
  不在应用包里运行时（`swift run`、测试）内核由 `Core.developmentCore` 决定：`SLUICE_CORE`，否则取 `target/release` 与 `target/debug` 中较新的一个；测试要用真实内核时调它，不要自己拼路径。
  日志、连接和流量等高频数据放在 `Core.live`（`LiveFeed`）；页面读取这些数据时，要把 `body` 包在 `LiveScope(core.live) { … }` 里，否则不会随数据刷新。
- `NetworkHealth.swift`：物理连接与实际联网状态分开，运行时经实际 HTTP 监听器做限时 HTTPS 探测，连续失败后集中提示，恢复后复检守护出口。检测绑定配置、控制和网络代次，休眠暂停；只折叠检测失败的重复展示，不改守护、路由和断网保护。隔离测试和附着模式不自动联网。
- `../SluiceHelperShared/NetworkSettingsUpdate.swift` 是系统扩展异步设置的确认状态：只在成功回调后提交，串行应用，停止后旧回调失效；扩展每两秒重试失败设置。`Core.networkExtensionIncludesAll` 经 `KillSwitchPolicy` 决定：IPv6 防绕行开启时也启用全网接管，不依赖是否存在守护。
- `API.swift` / `LiveAPI.swift`：控制 API 客户端与 SSE 事件流。
  `License.swift` 是许可证校验（零台数不可用；同步绑定请求代次与当前凭据，凭据、偏好和 HTTP 可注入隔离测试），`Updater.swift` 是 Sparkle 更新，安装委托与已下载安装动作标记升级退出，`KillSwitchPolicy.keepOnQuit` 保留已有断网保护；发布后立即得知靠 `ReleaseHint.swift`：网关（`server/src/gateway.rs` 的 `announce_release`）在每个 `/api` 响应带 `X-Sluice-Latest-Build`，`URLSession.sluiceServers` 的代理读它并触发后台检查。
  访问自家服务器的请求要用这个会话。

### 3.2 窗口、页面与导航

- `Views.swift`：`Pane` 侧栏枚举、`Sidebar`、`MainView`。
  `MainView.keptAlive`（活动、请求）打开后常驻、切换时只显示或隐藏，其余页面每次重建；隐藏的页面 `pageActive` 为假，`LiveScope` 暂停实时刷新，需要随页面显隐开关的工作用 `onPageVisibility`，不要用 `onAppear`/`onDisappear`。
  各页面分在 `ActivityView`、`RequestsView`、`PolicyBrowserView`、`Subscriptions`、`NodeBrowser`、`RuleView`、`LogsView`、`DNSView`、`ConfigView`、`RuleSetsView`、`ModuleList`、`ScriptsView`、`RewriteView` 等文件。
  侧栏见 `Pane.sections`：只放日常去处，三组带名称：概览（活动、请求、日志）、代理（策略、节点、规则、出口守护）、扩展（`Pane.extensions`，只在“设置 → 扩展”开了可选扩展时出现，`Pane.isAvailable` / `Pane.available`），不嵌套不折叠；规则集、模块、脚本、重写与解密、DNS、代理服务是 `Pane.advanced`，在 `AdvancedConfigWindow.swift` 的“高级配置”窗口（`Window` id `advanced`，选中页存 `advanced.pane`），`MainView` 收到这些页时改为打开该窗口；“配置”页由顶部的配置切换行进入（打开时该行显示选中，`SidebarSelection` 三个窗口共用）；底部是“高级配置”“面板”“设置”三行；侧栏顶部只有配置切换行（名称下显示运行状态和类型，没有单独的状态行），搜索是工具栏的放大镜按钮（⌘K）。
  DNS 页只放设置，缓存在面板的“DNS 缓存”。
  设计理由见 `docs/design-language.md`“Pages and windows”。
  设置窗口是 `SettingsViews.swift` 的 `SettingsWindow`：与主窗口同样的侧栏行（系统侧栏材质 `SidebarMaterial`）、左上角标题和卡片，左侧可搜索的分类（`SettingsWindowPane`），右侧由 `SettingsSectionContent` 组合原有分区；是 `SluiceApp.swift` 里的普通 `Window`（id `settings`，⌘, 由 `SettingsWindowButton` 打开，打开前用 `SettingsWindowPane.select()` 指定分区），侧栏与主窗口同为 `NavigationSplitView`，不要改回 `Settings` 场景（那种窗口不能调整大小）；只放应用级设置，属于配置的监听端口、局域网共享和网关模式在主窗口的“代理服务”页（`ProxyServicePage.swift`）。
  不要再把设置塞回主窗口的页面。
  功能不同的界面各用一页或一个窗口（`openWindow`），不要用标签挤在一页。
- `Theme.swift`：两种界面风格只由外观决定，没有单独的风格设置：浅色是“清澈”（`InterfaceTheme.minimal`），深色是“墨蓝石板”（`.vivid`，`InterfaceTheme.current` 按应用实际外观判断，`themeRoot()` 应用“设置 → 外观”）。深色的配色是 `DS.dynamic` 的第三个参数；`heroCard`、`ThemedGlyph`、`onHero` 是主卡、图标和卡内控件，规格见 `docs/design-system.md` 6.6；部件目录见 `docs/design-language.md`“Styles”。
- `URLCommand.swift`：`sluice://` 链接（快捷指令、`open`）。`URLCommand.parse` 是纯逻辑，有单元测试；除打开页面外的操作在 `urlControl.allowed` 关闭时逐次询问。`LANDevices.swift`：“代理服务”页的局域网设备，按连接来源地址汇总（`LANDevice.summarize`），设备名和 MAC 在后台查。
- `CommandPalette.swift`：命令面板（⌘K）。`CommandPaletteModel` 是纯逻辑（按当前状态列出命令、按关键词过滤），有单元测试；新增全局操作时在这里加一条命令。
- `DesktopCards.swift`：桌面卡片（出口守护卡片、账号卡片）。`DesktopCards` 按“设置 → 桌面卡片”里各自的开关（`desktopCard.<id>.enabled`）显示或隐藏 `DesktopCardPanel`（桌面图标之上、窗口之下的无边框面板），大小和位置按卡片分别记住；卡片里打开 Sluice 窗口经 `AppWindows`。守护状态的文字和配色来自 `EgressGuardPresentation`，与守护页共用。

### 3.3 配置与节点

- `NewProfileSheet.swift`：新建配置（两张类型卡片 + 名称、规则、使用节点三组行，两种类型行数相同）；`ProfileNodeChoice` / `ProfileNodeScopeSection` 是“使用节点”的模型和行，`NodeScopeSheet` 复用；`FormSection`、`RadioRow`、`CheckRow` 是分组表单部件。
  `ProfileSwitcher.swift` 是侧栏的配置切换行与弹出列表（`ProfileBadge`），`ProfileOverview.swift` 是“配置”页的当前配置说明卡。
  `NodeRegion` 按节点名给出地区旗帜（台湾用文字，避免中国区系统显示方框）。
- `ProfileHistory.swift`：每次保存前把被替换的版本留在 `.history/<配置文件名>/`（`Core.persistConfig`、`ProfileStore.replace` 调 `ProfileHistory.record`，新的写配置路径也要调），“配置”页的“历史版本”窗口显示差异并经 `saveConfig` 恢复。
  `ProfileBundle.swift`：配置包导出与恢复（替换整套，不合并；先 `sluice check --structure` 逐份检查，再备份到 `.backup-<时间>`；收配置、节点库、节点选择和节点库订阅读取的本地文件（`subscription-files/`，恢复时改写节点库地址），不含 CA）。
  `RouteTrace.swift`：请求菜单的“路由追踪…”，读内核 `GET /v1/trace`（`src/router/trace.rs`）。
  `NodeQuality.swift`：从 `Core.nodeLatencies` 的变化按小时记录节点可用率与延迟（`node-quality.json`，14 天），节点详情显示。
- 节点库在 `NodeLibrary.swift`（数据与写入）、`NodeLibraryViews.swift`（表单）；`ProfileStore.swift` 的 `ProfileFileEdits` 在恢复和选择文件改名时预先准备全部字节、复核原文件并在写入失败时撤回，设计见 `docs/design-notes.md`“节点库与配置”。没有新配置时第一份 `Default` 由 `sluice.conf` 复制（`ProfileStore(seed:)`）。
- `NodeBrowser.swift` 的 `NodeSource` / `NodeSourceList`：节点页左侧的来源列表（`nodes.source` 记住选择），选中订阅时右侧嵌入 `SubscriptionsView(only:)`。首页订阅流量只列当前配置的策略组用到的订阅，排版在 `SubscriptionTraffic.swift` 的 `SubscriptionTrafficLayout`（按 1、2、3、更多个订阅分别排版）。

### 3.4 规则、策略组、脚本与模块

- `Scripts.swift` / `ScriptsView.swift`：“规则 → 脚本”的状态模型、配置开关、cron 运行、通知解码/去重与系统通知；内核宿主在 `src/script/`（QuickJS worker、桥接、存储、HTTP 客户端、DNS 返回、事件/cron），HTTP 钩子在 `src/mitm_script.rs`，分流在 `Router::eval`，DNS 接入在 `Resolver::query`。
  `ConnInfo.internal`、脚本任务标记与 DNS 引导/节点解析标记共同防止重入；修改时同步测试内存 origin 和控制 API 双工夹具。
- `RuleSetsView.swift`：“规则集”页（`Pane.ruleSets`），一张表（`RuleSetTable`），数据来自内核 `GET /v1/rulesets`（`Router::rule_set_usage`、`RuleSet::status`/`hits`）。规则编辑器里“规则集”类型的“常用规则集”菜单在 `PublicRuleSets.swift`（公开规则集清单，改清单时同步 `PublicRuleSetsTests`）。
- `ModuleList.swift`：模块（`[Module]`）。`ModuleEntry`/`ModuleConfig` 读写 `[Module]` 行，`ModulesView` 是“模块”页（`Pane.modules`），添加前经 `sluice module-preview` 读取；合并规则在内核 `src/module.rs`，`[Script]` 与其他前置段一起合并，相对资源按模块来源定位，远程模块不能引用本地文件。
- `PolicyFlow.swift`：引用关系窗口（`Window` id `policy-flow`），规则与策略组经 `Core.loadedRulesAndGroups` 同一次载入。`PolicyFlowLayout` 把规则条数记在被选中的方块上（不另画规则列）、策略组按深度分列、出口（直连、拒绝、节点）统一在最后一列且各只一个，多于四个节点的组收成“N 个节点”（节点相同的组共用），`untangle` 按重心法排序以减少交叉；`PolicyFlowCanvas` 用锚点画贝塞尔连线，悬停预览、点按固定上下游。

### 3.5 请求、MITM 与 HTTP 详情

- `RequestActions.swift`：请求的共用部分。`RequestFacts` 统一最近请求、活动连接和面板行的数据；`RequestMenu` 把菜单生成为数据（`RequestMenuEntry`），右键菜单和请求检查器 `RequestInspector` 都从它渲染；`RequestRules` 负责“从请求新建规则”的文本改动。三处请求列表新增操作时只改这里。
- `DashboardRequests.swift`：请求行（`DashboardRequest`）、表格单元格；右侧检查器在 `RequestInspector.swift`（`RequestDecision` 是决定链的纯函数，`RouteChain` 与活动页出口路线共用）。
  主窗口“请求”页（`RequestsView`）和面板窗口共用 `DashboardView.swift` 的 `DashboardRequestsView`（主窗口传入 `mode` 切换最近/活动），改请求界面只改这一处。
  不在应用包里的程序图标由 `AppNames.standInIcon` 选代表应用（`serviceIcons`）。
  进程图标和名称由 `AppNames` 按内核上报的可执行文件路径解析，`AppNames.client` 在解码连接时登记路径；Sluice 自己的请求用 `AppNames.internalClient` 表示。
- `MitmSettings.swift`：面板里的 MITM 设置（`MitmPopover`）。`MitmSettings` 只改写 `[MITM]` 的 `hostname`、`enable`、`http-capture` 三个键，其余行原样保留；`MitmCertificate` 检查 `sluice mitm gen-ca` 生成的证书是否受信任。
- `HTTPExchange.swift`：请求的 HTTP 详情（方法、URL、请求头与响应头）、cURL 导出和重放，数据来自内核 `src/conns.rs` 的 `HttpExchange`（MITM 转发时在 `src/mitm.rs` 记录：头完整保留，正文边转发边抄下开头 32 KB，不缓存）。

### 3.6 出口守护

- `EgressGuard.swift` / `EgressGuardView.swift`：出口守护（侧栏“代理”下的独立页 `Pane.egressGuard`，`EgressGuardPage`）。
  `EgressGuardSettings` 整节重写配置里的 `[Egress Guard]`，`EgressGuardState` 保存内核 `/v1/guard` 的状态和断网保护状态；刷新按 Core 的 `controlGeneration`/配置路径与请求顺序丢弃旧响应，通知去重只保留当前快照，`Core.engageKillSwitchIfWanted` / `releaseKillSwitch` 在 Helper 后端开关 pf 断网保护（`SluiceHelper/KillSwitch.swift`），规则拦住所有账户（含 root 与系统账户）的 TCP/UDP，只放行本地网络、内核组 `coreGroup` 和 Helper 内核自己的 utun（`TunnelOwner` 从内核进程的 utun 控制套接字读出，内核退出即撤销，不按地址放行）；何时开关只由 `KillSwitchPolicy` 决定：只有用户的操作解除，启动失败或切换被撤回时保持（严格模式下还会开启），不要在失败路径里直接调用 `releaseKillSwitch`。
  拦截本身在内核 `src/guard.rs` 和 `Router::guard_watch`（只守护，默认）/ `Router::guard_route`（接管路由）。
- `AppPicker.swift` 是选择应用的停留式窗口（搜索、正在运行与已安装、可多选），规则编辑的 `PROCESS-BUNDLE` 和出口守护都用它；`NodePicker.swift` 是节点目录 `NodeCatalog`、可搜索的节点清单 `NodeChecklist`、获取出口 IP 的 `ExitFinder` 和出口节点选择 `RouteNodePicker`。
  挑选应用和节点都用这些窗口，不用多层子菜单。
  出口守护的“接管路由”只有一个“出口”列表：已有策略组，或“自定义节点组”（保存时写成策略组，默认名「服务名-出口」，可改名）。
  预设不分类：常用的（`EgressGuardPreset.commonIDs`）直接列出，其余收在“更多服务”里；共享清单存在服务器数据库（`server/src/guard.rs`，`/api/v1/guard/presets`、`/api/v1/guard/reports`，启动时合并 `website/guard/presets.json`）。
  `GuardPresetFeed` 每 10 分钟带 ETag 读取（失败时读静态 `/guard/presets.json`），内容有应用、域名、伴随地址（`companions`，只对刚用过该服务的程序守护，内核 `GuardDef::companions`）、地址段（`ips`）、开发者 Team ID（`teams`，只用于全部产品都属于该服务的厂商）、厂商包标识符前缀和废弃项，守护随之增删；`GuardAppScan` 每 6 小时按厂商前缀查找未守护的应用并加入，`GuardReporter` 把发现提交给服务器，`GuardUsageReporter` 每天上报启用的预设与是否接管路由（`/api/v1/guard/usage`，`guard.shareUsage` 关闭即停，服务端 `guard_usage` 表保留 30 天，后台“守护主机审核”页显示安装数）。
  没被列出却访问了守护域名的程序是“疑似应用”（内核 `Guard::suspect`，`/v1/guard` 的 `suspects`）：临时守护它的全部连接，`EgressGuardState.receive` 发通知，`Core.confirmSuspect` / `dismissSuspect` 加入或忽略。
  最后两层是复核与兜底（`Router::spawn_health_checks` 每 4 秒）：`Guard::audit` 用独立的 `expected_guard` 重新判断 Sluice 转发的每条连接（`ConnMeta::guard` 记录实际由哪个守护转发），不合规的断开并记入 `monitor.violations`；`Guard::sweep` 用 `process::flows` 检查本机所有已连接套接字，不在 Sluice 连接列表里的外网连接算绕过，守护相关的进 `monitor.leaks`，严格模式下 `Core.lockDown` 自动开启增强模式和断网保护。
  内核在系统扩展沙盒里看不到其他进程时，应用的 `GuardFlowFeed`（`SocketFlows` 读 libproc）把套接字发到 `/v1/guard/flows`。
  改动守护判断时，`expected_guard` 要同步，并在 `the_audit_and_the_routing_decision_agree` 测试里加上新情况，否则复核会断开正常连接。
  疑似应用要在 10 分钟内反复访问（`SUSPECT_CONTACTS`、`SUSPECT_SPREAD`）才成立，只访问一次只按域名守护。
  改内置预设时同步更新 `website/guard/presets.json`。

### 3.7 账号扩展

- 自动 Claude 恢复任务统一由 `ClaudeRestoreWork` 持有并随扩展开关退休；下层 detached 取消须传递到实际副作用入口。Token 账本保留事件首次证据（原用量行摘要标识，不能用 Codex 派生 delta 标识）；当前 CLI 登录不证明历史归属，旧聚合槽须保守保留，不可在无法重建时猜账号。
- `OptionalFeatures.swift`：可选扩展 `OptionalFeature`（`accounts` 账号切换、`tokenUsage` Token 用量，键 `feature.<名>.enabled`，未设置时开启，`OptionalFeature.onByDefault`），“设置 → 扩展”开关，`OptionalFeatures.apply` 按开关启停 `AccountUsageRefresh`、`ClaudeDesktopRestore`、`TokenUsageStore` 记录和账号桌面卡片；关闭的功能没有页面、卡片、命令和后台任务。
  新增账号或用量相关的后台工作要挂在这里。
  `GettingStarted.swift`：首页“开始使用”一行（进度、下一步、打开引导），每步按状态判断（`GettingStartedStep.all`），`gettingStarted.hidden` 收起。
  `Guide.swift`：新手引导窗口（`Window` id `guide`，`GuideWindow`），“带我去”打开页面并用 `guideAnchor` 光环标出要点的控件（`Core.guideFocus`），命令面板“显示新手引导”打开它。
- `TokenUsage.swift` / `TokenUsageView.swift`：“账号切换”页（侧栏“扩展”分组，`Pane.extensions`）的 Token 用量。
  `TokenLogScanner` 读 `~/.codex/sessions` 与 `~/.claude/projects`，只解码带用量的行，之后只读追加部分；读到的用量按会话文件名记入 `TokenLedger`（`~/Library/Application Support/Sluice/token-usage.json`，5 分钟一格，Claude 另存消息 id 去重），日志删除或移动后仍从这里计入；`TokenUsageStore.startRecording` 从启动起每 5 分钟记录一次；`TokenReport` 按日（近 30 天）、周（近 12 周，周一起算）、月（近 6 个月）分柱汇总来源、模型和账号（日志读取范围 `TokenReport.horizon`，190 天），`TokenReport.tokens` 按大小选 M、B、T。
  页面不要在 body 里直接 `TokenReport.make` 或逐条筛选：用 `TokenUsageStore.report(_:key:account:)` / `weekTotal(_:key:matching:)`（按记录变化与 `key` 缓存，`key` 写明归属依据）；放在 UserDefaults 里的账号 JSON 用 `DecodedJSON`，`DesignTokenLintTests.testViewsDoNoHeavyWorkWhileTheyRedraw` 防回退。
  Codex 按会话的 `creator_account_id` 对应已保存账号的 `workspace`；Claude 按 `ClaudeAccountTimeline`（`AccountUsageRefresh` 每 15 秒记录桌面端打开的账号）归属 `claude-desktop` 的用量。
- `ClaudeDesktopRestore.swift` / `ClaudeDataLayout.swift`：正在用的 Claude 账号以真实文件夹放在 Claude 自己的 `Application Support/Claude`（和 `Claude-3p`）；其他账号在旁边的 `Application Support/Claude Accounts/`（原有登录为 `Default`，已保存账号按 UUID），不在 Sluice 的数据里。
  切换时 `ClaudeDataLayout.activate` 把当前账号的文件夹移出、目标的移入：只在同一磁盘上改名（不复制），先检查全部目标、有冲突或有进程（含从文件夹里运行的 Claude Code，`processUses`）就一步不动，每个账号文件夹带身份标记 `.sluice-account`（记录丢失也认得出，标记与名称不符不移入），`.active` 记录当前账号且写在移出与移入之间，中断后下次切换接着完成；移出、移入前各确认 Claude 没在运行，并用 `lsof` 查存储锁；账号没变时不移动；不删除任何东西。
  切换（`ClaudeDesktopSession.open`，不带参数启动并按存储锁核对）、Claude 退出和应用启动（`ClaudeDesktopRestore.align`）时在 Claude 关闭后移动，所以从程序坞等处直接打开就是上次的账号（`claudeDesktop.lastOpened`，可用 `claudeDesktop.restoreLast` 关闭，关闭后换回原有登录）。
  移动不了时这次用 `--user-data-dir` 打开，从程序坞打开的实例才由旧的退出重开兜底。
- `ClaudeCodeSessions.swift`：Claude 各账号共用一份 Code 会话列表。
  Claude 只列出 `claude-code-sessions/<账号>/<组织>/`（`local_<id>.json`、`deleted_<id>`、`archived-sessions.idx` 等）里当前账号和组织的会话，对话记录本来就在共用的 `~/.claude/projects`。
  Claude 只经真实目录写入这里：数据目录之下的符号链接一律不跟随（`mkdirPrivate` 以 `O_NOFOLLOW` 打开并拒绝），多硬链接的文件被拒绝，保存是写旁边再改名；所以**不要在 Claude 的数据目录里放链接或硬链接**；链接不算会话目录。
  做法是让唯一的一份列表随账号移动：Claude 关闭、即将打开某个文件夹时（`ClaudeDesktopSession.open` 对调后，用参数打开时是那个文件夹；`makeDefault` 即 Claude 退出和 Sluice 启动时），`gather` 把全部账号文件夹（`ClaudeDataLayout.accountFolders`）里的每个这样的目录改名集中到该文件夹的位置 `home`（`config.json` 的 `lastKnownAccountUuid`，组织取已有目录，否则唯一的 `dxt:allowlistEnabled:<组织>`），在 Claude 里自己换的登录也随之收拢；判断不了时暂放 `Claude Accounts/.code-sessions`，下次再集中。
  目标为空时整个改名，否则逐项合并：目录逐项合并、归档索引与 `scheduled-tasks.json`（`scheduledTasks` 按 `id`、`recordedSkips`）取并集（`mergedList`，形状不符时按普通文件处理）、内容完全相同的同名文件只留一份（`duplicates`）、会话条目留最后活动更新的、其他文件留较新的，有项被移到一旁时发 `app.claude_sessions_set_aside`；没留下的移到 `Claude Accounts/.code-sessions-set-aside/<时间>/`，不删除；每个目录第一次集中前完整复制到 `.code-sessions-set-aside/before-gathering/<账号>/<组织>`（暂放处为 `waiting`）；动手前和对调文件夹一样用 `ClaudeDataLayout.processUses` 检查，有进程在用就一步不动（最多等 10 秒）；每步都是保持列表完整的改名，中断后下次接着完成。
  `home` 本身是链接时不动。
  `claudeDesktop.carryCodeSessions` 设为 false 时不集中。
  Claude 保存失败时不提示，`ClaudeSessionSaveLog` 在 Claude 打开 60 秒后和退出时读它的 `main.log`，有 `Failed to save session` 就发 `app.claude_sessions_unsaved`。
- `QuotaAlert.swift`：两种账号共用的额度提醒部件（`QuotaAdvice`、提醒线 `QuotaAlertLine`、文字 `QuotaAlertText`、页内提示 `QuotaAlertNotice`、菜单 `QuotaAlertMenu`）。`CodexQuotaAlert.swift`：ChatGPT 的额度提醒，`CodexQuotaAdvisor` 判断，`CodexQuotaWatch` 在 `CodexExtensionManager.shared` 的快照每次变化时评估，`CodexDesktopSwitch` 是提醒与系统通知的切换入口。
- `ClaudeQuotaAlert.swift`：Claude 桌面账号的额度提醒。`ClaudeQuotaAdvisor` 是纯逻辑（过线判断与推荐账号），`ClaudeQuotaWatch` 在当前账号有新读数时发事件和系统通知；`ClaudeDesktopSwitch` 是账号页、桌面卡片和提醒共用的打开/切换入口。

### 3.8 通知与事件

- `NoticeCatalog.swift` / `Notice.swift`：提示文字的唯一来源。
  内核问题（`src/problem.rs`，代码表 `resources/problem-codes.txt`，经 `/v1/problems`、事件 `problems`、`catalog` 输出和 stderr 末行 `@problem`）与应用自己的事件都按代码在这里写成 `AppNotice`；`events.post` 只收 `AppNotice`，动作失败用 `Core.fail`，日志不生成事件。
  新增问题时内核加 `Code` 并在源头标 `Cause`，代码表与目录同步加，规格见 `docs/design-system.md` 6.6；部件目录见 `docs/design-language.md`“Copy → Notices”。
- `AppEvents.swift`：事件（`AppEvents`，内核问题经 `sync` 按状态同步，结束的标“已恢复”）与通知条 `NoticeStrip`。
  通知条在窗口工具栏最右，不占页面的行；macOS 26.1 起系统代理和增强模式在侧栏底部的“接管”组（`SidebarTakeover`），工具栏里只有活动页保留它们；macOS 26.1 起页面不再有操作行：每页用 `PaneHeader(inToolbar: true)` 加 `PageToolbar(items:)` 把筛选、操作和搜索声明为窗口工具栏项（部件 `PageItem`/`PageChoice`/`PageSearch`/`PageStateButton`，宽窄切换点 `ToolbarFit` 按两种显示模式实测，见 `docs/design-system.md` 第 9 节）；更早的系统仍用 `PageHeaderRow`（由 `PaneHeader` 的 `leading`/`trailing` 生成）；通知条平时只是铃铛（有未读时带一个点），只有警告、错误或持续存在的情况才显示文字（`NoticeStrip.speaks`）；macOS 26 起窗口工具栏照访达（`MainWindowToolbar`、页面的 `PageToolbar`、共用尾部 `WindowToolbarTail`），通知是系统按钮（`NoticeStrip(toolbarButton:)`，角标颜色表示最严重的一条，不显示文字），全部事件在点开的列表里；需要用户动手才能继续的问题（如辅助程序安装、批准、更新）由 `HelperPrompt` 用对话框询问。

### 3.9 菜单栏

- `../SluiceMenuKit/`：共用菜单绘制（`MenuColumnView`、`MenuLatencyTestView`、`MenuBarLabel`、`MenuPalette`）与 Mach 端口协议 `MenuBridgeProtocol.swift`；`MenuPeerIdentity.swift` 配合 `../SluiceMenuIPC/` 的 C 消息封装按每条消息的 audit token 校验同一外层应用包与签名团队（含回复），重连先验证 ping 回复；`../SluiceMenuBar/` 和 `MenuBarBridge.swift` 让菜单能在其他应用全屏时显示，避开 macOS 26 对有 Dock 图标应用的限制。
  主应用的 `MenuBarStatusItem` 构建菜单，`MenuSerializer` 转成行数据发送给辅助程序，辅助程序绘制并回传选中行；辅助程序缺失（如 `swift run`）或退出时回退到主应用自己的状态栏图标。

### 3.10 界面部件与令牌

- `SemanticColors.swift`：信息类别的配色（`Semantic`：出站、规则类型、协议；`LogLevel`：日志级别）和共用的 `RuleTypeTag`、路由日志解析 `RoutingLog`。日志、规则、请求和面板显示这些信息时都从这里取色，不要另写颜色。
- `ListReorder.swift`：列表拖动排序的唯一实现（`reorderRow`：按行的上半/下半定落点、让位与插入线、被拖行变淡、多选整组、`ReorderPreview`），规则页和批量编辑共用；新的可排序列表用它，不要再用“拖到某行上就放到它前面”的 `dropDestination`。
  动效：按压用 `pressFeedback`，悬停与选中用 `DS.highlight`（`rowHighlight` 自带），会变的数字用 `liveFigure`，加载中用 `LoadingRows` / `LoadingCards`（`Components.swift`），`DesignTokenLintTests` 的 `testFeedbackUsesTheSharedMotion` 与 `testListsAndFiguresMoveTheSharedWay` 检查。
- `SystemGlass.swift`：按钮与下拉的唯一玻璃来源。
  macOS 26 上 `glassButton`/`glassMenu`/`tintedButton`/`RoundIconStyle` 直接用系统 `.glass`/`.glassProminent`、系统控件尺寸（常规 24、大 28、工具栏 36）与 13 pt 常规字体，与访达一致；旧自绘样式改名 `Legacy…` 只给 macOS 14–25。
  页面不要自己选玻璃样式或写 `glassEffect`（`DesignTokenLintTests.testGlassComesFromTheSystemStyles`）。
  控件边缘的描边与命中形状用 `ControlShape`；只有图标的行内操作用 `InlineIconStyle`（≥20 pt 命中区）；每个 `Menu` 都要声明样式（`glassMenu` 等）。
  这是现有共享实现，不授权继续自绘系统已有的容器。
  控件、概览分组及桌面浮层按 `design-system.md` 6.3、6.8 和第 7 节分别处理；旧覆盖逐项登记与复核。
- `Components.swift`：通用控件（状态点、按钮样式、`PaneHeader`、卡片、数字格式化、`ResizablePane`）。
  `PaneResize` 共用拖动起点与边界计算，宽度面板和请求详情高度都用它，避免重复累加手势的累计位移。
  `Sheets.swift` 是表单公共部件，`DesignSystem.swift` 里的 `DS` 是布局、颜色和字体令牌（规格见 `docs/design-system.md` 6.6；部件目录见 `docs/design-language.md`）。
  新页面、表单和弹出框的按钮（`glassButton`、`glassMenu`）、图标容器（`IconTile`、`StateOrb`）、表面层级、配色和动效按该文档“Controls, colour hierarchy and motion”一节使用，不另写颜色、圆角或按钮样式。

## 4. 已知限制

- 发布包目前只有 ad-hoc 签名，没有公证；配置 Developer ID 的方法见 `docs/release.md`。
- 订单靠管理员在后台手动确认付款（`server/src/admin.rs` 的 `mark_paid`），没有接入支付回调。
- 尚未支持的能力（WebView 脚本、媒体通知、iOS/Ponte 等）列在 `docs/user-guide.md` 第 10 节。
- SSR 的 origin、auth_aes128_md5/sha1、auth_chain_a/b 与四种 obfs 的 20 个组合已通过原版独立服务端的 TCP/UDP 互通；复现入口和验证边界见 `docs/test-matrix.md` 的独立协议服务端部分。Shadowsocks 2022 多用户的 UDP 只和 Xray 验证过；shadowsocks-rust 1.25 的服务端在 UDP 上不处理多用户。
- `docs/test-matrix.md` 的手工表结果栏未逐轮填写；已有批次证据另外记录，不能把空栏等同所有场景从未执行。它的源码列只写“文件 · 符号”，不写行号；移动或重命名代码时同步更新对应符号。
