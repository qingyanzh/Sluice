# 开发进度

只保留当前结论、一个当前任务和唯一待办表。证据在 `dev-log.md`，设计在 `design-notes.md`，流程在 `engineering.md` 第 1 节。开工先读本页；按任务只读相关章节，不通读历史。

## 1. 当前状态（2026-12-05）

- **已发布**：2.1.8，发布提交 `2f55fd1`，构建号 `20261201095350`；ad-hoc 签名、未公证。用户接受的未验证项见 `release.md` 发布历史。
- **主线**：`main` 含界面、内核、Helper 协议 10、文档重建与 K1–K4 内核能力，均未发布；服务端未部署。是否已推送以 `git status` 为准。
- **CI**：GitHub 自 11-07 因账单停止运行（任务未启动）；检查清单收成 `scripts/ci/checks.sh`，`ci.yml` 与本机虚拟机 CI 共用；本机虚拟机 CI 离线运行，launchd 每 5 分钟看本地 `main`（`acceptance.md` 1.1.1），结果在 `ci-logs/local-ci/`。
- **并行工作**：会话“本机频发断网原因排查”在主工作区修 netops 通道错位并在虚拟机复现（`src/privileged.rs`、`src/util.rs`、`scripts/vm/run-t86.sh`、`scripts/vm/fdstress.sh`），改动、开发记录与待办条目由它自己提交；这些文件由它负责，其他会话不改、不代为提交。
- **旧安装包**：`dist/Sluice-2.1.9-apple-silicon.dmg` 来自 `1e9b105`，早于当前界面与网络改动，不能用它验收当前源码。
- **外部条件**：专用机、Linux 实验室真实拓扑及长跑结果仍缺。

## 2. 待办

### 当前任务

- **事项**：网络裁决第 2b 阶段的活动页（界面 L1，待用户看对比）：结论、依据、颜色和“默认线路与出口”组里的网络状态只读 `Core.networkVerdict`；顺带改“IPv6 出口：操作未完成”与“IPv4 出口（未经 Sluice）”。
- **负责人**：会话 activity-verdict；主会话收尾并合入 main。
- **范围**：`ActivityOverview.swift`、`IPInfoView.swift`（`ExitRouteCard`）、`NetworkVerdictPresentation.waitingLine`（侧栏共用）、`design-system.md` 9.4；活动页非网络问题（灰色文字按钮、组标题图标、颜色格式）不在内。
- **交付条件**：用户 12-06 已确认 `experiments/activity-verdict/compare/`（离屏渲染注入裁决，非真实窗口）；断网时线路保留路径。
- **验证**：见 `dev-log.md` 12-06 活动页两条。
- **2b 剩余页面**：菜单栏状态菜单、通知、守护、桌面卡片（面板请求视图无网络状态文字，不改）；改完一页把文件加进 `testMovedPagesReadOnlyTheVerdict`，最后一页删 `NetworkHealth.title`/`Phase` 与 `architecture.md` 7.2 注明。
- **下一步**：样板页“面板请求视图”待用户看 `experiments/panel-requests/compare/`（分支 claude/panel-requests-sample-51030a；做法见 `design-system.md` 9.2）。

### 待办表

沿用用户已定顺序；本轮只校正事实，不自行重排产品优先级。每行只保留成果、缺口与下一步；等待确认的工作不继续改方案。

| 序 | 事项 | 状态 | 下一步或恢复条件 |
| --- | --- | --- | --- |
| 1 | 工程体系与架构演进 | 流程与文档结构已整理；协调器及部分 VM 验证已有，CI/真实实验室/NE 验收未闭环 | 公钥缺口已修（Secret 待配）；网络五层裁决阶段 1、2a、3 已合入（应用旧探测已删）；2b 侧栏、活动页已改，剩余页面见当前任务，并入界面迁移，见 `design-notes.md`“网络结论的归属” |
| 2 | 协议未结案的失败 | 只剩 12-02 SS2022→TUIC 一次无唤醒证据的超时未归因 | 再现时先核对参考端 UDP 端口；UDP32/AnyTLS 已确认为夹具问题，WireGuard 共用身份已修，见 `acceptance.md` |
| 3 | 真机验收 | 待做 | 无其他代理软件的专用 Mac；清单见下文 |
| 4 | Developer ID 与公证 | 待做 | 开发者账号与专用机；ad-hoc 的调用方身份限制见 `architecture.md` 第 8.3 节 |
| 5 | 节点兼容 | 暂缓 | 取得脱敏导入频次及固定的独立参考服务端后，按需求选下一项 |
| 6 | 活动页 K1–K4 | 内核已合入主线（未发布），有单元验证；应用接入待做 | 应用按 `architecture.md` 第 3 节的四个所有者读取并显示；K2 真实 TLS/代理、K3 公网与虚拟机验证待做；设计记录见 `design-notes.md`“活动页的内核能力” |
| 7 | 断网保护与认证网络 | 待做 | T-90 开 pf 复现认证页是否被挡，再设计有限放行；不视为 DNS 修复已覆盖 |
| 8 | 受保护日志库、认证网络 DNS | 已提交（未发布）；待真机确认 | Helper 协议 10；补 T-86 外网 6 项、真实 Wi-Fi 认证弹窗；设计与证据在 `design-notes.md`、`dev-log.md` |
| 9 | 当前界面收尾 | 已提交 `a8b4eaf`（未发布），观感待用户确认 | 活动页宽窄双栏、滚动边缘修复、日志系统表头的对比与交互验证；详情见 `dev-log.md` 当日各条 |
| 10 | 后续界面队列 | 第一、二阶段已合入；第三阶段待确认 | 第三阶段对比见当前任务；再按 6.8、9 节逐页做；不重提已否决方案 |
| 11 | 代理链弹框快照不稳定 | 待做 | 两次渲染之间名称栏以下整体差 1 像素（约 1%），基线在两种状态间来回；查弹框内滚动区与字段高度的布局来源 |
| 12 | 网络生命周期盘点未登记的应用入口 | 已修，待虚拟机 CI 复核 | 当前源码与登记差 19 个文件，逐处审过后登记。改了两处代码：活动页服务路由在页面换掉或隐藏后不再发布半截结果；受保护日志转发改成单一有序队列（原来每块一个 Task，可能乱序）。盘点把 configd 写入（`SCDynamicStoreAdd/Set/Remove…Value`）归为系统写入，`sysconfig` 所有者说明改为含隧道 DNS 的临时键 |
| 13 | netops 通道的 EBADF 来源 | 后果已修；诊断、守卫默认打开、只开增强模式时的自动重启已提交；起因未复现 | 随下一版发布安装。再次发生时看内核日志里的 `descriptor guard`（带调用栈，用 `atos -o <镜像> -l <基址>` 还原）、`egress socket for … : <步骤>`、`read the reply to`。发布前在虚拟机或专用机走一次应用加 Helper 的端到端自动重启 |
| 14 | 服务端名额已满的报错用了“反激活” | 待做 | `server/src/account.rs` 的 `seats_full` 文案改为“取消授权”，与应用按钮和文案词汇表一致；改服务端需部署 |
| 15 | 依赖里有被撤回的 crate | 已修，下次部署要带上服务端锁文件 | 内核与服务端 `pin-project-lite` 升到 0.2.19，内核 `sha2` 升到 0.11.3；两边 `cargo deny`、测试、clippy 通过 |
| 18 | Swift 测试依赖所在机器 | 部分已修 | `ActionControlsTests` 改为注入定时、测试手动触发；桌面卡片按界面语言排版（用户 2026-12-05 确认，`design-system.md` 第 7 节），原因见 `dev-log.md` 本日“6 项失败”。`NodeLibraryCoreTests` 需公网、`MenuPresentationTests` 依赖本机应用未处理 |
| 20 | `SubscriptionRenameTests.testStoppedRenamePreservesSelectionsAndSourceSettings` 失败 | 待做 | 12-05 在 `6c12b0e` 上同样失败（第 84 行期望 `@工作/HK` 得 nil），与界面迁移无关；查停止状态下改名时选择的迁移 |
| 21 | 面板已开在后面时，第一次 ⌥⌘R 不把它提到最前 | 待查 | 12-06 虚拟机附着模式里改动前后都如此：从规则页开面板后主窗口仍是主窗口，点回主窗口再按一次才到最前；查 `AppWindows.showPanel` 的激活时机 |
| 19 | `MainFlowTests` 系统代理端口不符 | 待做 | 虚拟机里两次都报 `testProxyOnSubscriptionRulesSwitchAndOff` 端口差 2；这组在日常电脑上排除，只能在虚拟机查 |

滚动边缘根因已修（页面容器 `.clipped()`），不再开新调查；系统分组底色已核对。用户决定见 `design-system.md` 第 7 节，整改清单见 6.8。

### 需要真机确认

本机按约定不开代理、不碰 Helper（`acceptance.md` 第 2 节），下列各项只能在专用机上验证。发布时与本版改动相关的项按 `engineering.md`“发布门槛”处理。
- Helper：协议 9 引入的降权与出站套接字、开机启动与调用方校验、应用崩溃后接管与网络保护（T-80–T-82、T-84）；协议 10 的受保护日志库、日志轮换、系统代理例外、utun `FD_CLOEXEC`；一次授权与修复后继续接管（T-11、T-62–T-63）、新版本提醒（T-27）。
- NE：同一进程连续开关两次后网络监视仍在（`netstate` 监视器随运行时重建）；`includeAllNetworks` 与缺少 IPv6 设置合用、设置失败重试、隧道重启、配置路径同步、外部断开检测；系统扩展路径的 IPv6 只编译过，没有运行。
- 升级：Sparkle 从安装退出到重新打开期间 pf 持续保护；两种辅助程序安装方式各走一遍更新（T-84）。
- 网络：同网卡换网时 DNS 跟随；无可用 IPv6 时直连不再等满 10 秒；网关模式（IP 转发、53 端口、其他设备的流量进入隧道）与局域网设备；其他程序逐个服务写 PAC 后 Sluice 最终改回；隧道先连上游再回应用握手（ipstack，虚拟机已过），确认浏览不变慢、失败连接立即被拒。
- IPv6（T-76）：在“有 IPv6 路由、没有地址”的网络里微信图片正常，状态为“网络无 IPv6，已阻断”；换到双栈约 10 秒后变为“经隧道”，换回立即恢复。虚拟机 T-87 已过。
- 认证网络（T-90 的真机部分）：在需要网页认证的 Wi-Fi 上开增强模式，系统自己弹出认证窗口，认证后正常上网；断网保护开着时同样核对。
- 休眠唤醒（T-17）：唤醒后没有成批的更新失败与出口检测失败，日志依次出现 `network … after sleep`、`network online`，暗唤醒期间不做后台更新。
- 守护与 fake IP：Chrome 里 Gemini 登录不被复核断开；Gemini 桌面应用经系统代理连 fake IP，虚拟地址表跨内核重启保留（T-85）；Meta 新会话的登录源 IP 与账号城市对照；邮件守护“异常/无数据”的原因（邮件预设匹配 Safari 与内嵌网页共用的 `com.apple.webkit.networking`）。
- 隐私协议：真实浏览器的 ECH 与 HTTP/3 协商、公网 DNS/STUN 可达性、服务商对不同目标的 TCP/UDP 出口；离线夹具不能代替。TCP 指纹、物理延迟、浏览器指纹和站点存储不归代理消除。
- 模板与模块：版本与来源、改名迁移、路由、GeoSite（T-83）；模板灰度、出口地区每周复查、网站模板下载、“确认出口地区”；真实的公开模块。
- 其他：脚本子进程能否进入沙盒；72 小时长跑；测试矩阵 S-01–S-05（NE/Helper、通知、睡眠和远程更新）。

### 暂缓（等外部条件）

| 事项 | 恢复条件 |
| --- | --- |
| Linux 原生与 24/72 小时长跑 | Muse 交回带源码 SHA 的完整结果；任务书见 `muse-linux-testing.md` |
| juicity v0.5.0 大包 | 上游修正 2048 字节截包后，原 4096 用例重验 |
| Snell 健康参考 | 4/5 需 Linux 官方服务端；v3 需健康参考；保留原负载与拒绝拆帧的独立控制证据 |
| 自动支付回调 | 用户已决定暂缓；待支付渠道与测试契约，现由管理员手动确认 |
| Brutal 吞吐、节点兼容定期执行 | 受控网络、CI 恢复 |

### 已定不做

- 对照 Surge（2026-11-25 定）：`generic` 脚本、WebView 引擎、媒体通知、Panel、`USER-AGENT`/`DEVICE-NAME` 规则、`#!include`、iCloud 同步、Ponte/远程管理、DHCP 服务、只为数量的协议变体。
- 协议：mieru 的 UDP 传输、sing-mux 的 yamux 与 `brutal-opts`、SSR `auth_chain_c` 及更新的协议、tailscale、openvpn。
- Core 按文件拆分（2026-11-27）：拆分是为了让各部分只通知自己的观察者，`@Observable` 已按属性做到；只为文件组织而拆会改动上百处调用。
- 服务端数据库（2026-11-27 核实）：已开 WAL，锁毒化已处理。
- `promo/` 下的宣传视频不入库（用户决定）。

已完成事项的历史只在 `dev-log.md`，本页不保留交接流水、旧草图和已被新结论取代的状态。
