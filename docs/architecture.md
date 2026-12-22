# 架构：现状、目标与重构路线

这份文档写 Sluice 由哪些部分组成、每个事实和决定归谁、必须始终成立的规则、特权与安全边界、要演进到什么结构。这里只写现行规则；规则当初为什么这样定，看 git 历史。怎么开发在 `AGENTS.md`，进度在 `development.md`。代码在哪里，用搜索定位，不另写代码地图。

<!-- toc -->
- [0. 产品定位（2026-11-20 定）](#0-产品定位2026-11-20-定)
- [1. 组成](#1-组成)
- [2. 设计原则](#2-设计原则)
- [3. 事实与决定的归属](#3-事实与决定的归属)
- [4. 目标架构](#4-目标架构)
- [5. 重构路线](#5-重构路线)
- [6. 不变量与两种后端](#6-不变量与两种后端)
- [7. 隐患盘点](#7-隐患盘点)
- [8. 特权边界与安全模型](#8-特权边界与安全模型)
<!-- /toc -->

## 0. 产品定位（2026-11-20 定）
- Sluice 是**功能强大的专业网络代理软件**。主线是**自定义配置**：策略组、规则、DNS、MITM、重写等能力要完整、专业，按专业用户的需要来做。
- **智能配置是给新手的兼容选项**：规则由 Sluice 托管、随模板更新，可以取消托管，取消后就是一份自定义配置。新功能先保证自定义配置完整，智能配置只要能用、不出错。
- **导入只取节点**：不论导入什么，只得到节点；配置的分流规则都在 Sluice 里写。
- **节点全局共享**：订阅、手动节点和链路属于整个应用，不属于某份配置；配置只决定怎么分流。
- **Surge 只作参考**（2026-11-25 定）：按对 Sluice 用户的价值决定做不做，不为兼容而做。取舍清单见 `development.md`“已定不做”。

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

- 每个事实只有一个判断者（第 3 节），其他部分只读它。
- 每种状态切换两个方向都设计：启动与停止、断网与恢复、休眠与唤醒、崩溃与重启。
- 测试网络要包含用户会遇到的条件，不只造正常情况；当前缺口在第 7.2 节。

## 3. 事实与决定的归属

一个事实或决定只有一个所有者。其他部分只读取所有者的结果；需要在内核不运行时也能用的（例如应用启动前），在下表写明后备做法和它与所有者不一致时以谁为准。新增事实先在这里登记。

界面上的结论 = 所有者的裁决 + 证据 + 来源；分层的问题显示最低一层的失败。

| 事实或决定 | 所有者 | 读取方式 | 现状 |
| --- | --- | --- | --- |
| 网络路径（链路、认证、外网）及裁决 | 内核 `netstate` | `/v1/status` 的 `path` 与事件；后台工作经 `netstate::wait_ready`，应用经 `NetworkGate` | 内核不运行或旧内核时只有链路层，取 NWPath，标注系统报告；内核运行即以内核为准。应用只读裁决（`NetworkVerdictPresentation`），自己不发任何网络健康类请求，由 `NetworkVerdictOwnerTests` 检查（2026-12-05 阶段 3 删除应用旧探测）；离线、已连接、已联网、代次、暗唤醒仍在 `connectivity`，名称表 `resources/network-path.txt`，`POST /v1/network/check` 请内核重测 |
| 当前出口是否可用（兜底路由解析到的节点） | `stats::quality` / Router（`Router::exit_reading`），按需检测经 `services::Checker::exit` | `path` 的出口层 | 阶段 1 已实现：只看兜底路由当前节点，空闲且有请求时按需检测、限频；其他分组的节点问题不进裁决。停机时没有出口 |
| 网络是否有可用 IPv6 | 内核 `ipv6net` | 增强模式 `Ipv6Routes`；系统扩展 `sluice_ipv6_reach` | 已统一（2026-11-30），有自动检查 |
| 主网络服务是否存在 | 内核 `policy::primary_service` | 鉴权 `/v1/status` 的 `primary_service` | API 不可用、旧内核或启动前由 SystemProxy 后备 |
| 物理网络（网卡、路由器、DNS） | 内核 `policy::physical_network` | 内核内部；系统扩展经 FFI | NE 经 `sluice_physical_dns` 读取 DNS；接口/路由/DNS 恢复决定由 Rust FFI 提供 |
| 网络发生了变化 | 内核（维护循环每 2 秒读一次） | 事件 `/v1/events` | 应用订阅 connectivity 并轮询 netstate 代次；NWPath 只供启动/旧内核后备；NE 定时读取 Rust 恢复决定 |
| 哪些网卡是隧道 | 内核 `policy::is_tunnel` | 系统扩展经 FFI | 已删除 NE 前缀副本，FFI 共用 policy |
| DNS 解析隐私及本机解析原因 | 内核 `dns::privacy`，各 Resolver 独立持有证据 | 鉴权 `/v1/dns/privacy`；应用 `DNSPrivacy` 解码、`DNSPrivacyReading` 措辞（`Core.dnsPrivacy`，“这台 Mac”检查器显示时 10 秒一读） | 按实际查询传输移交判定；无样本与不可观测项显式输出，应用只显示 |
| fake IP 与目标还原 | 内核 `fakeip::Pool`、`Router::destination` | 所有入口 | 已统一 |
| 连接走哪个出口 | 内核 `Router` | `/v1/trace`、`/v1/connections` | 已统一 |
| 单条连接的失败代码与阶段 | 内核 `connection_failure`（协议事实与类型），`conns::Traffic` 保存 | `/v1/connections` 的 `failure`、`failure_stage`；应用 `ConnectionFailure`（`Connection.failure`，代码复用 `CoreNetworkPath.Code`），措辞只在 `NetworkVerdictPresentation.connectionFailureText` | 独立连接代码表，不从 notes 推断；不属于当前问题板 |
| 服务可达性、明确地区受限与检测限频 | 内核 `services::Checker`（Reloader 持有），特征 `resources/service-checks.json` | 鉴权 `POST /v1/services/check`；应用 `ServiceChecks`（`Core` 持有：清单、触发、合并、是否支持）、`ServiceCheckReading`（措辞），预设 id 表 `ServiceCheckCatalog` 与特征文件由测试核对 | 路由用同一 preview Decision；网络读 netstate；失败用 K4；应用只显示，首页可达不证明播放或登录 |
| 节点真实连接质量 | 内核 `stats::quality`；Router 登记尝试和投影当前组选择 | `/v1/stats.quality`；应用 `TrafficStats.quality`（`ConnectionQuality`），写法与颜色只经 `ConnectionQualityReading`；活动页出现且出口层未知时 `POST /v1/network/exit-check` 只请内核做出口检测（`Core.demandExitCheck`） | 五分钟窗口，目标失败不惩罚节点；300/500 ms 档位是真实连接的建立时间（首次响应口径）；应用的 `LatencyClassification` 判的是测试往返延迟（100/200 ms，2026-12-11 起），两者各自持有 |
| 按出口的速度历史、本次运行的流量曲线、全部连接的质量总计 | 内核 `stats`（每秒一个样本、`run_history` 最多 120 段，越久每段越宽）与 `stats::quality::Tally` | `/v1/stats` 的 `history[].nodes`、`run`、`quality_total`；应用 `TrafficChartModel`、`RunTraffic`、`RunCard` | 应用只取样和显示，不用各出口的中位数推总计；窗口不显示时内核照常记录，回来后补齐 |
| 节点测试的三个读数与测试历史 | 内核 `Router::test_node`（建连耗时、首次响应、往返延迟），记录在 `stats::node_tests` | 测试端点与 `/v1/policies` 的读数字段，`GET /v1/nodes/history` | 2026-12-11 起手动、后台、脚本、API、命令行同一口径，每次都记，存于配置旁 `node-tests.jsonl`；url-test 按 `latency-metric` 选路（建连耗时各协议量到的位置不同，不参与选路）。应用的“延迟”是往返延迟，只经 `NodeTestResult.shownLatency` 换算；可用率读内核记录（`NodeTestHistory`），旧的 `node-quality.json` 改名留存、不显示 |
| 守护是否放行 | 内核 `guard`，复核 `Guard::audit` | `/v1/guard` | 已统一；UDP 的 `DatagramPermit` 在队列同步移交时核对网络、地址族与探测证据；`expected_guard` 与路由决定有一致性测试 |
| 节点 UDP 能力、守护 UDP 出口与 ECH 查询许可 | 内核 Router / Guard，DNS 重建 HTTPS 记录 | `/v1/guard`、路由追踪；应用只显示 | 配置许可、静态能力和实际检测分开 |
| 当前配置的节点范围 | 内核订阅展开 `AllNodes`，`Config.scoped_node_options` | `use=*`、Router 全局候选；停机预览按 NodeScope 与目录生成 | 缺省全部，空节为空；显式规则/策略引用保留 |
| 模板服务的候选地区排除 | 模板声明、内核subscription展开 | GroupDef动态来源过滤，native/YAML同一模型 | 已确认地区优先，未知才按模板正则；空拒绝，固定自定义成员不受来源过滤 |
| 要告诉用户的问题 | 内核 `problem` 代码，应用 `NoticeCatalog` 文案 | `/v1/problems`、事件 `problems` | 已统一 |
| 断网保护开关及 NE 全网接管要求 | 应用 `KillSwitchPolicy`，执行在辅助程序或系统扩展 | XPC / NE 连接选项；升级退出保留，IPv6 防绕行也要求全网接管 | 已统一 |
| 是否处在网页认证、断网保护为认证放行什么 | 内核 `netstate`（判定与认证页地址，`sync_pass`），netops 按固定模板写 pf 子锚点 `com.apple/250.SluiceGuard/captive` | Helper 的断网保护只挂载这个子锚点，内核消失与 Helper 启动时清空 | 已统一（12-17） |
| 系统代理接管 | 应用 `Core.takeoverSystem`，执行在辅助程序 | XPC | 已统一 |
| 内核意外退出后是否重启 | 应用网络恢复 `Core.networkEnvironmentChanged`，条件 `NetworkRecoveryGate.recovers`，退避 `NetworkRecoveryGate` | 应用内部；内核在失去 netops、通道丢帧或守卫被触发时自行退出，交由这里重启 | 已统一（2026-12-05 补上只开增强模式的情况）；应用未运行时没有人重启 |
| 内核实际能力 | 内核 `capability` | `/v1/status`、`capabilities.json` | 已统一 |

## 4. 目标架构

不推倒重写。约 17 万行 Rust 与 Swift（2026-12-17）一次重写会把已修好的问题重新引入，而且没有可靠的自动验证兜底。目标是在现有结构上，把“判断”和“执行”分开，把系统状态的维护统一成同一种做法。

### 4.1 判断在内核，外壳只执行和显示

内核是唯一的事实与决定层。应用、辅助程序、系统扩展是三层外壳：

- **应用**：显示内核的状态，把用户操作转成请求，编辑配置。它不判断网络、不推断原因（已有约定：不从日志或错误文字推断，见 `AGENTS.md`）。内核不运行时需要的少量判断，写明后备并在第 3 节登记。
- **辅助程序**：执行需要 root 的操作（启动内核、pf、写系统代理），不做策略判断。
- **系统扩展**：执行包转发和系统要求的隧道设置；设置的内容由内核决定，经 FFI 读取。

### 4.2 系统状态由“协调器”维护

凡是 Sluice 改动的系统状态（路由、隧道地址、DNS、转发、pf、系统代理），都由协调器维护。每个协调器有同样的形状：

1. **应有状态**：由配置和网络事实（第 3 节的所有者）算出，是纯函数，可单元测试。
2. **实际状态**：从系统读出，或用它自己记下的已做操作。
3. **纠正**：两者不一致就改，两个方向都能走，原地完成，失败时撤销已做的、下一轮重试。
4. **上报**：结果写到 `capability`，异常写到 `problem`。
5. **还原**：停止、崩溃（netops 的 `Ledger`）、下次启动时都能还原到开启前。

现有的协调器：`sysnet::Ipv6Routes`（IPv6）、`reclaim_routes`（隧道路由被占）、`refresh_pinned`（限定网卡的默认路由、DNS 跟随）、应用的 `TakeoverKeeper`（系统代理被占）。目标是所有系统改动都按这个形状写，由内核的维护循环统一驱动（应用侧的系统代理和辅助程序的 pf 按同样形状各自实现）。新写一个改系统的功能，先回答这五点。

### 4.3 两种后端，一张能力表

增强模式的两种后端（辅助程序 + utun、系统扩展）共用内核的判断。每项网络行为在能力表里写明两种后端各自是否支持、怎么实现。不支持的，在界面里如实显示，不默认“应该一样”。能力表在第 6.2 节，紧挨第 6.1 节的不变量表，新增行为时同时更新。

### 4.4 运行中自检

内核按不变量表（第 6.1 节）定期自检，不成立就上报问题，并写进诊断包。这把“用户发现问题”变成“内核先发现问题”。

已实现的证据入口是 `capability::record_check`，只接收所有者检查结果：sysnet 比较实际路由的接口与阻断/拒绝标志、SystemGuard 接管服务的手动 DNS、ForwardingGuard 的转发值，Guard 提供既有 audit/sweep 结果。
鉴权 `/v1/status.self_checks` 给出 checked/failed/unknown/repaired 与采样时刻；稳定结果写入 `capabilities.json`，沿用诊断脱敏。
不存在、未知、失败分别报告，不自动推导为通过。
NE 的路由归系统管理，没有原生实测时不提供 Helper 路由检查的通过结论。

Helper 的 pf 协调器独立执行同一模式：意图由状态文件持有，实际对照 Enabled、规范规则快照、local 表和父规则挂载；失效重载且确认，未知保留并重试；用户明确解除总传达到 Helper。工具运行有时间和输入/输出上限，停止路由审计的取消令牌限制在当前会话，避免旧维护在还原后重新添路由。完整 macOS/NE 生命周期验收仍见开发文档。

### 4.5 应用的 `Core`

`Core.swift` 是最大的热点。之前定过“不为文件组织而拆”（`development.md`“已定不做”），这一点不变。它变小的方式是把判断移回内核（第 4.1 节）：网络变化、主网络服务、物理网络这些判断移走后，`Core` 只剩状态同步和操作转发。

## 5. 重构路线

按顺序做，每一阶段都有验收标准；后续阶段的代码已写不等于前面阶段已验收。每一阶段的具体条目和进度记在 `development.md` 第 2 节“待办”第 1 项。

| 阶段 | 内容 | 验收 |
| --- | --- | --- |
| 0 止血 | IPv6 根治、维护循环始终运行；开发方法与发布门槛成文；恢复 CI（需用户处理账单） | IPv6 的 T-87 通过；CI 在 GitHub 上运行通过；发布按门槛执行 |
| 1 盘点与收归 | 按第 7.1 节的方法全仓盘点：重复判断、挂在无关条件上的任务、两后端差异、缺少还原的系统改动。第 2 节的四处副本已收归；新增副本继续按同样方法审查 | 第 3 节表里没有“待收回”；每类有一条自动检查（同 `the_ipv6_answer_has_one_source`） |
| 2 网络实验室 | 路由器虚拟机与场景脚本（`acceptance.md` 第 1 节），T-86、T-87 迁入，最简与全开两套配置 | 用户报过的每种网络都有自动用例；改动网络行为的提交都跑过 |
| 3 协调器与自检 | 现有系统改动按第 4.2 节的形状整理，内核自检上线 | 每个系统改动都有应有状态的单元测试和还原测试；自检在诊断包里可见 |
| 4 后端一致 | 能力表补齐；系统扩展的行为与辅助程序对齐或在界面说明 | 能力表无空格；系统扩展在专用机上跑过同一组实验室用例 |
| 5 真机积压清零 | `development.md`“需要真机确认”逐项在专用机验证 | 清单为空，或剩余项由用户明确接受 |

新功能与重构并行：新功能先想清楚怎么验证再做，触及核心路径（接管、路由、DNS、IPv6、守护、断网保护、休眠唤醒）的改动没有对应的自动测试不合入；新增的事实先登记到第 3 节，新增的系统改动按第 4.2 节的形状写，不再产生新的重复和补丁。

## 6. 不变量与两种后端
### 6.1 网络行为的不变量

每条写明由谁保证、由什么检查。新增 L3 行为时先在这里加一行。“自检”一列是内核运行中自己核对的项（第 4.4 节，已实现项与待实现项分别标注）。

| 规则 | 保证 | 检查 | 自检 |
| --- | --- | --- | --- |
| Mac 对外表现的 IPv6 能力不超过真实网络：没有可用 IPv6（含只有路由没有地址）或配置关闭 IPv6 时，应用连 IPv6 立即得到“无路由” | `ipv6net`、`sysnet::Ipv6Routes`、系统扩展 `followIPv6` | `ipv6net::tests`、`sysnet::tests::ipv6_follows_the_network`、T-87 | 规划 |
| 停止增强模式后，系统的路由、DNS、转发与开启前一致；内核或 netops 被强制结束时由另一方或下次启动还原 | `SystemGuard` 的 `Drop`、`privileged::Ledger::undo`、DNS 恢复记录 | T-13、T-16、T-86，`scripts/tun-check.sh after` | — |
| 任何连接都不发往 fake IP | `Router::refuse_fake_dial` | `router::destination::tests` | 计数已上报（鉴权 `/v1/status` 的 `fake_ip.dial_refused`，应为 0）；不作 `self_checks` 项 |
| 受守护的流量不直连，经过的节点出口在允许范围内 | `Router::guard_route` / `guard_watch`、`Guard::audit`、`Guard::sweep` | `the_audit_and_the_routing_decision_agree`、T-56、T-73–T-75 | 已有（`audit`、`sweep` 每 4 秒） |
| 维护中的 Held 路由与替换屏障始终保持 BLACKHOLE，接管路由没有 REJECT；查不到不能报告健康 | sysnet 的路由预期与 `audit_routes`；停止先撤销审计代次 | 故障/取消并发夹具、T-87 删除阻断路由恢复 | `self_checks.tunnel-routes`，失败为结构化问题 |
| 断网保护开着时始终放行系统的认证检测（`_captiveagent` 的 TCP 80/443，12-21：只在判定为网页认证时放行，系统加入 Wi‑Fi 时和登录后那次检测被挡，登录窗不弹、每次连都要重新认证）；处在网页认证时再多放行认证页地址的 80/443、`_mdnsresponder` 到该网络 DNS 的 53，都限物理网卡，判定变为已登录、换网络、内核退出时撤下 | `netstate::sync_pass`、`privileged::captive_rules` 与 `Ledger`、`KillSwitch.clearCaptive` | `KillSwitchTests.testTheSystemsWebLoginCheckAlwaysPassesOnItsTwoPortsOnly`、`the_web_login_pass_is_only_its_template`、`netops_clears_a_pass_its_core_left`、`the_web_login_pass_follows_the_verdict`、T-90 | — |
| 断网保护“已开启”须确认 pf Enabled、锚点规则、local 表、主规则调用及非 lo0 接口未 skip；状态文件只表示意图 | Helper KillSwitch 的串行维护器、限时工具运行器 | 纯验证表、超时/满管道、VM 清空锚点/关闭 pf/移除父调用/非 lo0 skip | Helper 每 2 秒对照，失败保留意图并重试；他方 skip 仅报告，不擅自撤销 |
| 守护 UDP 发送前独立检测出口并固定地址族，ECH 查询只经已验证代理且不下发真实地址 hints | Router 的 UDP 发送路径、Guard 检测、FakeDns | UDP/STUN 与 HTTPS/SVCB 夹具、T-86 隐私回归 | 过期与网络变化重新检测 |
| IPv6 受保护状态替换期间不撤空保护；失败保留阻断并重试 | `Ipv6Routes` 的临时 `/2` 阻断、NE 串行设置与 `includeAllNetworks` | `ipv6_stays_covered_at_every_step_and_after_every_failure`、`NetworkSettingsUpdateTests`、T-87 路由连续采样 | 维护循环 |
| 升级退出不解除已有断网保护；普通退出默认保留 | `KillSwitchPolicy::keepOnQuit`、Sparkle 安装委托、`Core.stopForQuit` | `EgressGuardTests`、`UpdateFeedTests`、T-84 | — |
| 断网保护只由用户的操作解除 | `KillSwitchPolicy` | `KillSwitchTests`、T-80 | — |
| 隧道对连不上的目标立即回应（TCP 复位、UDP 端口不可达），不让应用等超时 | `tun::handle_tcp` / `handle_udp`、`vendor/ipstack` 补丁 | `tun::tests`、T-86 | — |
| 增强模式的隧道路由都指向自己的隧道 | `reclaim_routes` | T-82 | 已有（每 4 秒，事件 `takeover`） |
| 增强模式不改任何物理网络服务的 DNS；Sluice 的 DNS 只挂在隧道自己的服务上（configd 临时键 `sysnet::TUNNEL_DNS_KEY`），写入它的进程消失时随之消失 | netops 的 `Op::TunnelDns`、`reconcile_owned_settings` 只核对并补回这个键 | `netops`、`sysconfig` 单元测试，T-86、T-90 | 维护循环补回被删的键 |
| 后台联网工作（订阅、规则集、测速、守护检测、应用的许可证与清单）先等网络就绪，网络造成的失败不记成资源或出口失败 | 内核 `netstate::wait_ready` 与 `Attempt`；应用 `NetworkGate` | `netstate` 测试 | — |
| 网络结论只来自 netstate；判断网络的探测（直连、网页认证）只经物理网卡直连，不经规则和节点；节点或单个目标的失败不推出网络不可用 | `netstate`、`path` 裁决；第一跳在 `util` 出站套接字处登记 | `netstate::tests` 的源码唯一来源检查（探测只在 netstate、层状态与裁决只在 netstate 构造、`network.not_ready` 只经 `Attempt`、探测不经 Router）、`the_path_tables_match_the_contract`、状态与切换表行为测试；应用侧 `NetworkVerdictOwnerTests`（不发网络健康类请求、`NWPathMonitor` 只在后备一处、层状态只在呈现模型变成结论）、`NetworkPathTests` | 内核与应用已实现（阶段 1–3）；实验室用例待做 |
| 内核运行期间恰好一个网络监视任务，属于当前 runtime：同一 runtime 重复调用不新建，runtime 结束任务随之结束，同进程新 runtime（NE 再次开启）重新建立并从未读取开始；不用进程级“启动过”标志守 Tokio 任务 | `netstate::spawn_monitor`（`ensure_running` 按 `runtime::Id` 与任务存活判断） | `netstate::tests::each_runtime_gets_its_own_monitor`、`no_process_flag_guards_a_runtime_task` | — |
| 受保护日志只由 Helper 写和删：目录和当前文件只可追加，归档不可变；72 小时内的归档不删，超过 7 天删除 | Helper `LogVault.swift` 的 `RotatingCoreLog` | `CoreLogWriterTests`、`scripts/vm/logvault.sh` | — |
| 缺省 `[Node Scope]` 是全部节点，存在但为空是明确不选节点 | 订阅展开 `AllNodes` | `subscription::tests` | — |
| Sluice 自己的出站连接不回到自己的隧道 | `util::egress_socket`、`bind_egress` | `util::tests`、T-14 | — |

### 6.2 两种增强模式后端的能力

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
| 守护的全机监测 | 内核读取（经 netops） | 应用把套接字送给内核（`GuardFlowFeed`） |
| 路由例外 | sysnet 增删路由 | TunnelSettings included/excludedRoutes，IPv6 仅在接管时设置；真实行为待验 |
| ICMP | tun 共用处理，特权原始套接字经 netops | tun 共用处理；受 NE 沙盒原始套接字权限限制，真实行为待验 |
| MITM 与 HTTP/SOCKS 局域网监听 | 共用内核 | 共用内核；监听地址权限依赖扩展沙盒，真实行为待验 |

## 7. 隐患盘点
### 7.1 方法

定期（每个阶段开始时，以及用户发现问题后）按类别全仓搜索。每找到一处，修掉、加自动检查，或在 7.2 登记。

| 类别 | 怎么找 |
| --- | --- |
| 同一判断多处写 | 对第 6 节和第 3 节的每个事实，搜它的读取方式（如 `router6`、`State:/Network/`、`utun` 前缀、`NWPathMonitor`），在内核、应用、系统扩展、辅助程序里各出现几次 |
| 挂在无关条件上 | 搜 `maintenance.spawn`、`tokio::spawn`、`Task {`、定时器，看每个的启动条件是不是它真正的前提 |
| 只有一个方向 | 搜 `Restart`、`static .*AtomicBool`、只在启动时读一次的系统状态，问“反过来会怎样” |
| 缺少还原 | 搜 `sysnet::sh`、`privileged::exec`、`networksetup`、`pfctl`，每个改动都要能在停止、崩溃、下次启动时还原 |
| 两后端差异 | 第 6.2 节的表，逐行在两边代码里确认 |
| 显示与实际不一致 | 界面上每个“已开启 / 已生效 / 已连接”，查它读的是内核实际状态还是应用自己的设置 |
| 平台行为假设 | 代码里对 macOS 行为的假设（字段在哪、权限怎么判、何时触发），每条要有实测依据，写在注释里 |

### 7.2 清单

“已核实”是查过代码或做过实验的，“待盘点”是按类别推断、还没逐项查的。

| 类别 | 内容 | 状态 |
| --- | --- | --- |
| 同一判断多处写 | 网络变化在内核、应用、系统扩展三处各自检测 | 已收归：应用读 netstate 事件/轮询，NWPath 仅后备；NE 恢复决定在 Rust |
| 同一判断多处写 | 隧道网卡前缀：内核 7 种，系统扩展 4 种 | 已收归，NE FFI 与源码唯一来源检查 |
| 同一判断多处写 | 上游 DNS 在系统扩展里由 Swift 读取 | 已收归，NE FFI 与源码唯一来源检查 |
| 同一判断多处写 | 应用直接读主网络服务（`SystemProxy.hasPrimaryService`） | 已收归，运行时读 primary_service，API 不可用/旧内核/启动前后备 |
| 挂在无关条件上 | 维护循环 | 已修（2026-11-30） |
| 挂在无关条件上 | 其余定时任务与后台工作 | 已完成本轮生产入口/所有者盘点，见 7.3；登记扩展至服务端、页面任务、Dispatch 回调与直接 HTTP。索引不是全仓安全证明 |
| 两后端差异 | 第 6.2 节的路由例外、ICMP、MITM、局域网监听 | 已按所有者核对代码路径，沙盒/系统实际效果保留专用机验收 |
| 生命周期与收尾 | 崩溃、强制结束、休眠时系统网络是否还原 | 虚拟机验证了一部分（T-86），真机待验 |
| 生命周期与收尾 | `netstate::spawn_monitor` 用进程级 `STARTED`，NE 在同进程重建 Tokio runtime 后不再创建监视任务 | 已修（12-05）：任务归属于所在 runtime（`ensure_running` 按 `runtime::Id` 与任务存活判断），新任务让状态机从未读取开始；同进程两个 runtime 依次各 1 个、重复调用不新建、并存时新者接管，源码检查禁止进程级标志守 Tokio 任务（6.1）。`live::spawn_identifier` 起的是系统线程，不属同类。原生 NE 连续开关两次后跟随换网未实测 |
| 发布与授权 | Release 工作流未传 `LICENSE_PUBLIC_KEY`，构建只警告，应用缺失或无法解析公钥时进入 `unchecked` | 已修（12-05）：打包脚本缺失或无效公钥即失败，开发构建须显式 `ALLOW_UNLICENSED_BUILD=1`，`RELEASE_BUILD=1` 禁止跳过；Release 工作流取 Secret 并与线上公钥比对，`site-release.sh` 发布前挂载两份 DMG 核对；`test_license_key.py`、`test-site-release.py`。应用侧 `unchecked` 未改（理由见 `release.md` 开头）。未真打包、未在 GitHub 跑工作流（需先配 Secret）；未检查线上安装包 |
| 判定语义 | netstate 的基础网络/后台就绪与应用旧网络阶段（`NetworkHealth`）的客户端 HTTP 路径可用性是不同观测，尚未统一结构化诊断 | 已收归：五层路径与裁决在内核，应用只显示，旧探测删除（2026-12-05）；各页改读呈现模型 `Core.networkVerdict`（阶段 2b），应用的旧网络阶段 `NetworkHealth` 整个删除（2026-12-07，只留链路后备 `linkUp` 与断网标记 `networkWasDown`）；源码检查 `NetworkVerdictOwnerTests`（含全库不再出现旧名字）；测试虚拟机真实窗口验证（网络为模拟，见 `acceptance.md` 1.1.2），真外网未验证 |
| 时机与并发 | 唤醒瞬间、多个定时任务同时到期、重载与换网同时发生 | 待在网络实验室里造 |
| 平台行为 | 手动配置 IPv6 的路由器只在全局 IPv6 状态里（已处理）；本地网络隐私；沙盒；macOS 升级后的变化 | 只能实测，进网络实验室 |
| 显示与实际不一致 | 界面上的“已生效”类状态 | capability/self_checks 接收所有者证据；Helper 不再以意图文件报告生效；未实测后端仍标 unknown，不以偏好冒充实际 |
| 权限与安全边界 | 辅助程序、netops 白名单、降权 | 有审查记录，真机待验 |
| 发布与升级 | 公证、真实升级与历史跨版本存档迁移 | 临时目录的配置/节点选择冲突、校验并发及逐步失败回滚已补；真实升级和公证待验 |
| 数据保留生命周期 | 无新上报时访问标识与守护明细不清理 | 已修：原服务 sweeper 调数据所有者，跨日/无流量/聚合到期回归；停机延后至启动 |
| 验证能力 | CI 自 2026-11-07 停止；测试矩阵未执行；没有可控的网络环境 | `architecture.md` 路线第 0、2 阶段 |

### 7.3 后台工作生命周期盘点

2026-12-02 按启动、等待、发布、结束四个边界复核现有所有者及新增登记位置。`resources/network-audit.json` 是 Rust/Swift 生产调用与闭包指纹索引；词法匹配可含同名普通方法，不是任务数量、AST 或安全证明。网站脚本另按页面生命周期人工审查。

| 所有者/范围 | 启动与等待 | 发布与结束 |
| --- | --- | --- |
| netstate、sysnet、netops、Helper、NE | 网络事实沿原所有者；Helper 队列串行；NE 生命周期代次与设置确认器 | 原路由/DNS/转发 journal、pf 实际复核与 NE stop/reset；实网效果仍按矩阵验收 |
| Router.Maintenance、RuleSet、ScriptHost | 活动配置维护、联网门闸；脚本异步测速按组原子去重 | 退休取消事件/测速/规则刷新，释放去重槽；已有连接及请求钩子仍随连接 |
| 协议 StreamTasks、JoinSet、UDP 关联 | 按连接/关联按需建立；DNS/Happy Eyeballs 子任务受调用者拥有 | 流 Drop 中止配套任务；JoinSet Drop 取消分支；XUDP/AnyTLS 关闭覆盖首包建连；SS/SS2022/SSR关闭覆盖队列等待，SOCKS回复JoinSet随控制结束并回收完成句柄，关联按完整活跃引用与实际双向活动回收且map硬限4096 |
| Core（含网络读数 `NetworkReading.swift`）、GuardFlowFeed、订阅/规则/出口读取 | 配置、控制与网络代次；后台网络经 NetworkGate，页面读取按任务身份 | 只接收匹配代次；停止/隐藏按页面或 Core 所有者取消；明确提交的保存/导入操作允许完成并由写入入口复核 |
| OptionalFeatures、AccountUsageRefresh、TokenUsageStore、ClaudeRestoreWork | 扩展开关持有任务；账号请求复核登录，扫描本地日志 | 停止传取消；await 后不发布旧用量/门闸/时间线/错误；扫描分块检查取消并在保存前复核 |
| GuardPresetFeed、GuardAppScan、两个 Reporter、License、ReportCenter | 原功能许可与网络门闸；上报发送合并 | 等待后重查许可，撤回或取消不发送/记成功；许可证保留凭据代次、报告保留同意范围 |
| ObservationWatch、窗口观察者、菜单预取、目录监视、节点质量记录 | 持有者或进程级单例启动；队列合并/延迟保存 | weak 捕获、取消句柄、移除观察者；路由追踪关闭时移除其 token；不另造网络判断 |
| runTool、external | 命令任务/已安装配置拥有子进程 | runTool 取消传至直属子进程；external 保留未回收 leader 的组身份，TERM/KILL 整组后回收，等待不占管理锁 |
| Service、HTTP 请求、Store | 进程级 sweeper；密码哈希有界池；HTTP/邮件已有时限 | 请求后复核凭据；Store 事务拥有提交，取消不回滚已经提交的操作；停机后维护在下次启动续做 |

取消是协作边界：已经提交的事务、已发送的请求、同步文件/OS 读取不能撤回，不能声称取消后从未发生。Token 扫描在开始写账本前复核取消，不承诺中断已开始的原子写；通用命令工具管理直属子进程，只有 external 管理它创建的整个进程组。原生 NE、真实休眠/换网、Linux 专用拓扑及长跑属于运行验收，仍按测试矩阵待验。

## 8. 特权边界与安全模型

增强模式的系统操作需要 root。这一节写谁以什么身份运行、谁能驱动谁、靠什么校验，以及目前已知的弱点。具体的重试间隔、超时等数值以代码为准。

### 8.1 安装与协议

- Helper 以 root 由 launchd 运行。正式的 Developer ID 构建走 `SMAppService` 注册（用户在“系统设置 › 登录项与扩展”批准一次）；ad-hoc 构建优先复用已能握手的 Helper，不可用时走兼容安装：把 Helper 和内核装到 root 所有的 `/Library/PrivilegedHelperTools/dev.sluice.Sluice`，由系统请求一次管理员授权。两种方式的 launchd 配置都带 `RunAtLoad`，开机时在任何用户登录前启动。
- 协议版本以 `apps/macos/Sources/SluiceHelperShared/HelperProtocol.swift` 为准（当前 10）；已安装版本以实际握手为准。版本过旧时，启动检查、设置页和接管共用 `HelperClient.once` 的同一个修复任务，同一时间只做一次重新注册或安装。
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
- **配置文件**：内核以配置文件所有者的身份运行（`run --as-owner`，root 所有的配置让整个内核以 root 运行），所以 Helper 只为调用方自己账户的配置启动内核（协议 11，`acceptedProfilePath`）：解析符号链接后必须是只有一个链接的普通文件，所有者是连接的有效 uid（来自 audit token），组和其他人不可写；上级目录只能属于 root 或调用方，别人可写的只允许 root 所有且带粘滞位的目录（如 `/private/tmp`）。只有 root 调用方（命令行测试）能用 root 所有的配置。内核再核对一次（`profile_owner`）：拒绝符号链接和多链接文件，防止 Helper 检查后被换成别人的或 root 的文件。这样另一个账户不能借 Helper 以他人或 root 身份运行内核、读取 root 文件。
- **已知弱点（ad-hoc 构建）**：能写入 `Sluice.app` 的人可以替换应用本体去驱动 Helper，以自己的身份运行内核，让它监听端口、改路由和 DNS（内核的 netops 部分有 root 权限）。正式发布应使用 Developer ID 签名并公证。整个模型以 launchd 运行的 Helper 本身可信为前提。

### 8.4 崩溃、退出与断网保护

- App 崩溃或被强杀时，增强模式的内核继续运行，路由、DNS、断网保护和系统代理保持原样，等重新打开的 App 用 `adopt` 接管（同一配置、同一 PID 才接管）。没有 Helper 内核时（普通系统代理），App 结束立即恢复系统代理。
- 断网保护是 pf 锚点 `com.apple/250.SluiceGuard`（规则见 `KillSwitch.rules`）：所有进程（含 root 与系统账户）的 TCP、UDP 只能经内核自己的 utun（`TunnelOwner.core` 从进程持有的控制套接字读出）、以内核专用组发出，或发往本机、私有网段、组播与广播；网页认证期间另有子锚点放行系统检测与认证页（见第 6.1 节）。pf 的 `user` 条件只对 TCP 和 UDP 生效，ICMP 不在保护范围内。保护只由用户的操作解除；Helper 每两秒对照 pf 的实际状态，偏差重新加载并确认（不变量见第 6.1 节）。
- 休眠不停代理：系统代理、隧道和路由保留，内核按休眠时钟识别唤醒后重建会话。

### 8.5 受保护日志

日志的唯一留存处是 Helper 管理的 `/Library/Logs/Sluice`（协议 10 起）：`core.log` 收内核输出（Helper 启动的直接写，应用自己启动的经 XPC `appendLog` 交来），`events.log` 收应用的事件；`~/Library/Logs/Sluice` 只是工作副本。Helper 不可用时应用退回未保护的本地日志，并在诊断包里注明。这些标记挡得住普通用户、清理工具和不先清标记的删除，挡不住持有 root 并专门清除标记的人。
