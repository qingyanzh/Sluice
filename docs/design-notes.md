# 设计决定记录

带日期的设计决定记录（相当于 ADR）：每节写当时的问题与证据、定下的规则、状态切换和验证方案，按主题归组。

- **它是历史记录，不是现行说明。** 现行的规则、归属和不变量以 `architecture.md` 为准；当前行为以代码和测试为准；进度以 `development.md` 为准。
- **只追加，不回改结论。** 新的设计推翻旧的时，在所属主题新写一节并注明取代哪一节；旧节保留当时的原因。文中提到的文件与符号由文档检查核对仍然存在，已删除的写成普通文字并注明删除它的提交。
- L2、L3 的新设计按 `engineering.md` 第 5.1 节写在这里。

<!-- toc -->
- [网络与接管](#网络与接管)
- [出口守护与隐私](#出口守护与隐私)
- [节点、配置与资源](#节点配置与资源)
- [协议与传输](#协议与传输)
- [权限、数据与服务端](#权限数据与服务端)
- [工程与验证](#工程与验证)
- [活动页的内核能力](#活动页的内核能力)
<!-- /toc -->

## 网络与接管

### 网络结论的归属：一条路径、五层、内核一个裁决（2026-12-05，L2 设计，方案已定，待用户确认后实现）

处理 `architecture.md` 7.2 “判定语义”一行。方案由主会话按用户授权从全局定下（下面“已定的决定”），本节只是设计，未改代码。`architecture.md` 第 3 节、6.1、7.2 的改动写在“拟改文字”里，确认后随实现一起改。前提：`netstate-monitor` 分支已合入（`netstate::spawn_monitor` 每个 runtime 一个监视任务，新任务开始时状态回到未知），本设计在它的结构上增加，不改监视任务的归属。

**问题与证据**（只读核对代码，没有在运行的程序里复现；后果按代码推出）

- 现在有两个判断者：
  - 内核 `src/netstate.rs`：离线 / 已连接（未证实）/ 已联网 / 未知，证据是本代次内任一到公网地址的 TCP 成功（Sluice 自己的连接 `netstate::note_success`，或直连 223.5.5.5、1.1.1.1、8.8.8.8 的 443 握手）。已联网在本代次内不回退：路由器还在、上游断了，内核察觉不到。经 `/v1/status` 的 `connectivity`（`src/api.rs:571`）给应用。
  - 应用 当时的 NetworkHealth.swift（今 `apps/macos/Sources/SluiceApp/NetworkReading.swift`）：`NetworkHealthProbe.check` 每 15 秒（失败后 5 秒）向三个网址发 HTTP 请求，两轮全失败为“已连接网络，但暂时无法联网”。内核运行时请求经 Sluice 的 HTTP 监听（`networkHealthProxy`（阶段 3 已删），`Core.swift:134`），即经规则和节点；失败一律记为 `false`，没有原因（当时 NetworkHealth.swift 第 120 行）。
- 界面结论都读 `NetworkHealth.phase`：活动页结论与信号块（`ActivityOverview.swift:84-89、111、121-129、310-318`）、通知列表“当前”项 `NoticeStrip.standingItems`（`AppEvents.swift:369-374`）与 `NoticeCatalog.networkOffline`、`NoticeCatalog.networkRestored`、侧栏（`ProfileSwitcher.swift:75-87`）、守护页 `EgressGuardPresentation.overall`、`EgressGuardPresentation.badge`（`EgressGuard.swift:1481-1518`）与拦截记录（`EgressGuardView.swift:587、782`）、桌面卡片（`DesktopCards.swift:480-554`）、换网后守护复检的前提（`EgressGuard.swift:1201`）。菜单栏程序与系统扩展里没有网络结论。
- 内核不运行或旧内核时，物理连接来自 NWPath（只看 Wi-Fi 与有线，`SluiceApp.swift:121-139`，`PhysicalNetworkAvailability`）；内核运行且有 `connectivity` 时 NWPath 已被忽略。停机时后台闸门 `Core.networkReadyForBackground` 看 NWPath 与唤醒后 10 秒。
- 由此产生的问题：
  1. 节点坏了说成网络不可用：三个网址都被规则送到同一个坏出口时，界面写“无法联网 / 等待联网”，发 `app.network_offline` 通知；守护总览在这时不把 failed 节点算作问题（`EgressGuard.swift:1481`），“出口异常”被盖住。
  2. 反过来，有一个网址按规则直连成功，节点坏了也显示“可用”。结论随配置变化。
  3. 失败没有原因：DNS、认证跳转、代理 502、TLS、超时不分。
  4. 探测从失败变成功就调用 `Core.networkEnvironmentChanged`（`NetworkHealth.swift:232-236`），把“检测目标恢复”当成网络变化，走接管恢复。
  5. 活动页在“恢复中”“检查中”时依据仍写“已联网，没有待处理的问题”。
  6. `network.not_ready` 有两种含义：`netstate::Attempt` 的“网络未就绪”，和 `sysnet.rs:227` 自己读默认路由的“增强模式未启动”。
  7. 认证网络：应用探测不跟随跳转，判“无法联网”；netstate 只做 TCP 握手，认证网络常放行握手，判“已联网”。都不说“需要网页认证”。

**模型：一条路径、五层**

网络问题统一看成一条路径上的五层。每层只有一个所有者，只由证据驱动；层的状态是“正常 / 失败 / 未知”。

| 层 | 问的是 | 证据 | 所有者 | 失败时显示 |
| --- | --- | --- | --- | --- |
| 1 链路 | 有没有物理网络（主服务、路由器） | 动态存储里的主物理服务与路由器（现有监视任务每秒读） | netstate | 网络已断开 |
| 2 认证 | 网络是否要求网页认证 | 经物理网卡直连的明文 HTTP 探测被跳转到别的主机或正文被改写；不经任何节点 | netstate | 需要网页认证 |
| 3 外网 | 经物理网卡能否到达公网 | 第一跳：经物理网卡发出的每个连接（直连目标，或节点服务器本身）的建立结果，都在 `util` 的出站套接字处登记；必要时对多个任播地址的直连探测 | netstate | 外网不通 |
| 4 出口 | 兜底路由（`MATCH`/`FINAL` 解析到的当前节点）能否转发；其他策略组的节点问题只作分组证据，不进裁决 | 被动：K1 真实质量（`stats::quality`，Router 登记）；空闲且需要时按需检测，复用 `services::Checker` 的线路、限频与 K4 代码 | `stats::quality` / Router | 出口异常（节点与原因） |
| 5 目标 | 某个站点能否访问、为什么不能 | K4 连接失败代码（`connection_failure`）与 `services::Checker` 的结果 | 现有所有者不变 | 目标行（目标、线路、原因） |

- 判断网络的探测（第 2、3 层）一律经物理网卡直连，即 `util::egress_socket` 那条路，永远不经规则和节点。结论不随配置变化，问题 1、2 从根上消失。断网保护按内核的组放行（`KillSwitch.swift`），直连探测不受它挡；实现时核对一次。
- **裁决** = 从下往上第一个失败的层。某层未知、其上有失败时，裁决是“正在确认（未知的那层）”，上层的失败只作证据显示，不当结论（网络未证实时不把节点失败报出来，也不把节点失败归给网络）。全部正常时裁决为正常；没有出口样本时第 4 层为未知，不算失败。
- 第 5 层只给目标行，不进入整体裁决：单个站点失败永远不代表网络或出口。

**`/v1/status` 的 `path`**（新增字段，`connectivity` 保留给旧应用）

```json
"path": {
  "generation": 12,
  "verdict": { "layer": "exit", "state": "failed" },
  "layers": [
    { "layer": "link",    "state": "ok",      "since_ms": 0, "source": "dynamic_store" },
    { "layer": "captive", "state": "ok",      "since_ms": 0, "source": "direct_http" },
    { "layer": "internet","state": "ok",      "since_ms": 0, "source": "own_connection" },
    { "layer": "exit",    "state": "failed",  "since_ms": 0, "source": "quality", "code": "connection.timeout", "stage": "node", "node": "HK 01" }
  ]
}
```

层名、状态名、来源名与原因代码各有一张固定表，由 Rust 契约测试核对 Swift 解码。原因代码沿用 K4 的 `connection.*`；链路、认证、外网另加 `network.*` 的少量代码（无路由器、认证跳转、正文改写、外网无回应），只用于 `path`，不进问题板。事件 `connectivity` 改为在裁决或任一层状态变化时也发。

**规则（必须始终成立）**

1. 全仓只有内核一个网络判断者。应用不发起任何网络健康类请求，不自己构造网络结论，只显示裁决与各层证据。
2. 界面上的结论 = 所有者的裁决 + 证据 + 来源；分层的问题显示最低一层的失败。
3. 按“第一跳”分层：经物理网卡的连接建立（直连目标或节点服务器的 TCP 握手、UDP 收到首个回包）的结果是第 3 层证据；第一跳建立之后的失败（代理握手、认证、节点转发、目标响应）只进第 4、5 层。单个目标的失败不进入第 1–4 层。UDP 的超时不算第 3 层失败（无回包不能区分丢包与被挡），收到回包算成功。
4. 外网层可以回退：本代次已证实联网后，短时间内至少两个不同目的地的第一跳都是网络层失败（超时、不可达；对方拒绝说明网络是通的，不算），且其间没有任何第一跳成功，再由一次直连探测确认，才判外网不通；任一第一跳成功立即恢复。节点服务器的握手也是第一跳，所以全部走代理的配置里上游断开同样能被发现。
5. 主动探测有预算：先用被动证据，不做固定周期轮询。直连探测只在代次变化后尚未证实、或外网疑似中断（规则 4 的前半）时做，认证探测只在代次变化后做一次（以及外网疑似中断时一并做）；出口检测只在空闲（没有 K1 样本）且活动页打开或守护需要时做，复用 Checker 的限频。
6. 接管恢复只由网络代次变化触发（停机或旧内核时由 NWPath），不由任何探测结果触发。守护复检由代次变化或出口恢复触发。
7. 后台工作闸门 `netstate::ready` 在第 1–3 层任一失败时不就绪；未证实时仍按 `netstate::SETTLE` 放行（挡探测地址的网络不能让更新永远不跑）；暗唤醒照旧不就绪。应用的 `NetworkGate.shared` 运行时读它。
8. `network.not_ready` 只表示 netstate 的就绪；增强模式因没有默认路由未启动用独立代码，同步 `resources/problem-codes.txt` 与 `NoticeCatalog`。

**已定的决定**（主会话按用户授权定下，不再待决）

1. 外网层可以回退，判据按规则 4。
2. 出口检测被动优先（K1），空闲按需、限频；取消应用每 15 秒的检测。
3. 内核不运行时只显示链路层（NWPath），标注“系统报告，Sluice 未运行”；应用不保留自己的 HTTP 探测。理由：第二个判断者正是这类问题的根源；Sluice 没运行时不在路径上，不需要诊断外网。后台闸门维持 NWPath 加唤醒后延迟。
4. 所有界面（活动页、通知、侧栏、守护、桌面卡片）都显示最低一层的失败：节点失败显示“出口异常”（红色）；只有链路、认证、外网失败才显示“等待联网 / 需要网页认证 / 外网不通”。
5. 认证单独成层，显示“需要网页认证”。不挡系统自带的认证窗口（与“认证网络与系统 DNS”一节及待办 T-90 衔接）。

**自审补充（2026-12-05，主会话）**：原稿只把“直连”算外网证据，全部走代理的配置（最常见）几乎没有直连，上游断了只会显示“出口异常”；改为按第一跳分层，节点服务器的握手也是物理网卡上的连接。`util` 已在第一跳成功时调用 `netstate::note_success`，失败在同一处登记，不另设入口。出口层只看兜底路由，避免某个小众分组的坏节点让全局显示“出口异常”。

**状态与切换表**（测试按此写；“裁决”列是界面显示的结论）

| 输入或切换 | 链路 | 认证 | 外网 | 出口 | 裁决 | 通知与动作 |
| --- | --- | --- | --- | --- | --- | --- |
| 无物理路由 | 失败 | 未知 | 未知 | 未知 | 网络已断开 | 宽限期后通知一次 |
| 路由出现（断开 → 连接） | 正常，新代次 | 探测一次 | 未知 → 证实 | 未知 | 正在确认联网 → 下一层结论 | 发过断开通知的补“已恢复”；接管恢复按代次只做一次 |
| 连接 → 断开 | 失败，新代次 | 未知 | 未知 | 旧证据作废 | 网络已断开 | 宽限期内恢复的不通知 |
| 链路来回跳动 | 每次新代次 | 每代次最多一次 | 同上 | 作废 | 宽限期内不出结论 | 不连发通知；接管恢复按 3 秒去抖 |
| 认证网络，未登录 | 正常 | 失败（跳转或改写） | 未知（不判） | 未知 | 需要网页认证 | 通知一次；系统认证窗口不受影响 |
| 登录完成 | 正常 | 下一次直连成功即转正常（外网证实时重测认证） | 证实 | 按证据 | 正常 | 补“已恢复” |
| 已联网 → 上游断（路由在） | 正常 | 正常 | 两个目的地网络层失败 + 探测确认 → 失败 | 不判 | 外网不通 | 通知一次 |
| 外网不通 → 恢复 | 正常 | 正常 | 任一直连成功 → 正常 | 重新取证 | 正常或下一层结论 | 补“已恢复”；不触发接管恢复 |
| 挡探测地址，节点能连 | 正常 | 正常 | 节点连接证实 | 按证据 | 正常 | — |
| 挡探测地址，空闲 | 正常 | 正常 | 未知，`SETTLE` 后后台放行 | 未知 | 已连接（未证实） | 不判外网不通 |
| 认证检测始终无回应（地址被挡或静默），上游断 | 正常 | 正常（无回应在外网证实时、以及外网确认中断后都算正常：门户自己会回应明文 HTTP） | 两个目的地网络层失败 + 探测确认 → 失败 | 不判 | 外网不通 | 通知一次（2026-12-07 虚拟机发现：原先认证层退回未知，裁决停在“正在确认联网”；`an_outage_where_the_login_check_never_answered_is_the_internet_down`） |
| 单个节点坏，直连正常 | 正常 | 正常 | 正常 | 失败（K4 代码） | 出口异常：节点、原因 | 走节点问题，不发网络通知 |
| 节点服务器握手被拒（端口关闭） | 正常 | 正常 | 正常（拒绝证明网络通） | 失败 | 出口异常 | — |
| 全部走代理，上游断 | 正常 | 正常 | 两个节点服务器第一跳超时 + 探测确认 → 失败 | 不判 | 外网不通 | 通知一次 |
| 非兜底分组的节点坏 | 正常 | 正常 | 正常 | 正常 | 正常 | 分组证据显示在策略页与活动页 |
| 节点坏 → 换节点或恢复 | 正常 | 正常 | 正常 | 新选择取证 → 正常 | 正常 | 守护复检 |
| 单个站点失败 | 正常 | 正常 | 正常 | 正常 | 正常 | 目标行显示原因 |
| 网络未证实时节点失败 | 正常 | 未知 | 未知 | 失败（作证据） | 正在确认联网 | 不报出口异常 |
| 休眠 → 唤醒 | 新代次 | 重测 | 未知 → 证实 | 旧证据作废 | 正在确认联网 | 唤醒宽限约 30 秒 |
| 暗唤醒 | 不变 | 不测 | 不测 | 不测 | 不变 | 后台不跑、不探测 |
| 换网（同网卡换路由器、换网卡、DNS 变） | 新代次 | 重测 | 重新证实 | 作废 | 正在确认联网 → 结论 | 接管恢复按代次 |
| 探测进行中代次变化 | — | 迟到结果按代次丢弃 | 同左 | 同左 | 新代次的结论 | — |
| 配置重载、切配置、切节点 | 不变 | 不变 | 不变 | 旧线路证据作废 | 不变或正在确认出口 | — |
| 内核启动 | 未知 → 读数 | 探测一次 | 证实 | 未知 | 系统报告 → 内核裁决 | 启动时不先报网络问题 |
| 内核停止（用户操作） | 只有 NWPath | — | — | — | 系统报告：已连接 / 已断开 | 后台闸门用 NWPath 加唤醒延迟 |
| 内核崩溃 → 重启 | 新任务回到未知 | 同启动 | 同启动 | 清空 | 系统报告 → 内核裁决 | 重启由 `NetworkRecoveryGate` 管，不由探测触发 |
| 旧内核（没有 `path`） | 读 `connectivity` | — | — | — | 只显示链路，标注来源 | 不再有应用探测 |
| 辅助程序（utun）后端 | 同上各行 | 同 | 同 | 同 | 同 | — |
| 系统扩展后端 | 同上各行；NE 每次启动在同进程新建 runtime，监视任务随之新建（`netstate-monitor`） | NE 自己的套接字不经隧道 | 同 | 同 | 同 | — |

**归属与 `architecture.md` 的拟改文字**

- 第 3 节开头加一句通用规则：“界面上的结论 = 所有者的裁决 + 证据 + 来源；分层的问题显示最低一层的失败。”
- 第 3 节表：“网络是否可用”一行改为“网络路径（链路、认证、外网）及裁决 | 内核 `netstate` | `/v1/status` 的 `path` 与事件；后台工作经 `netstate::wait_ready`，应用经 `NetworkGate` | 内核不运行或旧内核时只有链路层，取 NWPath，标注系统报告；内核运行即以内核为准”。新增一行“当前出口是否可用 | `stats::quality` / Router，按需检测经 `services::Checker` | `path` 的出口层 | 停机时没有出口，不显示”。
- 6.1 加一行：“网络结论只来自 netstate；判断网络的探测只经物理网卡直连；节点或目标的失败不推出网络不可用 | `netstate`、`path` 裁决 | 源码唯一来源检查、契约测试、实验室用例 | 规划”。
- 7.2 “判定语义”一行改为“已收归：五层路径与裁决在内核，应用只显示，旧探测删除”（实现并验证后）。
- `design-system.md` 9.4 状态表“断网或无法联网”拆成“断网 / 需要网页认证 / 外网不通 / 出口异常”，第 389 行的依据只在全部正常时写“已联网”。

**副本**（实现时收成一处）

- 网络结论文字散在 `NetworkHealth.title`、`ActivityOverview.swift`、`ProfileSwitcher.swift`、`EgressGuard.swift`、`EgressGuardView.swift`、`DesktopCards.swift`、`AppEvents.swift`、`NoticeCatalog.swift`：收成一个由裁决生成的呈现模型，各页只读它。
- “需要关注”的判断有 `NetworkHealth.needsAttention` 与 `ActivitySummary.make` 里两套写法，合并成读裁决。
- 不改的同字面：`License.swift` 的“离线可用 7 天”、`RuleView.swift` 的“离线匹配”是另外的意思，自动检查放过它们。

**实现阶段**（每阶段单独验证、单独提交）

1. 内核 `path`：在 netstate 加认证层（直连明文 HTTP 探测，每代次一次）、外网层回退（规则 4）、各层证据与裁决；出口层读 `stats::quality`，空闲且需要时经 `services::Checker` 按需检测；`netstate::ready` 按规则 7；`/v1/status` 加 `path`；`sysnet.rs` 换独立问题代码。
2. 应用改为只显示：解码 `path`，`NetworkHealth.phase` 改为显示内核裁决；各页改读呈现模型（按 `engineering.md` 第 6 节一次一页，用户看前后对比）；守护“等待联网”只在第 1–3 层失败时出现，节点失败显示“出口异常”；`checkNetworkHealth` 不再调用 `Core.networkEnvironmentChanged`。
3. 删除旧探测：删 `NetworkHealthProbe` 与周期任务（`startNetworkHealthMonitoring`）、“重新检测”按钮改为请内核重测；内核不运行时只显示 NWPath 链路层；补自动检查；按上面的拟改文字改 `architecture.md` 与 `design-system.md`。

**自动检查**（每条都临时放回旧写法，确认能报出）

- Swift 源码扫描（拟新增测试，同 `the_ipv6_answer_has_one_source` 的做法）：应用源码里不得出现网络健康类请求（`URLSession` 指向 generate_204、hotspot、success.html 一类地址，或名为 Probe 的网络检查）；`NWPathMonitor` 只在 `SluiceApp.swift` 的后备一处；网络结论文字（“网络已断开”“等待联网”“外网不通”“需要网页认证”“无法联网”“已联网”）只在呈现模型一处，放过上面两处不同含义的字面；界面文件不得直接组合层状态得出结论。
- Rust 源码扫描：直连探测与认证探测只在 netstate 里；层状态与裁决只在 netstate 构造；`Code::NetworkNotReady` 只经 `netstate::Attempt` 产生；netstate 的探测只用直连套接字，不调用 Router。
- 契约测试：层名、状态名、来源名、原因代码表由 Rust 测试核对 Swift 解码（同 K1 的 300/500 ms 契约测试）。
- 行为测试：状态表每一行一条。Rust 侧测状态机、裁决与预算（含“两个目的地才回退”“挡探测地址且空闲不误判”“未证实时节点失败不出裁决”“迟到结果按代次丢弃”“空闲以外不做出口检测”）；Swift 侧在 `NetworkNoticeTests`（原 NetworkHealthTests）、`ActivitySummaryTests` 测呈现与通知（含“节点失败不发网络通知”“任何探测结果不触发接管恢复”“停机只显示链路且标来源”）。

**界面文案变化清单**（只列，不改；英文同步在 `apps/macos/Localization/`）

| 位置 | 现在 | 拟改 |
| --- | --- | --- |
| `NetworkHealth.title` | 网络已断开 / 已连接网络，但暂时无法联网 / 网络已连接，正在检查联网状态 / 正在检查网络 / 网络可用 | 按裁决：网络已断开 / 需要网页认证 / 外网不通 / 出口异常（节点、原因）/ 正在确认联网 / 正常 |
| `NoticeStrip.standingItems`（`AppEvents.swift:372-373`） | 说明“网络、认证或代理出口可能不可用，正在自动重试。守护不会因此放行直连”；按钮“重新检测” | 说明写失败层的证据与来源，不再三选一猜测；按钮请内核重测 |
| `NoticeCatalog.networkOffline`、`NoticeCatalog.networkRestored` | “正在重新检测，未验证的守护连接继续暂停”；“网络已恢复” | 只在第 1–3 层失败与恢复时发；认证另有一条“需要网页认证”；出口问题走节点问题 |
| `NoticeCatalog.swift:135-136` | 网络未就绪，增强模式未启动 / 系统没有默认路由 | 换成独立问题代码，文案可不变 |
| 活动页结论（`ActivityOverview.swift:86-88、111`） | 网络已断开 / 已连接网络，但暂时无法联网；依据“已联网，没有待处理的问题” | 按裁决出结论，依据写证据；“已联网”只在全部正常时 |
| 活动页信号块（`ActivityOverview.swift:121-129、313-317`） | 可用 / 检查中 / 恢复中 / 已断开 / 无法联网；停机时已连接 / 已断开 | 运行时按裁决；停机时注明“系统报告，Sluice 未运行” |
| 侧栏（`ProfileSwitcher.swift:75-76`） | 网络已断开 / 等待联网 | 第 1–3 层失败才出现；出口异常另用节点问题的写法 |
| 守护总览、徽标、记录、桌面卡片（`EgressGuard.swift:1488、1497、1517`，`EgressGuardView.swift:784`，`DesktopCards.swift:510、554`） | 等待联网；等待联网，未验证的连接继续暂停 | 第 1–3 层失败时：等待联网 / 需要网页认证 / 外网不通；节点失败：出口异常（红色） |
| `design-system.md` 第 389 行与 9.4 状态表 | 见上 | 见“拟改文字” |

**验证方案**

- 自动：上面的源码扫描、契约与行为测试；全量 `cargo test`、严格 clippy、日常 Mac 选定 `swift test`。
- 虚拟机或网络实验室（`docs/acceptance.md` 第 2 节）：挡三个探测地址（节点能连 / 空闲两种）、断上游而路由器保留、单节点不可达而直连正常、全部节点不可达、假认证门户（沿用 T-90 的 `scripts/vm/captive.sh`，同时核对系统认证窗口照常）、链路来回切换、换网、内核崩溃重启、断网保护开启时直连探测能出去；辅助程序与系统扩展两种后端各跑一遍。
- 只能真机：真实 Wi-Fi 认证网络（虚拟机是有线，macOS 只在 Wi-Fi 上自动检测认证）、真实休眠唤醒与暗唤醒、系统扩展在真实设备上的直连探测；由发起会话写入 `development.md`“需要真机确认”。
- 做不到的：认证层只能发现“会跳转或改写明文 HTTP”的门户，只拦 HTTPS 或按 MAC 地址放行的网络看起来是外网不通；外网层在挡探测地址的网络里，若多个节点同时故障，只会显示出口异常。

**阶段 1 实现记录（2026-12-05）**：内核 `path` 已实现（`src/netstate.rs`、`src/netstate/path.rs`，出口证据 `Router::exit_reading`、`services::Checker::exit`），应用未改。实现时的取舍与偏离：

- `connectivity` 的 `state`、`settled` 保持原义（外网中断、认证门户时仍是 online / 已就绪），另加 `ready` 作规则 7 的闸门。原因：旧应用只在 `settled` 时运行自己的探测，若改义，阶段 2 落地前内核判出中断反而让应用不再提示。阶段 2 的 `NetworkGate` 改读 `connectivity.ready`（旧内核没有时回退 `settled`）。
- 应用重测入口：`POST /v1/network/check`（鉴权），触发认证复测、未证实时的直连探测，并在两分钟内允许出口按需检测；“活动页打开 / 守护需要”由阶段 2 的应用调用它表达，内核不另猜。
- 名称表导出为 `resources/network-path.txt`（层、状态、来源、原因代码四段），Rust 契约测试核对；阶段 2 的 Swift 解码读同一文件。
- 认证探测：`captive.apple.com/hotspot-detect.html`，用物理服务自己的 DNS 解析（门户常劫持解析，私网地址照用，Sluice 的 fake IP 不用），经物理网卡发明文 HTTP；跳转为 `network.captive_redirect`，非 Apple 正文或非 200 为 `network.captive_rewrite`；没有回应不算证据：外网未证实时退避重试，外网已证实或已确认中断则认证层视为正常（没看到门户；门户会自己回应明文 HTTP，确认中断后仍无回应就是外网的问题，2026-12-07）。门户之后有第一跳连通、外网疑似中断或请求重测时再测，间隔至少 10 秒。
- 第一跳：TCP 在 `util::connect_tcp_addresses` 登记成功与失败（按主机名计目的地，限定到别的网卡的 DIRECT 不算；节点服务器连续两次网络层失败也算疑似，单节点配置只有这一个第一跳）；拒绝与复位算连通；疑似中断（30 秒内两个目的地）后的确认探测至少间隔 15 秒，直连站点大量被挡的网络不会变成连续探测。UDP 经同一入口 `util::note_udp_reply` 登记首个回包：quinn 自己收包、套接字层没有统一钩子，所以 QUIC 节点（Hysteria、Hysteria2、TUIC、juicity、MASQUE/H3）与 DoQ、DoH3 在握手完成处登记（握手完成即对端已回包），直连 UDP 转发、Snell 的 QUIC 转发与 DNS 明文查询在首次收到对端数据处登记；UDP 没有回包不算失败。源码检查要求每个打开 UDP 第一跳的文件都登记。
- 出口层：兜底节点最近连续两次节点阶段失败为失败，最新一次成功即正常，只有一次失败且之前无样本为未知；早于本代次的样本不算；DIRECT 作正常（外网层已覆盖），REJECT 与负载均衡为未知。按需检测经 `Checker` 的同一限频（每目标一分钟），结果五分钟内、同一节点且节点定义指纹相同（整行定义的哈希，`Router::node_fingerprint`；重载换了同名节点的服务器或参数即作废，`Checker` 的缓存键也带指纹）时代替空闲的被动证据，不写入 K1。
- 链路、外网失败时出口层显示未知（不判）；认证失败时外网层显示未知（门户放行握手，证明不了外网）。

**阶段 2a 实现记录（2026-12-05，应用侧模型与逻辑，未改页面）**：

- 解码：`CoreNetworkPath`（`API.swift`）读 `/v1/status` 的 `path`、`connectivity` 事件的 `path`（`CoreConnectivityEvent`）与 `POST /v1/network/check` 的回答（`APIClient.checkNetwork`）；`CoreConnectivity` 加 `ready`。新内核多出的层名、状态名、来源名、原因代码一律解成“未知”，不当失败，也不让整个状态读不出来。契约测试 `NetworkPathTests.testThePathTablesMatchTheCoreContract` 逐段、按顺序核对 `resources/network-path.txt`（删一行已确认会报错）。应用不重算裁决，只读内核的 `verdict`。
- 唯一呈现模型：`NetworkVerdictPresentation`（`NetworkVerdictPresentation.swift`），入口 `Core.networkVerdict`。由裁决生成结论（`title`）、出口的节点与原因（`exitDetail`）、各层证据（`evidence`、依据 `basis`）、来源（`originText`）、严重度（`severity`：正常 / 确认中 / 等待联网 / 出口异常）、`networkDown`（只有第 1–3 层失败）、守护与侧栏用语（`waitingTitle`：等待联网 / 需要网页认证 / 外网不通）、活动页信号字（`signal`）。内核停止只给链路，来源“系统报告，Sluice 未运行”；旧内核只给链路，来源“内核版本较旧，只报告链路”；内核运行而无任何网络读数时“系统报告，内核未提供网络状态”。英文已加。
- `NetworkHealth.phase` 在内核运行时只由裁决决定：第 1 层失败为 disconnected，第 2、3 层失败为 unavailable，出口失败为 available（节点问题不算网络），确认中在断网之后为 recovering、否则为 checking；旧内核按 `connectivity.state`，没有 `connectivity` 时按 NWPath。应用的 HTTP 探测只在内核不运行时跑（阶段 3 删除）；内核运行时周期任务只重读 `/v1/status`。`NetworkHealth.title` 的五句旧文案没改，所以通知与各页文字本阶段不变；变化只在于出口失败不再显示成“无法联网”、不再发 `app.network_offline`。
- 恢复：`checkNetworkHealth` 与任何检测结果都不再调用 `networkEnvironmentChanged`；接管恢复只在内核代次变化时（`Core.networkGenerationChanged`，同一控制代次内代次变大才算）。网络或出口在同一代次内恢复时只请守护复检（`Core.networkRecovered`），不碰接管。源码检查 `testTakeoverRecoveryFollowsTheGenerationInOnePlace` 要求 `NetworkReading.swift`（原 NetworkHealth.swift） 只在 `networkGenerationChanged` 里调用它（放回旧写法已确认报错）。“重新检测”在内核运行时改为 `POST /v1/network/check`。
- 后台闸门：`networkReadyForBackground` 读 `connectivity.ready`，旧内核回退 `settled`（`Core.coreAllowsBackground`）。
- 偏离：出口失败的“节点问题”提示没有新增，仍由守护总览的失败节点与 K4 目标行表达（`EgressGuard.swift:1481` 在不需要关注网络时把失败节点算作问题，这条现在会因出口失败而成立）；阶段 2b 在活动页用 `severity == .exitProblem` 显示出口异常。认证网络本阶段仍发同一条“已连接网络，但暂时无法联网”通知（标题来自旧 `NetworkHealth.title`），单独的“需要网页认证”通知随 2b 改文案时加。

**阶段 2b 交接清单**（每页一次，读 `core.networkVerdict`，改完删掉旧写法；行号按 main 上 7ab0975）：

| 页面与位置 | 现在读的 | 改成 |
| --- | --- | --- |
| ~~活动页结论 `ActivityOverview.swift:46、59、84-88`~~ 已做（2026-12-06，`ActivitySummary.make`） | — | `Facts.network` 存 `NetworkVerdictPresentation`；第 1–3 层结论用 `waitingLine`（与侧栏 `ProfileStatus` 同一函数，停机时“已停止 · 等待联网”），橙色，依据 `basis`；出口失败红色“出口异常”，依据写节点与原因；确认中结论“正在确认联网”（灰）；依据措辞按 `design-system.md` 9.4“依据用语”，层名与来源在悬停（用户 12-06 第二轮） |
| ~~活动页依据 `ActivityOverview.swift:111`~~ 已做 | — | `basis`，“已联网，没有待处理的问题”只在全部正常时 |
| ~~活动页信号块~~ 已删 | — | 信号块早已不在页面上（`activityNetworkSignal`、`Phase.signal` 与模型的 `signal` 是死代码，一并删除）；线路与出口组按裁决：第 1–3 层出口“—”加 `waitingTitle`、节点不着色，出口失败节点红色加原因（`ExitRouteCard`） |
| ~~通知列表“当前”项 `AppEvents.swift:368-374`~~ 已做（2026-12-07，待用户看对比） | — | 条件 `networkDown`；标题 `title`；说明 `basis`；“重新检测”只在内核裁决且有链路时出现 |
| ~~通知 `NoticeCatalog.swift:322-328`、发出处 `NetworkReading.swift`（原 NetworkHealth.swift） `publishNetworkChange`~~ 已做（2026-12-07，待用户看对比） | — | 以 `networkDown` 判定，标题 `title`（认证网络即“需要网页认证”），说明 `basis`，字段“出口守护：未验证的连接继续暂停”；“网络已恢复”只在 `networkWorks`（正常、出口失败、仅链路已连接），确认中不发 |
| ~~侧栏 `ProfileSwitcher.swift:75-87`~~ 已做（2026-12-06，`ProfileStatus`） | — | 第 1–3 层用 `waitingTitle`（等待联网 / 需要网页认证 / 外网不通，提醒色）；出口失败红色“出口异常”，节点与原因进提示和读屏；内核未运行时写“已停止 · 等待联网”，去掉配置类型，提示和读屏注明“系统报告，Sluice 未运行”（用户 2026-12-06） |
| ~~守护总览与徽标 `EgressGuard.swift:1481、1488、1497、1518`~~ 已做（2026-12-07） | — | `networkDown` 与 `waitingTitle`；失败节点在 `!networkDown` 时算问题 |
| ~~守护复检前提 `EgressGuard.swift:1201`~~ 已做（2026-12-07，`networkChangedForGuard`） | — | `!networkDown`；确认中照常复检，理由见下方“2b 收尾” |
| ~~守护拦截记录 `EgressGuardView.swift:587、653、784`~~ 已做（2026-12-07） | — | `networkDown`；文字用 `waitingTitle` |
| ~~桌面卡片 `DesktopCards.swift:480、509-510、523、554`~~ 已做（2026-12-07） | — | 同上 |
| ~~`NetworkHealth.title` 与 `Phase`~~ 已删（2026-12-07） | — | 整个 `NetworkHealth` 删除，见下方“2b 收尾” |

**2b 收尾（2026-12-07，删除应用的旧网络阶段）**：

- 删除 `NetworkHealth`（`Phase`、`title`、`needsAttention`、`physicalPath`、`receive(core:)`、`coreStopped`、`CoreReading`），文件改名 `NetworkReading.swift`（只放 `Core` 对内核读数的接收与通知）。应用只留两项自己的事实，都在 `Core`：`linkUp`（链路：没有内核读数时是系统报告 NWPath，内核报告网络时是内核最近的链路层，内核停止后留下它最后看到的链路；只是链路，结论仍是 `networkVerdict`）和 `networkWasDown`（第 1–3 层失败以来网络还没恢复：确认中保持，`networkWorks` 时清除；它恢复时请守护复检，代替旧的 `recovering`）。另记 `systemLink`：NWPath 的链路报告在内核运行时也照记，内核停止时由它重置 `linkUp`，不留内核最后一次的旧链路（评审发现，原 `physicalConnected` 同样会过时）。同名的旧字段一并改名：`networkHealthSleeping`→`networkSleeping`、`networkHealthChecking`→`networkChecking`、`networkHealthAnnounced`→`networkNoticeOut`、`checkNetworkHealth`→`recheckNetwork`。
- 守护换网复检（`networkChangedForGuard`）的前提改为 `!networkVerdict.networkDown`。确认中照常复检，查过内核：守护检测（`guard.rs` `check`）以 `netstate::Attempt` 开始，网络在检测开始或结束时未稳定（`settled`：第 1–3 层有失败、网页认证未答复且连接不足 `SETTLE` 60 秒、换了代次）时失败不记录、出口保持原样；成功是真实证据，照记。确认超过 60 秒仍无结论时内核自己也视为稳定（后台工作同样放行），守护按同一标准。断网之后网络恢复（`networkWasDown` 到 `networkWorks`）再复检一次；没有断网前科的换网只复检这一次，被丢弃的失败由内核守护检测循环在网络就绪（`netstate::ready`）后按 `recheck` 间隔重测。旧内核（只有 `connectivity`）的 `connected` 现在算网络可用（`networkWorks`），恢复复检比原来的 `online` 早一步，影响只在旧内核。旧代码在没有断网前科的确认中（`checking`）本来就复检，只在断网后的确认中（`recovering`）跳过，改后两者一致。
- 换网后的守护复检通知（2026-12-07 虚拟机发现）：发过网络通知的断网之后换了新网络（代次变化），守护复检不再自报“网络已变化，正在复查守护出口”，等网络恢复时由“网络已恢复，正在重新验证守护出口”一条说；没发过通知时照旧自报。判断在 `networkGenerationChanged`（`announce = !networkNoticeOut`），`testANewNetworkAfterAnAnnouncedOutageLeavesTheRecheckToTheRecoveryNotice`。
- 自动检查 `NetworkVerdictOwnerTests.testTheOldPhaseIsGone`：`apps/macos/Sources`、`apps/macos/Tests`、`scripts`、`resources`、`src` 中不出现 `networkHealth`/`NetworkHealth`（含以它开头的名字）、`physicalPath(`、`coreStopped(`、`CoreReading`。临时在 `EgressGuard.swift` 放回一行注释、在 `network_inventory.py` 放回旧登记，两处都报出；编译器另会拦下代码里的旧字段。

**阶段 3 实现记录（2026-12-05，删除应用旧探测）**：

- 删除：`NetworkHealthProbe`（三个检测网址、经 Sluice 监听的 `URLSession`）、周期任务 `startNetworkHealthMonitoring` / `pollNetworkHealth` / `stopNetworkHealthMonitoring` 与 `networkHealthTask`、`networkHealthProxy`、`networkHealthEligible`、`ConnectivityContext`、`networkHealthRevision`、`invalidateNetworkHealth` 及其三处调用、`NetworkHealth` 的 `failures`、`receive(success:)`、`beginCheck`、`invalidateEvidence`。周期任务在内核运行时只做的“重读 `/v1/status`”由已有的 `Core.poll`（每两拍 `refreshCoreNetwork`）承担，不另留。应用里不再有网络健康类 HTTP 请求。
- 停机：没有内核时 `phase` 只是 NWPath 链路（连上即“网络可用”，断开即“网络已断开”，不再有等探测的“恢复中”），呈现模型标“系统报告，Sluice 未运行”。原先停机复位藏在探测循环里（`checkNetworkHealth` 发现内核不在才清读数），现在由 `Core.state` 离开 `.running` 时的唯一入口 `Core.coreLeftRunning` 清掉内核读数；因内核读数发出的网络通知在停机后撤下，不补“网络已恢复”（什么也没恢复，只是不再由 Sluice 判断）。“重新检测”没有内核时什么也不做（按钮本来只在链路正常而需要关注时出现，停机后不会出现）。后台闸门停机时不变：NWPath 加唤醒后 10 秒。
- NWPath 后备的判断“内核在报告网络”收成 `Core.coreOwnsTheNetwork`，`SluiceApp.swift` 只读它。
- 自动检查 `NetworkVerdictOwnerTests`（扫描 `apps/macos/Sources` 全部目标）：不出现网络健康类地址（generate_204、hotspot-detect、success.html、cp.cloudflare.com、www.gstatic.com、connectivitycheck 等）或名为网络探测、Reachability 的代码，只放过三处策略组测速地址（DIRECT 的 `directProbeURL`、新建分组默认值、编辑器占位，都是内核经节点测节点用的配置值）；`NWPathMonitor(` 全仓只在 `SluiceApp.swift` 一处；`corePath`、`coreConnectivity`、`CoreNetworkPath`、层报告与裁决字段只在 `API.swift`、`NetworkVerdictPresentation.swift`、`NetworkReading.swift`（原 NetworkHealth.swift） 出现（`Core.swift` 只许两行声明）。三条各临时放回旧写法（探测类型与地址、第二个 `NWPathMonitor`、`SluiceApp.swift` 原来的 `coreConnectivity != nil`）均报错。
- 偏离：设计写阶段 3 删 `NetworkHealth.title` 与 `Phase`，但页面仍读它们（2b 随界面迁移逐页改），本阶段不改页面文件，所以保留；2b 最后一页改完时删。`design-system.md` 9.4 状态表同样随 2b 改。

### 认证网络与系统 DNS（2026-12-05，L3）

- **起因与证据**：用户反映需要网页认证的网络（N***T）频繁要求认证、认证窗口弹不出来。本机系统日志：自 12-04 14:00 起 macOS 在该网络上检测约 80 次，几乎都是 `probe result 'NetworkError', assuming online`，只有 4 次弹出认证窗口；当时 `scutil --dns` 中 en0 的限定解析器是 `198.18.0.2`。
- **机制（虚拟机实验确认，`scripts/vm/run-t86.sh --test captive`）**：macOS 的认证检测把连接绑在 en0 上，解析也只用 en0 的限定解析器。
  增强模式用 `networksetup -setdnsservers` 把每个物理网络服务的 DNS 改成 `198.18.0.2`，en0 的限定解析器随之指向一个只能经 utun 到达的地址，绑在 en0 上的查询发不过去，检测超时，系统当作“已联网”，不弹窗口。
  假认证网络里，不开 Sluice 时绑 en0 的检测立即拿到认证页；2.1.8 与当前版本开增强模式时都 16 秒超时——问题不是 2.1.9 引入的，2.1.9 每 30 秒复核并改回物理服务 DNS，只会让这个状态更稳定。
- **规则（必须始终成立）**：①增强模式不改任何物理网络服务的 DNS；②Sluice 的 DNS 只挂在隧道自己的服务上：configd 临时键 `State:/Network/Service/dev.sluice.Sluice.tunnel/DNS`（`ServerAddresses` 为隧道 DNS、`InterfaceName` 为 utun、`SupplementalMatchDomains` 为空串即匹配全部域名），由持有 root 的一方（netops，或 sudo 下的内核自己）用 `SCDynamicStoreAddTemporaryValue` 写入；③临时键随写入它的进程消失，内核或 netops 崩溃时系统 DNS 自动回到网络自己的设置，不再依赖 DNS 备份与恢复；④复核（`reconcile_owned_settings`）只核对并补回这个键，不碰物理服务。
  实验对照：这样做时未限定的查询仍得到 fake IP（`198.18.0.30`）、en0 限定解析器保持网络的 DNS、绑 en0 的检测到达认证页、路由不变；另试过加 `OverridePrimary` 让隧道成为主服务，系统会把默认路由改到 utun，不采用。
- **兼容**：旧版本留下的 DNS 备份（`/var/tmp/sluice-dns-backup`）仍由启动时的恢复和 Helper 的 `restoreStaleDNS` 处理；新版本不再写备份。
- **验证**：`netops` 单元测试覆盖只能写自己的 utun、最多四个地址、拒绝的请求不执行、内核消失时撤下该键；`sysconfig` 测试确认普通用户写入被拒且无副作用。
  虚拟机 T-90（12-05）：修复后绑 en0 的检测到达认证页、普通查询仍经 Sluice；2.1.8 对照 16 秒超时。
  T-86（经 Helper 与 netops 的真实路径）34 项通过，含新加的“隧道 DNS 在自己的服务上”“en0 保留自己的解析器”“物理服务的 DNS 不被改写”“删除的键被补回”“netops 被杀后键随之消失”；需要外网的 6 项（按域名 HTTPS、10 MB 下载、STUN）未能验证——当时虚拟机不开 Sluice 也连不上外网（本机的 Sluice 已开断网保护，虚拟机经本机 NAT 的流量被挡），按约定不动本机网络。
- **做不到的与未验证**：绑在 en0 上的查询本来就不经 Sluice（认证检测正是要这样）；断网保护（pf）开着时认证页本身的网页流量是否放行，本轮不改，另列待办。虚拟机是有线网卡，macOS 只在 Wi-Fi 上自动检测认证，所以虚拟机用 `scopedprobe` 代替系统检测；真实 Wi-Fi 认证网络上是否弹窗要专用机或用户确认。

### 路由持续复核、自检目录与网络实验室（2026-12-01，L3）

- **证据**：`captured_ipv6` 仅返回接管路由，Held 与替换屏障没有被 `reclaim_routes` 复核；route 查询失败直接跳过。持有的命令记录不等于系统仍保持该状态。其余协调器已有应有状态/还原逻辑，盘点应登记全部所有者而非另建判定。
- **规则**：路由应有状态仍归 sysnet 的 OwnedRoutes/Ipv6Routes；持续复核读取实际接口与 BLACKHOLE 标志，按同一预期恢复；未知不能报正常。增加只允许自有 utun、固定 IPv6 半区/屏障的 blackhole change 白名单，不放宽其他目的地。失败保留现有保护并重试，不解除 kill switch。
- **状态表**：正确→不写系统；被替换/丢失→恢复并再读确认；修复失败/更具体路由绕过→degraded；无法查询→unknown；停止→not_applicable；Captured/Held/屏障/Off 的预期由同一协调器持有记录产生。Helper 执行路由复核，NE 路由归系统，不冒充已检验。
- **归属与副本**：自检目录只收录所有者已经判定的证据，不自建网络判断；路由来自 sysnet，守护来自现有 audit/sweep；状态接口鉴权与诊断脱敏保持。新增问题代码必须同步内核、目录与应用文案。
- **系统五点与验证**：预期路由、实际查询、按预期修复、结构化自检/问题、原有 Ledger/SystemGuard 还原；用模拟路由器覆盖失败与未知、白名单边界、VM 删除阻断路由后的恢复和停止清理。实验室控制器仅接受显式隔离配置和实验室标记，生成 Linux 路由器场景并逐项核对实际条件；无隔离拓扑时只验证生成与状态机，不报告已跑真实链路。
- **断网保护盘点补充**：Helper 的 `killSwitchStatus` 原来只读状态文件，外部关闭 pf 或清空锚点后仍报开启。
  预期仍由状态文件与 KillSwitchPolicy 决定；Helper 在自己串行队列每两秒对照 pf Enabled 和刚成功加载后读取的规范规则快照，未知不报告生效，偏差重新加载并确认，失败保留状态与 token 继续重试。
  关闭或释放后停止纠正，不重新开启用户已解除的保护；Helper 重启重新加载并建立快照。
  新增查询不变更 XPC 协议，Bool 仅在已确认执行时为 true；VM 验证锚点清空与 pf 关闭后的恢复，不能声称可以对抗恶意 root 持续关闭 pf。
- **其余系统状态**：增强模式已接管服务的手动 DNS 由 SystemGuard 持有预期 fake DNS，网关转发由 ForwardingGuard 持有预期值；每 30 秒用既有读取/设置入口比较并确认，不增加系统命令。未知不写系统；失败保留还原 journal。会话取消后不得继续纠正；停止清理对应自检，DNS 恢复原手动设置、转发恢复旧值。应用系统代理已有 TakeoverKeeper，NE 设置已有串行确认器，保持原所有者，不另造判定。离线注入测试和 VM DNS 被替换后的恢复验证。

### 网络事实收归与外壳执行（2026-12-01，L3）

- **证据**：NE 的 `systemDNS` / `physicalSignature` 重复读取动态存储，隧道前缀只有四类；应用在内核运行时仍按 NWPath 自己认定换网。阶段 0 的代码已提交发布，CI 手动停用；外部验收阻塞不应阻止可独立验证的收归工作（本轮用户授权）。
- **规则与归属**：物理网卡、DNS、隧道识别继续只归 `policy`；NE 从 FFI 读取物理 DNS 和恢复决定。Rust 保存 NE 的上次成功观测，未知不覆盖、失联不重启，恢复或接口/路由/DNS 改变才请求恢复。应用运行时读取 `netstate` 代次，NWPath 只做内核未就绪/旧内核的后备；主网络服务来自内核结构化状态，API 不可用才用原后备。
- **状态表**：首次有效读数建立基线；未知→保持；有网→无网保留已知基线；无网→原网及换网请求恢复；同网重复不动；DNS/路由/接口变化恢复；停止清空基线，重启重新建立；睡眠仍由系统 sleep/wake 驱动。Helper 的路由修复仍由现有 `refresh_pinned` 执行，NE 仅执行内核恢复决定，设置串行确认不变。
- **副本与系统五点**：删除 NE 的动态存储及前缀判断；应用复用统一接收函数，事件/轮询丢弃旧控制代次。目标为当前物理网络，实际为 Rust 观测；纠正仍用原恢复与串行设置，失败保留并重试；停止走原 closeCore/系统还原，不新增系统命令。
- **验证**：纯状态切换、FFI 缓冲边界、Swift 解码/代次及源码唯一来源检查；全量 Rust/Swift 与 NE 编译。真实 NE、换网休眠及浏览器公网结果保留专用机边界；不操作宿主机代理、Helper 或配置。

### 网络是否可用：唯一判定与后台工作闸门（2026-11-29）

- **问题的根源**：每次休眠唤醒都报一串“更新失败/超时”“出口检测失败”“网络不可用→已恢复”。原因不是被拦的应用连接（那些只进日志），而是 Sluice 自己的后台工作：订阅、规则集、GeoSite 数据库、策略组测速、守护出口检测、应用的许可证与清单拉取，各自按自己的时钟定时联网，唤醒那一刻一起到期（资源按文件修改时间算过期，应用的 `Task.sleep` 休眠期间照走），网卡还没地址就发出去，失败又一律记成“这个资源/出口坏了”，每个各发一条、恢复再各发一条。没有任何一处知道“网络是否可用”。
- **内核唯一判定**（`src/netstate.rs`）：`Offline`（没有带路由的物理主接口）→ `Connected`（有路由，未证实）→ `Online`（变化后任一到公网地址的连接成功；`util::connect_tcp*` 成功时 `note_success`，没有时监测任务每次退避 2–15 秒直连 223.5.5.5/1.1.1.1/8.8.8.8 的 443 端口，只做 TCP 握手）。
  物理网络每变一次或唤醒一次 `generation` 加一。
  唤醒在每次读状态时按休眠时钟（`asleep_so_far`）当场识别，不等监测任务的下一拍。
  暗唤醒读 `IOPMrootDomain` 的“System Capabilities”（无图形位）。
  `SLUICE_NETSTATE=off` 关闭监测（状态 `unknown`，什么都不等）；不在 macOS、测试和命令行里也是 `unknown`。
- **闸门**：`netstate::ready()` = 已证实，或已连接超过 `SETTLE`（60 秒；挡探测地址的网络不能让更新永远不跑），且不是暗唤醒。启动后与唤醒后的缓存刷新（`spawn_startup_refresh`）、订阅定时更新、规则集定时刷新（`spawn_refresh`）、策略组测速和守护出口检测循环（`spawn_health_checks`）都先等它，再错开 0–5 秒（`stagger`）。新网络重置启动刷新的重试次数。
- **失败分类**：`Attempt::begin()` 记下开始时的代次与是否就绪；网络开始时未就绪、期间变过或现在未就绪，或错误本身是本机网络层的（`AddrNotAvailable`/`NetworkDown`/`NetworkUnreachable`），就是网络的失败：`tag` 套上 `Code::NetworkNotReady`，`problem::classify` 让它优先于链里更近的超时代码。
  下载（`ruleset::http_get_bytes`）遇到这种失败而有缓存时，不写 `last_error`/`note_stale`、不生成 `fetch.*` 问题、不改规则集的更新时间，只标记需要重试（`network_deferred`）；用户手动更新（`ruleset::as_requested`）照常报告，代码是 `network.not_ready`，提示写“X 待联网后更新”。
  守护出口检测（`Guard::check`）同样：网络造成的失败不记成“检测失败”，出口保持原状（未验证的请求继续等待）。
  HTTP 回应了（任何状态码）就说明网络通，不算网络的失败。
- **新鲜度计入休眠**：`guard::Exit::age` = `Instant` 经过时间 + 期间的休眠时长，睡了一夜的验证结果自然过期，等网络就绪后重新验证。
- **下载超时**：每次下载最长 5 分钟（`DOWNLOAD_LIMIT`），连续 15 秒收不到数据（`DOWNLOAD_STALL`）才算超时，原来是含正文的 30 秒总时限，慢网下的大数据库会被误判。
- **唤醒续接**（`renew_after_sleep`）：先关闭睡前打开的连接，等物理网络有路由（最多一分钟，原来 20 秒），再从缓存重建，最后关闭等待期间经旧会话打开的连接。
- **应用**：`/v1/status` 的 `connectivity`（`CoreConnectivity`）是应用的依据。
  联网检测（`checkNetworkHealth`）在内核未就绪时不探测、不计失败；“网络不可用”提示要持续过宽限期才发（`NetworkNoticeGrace`：平时 10 秒，唤醒后约 30 秒），宽限期内恢复的什么都不说，发过才补“网络已恢复”，主窗口的横幅也只在提示发出后显示；恢复后复查守护出口时，已有“正在重新验证守护出口”的就不再另发一条。
  许可证、守护清单、账号额度的后台请求经 `NetworkGate.shared` 等待（内核运行时问内核，否则看物理连接并避开唤醒后 10 秒）。
  新增定时联网的工作一律先等 `netstate::wait_ready`（内核）或 `NetworkGate`（应用），失败用 `Attempt` 判断归属，不要再自己定时。

### 网络监视任务归属于它的 runtime（2026-12-05，L3）

- **问题与证据**：`spawn_monitor` 用进程级 `static STARTED: AtomicBool` 保证只启动一次，监视任务却是 `tokio::spawn` 在调用时的 runtime 上。系统扩展（NE）每次开启都在同一进程里新建 Tokio runtime（`tunnel_ffi::sluice_tunnel_start`），停止时 `shutdown_timeout` 结束 runtime 和其上全部任务；第二次开启时标志仍为真，不再创建任务。12-05 架构审查的隔离夹具里两个 runtime 的任务数分别为 1、0。后果（推断，原生 NE 未实测）：同一个扩展进程第二次开启起，netstate 不再读物理网络、不再探测，状态停在上次的值；停在 `Online` 时换网、断网后后台工作照常联网，失败记成资源失败；停在 `Offline` 时后台工作一直等。内核 CLI（`main.rs`）一个进程一个 runtime，不受影响。
- **同类排查**：`live::spawn_identifier`、`fdguard::watch_violations` 用进程级 `Once` 起的是系统线程，不依赖 runtime，所盯的连接表和异常端口也是进程级的，一个进程一个正确，不属同类；`live::policies_changed` 每次取当前 runtime，任务被丢弃时 `Drop` 复位标志，已正确；`script::events` 的 `cron_started` 是对象级。全仓进程级 `Once`/`AtomicBool` 只有 netstate 这一处守着 Tokio 任务。
- **规则**：监视任务属于启动它的 runtime：进程里至多一个活着的监视任务，在最近一次调用 `spawn_monitor` 的 runtime 上；同一 runtime 重复调用不新建；runtime 结束，任务随之结束，下一个 runtime 调用时重新建立。不用进程级“启动过”标志判断任务是否存在，看任务本身（`JoinHandle::is_finished` 与 `runtime::Id`）。新建任务时状态机重新从“未读取”开始（`Machine::start_watching`）：上一个任务停掉期间网络没人看，旧的 `Online`/签名不能沿用，正在进行的探测标志随旧 runtime 一起作废。网络状态这个事实仍是进程级的一份（`shared()`），监视任务只是它的输入。
- **状态与切换**：

| 情形 | Helper+utun（内核 CLI） | 系统扩展（NE，`tunnel_ffi`） |
| --- | --- | --- |
| 首次启动 | `main` 调一次，建 1 个任务 | `sluice_tunnel_start` 调一次，建 1 个任务 |
| 同一 runtime 重复调用（重载等） | 任务活着，不新建 | 同左 |
| 停止 | 进程退出 | runtime 关闭，任务结束；状态机保留最后读数，没人读 |
| 同进程再次开启（新 runtime） | 不发生 | 旧任务已结束，建 1 个新任务；状态从未读取开始，第一次读数开新代次，要重新证实 |
| 旧 runtime 尚未结束又有新 runtime 调用 | 不发生 | `tunnel_ffi` 一次只许一个 runtime，不发生；若发生，新 runtime 接管，旧任务被中止，仍是一个 |
| 监视任务所在 runtime 关闭时正在探测 | 进程退出 | 探测任务随 runtime 结束；新任务启动时清掉 `probing`，不会永远不再探测 |
| 休眠唤醒、换网 | 不变（`observe_clock`/`observe_network`） | 同左 |
| `SLUICE_NETSTATE=off` | 不调用，状态 `unknown` | 同左 |

- **归属**：网络是否可用归 netstate（`architecture.md` 第 3 节，不变）；监视任务的生命周期归调用它的 runtime 所有者（CLI 主流程或 `tunnel_ffi` 的工作线程），netstate 只保证每个所有者恰好一个。
- **系统改动五点**：不改系统状态，不适用。
- **验证方案**：单元测试按上表，用注入的空转任务代替真实监视循环（测试不读本机网络、不发探测）：同进程依次建两个 runtime，各自任务数为 1；同一 runtime 重复调用不新建；runtime 关闭后旧任务已结束；两个 runtime 同时活着时新者接管、旧任务被中止。状态机重启：沿用同一签名也要回到 `Connected` 重新证实、代次前进、探测标志清除。源码检查：进程级 `Once`/`AtomicBool` 不得守着 `tokio::spawn`。原生 NE 连续开关两次后的 `connectivity` 跟随换网，只能在专用机上确认。

### IPv6 跟随网络：一个判定、双向原地切换（2026-11-30）

- **问题的根源**：微信图片加载不出来修了四次（复盘见 `postmortems.md`）。
  应用按 Mac 上有没有 IPv6 地址决定走不走 IPv6，微信还用自己的 HTTP DNS 取服务器地址，DNS 管不住它。
  增强模式给隧道配 `fdfe:dcba:9876::1` 并接管 IPv6，在真实网络没有可用 IPv6 时让 Mac 看起来“有 IPv6”；应用连 IPv6 被拒绝（ECONNREFUSED），把它当成服务器坏了，轮换下一台 IPv6 服务器而不回落 IPv4。
  三处各自判断 IPv6（启动看默认路由、直连看网卡地址、网络状态看路由器），只在启动时决定一次，之后只处理“没有 → 有”。
  用户的网络是路由器通告了 IPv6 默认路由却不给前缀：路由表有默认路由，系统网络状态里没有 IPv6，网卡只有链路本地地址；内核换网后看到默认路由就重启并接管 IPv6，之后再也不退回。
- **规则**：Sluice 不能让 Mac 看起来比真实网络更有 IPv6（`architecture.md` 第 6 节）。
- **唯一判定**（`src/ipv6net.rs`）：可用 = 物理网卡有 IPv6 路由器，并且有链路本地以外的地址（ULA 也算，与应用一致）。
  路由器取服务的 IPv6 状态（路由器通告），手动配置的服务只记在全局 IPv6 状态里（`State:/Network/Global/IPv6` 的 `Router`，且 `PrimaryService` 是该服务，在虚拟机里实测）；只有路由表里的默认路由不算路由器。
  `Tracker`：失去立即生效，获得要连续可用 `SETTLE`（10 秒），第一次读数立即生效。
  直连（`util::ipv6_unroutable`）、网络状态（`netstate::signature`）、唤醒等待（`reload::renew_after_sleep`）都用它；`the_ipv6_answer_has_one_source` 扫描源码，别处再凭 `router6` 或自写地址检查判断就失败（临时放回旧写法验证过能报出）。
- **增强模式**（`sysnet::Ipv6Routes`，全局 `IPV6`）：三种状态。
  `Captured`：隧道带 ULA，`::/1`、`8000::/1` 与 `tun-included-routes` 的 IPv6 指向隧道，排除路由经路由器，加限定出口网卡的 IPv6 默认路由给 Sluice 自己的 IPv6。
  `Held`（网络没有可用 IPv6 或配置 `ipv6 = false`，且开着 `block-ipv6-bypass`）：隧道只有 `fe80::1`，两段是隧道上的阻断路由，应用立即得到 EHOSTUNREACH。
  `Off`（同上但关着 `block-ipv6-bypass`）：什么都不加。
  `follow` 读一次网络并移到应有的状态：先建立四条 `/2` 临时阻断，再替换常规路由和地址；失败保留临时阻断与未完成操作的归属，下一轮重试；成功后撤临时阻断，路由器变了也在保护下重建。
  链路本地地址在切换中保留，避免删除最后一个 IPv6 地址连带影响路由。
  启动时 `start_ipv6` 立即按第一次读数决定；之后 `reconcile_ipv6` 由维护循环每 2 秒调用一次，`refresh_pinned` 换网后也调用；不重启增强模式。
  `reclaim_routes` 只夺回当前接管的 IPv6 路由。
  netops 白名单加了 `ifconfig <自己的 utun> inet6 <地址> delete`。
  配置重载时 `set_ipv6_policy` 更新 `block-ipv6-bypass` 与 `ipv6 = false`，下一轮生效。
  状态报给 `capability` 的 `ipv6`（`captured`/`held`/`off`/`error`），“内核实际状态”显示为“经隧道”“网络无 IPv6，已阻断”。
- **配置关闭 IPv6**（`RoutePlan::refuse_ipv6`，`[General] ipv6 = false`）：有 IPv6 的网络上也是 `Held`，不再接管进隧道后拒绝。
- **系统扩展**：以前只要配置没关 IPv6 就总带 IPv6 设置。现在启动、每次物理路径变化、唤醒恢复及每两秒维护时调 `sluice_ipv6_reach`（同一个 `ipv6net`），只在网络有 IPv6 时带 IPv6 设置，变化时串行调用 `setTunnelNetworkSettings`，仅成功回调提交状态，失败保留旧值并重试。系统扩展没有阻断路由，所以“正在稳定”也算有，获得 IPv6 时立即接管；开启防 IPv6 绕行时同时启用系统 `includeAllNetworks`，避免尚无 IPv6 设置或更新失败时绕行。
- **维护循环**（`router/health.rs`）：曾只在 `watches_network()`（脚本、子网策略组、DNS 跟随网络、守护）为真时启动，没开这些功能的配置下增强模式从不修复出口路由、不夺回路由。现在始终启动：读网络环境仍按 `watches_network`，增强模式运行时（`sysnet::own_tunnel`）每轮跟随 IPv6、每 2 轮夺回路由、换网或每 15 轮修复出口路由。

### 虚拟地址（fake IP）：一张表、一个入口（2026-11-26）

- **问题的根源**：fake IP 的对应表原来由 `main.rs`（增强模式）和 `tunnel_ffi.rs`（系统扩展）各建一份，只以参数交给隧道；隧道 TCP/UDP（原 tun::to_target，已在 `b4bdcca` 收进统一入口）和 ICMP 各写一套转换，HTTP/SOCKS5 监听（含 SOCKS5 UDP）完全没有。增强模式同时打开系统代理，读系统代理、但自己先用系统 DNS 解析的应用（Gemini 桌面应用）对代理发 `CONNECT <fake IP>`，假地址被原样交给节点，永远没有回应。表只在内存里，内核重启后旧地址在所有入口都失效；路由也不检查目标是不是假地址。
- **设计**：
  - `src/fakeip.rs` 的 `Pool` 是唯一的表，增强模式运行期间 `fakeip::install`（`Installed` 释放时写回并卸下），`FakeDns` 只负责回答 DNS、从它分配。
  地址按最近使用回收（DNS 回答和连接都算使用，顺序用递增序号，不按毫秒），每 30 秒把有变化的表写到配置所属用户缓存的 `fake-ip.tsv`（`resource_cache::atomic_write`，root 内核以该用户身份写；读回只认同一网段、普通文件、不跟随符号链接，坏行跳过）。
  使用记录只在距上次写入超过 10 分钟时才算变化，避免稳定使用时反复整表写入。
  没有安装时网段不算 Sluice 的（可能是其他程序的隧道）。
  - `Router::destination`（`src/router/destination.rs`）是唯一的转换：fake IP 换成域名；表里没有的用握手里的名字，没有名字就拒绝；真实 IP 而握手名字属于守护（含伴随地址）或 MITM 的，换成名字；其余原样。
  所有入口（隧道 TCP/UDP、ICMP、HTTP CONNECT、HTTP 绝对 URI、SOCKS5 CONNECT、SOCKS5 UDP、系统扩展里的监听）先调它；`decide_with`、`decide_logged`、`dispatch_with`、`route_udp_decision_with` 再调一次（幂等），入口遗漏也不会按假地址路由。
  `Router::needs_name` 告诉入口要先读名字。
  - 最后一道：`Router::refuse_fake_dial` 在 `open_as`、`open_udp`、`echo` 拒绝任何发往已安装网段的连接（`dial_refused` 计数，正常应为 0）。
  - SOCKS5 UDP 目标被改写时（fake IP、守护名字），该目的地单独一条关联，回包地址改回客户端用的地址。HTTP 绝对 URI 指向 fake IP 时，`Host` 写成域名。
  - 状态：`capability` 的 `fake-ip`（`persistent`/`memory`/`off`，应用显示为“虚拟地址表”，`memory` 标黄），`/v1/status` 的 `fake_ip`（条目、读回、按名字恢复、拒绝、最后检查拒绝、回收次数）。
- **行为变化**：代理入口读名字的条件与隧道一致（守护的 443/80、配置的 `sniff-tls`/`sniff-http` 端口、MITM 可能匹配的端口、表里没有的 fake IP）；经代理连接真实 IP、握手名字属于守护或 MITM 的，改为连接那个名字（原来只有隧道这样做）。

## 出口守护与隐私

### UDP 出口守护必要性与异步许可（2026-12-02，L2）

- **必要性与现状**：QUIC/HTTP3、通话与其他 UDP 不继承 TCP 的远端出口；代理可按协议、目标、地址族或关联分流。因此 UDP 必须有独立许可与检测，不能仅靠 TCP 通过放行。现有 `udp=block/quic/allow`、同节点三次独立 STUN、TCP 比对、续验与统一入口已经实现，继续由 Guard 与 Router 所有，不再新增第二套状态机或应用推断。
- **可复现缺口**：`open_udp_decided` 在检测、DNS、建关联、队列移交之间有 await，后续缺少同一份许可复核；通道满时可在撤销后继续移交。select 进入 packet 分支后不再监听客户端关闭。SOCKS 关联缓存键缺 guard index，两个守护同出口同目标可能共用固定旧守护的 pipe。先用有界队列/挂起恢复回归取得失败，再修复。
- **归属与实现**：Guard 生成仅进程内使用的 DatagramPermit（网络/relay代次、TCP检查证据、UDP检查证据、地址族），判断仍只在 Guard。关联绑定创建时网络代次；解析与建连 await 后失效就丢弃资源，不能把新许可用于旧网络/relay的关联。每包准备先取得许可，等待通道 reserve，随后在 Guard 的代次锁内核对证据并同步提交槽位；提交点不再 await。所有包准备与客户端关闭做关闭优先 select，提交前再查关闭。SOCKS 缓存键包含守护，未守护流仍沿用原共享逻辑。

| 状态/切换 | 行为与验证 |
| --- | --- |
| 默认 block / 不支持 / 初次未验证 | 不放业务包，不退 DIRECT；旧配置保持默认 |
| TCP与UDP新鲜且一致 | 只对当前代次/证据/地址族许可，在移交点复核；不把static capability当实测 |
| DNS/建关联/队列等待时换网、relay变化、TCP失效、UDP重验失败或过期 | 旧许可拒绝移交；关联跨代次终止，不复用旧transport；注入阻塞后撤销回归 |
| 客户端关闭并解除等待 | 取消包准备、释放通道槽与关联，不启动迟到移交；挂起reserve后关闭回归 |
| 同出口/目标、不同守护 | 不共用guard所有权；缓存键隔离回归 |
| 续验期间原结果仍有效 | 沿用已有有效规则，不为每包新建探测；证据更新交错时保守丢弃当前包/关联 |

- **信任与证明边界**：第三方 STUN 是探测路径的样本，不是对抗恶意代理/探测服务器的密码学出口证明，三次也不能排除按目的/关联分流。`udp=quic` 是443端口、Initial/固定比特与已知STUN的头筛选，不是完整QUIC解密认证。要求不发送任何UDP时必须保持 block；允许UDP是用户在此能力边界内的显式选择。撤销阻止尚未移交的数据；已经交给transport/OS或已发送的数据不能追溯撤回，不声称物理发送瞬间绝对可撤销。
- **验证与暂缓**：回环/有界队列、失效/取消/跨守护及既有守护回归、本机Clippy可现在完成；原生NE、真实公网STUN可达和服务商对各业务目标的出口需要专用Mac/网络及实际业务证据，列待验；24/72小时仍由Muse负责，不在本机开系统代理或Helper。

### Meta Muse 桌面应用与图标（2026-12-01，L2）

- **证据**：本机 `/Applications/Muse.app` 的 Info.plist 报 `com.meta.endo`、版本 14.1，`codesign` 同时报告该标识与 `Developer ID Application: Meta Platforms, Inc. (V9WTTPBFK9)`；现有 Muse 预设 `apps=[]`，`GuardIcon` 只经预设/条目应用 ID 读取系统图标，因此回退地球图标。
- **规则、归属与副本**：把已核实的包标识加入 `EgressGuardPreset` 与静态共享清单，沿用 `AppLookup`/`GuardIcon`，不再按名称或固定安装路径另外识别。Meta 的 Team ID 不作为全厂商守护，避免误收其他产品。旧守护经现有 Feed 对账补齐应用，保持策略/节点/IP；未安装时仍显示通用图标，未知应用不按相似名字匹配。
- **运行配置边界**：12 月 1 日后续只读复核发现现有 Muse 守护已含 `com.meta.endo`；本轮没有写入该配置。本次修的是预设、预设图标及旧守护自动补齐，不能把图标缺失当作运行时未守护的证据。
- **状态与验证**：新建/旧守护更新、已安装/未安装、静态清单一致、旧配置出口不变；扩充预设测试及本机 Info.plist 的已安装应用检查。浅深色截图核对系统图标；不修改当前运行配置或安装包。

### 隐私与协议兼容：ECH、QUIC 与出口能力（2026-12-01，L3）

- **证据与根因**：检测页截图显示延迟差、远端 TCP 栈、浏览器存储/指纹、HTTP/3 与 ECH。前四类不等于真实 IP 泄漏；本机代理不能消除物理延迟或代替浏览器管理站点数据，流式代理的远端 TCP 特征由出口决定。源码证实守护本地 DNS 把 HTTPS/SVCB 置空；UDP 只复用 TCP 检测结论，且未统一执行出口地址族约束。这是 DNS/传输能力与保护策略缺少协调，不能通过全局放行解决。
- **规则**：配置许可、协议静态能力和实际检测分别记录，不从错误文字判断。旧配置保持 UDP 默认拦截；新增 `udp=quic` 只允许 443 的 QUIC 数据，其他 UDP 仍拦截。任何守护 UDP 在发送业务数据前独立检测映射出口，必须与新鲜 TCP 检测一致、符合允许范围且不是本机地址；查询、探测、业务流全程不得退回 DIRECT。所有入口共用 `Router` 的 UDP 保护，后续数据包同样检查，地址族按守护/测得出口固定。
- **ECH**：新增全局 `ech=true`，默认关闭以保留旧配置“域名不送任何递归解析器”的约定。
  开启且 `local-dns=true` 时，仅向已验证的守护出口发加密 HTTPS 记录查询（固定解析器 IP，避免引导递归），按路由而非随意选出口；失败返回无记录，A 记录仍是原域名的 fake IP。
  只转发可保持原目标归属的 ServiceMode HTTPS 记录：移除真实地址 hints，保留 ECH/ALPN，拒绝跨域目标、AliasMode、压缩循环、截断或非法参数；不能安全表达的记录不冒充已支持。
  缓存属于 Router/守护实例、按节点与域名隔离，网络变化清空，TTL 不延长；SNI 隐藏仍由 fake IP 还原原始域名。
  系统代理不控制浏览器的本地 DNS，界面明确注明增强模式前提。

| 输入或切换 | Helper utun | NE | 验证 |
| --- | --- | --- | --- |
| ECH 关闭 / local-dns 关闭 / 未守护 | 保留原语义 | 共用 FakeDns | 配置与 DNS 基线 |
| ECH 开启，代理已验证 | 经该出口获取并重建 HTTPS 回答，无真实地址 hints | 共用同一实现 | 回环代理/DoH 夹具，ECH 字节保留，fake IP 域名不丢 |
| DNS 失败 / 无法安全保留目标 / 解析器不返回 ECH | 返回无记录，不直连补查 | 相同 | 恶意、截断、AliasMode、超时与回退 |
| UDP block / 节点无能力 / QUIC 被节点禁用 | 拒绝，报告不同原因 | 相同 | 协议能力表与守护判定一致 |
| UDP 允许，TCP 已验证，UDP 未验证/过期 | 独立探测；成功且相同出口才发送 | 相同 | STUN 事务、来源、IPv4/6、错配、失败 |
| QUIC 模式后续包改发 STUN/其他协议 | 逐包拒绝，不因首包通过而放行 | 相同 | 真实 UDP 回环夹具 |
| 换网/重载/节点或策略切换/休眠恢复 | 旧检测与 DNS 缓存失效，异步旧结果不能写回 | 相同 | 网络代次、缓存与对账测试 |
| 停止/崩溃 | 沿用已实现的系统恢复和断网保护，临时任务随通道释放 | 相同 | 不新增系统状态，T-86 隐私回归 |

- **归属与副本**：能力与发送许可在 Router；STUN/UDP 检测状态在 Guard；HTTPS 记录解析在 DNS。应用只解码结构化状态、编辑开关和显示边界，诊断复用现有 `/v1/guard` 与路由追踪；不增加一套应用侧网络判定。同步配置解析、Swift 读写、API、连接复核、TUN/SOCKS 两入口、内置预设、中文/英文、README/指南/矩阵；保持 fake IP 唯一表与 privileged 出站套接字通道。
- **续验与切换**：UDP 三个独立关联并发采样；后台半有效期续验，仍新鲜的业务包走内存快路径，不排队等网络探测。网络变化统一清空；relay 的选中跳改变时只撤销 relay 出口与相关 DNS 缓存，稳定的具体节点仍可复用。两类 DNS 缓存和 UDP 检测都计入睡眠时间，旧代次结果不得写回。`AllNodes` 的范围归属和 Muse 桌面识别见相邻 L2 设计。
- **验证与五点**：不新增路由/DNS 系统设置，期望与实际由现有接管/断网保护维持；检测过期、未知、失败一律拒绝，原因由状态接口上报，停止无额外系统还原。先写异常/边界夹具，再相关测试，结束跑 Rust/Swift 全量、Clippy 与 VM 隐私回归。真实公网解析器、浏览器协商、原生 NE 和用户检测页依赖外部条件，未实测时明确记入当前状态；不改本机正在用的网络、配置和浏览器数据，不打包发布。

### Claude Duet 与 Claude 共用守护（2026-12-01，L2）

- **证据与范围**：[Anthropic 产品页](https://claude.com/product/claude-duet) 明确 Duet 在电脑上使用 `claude.ai`，共享 Claude 账号；独立应用为 iOS/Android。本机只有 `com.anthropic.claudefordesktop`，没有可核实的独立 Mac Duet 应用。现有 `claude.ai` 后缀规则已覆盖网页入口，不新增未经确认的域名或包标识符。
- **规则与归属**：预设显示为 `Claude / Duet`，配置 ID 仍是 `claude`。两者共享已有策略、允许出口、伴随地址和 Anthropic 签名覆盖；不创建可选不同出口的重复预设。域名清单仍归 `EgressGuardPreset` / Feed，放行判断仍归内核 `guard`。

| 输入或切换 | 结果 | 检查 |
| --- | --- | --- |
| 新建 Claude / Duet 守护 | 只生成 `claude`，Duet 网页与 Claude API、资源共用出口 | 预设、配置往返 |
| 已有 `claude` 守护更新、重载 | 名称自动显示 Duet，保留策略、允许 IP、路由模式、节点；旧域名由现有 Feed 补齐 | 旧守护对账、二次对账无变化 |
| 未开启 Claude 守护 | 不因产品名称变化自动添加守护 | 对账仅针对已有条目，未改变更新路径 |
| 类似但非 Anthropic 的域名 | 不因名称含 Claude 或 Duet 而匹配 | 后缀边界反例 |

- **副本与验证**：核对内置预设、静态 `website/guard/presets.json` 的完整 Claude 域名/应用/伴随地址/签名列表；同步后台服务显示名、README、用户指南。相关 Swift 守护测试与官网后台测试；没有改变路由、系统设置或两种后端。未实测 Duet 登录或移动端应用，Duet 云端电脑发出的请求不由本机 Sluice 控制。

### 出口保护连续性与 Meta 账号覆盖（2026-11-30，L3）

- **证据与根因**：本次只读核查和截图见 `dev-log.md`。`Ipv6Routes::enter` 在替换前撤旧路由，失败后清空保护；NE 提前提交 `ipv6Captured` 且失败无定期重试；升级正常退出可能解除 pf；STUN 判断只管识别成功的浏览器 UDP；Muse 预设只有两个域名，未覆盖账号中心。上海定位本身尚未取得对应登录源 IP，不作为这些缺口的复现结论。
- **规则与归属**：IPv6 决定仍归 `ipv6net` / `Ipv6Routes`；替换受保护状态前先完整装上自己的 utun 上四条更具体的 `/2` 临时阻断路由，全部替换成功才撤临时阻断。
  替换失败保持阻断并重试，显式关闭和正常停止才清理。
  NE 的设置以完成回调成功为准，串行应用、代次隔离、每两秒复核，失败重试；开启 IPv6 防绕过时使用系统 `includeAllNetworks` 避免未带 IPv6 设置时绕过。
  升级退出保留已有断网保护，普通退出的默认动作也保留，明确解除仍尊重用户。
  WebRTC 判定统一在 `Router::decide_with`，原始决定、日志决定、TCP dispatch 与 UDP 都执行，不依赖进程识别，逐包检查缓存 UDP 流的后续包，标准端口覆盖 TCP，已有 TCP 嗅探结果也识别 STUN；切换开关重建直连 UDP 与标准端口 TCP 流，不让已存在的流沿用旧 Router。
  加密或未嗅探的非标准 TCP 协议无法保证识别，不能宣称所有流量匿名。
- **状态与切换**：

  | 输入或切换 | Helper utun | NE / 应用 |
  | --- | --- | --- |
  | 启动、Held ↔ Captured、路由器改变 | 先装完整临时阻断，再替换；新路由成功才解除临时阻断 | 只提交成功设置；两次更新不并发 |
  | 任一步安装或删除失败 | 不撤临时阻断；未完成保护前不撤原有路由；下一轮继续 | 保留上次成功值，下一轮重试同一目标 |
  | 抖动、换网卡、休眠唤醒、重载 | 沿用同一状态与跟踪表；不绕开临时保护 | 新生命周期丢弃旧回调；唤醒与重载重新复核 |
  | 显式 Off、停止、进程被杀 | 删除自己拥有的常规与临时路由；失败仍由 netops 的 Ledger 还原 | 停止取消维护，系统移除隧道；已有系统断网保护规则保持原语义 |
  | 升级退出 | pf 保留，内核停止期间无公网 TCP/UDP；重开按原设置接管 | Sparkle 安装委托标记升级退出，默认保留保护 |
  | STUN 直连、进程未知或原生程序 | 防泄漏开关开启时拒绝；代理仍放行；关闭时按规则 | 系统代理未承接的流量仍须增强模式覆盖 |

- **Meta 域名**：Muse、Meta 账号域名、Facebook/Instagram/Oculus 登录与 Meta 自有 SDK、CDN、短链及其他 Meta 产品域名全部直接守护；这些请求的接收方都是 Meta，不以近期访问或进程识别作为保护前提。以 Meta 官方账号文档、用户截图和公开页面为依据；内置预设与 `website/guard/presets.json` 同步，已有 Muse 守护由现有 Feed 路径补齐，不自动创建用户未开启的守护。
- **系统五点与副本**：目标是新状态或临时阻断；实际值记录常规路由、临时路由及 NE 已确认设置；每轮纠正；失败写 `capability` / 日志；正常停止和 netops 收尾撤销全部所有路由。全仓核对 `HELD_IPV6`、netops 白名单、NE 设置与连接选项、WebRTC 文案及测试、退出路径、两份预设与 Feed 更新。
- **验证方案**：先加路由替换逐步覆盖与故障注入、NE 串行更新与旧回调、升级退出政策、STUN TCP/未知进程、Meta 后缀覆盖与旧守护同步测试；全量 Rust/Swift 与 Clippy；T-86/T-87 在现有 Tart 虚拟机运行。NE 真实签名运行与用户 Meta 新登录源 IP 仍须真机，列入当前状态；本机不操作代理、Helper 或正在用的配置，不打包发布。

## 节点、配置与资源

### 本机协议收尾与模板服务地区（2026-12-02，L2）

- **证据与规则**：MASQUE mTLS复现时独立connect-ip-go返回IP1244字节过大，而参考服务器使用默认1200 QUIC初始包，低于库自身Transport为CONNECT-IP配置的1350。先将本地参考启动配置与库推荐容量对齐，保留TLS认证、1280 IP MTU和4096 UDP测试，不缩负载、不改上游源码。Snell/relay波动保留首次证据，短重复已复现；只有完成根因及独立对照后才结案。
- **模板所有者**：scripts/templates.py唯一声明服务需要避开的地区、名称识别规则及是否排除高倍率。订阅展开是节点候选的唯一判断点：已确认出口地区优先，未知才按模板名称正则估计；地区估计不证明服务解锁或实时出口。AI和TikTok各有受限候选及自动组；移除默认出口/全部节点/其他未过滤组回退，空候选拒绝，旧保存选择只能选择新候选内成员。
- **结构与副本**：GroupDef保存地区排除代码与未知地区名称排除正则；native/YAML解析、序列化、profile_import统一保留语义。现有普通exclude-filter仅排高倍率，不因HK名称覆盖已确认US。模板最低内核版本与源码版本提高到未发布2.1.9（已发布版仍为2.1.8），旧内核不接受新模板；不上传/签名发布远程模板。

| 状态 | 处理与验证 |
| --- | --- |
| 名称HK/CN、尚未确认地区 | AI/TikTok不收；无其他节点则拒绝 |
| 名称HK、确认US / 名称US、确认HK | 前者按US收，后者排除；手动节点、订阅、链路出口共用判断 |
| 正常地区与高倍率 | 地区许可与普通倍率排除分别核对；普通流媒体保持地区可选 |
| 旧选择曾用默认/HK、重载 / 空范围 | 不保留失效成员；不回退直连、默认出口或全部节点 |
| 新模板、旧内核 / 本机加载 | min-app拒绝新语法；本机结构、路由、地区分类与空候选回归通过 |
| MASQUE正确身份 / 缺身份 | 同独立参考先通过完整正控，再必须拒绝缺身份；负向不因服务崩溃或正控失败通过 |

- **验证边界**：本机隔离服务端、完整负载与矩阵可做；公网真实服务解锁、NE与长跑仍需专用条件，不用离线通过代替。

### 全局出口与空节点范围（2026-12-01，L2）

- **证据**：`NodeScope.write` 将空选择和 nil 一起删除，Rust/Swift 对空节也读成 nil；`Router::global_options` 枚举全体出站，停机时 `Core.menuGlobalRoute` 也直接列整个节点库，均未沿用 `use=*` 已解析的范围。
- **规则与归属**：缺省范围才是全部节点；存在但为空的 `[Node Scope]` 是明确不选节点。订阅展开的 `AllNodes` 仍是作用域解析所有者，存下已解析的节点名供全局候选读取；原始本地配置用同一解析器。节点库仍完整载入以支持显式规则/策略引用，不把范围误当成删除库节点或安全隔离。全局快捷节点遵循范围，保留 DIRECT 与显式 FINAL 策略组；直接 FINAL 节点若不在范围，默认回退 REJECT（不自动直连）；旧全局选择超出新范围时失效，旧配置无范围时保持原行为。
- **状态与副本**：全部→部分→空→全部、订阅节点改名（身份不变）/消失、链路节点、配置重载与停机菜单；Rust/Swift 空节往返、`use=*` 与全局候选一致、非法旧选择拒绝，界面菜单共同读取 `menuGlobalRoute`。停机视图按本地 NodeScope/目录生成预览，运行时以内核 API 为准。相关测试后更新指南与复盘，不修改用户当前配置。

### 节点库与配置

**存储**
- **节点库** `nodes.library`：在配置目录里，所有配置共用，只由应用写入；内核（普通进程、Helper 的 root 进程、系统扩展）只读。三段：
  - `[Subscription]`：订阅（地址、名称、User-Agent、更新间隔、全局节点过滤）。一条订阅由地址加 User-Agent 识别。
  - `[Proxy]`：手动添加的节点。
  - `[Proxy Group]`：只允许 `relay`（链路），每一跳都是节点（订阅节点、手动节点或另一条链路）。
- **配置文件**：只有本机设置（监听、DNS、增强模式等仍每份配置各一套）、策略组、规则，以及 DNS、MITM、重写等配置级功能。
  - 智能配置另有模板来源行（`template=true`，即“托管”标志）和可选的 `[Node Scope]`：`subscription = <订阅>`（整条，新节点自动加入）、`node = <协议>|<地址>|<端口>`（单个订阅节点，按服务器身份）、`node = <名称>`（手动节点或链路）。没有 `[Node Scope]` 就是全部节点。
  - 前置节点由策略组来选的链路，写成自定义配置里的 `relay` 策略组，只属于这份配置。
- **名称**：订阅、手动节点、链路的名称全局唯一，并且不能和任何配置里的策略组重名。应用在添加和改名时检查全部配置；内核载入时遇到冲突就报错并写明是哪两个名字，不做取舍。模板组带 `@Sluice 模板/group/` 前缀，不参与冲突。
- 旧的 `subscriptions.library`（订阅库第一版，没有发布过）由升级迁移并入 `nodes.library` 后删除。

**内核**
- 载入顺序：读配置 → 合并节点库（并检查名称）→ 展开订阅 → 智能配置展开模板（模板里的“全部”指节点范围内的节点）→ 建路由。三个进程入口和 `catalog`、`nodes`、`route` 等命令都走 `reload::build_inner` 这一条路。
- 引用：`@订阅/节点`、`use=订阅`、手动节点和链路直接写名称；`use=*` 是全局全部节点（订阅节点、手动节点、链路）。
- 实现：`subscription::merge_node_library`（`reload::build_inner`、`catalog`、`nodes` 三处调用）、`node_library`（只许三段、只许 relay、链路每跳都是节点）、`AllNodes`（按订阅、手动节点、链路的顺序列出范围内的全部节点，链路按最后一跳描述，用来过滤和归地区）、`Config::node_scope` / `library_chains` / `node_scope_missing`。
  模板的 `include-all-providers` 和 `use=*` 都展开成 `ALL_NODES`。
  导入时为 `dialer-proxy` 生成的链路才会顶替对应节点出现在组里（链路名就是节点名），节点库的链路和配置里自己写的 `relay` 组不会。
- 模板组的 `include-all-providers` 扩展为节点范围内的全部节点，手动节点和链路也算；地区先看已确认的出口，没有再按名称；链路按最后一跳。勾选过、但已从订阅里消失的节点忽略，数量报给应用用来提示。
- 运行中的内核载入全部订阅，每条按自己的间隔后台更新；`/v1/subscriptions` 返回全部订阅。下载缓存按地址和 User-Agent 共用（已是这样）。
- **导入只取节点**：节点列表、分享链接、Clash 或 mihomo YAML、Surge、sing-box 都只解析节点。
  完整配置取 `proxies` 和 `proxy-providers` 的节点，provider 的节点算在这条订阅名下（内部引用 `@订阅/provider名/节点`，界面显示原名），载入时下载，不变成单独的订阅。
  `dialer-proxy` 指向同来源的节点时生成链路节点，指向来源里的策略组时跳过并写明原因。
  参数分级规则不变。
  CLI：`sluice import-nodes <来源>` 取代 `import-profile`；`detach-profile` 只用于智能配置取消托管；`smart-profile` 不再需要订阅参数。
- 导入实现：订阅载入时，完整配置的 provider 由 `provider_nodes` 下载并注册为 `@订阅/<provider>%2F<节点>`（`SubscriptionNode.name` 仍是原名），不跟随 provider 自己的 provider；`apply_dialers` 把 `dialer-proxy` 变成订阅内的链路：`@订阅/节点` 成为 `relay`（前置在先），节点本身改名为 `@订阅/节点#direct`，前置不是本来源的节点（是来源的策略组）或成环时跳过并写明原因。
  以前普通订阅里的 `dialer-proxy` 会被忽略、节点直连，这是一个已修的正确性问题。
  粘贴的节点由 `subscription::manual_nodes`（CLI `import-nodes <文件|->`，输出 JSON）转成节点库的 `[Proxy]` 行和链路，节点本身保留为“名称 直连”，名称去掉 `=`、`,` 并去重，重名时链路的前置指第一个。
- **兼容**：手写配置里仍有 `[Subscription]`、`[Proxy]` 的照样接受，和节点库合并；应用不再往配置里写这些。用 `import-groups=true` 引用非 Sluice 模板来源的配置载入时报错，提示在应用里完成迁移。Clash 策略组和规则的转换代码保留（内置模板是 Clash YAML），规则引擎支持的规则类型全部保留。

**应用**
- **“节点”页**（全局，和当前配置无关）：页头有搜索、测速、“添加”（订阅地址 / 粘贴节点 / 从文件导入 / 新建链路）和“全部更新”。按订阅分组，加“手动添加”“链路”两组；订阅组的标题卡片有流量、到期、更新、无法使用的节点，以及编辑、改名、更新、删除。延迟全局一份。改名同步所有配置的策略组、规则、节点范围和已选节点；删除前列出受影响的“配置 → 策略组”，会变空的组单独标出。
- **添加**：订阅地址先下载预览（节点数、跳过原因、流量）再保存；粘贴的链接、节点行、YAML 或 JSON 片段存为手动节点，重名自动加编号；文件内容同粘贴，要随外部更新就用 `file://` 订阅。没有“导入完整配置”窗口。
- **新建配置**：
  - **自定义配置**（默认）：起点可选“空白”（`默认出口 = select, use=*` 加 `FINAL,默认出口`），或者“以 Sluice 规则为起点”（复制一份内置模板的组和规则，不托管，之后自由修改）。
  - **智能配置**（标注“新手”）：选分流方式，节点默认全部；节点库为空时同一窗口里填一个订阅地址。
- **智能配置**：策略页配置菜单里的“节点范围”按订阅分组，可整组或单个节点勾选，能搜索、按地区筛选、整组全选或全不选（复用 `NodeChecklist`）；有不在范围里的新节点或勾选的节点消失时，节点页提示。“取消托管”沿用停止跟随模板，转成自定义配置。“在本机修改此组”保留，仍算托管。
- **首页**：订阅流量卡片显示全部订阅，过期、将用完、快到期的排前面，四条以后收起。
- **其他**：策略页成员选择器按订阅分组显示全局节点；出口守护的自定义节点组仍是配置里的策略组；命令面板去掉“导入完整配置”，加“添加订阅”“添加节点”；“配置文件”页列表里有“节点库”，可以编辑文本，保存前经内核校验。侧栏切换器显示“自定义”或“智能配置 · 托管”。

- 应用数据层：`NodeLibrary.swift`。
  纯函数部分：`contents`、`takenNames` / `nameProblem`（名称对节点库和所有配置的策略组、配置自带的节点和订阅都唯一）、`addingSubscription`（地址加 User-Agent 相同就用已有的）、`addingNodes`（重名加编号，链路跟着改跳）、`editing`（配置里的组成员、`use=`、subnet 的网络策略、规则、`[Node Scope]`）、`editingLibrary`（定义和链路的跳）、`impact`（受影响的组、会变空的组，以及挡住删除的规则和网络策略）、`chains(through:)`。
  `Core` 扩展：`addLibrarySubscription`、`addManualNodes`（经 `sluice import-nodes`）、`renameLibraryItem`（全部配置一起改，任何一份保存失败就全部撤回）、`removeLibraryItem`（规则、网络策略或链路还在用时拒绝，请用户先改）、`libraryImpact`；`Core.saveProfileText(_:_:expected:choices:)` 保存一份配置并按映射迁移已选节点（当前配置经内核校验并重载，其他直接写文件）。
- 删除时，规则、subnet 组的网络策略直接用到它就拒绝，不会替用户删规则或改路由；组里的成员和 `use=` 会被去掉，变空的组在确认时单独列出。

**已删除**（2026-11-21）：导入完整配置窗口、跟随来源与“完整导入”类型；订阅库第一版的引用写法、存入开关、移入、合并、撤销和窗口；外部来源的托管展开（`import-groups`、`SUBSCRIPTION-RULES` 只留给 Sluice 模板）；完整导入时转换 Surge、sing-box 的组、规则、DNS、重写、MITM 的代码（singbox_profile.rs 和 `profile_import.rs` 的对应部分）；`= library` 引用；只比较组和规则的 import_compat.py、基线和每周工作流（改为节点级对照）。已删除的文件不加代码格式，见 `054d14d`、`7c94fa2`。

**会被用户察觉的行为变化**：完整导入不再跟随来源更新组和规则；所有订阅都在后台更新。写进迁移通知和发布说明。

### 导入、模板与兼容（改代码时对照）

- **托管展开**（外部来源的托管已删除，现在只用于 Sluice 模板）：`[Subscription]` 的 `import-groups=true, import-rules=true`，`[Rule]` 里的 `SUBSCRIPTION-RULES,<名称>[,skip=<id>|<id>]` 标出上游规则位置。每次载入时在 `subscription::expand` 里展开；上游 FINAL 取代本地最后一条 FINAL。
  - 本地覆盖：本地写同名组 `@来源/group/X` 即覆盖上游组（`import_group_defs` 跳过上游的）。规则用稳定 ID 停用（`profile_import::rule_id`，按规则原文计算）。
  - 停止跟随：`profile_import::detach`（CLI `detach-profile`），应用里迁移选择记录（`SelectionFiles.rename`）。
- **转换核心只有一份**：`profile_import::convert_rules_with_ids`、`subscription::parse_group_defs_report`，导入时和运行时都用它，保证两边结果一致。
- **智能配置**：`[Subscription]` 带 `template=true` 的来源只提供组和规则，`include-all-providers` 取本配置其他订阅（`source_groups_context`）。
  - 模板在 `resources/templates/smart-{cn,global}.yaml`，由 `scripts/templates.py` 从同一份定义生成（不要手改，CI 跑 `--check`），内置在内核里；独立于应用版本发布在 `https://sluice.top/downloads/templates/`，每 6 小时检查（`subscription::TEMPLATE_CHECK_SECS`，与订阅间隔无关）。
  下载的模板必须用发布（Sparkle）密钥签名，只含组、规则和 `x-` 锚点（`ruleset::verify_template`），版本（`# sluice-template-version:`，`yyyymmddNN`）不低于内置模板和本机已接受的版本（`<url>#version` 缓存，防止重放旧模板回滚规则）。
  载入结果经 `SubscriptionInfo.template`（版本、来源）报给应用。
  - 组改名或合并写 `# sluice-template-renames: 旧=新`（`ruleset::template_renames` → `Config::template_renames` → `Router::follow_renames`）：旧组的选择带到新组，新组已有选择时不覆盖；旧组仍存在时不迁移。
  本地覆盖旧组的 `@Sluice 模板/group/旧`：内核在 `TemplateStatus.renamed_overrides` 报告（模板没有旧组、有新组，本地有旧组的版本、没有新组的版本），应用 `Core.followTemplateRenames` 用 `PolicyChanges.followingTemplateRename` 把它和全部引用改成新组名后保存，每次启动每个改名只试一次。
  - **分组原则**（2026-11-26 定）：按流量对出口的要求分组，不按网站类别；一个组只有在用户确实会为某个原因切换、且切换真的改变那部分流量时才保留。现在是默认出口、AI（首选 `smart` 组“AI 自动”，排除香港、中国与高倍率，按网站固定出口）、流媒体（拒绝 YouTube 的 UDP 443）、社交（含 Telegram IP 段）、回国（仅 global）、广告拦截（默认直连）。TikTok 拒绝香港却放在流媒体，这类特例以后再定。
  - GeoSite：带 Sluice 模板的配置在没写 `geosite-db` 时用 `sluice:geosite`（`ruleset::sluice_geosite`）：模板目录里签名的 `geosite.dat`，取不到或校验失败回退到 MetaCubeX；正文更新失败时旧正文按它当时的签名（`#accepted`）继续有效。
  - 发布：`scripts/publish-templates.sh` 先 `templates.py --check`，再用要发布的 geosite.dat 跑 `scripts/check-templates.py`（`sluice route` 逐个核对两套模板的已知主机，失败则什么都不发布），最后签名 geosite 与模板；部署是复制 `downloads/templates/`，见 `docs/release.md`“只更新智能配置模板”。
  - 没有节点的模板组在 `prune_empty_template_groups` 去掉。
  - 地区组带 `sluice-region`：已确认出口的节点按 `<配置>.conf.node-regions.json` 归类（`Config::node_regions`），否则按名称。
- **兼容策略**（2026-11-27 改）：订阅节点以 mihomo 为准，只有两种结果：和 mihomo 一样使用，或者“暂不支持”并说明原因，不悄悄降级。
  `resources/mihomo-node-options.json` 是 mihomo 各类节点读取的参数（由 `scripts/ci/mihomo_options.py` 从其源码生成，每周检查）。
  `yaml_nodes::import` 对每个键：Sluice 读取的交给 `proxy`；等价默认值不计；性能参数（`is_degradable_option`、`DEGRADABLE_NESTED`）不使用并报告；mihomo 不读的去掉并报告（`node-ignored:<键>`，`kept` 的 `SkippedNode`）；mihomo 读而 Sluice 不支持的、以及无效取值让节点跳过，`failure_key` 报错误最先点名的参数（选项表内的项写作 `表.键`）。
  选项表内同样按 `NESTED` 判断。
  分享链接由各解析器读取，`Query` 记录读过的参数，没读的报告（空值和 `none` 不算），不支持的取值报错；`[Proxy]` 行在订阅里经 `config::parse_subscription_proxy` 忽略并报告未知参数，配置文件自己的行仍严格检查；sing-box 出站保持严格（sing-box 本身拒绝未知字段）。
  策略组仍按 `subscription::GROUP_COSMETIC/GROUP_DEGRADABLE` 分级。
- **原生与外部程序的分界**（2026-11-28 定）：订阅里常见、协议稳定可互通验证、需要和 Sluice 深度配合（UDP、测速、出口守护、链路、复用）或影响新手默认体验的协议和传输，原生实现并与真实服务端互通验证；小众或私有协议、完整组网系统（tailscale、zerotier、easytier）、变化快的对抗性混淆和用户自己的程序，不原生做，由外部程序节点（`src/external.rs`）接入，订阅卡片对“暂不支持”的协议提示可用其客户端作外部程序节点。是否从外部程序升级为原生，看“导入兼容”上报的数量，有相当用户在用才做；组网系统默认一直走外部程序。
- **兼容上报**：`# sluice-import-issues:` 的键由 `subscription::issue_key` 生成，只含族名和字段名。应用上报为 `import-compat`，后台在“报告 → 导入兼容”按键汇总（`/v1/admin/import-compat`）。
- **订阅库第一版**：已删除（第 6 步）；读旧文件的升级迁移（原 SubscriptionLibrary.swift）也在 `7c94fa2` 随全部升级迁移删除，当前只认节点库。
- **模板组的说明**：`GroupDef::note`（只在载入时设置，不解析）。`prune_empty_template_groups` 发现一个原本按地区组选择的模板组（如 AI）的地区组全被去掉时，标记 `regions-unavailable`；经 `/v1/policies` 和 `sluice catalog` 的 `note` 字段到应用，`PolicyGroup.noteText` 在策略页组卡片上显示。
- **Hysteria v1**：`src/hysteria.rs`，协议版本 3，按上游 v1.3.5 `core/cs` 实现；控制流在连接存续期间保持打开，每个 UDP 会话占一条保持打开的流。xplus 混淆与 Hysteria2 的 Salamander 共用 `salamander::Salamander`（`Scheme::XPlus`）。速率在配置里以 Mbps 保存（`hysteria::parse_rate_mbps` 读 `50`、`100 Mbps`、`1 Gbps` 等）。
- **订阅里跳过的节点**：解析失败或无法构建的条目记为 `subscription::SkippedNode`（名称、原因、上报键；`kept` 为真的是照常使用的节点上去掉的一个参数），经 `SubscriptionInfo.skipped` 出现在 `/v1/subscriptions` 和 `sluice catalog`，按订阅过滤后再列出。
  跳过节点的上报键由 `yaml_nodes::failure_key` 或 `subscription::key_from_error`（文本行、分享链接、sing-box）生成，只含协议名或参数名。
  应用 `SkippedNodesRow` 显示，`ReportCenter.submitSubscriptionIssues` 自动上报键的计数（`format:subscription`），后台在“导入兼容”里与导入问题一起汇总。
- **节点选择**：`<配置>.conf.selections.json` 按组名；`<配置>.conf.selection-nodes.json` 按服务器身份（`Router::node_identity`），节点改名后仍能选回。

## 协议与传输

### Snell TCP错误阶段诊断（2026-12-03，L2诊断）

- **证据**：新短批Snell TLS在0.02秒sequential阶段EOF，窗口无恢复主动关闭；独立Mihomo客户端也有EOF，但共享reference/源站条件未排除。Snell TCP worker把try_join错误结果仅用is_ok判断复用，实际帧认证/截断/拒绝原因被丢掉，TLS客户只能见EOF，确定缺少诊断但不是已确定协议根因。临时参考→源站tap40case39PASS/1plain Snell UDP32超时，TCP未复现；tap会改调度不能覆盖原FAIL。
- **归属与规则**：每个Snell TCP worker分配单调匿名trace，日志只记version、obfs模式、静态阶段及错误链；不记PSK、salt、nonce、正文或配置路径。帧读取依原Framing所有者标盐/长度/正文读取与认证阶段，upload/download静态Context区分方向，原try_join的取消/成功复用条件不变。无新增任务/重试/阈值，不把日志当路由或许可事实。
- **验证**：先注入盐/长度帧/正文截断以及长度/正文认证破坏，确认原代码缺阶段证据，再补Context保持同样拒绝；原全版本正常认证、重用、关闭与互通负控保留。独立监督复核闭包行为和日志字段后更新该worker指纹；重建正式bin、目标短重复获取实际失败阶段，不以一次PASS结案。

### SOCKS UDP关联引用与回收（2026-12-02，L2）

- **证据与根因**：独立监督确认flows的4096上限和60秒淘汰未作用于assocs，assocs只有get/insert；alias/guard逐目标键可跨多个空闲窗口累积，关闭的tx条目也保留。普通无alias/guard按出口共享，不把它误称为逐目标泄漏。先用真实SOCKS+测试raw pipe及虚拟时钟确认flow消失后关联仍存活，再实现。
- **所有者与规则**：每个flow同处保存LiveConn、完整UdpAssociationKey和最后成功上行时间，不另建持久引用副本。关联条目持tx与对应回复任务AbortHandle；tx已关闭时删除；最后活跃flow引用消失后，关联也须双向空闲60秒才删除。关联独占可共享读取的最后实际双向活动时间（Arc指向同一事实；成功上行移交与完整下行交OS更新），Drop取消该任务并释放接收端推动协议退出；控制JoinSet仍作总退出兜底并回收完成句柄。共享全锥有任一活跃引用就保留，alias/guard沿用完整键，各自回收；不按单目标误关共享通道。
- **切换与上限**：（2026-12-03复审修正）flow自身也按最后一次实际双向活动（成功上行移交、完整回送给客户端）60秒淘汰，与TUN入口一致；原先只按上行淘汰时，仅下行的flow会被移出连接列表而关联仍在回包，出口守护复核和API都关不掉它。
  更早版本：旧实现仍会转发持续下行；新增下行实链路红例后，关联独立记录成功移交上行队列/完整交给OS回送的时间，保持活跃下行，仅双向都无活动才回收，不加新计时器。
  最后flow显式关闭时立即退休，不被近期下行续活；共享仍有其他活跃flow引用则保留；250ms轮清理及达到容量时先清旧flow/routes/关联。
  关联map最多4096项，达到上限仅拒绝新key，现有共享key可复用，不驱逐活跃关联。
  新pipe打开/首批发送失败只释放局部资源，不登记空flow/关联/回复任务；成功后原子提交flow引用与时间、spawn回复并入表，替换旧条目亦取消旧接收任务；已有通道批内部分包已成功发送时即更新活动，即使后续包失败。
  任务abort后的OS资源释放需调度，不承诺同步瞬时释放；已发送数据不能撤回。
- **验证**：真实SOCKS上行+暂停/推进/恢复当前线程Tokio时钟，覆盖两个alias依次空闲分别回收、两全锥目标仅一个空闲保持共享/最后引用且双向空闲才回收、持续下行跨过上行记录期限、近期活动后显式关闭及冻结入口/周期路径、失效tx可重建、失败不占条目、容量边界仅拒新key。保留原正常回包/fake别名/guard身份/关闭链路回归、完整Rust与Clippy及新正式bin协议矩阵。先复核生命周期再更新网络指纹；不将该资源策略说成历史首包丢失根因。

### SS/SS2022/SSR UDP满队列关闭传播（2026-12-02，L2）

- **证据与根因**：独立监督用已构建正式库与纯内存pipe填满256槽，SS2022再发一个业务包并关闭客户端，50ms后上游仍保留发送者，释放槽后第257包才移交；原顶层select的closed分支不能取消已进入分支的send.await。SS普通AEAD/旧流加密与SSR相同结构，一并修复。该证据不解释新鲜空队列握手超时，不替历史Snell/TUIC失败结案。
- **规则与归属**：每个协议UDP worker拥有其上下游pipe；客户端返回通道关闭后，外层select撤销整个run future，包括入队等待，释放网络pipe。run内部继续独占编解码、会话/nonce/replay状态，不新建策略/许可副本。已经移交transport/OS的数据不能撤回；这里保证仍在队列外等待的旧包被取消。回包发送在客户端rx关闭时Tokio本已返回Err，不夸大为另一个已证明泄漏。
- **SOCKS归属闭包**：TCP控制关闭时仅drop上传tx还不足够；独立回复任务持rx会阻止协议外层closed就绪。回复任务归当前关联的JoinSet，控制结束/relay_loop撤销即abort并释放rx，250ms清理轮回收已完成句柄。真实SOCKS控制连接+测试单次raw UDP pipe，在守护/能力路径之后注入满队列SS2022；确认业务包已被worker消费才关TCP，服务返回后限时等待下游完全释放，且旧包不移交。正常回包/来源隔离沿用已有回归。测试注入口仅cfg(test)，不改正式路径。
- **状态与验证**：正常队列维持原编解码和收发；上游满队列并确认worker已取走业务包后，分别关闭整个app或仅rx（保留tx），不释放队列也须及时退出，排空后只能见原256个占位包；三类协议都先红后绿。正常/损坏认证/回放沿用单测与独立矩阵；关闭无需等待5/10秒超时，不增加重试、不改负载或阈值。外层关闭监听覆盖两分支所有await，run结束时一起释放。网络审查登记先复核3个worker归属与取消，再更新指纹。

### UDP互通源站回送证据（2026-12-02，L2测试设施）

- **证据与边界**：独立监督确认原UDP夹具在sendto之前记echo，发送异常只发生在线程且未传播；历史echo只证明收到，不能证明成功回送。尚无证据将历史首包超时归因此缺口，保留原FAIL。
- **归属与规则**：UDP测试源站独占接收/回送证据和线程错误；每次收包分别记录echo_received、成功完整回送后echo_sent（字节数）、失败echo_failed。错误传回主用例，不允许子线程退出后用例仍PASS；主线程证据写入同样归类设施错误，并发关联收集全部future结果，任一设施错误必须标明且保留其他异常；固定用例/轮次/nonce，避免迟到证据归到下一项。正文只保留既有随机nonce前缀，不增加用户数据。
- **状态与验证**：正常回送精确原包；创建/bind/超时设置/线程启动失败、ENOBUFS/其他OSError、短写、证据写入失败均显式设施FAIL并关闭控制/UDP资源；仅正常接收超时继续等，关闭时先停止/join再关socket。原5秒业务阈值、32/1024/4096负载及不重试规则保持。先以注入发送异常/短写证明旧夹具不能正确失败，再做真实回环及协议短验证；不改变生产内核或宿主网络。

### Hysteria v1 旧QUIC大包兼容（2026-12-02，L2）

- **根因证据**：前轮固定官方v1.3.5的quic-go只按对端广告DATAGRAM上限拒绝大包，不按实际路径MTU拒绝；Quinn把广告上限与接收队列容量绑定，导致上游把4096字节帧排入无法发出的队头。不能把整个接收队列缩成1100字节来诱导分片，否则连续多片会因队列溢出丢失。
- **设计与归属**：以Cargo.lock固定的quinn-proto 0.11.19原始crate做最小vendor补丁，仅增加独立的DATAGRAM广告帧上限选项；未设置时保持原语义，设置时广告取独立上限、接收队列与既有65535上限的最小值，None接收队列仍关闭DATAGRAM。
  实际有界接收队列及其开销核算不变；启用独立上限时按帧实际编码长度校验，超限以PROTOCOL_VIOLATION断开，默认未设置维持上游语义。
  只有H1的transport配置广告1100字节（给最小1200 QUIC包及头部留余量），其他QUIC协议维持默认。
  帧长度包含type和可选LEN，不能用SIZE_BOUND估计误拒边界；不新增业务出口许可或伪造上游发送确认。
- **状态与验证**：默认配置/关闭接收保持旧参数；独立小帧上限下连续多帧在消费前全部保留；队列更小时广告随之缩小。H1原大包红例保持，再验证官方plain/obfs的4096后小包、多关联和并发；现有分片重组乱序/并发/过期边界、H1 peer及其他QUIC回归通过后才接收。原始crate来源、摘要、补丁与验证写在vendor/quinn-proto/SLUICE-PATCH.md，不改注册表缓存或上游参考源码。
- **限制**：juicity官方参考自身2048截断是另一问题，不靠此补丁或缩测试包结案；Linux、NE、公网出口仍需各自环境证据。

### 历史偶发互通的阶段证据（2026-12-02，L2）

- **缺口**：Snell v3 TLS混淆的历史失败发生在四并发、TLS源站当时静默丢弃握手异常；SS2022→TUIC的8秒错误只剩deadline，无法区分QUIC握手、认证或开流。复跑通过不证明根因已修。
- **实现规则与归属**：互通夹具记录TLS接受/握手成功/失败的单调时间、回环peer、开始时的case与请求阶段，不记录负载或密钥；上下文在处理线程开始时固定，迟到失败不能被后续case改写；它是观察标签，不是请求的强关联，仍需按peer与时间交叉核对。TLS与TUIC原时限、负载、正负控及取消/资源归属不变。TUIC仅在原错误链上附加三个阶段的上下文，不增加重试、放宽时限或联网工作。
- **验证**：真实坏TLS握手后切换case并保留原case失败证据，正常后续请求仍通；既有20ms无应答TUIC仍及时失败且标为QUIC握手阶段。完整矩阵保留所有旧、新结果，诊断增强不记成偶发问题已修复。
- **分段结果**：每项明确sequential_tcp/parallel_tcp/udp阶段，tcp_parallel独立记录，不能从tcp=PASS、udp=NOT_RUN误判已到UDP；case-rounds在同一core/reference上重复用例并保留每次结果，用于短故障复现，不重试抹除失败。
- **返回链定位**：完整矩阵的VLESS/Trojan gRPC等UDP首包已有源站echo而无clientreply；相同四类32次短重复全部通过，现有生命周期阅读尚无可确认缺陷。追加debug边界证据：gRPC响应/body块/完整gun消息计数以单调流编号关联，SOCKS消费回包及send_to结果只记目标、客户端、大小/错误，不记录正文、凭据或证书；不改变时限、队列、重试和任务归属。三gRPC工作仍由返回流的StreamTasks持有，SOCKS接收仍沿原关联通道生命周期。复核闭包生命周期后更新调用登记；这些诊断不是丢包问题已修。

### WireGuard参考身份隔离（2026-12-02，L2测试设施）

- **机制证据**：独立矩阵wireguard-go与wireguard-go-ipv6原用同一客户端密钥、服务器和端口，却在Sluice建两个不同节点实例；各自缓存会话与keepalive。同一WireGuard服务器peer只认一个endpoint，IPv6别名的旧direct会话可把已切到SOCKS前缀的同身份peer抢回。单独relay短测通过不能覆盖前面IPv6节点已建立且经过keepalive周期的矩阵时序。
- **归属与规则**：仅测试设施为两个独立节点生成独立client/server密钥与两个wireguard-go进程/监听；两节点都保留双栈local-address与各自真实IPv4/IPv6源站，四并发/UDP4096及认证均不放宽。生产WireGuard的同节点current()切换仍按原语义停止旧path，不添加跨用户配置的身份副本或擅自改真实网络。
- **验证状态**：测试先断言独立key/server身份（旧实现失败），绿后完整矩阵和direct-v6→relay→等待keepalive→并发短测；原始两轮失败保留。若隔离后仍失败则继续排查，不凭候选根因宣称修复。

## 权限、数据与服务端

### 受保护的日志库（2026-12-05，L3）

- **起因与证据**：用户 12-05 回退 2.1.9 后取日志，`~/Library/Logs/Sluice` 与 root 所有的 `/Library/Logs/Sluice` 都在 01:29:58 被整个删除后重建（两个目录的创建时间相同），只剩 40 分钟；删除者未查明，能删后者说明它有管理员权限。即便不被删，原上限按当天写入速度（约 2.3 MB/小时）也只够 Helper 约 9 小时、用户目录约 1 天。用户要求：至少保存 2–3 天，放在别人删不掉、只有 Sluice 自己删的地方。
- **规则（必须始终成立）**：①受保护的日志只由 Helper（root）写和删；②目录和当前文件为只可追加（`SF_APPEND`，`chflags sappnd`），归档为不可变（`SF_IMMUTABLE`，`chflags schg`），只有 root 能设和清：能新建和追加，不能删除、清空、改名，普通用户、清理工具、访达和不先清标记的 `sudo rm -rf` 都删不掉；Helper 删除时先撤下该文件与目录的标记，删完立即放回（`RotatingCoreLog.remove` 是唯一删除入口）。
  `SF_NOUNLINK`（`sunlnk`）macOS 并不执行：虚拟机实测带它的文件被 `sudo rm -rf` 直接删除，所以不用；③保留按时间：72 小时内的从不删除，超过 7 天的删除；7 天内总量超过 1 GB 时从最旧的删起，但仍不越过 72 小时；④当前文件到 10 MB 切出，压成 gzip 归档 `core-<UTC 时间>.log.gz`（`zcat` 可读），保留期判断只看归档名里的切出时间；⑤唯一的保留规则在 `LogVaultPolicy`（Helper），用户目录下的 `sluice.log` 只是工作副本，不承担保留。
- **来源**：Helper 启动的内核（增强模式）由 Helper 直接接管输出（原有）；应用启动的内核（系统代理模式）和应用的事件日志由应用经 XPC `appendLog` 交给 Helper，写入各自的流（`core`、`events`）。没有安装 Helper 时只能留在用户目录，诊断信息如实标明“日志未受保护”。系统扩展（NE）路径不经 Helper，本轮不覆盖。
- **做不到的**：持有管理员权限、且专门先用 root 清掉这些标记的人仍能删除；SIP 只保护苹果的目录，第三方无法使用。不把这写成“无法删除”。
- **诊断包**：从受保护目录取当前文件和最近 72 小时的归档，解压后经同一脱敏再放入。
- **验证**：Helper 单元测试 14 项覆盖切出、gzip 可由系统工具还原、标记种类与只在删除前后撤下、外来归档补标记、三档保留边界、被删目录重建（标记操作可注入，测试进程不是 root）；`scripts/vm/run-t86.sh --test logvault` 在测试虚拟机以 root 实测 25 项通过（12-05）：`rm -rf`、`sudo rm -rf`、`sudo mv` 与 root 清空当前文件都被拒绝，8 天的归档被删、48 小时的保留，旧版 `core.previous.log` 转为归档，Helper 启动的内核写入日志库。
  没验证：真实安装的应用经 XPC 转交（只有单元测试与 `client log`）、长时间运行下的实际保留天数。

### 历史审查、参考程序平台与闲置数据保留期（2026-12-02，L2）

- **范围**：本轮按实际阅读复核服务端访问统计/守护/后台与发布、脚本 HTTP/MITM 边界，并补齐可获取的本机参考程序；不把该批次代表全部历史积压清零。前轮未提交修改保持，无打包、提交/推送、部署或宿主机网络操作。
- **取证与规则**：访问标识/密钥、守护上报/使用数据原仅在新上报时过期，闲置时超过承诺保留期。清理由现有账户服务 sweeper 调用各数据所有者，不增加计时器；过期访问标识删除、聚合保留 400 天，守护明细 30 天；窗口内数据、预设与授权数据不动。入口写入与周期维护共用同一保留规则；无新访问/上报的内存数据库回归先复现再修复。
- **互通**：参考下载扩展为明确的平台资产映射，未知平台拒绝；固定原版本、优先核对上游发布 digest，未提供时单独标注官方 HTTPS 来源及仅本地摘要。工具只放任务隔离目录，源码构建固定 revision/lockfile，不安装系统服务。所有测试监听和目标保持回环（用户态私有隧道地址仅存在测试栈），不得创建宿主 TUN/路由/pf 或使用实际账号；缺失/失败不能计为通过。最终记录测试内核摘要及每参考来源版本。

| 输入或切换 | 所有者行为 | 验证 |
| --- | --- | --- |
| 同日访问 / 新守护上报 | 写事务共用保留规则，窗口内数据保留 | 原写入回归与当前日密钥断言 |
| 跨日 / 30 天后无新上报 | 现有服务 sweeper 调 visits/guard 删除过期数据 | 无新请求的内存数据库红绿回归 |
| 400 天聚合到期 | visits 删除旧聚合，标识到期不提前删除统计 | 保留聚合及最终到期断言 |
| 停机 / 重启 / 清理失败 | 停机不承诺实时删除；启动即维护，失败告警并沿原周期重试 | 原 spawn_sweeper 生命周期审查，不新增定时器 |
| 参考下载截断 / 上游摘要不符 / 平台无资产 | 不发布未校验的新程序；记录失败/缺失，重试保留旧证据 | 摘要不符不覆盖回归、真实下载日志与平台映射回归 |
| 负向请求失败 / 原版 SSR 库加载失败 | 先验证同路径正向请求；SSR 显式选用平台共享库，不改上游协议源码 | 控制失败不得 PASS、Python 子进程加载与实际互通 |

### 网关入站正文接收时限（2026-12-02，L2）

- **证据与归属**：gateway::proxy 的正文大小上限在 reqwest 上游请求之前，后者的 10 秒时限不覆盖客户端慢速上传。接收决定仍只在 gateway，不给账户服务、Caddy 或后台另造一份判断。先用无 socket 的 Router.oneshot/待定正文与虚拟时钟复现。
- **规则与状态**：JSON 和报告正文共用 30 秒总接收期限（持续小块到达也不延长），原大小上限不变；接收超时返回 408/request_timeout，超限仍 413，正常接收后仍走原鉴权与上游时限。限流先于正文，静态下载不受影响。超时或取消释放正文，不启动上游请求，不新增任务或计时循环。

| 正文状态 | 网关结果 | 验证 |
| --- | --- | --- |
| 空 / 正常且未超限 | 沿原请求链转发 | 原端到端网关回归 |
| 永不完成 / 每几秒发送小块 | 总期限后 408，无上游 | 暂停时钟、pending/channel 夹具，验证接收端释放 |
| 超过原限额 | 413，仍早于总期限 | 原 JSON/报告限额回归 |
| 静态站点与下载 | 原处理路径 | 原站点/发布回归 |

### 用量归属、账号扩展停止与 H2 严格校验（2026-12-02，L2）

- **规则与归属**：TokenLogScanner/TokenLedger 保存首次计入的归属，日志仍在、移动、重启均不按新登录重写；当前登录不能证明过去五分钟的写入身份，新记录仅采信 Claude 桌面时间线或 Codex 日志 workspace，未知保持未知。旧归属保留，但 Codex 展示不可用不同 workspace 的旧邮箱盖过日志事实。账本按原始用量行摘要和出现次序保存事件及归属（Codex 身份不依赖派生增量）；旧聚合槽作为历史层保留，只以计数精确吻合的前缀确认已覆盖行，不猜测桶内多账号，未吻合旧桶暂缓无法判定的新行以避免重记。
- **状态表**：新事件→按事件时证据归属并保存；已计事件→沿用（含未知）；旧槽精确对应→登记覆盖；旧桶无法对应→保留原统计且该桶模糊行不重记；新账本截短仍保留已计事件，原始行重新出现不重记；无日志→沿用账本。只读临时日志测试覆盖重启、切账号、追加、删除/移动、未知与 workspace 冲突，不接触真实账号。
- **生命周期**：ClaudeDesktopRestore 持有其全部任务与运行代次，stop 取消并使旧代失效；等待、读日志、移动、重开前核对取消。下层 Session 的异步等待也传播取消，文件移动开始后同步事务完成以免半移，取消后不得开始下一步。旧任务清理不得覆盖新代的标志/暂停状态；测试注入操作与挂起点，不运行 Claude 或真实目录。
- **校验**：config 是原生参数唯一解释者，h2 与其他传输布尔键同样严格；YAML h2-opts 纳入已有 NESTED/mihomo 清单，容器/host/path 类型错误拒绝、未知子键按现有报告语义处理。先失败夹具，再修复，正常默认值与往返保持。
- **验证**：独立子代理只读监督设计、实现与证据；聚焦及相关全量 Rust/Swift、调用指纹门禁、Clippy，文档同步。无打包、提交/推送、部署及宿主机网络操作。

### 迁移故障、并发验证与实验室部署预检（2026-12-01，L2/L3）

- **目标与归属**：补历史代码的实际语义审查、旧配置/节点库迁移与失败回滚测试、并发故障以及独立协议互通和性能证据。迁移仍由 ProfileStore/ProfileBundle/NodeLibrary 各自所有者执行，不新增第二份配置解释。独立质量监督审查实现代理与主代理的证据和改动，发现必须复现后修复，不以扫描索引或 mock 代替行为验收。
- **迁移状态表**：旧版首次/重复迁移、节点身份改名、部分选择/空选择、原文件损坏或目标冲突、写入前后中断、恢复失败与重试；成功保持引用与身份，失败保留可恢复原文件和备份，不覆盖未知用户改动。临时目录注入故障，禁止使用真实账号/配置。
- **并发与副本**：只在已存在的串行提交/代次所有者补缺口；测试覆盖同时请求、旧响应、取消与失败后再试，不为了测试另造生产状态机。需要实际服务端的协议互通仅用数字回环监听和独立临时目录，不启动系统代理/Helper，不修改基准以掩盖回退。
- **实验室部署**：默认只生成专用拓扑的依赖/标记/安装计划，显式执行必须确认管理通道和数据口分离；未知配置拒绝写入，失败保留归属与回滚步骤。预期为隔离 Linux/macOS 双 guest，实际条件须预检；不自动桥接本机物理网卡，不对任意服务器安装。缺少拓扑时报告未执行。
- **性能与长跑**：沿用同机基准，先记录源码/二进制身份；短时回环 soak 和长时运行结果分别记。24/72 小时必须真实消耗相应时间，不能以短测替代；后台任务不因交付而无人管理。客观阻塞与实际未完成的开发分开列出。
- **迁移取证补充**：duplicate 的复制失败清理可能删除操作前已存在的孤立 sidecar；delete 逐个删除失败不撤回前一步。ProfileBundle 的异步检查后须复核原集合与字节，不能覆盖等待期间外部改动；恢复失败不能吞掉并声称已放回。复用 ProfileFileEdits 的准备/复核/撤回，备份名唯一，包清单严格核对重复/大小写冲突与配置集合；先写冲突与逐步故障测试。
- **部署预检细化**：新增 preflight 默认仅输出依赖/marker/安装计划和可审阅 bootstrap；显式 apply 只做两端只读 SSH 预检。Linux 核对 marker、私有 ledger、数据口/上联网口与管理路由分离、转发与工具、端口/qdisc；Mac 核对 marker、内核与父目录归属/hash、服务与接口、独立管理和 fixture 路由、IPv6 自动及无已有 Sluice/端口占用。工具不自动创建网桥、地址、默认路由或安装依赖，拓扑配置仍由专用环境明确完成。
- **pf 接口证据**：独立监督指出 `set skip on` 不在规则列表里；隔离 VM 的 `pfctl -v -s Interfaces` 实测为 `en0 (skip)`。Helper 统一检查该实际输出，除 lo0 外任意 skip 都报告 degraded，查询失败/格式未知报告 unknown；不擅自撤销其他程序的全局 skip 设置，保持保护意图并继续检查。原规则/表/父调用验证仍必须通过。单测覆盖正常、skip、截断与未知格式，VM 验证加 skip 不误报及撤销后恢复。
- **验证设施取证**：worker deadline 自 Process.run 返回计时，冷启动不保证脚本已执行第一行；测试保留 1 秒/4 秒阈值，trap 后 ready 才证明实际忽略 TERM，未 ready 的启动最多补三次且每次仍检查超时和已知 PID 回收，至少一次必须 ready。
  互通共用的 TLS 监听原在 accept 线程握手，未完成握手会阻塞其他协议；改为连接各自线程握手并限时，失败连接关闭，补真实回环握手阻塞回归。
  TLS 1.3 是互通测试前置条件，缺少时拒绝运行，不能将环境失败记为协议失败；SSH 原写死 root，现按实际 UID 查询；不信任 USER 环境变量。
- **WebSocket 发送提交（L2）**：独立互通出现一次 SOCKS→VMess WS TLS 链路读超时，单独重跑未复现，不能直接归因。静态审查发现 frame_stream 仅 write_all 数据/控制帧而不 flush，底层允许先缓冲；应用又等回应时会互相等待。发送仍由同一帧 writer 持有，完整帧写入后在同一锁中 flush，失败退出任务，关闭沿用 shutdown；不另造计时器或改超时。用 BufStream 包裹内存双工、短数据与 Ping/Pong 先复现缓冲不提交再修复；完整回归/性能/独立互通重新验证，不把此确定缺陷与单次未复现超时混为同一证据。

### 授权流水与本地通信边界

- `server/src/entitlement.rs`：只追加 baseline、purchase、admin、extension、refund；`licenses` 是事务内重放的投影。退款跳过相应购买，保留其余购买的原 plan/mode/付款时间；管理员绝对授权编辑在其流水位置生效，批量延长是相对操作。旧快照只有前后链与当前权益一致时才转成可退款流水；无法证明的保持当前授权并标 `manual_review`，后台隐藏自动退款操作。原有 `prev_*` 仅供历史详情，不再用于退款恢复。
- `MenuBridgeProtocol.swift`、`MenuPeerIdentity.swift`、`SluiceMenuIPC`：请求/回复都按内核 audit trailer 取 PID，经 `proc_pidpath` 与 audit-token 绑定的 SecCode 校验同一外层 Sluice 包；带 Team ID 的构建还要求同团队且签名有效。重连需要通过校验的 ping 回复，不能仅凭端口名字隐藏回退图标。共用常用 run-loop 模式保持菜单展开时刷新；单消息最多 2 MiB，发送/回复有超时。
- 特权 DNS journal/锁不接受链接、非当前有效用户所有、可由组/他人写入或非普通文件，备份最多 1 MiB；内核完整写入后不覆盖发布。Helper 暂存上限 512 MiB，复制过程中尺寸变化则拒绝。`tunnel_ffi` 到工作线程退出前保持 stopping，并发 stop 等待且不误停下一代。

### 内核降权：拆分与权限边界

**现状**：Helper 以 root 运行整个 `sluice run`，协议解析、订阅与模块下载、MITM、规则全在 root 下。
真正需要 root 的只有：创建 utun（`tun::create`）与 `ifconfig`；增删路由（`sysnet` 里的 `route`）；改系统 DNS（`scutil`/`networksetup` 与 DNS journal）；网关模式的 `sysctl` IP 转发和在局域网地址上监听 53 端口；看到其他用户进程的套接字（`process::sees_all_processes`，进程规则和守护的 `sweep`）。
断网保护（pf）已经在 Helper 里。

**目标**：把内核拆成两个进程，都由 Helper 启动。
- `sluice netops`（root）：只含上面这些操作，经 socketpair 接收**白名单命令**并逐条校验：路由只能指向它自己建的 utun，或者是物理网卡上带 `-ifscope` 的默认路由；DNS 只能设为 fake-IP 段里的地址或恢复 journal；IP 转发只在配置开了网关模式时开；套接字清单只返回五元组和 pid/路径。它持有系统状态，内核崩溃时由它恢复路由和 DNS（比现在更稳：恢复不依赖崩溃的那个进程）。
- `sluice run`（配置所属用户）：其余一切。utun 的文件描述符、53 端口的监听套接字和内核自己出站用的 TCP/UDP 套接字由 netops 创建后经 `SCM_RIGHTS` 传过来。
- 复用 Rust 现有代码：`sysnet` 的命令改经一个 `Privileged` 接口调用，root 时直接执行（今天的行为），降权时发给 netops。Swift Helper 基本不变，只是启动这一对进程。

**分阶段**（每步都能单独发布，行为不变的先做）：
1. ✅ `src/privileged.rs`：`sysnet::sh` 把改动系统的命令（`privileged::is_change`：`route add|delete|change`、`ifconfig <utun> …`、`networksetup -set…`、`sysctl -w`）交给 `privileged::exec`，读取照旧在本进程（`sysnet::run_local`）。没有连接 netops 时直接执行，行为不变。
2. ✅ `sluice netops --fd <n>`（`privileged::serve`，长度前缀 JSON）逐条按 `privileged::check` 白名单校验后执行：路由只能指向它自己建的 utun 或带 `-ifscope` 的接口，不改未限定网卡的默认路由，必须 `-n`；`ifconfig` 只能给自己的 utun 加 IPv6 地址；DNS 只能设为地址或 `Empty`；`sysctl` 只能改两个转发键。
  `sluice run --privileged-fd <n> <配置>` 连接后全部特权操作走 netops。
  用真实二进制验证过拒绝路径（`/bin/sh`、未限定默认路由被拒，非 root 建 utun 失败），未在 root 下端到端跑过。
3. ✅ 文件描述符传递（`SCM_RIGHTS`）：`OpenUtun` 由 netops 建好并配置 utun 后把描述符交给内核（`tun::create` 用 `raw_fd`），netops 自己也保留一份；`BindUdp` 只给 53 端口（网关模式 DNS）。
4. ✅（2026-11-28，单元测试通过，未上真机）接入 Helper：
   - **启动**：Helper（协议 9）运行 `run --as-owner <配置>`。
  `privileged::prepare` 在 `main` 一开始、任何线程之前判断：配置属于普通用户时本进程成为 netops（root），以 `run --netops-child <uid> <配置>` 启动内核本体（不能 fork 后直接继续：CoreFoundation 在 fork 后不能用，所以重新 exec）。
  暂存的内核是 root 的 0500，用户执行不了，所以子进程先以 root 起来，第一件事 `become_user`：`initgroups` 保留用户的组，有效组设为 `CORE_GID`（1397506885，系统里没有这个组），再 `setuid`，确认 `setuid(0)` 失败；设好 `HOME`/`USER`/`LOGNAME`。
  描述符 3 是通道，4 是只有 netops 持有写端的管道（netops 被 SIGKILL 时内核读到 EOF 立即退出）。
  netops 转发 SIGINT/SIGTERM/SIGHUP 给内核，等通道关闭后收尸，退出码与内核一致。
  配置属于 root、或旧 Helper 不带 `--as-owner` 时照旧整个以 root 运行。
   - **DNS 恢复记录**：`/var/tmp/sluice-dns-backup` 必须属于 root（Helper 的恢复只信 root 的文件，放宽就能被普通用户伪造）。降权内核经 `sysnet::journal` → `JournalOp`（`Lock`/`Read`/`Write`/`Clear`）让 netops 读写，netops 持锁到退出，写入前检查每行都是服务名加地址。
   - **崩溃恢复**：netops 的 `Ledger` 记下内核加过、还没删的路由（按协议族、`-ifscope`、目标）和改过的转发开关（第一次改之前的值）。通道关闭后 `Ledger::undo` 依次恢复 DNS（按恢复记录）、转发、路由，最后才关 utun。以前 root 内核崩溃时带 `-ifscope` 的默认路由和例外路由会留下，现在由 netops 删除。
   - **只有 root 能读的**：其他进程的套接字、路径（`process::Query`，`process::sys` 在连着 netops 时经它读，失败时退回只读本用户）和 raw ICMP 套接字（`Op::RawIcmp`，非 Echo 的直连 ICMP 查询用）也经 netops，所以降权后进程识别、守护的 `sweep` 和 ICMP 行为不变。
   - **出站套接字**（2026-11-28 在虚拟机里查明）：开着隧道时，macOS 的“本地网络”隐私拒绝普通用户进程自己建的套接字主动连接局域网地址（`EHOSTUNREACH`），并把它记在 SluiceHelper 名下，守护进程无法弹出授权；判定按建立套接字时的身份，root 建的套接字交给用户进程使用不受限。
  实验用 LaunchDaemon 下的小程序，开着隧道：501 自己建的套接字发往 192.168.64.1 失败；root 建好再降为 501，或传给 501 进程，都成功；`responsibility_spawnattrs_setdisclaim` 无效；不开隧道全部成功；发往外网、监听接入、回包给来访的局域网客户端都不受影响。
  所以内核的出站套接字一律由 netops 建（`privileged::egress_socket`、`serve_sockets`），走描述符 5 的单独通道和线程，不被路由命令、进程查询拖住；netops 只建空的 TCP/UDP 套接字，不接受地址或选项，绑网卡和连接由内核做。
  `util::egress_socket` 是唯一的建立处（`connect_tcp_addresses`、`udp_socket_std`）。
  不按“哪些地址算局域网”分流：苹果没有公开判定规则，猜错就会悄悄失败。
  监听套接字仍由内核建。
  新增出站连接必须经 `util::egress_socket`（或其上的 `connect_tcp`/`udp_socket`），不要直接 `TcpSocket::new`/`UdpSocket::bind`。
   - **断网保护**：pf 规则拦 uid ≥ 501，降权内核自己连代理服务器也会被拦，所以按组放行：`TunnelOwner.core(launched:)` 读出 netops 子进程的有效组，等于 `SluiceHelperInfo.coreGroup` 且系统里没有这个组才在规则里加 `pass … group <gid>`；utun 要 netops 和内核本体持有同一块才放行。
   - **其他**：`/v1/status` 的 `pid` 改报 `privileged::launcher_pid()`（netops 的 PID），应用接管 Helper 内核时比对的 PID 仍一致；`start_tun` 在连着 netops 时不再要求 root；`capability` 的 `privileges` 自然报 `user`。
5. 未做：真机验证（测试矩阵 T-86 与 S 系列）：两个进程的账户与组、增强模式、换网、休眠、网关模式、断网保护放行与拦截、kill -9 内核本体与 netops 后的恢复、旧 Helper 搭配新内核。

**风险**：NE 后端不受影响（扩展本来就不是 root）。
旧 Helper 搭配新内核时回退为 root 运行（`capability` 报 `root`，诊断里看得到）。
没有真机跑过的地方：`initgroups` 在 Helper 的 launchd 环境里是否成功、pf 的 `group` 是否按套接字的有效组匹配、netops 的恢复是否在 Helper 10 秒的 SIGKILL 期限内完成（内核自己有 8 秒退出期限，netops 恢复只在内核没恢复时才做）。
旧版 root 内核写进用户目录的缓存和配置按原有逻辑已归该用户所有（`resource_cache`、`reload` 的 `fchown`），降权内核应能照常读写，但没有在真机上逐一核对。

## 工程与验证

### 侧栏底层改用系统 List 的实验（2026-12-05，L2 实验，不改正式代码）

回答 `design-system.md` 3.1 的风险：底层改成 `List(selection:)` + `.listStyle(.sidebar)` 后，第 7 节的侧栏样子（`2f16c95`：竖条加浮起底的选中、14 中等、行高 32、组标题、顶部配置块、底部固定的接管组和设置）能不能留住。程序在 `experiments/sidebar-list/`（独立 Swift 包，假页面，不碰网络和内核；用法见目录 README），截图在 `screenshots/`，对比图在 `compare/`。环境：macOS 27.2.1，Xcode 27.2，SDK 27.2。

**试了什么**（每个接口都在本机 SDK 找到声明）

| 做法 | 写法 |
| --- | --- |
| 1 纯系统（基准） | `Label` 行，系统选中 |
| 2a 自绘，不动系统底 | 行内容照现在的 `SidebarRow`，`.background` 画 `SidebarSelection`；`listRowInsets`、`defaultMinListRowHeight = 0`、`scrollContentBackground(.hidden)` |
| 2b 公开接口压系统底 | 2a 加 `.tint(.clear)`；`listItemTint` 只有 `fixed` / `preferred` / `monochrome` 三种颜色，没有“不画” |
| 2c 关底层表格高亮 | 2a 加一个 `NSViewRepresentable`，在窗口视图树里找到侧栏背后的表格，设 `selectionHighlightStyle = .none`（AppKit 公开属性，`NSTableView.h`；但“侧栏背后是哪张表”靠 SwiftUI 的内部结构） |
| 底部固定区 | `safeAreaInset(edge:)`、`safeAreaBar(edge:)`（26 起）、`VStack` 包住列表（现在的写法） |

SwiftUI 在 macOS 27.2 上用 `SwiftUIOutlineListView`（`NSOutlineView` 子类）实现侧栏列表，`style` 为源列表，`selectionHighlightStyle` 初始是 1（源列表高亮）。SwiftUI 公开接口里没有关掉选中底的写法（`selectionDisabled` 是不让选，不是不画）。

**结果**（“真实窗口”指用真实键盘鼠标在前台窗口里操作；“自测”指程序内合成按键事件经 `NSApp.sendEvent` 分发，并截窗口图）

| 项 | 1 纯系统 | 2a / 2b | 2c |
| --- | --- | --- | --- |
| 选中样子与 `2f16c95` 一致 | 否（系统灰底、蓝色图标） | 否：系统灰底叠在自绘底外面，`.tint(.clear)` 不起作用 | 是，浅深色都与快照一致（`compare/variants-*.png`）；剩组间距多约 5 pt（系统组标题自带的上边距） |
| 上下方向键 | 真实窗口通过，跳过组标题 | 自测通过 | 真实窗口通过 |
| Tab / Shift-Tab | 自测：`nextValidKeyView` 是详情区文本框 | 同左 | 真实窗口通过：Tab 进文本框，Shift-Tab 回列表，方向键继续可用 |
| ⌘ 数字 | 自测通过 | 自测通过 | 真实窗口 ⌘5 通过 |
| 折叠与展开 | 悬停出现箭头，点击有系统动画 | 同 | 真实窗口通过 |
| 从菜单跳进折叠组 | 见下“跳转的坑” | 同 | 修后真实窗口通过：展开、滚到、选中，之后方向键从这一行继续 |
| 窗口失焦 | 系统把选中底变灰、文字和图标变淡 | — | 自绘选中不变（`compare/inactive.png`）；读 `appearsActive` 让竖条变灰，用户 12-05 选定变灰 |
| VoiceOver 行名与选中 | Accessibility Inspector：单元格 `Selected = true` | 同 | 同；行内图标会被读成符号名（“Three Filled Connected Points…”），给图标加 `accessibilityHidden` 后读作“活动” |
| 最窄 176 / 最宽 252 | 列表正常；底部开关的名字截成“系…” | 同 | 同（`compare/width.png`）；截断与列表无关，是现在 176 的最小宽度放不下“名字 + 迷你开关” |
| 浅色 / 深色 | 通过 | 通过 | 通过 |
| 减少透明度、增强对比度 | 未验证（要改本机系统设置） | 未验证 | 未验证 |

**跳转的坑**：用代码选中一个不在当前滚动范围里的行（例如从菜单或 ⌘K 跳进刚展开的“高级”组，或窗口矮时选最后几页），绑定值变了，底层表格却没有选中行（`selectedRow = -1`），之后按方向键从第一行开始。四种做法都一样，和“先展开再选”的时机无关（同步、下一轮、等 0.35 秒、关动画都试过）；只取决于那一行有没有出现在可见范围内。在 `ScrollViewReader` 里随选中 `scrollTo` 这一行后，所有组合都正确（`selectedRow = 14`）。

**底部固定区**（`compare/fixed-bottom.png`）：`safeAreaInset` 的固定区没有背景，列表内容从配置块和接管组底下透出来，文字叠在一起；`safeAreaBar` 有系统滚动边缘，但会在配置块下加一条分隔线、内容滚过时模糊，样子变了；`VStack`（现在的写法）样子不变，列表在固定区上沿直接截断，和现在一样。

**推荐**：2c + `VStack` 固定区 + 选中时 `scrollTo` + 行内图标 `accessibilityHidden`。理由：它是唯一能原样保留第 7 节样子的做法，同时拿到系统的方向键导航、Tab 焦点顺序、折叠动画和辅助功能里的行与选中状态；改动只是一个属性，找不到表格时自动退回 2a，不会崩。不推荐 3.1 原来的后备方案（自己用 `NSOutlineView` 加 `NSTableRowView.drawSelection`）：要重写分组、折叠、拖宽和辅助功能，而这些 2c 已经从系统拿到。

**风险与退出条件**

- 2c 依赖“侧栏 `List` 背后是一张 `NSTableView`”。SwiftUI 换实现时会找不到表，样子退回 2a（系统底叠在自绘底外）。实现时加一项测试：主窗口侧栏能找到这张表且高亮为 `.none`，找不到即失败；每次升级 Xcode 或系统大版本跑一次。退出条件：SwiftUI 提供不画列表选中底的公开接口（例如列表选中样式），或用户改为接受系统选中底。
- 自绘选中不跟随失焦，而系统侧栏失焦时会变灰；用户 12-05 定为竖条变灰、浮起底不变（上表“窗口失焦”）。
- 行高写死 32、字号写死 14（第 7 节用户保留），所以“系统设置 → 外观 → 侧栏图标大小”不会改变这几行；3.1 原文把它列为系统负责的一项，实验后不成立（由代码推断，未在系统设置里切换验证）。
- 第 6.3 节登记表要在实现时加一行：`selectionHighlightStyle = .none`，主窗口与设置窗口侧栏，理由与退出条件同上。

**没验证**：减少透明度与增强对比度（要改本机系统设置）；VoiceOver 实际朗读（只用 Accessibility Inspector 看了属性）；“侧栏图标大小”三档；设置窗口侧栏；在 Sluice 主窗口里的真实效果（实验是独立程序，颜色和配置块照抄）。

### 工程任务入口与篇幅检查（2026-12-05，L2）

- **问题与证据**：进度文档 109 行却有 25,239 字节，旧检查只数行，未拦住一行 1,620 字符的交接及并存的过期状态。
- **规则与归属**：执行规则只在 `engineering.md` 第 1 节，当前状态只在 `development.md`；不新增任务文件。任务卡必须有事项、负责人、范围、交付条件、验证、下一步。
- **状态与切换**：缺任务卡或空字段须拒绝；合格卡通过；重复当前任务拒绝；超总字节或单行字符限制拒绝；修正后通过。执行完成、等待用户与等待环境由任务卡和待办如实记录，脚本不推断语义完成。
- **副本与边界**：入口及文档地图引用工程流程；旧交接的 K1–K4 独有验证信息归入 `dev-log.md`，已定界面方向继续由 `design-system.md` 持有。无系统状态变更。
- **整体文档检查补充**：扫描所有维护文档树（跳过构建目录和上游原文），地图覆盖模块与补丁说明；核对真实章节和 Markdown 链接/锚点、唯一标题与闭合代码围栏。代码块中的命令注释不当正文；历史引用不冒充当前状态。
- **验证**：先补回归再加检查；新检查须实际拒绝旧进度文档，然后整理文档通过。测试与检查均为临时文件/只读扫描，不运行产品或网络测试。

### 菜单栏状态菜单改由系统渲染：逐行盘点（2026-12-06，L1 界面）

用户原话：“菜单栏状态菜单不要大改，主要是改成由系统渲染，其他好的地方设计出来由我排版。”结构、分组、顺序不改。

**本机 SDK 核实（macOS 27.2 SDK，部署目标 14）**：`NSMenuItem` 的 title、image、state、keyEquivalent（含 `keyEquivalentModifierMask`）、submenu、attributedTitle、toolTip、`isAlternate` 都是 AppKit 初始就有；`NSParagraphStyle.tabStops` 10.0 起（实测系统菜单的 attributedTitle 认制表位，右对齐的值能成一列）；`NSMenuItem.sectionHeader(title:)` 14.0；`NSMenuItemBadge`（`updates/newItems/alerts(count:)`、`init(string:)`）14.0；`subtitle` 14.4（头文件注明：14 上与 attributedTitle 同用时不显示，15 起显示）；`NSMenu.presentationStyle`（palette）与 `selectionMode` 14.0；`preferredImageVisibility` 27.0，头文件注明 **27 起系统通常隐藏菜单项图标**，要始终显示须设 `.visible`；`NSStatusItem.expandedInterfaceDelegate` 27.0，只给不用 `NSMenu`、自己弹窗口的状态项，对菜单不适用，也不能据此去掉辅助程序（`apple-platform-report.md` 5.4）。

**改前**：主菜单除分隔线外几乎每行都是自绘的 `MenuColumnView`：`MenuBarStatusItem.alignRightColumn` 把带快捷键的行、带子菜单的行、禁用的提示行都收进自绘行，标题、勾、快捷键（写成右列文字）、箭头、行高、选中底都由应用画；子菜单里的出站模式三项、节点选项也是。订阅、功能、切换配置三个子菜单的内容原本就是系统项。

**逐行结论**（一类：直接换系统项；二类：能换，但丢掉某种表达；三类：系统表达不了，保留自绘）：

| 行 | 内容 | 改前怎么画 | 结论 |
| --- | --- | --- | --- |
| 显示主窗口 | 标题，右列“⌘M” | 自绘 | 一类，已换。名称取新增的 `AppCommand.showMainWindow`；不带快捷键：⌘M 是系统“最小化”，且状态菜单的快捷键只在菜单开着时生效 |
| 打开面板 | ⌥⌘R | 自绘 | 一类，已换，取 `AppCommand.openPanel` |
| 出站模式 ▸ | 标题，右列蓝色“R”方块 | 自绘（`MenuModeBadge`） | 二类：标题与箭头系统能画，当前模式要用部件 A 表达；方块用强调色当徽标，6.4 不许 |
| 出站模式子菜单三项 | 图标、名称、勾，右列 D/G/R 方块 | 自绘 | 一类，已换，取 `AppCommand.mode`（⌥⌘1–3）；丢掉 D/G/R 方块（与名称重复） |
| “策略组”“进程与客户端”标题 | 与行同字号的灰字 | 自绘（原 sectionTitle，本次删除） | 一类，已换 `sectionHeader`：系统样式是小号灰字，不再与行同字号（部件 H） |
| 每个策略组 ▸ | 组名，右列当前选择，行高 26 | 自绘 | 二类：右列值见部件 B；值的颜色已按 6.4 改为正文色（原来“拒绝”是红色） |
| 策略组子菜单“测试延迟” | 点了菜单不关，原地显示“正在测试… / 测试完成 · 重新测试” | `MenuLatencyTestView` | 三类：系统菜单项选中即关菜单，没有原地显示进度的接口；换系统项要接受“点了关菜单”（部件 F） |
| 节点选项（策略组、全局出口子菜单） | 左侧延迟彩点、名称、勾，右列彩色延迟胶囊 | 自绘（`MenuLatencyBadge`） | 二类：名称与勾系统能画，延迟见部件 C；彩点是图片，27 起默认被系统隐藏 |
| 全局出口 ▸（全局模式） | 同策略组 | 自绘 | 二类，同上 |
| “配置中没有策略组…” | 灰字提示 | 被收成自绘 | 一类，已换（系统禁用项） |
| 订阅 ▸（“订阅 · 有更新”） | 标题 | 被收成自绘 | 一类，已换；“有更新”可换系统徽标（部件 G） |
| 订阅子菜单 | 每个订阅的分组标题、用量一行、出错一行；全部更新；管理订阅… | 已是系统项 | 一类：用量与到期改经 `DisplayFormat`（1024 进位、“11月20日”、计数分千位），出错行颜色改经 `Verdict.problem`；“全部更新”改取 `AppCommand.updateSubscriptions`（“更新全部订阅” ⇧⌘U） |
| 网络质量 | 名称，右列彩色延迟胶囊，点击测全部 | 自绘 | 二类，部件 D |
| 进程与客户端（至多 5 行） | 应用图标、名称，右列速率 | 自绘 | 二类，部件 E：系统项能画图标，但 27 起要 `preferredImageVisibility = .visible` 才显示 |
| “暂无活动连接” | 灰字 | 被收成自绘 | 一类，已换 |
| 设置为系统代理、增强模式 | 勾，右列“⌘S”“⌘E” | 自绘 | 一类，已换，取 `AppCommand.systemProxy`（“系统代理” ⌥⌘S）、`enhancedMode`（⌥⌘E）：原写的 ⌘S、⌘E 与主菜单不一致 |
| 拷贝终端代理命令 | 右列“⌘C” | 自绘 | 一类，已换，取新增的 `AppCommand.copyTerminalProxy`，不带快捷键（⌘C 是“拷贝”）；它还不在主菜单里（HIG 要求全部命令在主菜单，另记） |
| 功能 ▸ | 标题 | 被收成自绘 | 一类，已换；子菜单原是系统项，名称、图标、快捷键改取 `AppCommand`：“查看请求”改称“最近请求”，策略、节点、规则、出口守护带 ⌘2–⌘5 |
| 切换配置 ▸、重载配置、退出 | 右列“⌘R”“⌘Q” | 自绘 | 一类，已换，取 `AppCommand.switchProfile`、`reload`；退出是系统的 ⌘Q |

**定稿**：2026-12-07 经过三轮：先选制表位右列（拼成完整菜单后值离箭头很远），再试“全部用徽标”和“状态写进标题”（徽标是数量用途；写进标题用户评“没有原来清楚”），最后定为：系统能无损表达的用系统，值在右侧成列的三类行用唯一的共用自绘行部件 `MenuColumnView`，左右缘和行高从系统行读（`MenuSystemRowMetrics`）。规则在 `design-system.md` 12.5，否决的写法在第 7 节，教训在 `postmortems.md`。核对时发现没有子菜单的值行（网络质量）停在箭头前那条线上，比快捷键和速率徽标左缩约 3.5 pt，改为对齐快捷键文字的实际右缘；文字框两侧留白按单元格尺寸减文字宽度算（4 pt，不是先前假设的 2 pt），箭头位置随之修正。虚拟机逐像素：自绘行与系统行标题首字同列（2912 px）；“超时”右端 3536 px，⌘R、⌘Q 3533–3534 px；自绘行与系统箭头左端同列（3520 px）。部件目录 `catalog/` 的程序是按 `22bb21e1` 的菜单库写的，之后的库已删去 `MenuModeBadge`、`MenuLatencyBadge`，不再能编译，图保留作记录。

**混排的代价（改后实窗所见）**：系统行与留下的自绘行（出站模式、策略组、网络质量、进程）左缘差约 8 pt，自绘行自己定了 24 pt 的起点，系统行的起点随菜单里有没有勾、图标而变，所以无法用固定值对齐。这正是改前把整份菜单都收进自绘的原因。用户从部件目录选定二、三类行的写法后再拼；选系统写法的行越多，这个问题越少。

**辅助程序要注意的两点**（实测发现，已修）：符号图标按名字传给辅助程序（`MenuSymbolItem`），传位图时 macOS 27 不隐藏，两边不一致；序列化不读系统项的读屏标签，读它会经 AppKit 旧接口“模拟打开”菜单、跑委托，菜单在辅助程序里被整份重建（`MenuBarBridgeTests.testSerializingDoesNotRunTheMenuDelegate`）。

**部件目录**：`experiments/menubar-system/catalog/`（A–H 各一张，每个候选浅色、深色两张真实菜单截图：测试虚拟机里 `NSMenu.popUp` 弹出、键盘高亮一行后截屏；程序 `experiments/menubar-system/parts/`）。目录里观察到的系统行为：attributedTitle 里自己着色的文字在高亮行上不会被系统反白（判定色压在蓝底上，见 C2、C3）；`NSMenuItemBadge` 的文字不能着色；subtitle 会把行变成两行高。

### 颜色含义与数字、时间格式的盘点（2026-12-05，L1 界面规范）

- **问题与证据**：界面评审发现颜色有四套含义在打架（判定、策略动作、额度进度、强调色），数字和时间各页各写各的。下面是 12-05 主线代码的盘点（只读源码和本机快照基线，没有启动应用）。规则定在 `design-system.md` 6.4（颜色映射表）与 6.7（数字与时间的写法），自动检查是 `DesignTokenLintTests` 的 `testVerdictColorsComeFromVerdict`、`testAccentStaysOnSelectionSwitchesAndLinks`、`testNumbersAndDatesAreFormattedInOnePlace`；现有违反项登记在本节末的名单里，检查只拦新增。
- **改法与顺序**：改动会改变显示，按 `engineering.md` 第 6 节先出前后对比、用户定了再逐页改；改到哪一页，就把那一页的行从名单里删掉或改小。共享部件先做：`Verdict` 的阈值函数（用量、到期、可用率）、策略动作改为正文色、不加符号（用户 12-05 否决了符号方案）、选中标记、格式化模块 `DisplayFormat`（新建在 `SluiceMenuKit`，应用和菜单栏共用）。

#### 颜色：现状

| 含义 | 现在的写法（文件 · 符号） | 与 6.4 |
| --- | --- | --- |
| 判定 | `ActivityOverview.swift` · `Verdict` 是唯一词表，但只有活动页和 `IPInfoView.swift` 用它；其余 50 多个文件直接写 `DS.ok`、`DS.warn`、`DS.fail`，并在视图里自己定阈值：`Subscriptions.swift` · `health`（已用超过 90% 注意、7 天内到期注意；12-07 收成纯函数 `SubscriptionHealth`，节点页分节标题同读）；`NodeQuality.swift` · `NodeQualityBadge`（可用率 95%、80%） | 不符合：判定在所有者，颜色经 `Verdict` |
| 另立的状态色表 | `Components.swift` · `tone`（内核状态）；`SemanticColors.swift` · `LogLevel`；`AppEvents.swift` · `AppEventLevel`（信息级用强调色）；`MaintenanceSettingsView.swift` · `HelperSettingsCard`；`UpdateWindow.swift` · `UpdateView`；`GuardPrivacy.swift` · `udpTone` | 不符合：各自映射到 `Verdict` |
| 把颜色当状态 | `EgressGuardPresentation.swift` · `protecting`（`tone == DS.ok`）；`DesktopCards.swift` · `AccountsDesktopCard`（`status.tone == DS.fail` 决定排版）；`ModuleList.swift` · `ModuleCard`；`Subscriptions.swift` · `SubscriptionCard`（`health.1 == DS.ok` 换成强调色图块） | 不符合：颜色是判定的结果，不反过来当判定 |
| 策略动作 | 直连有三种颜色：`SemanticColors.swift` · `outbound` 青（请求表 `OutboundTag`、日志 `RoutingLog`、活动页），`ActivityView.swift` · `routeShares` 绿，`PolicyFlow.swift` · `PolicyFlowCanvas` 与图例绿；拒绝一律红，代理一律强调色蓝；`RuleSetsView.swift` · `RuleSetRow` 把策略名按动作上色 | 不符合：动作不着色、不加符号 |
| 请求结果 | `DashboardRequests.swift` · `RequestStatusDot`；`RequestsTable.swift` · `sourceRow` 一个红点同时表示“被拒绝”和“失败”；`RequestInspector.swift` · `verdictLine` 把 `refused` 写成红色“已拒绝” | 不符合：拒绝是动作，失败才是异常 |
| 用量条 | 三套阈值：`DesignSystem.swift` · `quotaTint`（剩余 40% 以上强调色蓝，以下红，越少越深，账号额度与订阅流量）；~~`NodeBrowser.swift` · `quota`（已用 90% 起橙，否则蓝）~~（12-07 改用共用 `QuotaBar`）；`NodeQuality.swift` · `NodeQualityDetail`（可用率绿、橙、红）。评审看到的“剩余 7% 红条，其余蓝条”来自 `quotaTint`，而同屏 `QuotaAlert.swift` · `QuotaAlertNotice` 把同一条额度判为“即将用完”（橙） | 不符合：一套阈值（用户 12-05 定颜色维持 `quotaTint`，其余两套收到它） |
| 强调色，合规 | 系统控件的 `.tint(DS.accent)`；`SystemGlass.swift`；`DesignSystem.swift` · `InlineLinkStyle`、侧栏 `Views.swift` · `SidebarSelection`、各处选中勾号与单选、工具栏状态按钮 `Components.swift` · `PageStateButton` | 符合；散写的选中标记以后收进一个共享部件（6.7 第 8 条） |
| 强调色当标签 | ~~策略页的“默认出口”~~（12-07 已删，用途列正文色）；`ProxyChainView.swift` · `ProxyChainEditor` 的序号；`AppEvents.swift` · `AppEventLevel` 信息级 | 不符合 |
| 强调色当普通图标 | ~~节点页分组标题的文档图标~~（12-07 已删）；~~策略页全局出口选择器~~（12-07 已删，系统菜单）；`ExtensionsView.swift` · `AccountTool`；`License.swift` · `benefit`；`Subscriptions.swift` · `SubscriptionNoticeBanner` | 不符合 |
| 强调色当胶囊、徽标、圆点 | ~~策略页出口链末端蓝底胶囊~~（12-07 已删）；`ProxyServicePage.swift` · `hero`（“网关模式”）；`EgressGuardView.swift` · `killSwitchBadge`（“已开启”“由系统隧道提供”）；`SettingsViews.swift` · `FeatureCard`；`AccountManagementComponents.swift` · `SavedAccountCard`（套餐“Plus”与当前账号徽标）；`MaintenanceSettingsView.swift` · `UpdateSettingsCard`；`UpdateWindow.swift` · `chip`；`ActivityView.swift` · `routeShares` | 不符合 |
| 强调色当图表、描边、底色 | `TrafficStatsView.swift` · `rateChart`（应取 `DS.series`）；`DesignSystem.swift` · `CardSurface`、`TileButtonStyle`（悬停描边）；`Guide.swift` · `GuideRing`；`ProfileSwitcher.swift` · `ProfileBadge`（渐变底） | 不符合（`GuideRing` 是引导高亮，按焦点处理，可保留） |
| 类别色 | `DesignSystem.swift` · `Hue`、`series`；`SemanticColors.swift` · `ruleType`（域名类直接写 `DS.accent`，与蓝宝石同值）；~~策略组类型色~~（12-07 改经 `DS.Hue`，`PolicyGroupKind.tint`） | 用法符合；取值改经 `DS.Hue.sapphire` |
| 识别 | `Theme.swift` · `HeroTone`（账号卡片的服务品牌色） | 符合；`EgressGuardView.swift` · `hero` 按判定铺绿、红、橙整块底（`GuardHeroSurface`），不符合 |
| 增删 | `ProfileHistory.swift` · `ChangeCount`、`DiffLine` 绿增红删，带 +/− | 6.4 的例外，保留 |
| 设置值与计数借用判定色 | `QuotaAlert.swift` · `QuotaAlertEditor`（提醒线开启时橙字）；`RewriteView.swift` · `fact`（“开启”绿徽标）；`ProxyServicePage.swift` · `hero`（“需要认证”绿徽标）；`LANDevices.swift` · `LANDevicesSection`（连接数绿徽标） | 不符合 |

#### 数字与时间：现状

| 类别 | 现在的写法（文件 · 符号） | 与 6.7 |
| --- | --- | --- |
| 日期与时刻 | 大多数用 `.formatted(...)`，跟随系统区域而不是界面语言：系统区域是英文、界面是中文时，`AccountManagementComponents.swift` · `compactDate` 写出“更新于：11/20, 2:58 PM”。同一种日期有五种写法：“11/20, 2:58 PM”（`compactDate`）、“11 月 20 日”（`TokenUsage.swift` · `title`，自己拼字符串带空格）、“2026/11/20”（`Subscriptions.swift` · `expiry`）、“Nov 20, 2026”式（`License.swift` · `statusLine`；`MaintenanceSettingsView.swift` · `lastCheck`；`EgressGuardView.swift` · `BlockDetail`）、~~“11/20”（`NodeBrowser.swift` · `plan`）~~（12-07 改 `DisplayFormat.date`）。只有 `DesktopCards.swift` · `reset` 按界面语言设区域 | 不符合：一种写法、界面语言的区域 |
| 时间戳列 | `CoreModels.swift` · `Connection`；`Core.swift` · `shortTime`；`EgressGuard.swift` · `GuardStatus` 各建一个 `HH:mm:ss`；`DashboardRequests.swift` · `clientAddress` 与 `RequestActions.swift` · `httpID` 用 `.formatted(time: .standard)`，英文区域下是“2:58:03 PM” | 前三处符合写法、但各建一个；后两处不符合 |
| 相对时间 | `IPInfoView.swift` · `addressRow`（`.relative(presentation: .named)`）；`ScriptsView.swift`（`Text(date, style: .relative)`，每秒跳动）；`Subscriptions.swift` · `relative`（`RelativeDateTimeFormatter`）；`AppEvents.swift` · `AppEventsView`（今天写时刻、否则写日期） | 四种写法，不符合 |
| 时长 | `AccountManagementComponents.swift` · `SavedAccountQuota`（“1 小时 30 分钟后重置”，自拼带空格）；`DashboardRequests.swift` · `durationText`（中文界面写“12 s”“3 min 20 s”）；`TakeoverTransition.swift` · `format`（`%.1f`） | 不符合 |
| 延迟 | `Latency.swift` · `latencyText`（没测写“未测试”，与 6.7 的“—”冲突）；`CoreModels.swift` · `ConnectionNote` 把没有读数写成“0 ms”（`ms ?? 0`）；`IPInfoView.swift`“测速 120 ms · 正常”符合 | 部分不符合 |
| 字节与速率 | `Core.swift` · `formatBytes`（1024 进位，KB 起，小于 10 留一位；不足 0.05 KB 写成“0.0 KB”）；`Subscriptions.swift` · `bytes`（系统 `ByteCountFormatter` 二进制）；`UpdateWindow.swift` · `showUpdateFound`（系统 `ByteCountFormatter` 十进制）；`RateUnitFormatter.swift` 应用内 1024、菜单栏 1000 进位 | 三种进位与写法，不符合 |
| 百分比 | 四舍五入：`AccountManagementComponents.swift` · `SavedAccountQuotaRow`（`%.0f%%`）；`DesktopCards.swift` · `QuotaLine`；`TokenUsageView.swift` · `summary`；`ActivityView.swift` · `routeShares`；向下取整：`QuotaAlert.swift` · `QuotaAlertNotice`；系统：`TrafficStatsView.swift` · `totalsTable`。剩余 7.6% 时卡片写 8%、提示写 7%，同一屏两份读数（第 7 节） | 不符合 |
| 计数 | 本地化模板 `String(format: L("%lld 个…"))` 不分千位；`RuleSetsView.swift` · `RuleSetRow` 用 `.formatted()` 分千位 | 部分不符合 |
| Token | `TokenUsage.swift` · `amount`（`%.2f`/`%.1f` 加 M、B、T，零写“0.00”“M”，评审看到的“0.00 M”） | 不符合 6.7 第 2 条 |
| 版本号 | `Updater.swift` · `UpdateInfo` 从 `Bundle.main` 取“版本 (构建号) · 通道”。快照测试里 `Bundle.main` 是测试宿主（Xcode 27.2 工具链）而不是 Sluice，所以设置页快照显示“27.2 (25435)”；没有更新源时通道写“未配置”。打包的应用显示“2.1.8 (构建号) · 稳定版”（只读了代码，没有在打包应用里看） | 不符合：用户只看版本号；夹具读了所在机器的状态 |

#### 颜色与格式的待整改名单

`DesignTokenLintTests` 读这张表：每行是一个文件里还没整改的处数，检查只允许处数不增加；整改后处数变少，检查要求把这一行改小，整改完删行。“写法粗分”按每处的写法自动归类，只作整改时的线索，逐处以 6.4、6.7 为准。“机器格式”是文件名、日志戳这类不给人看的格式，按名单保留。

| 检查 | 文件 | 处数 | 写法粗分：符号 |
| --- | --- | --- | --- |
| 判定色 | `AccountExtensionCard.swift` | 1 | 视图里判定 1：`AccountExtensionCard.body` |
| 判定色 | `AccountManagementComponents.swift` | 3 | 视图里判定 3：`AccountRefreshButton.body`、`SavedAccountCard.body` |
| 判定色 | `ActivityOverview.swift` | 3 | 视图里判定 3：`ActivityConclusion.statusSection`、`ActivityConclusion.problemRow` |
| 判定色 | `ActivityView.swift` | 2 | 视图里判定 2：`ActivityServicesSection.body`、`TrafficCard.routeShares` |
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
| 格式 | `IPInfoView.swift` | 1 | 数字 1：`ExitRouteCard.addressRow` |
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

### 按Apple Liquid Glass规范统一控件（2026-12-03，L1界面，影响全部页面）

- **目标与依据**：控件层按HIG（Materials、Buttons、Segmented controls、Popovers）实现，以本机访达为参照。尺寸与字体不靠截图估计：在macOS 26 SDK下读系统控件自报值——常规24 pt、小20、大28、特大36（访达工具栏项）；按钮标题一律系统13 pt常规。原Sluice按钮为28 pt、中等字重、7 pt圆角矩形加1 pt描边、自绘填充垫在透明玻璃下，深色模式无玻璃。
- **归属（唯一来源）**：`SystemGlass.swift`。
  `PrimaryCapsuleStyle`/`SecondaryCapsuleStyle`/`TintedCapsuleStyle`/`RoundIconStyle`改为PrimitiveButtonStyle，macOS 26直接给出系统`.glassProminent`（`DS.accentSolid`）/`.glass`、胶囊或圆形、系统控件尺寸；`glassMenu`/`tintedMenu`用`systemGlassMenu`（系统下拉指示器）；`GlassSegmented`为系统分段控件；`controlSurface`为系统玻璃胶囊、无自绘填充描边；`solidPopover`为系统玻璃弹出框；`sharpScrollEdges`改为HIG的`.hard`滚动边缘。
  旧自绘样式改名`Legacy…`只在macOS 14–25使用，尺寸用`DS.legacy…`保持不变。
- **状态表**：浅/深色 × 活动/非活动窗口 × 启用/禁用 × 主/次/着色/图标/下拉/分段/工具栏，全部由系统绘制；非活动窗口系统会把玻璃按钮文字与强调色压灰，这是系统行为，不另做处理。内容层（卡片、表格、文字）仍为实色，不加玻璃。
- **自动检查**：`DesignTokenLintTests.testGlassComesFromTheSystemStyles`——页面直接选玻璃样式、调用`Legacy…`或在共享表面外写`glassEffect`即失败；已用临时违规文件确认能报出。
- **验证方法**：玻璃由窗口服务器合成，`cacheDisplay`基准图画不出，且本机终端无屏幕录制权限。`SLUICE_LIVE_CAPTURE=<目录>`让页面快照把夹具放进同一个屏幕上的审查窗口；`screencapture`失败时把窗口挂住，写`current`（名称与窗口号），由外部截图工具截完写`<名称>.done`再继续。用法见`docs/acceptance.md`。窗口挂起时处理事件，人点一下即成为前台，能看到活动窗口外观（程序自己不能抢前台）。
- **未完成/未验证**：页面头部的控件仍在页面里，没有移入窗口工具栏（访达把视图切换放在工具栏，属版面重排，另行决定）；`GlassLens`/`StateOrb`仍是自绘的玻璃质感圆片，未换成系统玻璃；活动窗口下主按钮的蓝色玻璃没有在真实Sluice窗口里看过；macOS 14–25的旧外观未在旧系统上验证（代码路径未改）。截图基准图已在用户认可外观后重录（旧图备份在会话临时目录）。离屏基准图画不出玻璃，按钮只剩文字，仍能拦住版面、文字与颜色回退；按钮外观靠`SLUICE_LIVE_CAPTURE`实窗审查。

### 隔离测试的宿主暗唤醒输入（2026-12-02，L2测试隔离）

- **证据与根因**：仅追加返回链debug后重跑全量，后台规则刷新、守护/策略探测等6项超时，profile_switch_cancels_pending_startup_retry无限停在listener.accept；保留原日志与sample线程栈。只读IORegistry显示Wake Type=Maintenance、System Capabilities=9（无graphics位），netstate::ready实际读宿主dark()并阻止所有测试后台工作。不能把这次验证挂起归因debug或重跑洗掉。
- **规则与归属**：电源事实仍只归netstate，正式macOS二进制继续同一IOKit读取和暗唤醒门闸。cfg(test)的power适配器提供确定的awake输入，纯状态门闸以显式dark输入覆盖可用/不可用两方向；不写IORegistry、不唤醒/解锁主机、不改用户代理。Linux/其他正式平台原后备不变，集成二进制仍读真实环境，不能用单元模式证明真实休眠。
- **状态与验证**：宿主awake/dark时隔离用例都可进行；显式dark门闸禁止、显式awake按原settled条件；原无限accept加2秒deadline，服务没来须失败而不是无限等。保留当前红批次/电源采样，在宿主仍Maintenance条件下完整回归绿后验收，正式bin编译检查macOS读电源路径。

### Linux 长跑采样与独立协议补齐（2026-12-02，L2）

- **问题与证据**：`benches/soak.rs` 用 macOS 的 `ps -M` 统计线程，RSS/FD 失败可静默变零；Linux 执行手册已明确这是云端长跑前置缺口。当前独立矩阵没有 Hysteria v1、juicity、sing-box 服务端 sing-mux，历史 140 项不能覆盖它们。
- **规则与归属**：资源采样只归 soak 测试设施，Linux 读目标进程的 `/proc/<pid>/status`、`fd`、`task`；macOS 保留系统工具语义并检查退出/解析结果。RSS 单位 KiB，缺字段、不可读取、无效零值显式失败；采样失败不进入泄漏通过结论。原负载、持续时间、回环限制及泄漏阈值保持。协议用例归 `protocol_interop.py`，下载与来源摘要归 `download_protocol_refs.py`；固定独立参考版本，不修改上游协议源码来迁就本内核，不产生第二份生产协议实现。
- **执行边界**：最初调用本机 DeepSeek Harness 出草稿；用户随后要求主代理直接开发，已停止调用，由主代理修正实现、独立只读子代理监督代码与证据。文档由主代理维护；不碰真实账号、宿主系统网络、Helper、NE 或服务器。当时未授权提交推送；本轮提交同步见 `dev-log.md`，仍不打包或部署。

| 状态/切换 | 处理与验证 |
| --- | --- |
| 正常 macOS / Linux 采样 | 正 RSS/FD/线程数，单位一致；真实子进程测试 Linux 读取及线程目录交叉检查，平台结果分别记录 |
| 缺字段、格式错、进程消失或权限失败 | 返回带资源/进程上下文的错误，运行非零退出；不得以零值替代有效样本 |
| 参考存在 / 缺失 / 配置启动失败 | 独立真实 TCP/UDP 与上传并发用例 / 明确缺失 / 保留失败；下载来源、平台与校验方式可追溯 |
| 错误凭据、失效源站 | 先证明同一参考的正确凭据可返回完整内容，再验证拒绝；源站坏不能计负向通过 |
| 完成、异常、过滤零匹配 | 释放本次进程和回环资源，保留逐项结果；零匹配与全部缺失不能当完整验证通过 |

- **验证方案**：新增资源解析/失败回归与平台真实进程测试，macOS bench 编译和两分钟烟测；协议脚本回归、参考下载回归与新增协议独立回环实测。Linux 执行、24/72 小时和 Brutal 吞吐分别记账，未实际跑过的保留待验，不靠降低阈值、重录结果或跳过失败完成验收。

### 截图验收与状态校准（2026-12-02，L1；夹具逻辑按 L2 验证）

- **证据**：同一规则编辑器在单独运行时三列，先运行其他对话框后变两列；后者出现 17 pt 的传统滚动条占位。截图夹具仅在页面测试里设置偏好，首个 AppKit 控件已可能缓存系统样式。现有截图还缺少高级配置页和统一窄窗口入口；历史文档混用旧互通批次、已实现与未发布状态。
- **归属与规则**：渲染条件统一归 SnapshotBaseline，夹具只改自己创建的视图/临时偏好；固定中文 locale、浅深色与滚动条样式，宽度进入截图名称。补缺失页面及空/加载/出错/有数据代表状态，不接管宿主网络或启动真实账号。旧基准先保留，必须看原图并解释差异后才能更新；不提高容差或跳过失败使其通过。文档当前状态以代码、发布提交及带身份的实际测试记录为准，历史记录保留当时语境。

| 场景 | 验证 |
| --- | --- |
| 单独截图 / 对话框先运行 / 正反浅深色 | 同一渲染规则，规则编辑器列数与原始图片一致 |
| 全量测试先创建其他 SwiftUI 滚动视图 | 截图在独立 XCTest 子进程启动，进程启动参数固定滚动条，避免继承 AppKit/SwiftUI 的首次测量缓存；父测试核对子进程退出状态并保存失败日志，不跳过像素对照 |
| 普通 / 窄窗口，空 / 加载 / 错误 / 有数据 | 原始 2x 图逐页走查；只检查实际存在的状态，不伪造系统权限通过 |
| 基准差异 | 记录原图、差异与原因；校准环境后重比，不盲目重录 |
| 测试宿主有英文元数据、没有 Sluice 英文资源 | 不把界面判断为英文；真实英文应用资源仍启用英文。截图出现中文页面夹英文地区标签，资源一致性回归已复现 |
| 窄窗口同时显示来源、健康与额度 | NodeSectionHeader 放不下时分行，不把可用/失败数压成色点；宽窄高度与原图回归 |
| MITM 证书状态 | RewriteView 默认读取原所有者，截图注入固定状态，不读取本机证书决定夹具展示 |
| 文档状态 | 区分已发布、已提交未发布、工作区修改与仍待环境验证，旧批次不当作当前覆盖 |

### 历史审查收尾与后台任务停止边界（2026-12-02，L2）

- **范围与证据**：复核历史分片的剩余改动、完整后台前端及服务端边界；逐项阅读生产任务的启动、等待、发布与清理，调用登记只作定位索引。初步发现订单 CSV 未沿用列表的日期/方案筛选；后台转永久授权发送无期限的零值却被接口拒绝；守护发现/用量上报绕过 NetworkGate；账号检查取消后仍可能发布登录状态、时间线及错误。
- **归属与副本**：订单匹配仍归 manage 的 FindQuery，导出共用它；授权校验仍归 admin；上报由各 Reporter 负责，联网许可共用 NetworkGate；账号刷新仍由 AccountUsageRefresh 管理，不新建计时器或第二份账号判断。

| 输入或切换 | 行为 | 验证 |
| --- | --- | --- |
| 日期/方案筛选后导出 | 与列表同一筛选和排序，完整导出匹配记录 | 隔离服务端 API 比较列表与 CSV |
| 无期限部分、仅永久席位 | 接受 seats=0/expires=0；有期限席位仍要求正到期值 | 授权 API 正反例，保留流水回放 |
| 上报等待联网时关闭共享或取消 | 不发送，不更新发送时间；成功回复前再核对许可 | 注入等待及传输，零真实请求 |
| 登录检查/账号探测/用量请求挂起时取消 | 不发布门闸、时间线、用量或错误，不启动后继请求 | 注入 continuation，取消后完成旧回复 |
| Token 扫描取消/扩展关闭 | 文件枚举与分块读取检查取消，不开始账本写入；已取消的读取不发布 UI，新代可再扫描 | 临时账本与挂起扫描回归 |
| 外部程序忽略 TERM | 管理器限时等待后 KILL 自己的进程组并回收直属子进程，结束时不持全局管理锁 | 隔离子进程真实信号与回收测试 |
| 脚本异步 retest 遇到重载 | 挂在 Router.Maintenance，按组原子去重，联网后检测；旧 Router 退休取消父任务与独立探测，释放去重槽 | 回环挂起探测、重复请求与退休后无旧结果 |
| XUDP/AnyTLS 首包建连或写入挂起时关联关闭 | 关闭信号覆盖整个首包工作，不只覆盖收包等待 | 待定连接的 Drop 证据；既有 UoT 夹具 |
| 应用命令任务取消 | 取消传递到实际子进程，启动前取消不执行；TERM 后有界 KILL，返回取消码；原超时与并行排空保持 | 隔离 shell 就绪后忽略 TERM，再取消任务 |
| Helper 检查取消 / 出口测量重开 | 取消不触发 Helper 重新注册；测量结果只由当前代发布 | 注入取消错误及两轮迟到回复 |
| 旧 Router 收到脚本事件 | 事件工作随 Maintenance 退休；连接内脚本仍随所属请求 | 退休后触发事件不能排入执行或发布结果 |
| 审查未发现确认问题 | 记录具体文件/范围与生命周期结论 | 不用测试数量或调用登记声称语义审查完成 |

- **验证边界**：仅临时数据库、偏好与回环/注入测试，不改宿主网络、Helper 或真实账号；真实 NE、休眠/换网与实验室验收不计入本轮完成条件。不打包、部署、提交或推送。

### 问题与提示：结构化上报、一份目录（2026-11-27）

- **问题的根源**：内核遇到问题只写一行英文日志或 `error` 字符串；应用用 `FriendlyError` 的 29 条关键词规则按顺序匹配，套一段固定中文，AppEvents.statusTitle（已在 `53b7b8d` 删除）再把应用自己的英文日志翻成状态事件。结果：原因被先命中的规则盖掉（任何用了缓存的失败都叫“远程资源更新失败”）；规则不知道对象和数据，只能写泛泛的长说明，建议常与原因无关；事件按标题去重，同一次启动的多次下载合成 ×N，问题解决后也不消失；四处界面各自翻译。
- **内核**（`src/problem.rs`）：
  - `Code` 是封闭的原因清单，名称稳定（`fetch.no_nodes`、`config.line`…），全部列在 `resources/problem-codes.txt`；内核与应用的测试都读这个文件，任何一边多了或少了代码都过不了。
  - 在知道原因的地方分类一次：`Cause` 放进错误链（`ResultExt::cause`、`Cause::http`、`Cause::new(...).wrapping(e)`），显示文字不变，日志照旧；`classify` 取最内层的 `Cause`，再看带类型的超时、I/O、TLS、hyper 错误，从不读错误文字。
  下载（`ruleset::http_get_bytes` 各步、`validate_download` 的“只有说明没有节点”）、本地文件（`read_failure`：隐私保护带文件夹、文件不存在）、配置（`Config::parse` 出错时带行号，`read_config` 文件不存在）、监听（`util::listen_error` 带端口）、增强模式（默认路由、utun 冲突带网卡）都在源头标记。
  `Failure` 是分类后的结果（代码、状态码、行号、端口、相关名称、脱敏原文），`FetchResult.last_error`、`SetStatus.error`、`SubscriptionInfo.last_error`、`ModuleStatus.stale` 都是它，API 里仍序列化成原文（`problem::serialize_text`）。
  - 问题是状态：`Board` 按分区保存。
  `reload::activate` 每次用 `of_config`（订阅与模板的失败及所用缓存日期、流量用尽、到期、模块、空策略组、节点范围、缺数据库的规则）整体替换 `config` 分区，用 `of_rule_sets` 替换 `rule_sets`，规则集后台刷新后也替换；`install` 因订阅全无副本而拒绝新配置前也先替换，原因不丢。
  运行时状况各占一个分区（`vpn`、`fakeip`、`gateway`、`interface`、`restore`、`dns-refused:<服务器>`，后者在重载时清空）。
  整体替换让不再成立的问题自然消失。
  `GET /v1/problems` 返回全部，变化时 `/v1/events` 发 `problems`；更新订阅、重载、切换配置的错误回答带 `problem`；`sluice catalog` 输出带 `problems`（内核没运行时应用也拿得到）。
  内核起不来时 stderr 最后一行是 `@problem {json}`（`fatal_line`）。
- **应用**：
  - `NoticeCatalog.swift` 是唯一写提示文字的地方：`notice(for:)` 把内核问题按代码写成 `AppNotice`（标题、一句说明、一个 `NoticeAction`、字段、原文），应用自己的事件也各有一个函数（`NoticeCode` 里 `app.` 开头的代码）。
  `AppEvents.post` 只收 `AppNotice`，按“代码 + 对象”合并；`sync(problems:)` 把内核问题当状态同步：新的发一条，已有的原地更新，不再存在的标“已恢复”（不删、不算未读、没有按钮）。
  `Core.receiveProblems` 同时留一份给订阅页、菜单栏用（`problem(forSubscription:)`）。
  - 动作失败：`Core.fail(动作, error)` / `fail(动作, message:)` 发“动作未完成”，错误带内核 `problem` 时说明取该代码的文字，原文只进详情；`report` 发出通知，只有严重级（网络设置未恢复）才弹窗（休眠时不弹，同一问题一分钟内不重复）。`state = .failed` 不再自动报告，启动失败走 `failStart`。`lastActionError` 只是状态。
  - 日志只是日志：`appendLog` 不再生成事件，内核日志行也不再被解析成提示。状态事件（内核启动、代理服务端口、网络变化、断网保护开关）在发生处直接发。
  - 应用与 Helper 之间仍是字符串 RPC，会留下网络改动的回复（恢复原网络设置失败、内核 SIGKILL 后未退出）由 `SluiceHelperShared.HelperReply` 的常量写出和识别，`APIError(helperReply:)` 转成 `network.restore_failed`；接管回滚未完成（`TakeoverTransition`）直接带这个问题。增强模式预检的地址冲突带 `tun.conflict`；`SystemProxyPreferencesBusy` 对应 `app.system_busy`。
  - 只有文字的错误（旧状态字段、表单检查）经 `NoticeCatalog.explain`：有 `@problem` 行按代码写；应用自己写给人看的中文保留第一行；其余一律“操作未完成”加原文。诊断包的事件带代码（`key`）和恢复时间，兜底出现的错误能从这里补进目录。
- **文案规范**见 `design-system.md` 第 11.1 节。`NoticeCatalogTests` 检查每个代码都有条目、每条文案符合规范（标题长度、不加句号、禁用词、说明一句不超过 40 字），并覆盖本次的 GLaDOS 案例（订阅返回只有占位内容：标题“订阅「测试」未返回可用节点”，说明“已沿用 11月26日 的缓存，订阅链接可能已失效”，按钮“编辑订阅”）。

### JavaScript 脚本

- `src/script/`：两个工作线程、256 项有界等待队列；每次新 Context，异常/超时/内存/取消或残余 pending job 后重建 Runtime。普通 32 MiB、NE 16 MiB，栈 512 KiB；每 worker 最多约 4 MiB 的内存字节码缓存，按路径和 BLAKE3 键控，源码用 Arc 共用，不加载外部字节码。`sluice run` 时脚本在 `sluice script-worker` 子进程（降权、纯计算沙盒）里执行，经 `script::worker` 的 `Bridge` 访问内核；NE 或子进程起不来时在进程内执行。
- HTTP 处理在 `mitm_script.rs`：URL/Map Local → 请求脚本 → 头/正文重写 → 路由；响应脚本 → 响应头/正文重写。超限响应重接已读帧和剩余流，保留原始编码；脚本返回的非法补丁原子回退。显式 abort 用服务错误关闭 HTTP/HTTP3，并保留 `HttpExchange.scripts`。
- `$httpClient` 先解析/校验目标与每次重定向，保留原域名参与分流，用任务内 pin 把实际连接固定到校验过的 IP；显式策略先经 `Router::resolve`。`ConnInfo.internal`、script::INTERNAL 与 DNS BOOTSTRAP/PROXY_ENDPOINT 一起阻止重入。测试出站流在 cfg(test) 下替换成 duplex，不能用于生产。
- 持久化按脚本路径隔离，使用 profile-owner 的资源缓存写入机制；一个执行里的写入在结束时合并原子保存。通知跨 router 热重载保留最近五十条，应用连接与隐藏窗口补取共用 ID 去重；应用退出后不依赖 osascript。cron 绑定 router 的停止令牌，用本地墙钟跳过睡眠错过的触发。
- 应用 `Scripts.swift` / `ScriptsView.swift`；配置开关写回配置，模块脚本开关只在内核运行期间继承。有限的 `$sluice`/`$surge`/`$httpAPI` 范围以用户指南第 7 节为准。

## 活动页的内核能力

活动页依赖的四项内核能力（K1–K4），2026-12-05 由独立工作树实现、经单元验证后合入主线；应用尚未接入。

### K3 服务检测与临时检测网址（2026-12-05，L2）

- **需求与证据**：route 的 preview_route/decide_with 已给出规则、策略组和叶节点，trace 也用同一入口。当前 design-system 9.4 没有“服务”或 K3 条目，依据用户本次明确需求实现纯内核接口，不改该文档或应用。守护预设实际位于 website/guard/presets.json（version/updated/presets）；resources 下没有独立守护预设，新增检测数据沿用版本、日期、按服务组织及来源维护约定。
- **唯一所有者**：services::Checker 持有本次内核运行期间的限频与结果（Reloader 持有，重载/切配置不重置）；Router 新增仅打开已决定线路的探测入口，保留守护 exit-family，不走日志和 K1 真实质量登记。网络前提只读 netstate；路由与 K4 错误仍归原所有者。预览决定只取一次，执行同一 Decision，不另 resolve 策略组。
- **判定**：available = 一次经过证书验证的 HTTPS 请求收到 2xx/3xx 且未命中特征，只表示该 URL 可达，不证明登录、生成或播放成功；region_restricted = 服务域名匹配且命中数据文件里有来源的明确受限应答；unavailable = 其他 HTTP/路由/连接/协议失败；timeout = 类型化时限或 K4 timeout。403、451、连接失败本身都不能证明地区受限。断网/网络未就绪不发请求，返回 skipped=network_not_ready，不伪造探测时间。
- **探测与边界**：只接受 HTTPS URL/域名（名称解析内置服务），一次小 GET，Range 0–16383、identity 编码、响应正文最多 16 KiB、总时限 8 秒；不跟随任何跳转，保留 Location 和状态。响应标记只在已验证 HTTPS 的服务主机上匹配，名称不能把任意主机冒充服务。YouTube 仅在完整 JSON 的播放器错误路径匹配文字，不从翻译字典或截断 JSON 推测；数据指定路径和可选网页赋值前缀。临时网址也走同一入口和限频。
- **限频与生命周期**：按规范化 host:port（忽略名称/path/query）一分钟最多一次，进行中的相同目标共用结果；取消保留占位失败防止再次发起。最多 256 个尚在一分钟内的目标，不驱逐仍受限目标绕过限频；批量最多 32、并行最多 4。缓存带原始检测时间、线路、URL、网络代次与 cached，换网/选择/重载不把旧证据改写成当前结果。

| 输入/切换 | 输出与测试 |
| --- | --- |
| 2xx、小 GET、普通登录跳转 | available，保存 HTTP/Location，不跟随 |
| 明确受限跳转 / 403 特征页 | region_restricted，保存 feature 名与 HTTP 证据 |
| 普通 403/451、验证码、节点拒绝、目标连接失败 | unavailable，失败不算受限，K4 保留 code/stage |
| HTTP/连接/TLS/路由超时 | timeout；已有 HTTP 头仍保留 |
| 离线 / 网络未稳定 | skipped，零探测；恢复后允许第一次检测 |
| 同目标别名/path、并发、取消、满容量、过一分钟 | 同一结果与时间；取消不重复；满容量拒绝；到期可重测 |
| 策略组嵌套/负载均衡、重载与切配置 | 决定等于 route 预览，执行该节点；缓存仍标原线路 |
| 无来源的服务 | 只做可达性判断，数据记录说明；不推测地区 |

- **验证结果**：保留上次 API 实现前返回 404 的失败日志 `/tmp/k3-red.log`。续做时新增 YouTube 翻译字典反例，实际失败为 RegionRestricted（`/tmp/k3-resume-red.log`），改为 JSON 路径匹配后通过；14 项可运行测试通过（`/tmp/k3-resume-green.log`），严格 clippy 通过（`/tmp/k3-resume-clippy.log`）。5 项回环 TLS/SOCKS 测试仍在 bind(127.0.0.1) 返回 EPERM（`/tmp/k3-resume-all.log`），未跑到业务断言，须主会话补跑。没有公网探测、系统网络改动或 VM/专用机验收。

### K2 DNS 判定（L2）

- **证据与范围**：DNS 有 fake IP、静态 Host/脚本、缓存、UDP/system、DoH/DoT/DoQ/H3、规则匹配预解析、接口 DNS 和守护远程查询。DIRECT 和加密上游都不能单凭配置判为本机解析。当前 design-system 9.4 没有用户提及的“出口与泄露”/K2 行，本项依据用户明确需求；不改该文档及应用。
- **所有者与定义**：每个 Resolver 持有 `dns::privacy::Evidence`。只有完整 DNS 查询正文已交给实际直连的出站传输，才累计 `local_queries`；不是“调用了解析器”或“配置了本机上游”。UDP 在 send_to 成功后、DoT 在正文写入后、DoH 在 h2 DATA 正文被 TLS 写入端接受后、DoQ/H3 在正文交给 QUIC 流后登记，不等待 DNS 答案，超时/坏响应仍算。它证明传输移交，不承诺 DNS 服务商收到或成功应答；完整正文之前的部分写入不做已发送查询统计。被拒绝、尚在连接/TLS 握手、缓存、静态应答、脚本直接应答、fake IP 均不计 local。系统 getaddrinfo 是否命中 OS 缓存不可观测，另记 `system_resolver_calls` 并令 complete=false，不冒充已确认发送。
- **服务商边界**：加密直连仍属 local（该 DNS 服务商能读域名）；经代理递归解析的远端 DNS 服务商也能读域名，本机配置的物理 DNS 服务商看不到这份代理内查询。fake IP 只证明此次没有外发，`fake_ip_resolution=deferred`，不能承诺后续一定经代理；后续 DIRECT 或 IP 规则发出查询时仍计 local。引导解析代理/加密 DNS 服务器名称与访问域名分别统计为 `local_bootstrap_queries` / `local_target_queries`；原因有 purpose，不能把只泄露代理主机名说成泄露了访问域名。
- **接口选择**：新增鉴权 `GET /v1/dns/privacy`，现有 `/v1/dns` 保持缓存列表契约。只回 `verdict`、`facts`、`local_causes`，没有中文文案，也不在应用复制判断。scope=resolver_lifetime、basis=observed_paths、coverage=kernel_dns_only；这是当前 Resolver 创建以来的观察，不是配置风险预测、实时路由预言或本机全部 DNS 抓包。清缓存不清证据，换网/组选项切换保留已发生的发送；重载/重启创建新实例，旧任务只写旧实例。
- **判定**：没有已观察到的 local → proxied；有 local 且有 fake IP/经代理 DNS/代理域名交接 → mixed；只有 local → local。空样本保留三值契约的 proxied，但 observed=false，应用必须先看 observed，显示“无观测”语义，不能当成已证明无泄露。`complete` 仅描述内核路径可观测性；OS 解析器调用或 h2 观测容量溢出会使它为 false。内核外的 DNS/浏览器 DoH 一直是 outside_core_dns=unobserved。
- **事实与归因**：facts 单列 local/remote_queries、fake_ip_answers、proxy_domain_handoffs、local_target/bootstrap_queries、system_resolver_calls；远端查询与域名交接不混为一个计数。local_causes 的每项是 `{kind,name,purpose,queries}`，name 是具体规则（含策略）、DNS Rule matcher、Host 模式、Network DNS 条件或配置键（dns-server/encrypted-dns-server/dns-bootstrap-server/DNS Fallback/always-real-ip/dns-follow-interface 等）。同一次发送可有多个原因，queries 不可相加当总数。IP 规则即使未命中，只要为匹配触发了实际解析就保留该规则名称；no-resolve、短路和缓存不捏造原因。
- **异步与副本**：规则匹配、TCP/UDP 建立用对应 Router 的 Resolver；UDP 后台解析和并发上游任务显式继承上下文。h2/DoT 复用保存连接建立时的实际路由，h2 每个 stream 保存提交者上下文，只有真正写出的 DATA 计数；不按当前组选项猜旧连接。UDP 的大型协议 future 在加入上下文前装箱，避免测试线程栈溢出。记录不增加后台任务、系统调用或探测。
- **容量**：原因最多 256 项，超出保留总计数并报告 causes_truncated/omitted_cause_occurrences；h2 每连接最多 1024 个待观察 stream，溢出增加 transport_observation_overflows 并令 complete=false。与 conns 和全局 DNS 缓存无关；容量测试只填局部 Evidence，不挤并行测试的数据。

| 状态 | 处理与证据 |
| --- | --- |
| 静态、禁用 AAAA、缓存、fake IP、守护拦下所有类型 | local=0；K2 静态/fake/guard 测试 |
| DNS 正文已写出、无答案 / 写入前失败 | 前者 local、后者不计；DoT 和 h2 对照例 |
| h2 正文仅排队 / 部分 DATA / 完整 DATA / RST | 未完整移交不计；完整才计；RST 清待观察项；先红后绿与拆帧测试 |
| 直连加密 DNS / 经代理加密 DNS | local / proxied；DoT/h2 两种实际连接路由的内存上游 |
| DIRECT 选择 / 实际解析；未命中 IP 规则预解析 | 只有实际发送才累计；规则原因由内核传到发送点 |
| no-resolve、前置规则命中 | 不发查询；规则与索引回归 |
| DNS Rule / Host / Network DNS / fallback / bootstrap / always-real-ip | 只记实际使用项；内存假上游验证具体名称及 bootstrap purpose |
| UDP 延迟到首包解析 | 后台任务保留 Resolver 与触发规则；K2 worker 测试 |
| 本机和受保护路径共存 / 容量 / 重载实例 | mixed；局部实例容量与隔离验证；计数不依赖全局日志或缓存 |
| 实际 UDP 上游与 IP 规则回环 | 两项夹具 bind 被沙盒 EPERM 拒绝，尚未验证 |

- **验证结果**：API 红例先实际返回 404（0 通过、1 失败，`/tmp/k2-red.log`）；h2 排队红例错误计为 local=1（0 通过、1 失败，`/tmp/k2-h2-red.log`），修复后两者通过。K2 可运行 16 项通过（`/tmp/k2-green.log`），离线 DNS 41 项、规则索引 2 项及规则集 no-resolve 1 项通过；严格 clippy 通过。较广 DNS 批次与已有 readiness 鉴权测试发生 SIGTRAP，不能记作全量通过；K2 自身鉴权双工夹具通过。两项 K2 回环需主会话在允许 bind 的环境运行，真实 QUIC/加密公网与 VM/专用机未验证；本轮不改宿主网络、不安装 Helper、不启动已安装内核、不提交推送。

### K1 节点真实质量（L2）

- **证据与范围**：现有 stats 只有字节累计和速率，conns 列表最多保留 500 条已结束记录，不能拿它计算完整五分钟质量。9.4 当前没有 K1/K4 条目，本项按用户明确要求；不改界面和 Swift。
- **所有者**：内核 `stats::quality` 独立保存每个出站的五分钟窗口，Router 在真实 TCP / UDP 建立尝试结束时登记，成功项共享 `Traffic`，后续结构化 node 失败会修正成功计数。探测用的原始 connect/open_udp 不入窗口；智能重试每个实际出站各记一次，REJECT 不记。
- **口径**：total 是已完成建立尝试数（含目标失败）；success 是建立成功且当前无失败的数量（TCP 建立后不必等长连接结束；UDP 是 pipe 准备成功）；node_failures 只取 failure_stage=node；目标失败不进节点判定的分母。success_rate = success / (success + node_failures)，有效样本不足 10 时省略 verdict。connect_ms 中位数只取成功 TCP 连接的握手耗时，偶数取两中间值平均数；UDP 可能延迟握手，计时缺省，不把 pipe 准备时间冒充握手；缺测不凭空判正常。
- **阈值**：内核一处定义 300 / 500 ms，与实际位于 `SluiceMenuKit/LatencyClassification.swift` 的 good / ok / slow 边界一致；Rust 测试读取 Swift 源码核对。<300 正常、[300,500) 偏慢、>=500 很慢。有效样本 >=10：成功率 <90% 或很慢→problem；<98% 或偏慢→attention；>=98% 且正常→ok；零成功时由失败率判 problem。
- **输出与切换**：扩展 `/v1/stats.quality`（按出站名），复用统计轮询且不改变旧字段；每个节点和有唯一当前出口的策略组都有一项，组的 outbound 指向当前叶节点，嵌套组逐层解析，切换立即改读新节点。load-balance 没有单一选择，省略该组；REJECT 不输出。窗口按单调时钟、建立完成时刻计时，恰好 300 秒过期；每次登记和读取淘汰，休眠后读取清旧值，不新增后台任务。配置重载只共享定义完全相同节点的窗口，旧连接的延迟失败仍可见；定义改变、停止重启不继承。
- **验证表**：0/9/10 样本、90/98% 边界与三档握手、奇偶中位数/缺测、target 与 REJECT 排除、TCP/UDP/MITM 建立入口、后续失败、重试、窗口边界与超出 conns 保留量、嵌套组切换与配置重载、Swift 阈值契约；先运行 API 红例，再实现，全量 cargo test 与严格 clippy。仅纯内存与 127.0.0.1 夹具，不改系统网络。
- **边界**：五分钟内每次尝试保存一份轻量条目及共享 Traffic，内存随窗口流量增长、读写时回收；不持久化，不新增主动测速或自动切换决策。relay 按逻辑出站统计，不把整条链的失败猜分到某一跳；K4 未能观察到的静默 EOF、UDP 异步后台错误也不能凭空记作 node 失败。

### K4 连接失败代码（L2）

- **证据**：`dispatch_with` 仅写 notes，`connect_decided`、UDP 准备及已建立流的错误没有统一结构化结果；应用不能解析错误文字。当前 `design-system.md` 9.4 没有 K4 条目，本项依据用户明确要求。
- **所有者与副本**：新增内核 `connection_failure`，独立 `resources/connection-failure-codes.txt` 固定名称并校验；不扩充问题板 `Code`，因此原 `problem-codes.txt` 与应用 NoticeCatalog 三方契约不变。`Traffic` 共享最终失败，API 只读。
- **规则**：字段成对出现；成功（含重试后成功）、REJECT、正常 EOF、主动关闭不标失败；错误在发生处携带类型/阶段，绝不检查文字。DIRECT/命名直连归 target；代理建立期间默认 node，只有协议明确报告目标失败才归 target。relay 中间跳的目标错误归 node，最后一跳归 target。
- **状态表**：TCP 拒绝/不可达→refused/unreachable；解析出错→dns；握手关闭/非法回复→handshake；认证拒绝→authentication；超时→timeout；TLS 失败→tls；明确代理目标拒绝/不可达→target 对应代码；其余→failed。代理的未知远端错误保留 node，不能凭文字细分；透明 TLS 无法观察目标 TLS。失败记录在结束后保留，重试成功清空，已有字段语义不变。
- **验证**：先用 API 回环夹具证明节点拒绝、握手关闭、SOCKS/HTTP 目标失败、认证、超时缺字段，再测试分类、代码表、DIRECT、成功/REJECT、重试、MITM、UDP、流错误；运行全量 cargo test 和严格 clippy。全部构建用用户指定 CARGO_TARGET_DIR；不启动已安装内核、Helper 或系统代理，不访问公网。
