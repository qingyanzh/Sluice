# 架构：现状、目标与重构路线

这份文档写 Sluice 由哪些部分组成、每个事实和决定归谁、要演进到什么结构、按什么顺序改。怎么开发（排查、设计、测试、发布、复盘的流程）写在 `engineering.md`；进度写在 `development.md`；代码分布的细节写在 `AGENTS.md`。三者分工固定，不互相复制内容。

## 0. 产品定位（2026-11-20 定）
- Sluice 是**功能强大的专业网络代理软件**。主线是**自定义配置**：策略组、规则、DNS、MITM、重写等能力要完整、专业，按专业用户的需要来做。
- **智能配置是给新手的兼容选项**：规则由 Sluice 托管、随模板更新，可以取消托管，取消后就是一份自定义配置。新功能先保证自定义配置完整，智能配置只要能用、不出错。
- **导入只取节点**：不论导入什么，只得到节点；配置的分流规则都在 Sluice 里写。
- **节点全局共享**：订阅、手动节点和链路属于整个应用，不属于某份配置；配置只决定怎么分流。
- **Surge 只作参考**（2026-11-25 定）：按对 Sluice 用户的价值决定做不做，不为兼容而做。取舍清单见 `development.md`“已定不做”。

## 1. 组成

| 部分 | 位置 | 运行身份 | 职责 |
| --- | --- | --- | --- |
| 内核 | `src/`（Rust，约 6 万行） | 普通进程（系统代理）；增强模式下由辅助程序启动，降为配置所属用户（`privileged::prepare`） | 入站、出站协议、规则与路由、DNS、fake IP、MITM、脚本、订阅、守护、网络状态判定、控制 API |
| netops | 同一个可执行文件的 `netops` 模式 | root | 只执行白名单里的系统命令（`privileged::check`），代建出站套接字，内核异常退出时还原 |
| 应用 | `apps/macos/Sources/SluiceApp`（SwiftUI，约 5 万行） | 用户 | 界面、配置编辑、节点库、系统代理接管、通知、账号扩展 |
| 辅助程序 | `apps/macos/Sources/SluiceHelper` | root，launchd | 启动内核（增强模式）、断网保护（pf）、系统代理写入 |
| 系统扩展 | `apps/macos/Sources/SluiceTunnel` | 系统扩展沙盒 | 增强模式的另一种后端：把包交给进程内的内核（`tunnel_ffi`） |
| 菜单栏程序 | `SluiceMenuBar`、`SluiceMenuKit` | 用户 | 全屏时也能显示的菜单 |
| 服务端 | `server/` | Linux 服务 | 账户、许可证、订单、后台、守护预设与上报 |
| 官网 | `website/` | 静态 | 下载、文档、后台前端 |

## 2. 现状评估（2026-11-30）

依据是代码、提交历史和开发记录，不是印象。

- **节奏**：2026-10-29 到 11-30 共 719 个提交，功能面持续扩大（协议、守护、账号切换、用量统计、后台）。
- **热点**：最近 300 个提交里改动最多的是 `Core.swift`（52 次，2464 行）、`router.rs`、`main.rs`、`api.rs`、`Views.swift`。热点意味着职责过多或边界不稳。
- **严重问题的分布**：用户发现、标为“根治”的几次（11-27 负载高时误判换网并断开全部受守护连接；11-28 误报泄漏、隧道不回应连不上的目标、微信 IPv6；11-29 唤醒后成批失败；11-30 IPv6 再次出现、维护循环挂在无关条件上）全部属于同一类：**网络状态的判定和切换**。协议、规则、界面类问题多在测试里被发现，这一类却都在用户的电脑上暴露。
- **原因**（复盘见 `postmortems.md`）：同一个事实在多处各自判断；系统状态只在启动时决定一次、按事件打补丁；两种增强模式后端各写一套；验证环境造不出用户的网络；自动化验证停摆（CI 自 11-07 不运行，测试矩阵 78 项未执行）。
- **已核实的重复**：
  - 网络变化：内核（`policy::NetworkEnvironment` 与 `router/health.rs` 的维护循环）、应用（`SluiceApp.swift` 的 `NWPathMonitor`，再调 `POST /v1/network/refresh`）、系统扩展（`PacketTunnelProvider.observePhysicalPaths`）三处各自检测。
  - 隧道网卡：内核 `policy::is_tunnel` 认 7 种前缀，系统扩展认 4 种。
  - 上游 DNS：辅助程序下由内核读取（`sysnet` 的物理网络 DNS），系统扩展下由 Swift 读取（`PacketTunnelProvider.systemDNS`）后传给内核。
  - 主网络服务：应用 `SystemProxy.hasPrimaryService` 直接读系统状态，内核另有 `policy::physical_network`。

## 3. 事实与决定的归属

一个事实或决定只有一个所有者。其他部分只读取所有者的结果；需要在内核不运行时也能用的（例如应用启动前），在下表写明后备做法和它与所有者不一致时以谁为准。新增事实先在这里登记。

| 事实或决定 | 所有者 | 读取方式 | 现状 |
| --- | --- | --- | --- |
| 网络是否可用（离线、已连接、已联网、代次、暗唤醒） | 内核 `netstate` | `/v1/status` 的 `connectivity`；应用后台请求经 `NetworkGate` | 已统一。内核不运行时 `NetworkGate` 看物理连接（后备） |
| 网络是否有可用 IPv6 | 内核 `ipv6net` | 增强模式 `Ipv6Routes`；系统扩展 `sluice_ipv6_reach` | 已统一（2026-11-30），有自动检查 |
| 主网络服务是否存在 | 内核 `policy::primary_service` | 鉴权 `/v1/status` 的 `primary_service` | API 不可用、旧内核或启动前由 SystemProxy 后备 |
| 物理网络（网卡、路由器、DNS） | 内核 `policy::physical_network` | 内核内部；系统扩展应改经 FFI | NE 经 `sluice_physical_dns` 读取 DNS；接口/路由/DNS 恢复决定由 Rust FFI 提供 |
| 网络发生了变化 | 内核（维护循环每 2 秒读一次） | 事件 `/v1/events` | 应用订阅 connectivity 并轮询 netstate 代次；NWPath 只供启动/旧内核后备；NE 定时读取 Rust 恢复决定 |
| 哪些网卡是隧道 | 内核 `policy::is_tunnel` | 系统扩展应改经 FFI | 已删除 NE 前缀副本，FFI 共用 policy |
| fake IP 与目标还原 | 内核 `fakeip::Pool`、`Router::destination` | 所有入口 | 已统一 |
| 连接走哪个出口 | 内核 `Router` | `/v1/trace`、`/v1/connections` | 已统一 |
| 守护是否放行 | 内核 `guard`，复核 `Guard::audit` | `/v1/guard` | 已统一；UDP 的 `DatagramPermit` 在队列同步移交时核对网络、地址族与探测证据；`expected_guard` 与路由决定有一致性测试 |
| 节点 UDP 能力、守护 UDP 出口与 ECH 查询许可 | 内核 Router / Guard，DNS 重建 HTTPS 记录 | `/v1/guard`、路由追踪；应用只显示 | 配置许可、静态能力和实际检测分开 |
| 当前配置的节点范围 | 内核订阅展开 `AllNodes`，`Config.scoped_node_options` | `use=*`、Router 全局候选；停机预览按 NodeScope 与目录生成 | 缺省全部，空节为空；显式规则/策略引用保留 |
| 模板服务的候选地区排除 | 模板声明、内核subscription展开 | GroupDef动态来源过滤，native/YAML同一模型 | 已确认地区优先，未知才按模板正则；空拒绝，固定自定义成员不受来源过滤 |
| 要告诉用户的问题 | 内核 `problem` 代码，应用 `NoticeCatalog` 文案 | `/v1/problems`、事件 `problems` | 已统一 |
| 断网保护开关及 NE 全网接管要求 | 应用 `KillSwitchPolicy`，执行在辅助程序或系统扩展 | XPC / NE 连接选项；升级退出保留，IPv6 防绕行也要求全网接管 | 已统一 |
| 系统代理接管 | 应用 `Core.takeoverSystem`，执行在辅助程序 | XPC | 已统一 |
| 内核实际能力 | 内核 `capability` | `/v1/status`、`capabilities.json` | 已统一 |

## 4. 目标架构

不推倒重写。11 万行代码一次重写会把已修好的问题重新引入，而且没有可靠的自动验证兜底。目标是在现有结构上，把“判断”和“执行”分开，把系统状态的维护统一成同一种做法。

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

已实现的证据入口是 `capability::record_check`，只接收所有者检查结果：sysnet 比较实际路由的接口与阻断/拒绝标志、SystemGuard 接管服务的手动 DNS、ForwardingGuard 的转发值，Guard 提供既有 audit/sweep 结果。鉴权 `/v1/status.self_checks` 给出 checked/failed/unknown/repaired 与采样时刻；稳定结果写入 `capabilities.json`，沿用诊断脱敏。不存在、未知、失败分别报告，不自动推导为通过。NE 的路由归系统管理，没有原生实测时不提供 Helper 路由检查的通过结论。

Helper 的 pf 协调器独立执行同一模式：意图由状态文件持有，实际对照 Enabled、规范规则快照、local 表和父规则挂载；失效重载且确认，未知保留并重试；用户明确解除总传达到 Helper。工具运行有时间和输入/输出上限，停止路由审计的取消令牌限制在当前会话，避免旧维护在还原后重新添路由。完整 macOS/NE 生命周期验收仍见开发文档。

### 4.5 应用的 `Core`

`Core.swift` 是最大的热点。之前定过“不为文件组织而拆”（`development.md`“已定不做”），这一点不变。它变小的方式是把判断移回内核（第 4.1 节）：网络变化、主网络服务、物理网络这些判断移走后，`Core` 只剩状态同步和操作转发。

## 5. 重构路线

按顺序做，每一阶段都有验收标准；上一阶段没验收，下一阶段不开始。每一阶段的具体条目和进度记在 `development.md` 第 2 节“待办”第 1 项。

| 阶段 | 内容 | 验收 |
| --- | --- | --- |
| 0 止血 | IPv6 根治、维护循环始终运行；开发方法与发布门槛成文；恢复 CI（需用户处理账单） | IPv6 的 T-87 通过；CI 在 GitHub 上运行通过；发布按门槛执行 |
| 1 盘点与收归 | 按第 7.1 节的方法全仓盘点：重复判断、挂在无关条件上的任务、两后端差异、缺少还原的系统改动。第 2 节已核实的四处先收回内核 | 第 3 节表里没有“待收回”；每类有一条自动检查（同 `the_ipv6_answer_has_one_source`） |
| 2 网络实验室 | 路由器虚拟机与场景脚本（`engineering.md` 第 7 节），T-86、T-87 迁入，最简与全开两套配置 | 用户报过的每种网络都有自动用例；改动网络行为的提交都跑过 |
| 3 协调器与自检 | 现有系统改动按第 4.2 节的形状整理，内核自检上线 | 每个系统改动都有应有状态的单元测试和还原测试；自检在诊断包里可见 |
| 4 后端一致 | 能力表补齐；系统扩展的行为与辅助程序对齐或在界面说明 | 能力表无空格；系统扩展在专用机上跑过同一组实验室用例 |
| 5 真机积压清零 | `development.md`“需要真机确认”逐项在专用机验证 | 清单为空，或剩余项由用户明确接受 |

新功能与重构并行（用户 2026-11-30 决定不暂缓）：新功能按 `engineering.md` 的改动分级做设计和验证，触及核心路径（接管、路由、DNS、IPv6、守护、断网保护、休眠唤醒）的改动没有对应的自动测试不合入；新增的事实先登记到第 3 节，新增的系统改动按第 4.2 节的形状写，不再产生新的重复和补丁。

## 6. 不变量与两种后端
### 6.1 网络行为的不变量

每条写明由谁保证、由什么检查。新增 L3 行为时先在这里加一行。“自检”一列是内核运行中自己核对的项（`architecture.md` 第 4.4 节，规划中）。

| 规则 | 保证 | 检查 | 自检 |
| --- | --- | --- | --- |
| Mac 对外表现的 IPv6 能力不超过真实网络：没有可用 IPv6（含只有路由没有地址）或配置关闭 IPv6 时，应用连 IPv6 立即得到“无路由” | `ipv6net`、`sysnet::Ipv6Routes`、系统扩展 `followIPv6` | `ipv6net::tests`、`sysnet::tests::ipv6_follows_the_network`、T-87 | 规划 |
| 停止增强模式后，系统的路由、DNS、转发与开启前一致；内核或 netops 被强制结束时由另一方或下次启动还原 | `SystemGuard` 的 `Drop`、`privileged::Ledger::undo`、DNS 恢复记录 | T-13、T-16、T-86，`scripts/tun-check.sh after` | — |
| 任何连接都不发往 fake IP | `Router::refuse_fake_dial` | `router::destination::tests` | `fake_ip.dial_refused` 为 0（规划上报） |
| 受守护的流量不直连，经过的节点出口在允许范围内 | `Router::guard_route` / `guard_watch`、`Guard::audit`、`Guard::sweep` | `the_audit_and_the_routing_decision_agree`、T-56、T-73–T-75 | 已有（`audit`、`sweep` 每 4 秒） |
| 维护中的 Held 路由与替换屏障始终保持 BLACKHOLE，接管路由没有 REJECT；查不到不能报告健康 | sysnet 的路由预期与 `audit_routes`；停止先撤销审计代次 | 故障/取消并发夹具、T-87 删除阻断路由恢复 | `self_checks.tunnel-routes`，失败为结构化问题 |
| 断网保护“已开启”须确认 pf Enabled、锚点规则、local 表、主规则调用及非 lo0 接口未 skip；状态文件只表示意图 | Helper KillSwitch 的串行维护器、限时工具运行器 | 纯验证表、超时/满管道、VM 清空锚点/关闭 pf/移除父调用/非 lo0 skip | Helper 每 2 秒对照，失败保留意图并重试；他方 skip 仅报告，不擅自撤销 |
| 守护 UDP 发送前独立检测出口并固定地址族，ECH 查询只经已验证代理且不下发真实地址 hints | Router 的 UDP 发送路径、Guard 检测、FakeDns | UDP/STUN 与 HTTPS/SVCB 夹具、T-86 隐私回归 | 过期与网络变化重新检测 |
| IPv6 受保护状态替换期间不撤空保护；失败保留阻断并重试 | `Ipv6Routes` 的临时 `/2` 阻断、NE 串行设置与 `includeAllNetworks` | `ipv6_stays_covered_at_every_step_and_after_every_failure`、`NetworkSettingsUpdateTests`、T-87 路由连续采样 | 维护循环 |
| 升级退出不解除已有断网保护；普通退出默认保留 | `KillSwitchPolicy::keepOnQuit`、Sparkle 安装委托、`Core.stopForQuit` | `EgressGuardTests`、`UpdateFeedTests`、T-84 | — |
| 断网保护只由用户的操作解除 | `KillSwitchPolicy` | `KillSwitchTests`、T-80 | — |
| 隧道对连不上的目标立即回应（TCP 复位、UDP 端口不可达），不让应用等超时 | `tun::handle_tcp` / `handle_udp`、`vendor/ipstack` 补丁 | `tun::tests`、T-86 | — |
| 增强模式的隧道路由都指向自己的隧道 | `reclaim_routes` | T-82 | 已有（每 4 秒，事件 `takeover`） |
| Sluice 自己的出站连接不回到自己的隧道 | `util::egress_socket`、`bind_egress` | `util::tests`、T-14 | — |

### 6.2 两种增强模式后端的能力

| 行为 | 辅助程序（utun） | 系统扩展 |
| --- | --- | --- |
| IPv6 跟随网络 | 接管 / 阻断 / 不动，原地切换 | 有 IPv6 时带 IPv6 设置，没有时不带；只确认成功应用，失败定期重试；防绕行开启时同时启用 `includeAllNetworks` |
| 断网保护 | pf 锚点，只放行内核自己的 utun（`KillSwitch.swift`） | 系统的 `includeAllNetworks`（`NetworkExtensionController`，改动时重启隧道）；与“没有 IPv6 时不带 IPv6 设置”合用时应用连 IPv6 得到什么回应，待核对 |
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

定期（每个阶段开始时，以及每次复盘后）按类别全仓搜索。每找到一处，修掉、加自动检查，或在 7.2 登记。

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
| Core、NetworkHealth、GuardFlowFeed、订阅/规则/出口读取 | 配置、控制与网络代次；后台网络经 NetworkGate，页面读取按任务身份 | 只接收匹配代次；停止/隐藏按页面或 Core 所有者取消；明确提交的保存/导入操作允许完成并由写入入口复核 |
| OptionalFeatures、AccountUsageRefresh、TokenUsageStore、ClaudeRestoreWork | 扩展开关持有任务；账号请求复核登录，扫描本地日志 | 停止传取消；await 后不发布旧用量/门闸/时间线/错误；扫描分块检查取消并在保存前复核 |
| GuardPresetFeed、GuardAppScan、两个 Reporter、License、ReportCenter | 原功能许可与网络门闸；上报发送合并 | 等待后重查许可，撤回或取消不发送/记成功；许可证保留凭据代次、报告保留同意范围 |
| ObservationWatch、窗口观察者、菜单预取、目录监视、节点质量记录 | 持有者或进程级单例启动；队列合并/延迟保存 | weak 捕获、取消句柄、移除观察者；路由追踪关闭时移除其 token；不另造网络判断 |
| runTool、external | 命令任务/已安装配置拥有子进程 | runTool 取消传至直属子进程；external 保留未回收 leader 的组身份，TERM/KILL 整组后回收，等待不占管理锁 |
| Service、HTTP 请求、Store | 进程级 sweeper；密码哈希有界池；HTTP/邮件已有时限 | 请求后复核凭据；Store 事务拥有提交，取消不回滚已经提交的操作；停机后维护在下次启动续做 |

取消是协作边界：已经提交的事务、已发送的请求、同步文件/OS 读取不能撤回，不能声称取消后从未发生。Token 扫描在开始写账本前复核取消，不承诺中断已开始的原子写；通用命令工具管理直属子进程，只有 external 管理它创建的整个进程组。原生 NE、真实休眠/换网、Linux 专用拓扑及长跑属于运行验收，仍按测试矩阵待验。
