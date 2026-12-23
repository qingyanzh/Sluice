# 架构

Sluice 由哪些部分组成、每个事实和决定归谁、哪些规则必须始终成立、特权与安全边界。只写现行规则，来历看 git。工作约定在 `AGENTS.md`，进度在 `development.md`。

<!-- toc -->
- [0. 产品定位](#0-产品定位)
- [1. 组成](#1-组成)
- [2. 设计原则](#2-设计原则)
- [3. 事实与决定的归属](#3-事实与决定的归属)
- [4. 系统状态的维护](#4-系统状态的维护)
- [5. 网络行为的不变量](#5-网络行为的不变量)
- [6. 两种增强模式后端](#6-两种增强模式后端)
- [7. 隐患排查](#7-隐患排查)
- [8. 特权边界与安全模型](#8-特权边界与安全模型)
<!-- /toc -->

## 0. 产品定位

- Sluice 是**功能强大的专业网络代理软件**。主线是**自定义配置**：策略组、规则、DNS、MITM、重写等能力要完整、专业。
- **智能配置是给新手的选项**：规则由 Sluice 托管、随模板更新，取消托管后就是一份自定义配置。新功能先保证自定义配置完整。
- **导入只取节点**：不论导入什么，只得到节点；分流规则都在 Sluice 里写。
- **节点全局共享**：订阅、手动节点和链路属于整个应用，配置只决定怎么分流。
- **Surge 只作参考**：按对用户的价值决定做不做，不为兼容而做。逐项对照见 `surge-comparison.md`，已定不做的见 `development.md`。

## 1. 组成

| 部分 | 位置 | 运行身份 | 职责 |
| --- | --- | --- | --- |
| 内核 | `src/`（Rust） | 普通进程（系统代理）；增强模式下由辅助程序启动，降为配置所属用户（`privileged::prepare`） | 入站、出站协议、规则与路由、DNS、fake IP、MITM、脚本、订阅、守护、网络状态判定、控制 API |
| netops | 同一个可执行文件的 `netops` 模式 | root | 只执行白名单里的系统命令（`privileged::check`），代建出站套接字，按固定模板写断网保护的网页认证放行（`privileged::captive_rules`），内核异常退出时还原 |
| 应用 | `apps/macos/Sources/SluiceApp`（SwiftUI） | 用户 | 界面、配置编辑、节点库、系统代理接管、通知、账号扩展 |
| 辅助程序 | `apps/macos/Sources/SluiceHelper` | root，launchd | 启动内核（增强模式）、断网保护（pf）、系统代理写入 |
| 系统扩展 | `apps/macos/Sources/SluiceTunnel` | 系统扩展沙盒 | 增强模式的另一种后端：把包交给进程内的内核（`tunnel_ffi`） |
| 菜单栏程序 | `SluiceMenuBar`、`SluiceMenuKit` | 用户 | 全屏时也能显示的菜单 |
| 桌面小组件 | `apps/macos/Sources/SluiceWidget`、`SluiceWidgetShared` | App 沙盒，只读应用写的快照文件夹 | 出口守护与账号额度的系统小组件；不判断，只排版应用写好的快照 |
| 服务端 | `server/` | Linux 服务 | 账户、许可证、订单、后台、守护预设与上报 |
| 官网 | `website/` | 静态 | 下载、文档、后台前端 |

## 2. 设计原则

- **内核判断，外壳执行和显示。** 应用显示内核的状态、把用户操作转成请求、编辑配置；辅助程序执行需要 root 的操作；系统扩展执行包转发和隧道设置。三者都不判断网络，也不从日志或错误文字推断原因。
- **每个事实只有一个判断者**（第 3 节）。
- **每种状态切换两个方向都设计**：启动与停止、断网与恢复、休眠与唤醒、崩溃与重启。
- **后台任务有明确的所有者**：随所有者结束；等待之后重新核对许可与代次，过期的结果不发布。取消不能撤回已经提交的事务和已经发出的请求。
- **两种后端不默认一样**：不支持的在界面里如实显示（第 6 节）。
- **不为文件组织而拆 `Core`**：`@Observable` 已按属性通知，它靠把判断移回内核来变小。

## 3. 事实与决定的归属

一个事实或决定只有一个所有者，其他部分只读它的结果。内核不运行时也要用的，在表里写明后备，以及两者不一致时以谁为准。新增事实先在这里登记。

界面上的结论 = 所有者的裁决 + 证据 + 来源；分层的问题显示最低一层的失败。

| 事实或决定 | 所有者 | 读取方式 | 后备与边界 |
| --- | --- | --- | --- |
| 网络路径（链路、认证、外网）及裁决 | 内核 `netstate` | `/v1/status` 的 `path` 与事件；后台工作经 `netstate::wait_ready`，应用经 `NetworkGate`；`POST /v1/network/check` 请求重测 | 内核不运行时只有链路层，取 NWPath。应用只读裁决（`NetworkVerdictPresentation`），不发任何网络健康类请求（`NetworkVerdictOwnerTests`）。名称表是 `resources/network-path.txt` |
| 当前出口是否可用 | `stats::quality` 与 `Router::exit_reading`，按需检测经 `services::Checker::exit` | `path` 的出口层 | 只看兜底路由当前的节点，空闲且有请求时检测，并限频；其他分组的节点问题不进裁决。停机时没有出口 |
| 网络是否有可用 IPv6 | 内核 `ipv6net` | 增强模式 `Ipv6Routes`；系统扩展 `sluice_ipv6_reach` | — |
| 主网络服务 | 内核 `policy::primary_service` | `/v1/status` 的 `primary_service` | API 不可用或启动前由 SystemProxy 后备 |
| 物理网络（网卡、路由器、DNS） | 内核 `policy::physical_network` | 内核内部；系统扩展经 FFI（`sluice_physical_dns`） | — |
| 网络发生了变化 | 内核维护循环（每 2 秒读一次） | 事件 `/v1/events` | NWPath 只在启动时后备；系统扩展定时读取 Rust 的恢复决定 |
| 哪些网卡是隧道 | 内核 `policy::is_tunnel` | 系统扩展经 FFI | — |
| DNS 解析隐私及本机解析原因 | 内核 `dns::privacy`，各 Resolver 独立持有证据 | `/v1/dns/privacy`；应用 `DNSPrivacy` 解码、`DNSPrivacyReading` 措辞 | 按实际查询的传输方式判定；没有样本和观测不到的项如实写出 |
| fake IP 与目标还原 | 内核 `fakeip::Pool`、`Router::destination` | 所有入口 | — |
| 连接走哪个出口 | 内核 `Router` | `/v1/trace`、`/v1/connections` | — |
| 单条连接的失败代码与阶段 | 内核 `connection_failure`，由 `conns::Traffic` 保存 | `/v1/connections` 的 `failure`、`failure_stage`；措辞只在 `NetworkVerdictPresentation.connectionFailureText` | 不从 notes 推断；与问题代码是两张表 |
| 服务可达性、地区受限与检测限频 | 内核 `services::Checker`，特征在 `resources/service-checks.json` | `POST /v1/services/check`；应用 `ServiceChecks`、`ServiceCheckReading`、`ServiceCheckCatalog` | 首页可达不证明能播放或登录 |
| 节点真实连接质量 | 内核 `stats::quality` | `/v1/stats.quality`；写法与颜色只经 `ConnectionQualityReading` | 五分钟窗口，目标失败不计入节点。按建立时间分 300/500 ms 两档，与延迟测试的 100/200 ms 档（`LatencyClassification`）各自独立 |
| 速度历史、本次流量曲线、质量总计 | 内核 `stats` 与 `stats::quality::Tally` | `/v1/stats` 的 `history[].nodes`、`run`、`quality_total` | 应用只取样和显示，不用各出口的中位数推总计；窗口不显示时内核照常记录 |
| 节点测试的三个读数与历史 | 内核 `Router::test_node`，记录在 `stats::node_tests` | 测试端点、`/v1/policies`、`GET /v1/nodes/history`（`by=hour` 按小时计数，供节点表显示近一天） | 手动、后台、脚本、API、命令行同一口径。url-test 按 `latency-metric` 选路；应用的“延迟”是往返延迟，只经 `NodeTestResult.shownLatency` 换算 |
| 脚本选项、语法是否有效，脚本对请求做了什么 | 内核 `ScriptConfig::parse`、`script::trial`，结果检查与正式运行共用 `mitm::scripts` | `POST /v1/scripts/trial`、`/v1/scripts/<名称>/runs`；没有运行内核时用 `sluice script-check`、`sluice script-trial` | 试运行与正式运行的时间和内存上限相同，不写持久存储、不发通知、不改路由，默认不联网。应用 `ScriptEditorModel` 只管文件和措辞 |
| 守护是否放行 | 内核 `guard`，复核 `Guard::audit` | `/v1/guard` | UDP 的 `DatagramPermit` 在交出数据报时核对网络、地址族与检测证据 |
| 节点 UDP 能力、守护 UDP 出口与 ECH 查询许可 | 内核 Router、Guard | `/v1/guard`、路由追踪 | 配置许可、静态能力和实际检测分开 |
| 当前配置的节点范围 | 内核订阅展开 `AllNodes`、`Config.scoped_node_options` | `use=*`、Router 全局候选 | 缺省是全部，空节为空；停机预览按 NodeScope 与目录生成 |
| 模板服务的候选地区排除 | 模板声明，内核订阅展开 | GroupDef 动态来源过滤 | 已确认的地区优先，未知才按模板正则；固定成员不过滤 |
| 要告诉用户的问题 | 内核 `problem` 代码，应用 `NoticeCatalog` 文案 | `/v1/problems`、事件 `problems` | — |
| 断网保护开关及系统扩展的全网接管要求 | 应用 `KillSwitchPolicy` | XPC；NE 连接选项 | 由辅助程序或系统扩展执行 |
| 是否处在网页认证、为认证放行什么 | 内核 `netstate::sync_pass` | netops 按固定模板写 pf 子锚点 `com.apple/250.SluiceGuard/captive` | Helper 只挂载这个子锚点，内核消失与 Helper 启动时清空 |
| 系统代理接管 | 应用 `Core.takeoverSystem` | XPC，由辅助程序执行 | — |
| 内核意外退出后是否重启 | 应用 `Core.networkEnvironmentChanged`，条件与退避在 `NetworkRecoveryGate` | 应用内部 | 应用没有运行时没有人重启 |
| 内核实际能力 | 内核 `capability` | `/v1/status`、`capabilities.json` | — |

## 4. 系统状态的维护

Sluice 改动的系统状态（路由、隧道地址、DNS、转发、pf、系统代理）都由协调器维护。新写一个改动系统的功能，先回答这五点：

1. **应有状态**：由配置和第 3 节的事实算出，是纯函数，可单元测试。
2. **实际状态**：从系统读出，或用自己记下的已做操作。
3. **纠正**：不一致就原地改，两个方向都能走；失败时撤销已做的，下一轮重试。
4. **上报**：结果写到 `capability`，异常写到 `problem`。
5. **还原**：停止、崩溃（netops 的 `Ledger`）、下次启动时都能回到开启前。

现有的协调器：`sysnet::Ipv6Routes`（IPv6）、`reclaim_routes`（隧道路由被占）、`refresh_pinned`（限定网卡的默认路由与 DNS）、应用的 `TakeoverKeeper`（系统代理被占）、辅助程序的 KillSwitch（pf）。

**运行中自检**：所有者把检查结果交给 `capability::record_check`，经 `/v1/status` 的 `self_checks` 给出已检查、失败、未知、已修复和采样时刻，并写进诊断包。未知与失败分别报告，不推导为通过。系统扩展的路由由系统管理，没有实测时不给出通过的结论。

## 5. 网络行为的不变量

每条写明由谁保证、由什么检查。新增 L3 行为时先在这里加一行。“自检”一列是运行中自己核对的项（第 4 节）。

| 规则 | 保证 | 检查 | 自检 |
| --- | --- | --- | --- |
| Mac 对外表现的 IPv6 能力不超过真实网络：没有可用 IPv6（含只有路由没有地址）或配置关闭 IPv6 时，应用连 IPv6 立即得到“无路由” | `ipv6net`、`sysnet::Ipv6Routes`、系统扩展 `followIPv6` | `ipv6net::tests`、`sysnet::tests::ipv6_follows_the_network`、T-87 | 未做 |
| 停止增强模式后，系统的路由、DNS、转发与开启前一致；内核或 netops 被强制结束时由另一方或下次启动还原 | `SystemGuard` 的 `Drop`、`privileged::Ledger::undo`、DNS 恢复记录 | T-13、T-16、T-86，`scripts/tun-check.sh after` | — |
| 得到 fake IP 的域名不下发真实地址：SVCB/HTTPS 查询回答无记录（受守护且开启 ECH 时只下发去掉地址提示的记录），应用改查 A 记录，规则始终看到域名 | `FakeDns::handle_guarded` | `fake_answers` | — |
| 任何连接都不发往 fake IP | `Router::refuse_fake_dial` | `router::destination::tests` | 计数在 `/v1/status` 的 `fake_ip.dial_refused`，应为 0 |
| 受守护的流量不直连，经过的节点出口在允许范围内 | `Router::guard_route` / `guard_watch`、`Guard::audit`、`Guard::sweep` | `the_audit_and_the_routing_decision_agree`、T-56、T-73–T-75 | `audit`、`sweep` 每 4 秒 |
| 维护中的 Held 路由与替换屏障始终保持 BLACKHOLE，接管路由没有 REJECT；查不到不能报告健康 | sysnet 的路由预期与 `audit_routes`；停止先撤销审计代次 | 故障/取消并发夹具、T-87 删除阻断路由恢复 | `self_checks.tunnel-routes`，失败为结构化问题 |
| 断网保护开着时始终放行系统的认证检测（`_captiveagent` 的 TCP 80/443；只在判定为网页认证时才放行，登录窗口不会弹出）。处在网页认证时再放行认证页地址的 80/443 和 `_mdnsresponder` 到该网络 DNS 的 53。都限物理网卡，已登录、换网络、内核退出时撤下 | `netstate::sync_pass`、`privileged::captive_rules` 与 `Ledger`、`KillSwitch.clearCaptive` | `KillSwitchTests.testTheSystemsWebLoginCheckAlwaysPassesOnItsTwoPortsOnly`、`the_web_login_pass_is_only_its_template`、`netops_clears_a_pass_its_core_left`、`the_web_login_pass_follows_the_verdict`、T-90 | — |
| 断网保护“已开启”须确认 pf Enabled、锚点规则、local 表、主规则调用及非 lo0 接口未 skip；状态文件只表示意图 | Helper KillSwitch 的串行维护器、限时工具运行器 | 纯验证表、超时/满管道、VM 清空锚点/关闭 pf/移除父调用/非 lo0 skip | Helper 每 2 秒对照，失败保留意图并重试；他方 skip 仅报告，不擅自撤销 |
| 守护 UDP 发送前独立检测出口并固定地址族，ECH 查询只经已验证代理且不下发真实地址 hints | Router 的 UDP 发送路径、Guard 检测、FakeDns | UDP/STUN 与 HTTPS/SVCB 夹具、T-86 隐私回归 | 过期与网络变化重新检测 |
| IPv6 受保护状态替换期间不撤空保护；失败保留阻断并重试 | `Ipv6Routes` 的临时 `/2` 阻断、NE 串行设置与 `includeAllNetworks` | `ipv6_stays_covered_at_every_step_and_after_every_failure`、`NetworkSettingsUpdateTests`、T-87 路由连续采样 | 维护循环 |
| 升级退出不解除已有断网保护；普通退出默认保留 | `KillSwitchPolicy::keepOnQuit`、Sparkle 安装委托、`Core.stopForQuit` | `EgressGuardTests`、`UpdateFeedTests`、T-84 | — |
| 断网保护只由用户的操作解除 | `KillSwitchPolicy` | `KillSwitchTests`、T-80 | — |
| 隧道对连不上的目标立即回应（TCP 复位、UDP 端口不可达），不让应用等超时 | `tun::handle_tcp` / `handle_udp`、`vendor/ipstack` 补丁 | `tun::tests`、T-86 | — |
| 增强模式的隧道路由都指向自己的隧道 | `reclaim_routes` | T-82 | 每 4 秒，事件 `takeover` |
| 增强模式不改任何物理网络服务的 DNS；Sluice 的 DNS 只挂在隧道自己的服务上（configd 临时键 `sysnet::TUNNEL_DNS_KEY`），写入它的进程消失时随之消失 | netops 的 `Op::TunnelDns`、`reconcile_owned_settings` 只核对并补回这个键 | `netops`、`sysconfig` 单元测试，T-86、T-90 | 维护循环补回被删的键 |
| 后台联网工作（订阅、规则集、测速、守护检测、应用的许可证与清单）先等网络就绪，网络造成的失败不记成资源或出口失败 | 内核 `netstate::wait_ready` 与 `Attempt`；应用 `NetworkGate` | `netstate` 测试 | — |
| 网络结论只来自 netstate；判断网络的探测（直连、网页认证）只经物理网卡直连，不经规则和节点；节点或单个目标的失败不推出网络不可用 | `netstate`、`path` 裁决；第一跳在 `util` 出站套接字处登记 | `netstate::tests` 的源码唯一来源检查（探测只在 netstate、层状态与裁决只在 netstate 构造、`network.not_ready` 只经 `Attempt`、探测不经 Router）、`the_path_tables_match_the_contract`；应用侧 `NetworkVerdictOwnerTests`（不发网络健康类请求、`NWPathMonitor` 只在后备一处、层状态只在呈现模型变成结论）、`NetworkPathTests` | — |
| 内核运行期间恰好一个网络监视任务，属于当前 runtime：同一 runtime 重复调用不新建，runtime 结束任务随之结束，同进程新 runtime（NE 再次开启）重新建立并从未读取开始；不用进程级“启动过”标志守 Tokio 任务 | `netstate::spawn_monitor`（`ensure_running` 按 `runtime::Id` 与任务存活判断） | `netstate::tests::each_runtime_gets_its_own_monitor`、`no_process_flag_guards_a_runtime_task` | — |
| 受保护日志只由 Helper 写和删：目录和当前文件只可追加，归档不可变；72 小时内的归档不删，超过 7 天删除 | Helper `LogVault.swift` 的 `RotatingCoreLog` | `CoreLogWriterTests`、`scripts/vm/logvault.sh` | — |
| 缺省 `[Node Scope]` 是全部节点，存在但为空是明确不选节点 | 订阅展开 `AllNodes` | `subscription::tests` | — |
| 清醒时接入网络（换 Wi-Fi、插网线、断网后恢复）和唤醒一样换掉旧会话：出站连接池、DoH 会话、DNS 缓存和自动组的测速都重新建立；只有原来的本机地址已不在时才断开进行中的连接 | `netstate::joins`、`Reloader::renew_on_network`；唤醒走 `renew_after_sleep` | `joining_a_network_while_awake_is_counted`、`joining_another_network_renews_sessions_and_closes_only_what_lost_its_address` | — |
| 排除路由（`tun-excluded-routes`）经当前物理网络的路由器；限定网卡的 DIRECT 策略始终有自己的默认路由 | `sysnet::Excluded4`（随 `refresh_pinned`）、`bound_scoped_default` | `excluded_routes_move_to_the_new_networks_router`、`a_bound_interface_that_comes_back_gets_its_route_again` | 每 30 秒 |
| Sluice 自己的出站连接不回到自己的隧道 | `util::egress_socket`、`bind_egress` | `util::tests`、T-14 | — |

## 6. 两种增强模式后端

新增网络行为时同时更新这张表。

| 行为 | 辅助程序（utun） | 系统扩展 |
| --- | --- | --- |
| IPv6 跟随网络 | 接管 / 阻断 / 不动，原地切换 | 有 IPv6 时带 IPv6 设置，没有时不带；只确认成功应用，失败定期重试；防绕行开启时同时启用 `includeAllNetworks` |
| 断网保护 | pf 锚点，只放行内核自己的 utun 与专用组（`KillSwitch.swift`）；网页认证时多一个由内核判定、netops 写入的子锚点 | 系统的 `includeAllNetworks`（`NetworkExtensionController`，改动时重启隧道）；与“没有 IPv6 时不带 IPv6 设置”合用时应用连 IPv6 得到什么回应，待核对 |
| 网关模式（IP 转发） | 支持 | 不支持，内核上报 `GatewayNeedsHelper` |
| 虚拟地址表跨重启保留 | 支持 | 支持 |
| 隧道路由被占时夺回 | 支持 | 由系统管理，不适用 |
| 限定网卡的默认路由、换网修复 | 支持 | 由系统管理，不适用 |
| 上游 DNS 跟随网络 | 内核读取 | Rust FFI 读取物理 DNS；配置显式 DNS 仍优先 |
| 脚本子进程沙盒 | 支持 | 在进程内执行 |
| 正文重写的 jq | 在脚本子进程里执行 | 不可用，保留原正文并写日志（过滤器可能让所在进程崩溃，不在内核进程里跑） |
| 守护的全机监测 | 内核读取（经 netops） | 应用把套接字送给内核（`GuardFlowFeed`） |
| 路由例外 | sysnet 增删路由 | TunnelSettings included/excludedRoutes，IPv6 仅在接管时设置；真实行为待验 |
| ICMP | tun 共用处理，特权原始套接字经 netops | tun 共用处理；受 NE 沙盒原始套接字权限限制，真实行为待验 |
| MITM 与 HTTP/SOCKS 局域网监听 | 共用内核 | 共用内核；监听地址权限依赖扩展沙盒，真实行为待验 |

## 7. 隐患排查

用户报告问题后，或做较大改动前，按类别全仓搜索。每找到一处，修掉并加自动检查，暂时修不了的登记到 `development.md`。

| 类别 | 怎么找 |
| --- | --- |
| 同一判断多处写 | 对第 3 节的每个事实，搜它的读取方式（如 `router6`、`State:/Network/`、`utun` 前缀、`NWPathMonitor`）在各部分出现几次 |
| 挂在无关条件上 | 搜 `maintenance.spawn`、`tokio::spawn`、`Task {`、定时器，看启动条件是不是它真正的前提 |
| 只有一个方向 | 搜 `Restart`、`static .*AtomicBool`、只在启动时读一次的系统状态，问“反过来会怎样” |
| 缺少还原 | 搜 `sysnet::sh`、`privileged::exec`、`networksetup`、`pfctl`，看停止、崩溃、下次启动时能否还原 |
| 两种后端差异 | 第 6 节的表，逐行在两边代码里确认 |
| 显示与实际不一致 | 界面上每个“已开启”“已生效”，查它读的是实际状态还是应用自己的设置 |
| 平台行为假设 | 对 macOS 行为的假设要有实测依据，写在注释里 |

联网、子进程和回调的生产调用点登记在 `resources/network-audit.json`，由 `scripts/ci/network_inventory.py` 核对。它是提醒复核的索引，不是安全证明。

## 8. 特权边界与安全模型

增强模式的系统操作需要 root。这一节写谁以什么身份运行、谁能驱动谁、靠什么校验，以及目前已知的弱点。具体的重试间隔、超时等数值以代码为准。

### 8.1 安装与协议

- Helper 以 root 由 launchd 运行。正式的 Developer ID 构建走 `SMAppService` 注册（用户在“系统设置 › 登录项与扩展”批准一次）；ad-hoc 构建优先复用已能握手的 Helper，不可用时走兼容安装：把 Helper 和内核装到 root 所有的 `/Library/PrivilegedHelperTools/dev.sluice.Sluice`，由系统请求一次管理员授权。两种方式的 launchd 配置都带 `RunAtLoad`，开机时在任何用户登录前启动。
- 协议版本以 `apps/macos/Sources/SluiceHelperShared/HelperProtocol.swift` 为准；已安装版本以实际握手为准。版本过旧时，启动检查、设置页和接管共用 `HelperClient.once` 的同一个修复任务，同一时间只做一次重新注册或安装。
- 系统代理也经 Helper 的 XPC 写入：只接受本机回环地址；首次接管前把各服务原有的代理设置备份到 root 所有、仅所有者可读写的文件，关闭时只恢复仍由 Sluice 接管的字段。

### 8.2 进程拆分（netops）

- 配置属于普通用户时，内核在启动任何线程前拆成两个进程（`privileged::prepare`）：root 的 netops，和降为配置所属用户的内核本体。内核本体的有效组是专用组号 `privileged::CORE_GID`（系统里没有这个组，只有 root 能给），断网保护据此放行它自己的连接。
- 路由、DNS、IP 转发、utun、53 端口和读取其他进程的套接字都经 netops，命令按白名单检查（`privileged::check`）。内核自己出站用的空套接字也由 netops 建好交给内核：开着隧道时，macOS 的“本地网络”隐私会拒绝普通用户进程自己建的套接字连接局域网，root 建的不受限。
- 断网保护的网页认证放行也经 netops（`Op::CaptivePass`）：内核只给接口名和地址，netops 检查后套进固定模板（`privileged::captive_rules`），写不出模板以外的规则。
- netops 记下内核做过的系统改动（`Ledger`）；内核没有自己还原就退出时，由 netops 还原后再退出。netops 不在了，内核本体立即退出。
- 内核本体与 netops 之间的三个描述符（通道、生命管道、出站套接字通道）由系统守卫（`fdguard::guard`）：任何代码关闭或替换它们，内核先把那次关闭的调用栈写进日志，再被系统结束，由应用重启（第 3 节“内核意外退出后是否重启”）。通道一次读失败只坏这一次调用（`privileged.rs · exchange` 跳过无人读的回复）；读到半帧即视为通道失效，内核退出。
- Helper 只看到一个进程：停止请求发给 netops，由它转给内核。

### 8.3 调用方与内核的校验

- **调用方**：Developer ID 构建对每个连接要求同一团队、指定标识的签名，由系统按 audit token 检查。ad-hoc 构建没有身份可验，改为：调用方可执行文件必须是同一 bundle 里的 `Contents/MacOS/Sluice`，并把磁盘上这个程序的 cdhash 设为签名要求；同时要求它带 hardened runtime（`hardenedCDHash`），防止 `DYLD_INSERT_LIBRARIES` 注入。
- **内核**：调用方不能指定要执行的程序。Helper 每次启动都把内核复制到受保护的暂存目录（`/Library/Application Support/Sluice/Helper`，只能由 plist 的 `SLUICE_HELPER_STAGE_DIR` 覆盖），只校验并执行这份副本。Developer ID 构建要求同一团队的 `dev.sluice.core` 签名；ad-hoc 构建要求 cdhash 等于构建时写进 Helper 的列表（`SluiceCoreHash`，由 `scripts/record-core-cdhash.sh` 在 Helper 签名前写入）。
- **菜单栏程序**与主应用之间的 Mach 端口按 audit token 校验发送方在同一个 Sluice.app 内。
- **配置文件**：内核以配置文件所有者的身份运行（`run --as-owner`，root 所有的配置让整个内核以 root 运行），所以 Helper 只为调用方自己账户的配置启动内核（`acceptedProfilePath`）：解析符号链接后必须是只有一个链接的普通文件，所有者是连接的有效 uid（来自 audit token），组和其他人不可写；上级目录只能属于 root 或调用方，别人可写的只允许 root 所有且带粘滞位的目录（如 `/private/tmp`）。只有 root 调用方（命令行测试）能用 root 所有的配置。内核再核对一次（`profile_owner`）：拒绝符号链接和多链接文件，防止 Helper 检查后被换成别人的或 root 的文件。这样另一个账户不能借 Helper 以他人或 root 身份运行内核、读取 root 文件。
- **已知弱点（ad-hoc 构建）**：能写入 `Sluice.app` 的人可以替换应用本体去驱动 Helper，以自己的身份运行内核，让它监听端口、改路由和 DNS（内核的 netops 部分有 root 权限）。正式发布应使用 Developer ID 签名并公证。整个模型以 launchd 运行的 Helper 本身可信为前提。

### 8.4 崩溃、退出与断网保护

- App 崩溃或被强杀时，增强模式的内核继续运行，路由、DNS、断网保护和系统代理保持原样，等重新打开的 App 用 `adopt` 接管（同一配置、同一 PID 才接管）。没有 Helper 内核时（普通系统代理），App 结束立即恢复系统代理。
- 断网保护是 pf 锚点 `com.apple/250.SluiceGuard`（规则见 `KillSwitch.rules`）：所有进程（含 root 与系统账户）的 TCP、UDP 只能经内核自己的 utun（`TunnelOwner.core` 从进程持有的控制套接字读出）、以内核专用组发出，或发往本机、私有网段、组播与广播；网页认证期间另有子锚点放行系统检测与认证页（第 5 节）。pf 的 `user` 条件只对 TCP 和 UDP 生效，ICMP 不在保护范围内。保护只由用户的操作解除；Helper 每两秒对照 pf 的实际状态，偏差重新加载并确认（第 5 节）。
- 休眠不停代理：系统代理、隧道和路由保留，内核按休眠时钟识别唤醒后重建会话。

### 8.5 受保护日志

日志的唯一留存处是 Helper 管理的 `/Library/Logs/Sluice`：`core.log` 收内核输出（Helper 启动的直接写，应用自己启动的经 XPC `appendLog` 交来），`events.log` 收应用的事件；`~/Library/Logs/Sluice` 只是工作副本。Helper 不可用时应用退回未保护的本地日志，并在诊断包里注明。这些标记挡得住普通用户、清理工具和不先清标记的删除，挡不住持有 root 并专门清除标记的人。
