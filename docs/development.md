# 开发进度与规划

开始新的开发前先读这份文档：它记录现在到哪一步、接下来做什么、改动前要知道的设计，以及验证方法和本机环境的坑。每次开发结束时更新它：“开发记录”最上面加一条，“当前状态”“规划”按实际情况改。这样新会话不需要回看对话历史。

全部文档的地图与维护规则见 `README.md`（本目录）。开发流程与规范（排查、设计、测试、发布、复盘、隐患盘点、版本控制）写在 `engineering.md`，组成、事实归属、目标架构与重构路线写在 `architecture.md`，动手前先读。用户可见的行为写在 `user-guide.md` 和 `README.md`，测试用例写在 `test-matrix.md`，代码分布写在 `AGENTS.md`；这里只写进度、规划和开发时需要知道的背景。各版本的提交、构建号和回滚备份记在“发布历史”。开发记录只详细保留最近两天，更早的按主题收成摘要，逐条全文在摘要标题下注明的提交里。

## 当前状态（2026-12-02）

- **Muse Linux 测试交接**：用户指定 x86_64 云电脑承担协议矩阵、AnyTLS UDP 独立对照和回环长跑；执行手册见 `muse-linux-testing.md`。已提供执行手册，云端尚未执行；测试源码以云端拉取 SHA 为准，不含开发机未提交修复。

- **源码整理**：按用户要求将用量/账号恢复、H2 校验、服务端边界与独立互通验证分为四个提交，纳入 `main` 同步；此前本地提交 `75538ac` 一并推送。安装包及服务器仍未更新，AnyTLS 重复关联、Snell 4/5 与真实系统环境待验项不变。
- **已发布**：正式版 2.1.8（2026-12-01），发布提交 `2f55fd1`（纳入 GitHub 主线与已确认的本地部署文档、Claude / Duet 修改，基于 `4a19e55`）。两份原生 DMG 共用构建号 `20261201095350`（UTC），官网与更新源已切换；历史安装包保留。
- **本次主线**：IPv6 替换的持续阻断与失败重试、NE 设置串行确认、升级退出保留断网保护；原生/未知进程、TCP 与 UDP 后续包的 STUN 保护；Muse 二十个域名族与 Claude / Duet 共用守护。按改动执行增量部署的文档已纳入主线。
- **安装包**：`dist/Sluice-2.1.8-{apple-silicon,intel}.dmg` 已发布；ad-hoc 签名、hardened runtime，未公证，未在本机安装。
- **本次验证**：内核 749 项/1 忽略、Clippy、两套依赖审计，Swift 非快照 854 项/11 跳过、快照 2 项及官网/发布回归通过。包完整性、架构、版本、公钥、代码与更新签名、服务器摘要通过；三轮性能基线通过，2 分钟稳定性 67,823 连接、0 失败、无资源泄漏。包内核 STUN 隐私 6 项、IPv6 45 项通过，两项停止后公网检查未通过；真实 NE、完整升级保护与新登录出口未验证，用户已明确接受本版限制。沿用服务二进制，只重启账户服务载入 Muse；不上传源码、不构建服务、不备份或迁移数据库。公网官网、更新源、版本提示、下载入口、授权公钥和清单/权限核验均通过。
- **本机配置**：`Sluice-resip.conf` 已按节点库方式显式声明 `[Node Scope]`（RESIP），出处及原值保留在应用历史；本次未操作本机代理、Helper 或配置。
- **2.1.8 的 IP 保护修复（2026-11-30）**：IPv6 替换先装临时阻断，失败保留保护并重试；NE 设置串行确认、定期重试，IPv6 防绕行也要求系统全网接管；升级退出保留已有断网保护，普通退出默认保留；STUN 检查覆盖原生/未知进程、标准 TCP 端口与缓存 UDP 的后续包，开关变化重建相关直连流。源码及安装包已发布，未在本机安装。验证及用户接受的限制见最新发布记录。
- **Meta Muse 覆盖（2026-11-30，2.1.8 已发布）**：预设已从两个主域补齐至二十个域名族（含全部子域），覆盖 Meta 账号中心、Facebook/Instagram/Oculus 登录及 Meta 自有 SDK/CDN/短链，均为主守护，不依赖近期访问窗口；内置与服务器静态种子同步，旧 Muse 守护按现有 Feed 更新。本轮未修改运行配置；12 月 1 日只读复核时已有 Muse 守护且含桌面标识 `com.meta.endo`，预设图标缺失不能据此判断应用未守护。上海定位未取得该次登录源 IP，仍不能归因为泄漏。
- **Claude Duet（2026-12-01，2.1.8 已发布）**：已明确并入现有 `claude` 预设，界面与后台显示 `Claude / Duet`；官方电脑入口 `claude.ai` 已在原有后缀范围内，沿用同一出口与允许 IP。没有新增未经确认的域名或应用 ID，未修改本机配置；验证见最新开发记录。
- **网络事实统一（本地未发布）**：应用读内核网络代次，NE 物理 DNS 与恢复决定读 Rust FFI，删除 NE 动态存储及网卡前缀副本；运行时主服务读鉴权状态，保留旧内核/接口不可用后备。手动 DNS 与 DHCP DNS 共用读取，修复 VM 发现的手动 DNS 未推进代次问题。验证见最新开发记录。
- **维护、自检与实验室（本地未发布）**：生产调用审查登记覆盖 143 文件，修复旧规则集任务及自动联网入口；路由、DNS、转发与 pf 的持续复核、结构化状态与问题已实现。Linux 隔离拓扑控制器、只读部署预检及最简/守护脚本模块双配置矩阵已开发，离线 17 项验证通过；因缺少带独立管理通道的 Linux/macOS 专用拓扑，真实矩阵尚未执行。最终 VM 与回归结果见最新记录。
- **归属与停止边界（本地未发布）**：已修 Token 账本重启后的归属重写、日志副本排序双计及 Codex 截短累计前缀重复计数；旧聚合历史保留，新记录只采信时间线/workspace，未知不被后来账号覆盖。Claude 自动任务收归同一生命周期并传播取消，H2 原生/YAML 严格校验补齐；验收结果见最新记录。
- **历史审查与服务端边界（本地未发布）**：本轮修复无新上报时访问标识/守护明细不清理，以及网关慢正文缺少接收期限；数据所有者沿现有维护周期清理，API 正文限总计 30 秒。服务端 82 项及 Clippy 通过，未部署、schema 不变。实际审查覆盖与未读积压见最新记录。
- **独立互通复核（本地未发布）**：已补 SSR、用户态 WireGuard/MASQUE、TrustTunnel 与 v2ray-plugin，本机完整单次矩阵两轮均 140 PASS/0 FAIL，Snell 4/5 缺 macOS 参考程序。AnyTLS UDP 重复关联仍有超时，官方客户端源码对照也复现；完整单次通过不代表稳定性验收完成，详见最新记录。
- **迁移与互通补强（本地未发布）**：配置复制/删除整组撤回，整包恢复复核校验期间改动、拒绝大小写与孤立状态冲突并保留独立备份；pf 自检纳入接口 skip。独立监督抓出的实验室故障启动顺序已修正；验证设施补 TLS 慢连接隔离、严格证书与真实 SSH 用户。WebSocket 完整帧提交缺口已用带缓冲流复现并修复，最终证据见最新开发记录。
- **本轮本地未发布**：ECH 与 fake IP 守护兼容（显式开启）、UDP/QUIC 独立出口验证与逐包检查、协议状态与路由追踪；部分/空节点范围贯穿全局出口候选和停机菜单；Muse 桌面 `com.meta.endo` 与实际图标已补齐。原配置许可保持，未修改本机运行配置；验收见最新开发记录。
- **只在本机的测试数据**（均被忽略）：截图基准图 `apps/macos/Tests/SluiceAppTests/Snapshots/`（`SnapshotBaseline` 比较用）、模糊测试语料 `fuzz/corpus/`（`scripts/fuzz.sh` 用）。
- **CI**：工作流已改好，但 GitHub 账单问题让 11 月 7 日以来所有任务在 3 秒内未启动即失败；需用户在 GitHub 的 Billing & plans 处理后 `gh workflow enable CI`。在此之前发布前按 `docs/release.md` 0.2 在本机跑同样的检查。
- **需要真机确认**（本机按约定不开代理、不碰 Helper，见“验证 → 本机约束”）：
  - 本轮隐私协议：真实浏览器 ECH 与 HTTP/3 协商、公网 DNS/STUN 可达性与服务商对不同目标的 TCP/UDP 出口行为、原生 NE 运行；不能以离线夹具或静态能力说明代替真实公网结果。TCP 指纹、物理延迟、浏览器指纹及站点存储不由本机代理消除。
  - 本次未发布修复：NE 的 `includeAllNetworks` 与缺少 IPv6 设置合用、设置失败与重试、真实休眠/换网；Sparkle 安装退出到重开时 pf 持续保护；Meta 新会话的登录源 IP 与账号城市对照。
  - Helper：协议 9 的降权与出站套接字、开机启动与调用方校验、应用崩溃接管与网络保护（测试矩阵 T-80–T-82、T-84）；新 Helper 的日志轮换、系统代理例外、utun `FD_CLOEXEC`。
  - 隧道先连上游再回应用握手（vendor/ipstack）：真机上开增强模式，确认正常浏览无变慢、失败的连接立即被拒绝（虚拟机已验证，见开发记录）。
  - 网络：NE 隧道重启、配置路径同步、外部断开检测；同网卡换网 DNS 跟随；无可用 IPv6 时直连不再等满 10 秒；网关模式与局域网设备；其他程序逐个服务写 PAC 时 Sluice 最终改回。
  - 守护与 fake IP：Chrome 里 Gemini 登录不再被复核断开；Gemini 桌面应用经系统代理连 fake IP、虚拟地址表跨内核重启保留（T-85）。
  - 模板：版本与来源、改名迁移、路由、GeoSite（T-83）。
  - IPv6 跟随网络（2026-11-30）：在用户“有 IPv6 路由、没有地址”的网络上，微信图片正常加载；“内核实际状态”的 IPv6 为“网络无 IPv6，已阻断”，换到双栈网络约 10 秒后变为“经隧道”，换回后立即恢复（T-76）。虚拟机 T-87 已通过。系统扩展路径只编译过，未运行。
  - 唤醒与网络状态（2026-11-29）：真机休眠唤醒后通知里不再有成批的更新失败与出口检测失败，日志出现 `network … after sleep` 与随后的 `network online`，暗唤醒期间不做后台更新（T-17）。
  - 其他：脚本子进程能否进入沙盒（“内核实际状态”里脚本是否为“沙盒子进程”）；72 小时长跑。

## 产品定位（2026-11-20 定）

- Sluice 是**功能强大的专业网络代理软件**。主线是**自定义配置**：策略组、规则、DNS、MITM、重写等能力要完整、专业，按专业用户的需要来做。
- **智能配置是给新手的兼容选项**：规则由 Sluice 托管、随模板更新，可以取消托管，取消后就是一份自定义配置。新功能先保证自定义配置完整，智能配置只要能用、不出错。
- **导入只取节点**：不论导入什么，只得到节点；配置的分流规则都在 Sluice 里写。
- **节点全局共享**：订阅、手动节点和链路属于整个应用，不属于某份配置；配置只决定怎么分流。
- **Surge 只作参考**（2026-11-25 定）：按对 Sluice 用户的价值决定做不做，不为兼容而做。取舍清单见“规划 → 已定不做”。

## 关键设计（改动前先看）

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
- **验证设施取证**：worker deadline 自 Process.run 返回计时，冷启动不保证脚本已执行第一行；测试保留 1 秒/4 秒阈值，trap 后 ready 才证明实际忽略 TERM，未 ready 的启动最多补三次且每次仍检查超时和已知 PID 回收，至少一次必须 ready。互通共用的 TLS 监听原在 accept 线程握手，未完成握手会阻塞其他协议；改为连接各自线程握手并限时，失败连接关闭，补真实回环握手阻塞回归。TLS 1.3 是互通测试前置条件，缺少时拒绝运行，不能将环境失败记为协议失败；SSH 原写死 root，现按实际 UID 查询；不信任 USER 环境变量。
- **WebSocket 发送提交（L2）**：独立互通出现一次 SOCKS→VMess WS TLS 链路读超时，单独重跑未复现，不能直接归因。静态审查发现 frame_stream 仅 write_all 数据/控制帧而不 flush，底层允许先缓冲；应用又等回应时会互相等待。发送仍由同一帧 writer 持有，完整帧写入后在同一锁中 flush，失败退出任务，关闭沿用 shutdown；不另造计时器或改超时。用 BufStream 包裹内存双工、短数据与 Ping/Pong 先复现缓冲不提交再修复；完整回归/性能/独立互通重新验证，不把此确定缺陷与单次未复现超时混为同一证据。

### 路由持续复核、自检目录与网络实验室（2026-12-01，L3）

- **证据**：`captured_ipv6` 仅返回接管路由，Held 与替换屏障没有被 `reclaim_routes` 复核；route 查询失败直接跳过。持有的命令记录不等于系统仍保持该状态。其余协调器已有应有状态/还原逻辑，盘点应登记全部所有者而非另建判定。
- **规则**：路由应有状态仍归 sysnet 的 OwnedRoutes/Ipv6Routes；持续复核读取实际接口与 BLACKHOLE 标志，按同一预期恢复；未知不能报正常。增加只允许自有 utun、固定 IPv6 半区/屏障的 blackhole change 白名单，不放宽其他目的地。失败保留现有保护并重试，不解除 kill switch。
- **状态表**：正确→不写系统；被替换/丢失→恢复并再读确认；修复失败/更具体路由绕过→degraded；无法查询→unknown；停止→not_applicable；Captured/Held/屏障/Off 的预期由同一协调器持有记录产生。Helper 执行路由复核，NE 路由归系统，不冒充已检验。
- **归属与副本**：自检目录只收录所有者已经判定的证据，不自建网络判断；路由来自 sysnet，守护来自现有 audit/sweep；状态接口鉴权与诊断脱敏保持。新增问题代码必须同步内核、目录与应用文案。
- **系统五点与验证**：预期路由、实际查询、按预期修复、结构化自检/问题、原有 Ledger/SystemGuard 还原；用模拟路由器覆盖失败与未知、白名单边界、VM 删除阻断路由后的恢复和停止清理。实验室控制器仅接受显式隔离配置和实验室标记，生成 Linux 路由器场景并逐项核对实际条件；无隔离拓扑时只验证生成与状态机，不报告已跑真实链路。
- **断网保护盘点补充**：Helper 的 `killSwitchStatus` 原来只读状态文件，外部关闭 pf 或清空锚点后仍报开启。预期仍由状态文件与 KillSwitchPolicy 决定；Helper 在自己串行队列每两秒对照 pf Enabled 和刚成功加载后读取的规范规则快照，未知不报告生效，偏差重新加载并确认，失败保留状态与 token 继续重试。关闭或释放后停止纠正，不重新开启用户已解除的保护；Helper 重启重新加载并建立快照。新增查询不变更 XPC 协议，Bool 仅在已确认执行时为 true；VM 验证锚点清空与 pf 关闭后的恢复，不能声称可以对抗恶意 root 持续关闭 pf。
- **其余系统状态**：增强模式已接管服务的手动 DNS 由 SystemGuard 持有预期 fake DNS，网关转发由 ForwardingGuard 持有预期值；每 30 秒用既有读取/设置入口比较并确认，不增加系统命令。未知不写系统；失败保留还原 journal。会话取消后不得继续纠正；停止清理对应自检，DNS 恢复原手动设置、转发恢复旧值。应用系统代理已有 TakeoverKeeper，NE 设置已有串行确认器，保持原所有者，不另造判定。离线注入测试和 VM DNS 被替换后的恢复验证。

### 网络事实收归与外壳执行（2026-12-01，L3）

- **证据**：NE 的 `systemDNS` / `physicalSignature` 重复读取动态存储，隧道前缀只有四类；应用在内核运行时仍按 NWPath 自己认定换网。阶段 0 的代码已提交发布，CI 手动停用；外部验收阻塞不应阻止可独立验证的收归工作（本轮用户授权）。
- **规则与归属**：物理网卡、DNS、隧道识别继续只归 `policy`；NE 从 FFI 读取物理 DNS 和恢复决定。Rust 保存 NE 的上次成功观测，未知不覆盖、失联不重启，恢复或接口/路由/DNS 改变才请求恢复。应用运行时读取 `netstate` 代次，NWPath 只做内核未就绪/旧内核的后备；主网络服务来自内核结构化状态，API 不可用才用原后备。
- **状态表**：首次有效读数建立基线；未知→保持；有网→无网保留已知基线；无网→原网及换网请求恢复；同网重复不动；DNS/路由/接口变化恢复；停止清空基线，重启重新建立；睡眠仍由系统 sleep/wake 驱动。Helper 的路由修复仍由现有 `refresh_pinned` 执行，NE 仅执行内核恢复决定，设置串行确认不变。
- **副本与系统五点**：删除 NE 的动态存储及前缀判断；应用复用统一接收函数，事件/轮询丢弃旧控制代次。目标为当前物理网络，实际为 Rust 观测；纠正仍用原恢复与串行设置，失败保留并重试；停止走原 closeCore/系统还原，不新增系统命令。
- **验证**：纯状态切换、FFI 缓冲边界、Swift 解码/代次及源码唯一来源检查；全量 Rust/Swift 与 NE 编译。真实 NE、换网休眠及浏览器公网结果保留专用机边界；不操作宿主机代理、Helper 或配置。

### 全局出口与空节点范围（2026-12-01，L2）

- **证据**：`NodeScope.write` 将空选择和 nil 一起删除，Rust/Swift 对空节也读成 nil；`Router::global_options` 枚举全体出站，停机时 `Core.menuGlobalRoute` 也直接列整个节点库，均未沿用 `use=*` 已解析的范围。
- **规则与归属**：缺省范围才是全部节点；存在但为空的 `[Node Scope]` 是明确不选节点。订阅展开的 `AllNodes` 仍是作用域解析所有者，存下已解析的节点名供全局候选读取；原始本地配置用同一解析器。节点库仍完整载入以支持显式规则/策略引用，不把范围误当成删除库节点或安全隔离。全局快捷节点遵循范围，保留 DIRECT 与显式 FINAL 策略组；直接 FINAL 节点若不在范围，默认回退 REJECT（不自动直连）；旧全局选择超出新范围时失效，旧配置无范围时保持原行为。
- **状态与副本**：全部→部分→空→全部、订阅节点改名（身份不变）/消失、链路节点、配置重载与停机菜单；Rust/Swift 空节往返、`use=*` 与全局候选一致、非法旧选择拒绝，界面菜单共同读取 `menuGlobalRoute`。停机视图按本地 NodeScope/目录生成预览，运行时以内核 API 为准。相关测试后更新指南与复盘，不修改用户当前配置。

### Meta Muse 桌面应用与图标（2026-12-01，L2）

- **证据**：本机 `/Applications/Muse.app` 的 Info.plist 报 `com.meta.endo`、版本 14.1，`codesign` 同时报告该标识与 `Developer ID Application: Meta Platforms, Inc. (V9WTTPBFK9)`；现有 Muse 预设 `apps=[]`，`GuardIcon` 只经预设/条目应用 ID 读取系统图标，因此回退地球图标。
- **规则、归属与副本**：把已核实的包标识加入 `EgressGuardPreset` 与静态共享清单，沿用 `AppLookup`/`GuardIcon`，不再按名称或固定安装路径另外识别。Meta 的 Team ID 不作为全厂商守护，避免误收其他产品。旧守护经现有 Feed 对账补齐应用，保持策略/节点/IP；未安装时仍显示通用图标，未知应用不按相似名字匹配。
- **运行配置边界**：12 月 1 日后续只读复核发现现有 Muse 守护已含 `com.meta.endo`；本轮没有写入该配置。本次修的是预设、预设图标及旧守护自动补齐，不能把图标缺失当作运行时未守护的证据。
- **状态与验证**：新建/旧守护更新、已安装/未安装、静态清单一致、旧配置出口不变；扩充预设测试及本机 Info.plist 的已安装应用检查。浅深色截图核对系统图标；不修改当前运行配置或安装包。

### 隐私与协议兼容：ECH、QUIC 与出口能力（2026-12-01，L3）

- **证据与根因**：检测页截图显示延迟差、远端 TCP 栈、浏览器存储/指纹、HTTP/3 与 ECH。前四类不等于真实 IP 泄漏；本机代理不能消除物理延迟或代替浏览器管理站点数据，流式代理的远端 TCP 特征由出口决定。源码证实守护本地 DNS 把 HTTPS/SVCB 置空；UDP 只复用 TCP 检测结论，且未统一执行出口地址族约束。这是 DNS/传输能力与保护策略缺少协调，不能通过全局放行解决。
- **规则**：配置许可、协议静态能力和实际检测分别记录，不从错误文字判断。旧配置保持 UDP 默认拦截；新增 `udp=quic` 只允许 443 的 QUIC 数据，其他 UDP 仍拦截。任何守护 UDP 在发送业务数据前独立检测映射出口，必须与新鲜 TCP 检测一致、符合允许范围且不是本机地址；查询、探测、业务流全程不得退回 DIRECT。所有入口共用 `Router` 的 UDP 保护，后续数据包同样检查，地址族按守护/测得出口固定。
- **ECH**：新增全局 `ech=true`，默认关闭以保留旧配置“域名不送任何递归解析器”的约定。开启且 `local-dns=true` 时，仅向已验证的守护出口发加密 HTTPS 记录查询（固定解析器 IP，避免引导递归），按路由而非随意选出口；失败返回无记录，A 记录仍是原域名的 fake IP。只转发可保持原目标归属的 ServiceMode HTTPS 记录：移除真实地址 hints，保留 ECH/ALPN，拒绝跨域目标、AliasMode、压缩循环、截断或非法参数；不能安全表达的记录不冒充已支持。缓存属于 Router/守护实例、按节点与域名隔离，网络变化清空，TTL 不延长；SNI 隐藏仍由 fake IP 还原原始域名。系统代理不控制浏览器的本地 DNS，界面明确注明增强模式前提。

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

- **证据与根因**：本次只读核查和截图见开发记录。`Ipv6Routes::enter` 在替换前撤旧路由，失败后清空保护；NE 提前提交 `ipv6Captured` 且失败无定期重试；升级正常退出可能解除 pf；STUN 判断只管识别成功的浏览器 UDP；Muse 预设只有两个域名，未覆盖账号中心。上海定位本身尚未取得对应登录源 IP，不作为这些缺口的复现结论。
- **规则与归属**：IPv6 决定仍归 `ipv6net` / `Ipv6Routes`；替换受保护状态前先完整装上自己的 utun 上四条更具体的 `/2` 临时阻断路由，全部替换成功才撤临时阻断。替换失败保持阻断并重试，显式关闭和正常停止才清理。NE 的设置以完成回调成功为准，串行应用、代次隔离、每两秒复核，失败重试；开启 IPv6 防绕过时使用系统 `includeAllNetworks` 避免未带 IPv6 设置时绕过。升级退出保留已有断网保护，普通退出的默认动作也保留，明确解除仍尊重用户。WebRTC 判定统一在 `Router::decide_with`，原始决定、日志决定、TCP dispatch 与 UDP 都执行，不依赖进程识别，逐包检查缓存 UDP 流的后续包，标准端口覆盖 TCP，已有 TCP 嗅探结果也识别 STUN；切换开关重建直连 UDP 与标准端口 TCP 流，不让已存在的流沿用旧 Router。加密或未嗅探的非标准 TCP 协议无法保证识别，不能宣称所有流量匿名。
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

### 问题与提示：结构化上报、一份目录（2026-11-27）

- **问题的根源**：内核遇到问题只写一行英文日志或 `error` 字符串；应用用 `FriendlyError` 的 29 条关键词规则按顺序匹配，套一段固定中文，`AppEvents.statusTitle` 再把应用自己的英文日志翻成状态事件。结果：原因被先命中的规则盖掉（任何用了缓存的失败都叫“远程资源更新失败”）；规则不知道对象和数据，只能写泛泛的长说明，建议常与原因无关；事件按标题去重，同一次启动的多次下载合成 ×N，问题解决后也不消失；四处界面各自翻译。
- **内核**（`src/problem.rs`）：
  - `Code` 是封闭的原因清单，名称稳定（`fetch.no_nodes`、`config.line`…），全部列在 `resources/problem-codes.txt`；内核与应用的测试都读这个文件，任何一边多了或少了代码都过不了。
  - 在知道原因的地方分类一次：`Cause` 放进错误链（`ResultExt::cause`、`Cause::http`、`Cause::new(...).wrapping(e)`），显示文字不变，日志照旧；`classify` 取最内层的 `Cause`，再看带类型的超时、I/O、TLS、hyper 错误，从不读错误文字。下载（`ruleset::http_get_bytes` 各步、`validate_download` 的“只有说明没有节点”）、本地文件（`read_failure`：隐私保护带文件夹、文件不存在）、配置（`Config::parse` 出错时带行号，`read_config` 文件不存在）、监听（`util::listen_error` 带端口）、增强模式（默认路由、utun 冲突带网卡）都在源头标记。`Failure` 是分类后的结果（代码、状态码、行号、端口、相关名称、脱敏原文），`FetchResult.last_error`、`SetStatus.error`、`SubscriptionInfo.last_error`、`ModuleStatus.stale` 都是它，API 里仍序列化成原文（`problem::serialize_text`）。
  - 问题是状态：`Board` 按分区保存。`reload::activate` 每次用 `of_config`（订阅与模板的失败及所用缓存日期、流量用尽、到期、模块、空策略组、节点范围、缺数据库的规则）整体替换 `config` 分区，用 `of_rule_sets` 替换 `rule_sets`，规则集后台刷新后也替换；`install` 因订阅全无副本而拒绝新配置前也先替换，原因不丢。运行时状况各占一个分区（`vpn`、`fakeip`、`gateway`、`interface`、`restore`、`dns-refused:<服务器>`，后者在重载时清空）。整体替换让不再成立的问题自然消失。`GET /v1/problems` 返回全部，变化时 `/v1/events` 发 `problems`；更新订阅、重载、切换配置的错误回答带 `problem`；`sluice catalog` 输出带 `problems`（内核没运行时应用也拿得到）。内核起不来时 stderr 最后一行是 `@problem {json}`（`fatal_line`）。
- **应用**：
  - `NoticeCatalog.swift` 是唯一写提示文字的地方：`notice(for:)` 把内核问题按代码写成 `AppNotice`（标题、一句说明、一个 `NoticeAction`、字段、原文），应用自己的事件也各有一个函数（`NoticeCode` 里 `app.` 开头的代码）。`AppEvents.post` 只收 `AppNotice`，按“代码 + 对象”合并；`sync(problems:)` 把内核问题当状态同步：新的发一条，已有的原地更新，不再存在的标“已恢复”（不删、不算未读、没有按钮）。`Core.receiveProblems` 同时留一份给订阅页、菜单栏用（`problem(forSubscription:)`）。
  - 动作失败：`Core.fail(动作, error)` / `fail(动作, message:)` 发“动作未完成”，错误带内核 `problem` 时说明取该代码的文字，原文只进详情；`report` 发出通知，只有严重级（网络设置未恢复）才弹窗（休眠时不弹，同一问题一分钟内不重复）。`state = .failed` 不再自动报告，启动失败走 `failStart`。`lastActionError` 只是状态。
  - 日志只是日志：`appendLog` 不再生成事件，内核日志行也不再被解析成提示。状态事件（内核启动、代理服务端口、网络变化、断网保护开关）在发生处直接发。
  - 应用与 Helper 之间仍是字符串 RPC，会留下网络改动的回复（恢复原网络设置失败、内核 SIGKILL 后未退出）由 `SluiceHelperShared.HelperReply` 的常量写出和识别，`APIError(helperReply:)` 转成 `network.restore_failed`；接管回滚未完成（`TakeoverTransition`）直接带这个问题。增强模式预检的地址冲突带 `tun.conflict`；`SystemProxyPreferencesBusy` 对应 `app.system_busy`。
  - 只有文字的错误（旧状态字段、表单检查）经 `NoticeCatalog.explain`：有 `@problem` 行按代码写；应用自己写给人看的中文保留第一行；其余一律“操作未完成”加原文。诊断包的事件带代码（`key`）和恢复时间，兜底出现的错误能从这里补进目录。
- **文案规范**见 `docs/design-language.md`“Copy → Notices”。`NoticeCatalogTests` 检查每个代码都有条目、每条文案符合规范（标题长度、不加句号、禁用词、说明一句不超过 40 字），并覆盖本次的 GLaDOS 案例（订阅返回只有占位内容：标题“订阅「测试」未返回可用节点”，说明“已沿用 11月26日 的缓存，订阅链接可能已失效”，按钮“编辑订阅”）。

### 网络是否可用：唯一判定与后台工作闸门（2026-11-29）

- **问题的根源**：每次休眠唤醒都报一串“更新失败/超时”“出口检测失败”“网络不可用→已恢复”。原因不是被拦的应用连接（那些只进日志），而是 Sluice 自己的后台工作：订阅、规则集、GeoSite 数据库、策略组测速、守护出口检测、应用的许可证与清单拉取，各自按自己的时钟定时联网，唤醒那一刻一起到期（资源按文件修改时间算过期，应用的 `Task.sleep` 休眠期间照走），网卡还没地址就发出去，失败又一律记成“这个资源/出口坏了”，每个各发一条、恢复再各发一条。没有任何一处知道“网络是否可用”。
- **内核唯一判定**（`src/netstate.rs`）：`Offline`（没有带路由的物理主接口）→ `Connected`（有路由，未证实）→ `Online`（变化后任一到公网地址的连接成功；`util::connect_tcp*` 成功时 `note_success`，没有时监测任务每次退避 2–15 秒直连 223.5.5.5/1.1.1.1/8.8.8.8 的 443 端口，只做 TCP 握手）。物理网络每变一次或唤醒一次 `generation` 加一。唤醒在每次读状态时按休眠时钟（`asleep_so_far`）当场识别，不等监测任务的下一拍。暗唤醒读 `IOPMrootDomain` 的“System Capabilities”（无图形位）。`SLUICE_NETSTATE=off` 关闭监测（状态 `unknown`，什么都不等）；不在 macOS、测试和命令行里也是 `unknown`。
- **闸门**：`netstate::ready()` = 已证实，或已连接超过 `SETTLE`（60 秒；挡探测地址的网络不能让更新永远不跑），且不是暗唤醒。启动后与唤醒后的缓存刷新（`spawn_startup_refresh`）、订阅定时更新、规则集定时刷新（`spawn_refresh`）、策略组测速和守护出口检测循环（`spawn_health_checks`）都先等它，再错开 0–5 秒（`stagger`）。新网络重置启动刷新的重试次数。
- **失败分类**：`Attempt::begin()` 记下开始时的代次与是否就绪；网络开始时未就绪、期间变过或现在未就绪，或错误本身是本机网络层的（`AddrNotAvailable`/`NetworkDown`/`NetworkUnreachable`），就是网络的失败：`tag` 套上 `Code::NetworkNotReady`，`problem::classify` 让它优先于链里更近的超时代码。下载（`ruleset::http_get_bytes`）遇到这种失败而有缓存时，不写 `last_error`/`note_stale`、不生成 `fetch.*` 问题、不改规则集的更新时间，只标记需要重试（`network_deferred`）；用户手动更新（`ruleset::as_requested`）照常报告，代码是 `network.not_ready`，提示写“X 待联网后更新”。守护出口检测（`Guard::check`）同样：网络造成的失败不记成“检测失败”，出口保持原状（未验证的请求继续等待）。HTTP 回应了（任何状态码）就说明网络通，不算网络的失败。
- **新鲜度计入休眠**：`guard::Exit::age` = `Instant` 经过时间 + 期间的休眠时长，睡了一夜的验证结果自然过期，等网络就绪后重新验证。
- **下载超时**：每次下载最长 5 分钟（`DOWNLOAD_LIMIT`），连续 15 秒收不到数据（`DOWNLOAD_STALL`）才算超时，原来是含正文的 30 秒总时限，慢网下的大数据库会被误判。
- **唤醒续接**（`renew_after_sleep`）：先关闭睡前打开的连接，等物理网络有路由（最多一分钟，原来 20 秒），再从缓存重建，最后关闭等待期间经旧会话打开的连接。
- **应用**：`/v1/status` 的 `connectivity`（`CoreConnectivity`）是应用的依据。联网检测（`checkNetworkHealth`）在内核未就绪时不探测、不计失败；“网络不可用”提示要持续过宽限期才发（`NetworkNoticeGrace`：平时 10 秒，唤醒后约 30 秒），宽限期内恢复的什么都不说，发过才补“网络已恢复”，主窗口的横幅也只在提示发出后显示；恢复后复查守护出口时，已有“正在重新验证守护出口”的就不再另发一条。许可证、守护清单、账号额度的后台请求经 `NetworkGate.shared` 等待（内核运行时问内核，否则看物理连接并避开唤醒后 10 秒）。新增定时联网的工作一律先等 `netstate::wait_ready`（内核）或 `NetworkGate`（应用），失败用 `Attempt` 判断归属，不要再自己定时。

### IPv6 跟随网络：一个判定、双向原地切换（2026-11-30）

- **问题的根源**：微信图片加载不出来修了四次（复盘见 `engineering.md` 第 9 节）。应用按 Mac 上有没有 IPv6 地址决定走不走 IPv6，微信还用自己的 HTTP DNS 取服务器地址，DNS 管不住它。增强模式给隧道配 `fdfe:dcba:9876::1` 并接管 IPv6，在真实网络没有可用 IPv6 时让 Mac 看起来“有 IPv6”；应用连 IPv6 被拒绝（ECONNREFUSED），把它当成服务器坏了，轮换下一台 IPv6 服务器而不回落 IPv4。三处各自判断 IPv6（启动看默认路由、直连看网卡地址、网络状态看路由器），只在启动时决定一次，之后只处理“没有 → 有”。用户的网络是路由器通告了 IPv6 默认路由却不给前缀：路由表有默认路由，系统网络状态里没有 IPv6，网卡只有链路本地地址；内核换网后看到默认路由就重启并接管 IPv6，之后再也不退回。
- **规则**：Sluice 不能让 Mac 看起来比真实网络更有 IPv6（`engineering.md` 第 3 节）。
- **唯一判定**（`src/ipv6net.rs`）：可用 = 物理网卡有 IPv6 路由器，并且有链路本地以外的地址（ULA 也算，与应用一致）。路由器取服务的 IPv6 状态（路由器通告），手动配置的服务只记在全局 IPv6 状态里（`State:/Network/Global/IPv6` 的 `Router`，且 `PrimaryService` 是该服务，在虚拟机里实测）；只有路由表里的默认路由不算路由器。`Tracker`：失去立即生效，获得要连续可用 `SETTLE`（10 秒），第一次读数立即生效。直连（`util::ipv6_unroutable`）、网络状态（`netstate::signature`）、唤醒等待（`reload::renew_after_sleep`）都用它；`the_ipv6_answer_has_one_source` 扫描源码，别处再凭 `router6` 或自写地址检查判断就失败（临时放回旧写法验证过能报出）。
- **增强模式**（`sysnet::Ipv6Routes`，全局 `IPV6`）：三种状态。`Captured`：隧道带 ULA，`::/1`、`8000::/1` 与 `tun-included-routes` 的 IPv6 指向隧道，排除路由经路由器，加限定出口网卡的 IPv6 默认路由给 Sluice 自己的 IPv6。`Held`（网络没有可用 IPv6 或配置 `ipv6 = false`，且开着 `block-ipv6-bypass`）：隧道只有 `fe80::1`，两段是隧道上的阻断路由，应用立即得到 EHOSTUNREACH。`Off`（同上但关着 `block-ipv6-bypass`）：什么都不加。`follow` 读一次网络并移到应有的状态：先建立四条 `/2` 临时阻断，再替换常规路由和地址；失败保留临时阻断与未完成操作的归属，下一轮重试；成功后撤临时阻断，路由器变了也在保护下重建。链路本地地址在切换中保留，避免删除最后一个 IPv6 地址连带影响路由。启动时 `start_ipv6` 立即按第一次读数决定；之后 `reconcile_ipv6` 由维护循环每 2 秒调用一次，`refresh_pinned` 换网后也调用；不重启增强模式。`reclaim_routes` 只夺回当前接管的 IPv6 路由。netops 白名单加了 `ifconfig <自己的 utun> inet6 <地址> delete`。配置重载时 `set_ipv6_policy` 更新 `block-ipv6-bypass` 与 `ipv6 = false`，下一轮生效。状态报给 `capability` 的 `ipv6`（`captured`/`held`/`off`/`error`），“内核实际状态”显示为“经隧道”“网络无 IPv6，已阻断”。
- **配置关闭 IPv6**（`RoutePlan::refuse_ipv6`，`[General] ipv6 = false`）：有 IPv6 的网络上也是 `Held`，不再接管进隧道后拒绝。
- **系统扩展**：以前只要配置没关 IPv6 就总带 IPv6 设置。现在启动、每次物理路径变化、唤醒恢复及每两秒维护时调 `sluice_ipv6_reach`（同一个 `ipv6net`），只在网络有 IPv6 时带 IPv6 设置，变化时串行调用 `setTunnelNetworkSettings`，仅成功回调提交状态，失败保留旧值并重试。系统扩展没有阻断路由，所以“正在稳定”也算有，获得 IPv6 时立即接管；开启防 IPv6 绕行时同时启用系统 `includeAllNetworks`，避免尚无 IPv6 设置或更新失败时绕行。
- **维护循环**（`router/health.rs`）：曾只在 `watches_network()`（脚本、子网策略组、DNS 跟随网络、守护）为真时启动，没开这些功能的配置下增强模式从不修复出口路由、不夺回路由。现在始终启动：读网络环境仍按 `watches_network`，增强模式运行时（`sysnet::own_tunnel`）每轮跟随 IPv6、每 2 轮夺回路由、换网或每 15 轮修复出口路由。

### 授权流水与本地通信边界

- `server/src/entitlement.rs`：只追加 baseline、purchase、admin、extension、refund；`licenses` 是事务内重放的投影。退款跳过相应购买，保留其余购买的原 plan/mode/付款时间；管理员绝对授权编辑在其流水位置生效，批量延长是相对操作。旧快照只有前后链与当前权益一致时才转成可退款流水；无法证明的保持当前授权并标 `manual_review`，后台隐藏自动退款操作。原有 `prev_*` 仅供历史详情，不再用于退款恢复。
- `MenuBridgeProtocol.swift`、`MenuPeerIdentity.swift`、`SluiceMenuIPC`：请求/回复都按内核 audit trailer 取 PID，经 `proc_pidpath` 与 audit-token 绑定的 SecCode 校验同一外层 Sluice 包；带 Team ID 的构建还要求同团队且签名有效。重连需要通过校验的 ping 回复，不能仅凭端口名字隐藏回退图标。共用常用 run-loop 模式保持菜单展开时刷新；单消息最多 2 MiB，发送/回复有超时。
- 特权 DNS journal/锁不接受链接、非当前有效用户所有、可由组/他人写入或非普通文件，备份最多 1 MiB；内核完整写入后不覆盖发布。Helper 暂存上限 512 MiB，复制过程中尺寸变化则拒绝。`tunnel_ffi` 到工作线程退出前保持 stopping，并发 stop 等待且不误停下一代。

### 虚拟地址（fake IP）：一张表、一个入口（2026-11-26）

- **问题的根源**：fake IP 的对应表原来由 `main.rs`（增强模式）和 `tunnel_ffi.rs`（系统扩展）各建一份，只以参数交给隧道；隧道 TCP/UDP（`tun::to_target`）和 ICMP 各写一套转换，HTTP/SOCKS5 监听（含 SOCKS5 UDP）完全没有。增强模式同时打开系统代理，读系统代理、但自己先用系统 DNS 解析的应用（Gemini 桌面应用）对代理发 `CONNECT <fake IP>`，假地址被原样交给节点，永远没有回应。表只在内存里，内核重启后旧地址在所有入口都失效；路由也不检查目标是不是假地址。
- **设计**：
  - `src/fakeip.rs` 的 `Pool` 是唯一的表，增强模式运行期间 `fakeip::install`（`Installed` 释放时写回并卸下），`FakeDns` 只负责回答 DNS、从它分配。地址按最近使用回收（DNS 回答和连接都算使用，顺序用递增序号，不按毫秒），每 30 秒把有变化的表写到配置所属用户缓存的 `fake-ip.tsv`（`resource_cache::atomic_write`，root 内核以该用户身份写；读回只认同一网段、普通文件、不跟随符号链接，坏行跳过）。使用记录只在距上次写入超过 10 分钟时才算变化，避免稳定使用时反复整表写入。没有安装时网段不算 Sluice 的（可能是其他程序的隧道）。
  - `Router::destination`（`src/router/destination.rs`）是唯一的转换：fake IP 换成域名；表里没有的用握手里的名字，没有名字就拒绝；真实 IP 而握手名字属于守护（含伴随地址）或 MITM 的，换成名字；其余原样。所有入口（隧道 TCP/UDP、ICMP、HTTP CONNECT、HTTP 绝对 URI、SOCKS5 CONNECT、SOCKS5 UDP、系统扩展里的监听）先调它；`decide_with`、`decide_logged`、`dispatch_with`、`route_udp_decision_with` 再调一次（幂等），入口遗漏也不会按假地址路由。`Router::needs_name` 告诉入口要先读名字。
  - 最后一道：`Router::refuse_fake_dial` 在 `open_as`、`open_udp`、`echo` 拒绝任何发往已安装网段的连接（`dial_refused` 计数，正常应为 0）。
  - SOCKS5 UDP 目标被改写时（fake IP、守护名字），该目的地单独一条关联，回包地址改回客户端用的地址。HTTP 绝对 URI 指向 fake IP 时，`Host` 写成域名。
  - 状态：`capability` 的 `fake-ip`（`persistent`/`memory`/`off`，应用显示为“虚拟地址表”，`memory` 标黄），`/v1/status` 的 `fake_ip`（条目、读回、按名字恢复、拒绝、最后检查拒绝、回收次数）。
- **行为变化**：代理入口读名字的条件与隧道一致（守护的 443/80、配置的 `sniff-tls`/`sniff-http` 端口、MITM 可能匹配的端口、表里没有的 fake IP）；经代理连接真实 IP、握手名字属于守护或 MITM 的，改为连接那个名字（原来只有隧道这样做）。

### 内核降权（第 1–4 步已实现，第 5 步在本机虚拟机验证了 T-86）

**现状**：Helper 以 root 运行整个 `sluice run`，协议解析、订阅与模块下载、MITM、规则全在 root 下。真正需要 root 的只有：创建 utun（`tun::create`）与 `ifconfig`；增删路由（`sysnet` 里的 `route`）；改系统 DNS（`scutil`/`networksetup` 与 DNS journal）；网关模式的 `sysctl` IP 转发和在局域网地址上监听 53 端口；看到其他用户进程的套接字（`process::sees_all_processes`，进程规则和守护的 `sweep`）。断网保护（pf）已经在 Helper 里。

**目标**：把内核拆成两个进程，都由 Helper 启动。
- `sluice netops`（root）：只含上面这些操作，经 socketpair 接收**白名单命令**并逐条校验：路由只能指向它自己建的 utun，或者是物理网卡上带 `-ifscope` 的默认路由；DNS 只能设为 fake-IP 段里的地址或恢复 journal；IP 转发只在配置开了网关模式时开；套接字清单只返回五元组和 pid/路径。它持有系统状态，内核崩溃时由它恢复路由和 DNS（比现在更稳：恢复不依赖崩溃的那个进程）。
- `sluice run`（配置所属用户）：其余一切。utun 的文件描述符、53 端口的监听套接字和内核自己出站用的 TCP/UDP 套接字由 netops 创建后经 `SCM_RIGHTS` 传过来。
- 复用 Rust 现有代码：`sysnet` 的命令改经一个 `Privileged` 接口调用，root 时直接执行（今天的行为），降权时发给 netops。Swift Helper 基本不变，只是启动这一对进程。

**分阶段**（每步都能单独发布，行为不变的先做）：
1. ✅ `src/privileged.rs`：`sysnet::sh` 把改动系统的命令（`privileged::is_change`：`route add|delete|change`、`ifconfig <utun> …`、`networksetup -set…`、`sysctl -w`）交给 `privileged::exec`，读取照旧在本进程（`sysnet::run_local`）。没有连接 netops 时直接执行，行为不变。
2. ✅ `sluice netops --fd <n>`（`privileged::serve`，长度前缀 JSON）逐条按 `privileged::check` 白名单校验后执行：路由只能指向它自己建的 utun 或带 `-ifscope` 的接口，不改未限定网卡的默认路由，必须 `-n`；`ifconfig` 只能给自己的 utun 加 IPv6 地址；DNS 只能设为地址或 `Empty`；`sysctl` 只能改两个转发键。`sluice run --privileged-fd <n> <配置>` 连接后全部特权操作走 netops。用真实二进制验证过拒绝路径（`/bin/sh`、未限定默认路由被拒，非 root 建 utun 失败），未在 root 下端到端跑过。
3. ✅ 文件描述符传递（`SCM_RIGHTS`）：`OpenUtun` 由 netops 建好并配置 utun 后把描述符交给内核（`tun::create` 用 `raw_fd`），netops 自己也保留一份；`BindUdp` 只给 53 端口（网关模式 DNS）。
4. ✅（2026-11-28，单元测试通过，未上真机）接入 Helper：
   - **启动**：Helper（协议 9）运行 `run --as-owner <配置>`。`privileged::prepare` 在 `main` 一开始、任何线程之前判断：配置属于普通用户时本进程成为 netops（root），以 `run --netops-child <uid> <配置>` 启动内核本体（不能 fork 后直接继续：CoreFoundation 在 fork 后不能用，所以重新 exec）。暂存的内核是 root 的 0500，用户执行不了，所以子进程先以 root 起来，第一件事 `become_user`：`initgroups` 保留用户的组，有效组设为 `CORE_GID`（1397506885，系统里没有这个组），再 `setuid`，确认 `setuid(0)` 失败；设好 `HOME`/`USER`/`LOGNAME`。描述符 3 是通道，4 是只有 netops 持有写端的管道（netops 被 SIGKILL 时内核读到 EOF 立即退出）。netops 转发 SIGINT/SIGTERM/SIGHUP 给内核，等通道关闭后收尸，退出码与内核一致。配置属于 root、或旧 Helper 不带 `--as-owner` 时照旧整个以 root 运行。
   - **DNS 恢复记录**：`/var/tmp/sluice-dns-backup` 必须属于 root（Helper 的恢复只信 root 的文件，放宽就能被普通用户伪造）。降权内核经 `sysnet::journal` → `JournalOp`（`Lock`/`Read`/`Write`/`Clear`）让 netops 读写，netops 持锁到退出，写入前检查每行都是服务名加地址。
   - **崩溃恢复**：netops 的 `Ledger` 记下内核加过、还没删的路由（按协议族、`-ifscope`、目标）和改过的转发开关（第一次改之前的值）。通道关闭后 `Ledger::undo` 依次恢复 DNS（按恢复记录）、转发、路由，最后才关 utun。以前 root 内核崩溃时带 `-ifscope` 的默认路由和例外路由会留下，现在由 netops 删除。
   - **只有 root 能读的**：其他进程的套接字、路径（`process::Query`，`process::sys` 在连着 netops 时经它读，失败时退回只读本用户）和 raw ICMP 套接字（`Op::RawIcmp`，非 Echo 的直连 ICMP 查询用）也经 netops，所以降权后进程识别、守护的 `sweep` 和 ICMP 行为不变。
   - **出站套接字**（2026-11-28 在虚拟机里查明）：开着隧道时，macOS 的“本地网络”隐私拒绝普通用户进程自己建的套接字主动连接局域网地址（`EHOSTUNREACH`），并把它记在 SluiceHelper 名下，守护进程无法弹出授权；判定按建立套接字时的身份，root 建的套接字交给用户进程使用不受限。实验用 LaunchDaemon 下的小程序，开着隧道：501 自己建的套接字发往 192.168.64.1 失败；root 建好再降为 501，或传给 501 进程，都成功；`responsibility_spawnattrs_setdisclaim` 无效；不开隧道全部成功；发往外网、监听接入、回包给来访的局域网客户端都不受影响。所以内核的出站套接字一律由 netops 建（`privileged::egress_socket`、`serve_sockets`），走描述符 5 的单独通道和线程，不被路由命令、进程查询拖住；netops 只建空的 TCP/UDP 套接字，不接受地址或选项，绑网卡和连接由内核做。`util::egress_socket` 是唯一的建立处（`connect_tcp_addresses`、`udp_socket_std`）。不按“哪些地址算局域网”分流：苹果没有公开判定规则，猜错就会悄悄失败。监听套接字仍由内核建。新增出站连接必须经 `util::egress_socket`（或其上的 `connect_tcp`/`udp_socket`），不要直接 `TcpSocket::new`/`UdpSocket::bind`。
   - **断网保护**：pf 规则拦 uid ≥ 501，降权内核自己连代理服务器也会被拦，所以按组放行：`TunnelOwner.core(launched:)` 读出 netops 子进程的有效组，等于 `SluiceHelperInfo.coreGroup` 且系统里没有这个组才在规则里加 `pass … group <gid>`；utun 要 netops 和内核本体持有同一块才放行。
   - **其他**：`/v1/status` 的 `pid` 改报 `privileged::launcher_pid()`（netops 的 PID），应用接管 Helper 内核时比对的 PID 仍一致；`start_tun` 在连着 netops 时不再要求 root；`capability` 的 `privileges` 自然报 `user`。
5. 未做：真机验证（测试矩阵 T-86 与 S 系列）：两个进程的账户与组、增强模式、换网、休眠、网关模式、断网保护放行与拦截、kill -9 内核本体与 netops 后的恢复、旧 Helper 搭配新内核。

**风险**：NE 后端不受影响（扩展本来就不是 root）。旧 Helper 搭配新内核时回退为 root 运行（`capability` 报 `root`，诊断里看得到）。没有真机跑过的地方：`initgroups` 在 Helper 的 launchd 环境里是否成功、pf 的 `group` 是否按套接字的有效组匹配、netops 的恢复是否在 Helper 10 秒的 SIGKILL 期限内完成（内核自己有 8 秒退出期限，netops 恢复只在内核没恢复时才做）。旧版 root 内核写进用户目录的缓存和配置按原有逻辑已归该用户所有（`resource_cache`、`reload` 的 `fchown`），降权内核应能照常读写，但没有在真机上逐一核对。

### JavaScript 脚本

- `src/script/`：两个工作线程、256 项有界等待队列；每次新 Context，异常/超时/内存/取消或残余 pending job 后重建 Runtime。普通 32 MiB、NE 16 MiB，栈 512 KiB；每 worker 最多约 4 MiB 的内存字节码缓存，按路径和 BLAKE3 键控，源码用 Arc 共用，不加载外部字节码。`sluice run` 时脚本在 `sluice script-worker` 子进程（降权、纯计算沙盒）里执行，经 `script::worker` 的 `Bridge` 访问内核；NE 或子进程起不来时在进程内执行。
- HTTP 处理在 `mitm_script.rs`：URL/Map Local → 请求脚本 → 头/正文重写 → 路由；响应脚本 → 响应头/正文重写。超限响应重接已读帧和剩余流，保留原始编码；脚本返回的非法补丁原子回退。显式 abort 用服务错误关闭 HTTP/HTTP3，并保留 `HttpExchange.scripts`。
- `$httpClient` 先解析/校验目标与每次重定向，保留原域名参与分流，用任务内 pin 把实际连接固定到校验过的 IP；显式策略先经 `Router::resolve`。`ConnInfo.internal`、script::INTERNAL 与 DNS BOOTSTRAP/PROXY_ENDPOINT 一起阻止重入。测试出站流在 cfg(test) 下替换成 duplex，不能用于生产。
- 持久化按脚本路径隔离，使用 profile-owner 的资源缓存写入机制；一个执行里的写入在结束时合并原子保存。通知跨 router 热重载保留最近五十条，应用连接与隐藏窗口补取共用 ID 去重；应用退出后不依赖 osascript。cron 绑定 router 的停止令牌，用本地墙钟跳过睡眠错过的触发。
- 应用 `Scripts.swift` / `ScriptsView.swift`；配置开关写回配置，模块脚本开关只在内核运行期间继承。有限的 `$sluice`/`$surge`/`$httpAPI` 范围以用户指南第 7 节为准。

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
- 实现：`subscription::merge_node_library`（`reload::build_inner`、`catalog`、`nodes` 三处调用）、`node_library`（只许三段、只许 relay、链路每跳都是节点）、`AllNodes`（按订阅、手动节点、链路的顺序列出范围内的全部节点，链路按最后一跳描述，用来过滤和归地区）、`Config::node_scope` / `library_chains` / `node_scope_missing`。模板的 `include-all-providers` 和 `use=*` 都展开成 `ALL_NODES`。导入时为 `dialer-proxy` 生成的链路才会顶替对应节点出现在组里（链路名就是节点名），节点库的链路和配置里自己写的 `relay` 组不会。
- 模板组的 `include-all-providers` 扩展为节点范围内的全部节点，手动节点和链路也算；地区先看已确认的出口，没有再按名称；链路按最后一跳。勾选过、但已从订阅里消失的节点忽略，数量报给应用用来提示。
- 运行中的内核载入全部订阅，每条按自己的间隔后台更新；`/v1/subscriptions` 返回全部订阅。下载缓存按地址和 User-Agent 共用（已是这样）。
- **导入只取节点**：节点列表、分享链接、Clash 或 mihomo YAML、Surge、sing-box 都只解析节点。完整配置取 `proxies` 和 `proxy-providers` 的节点，provider 的节点算在这条订阅名下（内部引用 `@订阅/provider名/节点`，界面显示原名），载入时下载，不变成单独的订阅。`dialer-proxy` 指向同来源的节点时生成链路节点，指向来源里的策略组时跳过并写明原因。参数分级规则不变。CLI：`sluice import-nodes <来源>` 取代 `import-profile`；`detach-profile` 只用于智能配置取消托管；`smart-profile` 不再需要订阅参数。
- 导入实现：订阅载入时，完整配置的 provider 由 `provider_nodes` 下载并注册为 `@订阅/<provider>%2F<节点>`（`SubscriptionNode.name` 仍是原名），不跟随 provider 自己的 provider；`apply_dialers` 把 `dialer-proxy` 变成订阅内的链路：`@订阅/节点` 成为 `relay`（前置在先），节点本身改名为 `@订阅/节点#direct`，前置不是本来源的节点（是来源的策略组）或成环时跳过并写明原因。以前普通订阅里的 `dialer-proxy` 会被忽略、节点直连，这是一个已修的正确性问题。粘贴的节点由 `subscription::manual_nodes`（CLI `import-nodes <文件|->`，输出 JSON）转成节点库的 `[Proxy]` 行和链路，节点本身保留为“名称 直连”，名称去掉 `=`、`,` 并去重，重名时链路的前置指第一个。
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

- 应用数据层：`NodeLibrary.swift`。纯函数部分：`contents`、`takenNames` / `nameProblem`（名称对节点库和所有配置的策略组、配置自带的节点和订阅都唯一）、`addingSubscription`（地址加 User-Agent 相同就用已有的）、`addingNodes`（重名加编号，链路跟着改跳）、`editing`（配置里的组成员、`use=`、subnet 的网络策略、规则、`[Node Scope]`）、`editingLibrary`（定义和链路的跳）、`impact`（受影响的组、会变空的组，以及挡住删除的规则和网络策略）、`chains(through:)`。`Core` 扩展：`addLibrarySubscription`、`addManualNodes`（经 `sluice import-nodes`）、`renameLibraryItem`（全部配置一起改，任何一份保存失败就全部撤回）、`removeLibraryItem`（规则、网络策略或链路还在用时拒绝，请用户先改）、`libraryImpact`；`Core.saveProfileText(_:_:expected:choices:)` 保存一份配置并按映射迁移已选节点（当前配置经内核校验并重载，其他直接写文件）。
- 删除时，规则、subnet 组的网络策略直接用到它就拒绝，不会替用户删规则或改路由；组里的成员和 `use=` 会被去掉，变空的组在确认时单独列出。

**已删除**（2026-11-21）：导入完整配置窗口、跟随来源与“完整导入”类型；订阅库第一版的引用写法、存入开关、移入、合并、撤销和窗口；外部来源的托管展开（`import-groups`、`SUBSCRIPTION-RULES` 只留给 Sluice 模板）；完整导入时转换 Surge、sing-box 的组、规则、DNS、重写、MITM 的代码（`singbox_profile.rs` 和 `profile_import.rs` 的对应部分）；`= library` 引用；只比较组和规则的 `import_compat.py`、基线和每周工作流（改为节点级对照）。

**会被用户察觉的行为变化**：完整导入不再跟随来源更新组和规则；所有订阅都在后台更新。写进迁移通知和发布说明。

### 导入、模板与兼容（改代码时对照）

- **托管展开**（外部来源的托管已删除，现在只用于 Sluice 模板）：`[Subscription]` 的 `import-groups=true, import-rules=true`，`[Rule]` 里的 `SUBSCRIPTION-RULES,<名称>[,skip=<id>|<id>]` 标出上游规则位置。每次载入时在 `subscription::expand` 里展开；上游 FINAL 取代本地最后一条 FINAL。
  - 本地覆盖：本地写同名组 `@来源/group/X` 即覆盖上游组（`import_group_defs` 跳过上游的）。规则用稳定 ID 停用（`profile_import::rule_id`，按规则原文计算）。
  - 停止跟随：`profile_import::detach`（CLI `detach-profile`），应用里迁移选择记录（`SelectionFiles.rename`）。
- **转换核心只有一份**：`profile_import::convert_rules_with_ids`、`subscription::parse_group_defs_report`，导入时和运行时都用它，保证两边结果一致。
- **智能配置**：`[Subscription]` 带 `template=true` 的来源只提供组和规则，`include-all-providers` 取本配置其他订阅（`source_groups_context`）。
  - 模板在 `resources/templates/smart-{cn,global}.yaml`，由 `scripts/templates.py` 从同一份定义生成（不要手改，CI 跑 `--check`），内置在内核里；独立于应用版本发布在 `https://sluice.top/downloads/templates/`，每 6 小时检查（`subscription::TEMPLATE_CHECK_SECS`，与订阅间隔无关）。下载的模板必须用发布（Sparkle）密钥签名，只含组、规则和 `x-` 锚点（`ruleset::verify_template`），版本（`# sluice-template-version:`，`yyyymmddNN`）不低于内置模板和本机已接受的版本（`<url>#version` 缓存，防止重放旧模板回滚规则）。载入结果经 `SubscriptionInfo.template`（版本、来源）报给应用。
  - 组改名或合并写 `# sluice-template-renames: 旧=新`（`ruleset::template_renames` → `Config::template_renames` → `Router::follow_renames`）：旧组的选择带到新组，新组已有选择时不覆盖；旧组仍存在时不迁移。本地覆盖旧组的 `@Sluice 模板/group/旧`：内核在 `TemplateStatus.renamed_overrides` 报告（模板没有旧组、有新组，本地有旧组的版本、没有新组的版本），应用 `Core.followTemplateRenames` 用 `PolicyChanges.followingTemplateRename` 把它和全部引用改成新组名后保存，每次启动每个改名只试一次。
  - **分组原则**（2026-11-26 定）：按流量对出口的要求分组，不按网站类别；一个组只有在用户确实会为某个原因切换、且切换真的改变那部分流量时才保留。现在是默认出口、AI（首选 `smart` 组“AI 自动”，排除香港、中国与高倍率，按网站固定出口）、流媒体（拒绝 YouTube 的 UDP 443）、社交（含 Telegram IP 段）、回国（仅 global）、广告拦截（默认直连）。TikTok 拒绝香港却放在流媒体，这类特例以后再定。
  - GeoSite：带 Sluice 模板的配置在没写 `geosite-db` 时用 `sluice:geosite`（`ruleset::sluice_geosite`）：模板目录里签名的 `geosite.dat`，取不到或校验失败回退到 MetaCubeX；正文更新失败时旧正文按它当时的签名（`#accepted`）继续有效。
  - 发布：`scripts/publish-templates.sh` 先 `templates.py --check`，再用要发布的 geosite.dat 跑 `scripts/check-templates.py`（`sluice route` 逐个核对两套模板的已知主机，失败则什么都不发布），最后签名 geosite 与模板；部署是复制 `downloads/templates/`，见 `docs/release.md`“只更新智能配置模板”。
  - 没有节点的模板组在 `prune_empty_template_groups` 去掉。
  - 地区组带 `sluice-region`：已确认出口的节点按 `<配置>.conf.node-regions.json` 归类（`Config::node_regions`），否则按名称。
- **兼容策略**（2026-11-27 改）：订阅节点以 mihomo 为准，只有两种结果：和 mihomo 一样使用，或者“暂不支持”并说明原因，不悄悄降级。`resources/mihomo-node-options.json` 是 mihomo 各类节点读取的参数（由 `scripts/ci/mihomo_options.py` 从其源码生成，每周检查）。`yaml_nodes::import` 对每个键：Sluice 读取的交给 `proxy`；等价默认值不计；性能参数（`is_degradable_option`、`DEGRADABLE_NESTED`）不使用并报告；mihomo 不读的去掉并报告（`node-ignored:<键>`，`kept` 的 `SkippedNode`）；mihomo 读而 Sluice 不支持的、以及无效取值让节点跳过，`failure_key` 报错误最先点名的参数（选项表内的项写作 `表.键`）。选项表内同样按 `NESTED` 判断。分享链接由各解析器读取，`Query` 记录读过的参数，没读的报告（空值和 `none` 不算），不支持的取值报错；`[Proxy]` 行在订阅里经 `config::parse_subscription_proxy` 忽略并报告未知参数，配置文件自己的行仍严格检查；sing-box 出站保持严格（sing-box 本身拒绝未知字段）。策略组仍按 `subscription::GROUP_COSMETIC/GROUP_DEGRADABLE` 分级。
- **原生与外部程序的分界**（2026-11-28 定）：订阅里常见、协议稳定可互通验证、需要和 Sluice 深度配合（UDP、测速、出口守护、链路、复用）或影响新手默认体验的协议和传输，原生实现并与真实服务端互通验证；小众或私有协议、完整组网系统（tailscale、zerotier、easytier）、变化快的对抗性混淆和用户自己的程序，不原生做，由外部程序节点（`src/external.rs`）接入，订阅卡片对“暂不支持”的协议提示可用其客户端作外部程序节点。是否从外部程序升级为原生，看“导入兼容”上报的数量，有相当用户在用才做；组网系统默认一直走外部程序。
- **兼容上报**：`# sluice-import-issues:` 的键由 `subscription::issue_key` 生成，只含族名和字段名。应用上报为 `import-compat`，后台在“报告 → 导入兼容”按键汇总（`/v1/admin/import-compat`）。
- **订阅库第一版**：已删除（第 6 步）。只留 `SubscriptionLibrary.swift` 里读旧文件的 `entries(in:)`、`isReference`，给升级迁移用；内核遇到 `名称 = library` 直接报错，提示打开 Sluice 迁移。
- **模板组的说明**：`GroupDef::note`（只在载入时设置，不解析）。`prune_empty_template_groups` 发现一个原本按地区组选择的模板组（如 AI）的地区组全被去掉时，标记 `regions-unavailable`；经 `/v1/policies` 和 `sluice catalog` 的 `note` 字段到应用，`PolicyGroup.noteText` 在策略页组卡片上显示。
- **Hysteria v1**：`src/hysteria.rs`，协议版本 3，按上游 v1.3.5 `core/cs` 实现；控制流在连接存续期间保持打开，每个 UDP 会话占一条保持打开的流。xplus 混淆与 Hysteria2 的 Salamander 共用 `salamander::Salamander`（`Scheme::XPlus`）。速率在配置里以 Mbps 保存（`hysteria::parse_rate_mbps` 读 `50`、`100 Mbps`、`1 Gbps` 等）。
- **订阅里跳过的节点**：解析失败或无法构建的条目记为 `subscription::SkippedNode`（名称、原因、上报键；`kept` 为真的是照常使用的节点上去掉的一个参数），经 `SubscriptionInfo.skipped` 出现在 `/v1/subscriptions` 和 `sluice catalog`，按订阅过滤后再列出。跳过节点的上报键由 `yaml_nodes::failure_key` 或 `subscription::key_from_error`（文本行、分享链接、sing-box）生成，只含协议名或参数名。应用 `SkippedNodesRow` 显示，`ReportCenter.submitSubscriptionIssues` 自动上报键的计数（`format:subscription`），后台在“导入兼容”里与导入问题一起汇总。
- **节点选择**：`<配置>.conf.selections.json` 按组名；`<配置>.conf.selection-nodes.json` 按服务器身份（`Router::node_identity`），节点改名后仍能选回。

## 验证

### 测试命令

- 提交前跑与改动相关的测试，常用命令见 `AGENTS.md`“构建与测试”。性能对比 `python3 -I scripts/perf-check.py`（基线在 `scripts/perf-baseline.json`），长时间运行 `cargo bench --bench soak -- --minutes <分钟>`（只用 127.0.0.1；跑长的时候把 `soak` 二进制复制到临时目录单独运行，避免占住 Cargo 的构建锁）。
- 导入与节点库相关的内核测试：`cargo test --lib -- profile_import subscription:: yaml_nodes rule:: config:: dns::tests mrs:: geosite ruleset::tests::templ reload::tests::a_renamed hysteria salamander tuic`；应用 `swift test --filter 'NodeLibrary|NodeScope|SubscriptionSkipped|PolicyGroupNote'`。
- 用真实内核的应用测试（`NodeLibraryCoreTests` 等）找 `SLUICE_CORE` 或 `target/release/sluice`，都没有时跳过：在 `apps/macos` 里 `SLUICE_CORE=$PWD/../../target/debug/sluice swift test --filter NodeLibrary`（内核先 `cargo build`）。
- mihomo 节点对照：`brew install mihomo`，`python3 -I scripts/ci/fetch_compat_corpus.py scripts/ci/node-compat-corpus.json <目录>`，再 `python3 -I scripts/ci/node_compat.py <目录> <工作目录> --baseline scripts/ci/node-compat-baseline.json`（退出码 1 表示有新差异，整批约 3 秒）。结果与基线的说明见 `docs/test-matrix.md`。
- 真实 GeoSite 路由抽查：`sluice smart-profile` 生成配置后用 `sluice route <配置> <主机>`。
- 看质感：`SLUICE_RETINA_SNAPSHOTS=<目录> swift test --filter PageSnapshotTests` 导出原始分辨率截图；悬停看 `sheet-interaction-states`。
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
- **本机已没有 codex CLI**（2026-11-27 确认），`review/diff.sh` 会立即失败；`review/last-reviewed` 仍是 `3ab1c6b`。之后改为人工审查：2026-11-27 审完 `3ab1c6b..53b7b8d` 中的高风险部分（Helper、Tunnel、菜单 IPC、内核路由与守护、服务端），其余进度见“规划 → I 第 3 项”。
- **codex CLI**：ChatGPT.app 自带一份（`/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex`，2026-11-27 为 0.171），`run.sh`、`diff.sh` 先找 PATH 里的 `codex`，没有就用它。`diff.sh` 按 `JOBS`（默认 4）并行跑分片。2026-11-27 对 `3ab1c6b` 以来的改动分出 33 片，33 片同时启动后很快用完账号额度，只审完 D16、D28、D33（无发现）；用户决定先不跑，太费额度。以后继续：`JOBS=2 zsh .codex-brief/review/diff.sh 3ab1c6b`（已完成的分片会跳过）。
- 方法不变：按约 4 千行分块，界面、展示、CI 脚本、网站、打包看正确性，内核、服务端、Helper、Tunnel、菜单 IPC 还要看安全边界；每条发现读代码核实后再改，改完跑相关测试，并和审查开始前的提交对比失败清单。

## 规划

### 进行中与待做（按优先级）

- **2.1.8 已发布**：两份原生安装包、官网与签名更新源已上线；用户已接受本版未验证项，继续安排真实网络与系统扩展验收。服务二进制复用，账户服务已重启载入 Muse，网关未重启；后续按需安排专用机验收。发布前在专用机复核 Helper 的一次授权、修复后继续接管（T-11、T-62–T-63、T-84），以及新版本提醒（T-27）；不在日常使用的本机安装 Helper 或接管网络。

**K. 工程体系与架构演进**（2026-11-30 定，最高优先级；目标与阶段验收见 `architecture.md` 第 5 节，流程见 `engineering.md`）。用户要求从根本上、全局上解决反复出现的问题，并把流程固定下来。按阶段推进，上一阶段验收后再开始下一阶段：
1. **阶段 0 止血**：IPv6 根治与维护循环已提交并随 2.1.8 发布；开发规范、架构文档与发布门槛已成文。CI 的付款/消费限额阻塞已取得 GitHub 注解证据，仍需账户处理后启用并验收。
2. **阶段 1 盘点与收归**：四处已核实的副本已收归并加源码检查：应用网络变化读内核事件/代次，NE 物理 DNS 与恢复判断读 Rust FFI，隧道前缀副本删除，主服务运行时读鉴权状态。其余全仓任务启动条件、还原与后端差异仍按 `engineering.md` 第 10 节盘点，不能以四处收归代表全面盘点完成。
3. **阶段 2 网络实验室**：macOS VM 的 DNS/断网/恢复最简与守护双配置 16 项已通过。Linux 路由器控制器、客户端握手与场景矩阵已实现（`scripts/network-lab`），具备 dry-run、只读部署预检、双端标记、会话归属、真实条件核验、先 baseline/core_ready 后造故障、同内核撤回恢复和失败清理；默认与本轮隔离测试不修改宿主机网络。Linux 真实拓扑未配置、矩阵未执行，待专用 LAN 与管理通道；T-86/T-87 保留独立自动入口，不冒充它们已迁入实网拓扑。
4. **阶段 3 协调器与自检**：自有路由、DNS、网关转发已对照实际状态并确认；Helper pf 每两秒持续复核，系统代理沿用 TakeoverKeeper，NE 沿用串行确认器。内核结构化自检与问题、诊断持久化、停止取消、规则集任务退休及故障测试已实现。实际 VM 验收与边界见最新记录；不把既有状态缓存或意图文件当自检通过。
5. **阶段 4 后端一致**：`engineering.md` 第 3.2 节能力表已补齐代码路径与明确差异，NE 路由/ICMP/局域网权限等实际效果保留专用机验收，不以编译通过代替运行一致。
6. **阶段 5 真机积压清零**：“当前状态 → 需要真机确认”逐项在专用机验证。
7. **新功能照常开发**（用户 2026-11-30 决定）：不暂缓核心路径以外的新功能；按 `engineering.md` 第 11 节，每个新功能写明怎么验证，触及核心路径的改动没有对应的自动测试不合入。
8. **IP 泄漏验证**：前述代码缺口已修，逐步故障注入和 T-87 路由连续采样通过；继续在专用机验证 NE 与 Sparkle 全流程，并取得 Meta 新登录的源 IP 以区分路由与定位问题。公网条件不成立的虚拟机检查不得记为通过。

**I. 全面优化**（2026-11-27 定，完成的部分见“已完成的规划”）：
1. **代码审查的其余部分**：`3ab1c6b..53b7b8d` 的高风险部分已审（5 条发现全部修复）；`53b7b8d` 之后的内核改动看过 `yaml_nodes`、`subscription`、`guard`（无新发现，节点导入的问题由 mihomo 对照找到并修复）。本轮进一步语义复核 sysnet/规则集生命周期、后台联网入口、Helper 自检、配置迁移、WebSocket 及实验室脚本并修复实际发现；原约 2.7 万行的其余历史审查积压仍按“验证 → 代码审查”分块继续，不以 143 文件调用登记证明全部完成。
   - 上轮定位的 Token 归属重写、ClaudeDesktopRestore 停止后工作与 H2 校验已在本轮修复并验证；历史积压的其他未读部分仍须逐块审查，不以三项修复代表清零。
   - 本轮完成访问统计/守护存储清理、网关正文接收及脚本 HTTP/MITM 生产边界复核，修复保留期与正文时限两项；后台渲染只抽查入口/对话框/报告与审核，不宣称整份 admin.js 或所有服务端历史已审完。
   - 协议缺口已从六类缩至 Snell 4/5 两类；继续在独立 Linux 环境复测 AnyTLS UDP 重复关联，官方客户端源码对照也失败的证据保留，尚未确定参考实现/系统环境根因，不以重跑通过结案。
2. **恢复 CI**：被 GitHub 账单挡住，见“当前状态”。
3. **长时间运行**：11 月 27 日曾记载启动 24 小时长跑，但本轮只读核对没有找到所记 `~/Library/Logs/Sluice/soak/` 目录，不能声称仍运行或已有通过结论。当前两分钟回环 66,938 连接、0 失败、无持续资源增长仅是短测；24/72 小时仍需实际运行并保留源码/二进制身份及完整结果。没有遗留无人管理的后台长跑。
4. **需用户决定**（涉及界面结构与产品取舍，按约定改界面前先征得同意）：窗口结构（规则集、DNS、MITM 是否回到主窗口）。新手引导、可选扩展、守护使用统计已于 2026-11-28 完成。
5. 本机做不了：内核降权第 5 步（真机验证）、Developer ID 签名与公证（需专用测试机和开发者账号）；支付回调（需支付服务商账号）。

**J. 节点兼容**（2026-11-27 定：保留自有内核，只导入节点，以 mihomo 为参照；规则见“关键设计 → 兼容策略”）：
1. 按后台“导入兼容”的上报数量逐个实现“暂不支持”的协议和参数，每项与真实服务端互通验证。
2. 可选：外部代理程序（用户自己接的程序作为本机节点，兼容由用户负责）。

**H. 真机验收**（需要一台没有其他代理软件的 Mac）：
1. 在专用机上验收 T-83（模板）、T-84（登录前断网保护、注入拦截、调用方校验与辅助程序更新、Sparkle 更新）、T-85（Gemini 桌面应用与虚拟地址表），两种辅助程序安装方式都走一遍更新流程。
2. “当前状态 → 需要真机确认”的其余各项，加上测试矩阵 S-01–S-05（NE/Helper、通知、睡眠和远程更新）。安装新版 Helper 后复核回环规则、Gemini 登录、DeepSeek Harness 启动和换网恢复。
3. 邮件守护“异常/无数据”：原因未确认。已知邮件预设匹配 `com.apple.webkit.networking`（Safari、邮件和所有内嵌网页共用的网络进程），Safari 的流量也会被这个守护接管，需要新版运行后看真实状态再定。

**G. 工程质量的剩余项**：
1. **内核降权**（设计见“关键设计 → 内核降权”）：第 4 步已完成，断网保护已拦住 root 与系统账户（2026-11-28），T-86 在本机虚拟机通过；还要验证换网、休眠、网关模式（S 系列，需真机）。ICMP 不在 pf `user`/`group` 条件的范围内，断网保护不拦。
2. **商业闭环**（暂缓，用户 2026-11-25 决定）：支付回调，取代管理员在后台手动确认付款。

**D. 真实环境与发布**：
- 2.1.4 三架构包、官网与七页后台、更新源及 Linux 服务已上线，schema 15 副本兼容性和原有数据核验完成，网关版本提醒响应头已启用。发布按平台检查一次、复用缓存并重叠上传，不增加无结构变化的迁移；真实系统授权和通知等专用机验收继续待做。
- 与真实服务端互通：VMess HTTP 头伪装（Xray）、sing-mux（mihomo）、mieru TCP 与 UDP（mihomo）已于 2026-11-27 在本机通过。仍只和内存服务端测过的有 Hysteria v1（官方 v1.3.5，CI 的 interop 任务会装）与 Brutal 的实际吞吐（没有按速率发送的节拍器，突发比官方客户端大）、juicity、sing-mux 对 sing-box 服务端。`node-compat.yml` 也还没在 GitHub 上实际跑过。
- 网关模式：IP 转发、53 端口、其他设备的流量进入隧道，以及 ipstack 是否接受非本机来源的包。
- 模板灰度（`# sluice-template-rollout:`）、出口地区每周复查（默认关闭）、网站模板下载和“确认出口地区”还没在真实环境用过；模块没有用真实的公开模块测试过。
- Developer ID 签名与公证（方法见 `docs/release.md`）：ad-hoc 签名下，能改写 Sluice.app 本体的程序仍可冒充它，只有 Developer ID 能根除。

**E. 待定与小问题**（不阻塞）：
- 规则编辑器截图（`sheet-rule-and`）在一次全量运行里出现过差异，之后连跑 4 次未复现，原因未查。
- 模板特例：TikTok 拒绝香港地址却留在“流媒体”（默认出口常是香港）。同类“拒绝某些地区”的服务要统一想办法（例如按服务声明要避开的地区，由模板生成对应的组或默认选项），用户 2026-11-26 决定以后再定。
- 很多界面改动没有截图确认（开发记录里逐条写了）。截图基准图（`SnapshotBaseline`）现在能发现意外的变化，但新界面仍要人看一遍。

### 已定不做

- 对照 Surge（2026-11-25 定）：`generic` 脚本、WebView 引擎、媒体通知、Panel、`USER-AGENT`/`DEVICE-NAME` 规则、`#!include`、iCloud 同步、Ponte/远程管理、DHCP 服务、只为数量的协议变体。
- 协议：mieru 的 UDP 传输、sing-mux 的 yamux 与 `brutal-opts`、SSR `auth_chain_c` 及更新的协议、tailscale、openvpn。
- Core 按文件拆分（2026-11-27）：拆分是为了让各部分只通知自己的观察者，`@Observable` 已按属性做到；只为文件组织而拆会改动上百处调用。
- 服务端数据库（2026-11-27 核实）：已开 WAL，锁毒化已处理。

### 已完成的规划

- **协议隐私与节点范围**（2026-12-01）：统一能力、出口验证、ECH 查询及缓存生命期；Muse 应用/图标、全局范围修复已实现；本地验收与公网边界见最新开发记录。

- **Claude Duet 守护**（2026-12-01）：并入 Claude 同一账号出口；覆盖及旧守护升级兼容检查通过，未发布。

- **A. 节点库与配置改造**（2026-11-20–21，8 步）：内核节点库、导入只取节点、应用数据层与界面、升级迁移、删除过时代码、节点级 mihomo 对照、文档。设计见“关键设计 → 节点库与配置”。
- **B. 节点协议**（2026-11-21）：sing-mux、juicity、Hysteria 的 Brutal 拥塞控制、mieru（TCP）。
- **C. 自定义配置的专业能力**（2026-11-21）：模块、脚本、局域网网关、规则集管理、策略编辑器（拖动排序、引用关系、从请求打开规则）。
- **审查**（2026-11-21–25）：28 个分片的发现已核实处理，不需真机的遗留项已于 2026-11-25 修复。
- **F. 对照 Surge 的取舍**（2026-11-25）：系统代理例外、拒绝空响应、节点网卡与禁用 QUIC、模块逐行忽略、链接控制、DoH3、局域网设备、脚本子进程。
- **G 的大部分**（2026-11-25）：能力状态、性能基线与两处提速、拆分 router 与 Core、主流程测试、控制 API 全部要令牌与 CA 写入加固、配置历史与配置包、路由追踪、节点质量历史、局域网设备分流、内核降权第 1–3 步。
- **H 的不需真机部分**（2026-11-26–27）：模板与签名 GeoSite 独立发布、配置包带本地订阅文件、诊断包补应用日志、模板改名的本地版本跟随；2.0.3–2.0.5 发布。
- **J 的分享链接对照与常用规则集**（2026-11-27）：链接列表进入每周 mihomo 对照，规则编辑器的“常用规则集”。
- **E 的小问题**（2026-11-27）：规则集命中次数跨重载保留、预览不计；只勾部分节点的订阅出现新节点时提示；`include-all` 顺序与 mihomo 一致（`use-by-name=`）；“规则”页可拖动排序。
- **I 的大部分**（2026-11-27）：`parking_lot` 锁与 thin LTO（aes 吞吐 +43%，体积 −30%）、批量测速一次写入、重记性能基线；`cargo deny` 进 CI、安全公告清零（`serde_yaml` 换成 `serde_norway`）；`AppTimingBudgetTests`（请求筛选 52 → 12 ms）；`@Observable` Core；内核 `policies` 事件与最近请求原地合并；删去按日志文字推断状态的代码；模糊测试（`fuzz/` 六个目标、`scripts/fuzz.sh`）与属性测试（规则索引、fake IP 表、守护复核）；`unsafe` 审计；图标按钮无障碍名称检查（`scripts/ci/icon_buttons.py`）与截图基准比较；高风险部分代码审查。崩溃收集早已实现（`ReportCenter`）。

## 发布历史

发布流程见 `docs/release.md` 第 0 节，服务器步骤见 `deploy/UPGRADE-GUIDE.zh.md`（2026-11-30 起按改动只做对应步骤）。每次都做的核对不再逐条记录：两份原生 DMG 的镜像完整性、版本与构建号、架构、授权与更新公钥、代码签名、hardened runtime 和 Helper `RunAtLoad`；服务器上 `sha256sum -c` 核对安装包；按安装包 → 网站 → 更新源的顺序上线；健康接口、两份更新源与版本提醒的构建号、两包 HTTP 200 且大小一致。服务端变化时另做二进制与数据库备份、迁移副本验证和接口检查。按本机约定不安装应用、不更新 Helper。

| 版本 | 日期 | 发布提交（基于主线） | 构建号（UTC） | 测试（内核 / Swift 选定） | 回滚备份（`/root/sluice-upgrade-backups/`） | Apple 芯片包 SHA-256 |
| --- | --- | --- | --- | --- | --- | --- |
| 2.1.8 | 2026-12-01 | `2f55fd1`（`4a19e55`） | `20261201095350` | 749 / 856；隐私 6、IPv6 45，限制已接受 | `release-2.1.8` | `db4d66f33adc357da56df1ea14b4602b5737e49de5d67ea980e2a20e0ba33fa1` |
| 2.1.7 | 2026-11-30 | `4321af8`（`d2458a4`） | `20261130100046` | 744 / 850；VM 部分通过，限制已接受 | `release-2.1.7.urjbg6wr` | `afa9408514b58b46f00ff2dc2fc9f66c926f7dcb979a32b8bec8f231a2b1104a` |
| 2.1.6 | 2026-11-29 | `28a3ec7`（`13b83fb`） | `20261129163307` | 734 / 850；11 跳过，快照通过 | `release-2.1.6.ponfok3h` | `b1cdb8859070a2ea5fd857a894621679ea658992308f9c23f004c1c341312ca8` |
| 2.1.5 | 2026-11-29 | `15df853`（`c37aa17`） | `20261129124038` | 734 / 829；快照复跑通过 | `release-2.1.5.qikyfrw9` | `853de194435094c2fe22266967490aefed7d28ef1008283e2bd07b234aa24a54` |
| 2.1.4 | 2026-11-29 | `6df3341`（`6017cd3`） | `20261129112351` | 734 / 828；复用相关 VM 记录 | `release-2.1.4.y_fd1vh0` | `644fe4471aab1635d62f390551276eaf4c1f6eee5622e08c2bdee4a80ce38095` |
| 2.1.3 | 2026-11-29 | `6e674f9`（`2e28a53`） | `20261129092303` | 733 / 815；复用网络 VM 实测 | `release-2.1.3.cmcr51et` | `b4bf386c3316b2e246e42f7026382119d2d42570a3f86bbdc127ea5c93d2979d` |
| 2.1.2 | 2026-11-28 | `511269e`（`f15284e`） | `20261128195856` | 724 / 808；复用相关 VM 记录 | `release-2.1.2.cupw0r8l` | `8e7f5ac09ef9c8e0a2146c92acb06440da34926c9d494ae487afebbaef3d49cc` |
| 2.1.1 | 2026-11-28 | `c95a7ee`（`68ef6e3`） | `20261128140909` | 720 / 808；T-86 VM 通过 | `release-2.1.1.yvxlih3q` | `82069d74ad48b018db00936e224a07e56d726d4297798759e77069c09065a02e` |
| 2.0.6 | 2026-11-27 | `8d069b3`（`448df78`） | `20261127183404` | 750 / 806（动态 Token 页快照除外） | `release-2.0.6.fh0k3olw` | `bcdb69c70f1f6024359bef3b5c068159ce7d4f34714390819be39846bb04bf51` |
| 2.0.5 | 2026-11-27 | `891e8c3`（`8821cd4`） | `20261127055128` | 731 / 777 | `release-2.0.5.ljjt5gt0` | `8e725b557de6f26741d8248ba92c74eae69f977033776734580d866b64eb5901` |
| 2.0.4 | 2026-11-26 | `d9cd868`（`01d9a5c`） | `20261127043109` | 728 / 768 | `release-2.0.4.4toonn_h` | `d64a79f274b8720d92228ee203e8ac682284e67b1131035f2a033fa5e1ed050a` |
| 2.0.3 | 2026-11-26 | `c4b2d52`（`1527f99`） | `20261126131752` | 715 / 759 | `release-2.0.3.enpcazaj` | `3153a793f938a8a4f20da5f0ba994b37dd9edbef539eefc0947a7e6e97b7b5ca` |
| 2.0.2 | 2026-11-25 | `781176a`（`8b74eac`） | `20261125144044` | 705 / 755 | `release-2.0.2.ngszi5oi` | `0b77030257c77b8bfecc71ecd0dc1d5b19c4c2fc666f55b8813709b1b98161db` |
| 2.0.1 | 2026-11-24 | `4e38056`（`27a8767`） | `20261124155039` | 676 / 745 | `release-2.0.1.0fxezcno` | `8d5a5221a0a3a00538af79a22708c4d45ec35cab1e0c39281b353c6b105076e0` |

- **2.1.5**：流量与用量界面、单应用桌面卡片、倒计时修复；只发布两份原生包、取消通用包；发布与部署缓存提速，schema 15 不变。
- **2.1.4**：客户端与请求表修复、事件落盘、Helper 共用修复流程、七页后台正式版、守护审核过滤和版本提醒响应头；schema 15 不变。
- **2.1.3**：网络就绪闸门、唤醒后台更新、弹框与规则编辑、后台待办与授权状态、过期报价清理；schema 15 不变。
- **2.1.2**：隧道与 IPv6 阻断、守护误报、引导与提示、接管与设置窗口、官网访问统计（schema 15）及后台设计；精简重复检查、复用缓存并重叠构建与上传。
- **2.1.1**：内核降权、全账户断网保护、守护使用统计（schema 14）、可选扩展、新手引导、外部程序/HTTP2 节点、Claude 会话移动、旧逻辑清理。T-86 虚拟机复跑通过。
- **2.0.6**：问题提示、术语与界面、节点选项对照、Claude 共用 Code 会话、锁/事件驱动/依赖与网络读取优化；重新构建 Linux 服务并核验 schema 13 数据兼容性。
- **2.0.5**：配置包带本地订阅文件、诊断包应用日志、Helper 日志轮换、模板本地版本改名跟随、规则与节点体验修正、脚本 worker 描述符隔离、IP 与位置卡片等界面调整。模板与 GeoSite 沿用 2.0.3 发布的版本。
- **2.0.4**：PR #33 的界面调整与 PR #34 的 fake IP 统一还原。
- **2.0.3**：首次独立发布模板 `2026112501`（最低应用 2.0.3，改名映射 Telegram/社交媒体 → 社交）与签名 GeoSite（4,357,159 字节，SHA-256 `ae35a23f40a8e0486f0ed1723780ba6805a9f917a51ff30441eb2c41f688244c`）；Helper 协议 8 与 hardened runtime。打包时修正了签名脚本在 `pipefail` 下 `codesign -dv | grep -q` 的误报（先读入变量再判断）。服务器上清理了约 2.9 GB 过期 debug 测试缓存。
- **2.0.2**：服务器上删除约 2.6 GB 旧内核缓存。
- **2.0.1**：服务端数据库迁移 schema 10 → 13（先在真实数据库副本上验证，再停写、备份、迁移并逐字段复验）；备份另含 `pre-switch.db` 与 `post-migration.db`。

## 开发记录

### 2026-12-02 Muse Linux 云电脑测试交接（文档）

- 用户提供 Linux 7.0.0-44-generic、x86_64、4 核、7.7 GB 内存及约 149 GB 可用空间；由 Muse 从 GitHub 拉取执行，不提供直接 SSH 入口。
- 新增长期执行手册 `muse-linux-testing.md`，规定源码/二进制身份、固定参考、两轮矩阵、AnyTLS 两客户端重复关联、Linux 采样适配门槛、独立 24h 后 72h、持续回访、故障保留与脱敏回传；目录和测试矩阵增加入口。
- 本次只提交执行手册及文档入口/进度说明，不上传其余工作区修复。GitHub 代码基线为 `b752926`；不能将云端结果计作尚未上传源码已验证。
- 验证：7 个 Bash 代码块及内嵌 Python 语法、本地链接和 diff 检查通过；参考下载 8 项通过；系统 Python 的互通夹具因 LibreSSL 不支持 TLS 1.3 失败，改用隔离 Python 3.13 后 3 项通过。未连接云电脑、未启动长跑，不把交接完成写成测试通过；Linux 专用拓扑、NE、真实休眠/换网与升级保护仍待原环境验收。


### 2026-12-02 整理提交并同步主线（未发布）

- **范围**：按用户明确要求整理本轮及前轮尚未提交的完成成果，分为账号用量/任务退休、H2 严格校验、服务端清理/正文期限、互通设施与审查记录四个提交；从工作分支快进纳入 `main`，连同此前本地 `75538ac` 同步。分支和工作目录已核对，旧发布分支已在主线，没有另一个未合并工作目录。
- **提交检查**：本轮追加 28 项 Swift 用量/恢复回归、11 项 H2 回归、8 项平台/控制/启动器夹具均通过，网络审查登记及差异检查通过；其余完整验证沿用下两条记录中同一代码的结果。未重跑已知不稳定的 AnyTLS 压力用例来冲销失败，所有限制保留。
- **边界**：宣传视频按既定约定不入库；不打包、不部署、不改本机系统网络或真实账号。本次为源码整理，非新版本发布。

### 2026-12-02 历史审查、闲置清理与独立互通（本地未提交/未发布）

- **实际审查范围**：本轮完整阅读访问统计生产路径、守护存储/上报/使用/审核路径和网关转发/安全头/正文接收；核对 Store.sweep 与账户服务维护器；读取脚本 HTTP 客户端、Cookie、重定向和 MITM 钩子的生产边界。后台只抽查入口、绘制代次、对话框、报告/守护渲染，发布脚本沿前轮审查并重跑既有夹具；不代表整个 admin.js、全部服务端或原约 2.7 万行历史余项审完。
- **两项实质修复**：访问密钥/摘要及守护明细原只在新上报时清理，2 个无流量回归先失败，现由既有 sweeper 调数据所有者，写入/维护共用规则，启动及约每十分钟执行，停机延后；当日/窗口内数据保留，聚合 400 天、守护明细 30 天。独立监督另发现正文接收只限大小，reqwest 时限不覆盖入站，3 个 pending/持续小块/报告正文回归先失败；增加唯一 30 秒总期限，超时 408/request_timeout，原超限 413 与静态下载保持原路径。schema 不变，未部署；中英隐私、后台提示及 API 文档同步。
- **参考与验证设施**：下载器明确映射 Linux/amd64 与 macOS/arm64，记录上游 digest 或仅官方 HTTPS/本地摘要；固定版本未升级。补齐官方 v2ray-plugin、TrustTunnel、原版 SSR 和按 lockfile 构建的用户态 peer；Python 3.13.18/TLS1.3、Go 1.27.4，SSR 显式使用 OpenSSL 4.1.0、隔离构建的 libsodium 1.0.22，库/源/二进制均记录摘要。SSR 默认在 macOS 加载系统兼容桩退出、ChaCha20 缺库均真实记录后修测试启动器；原始 48 个 Python 文件逐字节不变。8 个负向用例先验证正确凭据同路径内容，控制失败不得 PASS。
- **互通结果及限制**：同一 release 内核 `bdb004a06a726e4e554bbcad460509bdb71b4008ad91a3c195aded273ee3501b` 的完整矩阵两轮均 **140 PASS、0 FAIL、2 MISSING_REFERENCE**，覆盖本轮补齐的四类与五条链路；Snell 4/5 无本机官方资产，保持缺失。初轮参考启动失败及第二轮 AnyTLS UDP 超时均保留，未改成通过。追加 AnyTLS 重复关联确实复现首包超时/一次裸包；带 nonce 逐包取证有一轮 60 次通过，另一轮第 88 次失败，首包到达回环源站并回送，但内核未收到 UoT 回包。用未改的官方 v0.0.13 客户端源码、只读 Go 依赖构建并直接连接同版官方服务端（该测试未启动 Sluice），38 次通过后第 39 次同样超时。超时无需 Sluice 也能复现，参考实现/共享夹具/本机回环条件仍须调查；不能把裸包与超时假定为同因，也不能彻底排除独立内核问题，UDP 稳定性未验收；正式入口提供 `--udp-rounds`、nonce 与逐包来源证据，无失败重试或来源过滤。
- **检查与独立监督**：服务端 45 单元 + 37 集成、Clippy 通过；协议平台/校验/正向控制/启动器及 TLS 夹具共 11 项、网站 16 项、更新源 4 项、服务构建 6 项、官网发布 4 项通过；网络登记匹配 143 文件，差异检查通过。监督独立核对真实红绿、源文件未改、各轮计数，抓出重复探测失败并要求保留。材料在 `/tmp/sluice-history-interop/`（`verification-inputs.json` 按轮记录 harness、结果、工具及源码身份），其余日志为 `/tmp/sluice-history-*.log`；未新增进度报告。
- **边界**：本轮未改内核协议实现，无新增 Swift 行为，不重复整套 Swift/内核回归；沿用上一条已验证修改，release 普通构建通过。未打包、提交/合并/推送或部署，未接管宿主网络、改 Helper/DNS/pf、运行真实账号或订阅，宣传视频未动。Snell 4/5、Linux 本轮矩阵、AnyTLS 参考异常及原生 NE/真实网络长跑保留待验；历史积压继续分块。

### 2026-12-02 用量证据稳定、恢复任务退休与 H2 校验（本地未提交/未发布）

- **完成**：修复上轮登记的三项问题。新用量归属只采用日志 workspace / 桌面时间线，扫描时不再读取 CLI 凭据猜测历史登录；保存原始用量行摘要、事件出现次序及原归属。日志仍在、重启、移动、截短都保留已计事实；截去 Codex 累计前缀不会把同一行从 50 增量误计为 150。已确认未知不会被后来时间线或单账号兜底重新归属，旧邮箱与 workspace 冲突时按日志事实显示。
- **旧账本**：五分钟槽作为 canonical 历史层保留，不猜槽内多个账号各对应哪行；精确匹配计数前缀才登记已覆盖行，无法匹配的旧桶保留原统计并暂缓模糊新行，其他桶正常。原始 JSON 行被外部改写可能视为新身份，不能保证恢复旧账本本已丢失的逐行信息。持久化消息 owner 优先于扫描顺序，先遇到的续接副本不能双计或夺取原文件归属；证据、覆盖与历史层按原 190 天范围清理。
- **生命周期**：自动恢复/延迟读日志全部由 ClaudeRestoreWork 持有；同 accounts 键串行，stop 取消并更新代次，旧同步工作退出前任何新代键均不能开始。取消传给 detached，并在进程检查后、目录移动前、等待后、通知和 lastOpened 写入前检查；已经开始的同步搬移保持完整收尾，停止后不重开或发布通知。纯任务挂起点和临时真实目录验证，不运行 Claude/真实账号。
- **H2**：原生 h2 布尔进入既有严格校验；YAML h2-opts 的容器、host/path 类型及未知子键进入既有 NESTED/mihomo 契约，保留正确值并验证原生行往返，无静默退为 TCP。
- **独立监督**：只读子代理指出并推动修复跨 key 旧代重叠、旧槽无法对应时丢历史、副本排序双计、派生 delta 不能作为身份等边界；最终静态复核无新增确认阻断。未以修改基准或跳过失败解决问题。
- **验证**：Rust 全量 782 项通过/1 忽略、Clippy 通过；Swift 应用 889 项/11 跳过/0 失败，Helper 65 项与 Codex 扩展 23 项通过；新生命周期 3 项包含取消后目录未移动的实际断言。调用登记 143 文件匹配（374 async 位置），登记回归 9 项与差异检查通过。未变更界面布局，无需重复截图；未打包/部署、未改宿主机网络或真实账号，宣传视频保持不动。
- **后续边界**：原生 NE、真实休眠/换网、公网协议与 Meta 新登录源 IP、Linux 专用拓扑、24/72 小时长跑仍未实测；历史代码未读部分仍待分块审查。本轮没有以三项修复声称上述工作已完成。

### 2026-12-01 整理已验证成果并本地提交（未发布）

- **范围**：按用户要求先提交已经完成的网络事实统一、协调器自检、迁移保护、WebSocket 提交修复、隔离实验室与验证设施；不打包、不合并、不推送、不部署。普通 release 产物已恢复，与最终互通内核摘要一致；worker 测试恢复既定计时语义后 6 项复验通过。
- **后续审查发现（尚未修复）**：TokenLogScanner 重启时对仍在磁盘的日志重新盖当前登录标签，可能改变已持久化归属，需保留原证据并核对 workspace；ClaudeDesktopRestore.stop 未持有/取消已启动的延迟任务，关闭账号扩展后可能继续工作，需补取消与代次；H2 的原生布尔参数及 YAML h2-opts 严格校验/未知键报告缺口，需先补失败夹具。代理已给代码触发证据，本轮未实施这些补丁，不作为完成项。
- **审查范围**：本轮后续只读审查涉及服务端新增统计/守护/排序、发布脚本及应用用量/生命周期和 H2 导入边界，尚未覆盖原历史积压全部文件；已完成块和此前验证见下面两条记录。旧 3ab1c6b..53b7b8d 非高风险余项也未因本轮后段审查而清零。三名子代理均遇额度限制，按用户要求先固化完成成果。

### 2026-12-01 迁移防丢、独立质量监督与传输复核（本地未发布）

- **设计与质量监督**：按 L2/L3 先登记设计，两个实现代理分别负责迁移与实验室，独立代理监督其证据和代码；监督指出并复核修复“断网后才启动测试内核”“跨集合大小写别名”“覆盖孤立状态文件”三项阻断。原监督受额度限制后换另一代理继续，主代理统一编译、复现与最终验证。
- **配置迁移**：复制/删除复用整组准备、字节复核与撤回；已有孤立 sidecar 不被清理。整包恢复在异步校验前后复核源包和当前集合/字节，拒绝新增、外部修改、大小写及未知目标冲突，UUID 备份避免同秒重名。逐步故障与撤回本身失败有测试，失败显示实际备份路径；不承诺跨进程或断电的多文件原子事务。
- **实验室与 pf**：新增默认生成计划、显式只读 SSH 的部署预检；故障矩阵改为 baseline/core_ready→造故障→观测→同进程恢复，离线 17 项通过，尚无 Linux 真拓扑。pf 加实际接口 skip 复核，非 lo0 skip 与未知格式不报生效，不修改他方全局设置。VM 最终 Helper 的隐私/DNS/pf 29 项通过，包含 skip 保留与撤销后重确认，结束还原 DNS、无遗留内核或 fake IP 路由，VM 停止；其后内核 WebSocket 修补另用缓冲流和独立服务端验证。
- **验证设施**：冷启动 worker 可能在脚本首行前到期，测试改为 trap 后 ready 证据，保留 1 秒/4 秒阈值、固定错误及已知 PID 回收，每次冷启动仍检查，三次内至少一次 ready。互通 TLS 源站改为每连接线程限时握手，慢连接不再堵全部协议；补 TLS1.3 前置条件、严格 AKI/SKI 证书和实际 UID 的 SSH 用户，未降低校验或放宽性能/快照基准。三个真实 TLS 夹具回归通过。
- **WebSocket 确定缺口**：发送数据/Pong 后未 flush，BufStream 短帧修前确定超时、修后通过；同一 writer 锁提交帧，失败结束任务，编码与关闭生命周期不变。独立审查核对 tokio-rustls 可接受明文但待写的实际路径。互通先前一次 SOCKS→VMess WS TLS 读超时未能单独/整批复现，不将其与缺 flush 的因果关系写成已证。
- **代码验证**：最终 Rust 780 项通过/1 忽略、Clippy、优化内核及 NE 静态库链接通过；Swift 应用 878 项/11 跳过、Helper 65 项、Codex 扩展 23 项通过，迁移聚焦 40 项、worker 聚焦 6 项通过。调用登记 143 文件仍匹配，登记回归 9 项通过；新增文案英文与差异检查通过。无界面结构改动，沿用此前独立快照 2 项结果。
- **性能与互通**：初轮三次性能基线全部通过，两分钟回环 66,938 连接、0 失败、无持续资源增长；19 份节点样本共 147 条目，与 mihomo 无新增基线差异，22 项已有差异保持明确。修正测试设施后旧内核整批为 102 PASS、6 缺失参考实现。最终 WebSocket 内核三轮基线全部通过（加载 5.8 ms、规则判定约 52,854 次/秒、DIRECT 约 5,548 MB/s，原基准未变），独立矩阵 102 PASS、0 FAIL、6 缺失参考；测试内核 SHA-256 为 `c6102a2865362353f9da1024590c571710234ad62e9716633a746a483f9d09f5`。
- **仍待完成**：真实 Linux 拓扑、原生 NE 与真实换网/休眠、公网 ECH/HTTP3、Meta 新登录源 IP、24/72 小时实际长跑、缺失的六类协议参考及其余历史代码语义审查。短测不证明长跑或真实 IP 不泄漏。未打包、提交、推送、部署或修改宿主机代理/Helper/运行配置，已有视频未处理。

### 2026-12-01 维护归属、协调器自检与隔离路由器实验室（本地未发布）

- **实现与发现**：生产异步/定时/系统调用登记与闭包指纹门禁，规则集后台任务收归 Router.Maintenance；旧连接保留资源也不能让旧任务继续下载或写问题。内核自检接收 sysnet 与 Guard 的现有证据，鉴权状态提供计数/时间，稳定结果进入诊断能力文件。路由检查纳入 Held/屏障、BLACKHOLE/REJECT，停止先取消会话；缺失精确路由先 add，避免 change 命中 fallback。SystemGuard 的 DNS 与 ForwardingGuard 的转发值按原所有者持续对照。
- **Helper**：pf 意图与执行分离，串行检查 Enabled、规范规则快照、local 表与主规则挂载；失效修复后确认，未知不冒充已开启。限时子进程工具有 stdin/stdout 上限、满管排空与终止界限；显式解除总发送到 Helper，不因当前未确认生效吞掉撤销意图。审查发现的自动联网入口补统一 NetworkGate，等待后复核许可与生命周期。
- **实验室**：Linux 场景控制器与 macOS 客户端验证矩阵，默认 dry-run；双端标记、核心摘要、会话/检查点归属、独立管理通道与原状态还原，失败保留归属。正常/断网/DNS故障/丢包/延迟/MTU/仅路由 IPv6/门户，故障后必须让同一内核恢复。无真实 Linux 隔离拓扑，本轮仅离线生成器、状态机、失败路径及配置解析测试，不报实网 passed。
- **最终验证**：Rust 全量 779 项通过/1 忽略，Clippy 通过，优化内核与最终源码一致；Swift 应用 869 项/11 跳过、Helper 64 项、Codex 扩展 23 项及独立页面快照 2 项通过；最终 NE 静态库链接通过。Linux 控制器离线 13 项、审查门禁 9 项与差异/脚本/翻译检查通过。自动入口测试覆盖等待时撤回许可、取消、账号变更，手动动作和本地到期判断不被联网门闸阻塞。
- **VM 实测**：最终隐私/DNS/pf 回归 26 项通过，含物理 DNS 抓包、DNS 被替换后的恢复、pf 关闭/锚点清空后的纠正、父调用丢失不误报、明确 release 不重开。T-87 首轮真实删除阻断半区失败并保留证据，修复 add/change 顺序后 48 项通过，连续 2,056 次采样无脱离隧道；仅两项停止后的公网可达检查仍受宿主 NAT/其他代理影响，未计为通过。结束无遗留测试内核或 fake IP 路由，虚拟机 DNS 自动、恢复停止状态。
- **审查边界**：143 文件的审查登记是词法位置、表达式指纹及所有者索引，不是全部文件完成安全语义审计的证明；本轮明确复核系统/网络所有者并修复列出的实质问题，其余历史代码审查积压仍按规划 I 分块推进。Linux 真拓扑及原生 NE 的执行缺口保持明确，不将 mock 18 个矩阵状态当作真实链路通过。
- **交付边界**：未打包、提交、推送或部署，不改宿主机代理、Helper 或运行配置。CI 付款限制、Developer ID、原生 NE/真机休眠及真实 Meta 新登录证据仍需外部条件。

### 2026-12-01 网络事实收归与隔离验证（本地未发布）

- **实现**：NE 物理 DNS、接口/路由/DNS 恢复判断收回 Rust；未知观测保持，无网不重启，恢复双向处理，停止清空基线。应用订阅 connectivity，无窗口时继续轮询内核，控制代次与递增网络代次拒绝旧结果；NWPath 仅供启动/旧内核后备。主网络服务通过鉴权状态读取。DNS 变化纳入 netstate 代次，枚举顺序不产生变化。
- **外部证据**：GitHub Node compatibility 的注解明确报告付款失败/消费限额；本机有效代码签名身份为 0。CI 需账户账单处理，Developer ID 需证书；未发现 Linux VM、Docker 或 QEMU，但实验室建设仍是工程工作，不能把缺少运行时当成已完成。
- **验收**：Rust 全量 773 项/1 忽略通过，读取器最终 12 项复验通过，Clippy 通过；Swift 隔离全量 862 项/11 跳过及最终代次相关 23 项通过；NE 最终静态库链接编译通过（第三方汇编最低系统版本链接警告沿用现状），真实扩展运行未验证。VM 新网络场景修复前两项 DNS 检查失败、修复后 16 项全部通过，最简与守护配置的 DNS、断网、恢复与存活均已实测；最终优化内核隐私抓包回归 16 项通过。结束后无遗留测试内核或 fake IP 路由，DNS 恢复自动，VM 恢复停止。
- **范围**：未打包、部署或改变宿主机网络。Linux 拓扑、协调器全量自检、真机/公网 ECH/HTTP3 和 Meta 新登录证据仍未完成。

### 2026-12-01 源码提交与主线同步（未发布安装包）

- **范围**：按用户要求交付本轮协议隐私、Muse 桌面识别与全局节点范围的代码、测试和配套文档。提交前远端主线与本地主线一致；只有一个工作树，旧发布分支已包含在主线，没有遗漏的未合并工作。两份宣传视频保持未跟踪，不纳入提交。
- **验证与交付边界**：复核下条开发记录中的最终 Rust、Swift、独立快照、Clippy 和 VM 验证日志，提交前差异检查通过。GitHub CI 仍为 `disabled_manually`，不能声称远端 `build` / `server` 已通过。此次只同步源码，不打包、安装或部署；线上仍为 2.1.8，真实浏览器与原生 NE 的未验证项保留。

### 2026-12-01 协议隐私、Muse 桌面识别与全局节点范围（本地未发布）

- **设计与归属**：L3 的协议隐私设计及 L2 的 Muse/范围设计见“关键设计”。把配置许可、节点静态支持、TCP/UDP 实际出口分开：Router 统一 UDP 发送/链路能力/远端 DNS；Guard 保存独立 UDP 检测；FakeDns 重建 HTTPS 回答；应用只显示结构化结果。没有修改系统接管、Helper 白名单或现有后端 ABI。
- **ECH 与 UDP**：`ech=true` 显式开启，默认保持原本地 DNS 语义；查询按原服务选已验证代理，经同出口 DoH，移除真实地址 hints/未知语义参数，别名/跨域/非法/解密主机回退空记录，fake IP 归属保留。增加 `udp=quic`，默认仍拦截；开放时三次独立 STUN 采样并核对 TCP、允许范围、真实 IP 与地址族，TUN/NE/SOCKS 共用逐包发送路径。后台半有效期续验不阻塞仍新鲜业务；睡眠、网络代次、重载和 relay 换跳都进入生命周期检查。修正流式 relay 前置 HTTP 节点被误判不支持 UDP，显式 UDP 禁用仍约束整链。
- **用户问题**：Muse.app 的 Info.plist 与 Meta 签名确认 `com.meta.endo`，补入内置/静态共享清单，旧守护按原 Feed 补齐；实际系统图标查找与浅深色截图通过。本轮只读复核时用户配置已经含该标识，没有据图标推断泄漏，也没有写入当前配置。全局候选共用 `AllNodes` 的范围，修正空节等同全选、停机预览列全库、范围外旧选择仍可选；若 FINAL 直接引用被排除的节点，全局默认拒绝而非自动直连，明确配置 DIRECT 则保持。共享库和显式规则/策略/守护引用不删除。
- **自动验证**：最终内核全量 768 项通过、1 忽略，Clippy `--all-targets -D warnings` 通过；Swift 按仓库发布约定拆分执行，应用隔离 860 项/11 跳过、Helper 57 项、Codex 扩展 2 项、独立页面快照 2 项通过；随后全局默认拒绝的相关 22 项复验通过。官网 16 项、服务器守护 10 项通过；Shell/翻译/差异检查通过。新用例涵盖 HTTPS 线包与缓存/旧代次、STUN 来源/事务/IPv4/IPv6、真实 SOCKS UDP 后续包、续验锁不阻塞、relay 换跳、范围往返和已安装 Muse 系统图标。未放宽快照阈值，仅核对后更新本机 Muse 图标的预期基准。
- **网络验收**：最终优化内核的 VM 隐私/协议/范围 16 项全部通过（含物理网卡 UDP/TCP DNS 抓包、A 仍为 fake IP、ECH 无可用出口时安全回退、HTTP-only 节点 QUIC 拒绝、空范围全局 API 与非法选择拒绝）。测试结束无遗留内核或 fake IP 路由，VM 恢复原先停止状态；公网浏览器 ECH/HTTP3 与原生 NE 未运行，不能将静态支持、离线夹具或第三方探测称为全部业务目标已验证。
- **边界与交付**：TCP 指纹与物理延迟取决于出口链路；浏览器指纹、站点存储和账号历史由浏览器/网站管理。独立 UDP 探测不能证明服务商不按业务目的地址分配其他出口。未修改本机代理、Helper、运行配置或浏览器数据，没有打包、安装、提交、推送或部署；宣传视频不入库。

### 2026-12-01 发布 2.1.8：出口保护、Muse 与 Claude / Duet

- **发布范围**：从 GitHub 主线 `c71a888` 开始核对，用户明确要求将本地修改一起验证发布；未推送的部署流程文档 `9afd207` 和另一个会话完成的 Claude / Duet 提交 `4a19e55` 已纳入主线。版本统一到 2.1.8，两包共用构建号 `20261201095350`（UTC），两份宣传视频不入库。测试与打包期间用内容摘要核对内核、应用、测试和脚本，防止共享目录的其他变更混入验证。
- **验证**：内核 749 项通过/1 忽略，Clippy、内核与服务端依赖审计通过；Swift 按发布排除清单执行非快照 854 项/11 跳过、独立快照 2 项通过；官网 16 项、更新源 4 项、构建复用 6 项、发布脚本 4 项通过。包内核虚拟机隐私检查 6 项通过；IPv6 检查 45 项通过、2 项停止后公网可用未通过，未记作全量通过；虚拟机恢复原先停止状态。两份 DMG 完整性、包内版本/构建号、单架构、公钥、代码签名及 hardened runtime 均核验；更新源 Ed25519 签名与包内公钥匹配。三轮完整性能基线在容差内（路由 49,467 次/秒、AES-GCM 1,552.0 MB/s、直连转发 5,258.2 MB/s）；两分钟稳定性 67,823 条连接、0 失败、无资源泄漏，任务 83、文件描述符 92 稳定。未改本机代理、配置或 Helper。
- **部署分工**：对比 2.1.7 发布提交 `4321af8`，服务端代码及模板均未变；仅部署两份安装包、官网和更新源，不上传源码、不构建 Linux 服务、不备份数据库。`website/guard/presets.json` 的 Muse 覆盖发生变化，同步后只重启账户服务载入，网关不重启。按新指南只备份将被覆盖的更新源与校验和，更新源最后发布。
- **网关预检**：一条命令确认系统盘余 22 GB、数据盘余 12 GB，下载目录已挂载、无构建任务、两个服务 active；可用空间大于 2 GB，没有执行清理。未修改历史安装包、备份或独立扩展。
- **安装包**：Apple 芯片 24,979,175 字节，SHA-256 `db4d66f33adc357da56df1ea14b4602b5737e49de5d67ea980e2a20e0ba33fa1`；Intel 26,874,952 字节，SHA-256 `ced131f0bb403ead44bebdfc50b6ee32cccc8a45a38191e0993dcca891813b9b`。网站版本、缓存参数、下载地址、校验清单及两份签名更新源均已准备，正式源已切换到 2.1.8。
- **上线**：提交 `2f55fd1` 已推送 GitHub；按增量指南完成安装包上传、服务器两行 `sha256sum -c` 通过、更新源与校验和备份、网站同步、账户服务载入新 seed、最后替换原生更新源。回滚备份为 `/root/sluice-upgrade-backups/release-2.1.8/`，只含会被覆盖的三份源和 SHA256SUMS；网站回滚依据 Git 的 `4321af8`，独立扩展保持原样。服务端未变，本轮没有源码上传、Linux 构建、数据库备份/迁移、网关重启、服务器 OpenSSL 重验或公网完整下载；磁盘大于 2 GB，没有清理。新预检命令曾把 SSH 外层 bash 误识别为构建，已用精确进程名复核无构建，并将指南的 `pgrep -fl` 改为 `-xl`，避免匹配命令字符串本身。
- **公网验收**：首页、下载页、i18n、后台脚本及静态预设与本地一致；三份更新源及 SHA256SUMS 字节一致，两份原生源均为 2.1.8 / `20261201095350` 且 no-cache，旧源无安装项；API 提醒构建号一致。两包 HEAD 为 200、Content-Length 与本地一致，未做完整公网下载。账户重启后的授权公钥未变，Muse 全部二十个域名族已载入，未登录的管理订单查询及订单创建均返回 401。最后一次清单请求曾出现 TLS EOF，中断项用 curl 单独复查通过，其余已通过的项目没有重复执行。
- **发布门槛**：按工程规范第 8 节列出真实 NE 设置失败重试、换网/休眠、全网接管，Sparkle 实际安装退出到重开的 pf 保护连续性，以及 Meta / Claude Duet 新登录的实际出口、城市和网页会话未验证项；用户于 2026-12-01 明确选择“接受上述未验证项，发布 2.1.8”。虚拟机两项公网失败未作为通过项。


### 2026-12-01 Claude Duet 源码提交与主线收尾

- 用户要求提交、合并并推送。核对全部分支与工作目录，远端没有新增提交，历史 `codex/release-2.1.5` 已在主线内；本次以独立分支提交，再快进合并 `main`。
- 本次提交只包含 Claude / Duet 的预设显示、覆盖兼容检查和文档；主线已有的部署文档提交 `9afd207` 随主线一并推送。两份宣传视频留在本地。沿用下条记录的 48 项 Swift、5 项后台和 1 项快照验证，代码没有新增变化；差异检查通过。
- 不打包、安装或部署。GitHub 的 CI 工作流仍为 `disabled_manually`，本次推送不能取得该工作流的构建结果。

### 2026-12-01 Claude Duet 并入 Claude 守护（未发布）

- **依据与改动**：按官方产品页核实电脑端 Duet 使用 `claude.ai`、共享 Claude 账号。已有六个域名族已覆盖，未发现需要补入的独立电脑域名或 Mac 应用标识符；预设和后台显示名改为 `Claude / Duet`，仍用 `claude`，沿用已有出口。静态清单无需变更，新增检查保证其 Claude 域名、应用、伴随地址、签名和厂商前缀与内置一致。README 与用户指南同步；设计见“关键设计 → Claude Duet 与 Claude 共用守护”。
- **验证**：Swift 守护与 Feed 48 项、官网后台 5 项、守护页面/Claude 编辑器浅深色原始分辨率快照 1 项通过；人工查看四张快照，新增名称完整显示。新测试覆盖已知网页/API/资源域名、后缀反例、仅验证/接管路由两种旧守护的出口保留、配置往返及幂等对账；修改前确认 Duet 显示名断言失败。`git diff --check` 通过。
- **边界**：没有修改当前运行配置、代理或 Helper，没有打包、安装、提交或部署；未登录 Duet 实测。Duet 云端电脑的出站流量不在本机代理控制范围。

### 2026-11-30 精简服务器部署流程

- **问题**：此前每次发布都固定执行一长串步骤：定期清理服务器、全量备份（数据库快照、整站、模板、二进制）、上传源码快照并在服务器上跑构建脚本、服务器上 OpenSSL 重新验签、核对服务 PID、守护清单 ETag/401/400 等接口检查、从网关以外完整下载安装包。`server/` 未变时其中大半与本次改动无关；升级指南还夹着 2.0.3 模板、守护清单、`6cf484d`、首次上线授权等已完成的历史章节，执行者要先读完再判断。
- **改为**：`deploy/UPGRADE-GUIDE.zh.md` 重写为按改动选步骤：先 `git diff` 上次发布提交，只发应用、只改网站、只更新模板、服务端变化各有对应步骤；部署前检查合为一条命令，数据盘可用不足 2 GB 才清理；应用发布只备份会被覆盖的更新源与校验和，用 `sha256sum -c` 核对上传字节，更新源最后上传；`server/` 不变时不上传源码、不构建、不备份数据库、不重启服务；`presets.json` 变化只重启账户服务。服务端变化时保留二进制与数据库备份、迁移副本验证和接口检查。不再执行的步骤及理由写在指南第 1 节，避免再加回来。历史章节删除（见 Git 历史）。`docs/release.md` 0.5/0.6、`deploy/README.md`、`README.md`、`AGENTS.md` 的部署约定同步。
- **验证**：本机核对了 `git archive HEAD server deploy/build-server.py` 解包后构建脚本能找到 `server/Cargo.lock`、`deploy/downloads/SHA256SUMS` 可被 `-c` 校验、appcast 构建号的取法、账户服务 `backup` 子命令会执行迁移（用于副本验证）。**未验证**：新指南的命令没有在生产服务器上实际跑过；`/opt/sluice-build/target` 是否就是服务器现有编译缓存的位置未确认，不一致时第一次服务端构建会从头编译。

### 2026-11-30 出口保护修复纳入主线

- 用户要求提交、合并并推送。提交前已获取远端状态，确认 `main` 与 `origin/main` 一致，历史 `codex/release-2.1.5` 已包含在主线；仅一个工作目录，没有其他未合并工作。
- 本次提交收录出口保护、Meta 二十个域名族、回归测试与已有文档的同步更新；沿用上一条记录的完整验证结果与未验证边界，差异和脚本语法检查通过。两份未跟踪宣传视频不纳入提交，没有打包、安装或部署。

### 2026-11-30 出口保护连续性、STUN 统一执行与 Meta 域名补齐（未发布）

- **分级与复现**：L3，设计见“关键设计 → 出口保护连续性与 Meta 账号覆盖”。先用失败测试确认 IPv6 先撤保护、原生 STUN 放行及 Muse 覆盖缺失；虚拟机进一步发现 TCP `dispatch_with` 绕过仅放在 `decide_logged` 的检查，用真实回环监听器复现后修复。Meta 账号显示上海的原因仍未取得登录源 IP，不能据此宣称已解决城市显示。
- **IPv6 与 NE**：替换前先安装完整的四条 `/2` 阻断路由，成功才撤；失败保留阻断和未完成操作的所有权，下一轮重试，链路本地地址在切换中保留；netops 白名单与退出清理同步。NE 用共用 `NetworkSettingsUpdate` 串行应用设置，只确认成功回调、忽略过期回调、每两秒重试；IPv6 防绕行也启用系统 `includeAllNetworks`。
- **地址探测**：统一在 `Router::decide_with` 执行，TCP 转发、原始决定和 UDP 共用；不依赖浏览器或进程识别，标准 TCP 端口及已嗅探的 TCP STUN 首部也拒绝直连。TUN 与 SOCKS5 每个 UDP 包都检查，避免后续 STUN 借缓存的普通直连流外发；开关变化重建相关直连流，普通网页 TCP 和代理连接保留。非标准加密 TCP 与未进入 Sluice 的流量不承诺识别。
- **升级退出与 Meta**：Sparkle 安装标记升级退出，保留已经开启的断网保护；普通退出默认“保留并退出”，明确解除仍尊重用户。Muse 从两个主域扩到二十个 Meta 自有域名族及全部子域，账号中心、Facebook/Instagram/Oculus 登录、SDK、CDN、短链与相关产品全部直接守护，不受近期访问窗口影响。内置与服务器静态种子一致，已有 Muse 守护经 Feed 补齐；未自动创建用户未开启的守护。
- **自动验证**：最终 `cargo test` 749 项通过、1 忽略，Clippy 通过；Swift 应用 888 项（11 跳过）、Helper 57 项、Codex 扩展 2 项通过，相关 52 项另跑通过；服务端 40 + 37 项通过。Muse 域名、反例、旧配置同步与实际内核复核一致性测试通过；NE 状态机、退出策略、TCP 无上游连接、UDP 后续包及配置切换均覆盖。守护页浅深色原始分辨率截图导出并查看，快照检查通过；脚本语法与差异检查通过。
- **虚拟机证据**：T-87 45 项通过，两个“停止后公网可用”检查仍失败；IPv6 来回切换期间 2,190 次采样均指向隧道，临时路由清理与无路由回应正常。T-86 完整运行没有通过：公网前提不成立，过程中 TCP 漏检也被实际用例发现；修复后以新增 `--test privacy` 重跑最终内核，6 项全过，网卡抓包只看到普通首包、看不到同流后续 STUN，TCP/UDP 标准端口均显示 `WEBRTC` 拒绝，无具体守护时的热开关也正常。基础转发夹具显式关闭 STUN 保护，和隐私检查分开。修正了后台 `nohup` 导致 SIGINT 被忽略、抓包无法结束的测试问题，单独验证了按子进程 TERM 收尾。证据在忽略目录 `ci-logs/vm-ipv6`、`ci-logs/vm-t86`、`ci-logs/vm-privacy`。
- **构建与边界**：release 内核和 Helper 构建通过；NE 类型检查与静态链接通过（用 macOS 14 部署目标重建，仍有现存 `blake3_neon.o` 的 macOS 27.2 对象版本警告，不据此宣称 macOS 14 或真实 NE 运行已验收）。真实 NE 换网/休眠、Sparkle 整包安装退出及 Meta 新会话源 IP 待专用机验证。未打包、安装、提交或发布；用户正在运行的 Helper 内核 PID 保持不变，未改本机网络或配置。测试虚拟机清理后恢复到原先的停止状态。

### 2026-11-30 Meta 账号中心显示上海：运行状态与覆盖核查

- **用户证据**：Safari 的 `accountscenter.meta.com` 当前 Mac 会话显示上海；另一张截图同时有当日 8:41 上海及 8:45 美国俄亥俄州的其他设备记录。截图没有登录源 IP，不能把两个会话的城市当成当前同一条连接的出口，也不能断言旧会话位置会实时更新。
- **实际状态**：只读查询运行内核；增强模式为 Helper TUN，IPv6 为 `held`，三个公网分流组均选同一代理链。`accountscenter.meta.com`、`auth.meta.com`、`www.meta.com`、`muse.ai`、`meta.ai` 的 `/v1/route` 均指向该代理。节点检测确认的是探测目标看到的出口，不能替代 Meta 登录服务收到的源 IP。保留受限权限的状态、守护、连接与日志副本于临时目录；采样窗口的最近 500 条及活动连接没有对应 Meta 登录记录。
- **覆盖缺口与因果边界**：当前守护只有 ChatGPT、Claude、Gemini；内置 Muse 预设也只有 `muse.ai`、`meta.ai`，缺少截图账号中心所在的 `meta.com`。这是保护覆盖问题，不是此次直连证据；当前普通规则已经走代理。守护 `monitor.leaks` 为空不证明未列入守护的 Muse 也无泄漏。`kill_switch = true` 是配置，受权限限制没有核对当前实际 pf 规则。
- **其他边界**：WebRTC 拦截仅覆盖识别为浏览器的 UDP/QUIC STUN，未知进程、原生程序及 TCP 仍按规则；引导 DNS 可以直连并回退系统上游，查询方真实 IP 可被解析器看到，但不等同于 Meta HTTPS 收到真实源 IP。项目没有发现注入 `X-Forwarded-For` 等真实来源头的代码；这不能排除网页经定位权限或既有账号数据获知位置。
- **结论与验证**：目前只能确认路由意图、节点探测结果与覆盖缺口；会话沿用旧位置、Meta 的出口 IP 地理库差异、登录时曾经旁路仍是待验证假设。需要同一 Safari 新会话的实际连接记录及 Meta 对应源 IP 才能归因。本次未修改运行逻辑或用户配置，未操作网络、Helper、账号或登录会话；未运行新测试。

### 2026-11-30 更新后 IP 泄漏风险核查（未修改运行逻辑）

- **问题与取证**：用户询问更新后是否泄漏 IP。对照 2.1.7 的 IPv6 提交、`sysnet::Ipv6Routes`、系统扩展 `followIPv6`、应用退出与 Helper 断网保护代码；未改本机网络、未启动或停止用户内核，未打包。
- **代码确认与边界**：`Ipv6Routes::enter` 先 `leave` 再安装新路由，失败再次 `leave` 并置为 `Off`，现有 `a_failed_switch_is_undone_and_tried_again` 测试也要求这种回退；没有断网保护时，在可用 IPv6 网络上存在直接联网风险，但尚未在公网抓包确认。系统扩展先写 `ipv6Captured` 再异步应用设置，失败只记日志，可能导致后续同目标状态不重试。正常退出恢复系统代理并停止内核；退出时选择解除断网保护会允许直连，Sparkle 的完整退出与重开流程仍需实测。
- **定类**：系统状态切换的保护连续性、失败回退与两后端差异；未证明用户已经泄漏，未实施修复。
- **验证**：Rust IPv6 判定与状态切换、WebRTC、防护复核一致性共 13 项通过；Swift `KillSwitchTests` 9 项、`EgressGuardTests` 23 项、`UpdateFeedTests` 3 项通过。以上没有验证公网源 IP；两后端换网、故障注入和升级全过程抓包待做。
- **纠正文档含义**：发布稳定性检查的“无泄漏”指 `benches/soak.rs` 在回环网络中测得内存、文件描述符、线程与任务没有持续增长，不能用作 IP 无泄漏的依据。

### 2026-11-30 发布 2.1.7：IPv6、Meta Muse、字号与审计

- **范围**：GitHub 最新主线 `d2458a4`，发布 Meta Muse 守护、字号与对比度、IPv6 跟随网络及维护循环修复；版本统一到 2.1.7，两份原生 DMG 共用构建号 `20261130100046`（UTC）。两份未跟踪宣传视频不纳入发布。
- **审计**：新公告 `RUSTSEC-2026-0620` 只影响 curve25519-dalek 的 AVX-512 后端（上游 issue 934）。5.x 已升级到修复版 5.1.0；ed25519-dalek 2 / x25519-dalek 2 仍约束 4.1.3，4.x 没有修复版，但该版本的 AVX-512 需要 nightly，本次 Mac 与 Linux 均为 stable 1.99.1，因此不受影响。在两份 deny 配置中注明这一例外及删除条件，审计通过；没有开启 AVX-512 或 native CPU 编译。源码及产物均按更新后的锁文件重新验证。
- **快照夹具**：首轮 Swift 850 项中有 26 处页面差异；单独复跑仍存在。实验打印发现 NSScrollView 为 legacy（style 0），滚动区域少 17 点，造成规则类型三列变两列等重排。正式应用 `SluiceApp.init` 固定 `AppleShowScrollBars=WhenScrolling`，测试没有复现这一步。夹具改在进程的易失参数域中设置同值、结束时还原；AppKit 在先前测试中已缓存样式，因此快照组按发布文档单独进程执行。非快照 848 项/11 跳过、快照 2 项均通过；未改系统偏好、基准或阈值。额外 Retina 导出曾误比对 11-29 遗留的全窗口图（只供走查、包含本机状态），已用显式 compare 参数实现原有“只导出不比对”的约定，其他快照默认仍比对；浅深色原始分辨率的守护页、规则编辑与全窗口已走查。
- **网关预检**：无构建任务，下载目录挂载正常，两个服务 active；系统盘余 22 GB、数据盘余 12 GB。未发现可确认删除的失败构建或传输临时文件，未清理仍用于验证的 Cargo 缓存，保留所有发布、回滚、数据库、备份、安装包与独立扩展。服务代码不变、已验证二进制可复用；Meta Muse 的 seed 需要同步官网后重启账户服务载入，网关不必重启。
- **验证与产物**：内核 744 项/1 忽略、Clippy、两套依赖审计通过；官网 16 项、更新源 4 项、构建复用 6 项、发布脚本 4 项通过。两包完整性、包内版本/构建号、架构、公钥、更新源、代码签名与 hardened runtime 核验，CryptoKit 独立验证 Ed25519 签名通过；均上传网关暂存区并通过 SHA-256。Apple 芯片 24,947,535 字节，SHA-256 `afa9408514b58b46f00ff2dc2fc9f66c926f7dcb979a32b8bec8f231a2b1104a`；Intel 26,880,114 字节，SHA-256 `bacb75abf1487deff4c66767007e71d88d3fda019aa3332f86ca4dc64f8d34b6`。三轮完整性能基线均在容差内（路由 49,750 次/秒，AES-GCM 1,607.8 MB/s，直连转发 5,292.7 MB/s）；2 分钟稳定性检查 65,530 条连接、0 失败、无资源泄漏，任务 83、文件描述符 92 保持稳定。
- **本轮虚拟机**：直接使用 Apple 芯片安装包内的内核与 Helper 重跑 T-86、T-87。T-86 有 89 项通过、7 组公网相关失败（13 个 FAIL）；T-87 有 43 项通过、2 项“停止后外网可用”失败，IPv6 无地址即阻断、稳定后接管、去地址回退、抖动、配置关闭及还原均通过。结束后确认虚拟机没有内核/netops，默认路由为 en0/192.168.64.1，但 example.com 仍为宿主机的 `198.18.1.75`，域名 HTTPS 和直接访问 1.1.1.1 都超时；公网条件不成立，不能将这些验收记为通过。未改宿主机代理或网卡。日志留在 `ci-logs/vm-t86`、`ci-logs/vm-ipv6`；真实 Wi-Fi/热点往返、用户原网络微信图片、系统扩展运行及公网转发/断网保护放行仍待确认。
- **上线**：发布提交 `4321af8` 已推送 GitHub，源码为 `/opt/sluice-releases/4321af838a795c8cebb5c4ee514df7c297ce8398`，`/opt/sluice-current` 已切换。服务器 OpenSSL 独立验签通过，复用已验证的 Linux 二进制；仅账户服务因新 seed 重启（PID 668564），网关 PID 642044 与启动时间保持不变。回滚备份 `/root/sluice-upgrade-backups/release-2.1.7.urjbg6wr` 含数据库在线快照、官网、旧更新源、模板/GeoSite、二进制及原源码路径；schema 15、quick_check 为 ok，线上清单已含 Muse 的 meta.ai/muse.ai。传输源码归档已清理，磁盘余量仍为系统盘 22 GB、数据盘 12 GB。
- **公网验收**：官网首页、下载页与英文版本、三份更新源及 SHA256SUMS 均与本地一致；两份原生源为 no-cache，版本 2.1.7、构建号 `20261130100046` 一致，旧源无安装项；两包 HTTP 200 且长度一致。网关以外完整下载 Apple 芯片包 24,947,535 字节，用时 16.33 秒，SHA-256 一致。健康及 API 构建提示、包含 Muse 的清单、ETag/304、未授权 401 与无效报告 400 均通过。
- **发布决定**：按 `engineering.md` 第 8 节列明真实 Wi-Fi/热点与微信图片、系统扩展仅编译、虚拟机无公网导致转发及断网保护放行未验收三类限制；用户于 2026-11-30 明确选择“接受上述未验证项，发布 2.1.7”。按此决定上线，保留这些限制，不把虚拟机公网检查写成通过。

### 2026-11-30 文档体系整理

- **范围**：用户要求把整体文档规划好，任何人接手都能明确执行，并固定专业的开发流程与规范。
- **新增 `docs/README.md`**：文档地图（每份文档写什么、谁读、什么时候改）、按角色的阅读顺序、上手（环境版本、第一次构建、本机约束、一项工作从头到尾）、文档维护规则（什么变了改哪份、写法、整理）。
- **`engineering.md` 加第 12 节**：分支、何时提交、提交内容、提交说明格式、合并与推送。
- **本文档瘦身**：11-26–11-28 的逐条记录（约 560 行）按规则收成主题摘要，全文见 `git show 58a3c4b:docs/development.md`；本文档从 1133 行减到约 640 行。摘要中有疑问的几条（安全审查、Gemini 网页登录、偶发失败测试）对照原文核实后写入。
- **其他**：根目录 `README.md` 的 IPv6 一节仍写着已删除的首页 IPv6 开关和“有默认路由就接管”，已改为现行行为；“Documentation”一节指向文档总览、工程规范和架构。`AGENTS.md` 顶部指向文档总览。全部相对链接与锚点检查通过。

### 2026-11-30 IPv6 跟随网络（根治）；维护循环；开发方法文档

- **起因**：用户反映 2.1.6 后微信图片又加载不出来。只读查用户机器：内核 11-29 20:35（本机时间）换到 iPhone 热点时以“网络已有 IPv6”重启并接管 IPv6，回到原网络后不再退回；该网络路由器通告 IPv6 默认路由却不给前缀（路由表有默认路由，系统网络状态没有 IPv6，网卡只有链路本地地址），隧道的 `fdfe:dcba:9876::1` 让 Mac 看起来有 IPv6，微信 76 分钟里 79 次连 IPv6、43 次零字节。11-28 的修复只覆盖“启动时没有默认路由”。2.1.5 已有同样问题，不是 2.1.6 引入。设计与做法见“关键设计 → IPv6 跟随网络”。
- **一并找到的同类与不同类**：配置 `ipv6 = false` 时有 IPv6 的网络上仍接管后拒绝（改为阻断）；系统扩展从不看网络、总带 IPv6 设置（改为经 `sluice_ipv6_reach` 跟随）；手动配置 IPv6 的路由器只记在全局 IPv6 状态（虚拟机实测发现，`policy::physical_from` 读取）；增强模式的维护循环只在启用守护、脚本、子网策略组或 DNS 跟随网络时运行（T-87 首轮因此失败，改为始终运行）。
- **验证**：内核 IPv6、sysnet、policy、privileged 相关测试通过，`cargo clippy --all-targets -- -D warnings` 通过；`the_ipv6_answer_has_one_source` 临时放回旧写法确认能报出。系统扩展以 `SLUICE_BUILD_EXTENSION=1 swift build --product SluiceTunnel` 编译并链接到 `sluice_ipv6_reach`，未运行。虚拟机 T-87（`scripts/vm/run-t86.sh --test ipv6`，新增 `scripts/vm/ipv6.sh`，与 T-86 共用的安装和检查抽到 `scripts/vm/guest-common.sh`）45 项通过：有路由没地址时阻断、TCP 与 UDP 在 200 ms 内 EHOSTUNREACH、没有网卡声称有 IPv6；加地址约 11 秒后接管；去地址 3 秒内恢复阻断；10 秒内的抖动不改变状态；`ipv6 = false` 时阻断；停止后不留 IPv6 路由；netops 没有拒绝命令。2 项“断开后外网可用”失败，是虚拟机自身不能上外网（不开 Sluice 时同样失败：宿主机代理给虚拟机的 DNS 返回 fake IP），与改动无关。最终代码（含 `set_ipv6_policy`）在修正测试准备（先等系统记下路由器再删地址）后重跑，除这 2 项外全部通过，“有路由没地址”确实被造出。T-86 未重跑（`t86.sh` 只把安装与检查函数移到 `guest-common.sh`）。用户机器上的效果要装新包后确认。
- **流程与架构**：用户问为什么反复修、专业的应该怎么开发，并要求以总设计师的角度把排查、开发、优化、设计的流程固定下来。依据代码规模、提交热点（`Core.swift` 最近 300 个提交改了 52 次）和开发记录（用户发现的严重问题全部是网络状态的判定与切换）做了现状评估，并核实了四处重复判断（网络变化三处检测、隧道网卡前缀、系统扩展的上游 DNS、应用读主网络服务）。新增 `docs/architecture.md`（组成、现状评估、事实与决定的归属表、目标架构：判断在内核、系统状态由协调器维护、两后端一张能力表、运行中自检；分 0–5 阶段的重构路线与验收）和 `docs/engineering.md`（改动分级 L0–L3、不变量与后端能力表、排查流程、设计说明七项、结构原则、完成的定义、测试分层与网络实验室、优化流程、发布门槛、复盘表、隐患盘点方法与清单、功能增长）。规划改为 K 的六个阶段；`release.md` 0.2 加门槛；`AGENTS.md` 指向两份文档；通用教训写入 `~/.claude/CLAUDE.md`。“阻止 IPv6 绕行”与 `ipv6` 的改动改为重载后即时生效（`set_ipv6_policy`），界面文案去掉“下次开启时生效”。

### 2026-11-30 出口守护加 Meta Muse；字号与次要文字对比度

- **Meta Muse 预设**（`muse`，常用）：域名 `muse.ai`、`meta.ai`（含 Muse Code 命令行和 Meta Model API 用的 `api.meta.ai`）。依据：Meta 的发布稿与 ai.meta.com/muse 写明网页版在 muse.ai；`dev.meta.ai/install.sh` 把 `muse` 启动脚本装到 `~/.local/bin`、从 api.meta.ai 取程序，Model API 只有 api.meta.ai 一个主机。Mac 上没有官方桌面应用，命令行的实际可执行文件名未公开，所以不登记应用，只按域名守护。内置预设、`website/guard/presets.json`、后台服务名表与用户指南已同步；`GuardPresetFeedTests` 等 44 项通过。部署网关后服务端启动时合并清单。
- **字号与次要文字**（用户已确认）：对照 Claude 桌面端安装包里的样式（正文/控件 14px、说明 12px、标题 15px、代码 13px，次要文字 #3D3D3A、第三级 #73726C），Sluice 各级小 1–2 pt，说明文字多用最浅的 ink3（`Text` 里 229 处，ink2 166 处）且为常规字重，小号中文显得发灰发虚。本机是 2 倍整数缩放，不是缩放造成的模糊。`DesignSystem.swift`：title 20、sheetTitle 16、display 18，heading/navigation/label 14，small 13，caption 12，tag 11，micro 10.5，code 12.5，codeSmall 11.5，codeField 13，searchField 16；ink2 浅色 #454A52、深色 #B9C0CC，ink3 浅色 #5A5F66、深色 #9AA2B3。`docs/design-language.md` 的字体表与墨色同步。
- **走查**：2 倍渲染全部页面、弹框、桌面卡片、悬停提示、订阅流量与实时流量（浅色和深色、窄宽度），逐张看过。只有一处截断：账号卡片周额度“6 天 22 小时 10 分钟后重置”放不下，跨天倒计时改为整小时、向上取整（“6 天 23 小时后重置”，整天时“7 天后重置”），`CodexQuotaPresentationTests` 补用例。实时流量卡片在截图基准里数字显示为“…”是截图时数字过渡没走完（实验确认各宽度下真实排版正常），原有现象，未改。
- **截图基准**：已重录（只在本机）。字号变大后，AppKit 输入框文字每次绘制的细微偏差从约 0.04% 增到约 0.08%，`SnapshotBaseline.tolerance` 由 0.06% 调到 0.1%（标题改一个字约 0.13%，仍能检出），连跑三次稳定。全量 `swift test` 883 项通过、11 项跳过。未在真实运行的应用窗口里操作过（本机截屏无权限），菜单栏菜单（SluiceMenuKit）未改字号。

### 2026-11-29 发布 2.1.6：最新主线、双架构官网安装包

- **来源与范围**：核对 GitHub 最新主线 `13b83fb`，版本同步到 2.1.6，两份原生 DMG 共用构建号 `20261129163307`（UTC）；保留未跟踪的两份宣传视频，不纳入发布。用户要求关闭其他旧 SSH 会话，已仅保留本次连接。
- **验证**：内核 734 项通过/1 忽略、Clippy 与两套依赖审计通过；Swift 按发布排除清单执行 850 项/11 跳过、无失败，快照无差异；官网 16 项、更新源 4 项、构建复用 6 项、发布脚本 4 项通过。Linux 77 项、Clippy 与 release 核验通过；官网版本生成后再跑 16 项测试通过。
- **安装包**：Apple 芯片与 Intel 两包的完整性、包内版本/构建号、单架构主程序/内核/Helper/菜单栏/账号扩展、授权与 Sparkle 公钥、分架构更新源、ad-hoc 签名和 hardened runtime 均核验；CryptoKit 独立验证两包 Ed25519 签名通过。Apple 芯片 SHA-256 `b1cdb8859070a2ea5fd857a894621679ea658992308f9c23f004c1c341312ca8`，Intel `f9ac287288d2b0611190a64c6b67fc76ca675355dc9c06a0808f3db47edd2638`。官网版本、下载地址与缓存参数已由发布脚本同步。
- **部署前检查**：无正在运行的构建，下载目录的数据盘绑定挂载正常；系统盘余 22 GB、数据盘余 14 GB，两个服务 active。只删除三份已完成的旧服务器源码传输归档，共 323371 字节；保留缓存、发布与回滚目录、数据库、备份、历史安装包及独立扩展。
- **上线**：发布提交 `28a3ec7` 已推送 GitHub，源码快照部署到 `/opt/sluice-releases/28a3ec7f6ae5af094d3a42bda3808c3c99741e12` 并切换 `/opt/sluice-current`；Linux 验证后发布脚本成功复用服务二进制，安装摘要一致、两个服务的 PID 与启动时间保持不变。服务器 OpenSSL 独立验签通过；SQLite 在线一致性备份、官网、旧更新源、模板/GeoSite 与二进制存于 `/root/sluice-upgrade-backups/release-2.1.6.ponfok3h`。数据库 schema 15、quick_check 为 ok。
- **公网验收**：官网中英文版本与下载链接、两份原生更新源（no-cache）、兼容空源及 SHA256SUMS 与本地一致，API 提醒构建号 `20261129163307`。两包 HTTP 200，Apple 芯片 24,935,589 字节，Intel 26,873,994 字节；外网完整下载 Apple 芯片包 14.45 秒，SHA-256 一致。健康接口、守护清单 ETag/304、未授权 401 正常；验收脚本最初把缺字段 JSON 的 422 误预期成 400，核对定义后用带字段但无效设备号的请求验证返回 400，无须修改服务。传输源码归档已删除，部署后系统盘余 22 GB、数据盘余 12 GB，两个服务 active，仅保留本次 SSH 连接。
- **边界**：不在本机安装应用、更新 Helper 或接管网络；沿用现有 ad-hoc 签名与 hardened runtime，未公证。手动拖动、动效和真实权限验收继续待专用机。

### 2026-11-29 第三批：出现与消失统一；真实窗口走查受限

- **过渡统一**：出现方式原有五种（从顶部整段滑入、从 0 弹出、放大 0.9/0.96、淡入）。收为三种：页内内容（提示条、订阅横幅、错误、选择后展开的设置区）`.reveal`——淡入并下移 6 点落位；浮起的小元素（未读角标、更新角标、新版本徽标、撤销条、状态圆点光环）`.float`——从 92% 淡入；原位替换 `.opacity`。只有页面切换和侧栏平移。两者在“减弱动态效果”时退为淡入。`testAppearingUsesTheSharedTransitions` 检查（临时放回旧写法确认能报出）。
- **真实窗口走查**：按“本机约束”起了只监听 127.0.0.1:47180–47182 的样例内核（日志、缓存、令牌经 `SLUICE_LOG_DIR`/`SLUICE_CACHE_DIR`/`SLUICE_API_TOKEN_DIR` 指到临时目录，核对过用户的 `sluice.log` 里没有它的记录）和 E2E 附着模式的开发版。开发版是没有应用包的可执行文件，桌面控制工具只能操作有 bundle id 的已安装应用，无法点击、拖动它的窗口；没有操作用户正在用的正式版。已停止两个进程，系统代理（用户自己的 6252）未改动。**拖动、动效和键盘的实际操作仍未验证**，需要用户在打包的测试版里走查，或在用户要求时打一个测试包后在虚拟机里做。
- **验证**：全量 `swift test` 883 项、11 项按条件跳过；一次全量中 `sheet-add-node-dark` 高 271 对基准 267（文本框高度未定下的老问题，见 2026-11-20 前后“截图与基准图比较”），单独重跑通过，与本次改动无关；其余截图对比无差异。

### 2026-11-29 第二批体验提升：规则页键盘、增删过渡、测速

- **规则页**：⌘A 全选、Esc 取消；右键“移到最前”（排在来源规则之前，与“置顶添加”一致）、“移到最后”（最终规则之前），多选时对全部所选本地规则生效（`RuleView.movedToEdge`，按行移动）。原来上移/下移后选中停在原位置、指向了别的规则；现在新增、修改、上移下移、移到最前最后之后，按规则内容（`RuleView.key`）重新选中改动的规则并滚动到它们。删除（单条、多条）先收起行再写入，失败时重新读取。连续选中的行合成一整块（只圆外侧角），走查截图时发现原来是分开的色块。
- **测速**：延迟徽标测速中变淡、结果出来恢复，改为统一的 `DS.highlight` 过渡（原为硬切）；数字已在第一批改为 `liveFigure`。
- **验证**：全量 `swift test` 882 项、11 项按条件跳过，截图对比无差异；新增移到最前/最后、规则键的测试，新增 `rules-selection` 截图（浅色/深色看过）。**未验证**：⌘A、Esc 在真实窗口里是否被菜单栏的“全选”先拿走，删除收起和滚动定位的实际动态，需在应用里操作确认。

### 2026-11-29 第一批体验提升：排序、实时数字、加载状态

- **排序统一**：策略组编辑器的成员、按网络切换的条件（原为系统 `List.onMove`，样式与规则页不同）和模块卡片（原只能在菜单里上移/下移）都改用 `reorderRow`：上半/下半定落点、让位与插入线、被拖项变淡；成员在“批量选择”时可整组拖动；成员和模块放下后滑到新位置。
- **实时数字**：原有三种写法并存（逐帧插值计数 `AnimatedMetricNumber`、淡入淡出、少数数字滚动）。逐帧计数每秒触发 0.65 秒的逐帧重绘，速率卡片几乎一直在重绘。统一为 `liveFigure`：按变化方向滚动到新值，每次变化动一次（`DS.figureChange`），减弱动态效果时直接显示。覆盖活动页速率与连接数、分流计数、延迟、桌面卡片拦截数与额度、订阅已用量、Token 缓存命中、额度提醒线、通知序号。删除 `AnimatedMetricNumber`。
- **加载状态**：规则、策略组、节点、DNS 缓存四处原为空框里一个转圈，数据到了列表突然撑开。改为 `LoadingRows` / `LoadingCards`：按正文的版式和列宽画安静的灰条，上方一行小进度圈与说明，内容到达后淡入替换。不做循环闪烁。节点页已有内容时的后台刷新提示、代理链里的行内进度保持原样（属于原位显示进度）。
- **检查**：`testListsAndFiguresMoveTheSharedWay` 禁止 `onMove`、拖到行上的 `dropDestination`/`draggable`、其他数字动画写法；临时放回旧写法确认能报出。
- **验证**：全量 `swift test` 880 项、11 项按条件跳过，截图对比无差异；新增 `loading`、`group-editor-members` 截图，原始分辨率看过浅色/深色（加载占位对齐表头列宽是走查时改的）。**未验证**：没有在真实窗口里实际拖动成员、条件、模块，也没看实时数字滚动和加载淡入的实际动态，需在应用里操作确认。

### 2026-11-29 层级与动效统一；规则拖动排序重做

- **动效（统一在一处）**：添加规则窗口的分类“选中有动效、别的列表没有”，原因是它的按钮样式把 `.animation(DS.spring, value: isPressed)` 挂在整个按钮上，松开鼠标时选中状态在同一次更新里变化，被一并做成了弹簧动画。改为：按压只经 `pressFeedback`（限定只动缩放和透明度，`.animation(_:body:)`），9 个按钮样式全部改用；悬停与选中统一 `DS.highlight`（0.15 秒缓出），`rowHighlight` 自己淡入淡出，所有列表一致；原来 0.12/0.14/0.15/0.16 秒和弹簧混用的悬停全部收拢。策略组节点行原来叠了两层选中描边，去掉重复的一层。`DesignTokenLintTests.testFeedbackUsesTheSharedMotion` 防回退（临时放回旧写法确认能报出，另外报出了模块、订阅卡片两处旧写法并改掉）。静止外观不变：全量截图对比无差异。
- **字号**：用户确定不改各级字号，只统一使用。核对结果：文字已全部走 `DS` 字体令牌（已有 lint）；“平时常规、选中加粗”的列表都已一致，选项卡片、命令面板（平时就加粗）和表格行（不加粗）属于不同层级，未改。
- **规则拖动**：原来放下时一律“插到目标行前面”，往下拖一行是空操作（往下拖 n 行只动 n−1 行），也看不出会落在哪里。新的 `ListReorder`：按指针在行的上半/下半决定放在上面/下面；目标处两行分开让出一道缝并显示插入线；被拖的行变淡；预览写明条数；⌘/⇧ 多选后拖动整组；放下后先在列表里滑到新位置，再写入配置（失败重新读取恢复）；同一落点不重复判定，拖动中不整页重绘。配置按行移动（`StructuredConfig.moveLines`），跨过来源规则（`SUBSCRIPTION-RULES` 行）时与界面顺序一致——原来的 `moveBatch` 是在规则槽位间换内容，来源行固定不动，跨过来源时结果会和界面不符（单元测试先抓到）。规则页新增多选删除（一次撤销）。“批量编辑”表格改用同一套拖动。
- **验证**：全量 `swift test` 879 项、11 项按条件跳过；规则页截图只差提示文字一行，已更新本机基准；新增拖动逻辑 6 项测试、`reorder-drag` 静态快照（浅色/深色看过）。**未验证**：没有在真实窗口里用鼠标实际拖动（让位动画、拖出列表再拖回、靠近边缘时列表能否自动滚动），这几项要在应用里操作确认。

### 2026-11-29 额度提醒线改为滑动条，可自定义

- **改动**：标题行的“额度提醒”由系统菜单（三个固定值）改为按钮加弹出框 `QuotaAlertEditor`：开关、“用到 N% 时提醒”大号数字与“剩余不足 M%”、滑动条（50%–99% 任意整数）、常用值 80/90/95。拖动时只改界面上的草稿，松手才写入并重新判断提醒（`changed` 只调一次，不会边拖边发提醒）；方向键、VoiceOver 调节同样逐次提交。关闭时把提醒线存到 `<键>.line`，再打开时恢复。`QuotaAlertLine.threshold` 把存储值限制在 0 或 50–99。
- **新部件**：`AccentSlider`（`Components.swift`）是应用自己的滑动条：配额轨道色、强调色已选段、白色圆钮带接触阴影，悬停、拖动、聚焦时出现强调色光环；可标刻度（`marks`），`alertTail` 把圆钮之后的部分染成琥珀色表示会提醒的范围。以后其他整数设置用它，不用系统 `Slider`。
- **走查中自己改掉的**：常用值最初和两端 50%/99% 排在同一行，位置与滑轨对不上，改为刻度点在轨道上、常用值左对齐并注明可设范围；数字与百分号间距过大，改为连排；浅色下琥珀段发浑，降低不透明度。
- **验证**：相关测试 35 项通过（含账号页快照对比、提醒线取值与自定义线判断的新测试）；新增 `quota-alert-editor` 快照，原始分辨率看过开、悬停、关三种状态的浅色与深色。离屏渲染下开关显示为未激活窗口的灰色，与其他页面快照一致，不是问题。**未验证**：没有在真实窗口里拖动、用方向键操作过。

### 2026-11-29 账号页卡顿与全应用重绘开销；ChatGPT 额度提醒

- **起因**：切换“额度提醒”选项时卡顿。实测机制：账号页 `body` 每次重绘都调用 `TokenReport.make` 把全部 Token 记录（本机 Claude 8346 条）按日/周/月分组三遍，每条都要查一次账号时间线，每张账号卡片再各自筛一遍近 7 天、再解码一次时间线和账号 JSON；改提醒线是一个 `@AppStorage`，于是整页重算。同规模数据在 debug 下单次汇总约 58 ms，卡片和解码另计。
- **改法（按类消除，不针对这个菜单）**：
  - `TokenUsageStore.report(_:key:account:)` / `weekTotal(_:key:matching:)` / `derived`：按“记录有无变化、日期、`key`（归属依据的哈希）”缓存，重绘直接取结果；记录变化或跨天才重算。`TokenReport.make` 改为每条记录只判断一次来源与归属、二分查找所在时间段（单次 58 → 39 ms，debug）。Claude 页、ChatGPT 页、桌面卡片的 Token 行都改用它。
  - `DecodedJSON`：UserDefaults 里的账号 JSON（配置档、用量、账号时间线）按值缓存解码，账号页、桌面卡片、刷新循环共用。
  - `AppEvents.remove` 没有匹配项时不再改动列表：额度每次读数都会“清除旧提醒”，原来每 15–30 秒让通知条等所有观察事件的视图重绘一次。
  - 策略页每画一个策略组就从磁盘读一次配置并解析（`followed`），改为用页面已持有的配置文本算一次；面板工具栏菜单每次实时刷新都读两次配置文件（`core.mitmSettings`），改为按文件 `stat`（inode、大小、纳秒修改/变更时间）缓存。
  - 切换 Claude 账号和应用启动时移动账号文件夹前的检查（`ps`、`lsof`，最多重试 20 次）原在主线程同步执行，改到后台任务。
  - 自动检查：`DesignTokenLintTests.testViewsDoNoHeavyWorkWhileTheyRedraw` 禁止视图文件直接 `TokenReport.make`、解码账号 JSON、`ClaudeAccountTimeline.load()`、读配置算 `followed`/MITM；临时还原旧的 `ExtensionsView` 确认能报出。
- **ChatGPT 额度提醒**：与 Claude 同样的规则与样式，逻辑收成共用的 `QuotaAlert.swift`（`QuotaAdvice`、`QuotaAlertLine`、`QuotaAlertText`、`QuotaAlertNotice`、`QuotaAlertMenu`），Claude 原有类型改为委托它们，文字不变。ChatGPT 侧 `CodexQuotaAdvisor`（任一额度窗口，按服务端窗口命名；API Key 不参与；已过重置按恢复）、`CodexQuotaWatch`（`CodexExtensionManager.shared` 快照每次变化时评估，测试与预览实例不挂；可选扩展关闭时清除）、事件代码 `app.codex_quota`、系统通知点按经 `CodexDesktopSwitch` 先确认再切换。提醒线 `codexQuota.threshold` 与 Claude 分开设置。
- **验证**：全量 `swift test` 871 项通过、11 项按条件跳过（含快照对比）；新增 ChatGPT 提醒、缓存、二分查找、事件列表不变更的单元测试与 lint；新增 `extensions-quota` 页面快照，原始分辨率浅色/深色看过提醒、菜单与卡片。**未验证**：没有在本机起开发版实际点按菜单测手感（开发版会读写与正式版共用的 Token 账本并调用 ChatGPT 扩展刷新额度），未在 release 构建下计时；真实 ChatGPT 账号到线时的系统通知与点按切换未在真机走过。

### 2026-11-29 发布 2.1.5 并同步主线

- **提交**：`codex/release-2.1.5` 的全部代码、测试、文档和官网改动以 `15df853` 提交，快进合并到 `main` 并正常 push；发布源码归档直接由该提交生成，部署到 `/opt/sluice-releases/15df853e44eb222d1a50ffb1123f20a71726e125`，`/opt/sluice-current` 已切换。两份原有宣传视频保留未跟踪。
- **部署**：先检查磁盘、服务与任务，保留可复用缓存、历史包、独立扩展、数据库与备份；根盘约 22 GB、数据盘约 14 GB 可用。两包上传暂存并核验 SHA-256，服务器用 OpenSSL 发布公钥独立验签；先安装包/官网，再校验和与更新源，公告用 arm64 源最后替换。回滚备份 `/root/sluice-upgrade-backups/release-2.1.5.qikyfrw9` 包含数据库一致性快照、原官网、更新源和服务二进制。无 schema 迁移（15）、未重新发布模板/GeoSite 或独立扩展。
- **缓存与重启**：发布脚本对最终源码快照验证命中，跳过 Cargo 三步（源码路径变化不再误判配置变更）；与已安装产物比较后网关相同，PID `642044` 保持；账户服务产物摘要不同，替换并重启为 PID `642637`。两个服务均 active、健康正常、数据库 quick_check 为 ok。
- **公网验收**：浏览器下载页显示两份 2.1.5，通用入口消失；两份原生更新源版本/构建号一致且 no-cache，API 报告 `20261129124038`；Intel HTTP 200/长度 26,670,239，Apple 芯片整包外网下载 24,752,101 字节、15.00 秒，SHA-256 与本地/发布清单一致。旧源无安装项，原生签名由本地 CryptoKit 与服务器 OpenSSL 双重核验。官网截图在忽略目录 `dist/verification/release-2.1.5/website.jpg`。
- **边界**：本机不安装应用、不切系统代理或 Helper；复用此前相关真机/虚拟机验证记录，真实授权、通知权限和休眠仍待专用机。当前包为 ad-hoc 签名、hardened runtime，未公证。

### 2026-11-29 准备 2.1.5 双架构发布

- **源码**：从 GitHub 拉取后确认最新主线 `c37aa17`，将本次全部界面修复、发布流程、测试和文档纳入 `codex/release-2.1.5`；两份未跟踪宣传视频不加入源码。版本统一到 2.1.5；两包共用构建号 `20261129124038`（UTC）。
- **验证**：内核 734 项通过/1 忽略、Clippy 与内核/服务端依赖审计通过；Swift 选定 829 项/11 跳过，首轮仅规则 AND 编辑器快照文字绘制 0.069% 超过 0.060% 阈值，未改基准或阈值，单项及完整 `PageSnapshotTests` 复跑均通过，其余测试通过。Linux 服务端再次 77 项、Clippy 通过，release 缓存复用；官网 16 项、更新源 4 项、构建复用 6 项、发布脚本 4 项通过，YAML/Shell/无障碍及 diff 检查通过。
- **安装包**：Apple 芯片 24,752,101 字节、SHA-256 `853de194435094c2fe22266967490aefed7d28ef1008283e2bd07b234aa24a54`；Intel 26,670,239 字节、SHA-256 `279e9820188b4065b604dad5387e9a36c14d33d17f08f650f12eedb7a2fec05f`。两份 DMG 完整性、包内版本/构建号、单架构主程序/内核/Helper/菜单栏/账号扩展、授权公钥、Sparkle 公钥/分架构源、ad-hoc 签名与 hardened runtime 均核对；使用发布公钥通过 CryptoKit 独立验证两包 Ed25519 签名。不生成通用包，不重新发布未变的模板/GeoSite/独立扩展；未在本机安装或操作 Helper/代理。
- **部署边界**：服务端源码与先前已部署的原生源版本提醒一致；新构建脚本补齐配置指纹跨 checkout 路径稳定性与权限回归。官网、两包、校验和与更新源以推送后的源码快照部署，安装包先传、原生公告源最后替换；部署结果另在本记录顶部补齐。

### 2026-11-29 取消通用包发布并优化部署

- **分发**：默认打包、GitHub Release、官网中英文下载页与校验清单只列 Apple 芯片和 Intel；旧 `appcast.xml` 改为空的兼容占位，早期不识别架构的客户端手动下载安装。新版更新源按架构直接写入包，封装前检查主程序/内核/Helper/菜单栏均为单架构；历史包和回滚文件保留。
- **提速**：删除第三次通用构建与重复菜单栏构建；应用发布默认复用模板，不再重复下载 GeoSite 和跑模板路由检查（首次部署或确实变更用 `PUBLISH_TEMPLATES=1`）；GitHub 缓存 Swift 产物、并行公证两包；Docker 用锁保护的 BuildKit 编译缓存。Linux `deploy/build-server.py` 依源码、依赖、工具链、配置和二进制摘要复用已经完整验证的构建，失败或源码中途变化不写成功记录。
- **线上**：已撤下通用包入口，下载页改为双栏，更新日志及网关版本提醒读取原生源。部署前确认无运行构建、清理约 576 KB 的旧网站暂存目录；保留活动缓存、下载和备份；根盘约 22 GB、数据盘约 15 GB 可用。只重启网关，账户服务 PID 未变、数据库 quick_check 通过；原生安装包和两个签名源字节未变，公网健康、两条校验和、空旧源及版本响应头正确。回滚备份 `/root/sluice-upgrade-backups/native-only.opei30o3`。
- **验证**：Linux 77 项测试、Clippy 与正式构建通过；同环境再运行构建脚本 0.47 秒直接复用。官网 16 项、更新源 4 项、构建复用 5 项、发布脚本 3 项测试通过；Shell 语法、工作流 YAML 和 diff 空白检查通过。打包流程尚未实打（后续按用户要求执行 2.1.5 两包发布）。

### 2026-11-29 流量卡片、用量字号与单应用桌面卡片

- **流量与请求**：实时流量上下行原先各固定 150 点，底部应用速率与路由比例又强制同排，在窄卡片下撑破内边距。改为两列均分可用宽度，数值保留自然宽度，底部随宽度换成两行。新增 320/336/480 点真实流量样本的深浅色截图夹具。
- **Token 用量**：总量单独写死的 34 点字号改为 28 点，数值预留宽度同步减小，未载入的占位字号一致。
- **额度重置**：`TimelineView(.everyMinute)` 首次给出的时间是这一分钟的起点，比收到额度的实际时间最多早 59 秒；再向上取整就把五小时显示成五小时一分钟。账号页与桌面卡片改用实际绘制时间计算，定时器只负责刷新；服务端确实较晚的重置时间照实显示，不把结果强制截为五小时。回归测试复现旧时间戳并验证当前时间和真实较晚重置。
- **单应用桌面卡片**：原来的双应用布局直接铺满大卡片，额度被两段弹性空白推到中央。仅 ChatGPT 或仅 Claude 时独立布局：中卡片完整账号行和两个并排额度（含进度条、倒计时）；大卡片在账号下纵向展开全宽额度，用量固定在底部。双应用布局保留。补齐单应用、长邮箱、长周倒计时及错误状态的尺寸检查与截图。
- **验证**：Swift 相关 34 项通过；受影响页面与表单的 14 张深浅色快照经目视核对后仅更新对应本机基准，比较复跑通过（合计 35 项）；深色桌面卡片 5 项复跑通过；图标按钮无障碍检查与 `git diff --check` 通过。README、用户指南、设计规范和测试矩阵同步。未打包、部署、安装应用或操作本机 Helper/代理。

### 2026-11-29 发布 2.1.4

- **范围**：发布提交 `6df3341`；按用户要求发布 GitHub 主线 `6017cd3`，应用版本 2.1.4，三架构共用构建号 `20261129112351`（UTC）。包含客户端紧凑化、请求表内存/列宽修复、事件落盘、Helper 共用修复流程、七页管理后台正式版、守护审核过滤与新版本响应头提醒。两份未跟踪宣传视频保留，不加入提交或源码归档。
- **部署准备**：确认服务器无构建或传输任务、无新暂存目录后清理 apt 下载缓存；保留当前/回滚版本、数据库与备份、下载包、独立扩展和可复用编译缓存。根盘约 22 GB、数据盘约 15 GB 可用，清理后两项服务正常。回滚备份 `/root/sluice-upgrade-backups/release-2.1.4.y_fd1vh0`。
- **流程简化**：按平台各检查一次，服务端只在目标 Linux 测试、Clippy 和构建；复用缓存，省去额外 release 预构建，打包与完成包上传重叠。服务端源码变化需要重启，schema 15 不变，只验证副本兼容性，不增加迁移。复用相关 Helper 虚拟机记录和本日界面验收，不重复整套网络/系统授权操作；真实应用包内的安装授权、Sparkle 被响应头触发及通知权限仍待专用机验收。
- **验证**：内核 734 项通过/1 忽略、内核 Clippy 和两套依赖审计通过；Swift 选定测试 828 项/11 跳过/零失败（含快照）、Linux 服务端 77 项、网站与后台 15 项及更新源脚本 2 项测试通过。Linux Clippy、正式构建与 schema 15 副本兼容性检查通过，所有原有表的字段与行一致；三架构镜像、版本/构建号、架构、授权公钥、代码签名与 hardened runtime 检查通过；三个包、两份模板与 GeoSite 的 Ed25519 公钥验签通过，模板 67 个主机路由检查通过。线上切换完成：健康、授权与守护、ETag/304、后台鉴权、错误请求、过期报价清理、schema 15、二进制与独立扩展哈希核验通过；网关最新构建号响应头与更新源一致，官网完整目录与源码一致。公网官网、后台资源、最新构建号响应头、三个更新源与 no-cache、模板/GeoSite、当前两包 HTTP 200/长度全部通过；网关外完整下载 Apple 芯片包 24,752,961 字节、13.62 秒，SHA-256 与发布包一致。响应头用 GET 验证（该 API 不支持 HEAD）；`--resolve` 保留 TLS 域名和证书校验，绕过本机 fake DNS；保留快照和隔离测试，本机排除会启动真实内核的七组测试，未安装应用或改动系统代理、Helper。

### 2026-11-29 提交并同步主线源码

- **范围**：按用户要求，将客户端整改、管理后台正式实现、新版本提醒及配套测试和文档一并提交到 `main` 并同步 `origin/main`。核对只有 `main` 一个本地分支、一个工作树，没有其他待合并分支；推送使用普通快进，不强推。
- **检查与边界**：沿用紧邻本次提交、相同源码的完整验证：Swift 941 项（11 跳过、零失败）、内核 734 通过 / 1 忽略、服务端 77 项、网站 15 项、两套 Clippy；提交前复核日志与 `git diff --check`。两个已有的宣传视频不加入源码提交，截图基准和验收图保持本机忽略。未打包、未部署，线上仍为 2.1.3。

### 2026-11-29 客户端整改与管理后台重做收尾

- **客户端视觉**：沿用清澈 / 墨蓝石板，统一页面、设置、侧栏、桌面卡片和弹窗的字号、符号与留白；正文 13、说明 12、页边距 20、卡片内边距 14，导航行仍为 32。补齐主窗口与设置侧栏的图标框和对齐，规范已同步 `design-language.md`。
- **请求表**：`DashboardRequest` 改为不可变引用行，`DashboardRows` 复用未变化的行，避免系统表格留住逐次插入时的全部值副本。`TableColumnFit` 让列随视口收缩，窄时先隐藏次要列，全部字段仍在详情。新增实窗验证时发现原修改在首次填入大量请求后仍宽出约 10 点：SwiftUI 首轮给的是覆盖式滚动条的宽度，随后 AppKit 改用占位滚动条却未通知。现为高表格预留滚动条通道，并按实际内容 inset 计算，不重复扣减；240 行在 960 → 1280 → 1640 → 960 下表格均不超出视口。
- **日志与启动**：事件标题、说明、代码及恢复状态写入 `events.log`（1 MiB，留上一份，原始详情不落盘）；测试/预览内核使用自己的日志目录和关闭的网络监测，共享事件列表在 XCTest 中不写用户日志。`capability` 仅运行中的内核允许写状态文件，`check` / `catalog` 不再覆盖；网络监测在路由器启动健康检查前开启，首次读数前不放行后台测速，新增状态机测试。
- **Helper**：设置、启动检查和接管共用 `HelperClient.once`；设置页与缺失辅助程序的路径也已纳入，成功必须真实握手后才继续，失败后允许明确重试。应用不再先弹一层安装确认，管理员密码只由系统询问，待批准时才显示“打开系统设置”；并发等待操作在就绪后继续。兼容安装等待旧 launchd 任务退出并有界重试装载。复核此前虚拟机记录：新旧安装脚本各 10 次成功，**没有复现旧版偶发失败**，因此等待卸载是防护，不能据此宣称已证实原故障的唯一原因；本次未在用户本机实际安装或弹出系统授权。
- **管理后台**：原型已落到 `website/admin.html`、独立的 `admin.js` / `admin.css`，七个入口为待办、订单、客户（含设备）、反馈、守护清单、数据、系统；原有批量操作、导出、手动授权、反馈回复与中英双语保留。补齐服务端排序、客户授权状态/净付款/版本、守护主机与服务计数；IP / fake IP、本地和共享基础设施上报统一排除。收尾修正反馈详情迟到覆盖当前条目、同页子视图被翻页结果覆盖、搜索迟到结果、无效书签编码、导出期间筛选变化，以及倒序排序反转同值顺序；导航折叠仍有可读名称，菜单重绘不再被同一次点击关闭，过期分页观察器随换页释放。API 约定已同步 `website/AUTH.md`。
- **验证**：`cargo test --lib` 734 通过 / 1 忽略，`cargo build` 与内核 Clippy 通过；服务端 40 + 37 项与 Clippy 通过；网站 15 项（含异步覆盖和文案完整性回归）通过，JS / 发布脚本语法及 `git diff --check` 通过。Swift 带新内核跑全套：941 项、11 跳过、零失败。导出并检查 126 张 Retina 页面/弹窗图，以及填充请求和丰富节点/策略页；修正整窗截图自动测速污染后，仅重录两页的深色静态基准，没有放宽阈值。浏览器实测七页宽窄布局、深色英文、订单双按确认、客户详情、分页/设备切换、全局搜索空结果与进入详情、守护清单；首页、下载、账户、注册、帮助在 1440 / 720 宽做旧样式对照，布局一致（首页动画颜色/位置随采样时刻变化）。
- **交付边界**：改动留在工作区，未提交、未打包、未部署；线上后台不变。测试只用本地样例数据库，未动真实代理/内核/Helper。真实安装授权、SMTP 实际投递和线上部署后验收仍需相应环境。临时对照页面已清理，旧样式副本移出网站；本地预览账户与网关收尾停止。

### 2026-11-29 新版本主动告知在线的应用

- **问题**：发布后应用只在启动后和每 24 小时检查一次，开着的应用最长一天才知道；后台发现后只是普通事件，铃铛多一个点。
- **做法**：网关读 `appcast.xml` 的构建号，放在每个 `/api` 响应的 `X-Sluice-Latest-Build`（发布更新源即通知）；应用在 `URLSession.sluiceServers` 的会话代理里读它，比自己新就让 Sparkle 后台检查（同一构建最多每小时问一次，Sparkle 已找到的不再问，关闭自动检查时不问）。后台发现或下载好新版本发系统通知，每个版本一次。不做长连接和 APNs（ad-hoc 签名用不了推送）。
- **验证**：服务端 40 + 37 项测试与 Clippy 通过；应用相关测试通过（新增 `ReleaseHintTests` 6 项，含经本机 HTTP 服务读 200 和 304 的响应头）；本机只绑 127.0.0.1 起网关，读到的构建号与 `deploy/downloads/appcast.xml` 一致。
- **未验证**：没有打包，Sparkle 在真实应用包里被响应头触发、系统通知弹出与点击（ad-hoc 签名下能否获得通知权限）都还没看过（T-27）。
- **生效条件**：要部署新网关并发布带此逻辑的应用版本；2.1.3 及更早仍按每天一次。尚未部署、未提交。

### 2026-11-29 守护审核混入 IP 地址；管理后台整套重做（原型阶段）

- **起因**：用户发来线上“守护主机审核”截图：待审核的几乎全是 `198.18.x.x`（fake IP）和 Google 的 IP 地址，可以被“批准发布”给所有安装；侧栏菜单在高窗口里被均分拉开。随后要求整套后台重新设计。
- **根因与修复**：应用 `GuardPresetFeed.isDomain` 和服务端 `guard::is_domain` 只看字符集，纯数字的 IP 通过。两处都改为末段须含字母。服务端另以 `reviewable` 统一判断是否保存、计数、列出（公共域名、非本地后缀、非共享基础设施），旧库里已存的垃圾行随之不再列出；下发清单时跳过已批准的地址。待办与铃铛只计达到 3 台设备上报的主机，其余在审核页“观察中”；审核页改为两段表格、批量勾选、批准前确认、按钮不再是主按钮色；侧栏补守护计数并修菜单拉伸。
- **整套重做**：可点原型 `dist/admin-prototype/index.html`（不进仓库，示例数据，固定种子生成）。导航 10 项收为 7 项：待办（分诊队列：左列表、右详情和固定动作，J/K）、订单（列表 + 侧面板）、客户（列表；详情页主栏时间线、侧栏授权/设备/备注/账户，原设备页并入）、反馈、守护清单（建议审核/观察中/已发布/已拒绝）、数据（原收入报表并入）、系统（原操作日志并入）。**原型等用户认可后再落到 `website/`。** 原型里“已发布/已拒绝”清单、反馈日志预览按现有接口可实现；“续费提醒邮件”现在没有，原型里如实说明。
- **原型的视觉**（用户指出不高级）：沿用产品现有语言（蓝宝石强调色、浅色清澈、深色墨蓝石板、渐变主按钮）。导航在画布上、工作区是一张抬起的纸面；带图标的导航与待办类型、客户字母头像；状态改为圆点加文字，只在需要注意时着色；详情分为抬头（金额）、事实卡片和固定在底部的决定栏；下拉、勾选、单选换成统一样式。
- **原型的布局**（用户要求整体协调）：全站同一页边距与内容宽度（1080），待办详情与客户详情共用“主栏放决定、侧栏放背景”的栅格（窄时自动单列，侧面板同样适用）；底部决定栏与内容对齐；加 ⌘K 全局搜索客户与订单；指标卡统一三行加趋势线；深色下滚动条和原生控件跟随主题。
- **原型的交互**：在队列里选中只重绘右侧详情，列表滚动位置不动（原先整页重绘，点靠下的条目会跳回顶部）；处理后自动到下一条并显示本次已处理数；收款改为按两次（4 秒内第二次才生效）；↑↓/J K、回车、`/`、⌘K、Esc；订单侧面板可上一笔/下一笔；订单与客户表点表头排序、滚到底自动加载；1240 宽以下侧栏收成图标栏。
- **验证**：服务端 39 + 36 项测试、Clippy 通过；网站测试 10 项通过；`GuardPresetFeedTests` 通过、`swift build` 通过。原型在 1024 与 1440 宽、浅色与深色下操作过：确认收款、回复反馈、守护批量处理、订单面板、搜索无结果、待办清空。**未做**：守护审核页这次的改动没有在真实服务上点过；未提交、未部署、未打包；线上已存的垃圾上报要部署后才不再列出，已安装的旧版应用仍会上报（服务端会丢弃）。

### 2026-11-29 发布 2.1.3

- **范围**：发布提交 `6e674f9`；按用户要求发布本地主线 `2e28a53`（GitHub 原主线 `802c223` 之后三条已完成提交一并推送），版本 2.1.3，三架构统一构建号 `20261129092303`（UTC）。包含网络就绪唯一判定与后台工作闸门、弹框与规则编辑调整、管理后台待办与授权状态统一、过期报价清理及静态资源缓存戳。两份未跟踪宣传视频保留，不加入提交或源码归档。
- **部署准备**：确认无构建任务后清理 apt 下载缓存，未发现新的失败构建/暂存目录；保留可复用编译缓存、当前与回滚版本、数据库和备份、下载包与扩展。清理后根盘约 22 GB、数据盘约 15 GB 可用，两项服务正常。回滚备份 `/root/sluice-upgrade-backups/release-2.1.3.cmcr51et`。
- **流程简化**：服务端只在目标 Linux 测试、Clippy 和构建一次；复用缓存，省去额外 release 预构建，完成的 DMG 边打包边上传。服务端有代码变化，需要重启；schema 15 不变，不另跑迁移，只验证副本兼容与原有数据。复用本日网络离线/恢复的虚拟机实验，真实休眠、暗唤醒与外网 Online 转变仍待真机验证。本次直接在主线发布，不创建临时分支。
- **验证**：内核 733 项通过/1 忽略，Swift 选定测试 815 项/11 跳过/零失败（含快照）；内核和服务端依赖审计、Clippy 通过，Linux 服务端 74 项、网站 10 项、更新源脚本 2 项测试通过。Linux 正式构建、schema 15 数据库副本兼容性验证通过，完整性、外键及所有原有表的全部字段与行一致；三架构镜像、版本/构建号、架构、授权公钥、代码签名与 hardened runtime 检查通过；三个包、两份模板与 GeoSite 的 Ed25519 公钥验签通过，模板 67 个主机路由检查通过。线上切换完成，官网完整目录与源码一致；健康接口、授权与守护、ETag/304、后台未授权 401、错误报告 400、二进制哈希、过期报价清理及扩展文件 SHA 核验通过。公网官网、后台资源、三个更新源和 no-cache、模板/GeoSite、当前两包 HTTP 200/长度均通过；在网关外完整下载 Apple 芯片包 24,739,816 字节、18.04 秒，SHA-256 与发布包一致。验收用 `--resolve sluice.top:443:206.187.208.55` 保留 TLS 域名与证书校验，绕过本机代理的 fake DNS，未改本机网络。未安装本机应用、未改系统代理或 Helper。

### 2026-11-29 唤醒后的成批“更新失败/出口未验证”（根治）：网络是否可用只判定一次

- **现象**：每次休眠唤醒都出现一串订阅、规则集、数据库（GeoSite）“更新超时/无法连接”，“出口检测失败”，“网络不可用→已恢复”，“正在复查守护出口”。
- **原因**（代码与日志确认）：这些都来自 Sluice 自己的后台工作，不是被拦截的应用连接。资源按文件修改时间判断过期，睡一夜就全部过期；唤醒时内核只等“有网关”（最多 20 秒）就重建，并立即重新下载全部过期资源，失败后按 5/15/30/60/120 秒重试；新路由器对所有策略组同时测速；守护出口检测失败后每 15 秒重试；应用的联网探测、许可证同步（唤醒通知里立即执行）、守护清单拉取用的计时器在休眠期间照走，醒来就到期。失败一律记成资源或出口本身的问题，每个各发一条提示、恢复后再各发一条。另外下载限时 30 秒连正文一起算，慢网下 4 MB 的数据库不断网也会超时。本机 GeoSite 实测：网络正常时 3.96 秒下完。
- **改法**（设计见“关键设计 → 网络是否可用”）：新增 `src/netstate.rs`，统一判定“离线/已连接/已联网”，带代次，并能识别唤醒和暗唤醒。内核的启动/唤醒缓存刷新、订阅与规则集定时更新、测速、守护出口检测都等网络就绪后再做，并彼此错开；网络造成的失败（`Attempt`）不算资源或出口失败，有缓存就静默沿用，联网后再补做；用户手动更新时照常报告，代码为 `network.not_ready`。下载超时改为“15 秒没有数据”，总时长上限 5 分钟。守护出口的新鲜度计入休眠时间。唤醒后先关闭睡前的连接，再等网络（最多一分钟）。应用读 `/v1/status` 的 `connectivity`：网络未就绪时不探测；“网络不可用”提示加宽限期（平时 10 秒，唤醒后约 30 秒），宽限期内恢复就不提示；许可证、守护清单、账号额度经 `NetworkGate` 等待网络就绪。
- **验证**：
  - 自动测试：`cargo test` 733 项通过（另有 1 项按设计忽略），`cargo clippy --all-targets -- -D warnings` 通过；`swift test` 848 项通过、11 项跳过、零失败。新增的测试见测试矩阵。
  - 虚拟机实测：`sluice-test` 里跑 release 内核，不开 TUN 和系统代理，缓存、日志、令牌都放在独立目录。规则集来源是宿主机临时起的文件服务（192.168.64.1:18080）。结果如下：
    - 启动后状态为 `connected`，因为虚拟机没有外网，探测一直不成功。
    - `en0` 关闭 100 秒：日志记 `network offline`；这期间到期的规则集更新一次请求都没有发出（文件服务日志为证），也没有 WARN，`/v1/problems` 为空。
    - `en0` 恢复后记 `network connected (generation 3)`；因为没有外网证实，满 60 秒后（09:07:26）才下载，此后每分钟一次。
  - 结束测试后已停止内核、临时服务和虚拟机。
- **没有验证**：
  - 真实休眠唤醒：虚拟机不能真休眠，`pmset sleepnow` 无效，`kern.sleeptime` 一直是 0。
  - 暗唤醒的判定（读 `IOPMrootDomain` 的 System Capabilities）。
  - 有外网时由“已连接”到“已联网”的转变。
  - 本机应用里的提示表现。
  - 这几项需要在真机上按测试矩阵 T-17 验证。
- **有意没做**：
  - 未连接时内核不主动拒绝新连接：这时本机没有路由，系统本来就立即返回 51/49 错误。
  - 逐连接的失败日志没有合并：它们只进日志，不生成提示。
  - 不在休眠时撤掉 utun 路由：会出现直连窗口。

### 2026-11-29 弹框统一外壳、占位文字对齐、添加规则分两层

- **起因**：用户指出策略组“境外”弹框的选中行是一块偏黄绿的底色，添加规则的占位文字贴着输入框左边、类型列表没有层次，并问为什么同类问题反复出现。
- **原因**：
  - `GroupMembersSheet`（11 月 27 日重做策略页时新写）自己 `padding` 和 `frame`，没走 `fittedSheet`/`resizableSheet`，因此没有弹框底色，也没设 `onCard`；`rowHighlight` 按页面取了暖白 `#FAFAF8`，落在系统白底上就成了色块。出口守护编辑器 `EgressGuardEditor` 有底色但同样缺 `onCard`。另有三个裸 `.popover`（配置切换列表、节点可用率、`SheetPicker` 的选项列表）用系统磨砂底；`SheetChoiceList` 选中项是实心蓝图标块，违反“图标块不用实心填充”。
  - `QuietTextField` 未聚焦时的占位文字是画在整个输入框外层的 overlay，`.sheetCode` 样式的 12 pt 内边距和等宽字体加在里层，占位文字两样都没拿到。
  - 反复出现的根源：外壳与 `onCard` 靠写代码时记得，漏了不报错，`DesignTokenLintTests` 也不查；快照测试的宿主自己铺 `DS.sheet`，看不出缺外壳。
- **改动**：
  - 境外弹框改用 `fittedSheet`，守护编辑器补 `onCard`；全部 popover 改用 `solidPopover`；`SheetChoiceList` 改用 `IconTile` 与 `rowHighlight`。
  - 新增 `DesignTokenLintTests.testSheetsUseTheSharedShell`（顺着每个 `.sheet {}` 找到被弹出的视图，最多跟两层包装，必须有外壳）和 `testPopoversUseTheSolidSurface`（`Components.swift` 以外不许裸 `.popover`）。临时还原旧的境外弹框，检查确实报错；它还找出了守护编辑器。
  - 占位文字：样式经 preference `FieldPromptLayout` 报告内边距和字体，`QuietTextField` 按它画占位文字；规则值、组合条件、策略组节点筛选三处一起修正。
  - 添加规则（`RuleConfigSheet`）分两层：左栏 7 个分类（图标、名称、一句说明、类型数），右侧上方是该分类的类型选项块（`RuleChoiceStyle`），下面按“匹配什么 / 命中后怎么办 / 写入结果”三组、以细线分隔；只有一种类型的分类不显示选项块，改由标题说明。搜索按完全相同、开头相同、包含排序（`RuleKind.best`，“IP”选 IP-CIDR 而不是 SCRIPT），当前类型被搜索隐藏时转到最匹配的一种。弹框 900×720。IP 分类图标改为 `mappin.and.ellipse`，说明改为“按目标 IP 判断，域名需先解析”。
- **验证**：应用全量测试 845 项，11 项跳过；失败的 8 项都是预期变化的快照（规则三张、策略组类型一张，各含深浅色），已核对 2 倍截图后重录，新增 `sheet-rule-domain`、`sheet-group-members` 两张。`RuleCatalogTests` 新增搜索排序和分类图标两项。**没有在真实窗口里操作过**：这台机器的终端没有屏幕录制权限，桌面控制只认已安装的 Sluice；悬停、搜索时的切换、选项弹出只经代码推演和静态截图核对。

### 2026-11-29 管理后台：待办在前，状态只有一种说法

- **起因**：用户问后台现在怎么设计、改了几版、是否满意。实际看了一遍：概览仍是 12 块面板的模板，首屏最大的是一条贴着 0 的收入线，真正每天要做的事（确认付款、回复反馈、审核守护主机）挤在右侧小框里；同一授权状态在概览叫“试用已结束”、账户表叫“已过期”；刷新出现三处；收件箱列出为零的行；指标副标题截断；守护审核显示服务编号与“1 hosts”；订单统计写成“¥0 · 0”；收入报表的图没有坐标轴。
- **概览**（`admin.html`、`site.js` 的 `loadQueue`/`paintQueue`）：顶部是“待处理”队列，只列有事的类别（待确认付款、待处理反馈、待审核守护主机、7 天内到期），每类最多 4 条且能就地处理：付款行直接“确认收款”，反馈与账户行打开详情，守护按服务汇总；没有事时只有一行“没有待处理的事项”。铃铛与队列的计数同出 `waitingOn()`。其下依次是经营指标、整行走势图（按容器实际宽度绘制，窗口改变时重画；所选指标近期全为 0 时显示一句话；未手动选过时默认第一个有数据的指标）、最近订单与最新注册、构成。待处理反馈不再在“最近”里重复。
- **授权状态唯一来源**：服务端 `store::license_state_sql` 定义 `none/trial/trial_expired/year/paid_expired/lifetime/lifetime_year`，账户列表（新字段 `state`）和概览的授权构成都用它；网页只读 `state`，标签 `admin.lic.*`（补上原来缺失的 `lifetime_year`）。测试 `the_account_list_and_the_licence_mix_name_licences_alike`。
- **过期报价不再算待确认付款**（原有问题，队列把它放到首位才暴露）：待付款订单 24 小时后服务端已拒绝确认（`settle_order`），但统计、铃铛、订单列表仍把它算作待确认，点“确认收款”只得到“订单状态不允许此操作”。`Store::expire_quotes` 把这类订单标为 `expired`，账户服务启动时与此后每分钟执行（原清理任务改为每分钟一轮、完整清理每十轮一次）；确认被拒（`order_state`）时页面立即刷新。订单筛选加“已过期”。测试 `unpaid_quotes_stop_waiting_on_the_admin`。
- **其余**：去掉概览、订单、守护页的“刷新”按钮（顶栏刷新与 R 键刷新当前页）；守护审核显示服务名（`GUARD_SERVICES`，与应用 `EgressGuardPreset` 标题一致）；订单统计改为金额下写笔数，六张一行（窄窗口三张一行），付款方式为空时写“—”；收入报表的柱状图与走势图同一套坐标轴，无收入时显示一句话；活跃设备副标题改为“今日 · 30 天”避免截断；英文计数支持单数（`T` 查 `<key>.one`，如 “1 order”“1 Mac”，`lic.seatsPlan` 不再写 “Mac(s)”）。`scripts/site-release.sh` 发布时也更新 `admin.css`、`home.css`、`home.js` 的缓存戳（原来漏了，后台样式改动后浏览器可能继续用旧文件）。
- **第二轮（用户追问“确定美观合理吗”后，按清单逐页逐状态实测）**：第一轮只核对了功能和数据、看的是缩小一半的截图，就说“逐页核对过”，这是失误。第二轮在 1024 宽（截图与页面 1:1）、1440、1680 宽，中英文，浅色与深色，逐页操作每个控件，并亲眼看过有数据、空、悬停、对话框各状态。修掉的问题：
  - 时间范围放在页面顶部、紧贴待办，实际只控制下方数字：移到“经营概况”标题行（`ov-section-head`；不能叫 `section-head`，官网的入场动画会作用于这个类名，加载时整行透明）。概览副标题改为描述新的内容。
  - 待办由三列改为整行分组列表（三列高低不齐、留空洞）；整行悬停、整行可点，自身按钮照常；链接统一为“查看全部 N 项”。
  - 订单、反馈、账户表在 1024 宽下溢出，最右的“确认收款”、状态列要横向滚动才看得到：相关信息合进一格两行（订单号/邮箱、方案/日期、状态/付款方式；摘要/类型、版本/设备环境、时间/大小；授权/到期），表格不再溢出；操作列另设为右侧固定。收入报表数字列收窄、右对齐。
  - 筛选标签和控件成组换行（原来“方案”标签留在上一行）；设备页版本筛选在左、搜索在右。
  - 铃铛在非概览页少算守护待审数：`/v1/admin/stats` 带上 `guard_pending`，每页一致；守护审核操作后刷新计数。
  - 提示文案：守护审核与订单备注保存后原来都显示“授权已更新”，改为各自的说法；账户备注“备注已保存”。“全部拒绝”改用后台统一的确认对话框（原为浏览器原生 `confirm`）。
  - 反馈详情：空 zip（以 `PK\x05\x06` 开头）被当作文本显示“PK”，非 UTF-8 内容被替换字符显示成乱码。服务端 `reports::text_preview` 只对真正的文本给预览（测试 `only_text_attachments_have_a_preview`）；无预览时提示“附件不是文本（如压缩包），请下载后查看”。
  - 操作日志与账户记录的详情原样显示服务端写入的字符串（“6000 alipay”）：`auditDetail` 按动作把金额换成元、付款方式写名称；只有隐藏的“加载更多”时不画表尾。
  - 详情抽屉里“还没有回复/还没有管理操作记录”被放进三列网格的第一格折成两行：占位行改为整行。
  - 1024 宽顶栏的“自动刷新”只剩一个无字勾选框：保留文字。五张指标卡在 1560 宽以下排 3+2（原来 1024 宽是 2+2+1、1440 宽英文副标题截断），副标题允许换行；收入报表六张卡 6 或 3 一行。
- **验证**：服务端 38 + 36 项测试、Clippy 通过；网站测试 10 项通过。本地账户服务与网关上实际操作（只改本地开发库）：在队列里确认收款、在详情里把反馈标为已解决、在守护页全部拒绝，队列逐项减少直至“没有待处理的事项”，铃铛空菜单；时间范围、走势标签（含全零的空状态）、指标卡、各“查看全部”、详情抽屉、键盘 Esc。截图工具只能按 CSS 像素截取（设备像素比 2 的细节看不到），1440/1680 宽是缩小后的截图，只用来看布局。**未验证**：生产数据量；手机宽度仍按原设计横向滚动（后台内容最小宽 760）；没有部署。

### 2026-11-26 – 2026-11-28 的记录（按主题摘要）

只留结论和仍然有用的线索；逐条全文见 `git show 58a3c4b:docs/development.md`。这期间发布了 2.0.3–2.0.6、2.1.1、2.1.2，见“发布历史”；用户要求时打过多份 Apple 芯片测试包（`dist/archive/`）。

**网络接管、隧道与断网保护**
- 隧道对连不上的目标不回应（11-28，根治）：ipstack 收到 SYN 立即回 SYN-ACK，连接丢弃时不发复位，应用只能等超时。补丁（`vendor/ipstack/SLUICE-PATCH.md`）把 SYN-ACK 推迟到连上上游之后，失败回 RST；UDP 失败回 ICMP 端口不可达（`IpStackUdpStream::refuse`）。设计见“关键设计”与 `engineering.md` 第 2 节“出错的回答要和真实网络一致”。
- 微信 IPv6（11-28）：首次用阻断路由处理“启动时没有 IPv6”，11-30 发现不完整，由“IPv6 跟随网络”取代。
- 退出后重开误报泄漏（11-28，根治）：泄漏扫描把只发出连接请求（SYN_SENT）也算作泄漏。重定义为“流量确实离开”：TCP 只算已建立（`process::tcp_reached_peer`），断网保护开着时的 UDP 不算。
- 负载高时误判换网、断开全部受守护连接（11-27，根治）：读网络的外部命令超时返回空，被当成“没有网络”。改为进程内读取（`sysconfig`），读不到就是未知、保留上次读数（`policy::NetworkEnvironment::read`）。
- 断网保护拦住全部账户（含 root 与系统账户），只按内核组 `CORE_GID` 和内核自己的 utun 放行；配置属于 root、不拆分进程时内核同样设这个组。
- 辅助程序更新偶尔失败（11-28）：重新注册后只等 3 秒，常落在新旧版本切换中间。`HelperClient.waitUntilReady` 每 0.5 秒检查、最多 20 秒。

**内核降权**（11-28）
- 第 4 步：辅助程序启动的内核降为配置所属用户，netops 留 root（设计见“关键设计 → 内核降权”）。
- 出站套接字由 netops 建立：开着隧道时 macOS 的“本地网络”隐私拒绝普通用户进程自建套接字连局域网（虚拟机实验确认）。
- 本机虚拟机测试脚本 T-86（`scripts/vm/`）。

**出口守护与 fake IP**
- Gemini 桌面应用登录不了（11-26）：fake IP 原有两张表、只有隧道会还原，改为一张表 `fakeip::Pool` 与唯一入口 `Router::destination`（见“关键设计”）。
- Gemini 网页登录（11-26）：程序访问受守护服务的那一刻，断开它此前未经守护的伴随连接（用户确认的规则，`Guard::visited`、`close_unguarded_companions`）；登录页停留超过 10 分钟后伴随窗口过期，用户决定不修。
- “未经 Sluice 连接”误报（11-28）：`guard::in_tunnel` 漏了隧道的 IPv6 网段。
- 只开系统代理时守护显示“守护中”（11-28）：改为“部分生效”并给出“开启增强模式”（`Core.guardCoverageGap`）。
- 守护主机审核被多家共用的主机淹没：服务端 `guard::SHARED_HOSTS` 不保存这类上报；守护使用统计（`guard_usage`，schema 14）。

**问题与提示**（11-27–28）
- 内核按代码上报问题，应用只有一份文案目录（`problem`、`NoticeCatalog`，见“关键设计”）。
- 提示重新设计、额度提醒专用卡片、新手引导独立窗口（`Guide.swift`）。
- 接管状态的说法与“系统代理指向已停止的内核”的判断收成唯一来源（`Core.takeoverDescription`、`Core.proxyWithoutCore`）。之前只改了首页，设置页的副本照旧错，这是“搜全部副本”规则的来源。

**节点兼容**
- 订阅节点以 mihomo 为参照（11-27）：`resources/mihomo-node-options.json` 判断哪些参数忽略、哪些让节点“暂不支持”；分享链接按读过的参数上报。
- 外部程序节点（11-28，`src/external.rs`、`ExternalNode.swift`）：常见协议原生实现，小众协议交给用户的程序；只在严格解析里接受，系统扩展里不能启动程序。HTTP/2 传输、`routing-mark`。

**界面**
- 设置改为普通 `Window`（可调整大小，侧栏与主窗口一致）；整体间距收紧一档；状态图标改为玻璃按钮（`GlassLens`）；空状态按原因区分。
- `SLUICE_RETINA_SNAPSHOTS` 导出原始分辨率截图，`previewHover` 让快照画出悬停状态；页面快照不再读本机网络和当天日期。
- 日志字重：只有需要逐字对齐的用等宽；浅灰的等宽一律中等字重（`DS.codeSecondary`）。
- 历史版本窗口按设计语言重做；术语与对话框边距全量核查；无障碍名称检查（`testIconOnlyButtonsHaveAName`）。
- 设计系统整体改版（11-26）被用户否决并撤回，只保留问题修复；规则写入记忆与 `~/.claude/CLAUDE.md`。

**Claude 与 Codex 账号**
- Claude 各账号共用一份 Code 会话列表（11-27–28）：不用符号链接，列表随账号文件夹移动（`ClaudeCodeSessions.swift`，设计见 `AGENTS.md`）。
- 账号扩展 worker 退出时把 EPERM 当作“进程已结束”（11-26）。

**可靠性、性能与安全**（11-26–27）
- 偶发失败的内核测试找到根因并修复（11-26）：进程共用的连接表被并行测试互相关闭；暂停时钟下的超时断言。
- 内核锁改用 `parking_lot`（std 锁被一次 panic 毒化后永远失败），release 改 thin LTO。
- `Core` 改为 `@Observable`，主循环不再每秒醒来，请求列表原地合并；应用热路径设耗时上限。
- 属性测试、模糊测试（`scripts/fuzz.sh`）、`unsafe` 审查；`cargo deny` 进 CI，安全公告清零。
- 安全审查（11-26）：修了开机空档（Helper 开机即运行并恢复断网保护）、Helper 调用方可被注入（要求 hardened runtime）、WebRTC 只认端口（按首包识别 STUN）；断网保护只管 TCP/UDP 写进文档。代码审查高风险部分（11-27），5 条发现全部修复。
- Helper 内核日志不再滞后。

**清理**（11-28）
- 删除整份配置转换与旧配置写法、升级迁移与过渡代码，只保留现行逻辑。
- 按用户要求删除其他分支，只留 `main`；`admin-analytics` 上未合并的提交 `9c59de8` 随之放弃（访问统计 `main` 已另行实现）。

**模板、官网与后台**
- 智能配置模板重新设计，模板与签名 GeoSite 独立于应用版本发布（11-26，见“关键设计 → 导入、模板与兼容”）。
- 管理后台重新设计（单独的 `admin.css`，概览按经营、走势、待处理、动态、构成组织）；官网访问统计只存每日汇总（服务端 `visits.rs`，迁移 15）。

**流程上的教训**（已写入 `engineering.md` 与 `~/.claude/CLAUDE.md`）
- 测试内核把日志写进了用户的 `~/Library/Logs/Sluice/sluice.log`：测试实例的日志、缓存、偏好一律指向独立目录。
- 只改一处说法而漏掉副本：改文案或判断前先搜全部副本。
- 截图按每点一像素保存会压平质感：看质感用原始分辨率截图。

### 2026-11-24 – 2026-11-25 的记录（按主题摘要）

只留结论和仍然有用的线索；逐条全文见 `git show ad52497:docs/development.md`。发布见“发布历史”；期间多次只打 Apple 芯片开发包（1.0.10、2.0.1 构建），旧包归档在 `dist/archive/`。

**网络接管与断网保护**
- 增强模式起不来、随后受守护应用带本机 IP 直连（11-25）：Helper 以 root 启动的内核没有 `HOME`，MITM CA 的默认路径变成相对路径。改为按配置所属用户解析（`resource_cache::user_home` / `profile_path`）。断网保护原来跟着配置开关，启动失败恰好会解除；改为 `KillSwitchPolicy`，只有用户的操作解除。
- 断网保护只放行 Sluice 自己的 utun（11-25）：原规则按 `198.18.0.0/15` 源地址放行，Surge 的隧道也用这个段。Helper 用 `TunnelOwner` 从内核进程的 utun 控制套接字认出隧道，内核退出即撤销；IPv6 经隧道的流量也随之放行。
- 不被其他程序抢占（11-25）：`TakeoverKeeper.swift` 监听系统代理变化立即改回（PAC 与自动发现也算被占用），内核 `sysnet::reclaim_routes` 每 4 秒复核隧道路由；`Guard::sweep` 不再把其他网卡持有的 fake IP 段地址当作经过 Sluice；其他代理软件运行时也开启断网保护。Helper 协议 7：应用崩溃时 Helper 保留内核和系统代理（`ProxyLease.kept`），重开的应用经 XPC `adopt` 接管。EasyGPT 逐个服务写 PAC 导致改回确认失败后，`ProxyReclaimPacer.keepTrying` 按 1–30 秒退避重试，进行中的变化记在 `proxyReclaimAgain`。
- 换网后增强模式的限定默认路由没有补回，守护因无法检测出口拒绝了上千次请求（11-24）：内核网络监视在网络变化后和每 30 秒补回（`repair_pinned_route`），`refresh_pinned` 加互斥；守护计数拆成真实拒绝 `blocked` 与等待验证 `held`，两类各保留最近 40 条记录。
- 无可用 IPv6 时直连等满 10 秒（11-25，微信）：网卡只有链路本地 IPv6 时 `util::bind_egress` 立即返回 `NetworkUnreachable`（`util::ipv6_unroutable`），双栈目标先去掉不可用的 IPv6。
- NE 三项（`startedIncludeAllNetworks` 变化后重启隧道、热切换后用 provider message 同步配置路径、`NetworkExtensionLiveness` 识别外部断开）、同网卡换网 DNS 跟随（`sysnet::follow_dhcp_dns`）、HTTP/3 上传尾部截断（`vendor/h3-quinn` 补丁，`poll_finish` 等对端确认）在 11-25 修复，均待真机验证。

**规划 F、G 与内核降权**（11-25）
- 对照 Surge 补的功能：系统代理例外（Helper `localExceptions`）、`reject-200|img|dict|array` 与 `REJECT-*` 别名、节点网卡与 `block-quic`、模块逐行忽略（`module::sift`）、`sluice://` 链接控制、DoH3、局域网设备、脚本子进程（`sluice script-worker`；本机任何程序进入命名沙盒都被 SIGKILL，只能在别的机器确认）。
- 工程质量：`capability` 能力状态；`benches/perf.rs` 与 `scripts/perf-check.py`，规则匹配加 `rule_index` 后从约 1,600 次/秒提到约 5 万次/秒，`.cargo/config.toml` 为 Apple 芯片开启 `polyval_armv8`/`aes_armv8`（AES-GCM 约 195 → 1,200 MB/s，用 `RUSTFLAGS` 构建时要一并带上）；`benches/soak.rs`；拆分 `router.rs` 与 `Core.swift`；`MainFlowTests`（写它时把四处写死真实 Helper 的路径改为经 `Core.takeoverSystem`）。
- 安全与专业功能：控制 API 除 `/v1/status` 外全部要令牌（应用事件流此前未带令牌）；`mitm::write_ca` 用 `O_EXCL|O_NOFOLLOW` 临时文件写入，私钥对他人可读时告警；降低保护的链接每次询问；配置历史、配置包、路由追踪、节点质量历史、局域网设备 `SRC-IP` 分流。
- 内核降权第 1–3 步：`src/privileged.rs`、`sluice netops --fd`、`SCM_RIGHTS` 传 utun 与 53 端口。只验证过拒绝路径，没有在 root 下端到端跑过。
- MITM 宽泛通配（`*`、`*.com`）第一次出现时写入可见的常见 API 排除项（`MitmSettings.commonAPIExclusions`，26 项），不在内核加隐藏名单。

**Claude 与 Codex 账号**
- Claude 从程序坞打开直接是上次的账号（11-25）：从“退出再用 `--user-data-dir` 重开”（11-24 的 `ClaudeDesktopRestore`）改为交换真实文件夹（`ClaudeDataLayout`），设计见 `AGENTS.md`。中途放弃过符号链接方案：卸载清理 Sluice 会带走所有账号。
- 卡顿（11-25）：Codex 私有 app-server 派生的 `git fetch` 在已删除的目录上空转（`CodexStragglers.kill(under:)` 清理）；侧栏状态点与活动页圆环的无限动画让整窗每帧重新测量（改为静止，空闲 CPU 约 24% → 3.7%）。验证时用错误的 `-SluiceE2EPane` 名称启动开发版，停掉了用户正在用的内核，由此有了“本机约束”里核对页面名称的规定。
- 账号桌面卡片几经调整：去掉柱图，中尺寸用圆环、大尺寸用大号百分比。

**界面与信息架构**（11-24 为主）
- 外观经过“清澈 / 极光”双风格、极光收敛、“浅色清澈 + 深色卡片”，最后深色重做为“墨蓝石板”（`DS.dynamic` 第三个参数）。现行规范见 `docs/design-language.md`。
- 侧栏经过五次调整，定为：日常去处三组（概览、代理、扩展），规则集、模块、脚本、重写与解密、DNS、代理服务进“高级配置”窗口；搜索在工具栏（⌘K），运行状态并入配置切换行。设置窗口与主窗口同样的侧栏与卡片（`SidebarMaterial`），可调整大小（`Settings` 场景本身不带 `.resizable`，由 `SheetResizeObserver` 补上）。代理服务（监听、局域网共享、网关模式）属于配置，从设置移到主窗口一页。
- 引用关系窗口重写（`PolicyFlowLayout`，规则与组经 `Core.loadedRulesAndGroups` 同一次载入）；节点页改为主从布局；首页订阅流量只列当前配置用到的订阅。
- 11-25 清理：删除 `PolicyGraph`、`Core.deleteProxyChain` 等无用代码和 103 条无用英文文案，README、AGENTS、测试矩阵同步。

### 2026-11-19 – 2026-11-23 的记录（摘要）

全文见 `git show ff03f7e:docs/development.md`。

- **11-19–20 导入与智能配置**：Clash/mihomo 导入重构（合并键、provider、`include-all`/`filter` 等）、智能配置与侧栏调整；mihomo 对照接进 CI；订阅里无法使用的节点可见并上报（`SkippedNode`）；AI 组全香港时的提示；Hysteria v1。订阅库第一版（`subscriptions.library`）在 11-21 被节点库取代。
- **11-20 产品定位**：专业网络代理软件，自定义配置是主线，智能配置是新手兼容选项；节点全局共享。
- **11-20–21 规划 A 节点库改造**（8 步）：内核节点库 → 导入只取节点 → 应用数据层 → 节点页、新建配置、节点范围、首页与命令面板、英文文案 → 升级迁移 → 删除过时代码与节点级对照 → 用真实配置文件夹验证迁移（`SLUICE_MIGRATION_SAMPLE`）。
- **11-21 规划 B、C**：sing-mux、juicity、Brutal、mieru；模块、规则集管理、局域网连接与网关模式、策略编辑器。
- **11-21 JavaScript 脚本**（阶段 0–5）：QuickJS-NG 执行宿主与 HTTP 钩子，规则、DNS、事件和定时任务，应用脚本页与通知，集成测试与用户指南第 7 节。
- **11-21 服务端**：待付订单报价 24 小时有效、待付上限；授权流水（`entitlement.rs`）与菜单进程身份校验。
- **11-21–22 审查**：codex 分 28 片全量审查，发现核实后分批修复（`.codex-brief/fix/`）。
- **11-22**：Claude 桌面账号额度提醒与一键切换；客户端布局、DNS、重写与配置列表编辑入口整改。
- **11-23**：断网保护误拦本机回环（`lo0` 无状态放行）；联网可用性与守护重复提示（`NetworkHealth`）；配置流程与全局界面改版后按用户要求回退整体改版、保留问题修复；请求图标、配置、Token、桌面卡片整改。
