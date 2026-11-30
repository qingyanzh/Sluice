# 开发进度与规划

开始新的开发前先读这份文档：它记录现在到哪一步、接下来做什么、改动前要知道的设计，以及验证方法和本机环境的坑。每次开发结束时更新它：“开发记录”最上面加一条，“当前状态”“规划”按实际情况改。这样新会话不需要回看对话历史。

用户可见的行为写在 `user-guide.md` 和 `README.md`，测试用例写在 `test-matrix.md`，代码分布写在 `AGENTS.md`；这里只写进度、规划和开发时需要知道的背景。各版本的提交、构建号和回滚备份记在“发布历史”。开发记录只详细保留最近两天，更早的按主题收成摘要，逐条全文在摘要标题下注明的提交里。

## 当前状态（2026-11-29）

- **已发布**：正式版 2.1.6（2026-11-29），发布源码 `28a3ec7`（基于 GitHub 最新主线 `13b83fb`），已推送 `main` 并部署网关。两份原生 DMG 共用构建号 `20261129163307`（UTC）；官网只提供 Apple 芯片/Intel，旧通用更新源为空兼容占位。历史安装包仍保留。
- **本次主线**：统一按压、悬停、实时数字、加载与出现过渡，规则/成员/模块拖动排序及多选操作，账号页缓存与 ChatGPT 额度提醒、自定义提醒线。
- **安装包**：`dist/Sluice-2.1.6-{apple-silicon,intel}.dmg` 已发布；ad-hoc 签名、hardened runtime，未公证，未在本机安装。
- **本次验证**：内核 734 项通过/1 忽略，Clippy 与两套依赖审计通过；Swift 850 项/11 跳过、无失败，快照无差异；Linux 77 项及 Clippy 通过，官网 16 项、更新源 4 项、构建复用 6 项、发布脚本 4 项通过。两包完整性/架构/版本/公钥/签名及公网更新源、下载校验通过，网关复用已验证的服务二进制、未重启，数据库 schema 15、quick_check 正常。真实拖动、动效、权限、Sparkle 通知和休眠验收仍待专用机。
- **本机配置**：`Sluice-resip.conf` 已按节点库方式显式声明 `[Node Scope]`（RESIP），出处及原值保留在应用历史；本次未操作本机代理、Helper 或配置。
- **只在本机的测试数据**（均被忽略）：截图基准图 `apps/macos/Tests/SluiceAppTests/Snapshots/`（`SnapshotBaseline` 比较用）、模糊测试语料 `fuzz/corpus/`（`scripts/fuzz.sh` 用）。
- **CI**：工作流已改好，但 GitHub 账单问题让 11 月 7 日以来所有任务在 3 秒内未启动即失败；需用户在 GitHub 的 Billing & plans 处理后 `gh workflow enable CI`。在此之前发布前按 `docs/release.md` 0.2 在本机跑同样的检查。
- **需要真机确认**（本机按约定不开代理、不碰 Helper，见“验证 → 本机约束”）：
  - Helper：协议 9 的降权与出站套接字、开机启动与调用方校验、应用崩溃接管与网络保护（测试矩阵 T-80–T-82、T-84）；新 Helper 的日志轮换、系统代理例外、utun `FD_CLOEXEC`。
  - 隧道先连上游再回应用握手（vendor/ipstack）：真机上开增强模式，确认正常浏览无变慢、失败的连接立即被拒绝（虚拟机已验证，见开发记录）。
  - 网络：NE 隧道重启、配置路径同步、外部断开检测；同网卡换网 DNS 跟随；无可用 IPv6 时直连不再等满 10 秒；网关模式与局域网设备；其他程序逐个服务写 PAC 时 Sluice 最终改回。
  - 守护与 fake IP：Chrome 里 Gemini 登录不再被复核断开；Gemini 桌面应用经系统代理连 fake IP、虚拟地址表跨内核重启保留（T-85）。
  - 模板：版本与来源、改名迁移、路由、GeoSite（T-83）。
  - 唤醒与网络状态（2026-11-29）：真机休眠唤醒后通知里不再有成批的更新失败与出口检测失败，日志出现 `network … after sleep` 与随后的 `network online`，暗唤醒期间不做后台更新（T-17）。
  - 其他：脚本子进程能否进入沙盒（“内核实际状态”里脚本是否为“沙盒子进程”）；72 小时长跑。

## 产品定位（2026-11-20 定）

- Sluice 是**功能强大的专业网络代理软件**。主线是**自定义配置**：策略组、规则、DNS、MITM、重写等能力要完整、专业，按专业用户的需要来做。
- **智能配置是给新手的兼容选项**：规则由 Sluice 托管、随模板更新，可以取消托管，取消后就是一份自定义配置。新功能先保证自定义配置完整，智能配置只要能用、不出错。
- **导入只取节点**：不论导入什么，只得到节点；配置的分流规则都在 Sluice 里写。
- **节点全局共享**：订阅、手动节点和链路属于整个应用，不属于某份配置；配置只决定怎么分流。
- **Surge 只作参考**（2026-11-25 定）：按对 Sluice 用户的价值决定做不做，不为兼容而做。取舍清单见“规划 → 已定不做”。

## 关键设计（改动前先看）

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

- **2.1.6 已发布**：GitHub 最新代码及官网双架构安装包已部署，服务端源码未变、两个服务未重启；后续按需安排专用机验收。发布前在专用机复核 Helper 的一次授权、修复后继续接管（T-11、T-62–T-63、T-84），以及新版本提醒（T-27）；不在日常使用的本机安装 Helper 或接管网络。

**I. 全面优化**（2026-11-27 定，完成的部分见“已完成的规划”）：
1. **代码审查的其余部分**：`3ab1c6b..53b7b8d` 的高风险部分已审（5 条发现全部修复）；`53b7b8d` 之后的内核改动看过 `yaml_nodes`、`subscription`、`guard`（无新发现，节点导入的问题由 mihomo 对照找到并修复）。其余约 2.7 万行（其余内核、界面、脚本与网站）未审，按“验证 → 代码审查”的方法分块继续。
2. **恢复 CI**：被 GitHub 账单挡住，见“当前状态”。
3. **长时间运行**：24 小时长跑 2026-11-27 13:00 起在本机运行（合并后的代码，`nice` 运行，二进制与日志在 `~/Library/Logs/Sluice/soak/`，日志 `soak-20261127.log`）；跑完看末尾的泄漏判断并记入开发记录。72 小时的那次另找机器空闲时跑。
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

发布流程见 `docs/release.md` 第 0 节，服务器步骤见 `deploy/UPGRADE-GUIDE.zh.md`。每次都做的核对不再逐条记录：部署前查服务器磁盘与构建任务并备份（SQLite 在线一致性快照、原官网、更新源、模板与 GeoSite、服务二进制）；两份原生 DMG 的镜像完整性、版本与构建号、架构、授权与更新公钥、代码签名、hardened runtime（2.0.3 起）和 Helper `RunAtLoad`；安装包、模板与 GeoSite 的 Ed25519 签名用发布公钥独立验证；按安装包 → GeoSite → 模板 → 官网 → 更新源的顺序上线；`server/` 不变时沿用服务二进制并核对两个服务的 PID 与启动时间；健康、守护预设 ETag/304、未授权 401、错误报告 400、schema 检查；公网文件与本地一致、更新源 `Cache-Control: no-cache`、当前两包 HTTP 200，并从网关以外完整下载一次 Apple 芯片包。按本机约定不安装应用、不更新 Helper。

| 版本 | 日期 | 发布提交（基于主线） | 构建号（UTC） | 测试（内核 / Swift 选定） | 回滚备份（`/root/sluice-upgrade-backups/`） | Apple 芯片包 SHA-256 |
| --- | --- | --- | --- | --- | --- | --- |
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

### 2026-11-28 发布 2.1.2

- **范围**：用户要求部署 GitHub 最新主线 `f15284e`，发布提交 `511269e`，应用版本 2.1.2，三架构统一构建号 `20261128195856`。包含隧道失败语义与 IPv6 阻断、守护误报修正、引导与提示、接管状态唯一来源、可调整大小的设置窗口、整体排版，以及官网访问统计、守护审核与后台设计；数据库迁移 14 → 15。未跟踪的两份宣传视频不加入提交或归档。
- **流程简化**：服务端测试与 Clippy 只在目标 Linux 跑一次；沿用编译缓存，省去打包前额外的 release 构建，打包与 Linux 构建、已完成 DMG 上传重叠。复用本日相关隧道与 IPv6 的虚拟机实验记录，不再重复整套受宿主机网络影响的联网测试；这些记录的失败项与真机待验项仍保留。步骤已更新到 `docs/release.md`。
- **部署前**：确认服务器无构建任务后清理 apt 下载缓存；没有新失败构建残留，保留当前/回滚版本、数据库与备份、下载包、扩展和可复用缓存。根盘约 22 GB、数据盘约 16 GB 可用，两项服务正常。回滚备份 `/root/sluice-upgrade-backups/release-2.1.2.cupw0r8l`；数据库副本及线上停写迁移都已检查完整性、外键，并比较所有已有表的全部字段与行，均通过。
- **验证**：内核 724 项通过/1 忽略，内核 Clippy、内核与服务端依赖审计通过；Swift 选定测试 808 项/11 跳过/零失败（含快照）；Linux 服务端 71 项测试与 Clippy 通过，Linux 正式构建及 schema 15 副本迁移验证通过，所有原有表的字段与行保持一致；网站 10 项、更新源脚本 2 项测试通过。三架构镜像、版本/构建号、架构、授权公钥、代码签名及 hardened runtime 检查通过；三个包、两份模板与 GeoSite 的 Ed25519 发布公钥验签通过，模板 67 个主机路由检查通过。网关切换、两项服务、接口鉴权、守护 ETag/304、授权公钥与二进制哈希核验通过，官网完整目录与源码一致；独立扩展文件校验不变。公网网站、三个更新源、模板/GeoSite 与 no-cache、当前两包 HTTP 200/长度及 Apple 芯片包完整下载 SHA-256 均通过（24,632,157 字节，含重试 31.39 秒）。本机把域名解析为 fake IP `198.18.0.87`，普通域名 curl 失败；外部验收用 `--resolve sluice.top:443:206.187.208.55` 保留 TLS 证书与域名校验，未改本机网络。未在本机安装或接管网络。


### 2026-11-28 本机 Sluice-resip 配置语法整理

- **范围**：按用户要求检查本机正在使用的配置，对照 `src/config.rs`、`src/dns.rs`、`src/guard.rs` 和现有用户指南。原有 DNS 单行 JSON、`use=RESIP` 与守护语法均有效，没有已删除的旧式订阅组写法。
- **更新**：空的 `[Subscription]` 改为 `[Node Scope]` / `subscription = RESIP`，两个组改用 `use=*`，让应用“使用节点”与实际组成员共用范围；整理 DNS JSON 空格及配置说明。保留原有分流顺序、DNS 服务器、监听端口、测速参数、MITM 与出口守护值；不改节点库和选择文件。通过项目 `ProfileHistory.record` 保存旧版本后原子替换配置，备份为 `.history/Sluice-resip.conf/20261128T200032.555Z.conf`。
- **验证**：`cargo build --bin sluice`；源码构建与已安装内核的 `check --structure`、`check --cached` 均通过。载入前后 catalog 的 2 个节点、5 个组的成员及测速参数、28 条规则一致；运行内核日志确认自动热载入，PID 与策略选择未变，`/v1/problems` 为空，节点库和选择文件 SHA-256 未变。未打包；产品行为和后续规划无需调整。


### 2026-11-28 接管说法唯一来源、日志字重、设置窗口、整体稍紧凑

- **分支清理**：按用户要求删除全部其他分支，只留 `main`。`admin-analytics`（本地、远端及工作目录 `Sluice-admin`）上未合并的一个提交 `9c59de8`（网关计数的访问统计、后台账号排序、设备导出 CSV、概览“运营指标”与访问导出）随之放弃；其中访问统计 `main` 已另行实现（迁移 15），其余三项 `main` 没有。`codex/release-2.0.6`、`codex/release-2.1.1` 已完全包含在 `main` 里。
- **测试包**：用户要求打包。提交 `40e3315`，`BUILD_ARCH=arm64 scripts/build-dmg.sh` → `dist/Sluice-2.1.1-apple-silicon.dmg`（构建号 `20261128194212`，SHA-256 `ce5cbc6f…7592273e`，ad-hoc + hardened runtime）；未提升版本号、未发布、未安装，Intel 与通用包未重建；已发布的 2.1.1 Apple 芯片包仍在 `dist/archive/`。
- **“系统代理 + 增强模式”仍出现在设置里（反思）**：接管状态的说法在首页和设置“网络接管”页各写了一份，上次只改了首页，没有查同一说法的其他副本；“系统代理指向已停止的内核”的判断也有四份（首页、设置、顶部通知条、工具栏按钮），条件还略有出入。现在 `Core.proxyWithoutCore` 和 `Core.takeoverDescription` 是唯一来源，四处都从它取。
- **字体发细**：日志一行全用等宽常规字重，进程名、规则、策略又是浅灰，中文在等宽字体里换用苹方也偏细。规则改为：只有地址、端口、规则值这类需要逐字对齐的用等宽；进程名、策略名、节点名用正文字体（中等）；浅灰的等宽文字一律中等字重（新令牌 `DS.codeSecondary`，`DS.codeSmall` 改为中等），日志的时间与“信息/调试”级别同理。
- **设置窗口**：原是 SwiftUI 的 `Settings` 场景，系统给它的窗口不带“可调整大小”（之前补标记的做法在真实应用里不生效，`ResizableSheetTests` 里检验那种做法的测试已删除），侧栏是自拼的材质，颜色与主窗口不同。改为普通 `Window`（id `settings`）+ 与主窗口相同的 `NavigationSplitView` 侧栏；⌘, 由 `SettingsWindowButton` 打开，侧栏“设置”、首页“接管方式”等入口都打开它。实测：测试副本里设置窗口侧栏与主窗口同色，拖动右下角从 1000×720 调到 927×662。
- **整体稍紧凑**（侧栏行高 32 pt 按用户要求不变）：页边距 28→24、卡片内边距 20→16、卡片间距 16→12、分区间距 24→20、控件高 34→30、主按钮 36→32。全部在 `DS` 令牌里改，前后整窗对比确认排版比例不变。
- 验证：`swift test` 842 项中原有 1 项检验旧设置窗口做法的测试已删除，其余全部通过；页面与对话框快照基准已重录。

### 2026-11-28 重开误报泄漏（根治）、提示重新设计、新手引导窗口、快照不读本机

- **测试包**：用户要求打包。提交 `4918e35`，`BUILD_ARCH=arm64 scripts/build-dmg.sh` → `dist/Sluice-2.1.1-apple-silicon.dmg`（构建号 `20261128191015`，SHA-256 `4ed5b714…f520c81dd`，ad-hoc + hardened runtime）；未提升版本号、未发布、未安装，Intel 与通用包未重建。已发布的 2.1.1 Apple 芯片包仍在 `dist/archive/Sluice-2.1.1-apple-silicon-release.dmg`。
- **“保留断网保护退出后重开就报泄漏”（根因与修复）**：泄漏扫描把 SYN_SENT（只发出了连接请求）也算作在传输的连接（`process::tcp_carries_traffic` 与应用 `GuardFlowFeed` 都是 2…4）。断网保护开着时 pf 丢包，应用的连接停在 SYN_SENT；重开后增强模式起来前扫描就运行，过了宽限期便判为“绕过 Sluice”，其实什么都没离开本机。虚拟机实验确认：pf 丢弃的连接一直停在 SYN_SENT。按“泄漏 = 流量确实离开、对方确实收到”重定义：TCP 只算已建立（`process::tcp_reached_peer`，仅 ESTABLISHED，两处同步），真正连通的仍会在宽限期后报出；UDP 无握手，断网保护开着时 pf 拦下所有不走隧道的数据报，应用不再把这时的 UDP 记录报为泄漏（`EgressGuardState.left`，页面与通知共用）。当时的日志已轮转，无法回溯那次 Codex 记录的具体经过，以上依据代码与实验。
- **提示重新设计**：`Notice` 标题从 15 号粗体降为 14 号中等，更紧凑；按钮改用页面的控件底色，深色哑光按钮在静止时也有一道淡边（原来在带色调的提示底上看不出是按钮）。额度提醒改为专门的 `ClaudeQuotaNotice`：额度类型与账号、剩余比例的进度条和数字、重置时间、建议切换到哪个账号分行显示，按钮只写“切换账号”；系统通知和事件列表用同一份文字（`ClaudeQuotaWatch.text`，按“剩余”计，与账号卡片一致）。事件列表时间只到分钟、今天的不带日期。“代理内核意外退出”原归为“状态”，改为错误（上一轮“状态事件不标未读”后它会不再点亮铃铛，这里一并修正）。
- **新手引导独立窗口**（`Guide.swift`，`Window` id `guide`）：四步（添加节点、选择分流方式、开启系统代理、可选的出口守护），每步写明为什么和怎么做；“带我去”打开主窗口对应页面，并用强调色光环标出要点的控件（`guideAnchor`：节点页“添加”、规则页“添加规则”、工具栏“系统代理”、守护页“添加守护”），光环出现时收拢一次后静止，点一下控件或该步完成即消失。完成状态读应用实际状态。首页的清单收成一行（进度、下一步、“打开引导”），命令面板“显示新手引导”打开窗口。
- **设置页**：带状态的行（如辅助程序“需要更新 · 维护前请先关闭…”）原来单行截断，现在最多两行。
- **快照不再读本机**：首页快照原来读真实的出口 IP 检测（时机不定导致偶发失败）、本机网卡地址和系统代理状态（基准图里有本机 IP）。`Core.ipLookup`、`localAddresses`、`systemProxyStatus` 可注入，页面快照用固定数据。新增快照 `sheet-notices`、`sheet-events`、`sheet-guide`。
- **实测**：测试副本（`dev.sluice.Sluice.qa`）连接独立端口的测试内核，日志用 `SLUICE_LOG_DIR` 指到临时目录；验证了引导窗口打开、步骤状态、“带我去”后工具栏“系统代理”出现光环，设置页各分区。更正上一条：你的降权内核本身也写 `~/Library/Logs/Sluice/sluice.log`，那次日志丢失不能确定是测试内核覆盖所致。
- 验证：内核 `cargo test` 724 项通过；`swift test` 842 项通过、11 项跳过、0 失败；基准图已重录。

### 2026-11-28 用户实测发现的问题：导航、接管说法、节点刷新、守护覆盖、微信 IPv6（根治）

- **微信图片（根因与修复，内核）**：本机没有 IPv6，但增强模式默认开着 `block-ipv6-bypass`，把 IPv6 也路由进隧道，并给隧道一个 `fdfe:dcba:9876::1`（ULA，全局范围）地址。上一轮“先连上游、失败即拒绝”只让每条连接得到 ECONNREFUSED。虚拟机实测：没有 Sluice 时，IPv6 连接立即 EHOSTUNREACH（65，无路由）；经隧道是 ECONNREFUSED（61，对方拒绝），去掉 ULA 也一样。应用把“拒绝”当成该服务器的问题，换下一个 IPv6 地址再试，日志里微信每分钟约 100 次 IPv6 连接（约 20 个图片服务器地址）。修复：网络没有 IPv6 时，隧道只配链路本地地址 `fe80::1`（`TUN_LINK6`），`::/1` 与 `8000::/1` 以 `-interface <utun> -blackhole` 绑在隧道上（`HELD_IPV6`、`HOLDS_IPV6`）。应用立即得到 EHOSTUNREACH，与真实网络一致，`getaddrinfo` 仍只给 IPv4；路由比任何默认路由更具体，之后出现的 IPv6 也走不出去；网络获得 IPv6 时 `refresh_pinned` 返回 `Restart`，重启增强模式改为正常捕获。阻断路由一开始指向 `::1`，T-86 发现 netops 被强杀后路由留在系统里，下次启动还被 `route get -inet6 default` 读成网关 `::1`。现在路由绑在隧道上，kill -9 后随隧道消失；`gateway6_of` 也忽略 BLACKHOLE/REJECT 路由。netops 白名单只放行这两段、本内核自己的 utun、`-blackhole`（`privileged::check` 及测试）。`scripts/tun-check.sh` 在无 IPv6 时检查阻断路由与 errno 65。
- **虚拟机验证**：直接探测（无 Sluice / 修复前 / 修复后的 errno、`getaddrinfo`、kill -9 后路由）如上。T-86 两轮：新增的两项 IPv6 检查通过，`default via ::1` 消失，路由与 DNS 的恢复各项通过。失败的 7 项都是联网检查：虚拟机的 DNS 经宿主机，本机开着增强模式，拿到的是宿主机 Sluice 的虚拟地址，虚拟机里出不了网，与改动无关。真机上微信是否恢复尚未验证（需要装新包）。
- **接管方式打开了“扩展”**：设置窗口按 `settings.pane` 回到上次看过的分区，首页“接管方式”只调用打开设置，没有指定分区。加 `SettingsWindowPane.select()`，打开设置的入口先选分区：接管方式 → 网络接管，导出诊断失败 → 诊断与反馈。
- **全部跳转核查**：逐条核对应用内跳转、通知按钮、菜单项、命令面板与名称是否一致。另修两处：通知的“编辑策略组”“编辑节点范围”原来只停在页面，现在打开对应编辑器（`Core.requestedGroupEdit`、`requestedNodeScope`）；被关掉的扩展页不会再被通知打开。
- **接管方式文字**：增强模式本身包含系统代理，两者都开时只写“增强模式”。
- **节点页刷新列表无反应**：原来只重读本地文件，且 5 分钟内跳过节点目录读取，点了通常什么都不变。现在会重新下载订阅、读取全部节点，按钮内显示进度，失败时提示。
- **出口守护未开增强模式时显示“守护中”**：只靠系统代理时，不读系统代理的程序会绕开守护，只能事后由 `Guard::sweep` 发现。`Core.guardCoverageGap` 在有守护、内核运行且未开增强模式时，把状态改为“部分生效”，页面给出“出口守护部分生效”和“开启增强模式”按钮，副标题写“仅经系统代理”并保留断网保护状态。
- **测速按钮**：策略组卡片和节点来源标题里的圆形测速按钮改为与“…”相同的样式（静止时只是符号，悬停才出现玻璃底），测试中原地显示进度，不再用循环脉冲动画。
- **实测（真实运行的开发版）**：测试副本独立标识 `dev.sluice.Sluice.qa`，连接配置副本起的普通用户内核（独立端口，关掉增强模式、严格模式、断网保护），逐页操作。由此又修三处：“开始使用”第 3 步与主卡的“开启系统代理”重复（步骤只保留说明）；“内核已启动”等状态事件让铃铛常亮未读点（状态类不再记未读）；刷新按钮工作时变窄（文字不变，图标换成进度）。**失误**：测试内核把日志写进了 `~/Library/Logs/Sluice/sluice.log`，覆盖了用户本机的应用日志；以后测试实例要用独立日志目录。
- **未完成 / 未验证**：退出时保留守护、重新打开后报“流量泄漏”的问题，判定逻辑本身正确（经隧道的连接已排除，这次判定的是走物理网卡的 Codex 连接），但当时的日志已轮转，无法确定是断网保护没生效还是其他原因，需要在虚拟机里复现完整流程。新手引导独立窗口、账号额度提醒等提示的重新设计尚未开始。活动页快照的 IP 卡片受真实出口检测的时机影响，偶尔不一致（老问题）。
- 验证：内核 `privileged`、`sysnet` 测试 19 项通过，clippy 无错误；`swift test` 842 项通过 841 项，唯一失败即上面的 IP 卡片时机问题。

### 2026-11-28 界面质感：活动页状态图标改为玻璃按钮；空状态与节点来源

- **测试包**：用户要求打包。提交 `6365031`，`BUILD_ARCH=arm64 scripts/build-dmg.sh` → `dist/Sluice-2.1.1-apple-silicon.dmg`（构建号 `20261128175709`，SHA-256 `dc1d3754…84a1a`，ad-hoc + hardened runtime）；未提升版本号、未发布、未安装，Intel 与通用包未重建。已发布的 2.1.1 Apple 芯片包先复制为 `dist/archive/Sluice-2.1.1-apple-silicon-release.dmg`（`82069d74…5a02e`）。
- **状态图标**（`Components.swift`）：`StateOrb` 原是实色圆片加白色符号，深色下浅绿底白符号对比不足、显得平。改为 Liquid Glass 按钮，玻璃本体抽成 `GlassLens`：顶部左侧与底部右侧的边缘高光、底部聚光；点亮的状态浅色是实色镜片加白色符号，深色是半透明深色镜片、符号用状态色，深色不加光晕；关闭是无色玻璃、符号 `DS.ink3`。核心状态按电源按钮的隐喻：运行和停止同一个电源符号（亮绿/无色），启动为琥珀省略号，失败为红色感叹号；系统代理仍指向已停止的内核时（`StatusOrb(attention:)`）为琥珀感叹号，原来这种情况图标还是灰色停止。工作中只有一圈静止的细环；进入工作状态时一道高光扫过一次（0.9 秒，“减少动态效果”时不播），不循环。出口守护页和桌面卡片共用，同时生效。
- **空状态**：`EmptyState` 的符号放在无色 `GlassLens` 上。请求页按原因区分：内核未运行、暂无请求/活动连接、筛选后为空（只有这时才给“清除筛选”）；原来不论原因都写“没有匹配的请求”。节点页来源下没有节点但没有搜索或地区筛选时显示“此来源暂无节点”。
- **节点来源失效**：记住的来源（`nodes.source`）是已删除或改名的订阅时，节点页显示空列表、左侧也没有选中项。`NodeSourceList.settle` 在出现和订阅列表变化时把它退回“全部节点”。
- 菜单栏延迟标记的圆角与模式标记统一（4.5）。其余菜单行沿用系统绘制，逐项核对后未改。
- **快照**：新增 `sheet-status-orbs`（五种核心状态与三种守护状态，浅色与深色）；页面快照改用测试自己的 `defaultAppStorage`，不再受其他测试写进标准偏好的 `nodes.source` 影响。更新了 activity、dashboard、guard、nodes、requests、subscriptions 的基准。改动前后的对比图在会话便签目录。
- **第二轮（用户指出质感没有做、截图看不出来）**：
  - 截图看不出质感的原因有三个，都已解决：基准图按每点一像素保存，边缘高光和阴影被压平；悬停是静态图拍不到的；深色截图走的是浅色的玻璃路径（深色卡片与控件的“哑光”由应用级外观 `InterfaceTheme.current` 决定，测试只设了窗口外观），与真实深色界面不同。现在 `SLUICE_RETINA_SNAPSHOTS=<目录>` 额外导出原始分辨率的 `@2x` 图（不参与比较）；`previewHover` 环境值让所有按钮样式按悬停绘制，新快照 `sheet-interaction-states` 把每种控件的静止与悬停并排；页面快照同时设置应用外观，深色基准图因此全部更新为真实的哑光样子。
  - 用 2x 图逐页看出并修掉的问题：悬停在次要按钮、圆形按钮、菜单上几乎看不出，深色下完全没有变化（哑光加亮边，浅色加深边框和阴影，主按钮提亮更明显）；可点的卡片和首页事实行没有悬停反馈（新增 `TileButtonStyle`、`RowButtonStyle`）；行内链接没有悬停（`InlineLinkStyle`，手形指针）；活动卡片里“全部请求”等跳转改为行内链接；“开始使用”是卡片套卡片（改为细线面板，加三段进度）；规则页“离线匹配/内核判定”是一行孤立的说明字（改为状态标记）。
  - 主卡底色改动（浅色顶部加色调、告警时橙色）用户否决，已撤回；只改颜色不是质感。
  - 试过把浅色卡片改成纯白以增强对比，但 `#FAFAF9`（不刺眼、卡片上的按钮和输入框为纯白）是此前定下的，已撤回。
  - 2x 图里胶囊（出站路径、“本机 IP”、“更多”悬停）两端像被切平，是快照用的 `cacheDisplay` 绘制胶囊描边的问题：同样的形状经 SwiftUI 的 `ImageRenderer` 绘制正常，应用里也正常。看 2x 图时不要把它当成界面缺陷。
- **第三轮（清晰与流畅）**：
  - 共用分段控件 `GlassSegmented` 不可用时原来和可用时一样（策略页内核未运行时点了没反应），现在文字褪色、选中项去掉强调色，策略页出站模式另有提示“启动内核后可切换出站模式”；未选中的分段悬停时有淡底。
  - 首页“接管方式”在系统代理指向已停止的内核时显示为“系统代理…核未运行”（截断）：值只写“系统代理”，“内核未运行”放到标签旁。
  - 首页同一条警告出现两次（顶部通知条“系统代理已开启，但内核未运行”和主卡，各带一个“关闭系统代理”）：活动页不再显示通知条，其他页照旧。
  - 主按钮（`DS.accentGradient`）原是从宝石蓝斜向过渡到靛紫的三段渐变，下面一圈蓝紫光晕；改为同一个宝石蓝自上而下由浅到深（如光照在玻璃按钮上），阴影收成贴近按钮的一道，悬停时略长。深色仍是平涂。
  - 新增快照 `page-sidebar`；`SLUICE_RETINA_SNAPSHOTS` 时另导出整个主窗口 `page-window`（含本机网络信息，只供查看，不录基准）。
  - 深色主卡的色调随状态切换时淡入（0.3 秒），不再突变；通知条和链路节点重排的动画改用统一的节奏（`easeOut 0.2`、`DS.spring`）。
- 验证：`swift build`；`swift test` 842 项通过、11 项跳过；全部页面快照基准已重录。

### 2026-11-28 隧道连接语义根治；管理后台重新设计

- **隧道对连不上的目标不给回应（根因）**：ipstack 收到 SYN 立即回 SYN-ACK；连接对象被丢弃时既不发 RST 也不发 FIN。于是增强模式下任何连不上的目标（无路由、节点故障、REJECT、直连被拒）在应用看来都是“连上了然后没反应”，只能等自己的超时。虚拟机实测旧内核：网卡只有链路本地 IPv6 时连微信图片服务器的 IPv6 地址，连接建立后读不到数据也收不到复位；微信因此一直卡在 IPv6、不回落 IPv4。上一条记录里只针对 IPv6 的 `tun::Ipv6Refusal` 是补丁，已删除。
- **设计**：隧道对应用的回答与真实网络一致。
  - TCP：vendor 的 ipstack（`vendor/ipstack/SLUICE-PATCH.md`）把 SYN-ACK 推迟到 `IpStackTcpStream::accept()`（或第一次读写）；`tun::handle_tcp` 先 `dispatch_with` 连上游，成功才 `accept()`；失败或 REJECT 时丢弃连接，补丁回 RST|ACK，应用的 `connect` 立即得到“连接被拒绝”。必须先读首包的连接（丢失的虚拟地址、守护或 MITM 的名称嗅探）仍先握手，之后失败时丢弃即发 RST，不再悬挂。重复的 SYN 会重答 SYN-ACK。
  - UDP：`IpStackUdpStream::refuse` 回 ICMP / ICMPv6 端口不可达；路由拒绝、出站打不开、或出站在收到任何回包前结束时调用。直连 UDP（`udp::direct`）在第一次发送就因不可达（无路由、无源地址、被拒）失败且从未收到回包时结束关联。
- **虚拟机验证**（只改虚拟机网络，网卡设为仅链路本地 IPv6）：微信 IPv6 地址的 TCP 与 UDP 都在 0.00 秒得到 ECONNREFUSED（旧内核：TCP 建立后挂住，UDP 超时）；REJECT 0.01 秒、关闭端口 0.23 秒；可达的 TCP 照常连上，DNS 走 TCP 经隧道正常。虚拟机经宿主机 NAT 上网，宿主机开着 Sluice，所以虚拟机访问外网站点本来就不通（不开 Sluice 也一样），这部分没法在虚拟机验证。T-86 回归结果见下。
- **管理后台重新设计**：后台单独一份样式 `website/assets/admin.css`（只有 admin.html 加载），统一的间距、圆角和字号；侧栏、顶栏、页头、工具栏（分段控件筛选）、表格和表尾成为每页同一套模板。概览按“经营怎么样 → 走势 → 待处理 → 刚发生什么 → 构成”重排：5 张指标卡（与上一周期比较、迷你趋势线，点击切换主图）、带坐标轴和悬停数值的主趋势图、待处理收件箱（含守护待审数）、最近订单/最新注册/待处理反馈、官网/授权/设备三张带标签页的构成卡。服务端概览接口加 `previous`（上一周期汇总）与 `guard_pending`。
- 验证：内核 723 项通过；服务端测试通过；网站测试通过；本地网关上核对了概览（1600、1000 宽，浅色与深色）、订单与守护审核页。

### 2026-11-28 微信图片、守护误报、更新提示、官网访问统计与后台排版

- **微信图片加载慢或失败**（本机日志）：最初用只拦 IPv6 的 `tun::Ipv6Refusal` 处理，是补丁；已由上一条的隧道连接语义根治取代并删除。
- **“ChatGPT 未经 Sluice 连接”误报**：`guard::in_tunnel` 只认 IPv4 虚拟地址段，没有隧道的 IPv6 地址 `fdfe:dcba:9876::/64`，隧道里没有被转发的 IPv6 连接（上面失败的那些、内核重启前的连接）在 `sweep` 里算作绕过；运行中的内核 `others` 里有 64 条微信 IPv6 就是这样来的。已加上该网段。当时那条事件的原始记录已不在：事件不落盘，`monitor.leaks` 只在内核内存里，`core.log` 从今天 09:08 新 Helper 起才有。
- **新版本不提示**：本机开着 Sparkle 自动更新（`SUAutomaticallyUpdate`），自动下载时 Sparkle 不调用用户驱动，只等下次退出才装，常驻菜单栏的应用几乎不退出。实现 `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)`：发“Sluice x 已下载”事件，带“立即安装”，设置与菜单的“检查更新”直接安装。
- **可选扩展默认开启**：`OptionalFeature.onByDefault`，未设置过的用户视为开启；所有 `@AppStorage` 默认值用它。
- **守护主机审核**：上报包含 Google 登录、GitHub、Cloudflare、Sentry、sluice.top 等多家共用的主机，审核页被淹没。服务端 `guard::SHARED_HOSTS` / `shared_host`：这类上报不保存，已有的不列出。后台说明这一页做什么、批准的后果，按服务分组，每组可“全部拒绝”。
- **官网访问统计**（服务端 `visits.rs`，迁移 15）：`POST /v1/visit`，页面打开与下载点击各一次；只存每日汇总（浏览、访客、各页、来源域名、下载），访客按当天随机密钥的 HMAC 区分，次日删除密钥与摘要；不写 Cookie，排除爬虫与命令行客户端；网关转发 User-Agent。后台概览新增“官网访问”。隐私政策已写明。
- **后台排版**：内容区居中（最宽 1520），每行固定列数，最后一张落单的卡片占满整行，“最近操作/服务状态”移到页尾。官网首页滚动演示每步高度改为 `clamp(320px, 40vh, 440px)`，减少大段空白。
- **测试残留**：`~/Library/Preferences` 有 1698 个 `dev.sluice.e2e.*.plist`（1588 个是 cfprefsd 在删除后又写回的空文件，其余是被杀掉的运行）。`E2ELaunch.sweepEarlierRuns` 在每次 E2E 启动时删除 10 分钟前的。
- **日志里的其他错误**：集中在睡眠唤醒和换网时刻（网络不可达、引导 DNS 无应答），以及节点服务器 `u9.vimovox.com:8443` 拒绝连接，不是 Sluice 的问题。
- 验证：内核 721 项通过；服务端测试与 Clippy 通过；网站测试 10 项通过；应用相关测试通过，`sheet-settings-places` 快照因账号卡片行默认出现而更新基准；本地网关与账户服务上核对了后台概览（1600、1000 宽）、守护审核与访问上报。IPv6 拒绝只做了单元测试，未在真实增强模式下验证（本机约定不开增强模式）。未部署服务器，未打包。

### 2026-11-28 发布 2.1.1

- **范围**：按用户要求发布 GitHub 最新主线 `68ef6e3`，发布提交与网关源码快照为 `c95a7ee`；包括内核降权/netops 出站套接字、全账户断网保护、schema 14 守护使用统计、可选扩展、新手引导、外部程序节点与 HTTP/2 传输、Claude 会话随账号移动及旧逻辑清理。版本 2.1.1，三架构构建号 `20261128140909`（UTC）。未跟踪的两份宣传视频保留，不加入提交或发布归档。
- **部署前检查与备份**：服务器无构建任务，无新失败构建或传输残留；执行 apt 下载缓存清理，保留可复用的服务构建缓存、当前/回滚版本、数据库、备份、下载包和扩展。根盘约 22 GB、数据盘约 16 GB 可用，服务正常。回滚备份 `/root/sluice-upgrade-backups/release-2.1.1.yvxlih3q` 包含 schema 13 的在线一致性数据库快照（完整性通过）、原官网、更新源、模板/GeoSite 及原服务二进制。
- **本地验证**：`cargo test --locked` 720 项通过/1 忽略，内核和服务端 `cargo deny check`、Clippy 通过；本地服务端 69 项测试通过。Swift 808 项/11 跳过/零失败，排除 `MainFlowTests`、`TakeoverLifecycleTests`、`GlobalNodeTestTests`、`AppBatchRegressionTests`、`NodeLibraryCoreTests`、`NodeLibraryMigrationCoreTests`、`ProxyChainTests`，其余截图测试保留且通过。网站 10 项、更新源 2 项及模板生成一致性检查通过。T-86 仅在已有 Tart 测试虚拟机执行，不在宿主机安装应用、操作 Helper 或接管网络。

- **T-86**：使用同一份 2.1.1 源码构建的内核与 Helper，在已有 Tart NAT 虚拟机复跑。首轮降权模式的 10 MB 下载在 60 秒内只收到约 3 MB，Root 基准完整下载；保留首轮日志 `/tmp/sluice-211-vm-t86-first/` 后复测，Root 与降权模式均完整下载 10 MB，所有 T-86 检查通过（退出码 0，日志 `ci-logs/vm-t86/`）。STUN 在 Root 基准也不可达，按用例作为环境限制，不计降权失败。验证了协议 9、UID/GID、全账户断网保护、正常停止和两进程崩溃恢复；测试后确认虚拟机回到关闭状态。宿主机未安装应用、更新 Helper 或接管网络。
- **数据库副本迁移**：Linux 服务 69 项测试、Clippy、发布构建通过。新版账户服务在独立副本上从 schema 13 迁移至 14，完整性、外键及新增 `guard_usage` 表检查通过；账户、许可证、订单、设备、会话和试用记录的原字段逐项不变。迁移后的副本和原始在线快照均保留在本次回滚备份中，正式切换时另做停写快照并复验，见下条。

- **打包与签名**：三份 DMG 镜像完整性、包内版本/构建号、架构、公钥、代码签名、hardened runtime 与 Helper RunAtLoad 均通过。三个包、两份模板与 GeoSite 的 Ed25519 签名用发布公钥独立验证通过。模板仍为 `2026112501`、最低应用 2.0.3，GeoSite 沿用已验证数据；新内核对两套模板 67 个主机路由检查通过，生成官网后网站 10 项与更新源 2 项测试再次通过。

- **正式部署**：源码归档、脚本及全部发布文件在服务器 SHA-256 核对通过；安装 Linux 新二进制前停止两个服务并留存 `pre-switch.db`，用新二进制迁移线上库并生成 `post-migration.db`。schema 14、完整性/外键和原业务字段比较均通过，新增 `guard_usage` 表已上线；重启后的健康、守护 ETag/304、未授权 401、错误报告 400、授权公钥及二进制哈希检查通过。独立扩展所有文件哈希不变；部署后根盘约 22 GB、数据盘约 16 GB 可用。
- **公网验收**：官网、三个更新源、校验清单与模板/GeoSite 六文件均与本地一致，更新源与配套数据返回 `Cache-Control: no-cache`。三种 DMG HTTP 200，大小为 24,512,445 / 26,397,901 / 46,740,964 字节；网关以外完整下载 Apple 芯片包用时 14.38 秒，SHA-256 `82069d74ad48b018db00936e224a07e56d726d4297798759e77069c09065a02e`。普通域名健康检查也通过。未跟踪视频原样保留；宿主机未安装应用、更新 Helper 或接管网络，换网、休眠、网关模式及其余专用机验收继续待做。

### 2026-11-28 外部程序节点在应用里补齐；原生与外部程序的分界

- **应用**：`ExternalNode.swift`（解析、生成配置行、校验、`Core.saveExternalNode`、表单 `ExternalNodeForm`/`ExternalNodeSheet`）。“添加节点”分“粘贴节点 / 外部程序”；节点页显示程序名与本机端口；详情可编辑（改名同步所有配置）；链路保存时外部程序节点只能做第一跳；粘贴里的外部程序节点按 `node-type:external` 拒绝并指向表单。
- **内核**：宽松解析拒绝时给出 `node-type:external`；只有命令行内核可启动程序（`external::enable`），系统扩展里明确报错；链路里外部程序节点只能是第一跳；程序自身的连接（按进程路径）直连，避免环路；重载时只在新配置生效后结束不再使用的程序。
- **分界原则**：写入“兼容策略”（常见协议原生做，小众交给外部程序，看上报决定升级）；订阅里不支持的协议提示可用其客户端作外部程序节点。
- **验证**：内核 720 项通过，clippy 通过；应用新增模型测试与经真实内核的保存/编辑/改名/链路/粘贴测试通过；全量有 1 项偶发失败，重跑未复现。截图新增 `sheet-add-external-node`，重录 `sheet-add-node`。

### 2026-11-28 辅助程序更新偶尔失败、提示到设置里再次更新

- **现象**：安装或更新 Sluice 后，辅助程序更新弹窗点了更新，有时仍提示“辅助程序已重新注册，但仍无法启动，请在设置中修复辅助程序”。
- **原因**：重新注册（或安装兼容辅助程序）之后只用 3 秒超时检查一次；launchd 要先结束旧的 Helper、再按需启动新版本，这次检查常落在切换中间——还连着旧版本（报版本过旧）或新版本没起来（超时），就判为失败。另外启动时的更新检查、弹窗里的“更新”和接管前的 `ensureReady` 可能同时重新注册，后一个会把前一个刚注册的注销掉；首次安装刚批准时 Helper 还在启动，第一次检查失败也会被当成注册失效去重新注册，可能又要求批准。
- **修复**：`HelperRecovery.settle` 重新注册或安装后每 0.5 秒用新连接检查，最多 20 秒，直到新版本回答（`HelperClient.waitUntilReady`，兼容辅助程序安装、弹窗、更新后首次启动都改用它）；`HelperRecovery.ensure` 先检查一次，回答旧版本立刻重新注册，没回答先等最多 5 秒再判定；`HelperClient.repairRegistration` 合并并发调用。
- **测试**：`HelperRecoveryTests` 6 项（启动中的 Helper 不重新注册、旧版本立刻更新不等待、新版本稍后才回答也算成功、一直不行时在时限内报错且只重新注册一次）；辅助程序相关 33 项通过。真机更新流程（Sparkle 更新、DMG 覆盖安装）没跑，本机按约定不碰 Helper。
- **同一工作区**：另一个会话同时在改外部节点的界面（`ExternalNode.swift`、添加节点对话框等），全量测试里“添加节点”截图的差异来自它，与本次无关；本次只改 `Helper.swift`、`HelperRecovery.swift`、`CompatibilityHelper.swift` 和 `HelperRecoveryTests.swift`。

### 2026-11-28 核查本轮改动（外部节点、断网保护、可选扩展、使用统计）

- **范围**：用户要求小众协议等有反馈再做，先保证已有改动完备、能正常使用。逐项检查后修了四处。
- **外部程序节点**：① 清理不再使用的程序原来放在配置构建阶段，构建失败或新配置因订阅失败被拒绝时会停掉旧配置仍在用的程序，改到 `Reloader::install` 新配置生效之后；② 增强模式下程序连自己的服务器会进隧道、可能又被分给自己而成环，开着断网保护时它直连也会被拦——现在按可执行文件识别它的连接，直接 `DIRECT`（规则名 `EXTERNAL-PROGRAM`，测试 `the_programs_own_connections_leave_directly`）。
- **断网保护**：配置文件属于 root 时内核不拆分、以 root 单进程运行，新规则会拦下它的出站；现在它同样设有效组为内核组，Helper 按进程的有效组识别后放行。
- **可选扩展**：账号切换关闭后，之前发出的额度通知被点开时不再触发切换。
- **使用统计**：补服务端请求级测试（正常 204、非法安装编号 400）。
- **验证**：内核 719 项/1 忽略，clippy 通过；服务端 69 项通过；应用全量连跑 4 次，第一次有 1 项偶发失败（没捕获到名字），后 3 次全部通过；虚拟机 T-86 通过（10 MB 下载与 STUN 在 root 基线同样失败，脚本不计）。
- **未验证**：系统扩展后端能否启动外部程序；后台“守护使用情况”表只做了脚本语法检查，没在浏览器里登录后台看过。

### 2026-11-28 节点兼容：外部程序节点、HTTP/2 传输、routing-mark

- **依据**：线上“导入兼容”上报暂不读取（用户决定先开发、有反馈再调整），按公开配置对照基线里仍“暂不支持”的项挑能做的先做。
- **外部程序节点**：`src/external.rs`，`Name = external, exec=…, args=…, socks-port=…`。首次使用时启动、等端口就绪、经它的 SOCKS5 转发（`Upstream::with_program`），重载时结束不再使用的程序，内核退出时全部结束；只在严格解析里接受，订阅与模块带不进来。踩坑：内核主线程屏蔽了 SIGINT/SIGTERM/SIGHUP，子进程继承后结束不了，`pre_exec` 里解除。单元测试覆盖解析、按需启动、重载结束、订阅拒绝；端到端用 Python SOCKS5 程序经内核访问本机网页，内核退出后程序结束。
- **HTTP/2 传输**：`transport::Layer::H2`（一次 `PUT`，`:authority` 从 `h2-host` 随机取），配置行 `h2=true, h2-path, h2-host`，YAML `network: h2` + `h2-opts`，分享链接 `net=h2`、`type=h2|http`。与 v2fly v2ray 5.53（Homebrew 安装，Xray 新版已移除该传输）互通：VMess、VLESS、Trojan 经 TLS + HTTP/2 访问本机网页均为 200。内存测试验证方法、路径与主机。
- **routing-mark**：只在 Linux 生效，mihomo 在 macOS 同样忽略，按默认值处理。
- **对照基线**：`scripts/ci/node-compat-baseline.json` 去掉已支持的三项。
- **仍暂不支持**（mihomo 示例配置）：shadow-tls v1/v2（ss 与 snell）、snell 的 restls/jls、ss 的 jls 与 gost-plugin、SSR `auth_sha1_v4`、TUIC v4 `token`、mkcp、mekya、MASQUE 的 `private-key`、TrustTunnel 的 `health-check`、sudoku、shadowquic、easytier、tailscale、zerotier、gost-relay、rematch、`dns` 类型。
- **验证**：内核 718 项/1 忽略，clippy 通过。未打包。

### 2026-11-28 断网保护拦住全部账户、守护使用统计、可选扩展、新手引导

- **断网保护**：pf 规则由 `user >= 501` 改为拦住所有账户（`block return out quick proto { tcp, udp } all`），只放行回环、本地网络、内核组 `CORE_GID` 和 Helper 内核的 utun。内核的出站套接字由 netops（root）代建，原来按 root 放行；先试过按线程改组（`pthread_setugid_np`），虚拟机里内核连接全部超时——macOS 记录套接字身份用的是进程凭据，不看线程。改为 netops 起内核后 `setegid(CORE_GID)`（用户仍是 root，保持“本地网络”隐私豁免）。`scripts/vm/t86.sh` 加 root 与系统账户直连被拒两项，T-86 通过（10 MB 下载与 STUN 在 root 单进程基线同样失败，是虚拟机网络问题，脚本不计）。开着断网保护时，不经隧道的系统服务（时间同步等）连不上外网，用户指南已写明。
- **守护使用统计**：服务端 schema 14 加 `guard_usage`（每个安装每个预设一行，新报告替换旧的，保留 30 天），`POST /v1/guard/usage`（每安装每天最多 6 次），`GET /v1/admin/guard` 加 `usage`、`installations`，后台“守护主机审核”页加“守护使用情况”表。应用 `GuardUsageReporter` 每天随守护扫描上报预设与是否接管路由，开关“共享使用统计”（`guard.shareUsage`，默认开），只报预设编号，不报自建守护、节点、地址和流量。隐私页、`website/AUTH.md` 已写。
- **可选扩展**：`OptionalFeatures.swift`，“账号切换”“Token 用量”默认关闭，“设置 → 扩展”开启；关闭时侧栏没有该页（两者都关时没有“扩展”分组）、没有账号桌面卡片与相关命令、不运行 `AccountUsageRefresh`、`ClaudeDesktopRestore`、`TokenUsageStore` 记录。只开用量时页名为“Token 用量”。
- **新手引导**：`GettingStarted.swift`，首页“开始使用”清单三步（添加节点、选择分流方式、开启系统代理），按状态自动打勾；“自己写规则”记为已选（`gettingStarted.customRules`），起始配置自带的规则不算选择。命令面板“显示新手引导”重开。
- **顺带删除**：`ProfileKind.managed`（跟随来源）在上一轮后已不可达，连同“停止跟随来源”“完整导入”等文案删除。
- **账号页截图**：早已改为固定数据（见下方 11-28 的记录），连跑 5 次稳定；规则编辑器截图偶发一次差异，未复现，记入规划 E。
- **验证**：内核 712 项/1 忽略，clippy 通过；服务端 68 项与 clippy 通过；应用全量 834 项/11 跳过/0 失败；首页、设置、菜单栏与桌面三组截图基准按新界面重录（浅色、深色都看过）。未打包。

### 2026-11-28 删除整份配置转换与旧配置写法

- **范围**：产品只从订阅取节点，策略组和规则只来自 Sluice 模板。用户要求删掉为旧写法和整份配置导入留下的代码，只保留现行逻辑。
- **内核**：删除整份配置转换（`profile_import::convert`/`convert_named`/`convert_profile`/`convert_nodes_named`、`portable_settings` 等）与 sing-box 整份转换 `singbox_profile.rs`，它们只剩测试在用；`[Proxy Group]` 里的 `policy-path` 旧式订阅组（`expand` 里的整段展开、`subscription::import_groups`、`allow_followed_sources`、`reload`/`diag`/`relay` 里的分支）；`ssid` 组类型与不带前缀的网络条件；`Name = library` 的报错；节点别名 `SubscriptionNode.aliases`（只由旧式组赋值）；`yaml_nodes` 里只供已删测试用的三个函数。`import-groups`、`import-rules`、`template=true` 只能一起写，只用于 Sluice 模板（地址必须是 `sluice:template/…`），内核只看 `SubscriptionDef.template`；取消托管（`detach_reserving`）只处理模板，去掉了跟随外部来源的分支。
- **应用**：删除旧式订阅（`SubscriptionSource.isLegacy`、`PolicyOrganization` 的 `legacySources` 与复制分支、`SubscriptionChanges` 的 legacy 改名、节点页读 `[Proxy Group]` 订阅、`subscriptionNames`/配置摘要/删除/链路/编辑器里的 `policy-path` 组判断、`subscriptionSourceLabel`）、不带前缀的网络条件（`legacySSID`）、`importsGroups`、节点别名（测速只按节点引用记录，`measurementKeys` 删除，`probeURLs` 不再需要节点，`PolicyOrganization` 去掉 `nodes`）。
- **测试**：删去只覆盖已删功能的内核测试（整份导入 40 项、旧式组 4 项）；仍覆盖现行逻辑的改写或补回：订阅展开类测试改用 `[Subscription]` + `use=`，模板规则转换补为 `template_rules_expand_sub_rules_inline_providers_and_mrs_sets`，模板策略组解析的三项在测试里用本地辅助函数。应用测试相应改写（网络条件、策略组织、订阅组、停止时测速）。
- **验证**：内核 712 项通过/1 忽略，clippy 通过；应用全量 832 项、11 跳过、0 失败。内核源码净删约 1500 行，另删 `singbox_profile.rs`（811 行）。未打包。
- **注意**：已有配置里若还写着 `[Proxy Group]` 的 `policy-path` 组或不带前缀的网络条件，载入会报错，需改写为 `[Subscription]` / `SSID:…`（用户确认没有这样的配置）。

### 2026-11-28 删除升级迁移与过渡代码（只保留现行逻辑）

- **范围**：用户确认没有旧版本用户，要求全面核查，只保留最新的代码和逻辑。按“为从旧版本升级而存在”判断；配置语法与协议兼容（Surge 的 `policy-path` 组与无前缀 SSID 条件、Clash 的 `ws-path`/`ws-headers`、SS 旧式链接、TLS 1.2 的 SHA-1 签名、Claude 自己的旧凭据键）是现有功能，保留。
- **应用**：删除节点库升级迁移（`NodeLibraryMigration.swift`、订阅库第一版 `SubscriptionLibrary.swift`、迁移报告与 30 天“恢复到升级前”、配置列表的“需要处理/迁移后请检查”和“只保留本地组和规则…”、提示 `app.nodes_migrated`/`app.nodes_migration_failed`、`Name = library` 行的跳过）；Claude 账号的旧位置 `Sluice/ClaudeDesktop/`（`adoptLegacy`、`legacyRoot`）；“默认账户”改名；旧“应用分流”页的标记注释清理；事件流连着时每 30 秒为旧内核兜底读策略组（现在只靠 `policies` 事件，断开时每 2 秒一轮）。`ProfileStore(migratingFrom:)` 改名 `seed:`（没有配置时由 `sluice.conf` 生成第一份，是首次启动逻辑）。18 条无引用的英文文案删去。
- **内核**：删除 `reload::migrate_app_config`（旧监听端口 6152/6153 改为 6252/6253 并补默认直连规则）及其测试。
- **本机**：之前已删除 2.0.6 的 Code 会话链接迁移与 `separate`。
- **验证**：内核 755 项通过/1 忽略，clippy 通过（剩余警告来自 vendor 的 h3，原本就有）；应用全量 833 项、11 跳过、0 失败。未打包。

### 2026-11-28 Claude Code 会话不再用符号链接：列表随账号移动

- **现象**：Claude 里新开的 Code 会话重启后从列表消失。Claude 的 `main.log` 每次保存都报 `Failed to save session … ENOTDIR … open '…/claude-code-sessions/<账号>/<组织>'`；本机 11-27 12:15 之后再没有写入任何 `local_*.json`，对话记录（`~/.claude/projects/*.jsonl`）完好。
- **根因**（读 Claude 7.37095.0 的 `app.asar` 确认）：Claude 的 `privateFile` 模块把数据目录当作“可被它运行的代码写入”的边界，`mkdirPrivate` 建目录后用 `O_RDONLY|O_DIRECTORY|O_NOFOLLOW` 再打开、遇链接按“plant race”拒绝，边界以下每一层 `lstat` 遇链接拒绝；读取可以穿过链接、写入不行（日志原文 “writes there stay refused”），多硬链接的文件也拒绝，保存是 `.tmp` 再改名。所以 2.0.6 的链接方案列出、续接都正常（当时的真机验证只覆盖这两项），保存却全部失败且不提示。这是 Claude 有意的安全策略，任何链接或硬链接方案都不成立。
- **做法**（`ClaudeCodeSessions.swift`，原 `ClaudeCodeSessionShare.swift`）：Claude 数据目录里只有真实文件夹。同一时间只开一个账号，所以只保留一份列表、随账号移动：`ClaudeDesktopSession.open` 在文件夹对调之后（用参数打开时对那个文件夹）、`makeDefault` 在对调之后，`gather` 把全部账号文件夹里的会话目录改名集中到即将打开的文件夹的 `home`（`config.json` 的账号；组织取已有目录，否则唯一的 `dxt:allowlistEnabled:<组织>`；判断不了暂放 `Claude Accounts/.code-sessions`）。目标为空时整个改名，否则沿用原合并规则；首次集中前完整复制到 `before-gathering`；旧版链接删除后内容照常集中，别处链接不碰。删去链接专用的 `share`、`isStale`、`expectedPlaces`、`unshare`，关闭开关时 `separate` 只把旧链接换回普通目录。内容完全相同的同名文件只留一份、不算移到一旁（2.0.6 关闭共用后每个账号都有同一份副本，否则每个账号约 200 项会被移到一旁并报警）。开关改名为 `claudeDesktop.carryCodeSessions`：2.0.6 的 `shareCodeSessions` 是为撤掉链接而关的，新版本自己会撤，不沿用。
- **监测**：`ClaudeSessionSaveLog` 在 Claude 打开 60 秒后和退出时读 `main.log`，有 `Failed to save session` 就发警告 `app.claude_sessions_unsaved`（Claude 自己不提示）。
- **验证**：`ClaudeCodeSessionsTests` 16 项，断言都用 Claude 写入前的同一检查（`O_DIRECTORY|O_NOFOLLOW` 打开、逐级无链接）：整份移入并可写、随 `ClaudeDataLayout.activate` 往返切换、同名合并与移到一旁、2.0.6 的链接改回真实目录（含指向别的主目录的）、无 `home` 时暂放后再集中、在 Claude 里换登录也收拢、运行中或在用时一步不动、首次副本只做一次、外来链接不碰、`home` 是外来链接时不动、关闭开关、相同副本合为一份、定时任务合并、日志解析。全量 `swift test` 844 项、12 跳过、0 失败。未打包，未在真机切换验证。
- **本机数据**：新版本（构建 `20261128111946`）已装上，会话目录为真实文件夹，Claude 日志无保存失败。之后清理了过渡产物（移到废纸篓）：`.code-sessions-set-aside`（合并前副本与移到一旁的项）、另一会话恢复时留下的 `<组织>.before-restore-*`（与现有目录只差一个更新过的条目）、不属于任何已保存账号的空文件夹 `Claude Accounts/836645DF…`，并删除 2.0.6 的 `claudeDesktop.shareCodeSessions` 设置。代码里对 2.0.6 链接的迁移保留：已发布的 2.0.6 用户升级时要靠它。
- **删除过渡代码**（用户确认没有其他 2.0.6 用户）：去掉 2.0.6 链接的迁移（`isOurLink`、删链接、`Result.unlinked`）、关闭开关时的 `separate`、提示 `app.claude_sessions_shared` 及其英文；链接一律不算会话目录，`home` 是链接时不动。对应测试删去两项，现 14 项。

### 2026-11-28 页面快照不再读本机数据和当天日期

- 问题：完整 `swift test` 里 `PageSnapshotTests` 有 6 处差异，都和本次内核改动无关。原因有两个。一是“账号切换”页（`ExtensionsView`）读本机真实的 Codex 会话记录、真实安装的扩展和当天日期，开发记录里早就记为“不适合作为固定基准”。二是 Token 图表的样例数据以 `Date()` 为“今天”，换一天日期和柱子位置就变了。
- 修法：`TokenUsageStore` 加可注入的时钟 `now` 和数据来源（`init(scanner:now:)`；测试用的 `init(events:now:)` 不读本机任何文件），“今天”“近 7 天”和图表的最后一列一律取 `store.now()`（`ExtensionsView`、`ClaudeAccountsView` 的 `TokenReport.make`，`TokenStrip`，`weekTotal`）；正式运行时就是当前时间，行为不变。`ExtensionsView` 可以传入扩展管理器和用量存储。快照测试用固定的 `tokenNow`（2026-11-20 15:00）和固定用量，扩展目录指向 `/var/empty/Sluice/Extensions/codex-desktop`（页面会显示安装位置，临时目录带 UUID，每次都不同）。
- 基线：只重录 `page-extensions`、`sheet-tokens-hover-early`、`sheet-tokens-hover-late` 三组（浅色与深色共 6 张），旧图备份在会话临时目录。阈值没改。
- `sheet-rule-and` 在第一次完整运行里差 0.077%（阈值 0.06%），差异在两个输入框的文字上，是 `SnapshotBaseline` 注释里说的输入框焦点抖动。之后单独跑 3 次、整组跑 4 次、完整跑 1 次都没再出现，原因没有进一步查明；如果再出现，应当让截图前的焦点状态确定下来，而不是调大阈值。
- 验证：整组快照测试修改后连续两次差异数值完全相同，重录后连续两次通过；完整 `swift test` 842 项、12 跳过、0 失败。

### 2026-11-28 内核降权：出站套接字由 netops 建立

- 根因：开着隧道时，macOS 的“本地网络”隐私按建立套接字时的身份，拒绝普通用户进程主动连接局域网；降权内核的流量记在 SluiceHelper 名下，且无法授权；root 建的套接字不受限。用虚拟机里的 LaunchDaemon 小程序逐项对照查明（见“关键设计 → 内核降权 → 出站套接字”）。
- 修法：netops 增加描述符 5 的套接字通道（`privileged::serve_sockets`，单独线程，只建空 TCP/UDP 套接字）。内核的 `util::egress_socket` 在降权时从这条通道取套接字，`connect_tcp_addresses` 与 `udp_socket_std` 都经它；不按目标地址分流。
- 测试：新增 `privileged::tests::netops_hands_out_plain_unbound_sockets_of_the_kind_asked`；`cargo test` 756 项通过，clippy 无告警。虚拟机里 `run-t86.sh` 全部通过：降权下按域名的 HTTPS、局域网 DNS 上游、`[Host]` 的 `server:`、DNS 缓存 API、断网保护下经隧道访问都恢复正常；10 MB 下载与 STUN 在 root 与降权下同样失败（宿主机代理所致），按对照规则只记 INFO。
- 测试脚本：`tun-check.sh` 可按网络调整检查项（fake IP 段、跳过加密 DNS 与按 IP 访问、ping 目标）。T-86 生成虚拟机专用配置，每项隧道检查先在 root 单进程跑、再降权跑，ping 本机局域网地址；断网保护“绑定物理网卡被拒”一项，先在未开时确认能通。

### 2026-11-28 请求表加上传速率、下载速率两列

- 用户要求（分开两列，紧跟上传、下载；“最近”和“活动”都有；已结束显示“—”）。内核：实时速率从 `live::LiveConn` 移到两边共用的 `conns::Traffic`（`rate_up`/`rate_down`，`stats` 的采样器每秒写入，`Traffic::end` 清零，`Traffic::rates` 结束后为空），`GET /v1/connections` 加 `rate_up`/`rate_down`（结束后为 `null`）。应用：`Connection` 解码速率，`DashboardRequest.rateText`/`rateUpSort`/`rateDownSort`（结束的排在进行中之后），`DashboardView` 的表格加两列（列数超过 10 用 `Group`），详情面板的“当前”速率“最近”页也显示；“最近”页可见且有进行中的请求时随每秒的 `traffic` 事件重读最近列表（`Core.observeRecentRates`），没有进行中的请求时不多读。英文列名加在 `Localizable.strings`。
- 测试：`api::tests` 的字节计数用例加速率（进行中两边一致，结束后为 null），`DashboardRequestTests.testRecentRowsShowTheirRateOnlyWhileOpen`，`DashboardTests` 的列顺序。`cargo test` 与 clippy 通过；Swift 相关测试通过，截图比对只有账号页因真实 Token 日志而变（已知，见规划 E）。面板截图确认 1640 宽时两列在“上传”“下载”之后；960 宽时表格本来就要横向滚动，现在多出两列。

### 2026-11-28 最近请求里长时间的下载流量不再停住

- 现象：Tart 下载 27 GB 镜像时，“最近”列表那一行停在 2.3 GB，时长却一直增长；`nettop` 显示那条连接实际已收 6.1 GB。原因：内核的最近列表（`conns::RECENT`）满 500 条就挤掉最老的一条，不管它是否还开着；还开着的下载被几百条新请求挤出后，应用按设计保留该行但再也拿不到新数据，结束时的流量和结束时间也到不了。
- 改法（`src/conns.rs` 的 `make_room`、`settled`）：满 500 条时只挤掉最老的“不会再变”的记录——已结束，或流量计数只剩这张表在引用（被拒绝、没连上的请求从未打开）；仍在进行的连接保留到结束。同时进行的连接极多时总数以 `CEILING`（4000）为上限，再挤最老的。应用不用改。
- 测试：`conns::tests::an_open_connection_is_kept_until_it_ends`、`open_connections_are_bounded_by_the_ceiling`。`cargo test` 755 项通过/1 忽略，clippy 通过。`user-guide.md` 的请求保留说明同步。

### 2026-11-28 本机虚拟机测试脚本：T-86

- 用户没有专用测试机，同意用本机虚拟机。新增 `scripts/vm/common.sh`、`prepare.sh`（Tart、镜像、20 GB 内存/10 核、SSH 公钥、干净副本）、`t86.sh`（虚拟机内执行）、`run-t86.sh`（宿主机一键构建、复制、运行、取回日志）。
- `t86.sh` 覆盖：Helper 协议 9；两个进程的账户、有效组与父子关系；`/v1/status` 的 PID 与权限；令牌与 DNS 恢复记录的属主；`tun-check.sh` 全套；root 进程连接的识别、经 netops raw socket 的 ping 与 ICMP Timestamp（Timestamp 没有回应只记 INFO）；断网保护的组规则、隧道内可用、绑定物理网卡的同用户进程被拒；正常停止；`kill -9` 内核本体后 netops 恢复 DNS 与路由；`kill -9` netops 后内核随即退出、Helper 恢复 DNS；root 所有的配置以 root 单进程运行。没有覆盖：旧 Helper 搭配新内核、换网与休眠。
- `scripts/ci/helper.sh` 原来检查“内核以 root 运行”，配置属于运行账户时已不成立，改为检查 netops 为 root、内核为该用户且有效组为 `1397506885`。
- 验证：四个脚本 `bash -n` 通过（本机没有 shellcheck）；`prepare.sh` 已实际运行成功：`sluice-test` 与 `sluice-test-clean` 为 macOS 26.6.2、20 GB 内存、10 核、80 GB 磁盘，SSH 密钥登录、免密 sudo、禁止休眠、Command Line Tools 与 dig 齐全，无其他代理软件。第一次运行 `run-t86.sh`（2026-11-28）：降权相关的检查全部通过——netops 为 root、内核为 admin 且有效组 1397506885、父子关系、`/v1/status` 的 PID 与权限、令牌与 DNS 恢复记录属主、root 进程连接识别、netops 无拒绝、pf 组规则与 utun 规则、绑定物理网卡被拒、正常停止、`kill -9` 内核后 netops 恢复 DNS 并删除 6 条路由、`kill -9` netops 后内核随即退出、root 所有的配置以 root 单进程运行。经隧道访问外网的项（HTTPS、10 MB 下载、STUN、DoH、DoT、ping、断网保护下的 HTTPS）失败；在虚拟机里直接 `sudo sluice run`（root 单进程，不经降权）结果相同，原因是宿主机正在运行的代理接管了虚拟机的 NAT 流量（宿主机 0/1、128/1 走 utun6，`dig @1.1.1.1` 得到 198.18 的 fake IP，直连 1.1.1.1 不通），与降权无关。`run-t86.sh` 漏复制 `tun-check.sh` 要用的 `ci/api_auth.sh`，已补上。不要用 Tart 的桥接网络（`--net-bridged=en0`）：试过一次，虚拟机桥接期间本机断网，停掉虚拟机后恢复。改为 NAT 下的对照测试：T-86 生成虚拟机专用配置（DNS 上游取 DHCP 的 192.168.64.1，fake IP 段 100.100.0.0/16），`tun-check.sh` 新增 `SLUICE_CHECK_FAKE_RANGE`、`SLUICE_CHECK_ENCRYPTED_DNS`、`SLUICE_CHECK_IP=skip`、`SLUICE_CHECK_PING`，每个隧道检查先在 root 单进程跑、再降权跑，只在降权时失败的才算失败。**结果发现降权的设计问题**（已修，见上一条开发记录）：由 Helper 启动的降权内核发往局域网地址（这里是 DNS 上游 192.168.64.1）的 UDP 全部 `No route to host (os error 65)`，root 单进程正常；虚拟机系统日志在同一时刻有 `LocalNetwork: found bundle id SluiceHelper-… by PID`，即 macOS 的“本地网络”隐私把 uid 501 内核的流量记在 SluiceHelper 名下，而守护进程无法弹出授权，结果是拒绝。Helper 路径两次都复现；从 SSH 用 sudo 手动启动时时好时坏。经网关到外网的 TCP、经 netops raw socket 的 ICMP 不受影响。影响：路由器 DNS、局域网设备、局域网代理节点在降权后都可能不可用。

### 2026-11-28 内核降权第 4 步：Helper 启动的内核以配置所属用户运行

- 内容见“关键设计 → 内核降权”第 4 步。改动：`src/privileged.rs`（`prepare`/`split`/`become_user`/`connect_child`、`JournalOp`、`Ledger`、`Op::Processes`、`Op::RawIcmp`、`CORE_GID`）、`src/sysnet.rs`（`DnsJournal`、`journal`、`parse_dns_journal`）、`src/process.rs`（`local` 与经 netops 的 `sys`、`Query`、`answer`）、`src/icmp.rs`、`src/main.rs`、`src/api.rs`；Helper 的 `main.swift`（`run --as-owner`、`TunnelOwner.core`）、`KillSwitch.swift`（`rules(tunnel:group:)`、`adopt(core:)`）、`HelperProtocol.swift`（协议 9、`coreGroup`）。
- 设计时发现的两处：DNS 恢复记录要求属于当前有效用户，内核降权后 Helper 的恢复会拒绝它，放宽又会让普通用户伪造，所以改由 netops 读写；pf 规则按 uid ≥ 501 拦截，降权内核自己的连接也会被拦，所以给内核一个只有 root 能给的有效组并按组放行。
- 新增测试：`privileged::tests::netops_puts_back_what_a_vanished_core_left`、`routes_are_keyed_by_family_scope_and_destination`，`process::tests::netops_answers_read_back_as_the_same_view`，`KillSwitchTests` 的组放行与 `TunnelOwner.core`。测试矩阵加 T-86。
- 验证：`cargo test` 753 项通过/1 忽略，`cargo clippy --all-targets -- -D warnings` 通过；`swift build`、`swift test --filter SluiceHelperTests`（57 项）通过。没有上真机，没有提交。

### 2026-11-27 发布 2.0.6

- **范围**：用户要求发布 GitHub 最新主线 `448df78`，发布提交与网关源码快照 `8d069b3`；包含结构化问题、术语与界面统一、mihomo 节点选项对照、Claude 共用 Code 会话、Observation/事件驱动优化、锁与依赖加固、进程内读取出口网络等改动。应用版本 2.0.6，三架构构建号 `20261127183404`（UTC）。
- **部署前检查**：服务器无构建任务，无新的失败构建或传输残留；清理约 4.5 MB apt 下载缓存，保留服务 release 缓存及全部发布、回滚、数据库、备份、下载包和扩展。根盘可用约 22 GB、数据盘约 17 GB，两个服务正常。回滚备份 `/root/sluice-upgrade-backups/release-2.0.6.fh0k3olw` 含 SQLite 在线一致性快照（schema 13、完整性通过）和原官网、更新源、模板/GeoSite、服务二进制。
- **本地验证**：`cargo test --locked` 内核 750 项通过/1 忽略，内核与服务端依赖审计及 Clippy 通过；本地服务端 67 项测试通过。Swift 选定测试 806 项/11 跳过/零失败（截图约束见下条）。网站 10 项、更新源 2 项和模板生成一致性检查通过。应用按本机约定排除 `MainFlowTests`、`TakeoverLifecycleTests`、`GlobalNodeTestTests`、`AppBatchRegressionTests`、`NodeLibraryCoreTests`、`NodeLibraryMigrationCoreTests`、`ProxyChainTests`，不安装应用、不操作 Helper、不启动代理内核或网络接管。GitHub CI 仍受账单限制，真机验收继续待专用机执行。

- **截图基准**：首轮 Swift 有 11 处本机快照差异；目视核对是已合并的策略卡布局、按钮/日志文案、守护预设数量和样本数据变化，旧基准备份在 `/tmp/sluice-206-old-snapshot-baselines/` 后只更新对应的忽略目录基准。复跑仅剩账号页深色截图：`ExtensionsView` 读取本机持续增长的真实 Token 用量，不适合作为固定基准。最终用 `SLUICE_SNAPSHOT_FILTER` 检查其余页面与表单，选定测试 806 项/11 跳过/零失败；账号页动态数据截图仍记为未通过，没有改低阈值或改产品代码。

- **安装包**：三份 DMG 的镜像、版本/构建号、架构、公钥、代码签名、hardened runtime 与 Helper RunAtLoad 全部通过；三个 DMG、两份模板与 GeoSite 的 Ed25519 签名用发布公钥独立验证通过。模板仍为 `2026112501`、最低应用 2.0.3，GeoSite 沿用既有签名数据；新内核对两套模板 67 个主机路由检查通过。网站 10 项与更新源 2 项测试在生成官网后再次通过。

- **服务端切换**：Linux 单任务执行 67 项测试、Clippy 与发布构建通过。新二进制先对在线快照的副本做兼容验证，再停止服务并生成 `pre-switch.db`，用新二进制打开真实库、生成 `post-migration.db` 并逐字段比较账户/许可证/订单/设备/会话/试用记录；完整性通过，仍为 schema 13。服务、官网、安装包与更新源切换成功；独立扩展全部文件校验和不变。备份含原二进制、数据库切换前后快照及兼容性检查副本。健康、预设 ETag/304、授权拒绝 401、错误报告 400、授权公钥与安装二进制校验通过。部署后根盘可用约 22 GB，数据盘约 16 GB。

- **公网验收**：官网、三个更新源、校验清单、模板/GeoSite 六文件均与本地一致，更新源与配套数据返回 `Cache-Control: no-cache`；三种 DMG 均 HTTP 200，大小为 24,462,084 / 26,351,695 / 46,595,081 字节。首次校验清单请求因连接失败中断，重试用 `--resolve sluice.top:443:206.187.208.55` 保留域名和 TLS 校验后全部通过；普通域名健康请求随后也通过。网关以外完整下载 Apple 芯片包用时 12.92 秒，SHA-256 `bcdb69c70f1f6024359bef3b5c068159ce7d4f34714390819be39846bb04bf51`。本机未安装应用、未更新 Helper、未接管网络；真机验收、动态 Token 截图和 CI 账单问题继续待做。

### 2026-11-27 负载高时误判换网、断开全部受守护连接（根治）

- **现象**：13:15 Claude Code 会话 “Connection lost mid-response”。已安装内核的日志：`outgoing network environment changed on  (interface, …)`（网卡名为空），同一秒出口守护断开 Claude 8 条、ChatGPT 83 条、Gemini 3 条连接；13:15:39 读到 `en0` 又断一轮。macOS 系统日志里 Wi-Fi 全程正常（−49 dBm，无断开）。
- **根因**：`NetworkEnvironment::capture` 与 `physical_network` 启动 `scutil`、`networksetup`、`ifconfig` 读网络，每条 500 ms 未结束就杀掉并返回空串，空串被当成“没有网卡/没有地址/不是 Wi-Fi”。负载高时（当时平均负载 6–8：另一会话的大量 `xcodebuild`、33 个 codex、测试与长跑）命令启动变慢，1.5 秒后的确认读取同样超时，于是“换了网络”被确认，`Guard::invalidate_all` 关闭全部受守护连接。今天日志里这类误读十几次（Wi-Fi 读成有线、地址读丢、网卡读空），12:40 与 13:15 两次确认也读错、真的断开了连接。
- **修复**：新增 `src/sysconfig.rs`，进程内经 SystemConfiguration（`SCDynamicStoreCopyValue`、`SCDynamicStoreCopyKeyList`）读动态存储、经 `getifaddrs` 读地址，不再启动 `scutil`、`ifconfig`，Wi-Fi 判断改为看有无 AirPort 状态（不再调 `networksetup -listallhardwareports`）。“读不到”和“没有网络”分开：`capture` 返回 `Option`，任一部分读不到（存储打不开、地址读不出、存储不给 SSID 时 `networksetup -getairportnetwork` 没回答）即为未知，`Router::update_network_environment` 保留上次的读数，不触发换网；只在从没读到过时按原来的方式从“没有网络”开始。`physical_network` 读不到时沿用上次读到的（路由固定、DNS 跟随都用它）。剩下的 `networksetup` 调用超时改为 2 秒并检查退出码。BSSID 在存储里是二进制，原来的文本解析总是丢掉，现在能读出。
- **测试**：`policy::tests::an_unreadable_network_is_unknown_not_absent`（地址、SSID 读不到为未知；未关联是确定答案；没有 AirPort 为有线；空存储为没有网络）、`tunnels_in_front_of_the_real_network_are_skipped` 改为字典来源并覆盖 `interface_dns`、`sysconfig` 读真实存储。本机进程内读数与 `scutil`、`ifconfig` 一致。内核 750 通过、1 忽略，clippy 通过。
- **未验证**：需要新内核运行后才生效；已安装的 Sluice 由 Helper 运行旧内核，按本机约定没有替换。系统扩展沙盒里能否打开动态存储未确认（打不开时行为与原来相同）。

### 2026-11-27 推送、偶发测试、截图核对、codex 审查（暂停）

- **推送**：`main` 推到 GitHub（`ad52497..67c8445`，之后 `2a2d9d3`）。CI 仍因账单问题不会运行。
- **`GlobalNodeTestTests` 偶发失败**：原因在测试的假内核：第 16 个请求先更新内存里的峰值、再截断重写 `peak` 文件，`N15` 只等内存值，测试可能恰好读到被截断的空文件（与当时的空值一致）。改为先写临时文件再改名、最后更新峰值。修复前后在 CPU 加压下各跑 20 次都通过，未能复现原失败。
- **截图核对**：`PageSnapshotTests` 加入“规则集”编辑器（`sheet-rule-set`），“常用规则集”菜单浅色、深色正常；另一会话的节点页、策略页（`RichPageSnapshotTests`）看过无明显问题。节点页地区筛选在测试截图里是英文名，是测试进程的语言判断所致（`Localization.isEnglish` 为真但没有翻译表），应用里跟随界面语言。
- **codex 审查**：见“验证 → 代码审查”。审完 3 片无发现，D26 的输出答非所问已作废；其余 30 片因额度上限未完成，用户决定暂停。

### 2026-11-27 节点兼容：分享链接与 mihomo 对照、真实服务端互通、常用规则集

- **范围**：用户要求合并后按文档继续做客观上能做的事。做了规划 J 第 1、3 项，D 里本机有参考实现的互通，24 小时长跑，以及部分代码审查。没做的及原因：J 的“按上报实现暂不支持的协议”需要生产后台的导入兼容统计（本机没有服务器访问）；J 的“外部代理程序”标为可选、要先定设计；规划 I 第 4 项需用户决定；CI 被 GitHub 账单挡住；真机验收、内核降权第 4、5 步、Developer ID、支付回调同前。
- **分享链接对照**（J 第 1 项）：`node_compat.py` 增加链接列表，mihomo 作为文件型 proxy provider 读入（`/providers/proxies/links`），与 `sluice import-nodes` 逐节点比较；语料 `scripts/ci/node-compat-links.txt` 30 条，按 V2Board、Xboard、SSPanel 常见写法自备，另比较其 base64 形式；每周工作流自动包含。脚本原来把“节点照常使用、只忽略部分参数”（`kept`）也算差异，已改正。基线按 mihomo 1.19.34 重写。
- **对照找到并修复的问题**：TUIC 链接 `udp_relay_mode`、`heartbeat_interval` 等下划线参数被丢掉，`udp_relay_mode=quic` 实际按 native 运行；YAML 节点 mihomo 会把键里的 `_` 读成 `-`（`skip_cert_verify: true` 有效），Sluice 原来整个跳过该节点，现在 `yaml_nodes::dash_keys` 同样处理（顶层与选项表）；Trojan 链接的 `security=tls` 与 gRPC 的 `mode=gun` 被误报为忽略，`security=reality` 原来被悄悄忽略、现在标为暂不支持；SS 的 jls、shadow-tls v2 插件被报成 `client-fingerprint`，不支持的传输报成 `node:invalid`，改为 `plugin`、`network`。测试：`share_link_parameters_match_what_mihomo_reads`，扩充 `keys_are_ignored_reported_or_refused_by_what_mihomo_reads`。
- **真实服务端互通**（D）：`protocol_interop.py` 新增 VMess + HTTP 头伪装（Xray）、sing-mux 的 h2mux/smux/填充与 VMess + sing-mux（mihomo）、mieru 与错误密码（mihomo），全部通过；本机去掉 REALITY 后 57 个用例 55 个通过，另两个是环境原因（见 `test-matrix.md`）。顺带修了脚本两处：就绪检查用的 `/v1/policies` 自 11-25 起要令牌，脚本永远等不到，改为 `/v1/status`；macOS 自带 Python（LibreSSL）不能要求 TLS 1.3 时不再直接退出。
- **常用规则集**（J 第 3 项）：规则编辑器里“规则集”类型的地址栏下加“常用规则集”菜单（`PublicRuleSets.swift`，17 份 blackmatrix7 Surge 列表，分 AI、流媒体、社交、平台与开发、广告与本地网络），选中即填地址并显示名称，策略照常在同一编辑器里选。地址逐个确认可下载；其中的 `USER-AGENT` 等不支持行由内核跳过并写入日志。新增 `PublicRuleSetsTests`，用户指南“外部规则集”一节补说明。没有截图确认菜单外观。
- **其他**：合并后 `DiagnosticsExport` 有两处 Swift 6 下会成为错误的 actor 隔离警告（默认参数里引用主线程属性），`Core.logDir` 改为 `nonisolated`、`events` 默认值改在函数体内取。
- **长跑**：分支文档说 09:07 开始的 24 小时长跑并不在运行（目录和进程都不存在）；13:00 用合并后的代码重新开始，见规划 I 第 3 项。
- **验证**：内核 `cargo test --lib` 748 通过、1 忽略；`clippy --all-targets -D warnings` 通过；`swift build` 无警告；全量 `swift test`（`SLUICE_CORE` 指向本次编译的 release 内核）835 项、12 跳过、0 失败；图标按钮检查通过；节点对照对基线无新差异。未提交前未在应用里实际打开菜单。

### 2026-11-27 合并 `main` 上的界面改动（`7755804`）

- 另一个会话在主工作区完成的节点页、策略页、账号刷新、Token 归属与官网改动提交到 `main` 后合并进来。冲突三处：本文件（各自的记录都保留）、`NodeBrowser.swift` 的空列表提示（保留统一后的措辞，加上新的地区筛选清除）、英文文案（两边新增的都保留；两边原本就各有的重复键不去重，`.strings` 以后出现的为准，去重会改变现有英文）。合并后 `main` 的新界面代码还在用 `@EnvironmentObject` 取 `Core`（分支已改为 `@Observable`），`PolicyGroupSection`、`NodeBrowser` 与 `RichPageSnapshotTests` 改为 `@Environment(Core.self)`；`ClaudeDesktopRestore.bundleID` 改为 `nonisolated`。地区代码徽标的字号原是设计令牌检查按行号豁免的唯一例外，合并后行号变了，改为令牌 `DS.regionCode`，检查不再有例外。验证：内核 748 通过；全量 `swift test` 841 项、12 跳过，`GlobalNodeTestTests.testGlobalBatchCapsAtSixteenAndPublishesBeforeCompletionInMenuMode` 全量时失败一次（批量测速结果为空），单独连续 5 次通过，原因未查。

### 2026-11-27 界面与官网一批调整（账号刷新、日志级别、Antigravity、请求页、Token 归属、策略窗口、状态徽记）

- **账号刷新**：后台额度刷新不再禁用、变暗账号页和桌面卡片（`CodexExtensionManager.blocksInput` 只在用户操作时为真）；用户在刷新中点切换、保存等操作时 `preemptRefresh` 先取消刷新再执行，保留上次读数。
- **日志**：信息、调试级别也显示文字（浅色、无底色），警告和错误不变。
- **Antigravity**：并入 Gemini 守护（同一 Google 账号、同一 Code Assist 接口，分开守护会让一个账号走两个出口）：应用 `com.google.antigravity`、前缀与域名 `antigravity.google`，`website/guard/presets.json` 同步。
- **请求页**：GEOSITE 分类名按惯例小写、GEOIP 国家代码大写，规则单元格把地区代码统一显示为大写（`RuleCell.displayValue`，只改显示）；“应用列表”从更多菜单移到详情按钮旁的图标开关。
- **Token 归属**：根因是日志不写登录账号。`TokenLogins` 在读到新记录时记下当时的登录（Codex `auth.json` 的邮箱、`claude` 命令 `.claude.json` 的邮箱、桌面端按账号时间线），存入账本 `Slot.login`；按邮箱归到已保存账号。旧记录仍按原方法，无法确定的显示“未记录账号”。新测试 `TokenLoginTests`。
- **策略卡片**：点开后的浮层改为成员窗口 `GroupMembersSheet`（表头、搜索、逐行列表、测试与完成）。
- **状态徽记**：`StateOrb`（活动页、出口守护）改为实心渐变徽记加静止光环，运行中图标改为闪电。
- **官网**：首页新增“出口守护”一节，扩展一节改为“账号切换”并加 Token 用量与额度提醒；“工作方式”滚动改为按离屏幕中线最近的标题切换，面板先淡出再淡入、舞台垂直居中；脚本与样式版本号更新。在本地预览检查过。
- **节点页重排**：订阅排在前，每个来源一张卡片、卡片内自带标题（数量、用量条、到期）；节点一行一条（地区代码、名称、协议、延迟），服务器只在详情里；宽窗口分两栏；左侧来源栏贴满整列高度；地区统一用代码标记（不再旗帜与文字混用）。
- **节点页找节点**：列表上方加地区筛选（按节点名识别地区，带数量，名称随应用语言）和排序（默认、按延迟、按名称，`nodes.sort` 记住）；每个来源的卡片头显示“可用 / 失败”统计和只测这个来源的测速按钮；服务器只在详情里。
- **策略页重排**：卡片按内容定高，同一行等高（`EqualRowGrid`），测试按钮移到卡片头部，不再预留空白行。
- **真实数据快照**：`RichPageSnapshotTests`（两个订阅、37 个节点、5 个组），`SLUICE_ACTION_SNAPSHOTS=<目录> [SLUICE_SNAPSHOT_WIDTH=1280] swift test --filter RichPageSnapshotTests` 生成节点页与策略页截图。
- **官网信息核对**：帮助页（功能说明按现在的侧栏和窗口重写，新增“出口守护”一节、Token 用量）、使用方式页（“一键导入整份配置”改为“导入节点”，订阅、链路、增强模式、解密、反馈的入口改到现在的位置）、首页（示意侧栏、上手第 3–4 步）、下载页与隐私政策的旧入口，中英文同步。
- **测试**：`LiveAPITests.testRowMenuMouseEventsTrackSnapshotAcrossRefresh` 连续失败，涉及的 `RowContextMenu` 本次没有改动，原因未查。
- **未做**：界面改动没有截图确认（见“本机环境的坑”）。相关 Swift 测试 169 项通过、网站测试通过；未提交。

### 2026-11-27 合并 `dialog-margins-terminology` 进 `main`

- **范围**：用户要求把该分支（18 个提交：对话框与术语、问题与提示重构、订阅节点以 mihomo 为准、Claude 共用 Code 会话、全面优化）合并进 `main` 后按文档继续开发。主工作区里另一个会话正在改同一批文件，合并在单独的 worktree（`../Sluice-merge`，分支 `merge-optimization`）里做。
- **冲突**：只有本文件。以分支的进度为准，套用 `main` 上的整理（发布历史表、按主题的摘要）；“规划”把 I 的已完成项收进“已完成的规划”，分支里新加的“F. 节点兼容”改名为 J，避免与已完成的“F. 对照 Surge”重名。“测试命令”里“发布前排除七组真实内核测试”一条删去：CI 与发布检查已改为用 `SLUICE_CORE` 指向刚编译的内核运行它们。
- **长跑**：分支文档写 24 小时长跑在 09:07 开始、日志在 `~/Library/Logs/Sluice/soak/`，但该目录不存在、也没有 soak 进程，长跑没有在运行。

### 2026-11-27 整理开发文档与其他文档

- **范围**：用户要求整理开发文档和其他文档。
- **开发文档**：729 行压到约 430 行。“当前状态”按发布、测试基线、未跟踪文件、需要真机确认（按 Helper、网络、守护、模板分组）重写；新增“发布历史”，2.0.1–2.0.5 的提交、构建号、测试数、回滚备份和安装包校验值收成一张表，每次都做的发布核对写成一段，三条 2.0.x 发布记录改为一行；“规划”去掉已完成的 H 1、3、4、6 和 E 的小问题（移入“已完成的规划”），邮件守护、模板特例、Developer ID 归入 H、E、D；codex 审查一节压成三条；2026-11-24–25 的 37 条记录按主题收成摘要，2026-11-19–23 的摘要也按主题重写；发布前 Swift 测试排除的七组写进“测试命令”。
- **其他文档**：测试矩阵改正已移动或删除的符号（`OverviewView.body` → `SettingsSectionContent.body`，`systemWillSleep`/`systemDidWake` 在 `Core+SystemProxy.swift`，守护与健康检查在 `src/router/guard.rs`、`health.rs`，S-05 的脚本页在高级配置窗口）；用户指南的账号桌面卡片说明前后矛盾（同时写了柱图和大号百分比），按 `DesktopCards.swift` 现状重写；README 文档列表加上开发文档。全部文档的相对链接与锚点核对通过，测试矩阵源码列的文件和符号核对通过。
- **没有动的**：`fuzz/`、`apps/macos/Tests/SluiceAppTests/Snapshots/`（未跟踪，见“当前状态”）、`.codex-brief/`、`dist/`。只改文档，未跑测试，未提交。

### 2026-11-27 Claude 各账号共用 Code 会话（共用目录）

- **起因**：用户希望额度用完、换账号后能接着刚才的对话。核实本机数据：桌面端 Code 会话的条目在账号文件夹的 `claude-code-sessions/<lastKnownAccountUuid>/<组织>/local_<id>.json`（`cliSessionId` 指向对话），对话本身在共用的 `~/.claude/projects/<项目>/<cliSessionId>.jsonl`；Claude 只列当前账号和组织下的条目，所以只换登录也看不到别的账号的会话。`deleted_<id>` 只记删除时间，`archived-sessions.idx` 列出归档。
- **方案演变**：先做了“切换时复制条目”（未提交）：每个账号各存一份，只在 Sluice 切换时同步，归档不同步，账号越多重复越多，还要猜哪些字段是进度。用户选定改为共用目录：会话只有一份，Claude 自己读写，任何方式换账号都生效，Sluice 不再理解条目字段。复制方案已撤下。
- **做法**（`ClaudeCodeSessionShare.swift`）：Claude 关闭时（`ClaudeDesktopSession.open` 对调前、`makeDefault`），`share` 把 `ClaudeDataLayout.accountFolders` 里每个 `claude-code-sessions/<账号>/<组织>` 的内容移进 `Claude Accounts/.code-sessions`（同名合并见 AGENTS.md），清空后删掉空目录、建绝对路径的符号链接（目标在账号文件夹之外，对调文件夹不影响）。每处改动前确认 Claude 没在运行。首次链接发信息通知 `app.claude_sessions_shared`，失败发警告 `app.claude_sessions_share_failed`，切换照常进行、下次继续。`claudeDesktop.shareCodeSessions` 为 false 时 `unshare`（每个链接换回含共用内容副本的普通目录，共用目录与 `Claude Accounts` 都保留）。
- **加固**（用户要求）：每个目录第一次合并前完整复制到 `.code-sessions-set-aside/before-sharing/<账号>/<组织>`（按账号和组织，不按账号文件夹名，对调后仍认得；已有就不再复制，保留的是最初的样子）；`share`/`unshare` 动手前用 `processUses` 检查涉及的每个账号文件夹（与对调相同，含 Claude 启动的 Claude Code 和存储锁），有一个在用就全部不动，`ClaudeDesktopSession.shareCodeSessions` 遇到在用时每 0.5 秒重试、最多 10 秒。
- **复查后的修正**（用户真机验证通过后要求）：① 主目录路径变化（换 Mac、改用户名）后链接指向不存在的旧路径，原来被当成外来链接永远不修 → `isStale` 认出指向别处 `Claude Accounts/.code-sessions` 且目标不存在的链接，改指当前共用目录（`unshare` 同样处理）；② `scheduled-tasks.json` 冲突原来按修改时间留一份，另一个账号的定时任务会悄悄消失 → `mergedList` 合并 `scheduledTasks`（按 `id`，无 `id` 按内容）与 `recordedSkips`，两份独有的字段都保留，形状不符时才按普通文件留较新的；合并过的副本仍移到一旁但不计数，真正被替换的项发警告 `app.claude_sessions_set_aside`（数量与文件夹）；③ 新账号要等第一次用过 Code、下次关闭时才链接 → `expectedPlaces` 按 `config.json` 的账号与 `dxt:allowlistEnabled:<组织>` 预先建链接（该账号已有任何会话目录时不建）。
- **验证**：`ClaudeCodeSessionShareTests` 13 项（临时目录：合并为一份且经任一链接写入都可见、重复执行不变；文件夹对调后链接仍有效；同名条目留更新的、归档索引取并集、旧的移到一旁不删；被改回普通目录后重新合并；Claude 运行时或文件夹在用时一步不动；合并前完整副本只做一次；关闭后各自恢复完整副本且共用目录保留；只认 id 形式的目录、外来链接不碰；失效链接改指；新账号预先链接；定时任务合并；形状不符时退回并计数）；全量 `swift test` 828 项、12 跳过、0 失败。用户已用测试包在真机验证：两个账号的会话目录变为链接、Claude 重开后链接仍在、另一账号能列出并续接会话。

### 2026-11-27 打包 Claude 共用 Code 会话的 Apple 芯片测试包

- **范围**：用户要求打测试包。代码为 `f547d8b` 加工作区全部未提交改动（Claude 共用 Code 会话，以及同一工作区另一会话的订阅节点改动）；`BUILD_ARCH=arm64 scripts/build-dmg.sh`；未提升版本号、未发布、未安装，Intel 与通用包未重建。已发布的 2.0.5 Apple 芯片包先复制为 `dist/archive/Sluice-2.0.5-apple-silicon-release.dmg`（SHA-256 `8e725b55…5901`）。
- **产物**：`dist/Sluice-2.0.5-apple-silicon.dmg`，版本 2.0.5，构建号 `20261127151317`，23,902,768 字节，SHA-256 `b819e449…c9f4`（同目录 `.dmg.sha256`）。不含之后“复查后的修正”。
- **核对**：`hdiutil verify` 通过；只读挂载后应用深度严格签名通过（ad-hoc），主程序、Helper、内核均为 arm64，主程序与 `dist/Sluice.app` 一致，含共用会话代码；镜像内有 Sluice.app、Applications 链接和扩展文件夹。

### 2026-11-27 订阅节点以 mihomo 为准：一致使用或明确暂不支持，没完整识别的全部上报

- **起因**：后台“导入兼容”报告 R20261126DA9234（2.0.3）附件为 `{"format:subscription":1,"node-option:alterId":10}`：订阅转换器把 VMess 的 `alterId` 写到 10 个非 VMess 节点上，Sluice 不认识这个键就跳过了整个节点，而 mihomo 只读选项结构体里的键、照常使用。之前转来的 `Sluice-diag-…-7F3EC6.zip` 是另一台 Mac 本机导出的诊断包，与这条报告无关。
- **根因**：各格式都把“不认识的键”当作“不能用”：YAML 按类型白名单，`[Proxy]` 行拒绝未知参数，部分分享链接拒绝剩余参数；另一些链接（VLESS、Trojan 等）又悄悄忽略不认识的参数、不报告。
- **讨论后的方案**（与用户确定：保留自有内核、只导入节点、以 mihomo 为参照）：先后试过手抄 mihomo 键表、通用的逐个去参数搜索（`salvage`），都已撤回：前者要手工跟上游，后者会悄悄降低保护（ECH、SSH 主机密钥）。最终规则只有一条：mihomo 不读的键忽略并报告；性能参数不使用并报告；mihomo 读而 Sluice 不支持的参数或取值、无效取值让节点“暂不支持”并报告参数名。
- **实现**：
  - `resources/mihomo-node-options.json`：`scripts/ci/mihomo_options.py` 从 mihomo `adapter/parser.go` 与 `adapter/outbound/*.go` 的 `proxy` 标签生成（嵌入的 `BasicOption` 展开，加共用的 `smux`，选项表内的键一并列出），当前取自 `Meta` 分支 `0455d0d`（2026-11-11），28 种类型。`.github/workflows/node-compat.yml` 每周用 `--check` 比对，上游增减参数即失败，归类后 `--write`。
  - `yaml_nodes::import`（替代直接调用 `proxy`）：按上述规则处理顶层键和 `NESTED` 里各选项表的键；mihomo 的键名先把 `_` 换成 `-` 再比较（`mihomo_reads`）。`failure_key` 取错误里最先点名的参数（整词匹配，选项表内的项两段都要点名，同位置取更具体的），找不到时按错误里出现的取值找键，只报键名。`smux` 的未知键检查并入 `NESTED`，连接数和统计列为性能参数。
  - 分享链接：`Link.query` 改为记录读取的 `Query`，各解析器返回没读的参数（`parse_link_reporting`）；TUIC、juicity、WireGuard、SSH、Snell 不再因未知参数拒绝；VMess 记录读取的 JSON 字段，非数字 `aid` 记为 0 并报告；SSR 由 `ssr::unread_link_options` 报告；VLESS 非 `none` 的 `encryption` 改为明确拒绝。没有照搬 mihomo 的链接转换：它会给 WebSocket 加随机 User-Agent、给 Trojan 强制 Chrome 指纹，也不认 WireGuard、SSH、Snell 链接。
  - `[Proxy]` 行：`config::parse_subscription_proxy` 忽略并返回未知参数，配置自己的行仍经 `parse_proxy` 严格检查。sing-box 出站保持原来的严格检查。
  - 上报：`SkippedNode.kept`（键 `node-ignored:<参数>`，每个参数一条）；`summarize` 只把未 kept 的计为跳过；`issue_key` 允许 `.`。应用 `SkippedNodesRow` 分两行显示“无法使用，已跳过”和“忽略了部分参数，照常使用”，添加节点表单同样区分；`reportCounts` 全部计入。
- **测试**：新增 `yaml_nodes::tests::keys_are_ignored_reported_or_refused_by_what_mihomo_reads`、`subscription::tests::link_parameters_that_are_not_read_are_reported`、`SubscriptionSkippedTests.testOptionsLeftOffKeptNodesAreDecodedExplainedAndReported`；性能参数现在会报告（`hysteria`、smux 测试相应调整），smux 不支持的协议报 `node-option:smux.protocol`。内核 740 项通过、1 项忽略，全目标 Clippy 通过。`mihomo_options.py --check` 对生成时的源码通过；工作流的新步骤未在 GitHub 上跑过。未用真实订阅和真机验证，未打包。
- **未做**：分享链接订阅还没有加入每周与 mihomo 的逐节点对照（需要链接语料）；常用公开规则集一键添加、可选的外部代理程序留作规划。

### 2026-11-27 Helper 内核日志不再滞后

- **起因**：复查 11-26 那份诊断包时发现 Helper 的 `core.log` 停在 15:30:25 一行中间，比打包早 9 分钟，大小接近两个 64 KB 块。
- **原因**：Helper 用 `FileHandle.read(upToCount: 64 * 1024)` 读内核的输出管道，这个调用在管道上要凑满 64 KB 或遇到 EOF 才返回（脚本复现：子进程输出一行后睡 4 秒，读取在 4.0 秒、进程退出时才返回）。内核运行期间，最近最多 64 KB 的日志一直留在 Helper 内存里：诊断包缺最近几分钟，应用在事件流不可用时跟读 `core.log` 也看不到。内核退出时会读到 EOF，所以启动失败的原因不受影响。
- **修复**：`SluiceHelper/main.swift` 新增 `drainPipe`，用 `read(2)` 读到多少写多少，EINTR 重试，0 为 EOF；内核输出排空改用它。其他 `read(upToCount:)` 都是读普通文件或读到结尾，不受影响。
- **测试**：`CoreLogWriterTests.testOutputReachesTheFileWhileTheProcessKeepsRunning`（子进程输出一行后不退出，5 秒内必须出现在文件里），原有的排空测试改用 `drainPipe`。`swift test --filter SluiceHelperTests` 54 项通过。没有在真机 Helper 上验证（本机不碰 Helper），未打包。

### 2026-11-27 合并全面优化其余各项

- **合并**：worktree 分支 `opt/round2`（9 个提交）合并进 `dialog-margins-terminology`，合并提交 `1672e0c`。另两个会话的改动先由用户提交（`9b92c1c` 订阅按 mihomo 选项表导入、`49dd46b` Claude 桌面 Code 会话共享）。冲突一处：`src/yaml_nodes.rs` 的导入（`serde_yaml` → `serde_norway`，保留新增的 `HashMap`/`HashSet`）。合并后查过没有新出现的 std 锁、`serde_yaml`、`chrono`、`@EnvironmentObject` 写法。
- **验证**：内核 747 项通过、1 项忽略，全目标 Clippy、`cargo deny check`（内核与服务端）通过；服务端 67 项与 Clippy 通过；Swift 全量 833 项、12 项跳过、零失败（真实内核测试用本次编译的内核）；无障碍检查通过；截图基准在合并后的代码上重录，对照一次通过。worktree（构建缓存 36 GB）与分支已删除。未推送，未打包。

### 2026-11-27 代码审查（高风险部分）与修复

- **范围**：`3ab1c6b..53b7b8d` 中 Helper（`SluiceHelper`）、`SluiceTunnel`、菜单 IPC（`SluiceMenuKit`/`SluiceMenuIPC`/`SluiceMenuBar`）、内核路由与守护（`src/router*`、`src/guard.rs`）和服务端，27 个文件。逐段读改动及其所在函数、删去的行由谁接替、调用方是否受影响；`router.rs` 拆分的部分只核对搬移。
- **终止开关在升级后重启时可能不生效**（已修）：重启后旧版 Helper 写的纯文本 pf 令牌不会被丢弃（新的 `discardStaleToken` 只认 JSON），`engage` 见到令牌文件就跳过 `pfctl -E`，pf 开机默认关闭，于是规则载入了却不生效，状态仍显示“开”。同一处的老问题：别的程序 `pfctl -d` 之后也一样。改为只在 pf 实际开着（`pfctl -s info` 为 Enabled）时才信令牌，pf 关着就重新取引用；无法确定开机时间的旧格式令牌一律丢弃。测试 `testAPlainTokenOrADisabledPfIsNeverTrusted`，原有测试的 `pfctl` 替身补上 pf 状态。
- **Helper 每 0.2 秒扫描内核的全部描述符**（已修）：`watchTunnel` 在内核没有 utun 时每 0.2 秒查一次，系统代理模式下整个运行期间都是如此；找到 utun 后又要 5 秒才发现它被更换，这期间新 utun 被拦、旧名字可能已被别的程序占用而放行。改为启动后前 10 秒每 0.2 秒，之后一律每 2 秒。
- **守护扫描反复解析已计过的连接**（已修）：每 4 秒的 `Guard::sweep` 会为每条长期绕过的连接重新查程序路径和身份（解释器还要读进程参数、解析路径）。能改变归类的只有疑似名单，现在给它加版本号 `suspect_epoch`，计数时记下，名单不变就跳过；重载后按新配置再判断一次。测试 `counted_sockets_are_judged_again_only_when_the_suspects_change`。
- **管理员记账留下孤儿订单**（已修）：记录升级付款时，账本若在报价与结算之间变化，结算被拒（409），但刚建的订单留在用户的订单列表里待付。现在这种情况会把它取消。
- **验证**：Helper 相关 Swift 测试 11 项、内核 746 项（1 项忽略）、服务端 67 项通过，内核与服务端 Clippy 通过。终止开关与 utun 识别没有在真机上验证（需要 Helper 与 pf，本机按约定不碰）。

### 2026-11-27 界面：无障碍名称检查、截图与基准图比较

- **无障碍**：写了扫描器 `scripts/ci/icon_buttons.py`（按括号匹配找出标签只有 SF Symbol 的 `Button`/`Menu`/`Toggle`，看修饰链里有没有 `accessibilityLabel`、`actionHelp`、`adaptiveAction`），先用故意不带名称的样例确认它能找出来；对应用全部源码结果为 0。规划里“55 处 `accessibilityLabel` 对 175 个文件”没算 `actionHelp`，而它会设标签。`appHelp` 只设提示，只配它的纯图标按钮会被扫描器报出。另查了把图片当按钮点的 `onTapGesture`，唯一一处所在行已合并为带按钮特性的元素。扫描器加进 CI 的 `build` 任务和 `local-check.sh`（`a11y`）。
- **截图与基准图比较**：原来十几处截图只在设了 `SLUICE_ACTION_SNAPSHOTS` 时把 PNG 写进目录，不比较。新增 `SnapshotBaseline`，页面与对话框两组截图（共 104 张，浅色与深色）经它导出、录制或比较。基准按 macOS 大版本分目录（文字与控件的绘制随系统版本变化），存成 1 倍像素（2 倍时 104 张共 23 MB）；CI 的系统版本与本机不同，提交进仓库也帮不了 CI，只会让历史越来越大，所以基准只存在本机（`.gitignore`），改界面前录、改完对照。让结果可重复花了三步：表单里的文本框要几轮运行循环才定下高度，原来固定等 6 × 50 ms 有时不够（`sheet-add-node` 两次相差 4 pt），改为等布局尺寸连续两轮不变（`SnapshotBaseline.settle`，最多约 3 秒，整组反而从 53 s 降到 35 s）；日志与历史版本的样例时间改为固定时刻；渲染时关闭动画（`SnapshotBaseline.still`），否则活动页、日志页会截到淡入的半途（0.5%–0.8% 的差异）。之后两次运行之间只剩输入框焦点约 0.04% 的抖动，阈值定为 0.06%；把“添加节点”改成“添加新节点”被报出（0.245%）。
- **验证**：截图对照连续 3 次全部一致；单字改动被发现后已改回。

### 2026-11-27 可靠性与安全：属性测试、模糊测试、unsafe 审计、24 小时长跑

- **属性测试**（`proptest`，开发依赖）：规则索引对照逐条检查（随机规则表 × 随机目标，1000 组）；fake IP 表对照一个最近最少使用映射（/28 小表，随机分配与查询，覆盖回收）；守护复核对照路由判断（随机连接序列，含疑似应用与伴随连接的状态变化）。
- **守护复核与路由不一致**（属性测试找到）：目标是域名、连接带来的名字（嗅探到的 SNI 或 Host）属于另一个守护时，路由（`Router::guard_match`）先按带来的名字判断，复核（`Guard::expected_guard`）却把目标和名字放在一起、按守护的定义顺序判断，选出另一个守护，于是把按规则转发的连接当成违规断开。复核改为与路由同序：先用带来的名字（与目标不同时）完整判断一遍，再用目标（`expected_for`）。固定用例 `the_audit_and_the_routing_decision_agree` 加了这两种组合。
- **模糊测试**：新增 `fuzz/`（独立 crate，`#[cfg(fuzzing)] sluice::fuzzing` 暴露 `.mrs`/`.srs` 解析）和 `scripts/fuzz.sh`。两个构建问题：QuickJS 的 C 代码按 ASan 编译后与 Rust 的 ASan 运行时版本不匹配，改为关闭 ASan（`-s none`，只用覆盖率引导，panic 与调试断言照样能发现）；boringtun 自带 cdylib，在覆盖率插桩下单独链接时缺 libFuzzer 符号，链接参数加 `-undefined dynamic_lookup`。种子用仓库里的样本加 CI 的公开节点语料，六个目标各 5 分钟、共约 640 万次执行，没有崩溃。
- **无上限的正则缓存**（模糊测试找到）：`config` 目标常驻内存一路涨过 1 GB。`policy::priority_regex` 把 smart 组 `policy-priority` 的表达式按文本全局缓存、永不释放，每次重载改过的表达式都会留下一份，正则也没有编译大小上限（默认每个可到 10 MB）。改为最多缓存 64 个、满了清空（当前配置的几个会立刻重新编入），每个表达式编译上限 1 MB。修复后同样 80 万次执行稳定在 214 MB。`rule_sets` 目标单个输入可撑到约 500 MB：`.mrs` 允许 64 MB 解压窗口与 64 MB 结果、`.srs` 允许 32 MB，是设计上的上限，峰值随输入释放，保留不改。
- **unsafe 审计**（规划 I 第 9 项剩下的约 38 处：`sysnet`、`api`、`privileged`、`util`、`tunnel_ffi`、`main`、`icmp`、`guard`、`tun`、`reload`、`script`、`fakeip`、`diag`、`capability`）。修了两处：`api::token_path` 用不可重入的 `getpwuid`（返回静态缓冲区，多线程下可能被覆盖），且与 `resource_cache::home` 一样没检查 `pw_dir` 为空，改为共用 `resource_cache::home`（`getpwuid_r`）并补空指针检查；`privileged::recv_with_fd` 没核对控制消息长度（对端发一个不带描述符的 `SCM_RIGHTS` 时，会把清零的缓冲区读成描述符 0，丢弃时关掉标准输入），收到的描述符也没设 `FD_CLOEXEC`（utun 在 `tun.rs` 另设，netops 送来的 UDP 套接字没有，内核之后执行的系统命令会继承），现在接收处统一核对长度并设 close-on-exec，测试断言了这一点。其余（`getifaddrs` 遍历、信号屏蔽线程、ICMP 收包、代码签名查询、`KERN_PROCARGS2` 解析、`clock_gettime`、`fchown`、FFI 入口、只载入本 worker 编译的 QuickJS 字节码）检查后没有问题。
- **其他**：`ListenConflict.port(in:)`/`message(for:)` 已无调用方（端口占用由内核问题代码直接给出端口），删去；Helper 拒绝无端口开启系统代理的回复改为 `HelperReply.noProxyPort`，应用的 Helper 自检按它识别。规划里的“崩溃收集”早已实现（`ReportCenter`），规划没更新，已改正。
- **24 小时长跑**：09:07 开始，`nice` 运行，结果见规划 I 第 8 项。
- **验证**：内核 745 项通过、1 项忽略，全目标 Clippy、`cargo deny check` 通过；属性测试另用 `PROPTEST_CASES=5000` 跑过。

### 2026-11-27 主循环不再每秒醒来；最近请求原地合并

- **主循环**：`Core.poll` 原来每秒一轮，窗口可见时每 2 秒读一次 `/v1/policies` 和 `/v1/mode`，因为这两样没有事件。内核新增 `policies` 事件（`live::policies_changed`）：手动选择、全局出口、出站模式变化，以及单节点测速和策略组检查写入结果时发出（自动选择紧跟在检查结果之后，落在同一个 250 ms 合并窗口内）。合并靠一个守卫对象发送：等待结束或任务被丢弃（运行时关闭）时，都会清除标志并发出事件，不会卡在“待发送”。这个问题是新测试 `routing_changes_send_a_policies_event` 在全量运行时暴露的：每个 tokio 测试有自己的运行时，延时任务被丢弃后，标志一直为真。应用收到事件后读取策略组与模式（多个事件共用一次读取），连上事件流时也读一次；事件流连着时，主循环改为可被唤醒的 5 秒等待，断开时立即醒来、恢复每秒一轮；另每 30 秒兜底读一次策略组，照顾 Helper 保留下来、不发这个事件的旧内核。
- **最近请求合并**：`mergedConnections` 原来每次刷新都把全部行建成字典，再整体排序。列表本来就按 ID 有序（较早一次运行的负 ID 在前），改为二分查找原地更新，新行接在末尾（ID 落在中间时才合并排序）。旧实现原样留在测试里作参照：`testInPlaceMergeMatchesTheReferenceOnRandomRefreshes` 每次用新种子随机生成 400 组 × 12 次刷新（重叠与部分快照、重复 ID、ID 重用与归零的重启、上限、未排序的起始列表），逐次比较，连续 6 次全部相同。首版在“未排序起始列表 + 第一次合并就重启”时，给旧行编号的顺序与旧实现不同，已改为按旧实现处理。2000 行 + 500 行的刷新从 8.5 ms 降到 3.8 ms。
- **验证**：内核 741 项通过、1 项忽略，Clippy 通过，路由测试连跑 3 次稳定；Swift 全量 820 项、12 项跳过：第一次全量运行出现 1 个断言失败，当时没有保存日志，之后连续 4 次全量运行、相关的菜单栏、出口地区、配置、耗时上限、请求合并测试各单独重复 10 次，都没有再出现，没能确定是哪个测试；如再出现，先保存完整日志。主循环的节奏没有在运行中的应用里观察（本机不开代理、不启动内核接管）。

### 2026-11-27 Core 改为 @Observable；真实内核测试不再用旧内核

- **为什么**：`Core` 是 `ObservableObject`，约 80 个 `@Published`，任何一个变化都让全部观察 `Core` 的视图（87 处）重算 body，测速、轮询、网络检测时整窗反复重绘。
- **改动**：`Core` 加 `@Observable`，去掉 `@Published`（`LiveFeed` 保持 `ObservableObject`，`LiveGate` 靠它暂停隐藏页）；视图 `@EnvironmentObject` → `@Environment(Core.self)`，`.environmentObject(core)` → `.environment(core)`，`SluiceApp` 的 `@StateObject` → `@State`；两处 `$core.x` 绑定改为显式 `Binding`。视图以外的订阅改用新的 `ObservationWatch`（`withObservationTracking` 循环，变化后在主队列下一轮读新值；`.value` 只在值变化时回调）：菜单栏模型（按 `MenuBarState` 实际读到的属性重建，原来任何变化都重建）、状态栏图标（状态、模式、接管）、节点质量记录、问题弹窗打开主窗口。存在 UserDefaults 里的 `autoRecheckRegions`、`migrationReport` 用 `access`/`withMutation` 声明读写。测试改用 Observation 计数写入（`testNodeResultsArrivingTogetherAreAppliedInOnePass`）。
- **顺带发现**：`GeoSiteImportTests`、`PolicyWorkflowTests`、`StoppedProbeTests`、`StructuredEditorRoundTripTests` 和两组节点库测试各自拼 `target/release/sluice` 的路径且不认 `SLUICE_CORE`；主目录的 release 内核是 11 月 26 日编的，所以此前“含真实内核测试全部通过”其实用的是旧内核。改为统一的 `Core.developmentCore`（`SLUICE_CORE`，否则 release 与 debug 中较新的一个；空的 `SLUICE_CORE` 视为未设置），应用的 `coreBinary` 也用它。
- **拆分**：不做，理由见规划 I 第 6 项。
- **验证**：Swift 全量 819 项、12 项跳过（均为需要专门环境变量或 E2E 钩子的用例）、零失败，真实内核测试用本次编译的 debug 内核。没有启动应用实际看界面（本机约定不开代理、不碰 Helper）；页面与对话框截图测试通过。

### 2026-11-27 应用热路径的耗时上限；请求筛选提速

- **测试**：新增 `AppTimingBudgetTests`（调试构建、本机中位数 → 上限）：请求合并（已显示 2000、新到 500）8 ms → 40 ms；请求筛选（5000 行，搜索 + 分组 + 排序）12 ms → 80 ms；策略组更新（40 组 × 300 节点）21 ms → 150 ms；测速结果应用（16 个结果进同样的组）11 ms → 150 ms。上限按 CI 运行器较慢留了余量，作为规划 I 第 6、7 项改动前后的对照。
- **请求筛选**：原来写在 `DashboardRequestsView.body` 里，抽成纯函数 `DashboardRequestFilters.apply(to:sortedBy:)`（返回匹配行、侧栏分组、显示行）。测出 5000 行要 52 ms，每次按键都要重算：`application`、`host` 是计算属性，前者每次访问都加锁写 `AppNames.paths`，后者每次解析 URL，一次渲染里筛选、分组、侧栏会反复访问；搜索对 8 个字段逐个做不区分大小写的查找。改为建行时算一次两个分组键，并把可搜索字段用 `\u{0}` 连成一个字符串，查一次（查询含 `\u{0}` 时不匹配，所以不会跨字段命中）。52 → 36 → 12 ms。测试 `testSearchMatchesEachFieldButNeverAcrossTwo`。
- **验证**：上述测试与 `DashboardRequestTests`、`DashboardTests`、`RequestActionsTests` 通过；全量 Swift 测试在本轮最后统一跑。

### 2026-11-27 依赖审计：cargo-deny 进 CI，安全公告清零

- **工具**：安装 `cargo-deny` 0.22。根目录 `deny.toml`（只看 macOS 两个目标）和 `server/deny.toml`（Linux 两个目标加 macOS）：安全公告、不健全（unsound）和停止维护一律失败，例外须写进 `ignore` 并注明理由（目前为空）；许可证白名单；只允许 crates.io；重复版本只警告。CI 的 `build` 与 `server` 任务用 `taiki-e/install-action` 安装后运行（`cargo-deny-action` 是 Docker 动作，macOS 运行器跑不了）。根 `Cargo.toml` 加 `publish = false`。
- **内核查出并修复**：`russh` 0.54→0.65（8 条公告，含预认证内存分配和解压无上限；`check_server_key` 现在收到 `PublicKeyOrCertificate`，主机证书按它所认证的密钥核对固定指纹或 known_hosts，与普通主机密钥同一规则）；随之 `ml-kem` 0.2→0.3（REALITY 的 X25519MLKEM768，新增往返测试 `the_mlkem_share_uses_the_standard_encodings_and_decapsulates_a_server_ciphertext`，校验 1184/1088 字节编码与解封装）；`maxminddb` 0.24→0.33（`open_mmap` 不健全；查询改为 `lookup(ip)?.decode()`）；`chrono` 停止维护，`croner` 5 改用 `jiff` 后端，定时脚本改用 `jiff`；`url` 2.5.9、`etherparse` 0.20.4、`heapless` 0.9.4（经 smoltcp，9 条不健全）。`rsa` 的 Marvin 与 `crypto-bigint` 的计时问题随 `russh` 升级消失。
- **服务端查出并修复**：`lettre` 0.11.24（6 条 SMTP 公告）、`rusqlite` 0.37→0.43（捆绑 SQLite 的 CVE；`pragma_update` 不再收 `usize`）、`axum-server` 0.7→0.9（去掉停止维护的 `rustls-pemfile`）、`url` 2.5.9。
- **serde_yaml**：换成 `serde_norway` 0.9.42（serde_yaml 0.9 的维护延续，同一 API 与 libyaml 移植）。用 CI 的公开语料（`fetch_compat_corpus.py`，16 份）加节点对照夹具、两套模板、本地检查夹具共 20 个文件，新旧内核 `sluice import-nodes` 输出逐字节相同。
- **验证**：GeoIP 用 308 个地址（含 IPv6）比较新旧内核 `sluice route` 的 `GEOIP,CN` 判断，结果全部相同。内核 740 项通过、1 项忽略，全目标 Clippy 通过，`cargo deny check` 四项全过；服务端 67 项、Clippy、`cargo deny check` 通过。SSH 和 REALITY 没有和真实服务端互通（CI 的 `interop` 覆盖，需手动触发）。

### 2026-11-27 合并全面优化第一批

- **提交与合并**：worktree `../Sluice-opt` 的改动提交为 `7f1d9a3`（分支 `perf/kernel-locks`），以 `--no-ff` 合并进 `dialog-margins-terminology`（含问题上报重构 `53b7b8d`）。冲突三处：`AGENTS.md` 两边各加一句，合并保留；`reload.rs`、`ruleset.rs` 的测试同时去掉 `.unwrap()` 并保留 `Failure.raw`。问题上报新增的 `src/problem.rs` 仍用 std `Mutex`，改为 `parking_lot`。
- **验证**：内核 `cargo test` 739 项通过、1 项忽略，全目标 Clippy 通过；服务端测试 67 项与 Clippy 通过；Swift 全量 814 项、12 项跳过、零失败。这次用 `SLUICE_CORE=target/debug/sluice` 跑了真实内核的 7 组测试（只用 127.0.0.1，系统接管已替换），没有排除。随后重记性能基线并删除 worktree（规划 I 第 1 项）。未推送，未打包。

### 2026-11-27 问题与提示重构：内核按代码上报问题，应用只有一份文案目录

- **起因**：用户截图的事件“远程资源更新失败，已使用缓存 ×5”。查明是 GLaDOS 订阅链接现在只返回占位配置（一个 127.0.0.1:1080 的 socks5 条目），内核按“只有说明、没有节点”拒收并沿用 11 月 26 日的缓存；应用却用关键词表把它说成泛泛的下载失败、建议检查网络，同一次启动的多次下载合成 ×5。用户要求不打补丁，从全局解决。
- **改动**：设计见“关键设计 → 问题与提示”。内核新增 `src/problem.rs`（原因代码、`Cause`/`Failure`/`classify`、`Board`、`of_config`/`of_rule_sets`、`fatal_line`）和 `resources/problem-codes.txt`；下载、本地文件、配置、监听、增强模式在源头标原因；新增 `GET /v1/problems`、事件 `problems`、错误回答的 `problem`、`catalog` 输出的 `problems`、stderr 末行 `@problem`。应用新增 `Notice.swift`、`NoticeCatalog.swift`；`AppEvents` 只收 `AppNotice`，按状态同步内核问题（结束的标“已恢复”）；`Core.fail`/`report`/`failStart` 取代 `lastActionError` 触发的报告和 `reportProblem`。删除 `FriendlyError`（29 条关键词规则）、`AppEvents.statusTitle`、`needsImmediateAttention`、`ProtectedFolder`、`noteSubscriptionUpdateFailure`、`announceUnusableSubscriptions` 和 DNS 拒绝的日志解析；`appendLog` 不再生成事件。约 60 处动作失败改为 `fail(动作, …)`，50 余处事件改为目录函数并按规范收紧文案。Helper 的“恢复原网络设置失败”“SIGKILL 后未退出”改由 `HelperReply` 常量写出和识别。英文新增 183 条、删除 46 条只供旧表使用的条目。`design-language.md` 增“Copy → Notices”，`AGENTS.md`、`test-matrix.md` 同步。
- **验证**：内核 738 项通过、1 项忽略，全目标 Clippy 通过（新增 `problem::tests` 7 项；`listen_error` 与受保护文件夹用例改为按代码断言）。应用全部 812 项测试零失败、12 项跳过（新增 `NoticeCatalogTests` 6 项，重写 `AppEventsTests`、`ProblemNoticeTests`）；`SLUICE_CORE=target/debug/sluice` 下 `NodeLibraryCoreTests`、`MainFlowTests` 通过。用本机局域网地址提供 GLaDOS 返回的同一份占位内容，`sluice catalog` 输出 `fetch.no_nodes`（订阅「测试」）与 `group.empty`。没有在运行中的应用里看过新事件列表（本机不开代理），英文界面未截图。未提交。
- **用户需处理**：GLaDOS 订阅链接需在服务商处重新获取。

### 2026-11-27 全面优化第一批：内核锁不再连锁失效、release 编译配置、批量测速一次写入

- **方案**：全面审查后排定“规划 → I. 全面优化”五步，每项写明原因与验收；核实后撤下服务端数据库一项（已用 WAL、毒化已处理、Argon2 在阻塞线程池）。其他三个会话同时在本工作区修改（结构化问题上报、设计规范等），本次代码全部在 worktree `../Sluice-opt`、分支 `perf/kernel-locks`（基于 `109e865`），未提交、未合并。
- **锁**：内核与 `benches/` 全部 std `Mutex`/`RwLock`/`Condvar` 换成 `parking_lot`（43 个文件，tokio `full` 已带入同一版本，`Cargo.lock` 只多一行依赖），去掉约 300 处 `lock().unwrap()`。根目录 `clippy.toml` 用 `disallowed-types` 禁止再用 std 锁；`server/clippy.toml` 留空以免规则延伸到服务端（服务端在每处调用恢复毒化，保持原样）。测试 `conns::tests::a_panic_while_holding_a_table_leaves_it_usable`。合并时会与结构化问题上报的会话在 `api.rs`、`reload.rs`、`ruleset.rs`、`subscription.rs` 有文本冲突，按“去掉 unwrap”机械解决。
- **release 配置**：thin LTO、`codegen-units = 1`，panic 仍为 unwind。三次中位数（同机，负载 8–12，有噪声）：SS aes-128-gcm 1158→1656 Mbps（+43%），直连转发 5479→6011 Mbps，chacha20 444 不变，规则判断 51.0k→51.7k/s，载入 6.3→6.1 ms，每连接内存不变；二进制 39.0→27.3 MB；release 构建 66→208 s。`scripts/perf-baseline.json` 未改，合并后重记（规划 I 第 1 项）。
- **批量测速**：原来每个结果分别写 `nodeTests`、`automaticMeasuredAt`、`nodeLatencies`、`testingNodes`、`batchPendingNodes` 并重算全部策略组与目录组（`catalogGroups` 相等也赋值），测 300 个节点约上千次整窗刷新；批量循环每 30 ms 回主线程查空位。改为结果进 `pendingNodeResults`，80 ms 内到达的一次应用（按配置路径与令牌丢弃过期结果），应用后由 `startQueuedNodeTests` 补满 16 个并发；`updateCatalogMeasurements` 相等不赋值；`NodeTestResult` 改为 `Equatable`。失败结果现在也立即更新策略组（原来要等下一次轮询）。测试 `testNodeResultsArrivingTogetherAreAppliedInOnePass`（40 个结果通知不超过 10 次）、`testStaleNodeResultsAreDropped`。
- **unsafe 审计（部分）**：`resource_cache`（23 处，`openat`+`O_NOFOLLOW`+`fchown`，不切换 euid）、`script/worker`（10 处，exec 后 setgroups→setgid→setuid 并验证不能回到 root）、`process`（11 处，libproc 缓冲按返回长度截断，按偏移解析前核对结构大小）已审，未发现问题；剩余清单见规划 I 第 9 项。
- **后续**：未完成事项见规划 I。
- **验证**：内核 `cargo test --lib` 732 项通过/1 忽略，全目标 Clippy 通过；Swift 全量（排除 7 组真实内核测试）781 项/11 跳过/零失败；服务端 Clippy 通过。未启动应用、未碰本机网络、未打包。

### 2026-11-27 全量术语核查与对话框边距统一

- **问题根因**：① 对话框边距由各文件自己写（28、24、`DS.sheetInset` 混用），规则编辑器还把页面容器 `glassPanel`（28 pt 页面边距 + 玻璃框 + 20 pt 内边距）套进对话框，四周叠出约 76 pt 空白，并重复了一行“规则 27”标题；② 没有术语表，同一概念多种说法（兜底/其余所有请求/最终规则、本机直连/直连、账号/账户混用、还没有/没有/暂无、保存中/正在保存），夹杂口语（走代理、你、开箱即用、推荐新手、最前面、试试、知道了、反激活）；③ 确认框标题写成问句。
- **改法（设计层面）**：边距归 `fittedSheet`/`resizableSheet` 统一提供（`DS.sheetInset`），根视图不再自己加；固定页眉页脚的对话框用 `inset: false`。`StructuredConfigEditors` 改为工具栏 + `groupedCard` 表格，条数放进 `SheetHeader(trailing:)`；`LocalRulesSheet` 改 `resizableSheet`。策略组编辑器、链路编辑器去掉通栏分隔线，内容放在 `groupedCard` 上，链路编辑器的取消按钮与主按钮并列。添加规则对话框的页眉、类型列表（`groupedCard`）和页脚（`SheetFooter`）与其他对话框一致。删除节点库项目的影响清单改为一张分组卡片（行间细线），不再一配置一张小卡片。`docs/design-language.md` 的“Copy”新增术语表与文案规则（标题不用问句、不用第二人称、单句不加句号），“Dialogs”新增“Margin”一条。
- **术语核查**：逐条读完应用全部约 3500 条中文文案，按术语表改约 110 条（脚本按字面量替换源码并同步改 `Localizable.strings` 的键），54 条单句错误提示去掉句尾“。”；英文对应项同步更新。存量的 Claude 默认账号名“默认账户”在启动时迁移为“默认账号”。`user-guide.md` 相应改词。
- **协作**：与另一会话（对话框按设计语言重做）分工，`ProblemNotice`、DNS 设置、HTTPS 解密、历史版本四处由它改，术语映射已交给它应用。
- **验证**：`swift build`；`swift test`（排除七组真实内核测试）778 项、11 跳过、零失败；新增 `DialogSnapshotTests`（规则列表编辑器、删除影响清单），与 `PageSnapshotTests` 一起出图核对添加规则、新建配置、链路编辑器。未在真机打开应用，未提交、未打包。

### 2026-11-27 历史版本窗口按设计语言重做；对话框全量核查

- **问题根因**：上次只改了选中行文字颜色和日期折行，窗口本身没有按“Dialogs”一节搭：用系统 `List` 的蓝色整块选中、内容不在卡片上、固定 `.frame(width: 820)` 而不是 `resizableSheet`。差异区方向自相矛盾：标题按“恢复后”写（“删去 0 行，加回 1 行”），逐行标记却是 `diff(旧, 现)`，所以要加回的行标成红色“−”。英文文案同样反了。
- **改法**：`ProfileHistory.restoring(_:over:)` 是唯一方向（恢复会做什么），标题 `restoreSummary`、每行计数和逐行 +/− 都读它，并有测试 `testTheSummaryAndTheLineMarksReadTheRestoreTheSameWay`。左侧按天分组（`days`、`dayTitle`：今天、昨天、带星期的日期），组内只写时间（`timeTitle`），行尾是恢复会带来的 `+n −m`（后台一次算完），重复无用的“5 KB”去掉；行在 `groupedCard` 上，用 `rowHighlight` 选中，选中/悬停行两侧不画分隔线，↑/↓ 切换。右侧差异放进卡片，整行底色铺满，长行折行。窗口改 `resizableSheet(width: 860)`。
- **全量核查与修改**：截图测试补上 10 个此前没覆盖的对话框（新建配置、节点范围、问题提示、链路节点、URL 重写、DNS 设置、MITM、配置名称、模块参数、添加模块；`DNSGeneralSheet`、`RewriteMitmSheet` 因此去掉 `private`）。发现四类问题，与“应用术语和设计规范审查”会话分工修改：① 边距写死 28/24 不一致 → 对方把边距收进 `resizableSheet`/`fittedSheet`（自带 `DS.sheetInset`，调用处不再加根边距）；② `ProblemNoticeView` 重做：警示色 `IconTile` 标题，“排查与解决”和“错误详情”各一张 `groupedCard`（详情可一键复制），`glassButton` 页脚；错误详情卡片占据剩余高度并在卡片内滚动，不再留大片空白，最小 460×360 时仍可滚动（`ProblemNoticeTests`）；③ DNS 设置、HTTPS 解密的复选框改为开关行（新文件 `SheetSwitches.swift`：`SheetSwitchRow`、`SheetRowGroup`，对话框里的开关都用它们），HTTPS 解密关闭时主机列表变淡并禁用；④ 链路节点、策略组编辑器去掉通栏分隔线、内容放上卡片 → 对方修改。
- **验证**：全部 100 张截图（深浅色）复查。规则编辑器最后一轮由本会话收尾：改用 `resizableSheet(inset: false)`（原来固定 860×640、没有对话框表面，取消按钮是灰底），右栏扣除滚动条宽度后与页脚右缘对齐，no-resolve 改用 `SheetSwitchRow`，条件卡片铺满宽度。全量 `swift test` 814 项、12 跳过、0 失败。未在真机打开应用，未提交、未打包。

### 2026-11-27 发布 2.0.5

- 用户要求发布 GitHub 主线 `8821cd4`。提交、构建号、测试数与回滚备份见“发布历史”；三包大小 27,136,089 / 28,912,957 / 51,872,655 字节，网关外下载 Apple 芯片包 14.34 秒。T-83/T-84/T-85、CI 恢复和签名公证继续待做。

### 2026-11-27 不需真机的待做项一次做完：配置包、诊断包、模板改名、四个小问题、补审

- **范围**：用户要求除客观上做不了的以外全部完成。做不了的：真机验收（本机约定不开代理、不碰 Helper）、24–72 小时长跑、与真实服务端互通和重启 CI、Developer ID 与公证、支付回调（暂缓且需支付商）、内核降权第 4、5 步（必须真机验证才能发布）、邮件守护“异常/无数据”（需要真机数据）、模板特例（用户决定以后再定）、codex 全量补审（本机已无 codex CLI）。
- **配置包**（`ProfileBundle`）：节点库订阅读取的本地文件放进包里的 `subscription-files/`，清单 `localFiles` 记原路径 → 包内名，带文件时 `format = 2`（旧版提示先更新）；读取时文件与清单必须一致，不许链接、隐藏文件或超过 32 MB；恢复时放进新配置文件夹的 `subscription-files`（同名不同内容加编号，不覆盖），节点库按原路径改写（`relocating`），失败时撤掉新加的文件。
- **诊断包**：应用导出时把 `AppDiagnosticsReport`（事件含提示与详情、日志页最后 3000 行）临时写成日志目录的 `app-report.txt`，内核照常脱敏收进 `logs/`，导出后删除。Helper 的 `RotatingCoreLog` 改为只按大小轮换，新一轮内核接着写并加分隔行，频繁重启不再把之前的记录挤掉。
- **模板改名**：内核 `TemplateStatus.renamed_overrides`（`subscription::renamed_overrides`）；应用 `Core.followTemplateRenames` → `PolicyChanges.followingTemplateRename`（组名、规则、组成员、出口守护、DNS 规则一起改，`renamingDependents` 与 `upsert` 共用），结果写进事件。
- **小问题**：规则集命中只在 `match_rule` 决定连接时计（`Matcher::credit_rule_sets`，`NOT` 内不计，`preview_route` 下的路由测试与追踪不计），重载经 `RuleSet::carry_hits` 按来源顺序带到新副本；只勾部分节点的订阅有新节点时提示（`NodeScope.leavesOutNewNodes`、`SubscriptionNotice.newNodesLeftOut`）；`include-all` 按 mihomo 源码（`slices.Sort(AllProxies)`、`slices.Sort(AllProviders)`，`include-all-providers` 取代 `use:`）排序，新增组参数 `use-by-name=`（应用改 `use=` 时同步清理）；“规则”页本机规则可拖动排序（`InlineRuleEdit.reordering`，FINAL 不动，搜索时不能拖）。
- **补审**：codex 不可用，人工看了 `privileged.rs` 白名单、`fakeip.rs` 持久化、`KillSwitch`/`TunnelOwner`、脚本 worker 降权、`server/src/store.rs`。发现并修复一处：tun 库创建 utun 不设 `FD_CLOEXEC`，root 内核之后启动的脚本 worker 会继承整个隧道的描述符，沙盒管不住已打开的描述符。修法：worker 启动先 `close_inherited`，`tun::close_on_exec` 给 utun 设 `FD_CLOEXEC`。其余 9 千行内核改动没有逐行审，`last-reviewed` 未更新。
- **测试**：内核 `cargo test --lib` 731 通过、1 忽略，`clippy --all-targets -D warnings` 通过；`swift test` 812 项、12 跳过、0 失败。新增 `testLocalSubscriptionFilesTravelAndTheLibraryFollows`、`testABundleWhoseFilesDoNotMatchItsListIsRefused`、`testANewRunAppendsAfterAMarkerAndOnlySizeRotates`、`testDiagnosticsWritesTheAppReportOnlyForTheExport`、`testTheAppReportListsEventsWithDetailsAndTheLogTail`、`a_local_override_of_a_renamed_template_group_is_reported`、`testALocalTemplateGroupVersionFollowsTheTemplatesRename`、`testNewNodesAreLeftOutOnlyOfASubscriptionTakenInPart`、`include_all_orders_nodes_as_mihomo_does`、`testARuleDraggedOntoAnotherGoesInFrontOfIt`、`a_worker_closes_the_descriptors_it_inherited`，扩充 `sets_record_their_last_load_hits_and_the_rules_that_use_them`。`LiveAPITests.testRowMenuMouseEventsTrackSnapshotAcrossRefresh` 单独跑时失败过一次、全量时通过，是偶发。
- **未验证**：拖动排序与提示文字没有截图；Helper 日志轮换和 utun `FD_CLOEXEC` 需要新 Helper / root 内核才在真机生效。同一目录里另一个会话的界面改动（首页出口 IP、历史版本）没有动。未提交、未打包。

### 2026-11-27 首页出口 IP 恢复原样式与位置；配置页切换宽度与历史版本列表

- **改动**：按用户要求，首页“出口 IP”分组列表（`ce2a70e` 引入）退回原来的“IP 与归属地”卡片：`IPInfoView.swift` 整体恢复到 `ce2a70e^`（标题带图标与副标题、带文字的“刷新”按钮、IPv4/IPv6 两块并排的 `IPAddressTile` 与 `IPFamilyLayout`、按网卡分组的“本机网络”），该文件其余部分在此期间没有改动。位置回到状态卡正下方、“流量与请求”之前（原来在路线卡之后，路线卡已并入状态卡）。`design-language.md` 与用户指南同步。
- **配置页“概况 / 配置文本”横跨整行**（`ce2a70e` 加入，2.0.4 已包含）：`GlassSegmented` 每段 `maxWidth: .infinity`，其他调用都给了宽度，只有 `ConfigView` 没给。改为宽 200。为防再犯，`DesignTokenLintTests.testSegmentedControlsHaveAWidth` 要求每个调用后几行内有 `.frame(width:` 或 `.frame(maxWidth:`；请求页侧栏的两个本来就要撑满侧栏，显式写上 `maxWidth: .infinity`。全部 17 处调用排查后只有这一处有问题。
- **历史版本列表**：选中行的大小文字原用固定 `DS.ink3`，在系统蓝色选中底上几乎看不见，改用请求表同样的 `cellForeground`（随 `backgroundProminence` 变白）；日期原为“2026年11月26日 晚上 11:49:20”在 200 宽的列里折两行，改为 `ProfileHistory.rowTitle`（当年不写年份、一行），列宽 236。排查：用系统选中样式的只有这个 `List` 和请求表（已用 `cellForeground`）；其他可选列表是自绘选中，不受影响。
- **验证**：`swift build`；全量 `swift test` 809 项、12 跳过、0 失败（新增 `testSegmentedControlsHaveAWidth`、`testAVersionIsNamedOnOneLineWithTheYearOnlyWhenItDiffers`；`PageSnapshotTests` 加入历史版本窗口 `profile-history`）。出图核对首页出口 IP、配置页切换宽度和历史版本日期一行；离屏窗口不是激活状态，选中蓝底与白字未实际截到。未在真机打开应用，未提交、未打包。

### 2026-11-26 发布 2.0.4

- 用户要求发布 GitHub 主线 `01d9a5c`。提交、构建号、测试数与回滚备份见“发布历史”；三包大小 27,001,674 / 28,805,480 / 51,601,669 字节，网关外下载 Apple 芯片包 30.4 秒。

### 2026-11-26 通知、主操作与占位文字（设计系统重定已撤回）

- **撤回**：按原则重定的视觉（平面卡片、统一靛蓝、去渐变、中性图标、胶囊控件等）用户认为倒退，已全部退回到此前的样子（Liquid Glass 控件、主卡色调、侧栏选中短条、工具栏状态点等照旧）。
- **保留**：
  - 通知：工具栏平时只是铃铛加未读点，只有警告、错误和持续情况才显示文字（`NoticeStrip.speaks`），日常状态在点开的列表里。
  - 主操作：请求页“清除请求”、配置页“在 Finder 中显示”“历史版本”“配置包”“刷新配置列表”、日志页“导出”收进“…”菜单；请求详情改为图标切换；规则测试按钮改为次要样式；日志页脚不再重复“跟随最新”，“信息”级别不再逐行显示。
  - 占位文字：macOS 只在编辑时采用提示文字颜色，未聚焦时画得接近正文。`QuietTextField` 聚焦时用原生提示（保证输入法组字），未聚焦时自己画最浅的灰，所有带提示的输入框改用它，`DesignTokenLintTests.testPromptedFieldsUseQuietTextField` 防回退。
  - 缺陷修复：首页三项事实之间的分隔原来在自定义布局里画成一个点，改为竖向细线。
- **验证**：`swift test` 803 项通过（12 项按条件跳过）；实窗截图核对浅色和深色均回到原样。

### 2026-11-26 界面实窗走查：高级配置六页、可撤销的删除、键盘与无障碍

- **方法**：用隔离的开发版应用连本机样例内核（`127.0.0.1`，不开系统代理和增强模式），经 `E2ELaunch` 的截图通知逐页截取主窗口、高级配置窗口，浅色与深色。
- **请求表规则列**：值被压成“te…ry”。表格单元格拿不到宽度提议，`ViewThatFits` 无效；改为值优先（`layoutPriority`），类型在表格里用短名（`RuleTypeTag.short`：`SUFFIX`、`KEYWORD`），完整类型在提示里，列宽 165。
- **说明文字**：模块、脚本、重写、DNS、规则集、策略、订阅顶部的说明条移到内容下方，统一为 `PageFootnote`（与“代理服务”页原有的脚注一致）；`GuideStrip` 只留给需要处理的状态（节点范围外、升级迁移）。
- **条目列表**：DNS 静态域名、DNS 规则和重写的表格去掉每行的“编辑/删除”按钮，整行点按编辑、右键删除（`EntryRow`）。
- **撤销**：`UndoOffer` 改为携带自己的恢复步骤。节点库删除（`removeLibraryItem`）记录节点库与每份配置的前后内容，撤销时先恢复节点库再逐份恢复，被改过的配置跳过并说明；没有引用的节点、订阅、链路直接删除（`libraryRemoval` 修饰器），有影响的仍先显示影响。配置自带的节点和订阅（`removeEntry`）、条目表格、策略组都可撤销。高级配置窗口也显示撤销条。
- **删除策略组**：策略页以前没有入口。`PolicyChanges.removalBlocker` 直接读配置文本判断规则、其他组、出口守护和 DNS 规则（DNS 规则读 JSON 的 `outbound`，表格解析不了的行也算）是否使用它；`namesInUse` 给整页一次算出，测试 `PolicyGroupRemovalTests` 保证两者一致。
- **键盘**：规则列表可选中（单击、↑/↓），Return 编辑、⌫ 删除；规则测试命中和从请求打开的规则即为选中行。菜单栏新增“代理”菜单（系统代理 ⌥⌘S、出站模式 ⌥⌘1–3、测试延迟 ⌘T、重新载入配置 ⌘R）。
- **无障碍**：20 个只有图标的按钮只设了提示，VoiceOver 会读符号名；改用 `actionHelp` 命名，`DesignTokenLintTests.testIconOnlyButtonsHaveAName` 防止回退。深色卡片上的 `ink3` 对比度 3.93:1，调到 `#8A93A7`（卡片 4.85:1、斑马行 4.54:1），`ContrastTests` 检查三种文字色在页面、卡片和斑马行上都不低于 4.5:1。
- **其他**：活动页读取每个连接的速度（原来从不请求，卡片恒为 0）；侧栏配置行在窄宽度时只显示状态。英文文案已补齐。
- **验证**：`swift test` 802 项通过（12 项按条件跳过）；未改内核。

### 2026-11-26 账号扩展 worker 退出等待：EPERM 不再当作“进程组已空”

- **现象**：`CodexWorkerPipeTests.testCancellingAndTimingOutAWorkerKillsItsTermIgnoringDescendant` 约每 3–5 次失败一次，单独运行也会。
- **定位**：在测试里读出失败时子进程的状态，在 `CodexWorkerSession.stop` 与等待循环里记下信号结果。失败时：组 KILL 已成功发出，等待循环随后结束，结束时 `kill(-pgid, 0)` 返回 **EPERM**，而子进程仍在该进程组（`p_stat` 为 SRUN，父进程已是 launchd）。它收到 SIGKILL 后正在退出；对正在退出的成员，XNU 的组信号回答 EPERM（有成员但现在不能发信号），只有组里没有成员才回答 ESRCH。等待循环用 `kill(-pgid, 0) == 0` 判断，把 EPERM 当成“组已空”，在账号服务子进程退完之前就返回，下一个 worker 可能在它还用着时删掉临时文件。这是产品缺陷，不是测试计时假设。用独立脚本按同样顺序收组（先回收组长再 KILL、新会话）都不复现，说明 XNU 组语义本身无误，问题在判断条件。
- **修复**：`CodexWorkerSession.groupExists`，只有 ESRCH 才算组已空，EPERM 继续等（仍受 2 秒上限）。测试读 `kill` 的结果后立即保存 `errno`（原来在断言之后读，可能已被改写）；新增 `testAProcessGroupIsGoneOnlyWhenNoMemberRemains`。
- **验证**：修复后该组测试单独连续 40 次全部通过；临时撤掉修复同样跑 20 次失败 4 次。应用全量 798 项、12 跳过、0 失败。未提交前未在真实账号扩展上运行。

### 2026-11-26 界面整理第一轮（分支 `ui/ios-polish`）

- **依据**：上一轮对全部 14 个页面、25 个表单浅色与深色截图、5 个窗口约 70 个表单的审查，标准对照 iOS 26 / macOS 26 与 10 个设计标杆应用（系统设置、健身、天气、Things 3、Fantastical、Linear、Raycast、Craft、Bear 2、Little Snitch 6）。
- **首页**：状态卡与路线卡合并（状态、按状态给出的唯一主操作、细线下三项路线：出站模式、当前节点、接管方式）；“系统代理指向未运行的内核”时标题“代理未运行”，按钮“关闭系统代理”“启动内核”，不再出现“打开系统代理”与“关闭代理”并存。实时数据四卡上移，两列等宽（`minWidth: 0`）；内核未运行时实时流量卡只留一行提示。“IP 与归属地”大卡改为“出口 IP”分组列表；“链路节点”卡移出首页（节点页“添加”里已有）。
- **入口**：旧的横向标签设置页 `OverviewView` 与 `SettingsJumpBar` 删除，`.overview` 只在 E2E 截图里显示 `SettingsWindow`。设置窗口“网络接管”去掉第二套系统代理、增强模式开关，改为只读的“当前接管”状态行，“打开应用时开启代理”从“通用”移入。
- **页面**：请求页工具栏保留暂停、清除、详情三个带文字按钮，HTTPS 解密、应用列表、重载配置收进“…”菜单；ID 列并入时间列（状态点 + 时间，按到达顺序排序，悬停显示编号）。日志页保留跟随最新、导出，自动换行与清除收进“…”。规则页“批量编辑”带文字，测试结果在表格中高亮并滚到命中的规则。出口守护的保护选项改为一张卡内的分组列表，服务卡去掉“＋”改为箭头。节点页来源列表按内容高度显示；“测速”“测试全部”统一为“测试延迟”。DNS 设置改为左名右值的分组列表（默认值灰色，只有地址用等宽字体）。配置页新增“概况 / 配置文本”：概况为说明卡加“配置内容”列表（各部分直达，高级配置里的标注出来），有未保存修改时固定在配置文本。面板窗口第二行去掉重复标题。
- **规范**：表单页脚 Return 确认；新增 `DS.tagRadius`，26 处字面圆角改为令牌；新增 `DesignTokenLintTests`（字面圆角、系统按钮样式、文字自定字号）。审查发现字号与按钮样式的“偏离”绝大多数是图标尺寸和整行点按的 `.plain`，符合规范。
- **验证**：`swift build`；全量 `swift test` 797 项、12 跳过、0 失败（`DashboardTests` 列名与 `NodesLayoutTests` 去掉设置页为有意变化）；全部页面与表单浅色、深色截图核对。新增中文文案已补英文。未在真机打开应用核对交互，未打包。
- **第二个提交**：请求详情的路线条可点（规则打开规则页并标出该条，策略组打开策略页，面板窗口里也会带出主窗口）。删除规则不再先确认，立即删除并在窗口底部显示“已删除规则 · 撤销”（8 秒，⌘Z），撤销只在配置没有再被改动时写回删除前的文本（`Core.undoOffer`、`UndoToast.swift`，`configRevision` 让规则页重读）。策略组卡片本来就能直接切换节点；策略组删除在批量编辑里，有自己的保存与历史版本。引用关系窗口、添加订阅等表单截图核对后不需要改；状态栏菜单是系统菜单，桌面卡片由 `DesktopCardsTests` 检查尺寸。
- **另记**：`CodexWorkerPipeTests.testCancellingAndTimingOutAWorkerKillsItsTermIgnoringDescendant` 的偶发失败已在同日“账号扩展 worker 退出等待”修复（根因在产品：EPERM 被当作进程组已空）。

### 2026-11-26 Gemini 桌面应用登录不了：fake IP 统一由一张表、一个入口还原

- **现象与定位**：装 2.0.3 后 Gemini 仍登录不上。内核日志里 Sluice 没有拦截任何 Gemini 请求；控制 API 的最近连接显示 Gemini 应用（`/Applications/Gemini.app`）连 `198.18.0.46:443` 的每条连接都上传 1554 字节、下载 0 字节，来源是 `127.0.0.1`（经系统代理）。Chrome 访问 `gemini.google.com`、`accounts.google.com` 正常。根源见“关键设计 → 虚拟地址（fake IP）”：只有隧道把 fake IP 还原成域名，代理入口把假地址交给了节点。
- **修复**：按用户要求从设计上消除（不只给代理入口打补丁），见“关键设计 → 虚拟地址”：唯一的表 `fakeip::Pool`（按最近使用回收、跨重启保存）、唯一的转换 `Router::destination`（全部入口和路由入口都经过）、最后一道 `refuse_fake_dial`、SOCKS5 UDP 回包地址、状态显示。应用：`CoreCapability` 加“虚拟地址表”“跨重启保留”“仅内存”（英文已补），`memory` 标黄。
- **测试**：`fakeip::tests`（分配与还原、按最近使用回收、保存与读回只认同网段、坏行与符号链接、安装与卸下）、`router::destination::tests`（三条规则、没有增强模式时不碰网段、任何出站都不发往 fake IP、守护按 fake IP 背后的名字判断，TCP 与 UDP）、`inbound::tests` 新增 4 项（HTTP CONNECT、SOCKS5 CONNECT、HTTP 绝对 URI 的 `Host`；表里没有时按握手名字或拒绝；守护在代理入口按名字判断；SOCKS5 UDP 回包地址）、`tun::tests` 新增 1 项（隧道 UDP 连 fake IP 与丢失的 fake IP），`the_audit_and_the_routing_decision_agree` 补转换后的四种目标形状。修 LRU 时 `dns::tests::pool_wraps_and_evicts` 暴露出同一毫秒内次序不定，已改为递增序号。`a_proxy_request_for_a_bare_address_is_guarded_by_the_name_it_sends` 的记录目标改为 `chatgpt.com:443`（与隧道一致的有意变化）。
- **验证**：内核全量连续 3 次 728 通过、1 忽略；clippy 通过；应用 `swift build`，全量 `swift test` 794 项执行、12 跳过、0 失败。未在真机开增强模式验证（本机约束），真机用例见测试矩阵 T-85。未提交、未打包；已安装的 2.0.3 不含此修复。

### 2026-11-26 发布 2.0.3

- 用户要求发布 GitHub 主线 `1527f99`，复用同构建号的三架构 DMG（打包见下一条）。上传连接中断后经断点续传完成。提交、构建号、测试数与回滚备份见“发布历史”；三包大小 26,936,277 / 28,772,745 / 51,529,281 字节，网关外下载 Apple 芯片包 14.39 秒。

### 2026-11-26 2.0.3 打包；模板与签名 GeoSite 生成并交给部署

- **起因**：用户要求完成规划 H 第 1、2 项（发布模板与 GeoSite、打包下一版并验收）；随后决定服务器上传写进部署文档，由其他 agent 完成。
- **版本**：升到 2.0.3（`Cargo.toml`、`Cargo.lock`、`apps/macos/Tunnel/Info.plist`）。新模板的 `MIN_APP` 改为 2.0.3：2.0.2 的内核没有空 smart 组与改名迁移的修复，推给它会让“以 Sluice 规则为起点”在没有节点时失败、旧组的选择丢失；2.0.2 继续用内置模板。发布的模板与 2.0.3 内置的完全相同，所以不灰度。
- **模板与 GeoSite**：`SLUICE=target/debug/sluice scripts/publish-templates.sh deploy/downloads` 下载最新 geosite.dat，`check-templates.py` 两套模板 67 个主机全部通过，签名写入 `deploy/downloads/templates/`（六个文件的校验值记在 `deploy/UPGRADE-GUIDE.zh.md`）。本机起回环 HTTP 服务、`SLUICE_TEMPLATE_BASE` 指向它、独立缓存目录，2.0.3 内核 `catalog --refresh` 取到模板来源 `signed`、版本 `2026112501`，geosite.dat 签名校验通过，`sluice check` 1.4 秒。SSH 被权限拦下、也不确定网关地址，上传写进部署文档第一节，原“出口守护共享清单”一节标为已完成。
- **打包**：`VERSION=2.0.3 BUILD_NUMBER=20261126131752 scripts/build-dmgs.sh`（内嵌线上授权公钥）。第一次在签名脚本末尾的新检查处失败：App 实际已带 runtime，是 `codesign -dv | grep -q` 在 `pipefail` 下因 grep 提前退出而误报，改为先读入变量再判断（对新包通过、对已安装的 2.0.2 拒绝），同一构建号重打。产物：`Sluice-2.0.3-apple-silicon.dmg`（`3153a793…7b5ca`）、`-intel.dmg`（`4fdb6ac0…ab1551`）、`-universal.dmg`（`5778207c…efe870`）。
- **核对**：`hdiutil verify` 三条都通过；逐条挂载：版本 2.0.3 与构建号一致，App、Helper、核心、菜单栏程序 `flags=0x10002(adhoc,runtime)`，架构分别为 arm64、x86_64、通用，`codesign --verify --deep --strict` 通过，App 带 `disable-library-validation`，Helper 的 launchd plist 有 `RunAtLoad`，核心内置模板版本 `2026112501`，授权公钥已内嵌。Apple 芯片包里的 App 跑只读的 `--helper status`：正常启动（Sparkle 加载），`DYLD_INSERT_LIBRARIES` 注入的库不运行。
- **未做**：没有上传服务器、没有运行 `site-release`、没有发布安装包；按本机约定没有安装或真机验收（T-83、T-84 待在没有其他代理的 Mac 上做）。

### 2026-11-26 安全审查：开机空档、Helper 调用方可被注入、WebRTC 只认端口

- **起因**：用户要求检查应用和出口守护是否仍有漏洞、能否泄漏真实 IP，并要求“全部修复，从全局、从根本修复，不能产生新问题”。
- **审查结论（无需修改）**：守护的路由判断没有发现绕过：规则或直连模式选直连一律拒绝；出口未验证、过期、轮换或是本机地址都拒绝；节点不支持 UDP 时报错不回落直连；智能组重试只在守护允许的节点里换；受守护的 UDP、ICMP 与无 IPv6 出口时的 IPv6 预先拒绝；严格模式、断网保护、阻止 IPv6 绕行、防 WebRTC 泄漏默认开启；崩溃、休眠、内核重启期间断网保护保持。
- **修复一（开机空档）**：Helper 的 launchd 配置只有 `MachServices`，开机后要等 App 第一次连接才启动，`KillSwitch.restoreAtLaunch` 也要到那时才运行；从登录到 Sluice 连上 Helper 之间，随登录启动的受守护应用可以带真实 IP 直连（`docs/helper.md` 原写“含开机”与实际不符）。两种安装方式的 plist 都加 `RunAtLoad`，Helper 协议升到 8，旧 Helper 回报过期，走已有的重新登记 / 兼容重装流程。
- **修复二（Helper 调用方可被注入）**：发布包是不带 hardened runtime 的 ad-hoc 签名，Helper 只核对调用方路径（兼容安装核对 cdhash）。在本机用只读的 `Sluice --helper status` 验证：`DYLD_INSERT_LIBRARIES` 注入的库在已安装的 2.0.2 里会运行，而路径和 cdhash 都不变。修复：`build-app.sh` 给 App、Helper、核心、菜单栏程序加 runtime，App 加 `disable-library-validation` 加载 ad-hoc Sparkle（实验确认：不加时 dyld 因 Team ID 不同拒绝 Sparkle，加了以后库能加载、注入仍被拦）；Helper 两条 ad-hoc 路径都要求磁盘上的 App 带 runtime，并把它的 cdhash 设为每条消息的签名要求（`hardenedCDHash`，按 dev/inode/大小/时间缓存）；签名脚本最后检查 App 带 runtime。Sparkle 自己的程序保持原样，不影响更新。CI `scripts/ci/helper.sh` 的测试客户端改用 runtime 签名。核心在 runtime 下跑 `check`、`route`、`run` 与脚本规则正常（脚本 worker 在本机被 SIGKILL，未加 runtime 的同样如此，是本机沙盒问题）。
- **修复三（WebRTC）**：原来只认 STUN 常用端口，而且 UDP 443 被标成 QUIC，`webrtc_would_leak` 只看 `Proto::Udp`，TURN 常用的 UDP 443 和网站自定义端口的 STUN 都不在保护内；浏览器只认 10 个名字。改为按每个 UDP 流的第一个数据包识别 STUN 请求（`guard::is_stun_request`，RFC 8489：魔数、长度、请求类，TUN 与 SOCKS5 UDP 两个入口，`ConnInfo::stun`），端口列表保留；QUIC 标签的流也检查；`is_browser` 另按家族识别 Chromium 系（`<Name> Framework.framework/…/Helpers/`，排除 Electron、CEF）和 Firefox 系（`firefox`、`plugin-container`）。开启时 TUN 先读一个数据包再路由（数据包本来已到达，不等待）。
- **说明而不改**：断网保护按 pf 的 `user` 区分进程，只对 TCP/UDP 生效，root 与系统账户、ICMP 不在范围（文档补写；根本办法是内核以独立账户运行，见规划“内核降权第 4、5 步”）；关闭严格模式或断网保护时的空档、只开系统代理时不经过 Sluice 的流量属于设计（应用有提示）；Sluice 自己查询真实 IP 时直连 ipify/ipwho.is、系统代理模式下 DNS 走运营商，不会把真实 IP 暴露给受守护的服务。
- **验证**：内核新增 `stun_requests_are_recognised_by_their_format_on_any_port`、`browsers_are_recognised_by_family_and_embedded_chromium_apps_are_not`，扩充 `webrtc_address_discovery_never_goes_direct_unless_turned_off`；Helper 新增 `HardenedClientTests`；在暂存目录复制已安装的 App 按新方式重签，只读命令能运行、注入被拦，已安装的原版注入生效。没有打包，没有安装新 Helper，开机启动与新 Helper 的真机验证见测试矩阵 T-84。未提交。

### 2026-11-26 偶发失败的内核测试：找到根本原因并修复

- **`router::tests::inheriting_global_mode_does_not_close_guarded_connections`**：连接表 `live::ACTIVE` 整个进程共用，`reroute_guarded`（选节点、切模式、自动组切换）、`reroute_after_reload`、`live::close_all`、`Guard::invalidate_all` 都扫描整张表；`router::guard_tests` 等并行时把本测试登记的带守护连接一起断开。修复：测试构建下 `LiveConn` 记下登记线程，`live::active()` 只返回当前线程登记的连接（每个 `#[tokio::test]` 在自己的线程上运行），产品构建不变。回归测试 `live::tests::each_test_sees_and_closes_only_its_own_connections`。
- **`router::tests::udp_setup_through_a_silent_tls_peer_ends_at_the_setup_deadline`**：断言超时后仍在暂停时钟下用 `timeout(5 s)` 等对端看到关闭；运行时空闲时暂停的时钟直接跳到这个定时器，系统稍晚送达的关闭就判为超时（11-24 的修正只改了何时暂停）。修复：等对端前 `tokio::time::resume()`。
- **`api::tests::http_details_need_the_token_and_report_headers_in_order`**（11-24 记为偶发）：假设连接 1 没有 HTTP 记录，但连接编号全进程共用，1 号常是别的测试的 MITM 连接。改用计数器发不到的编号。
- **验证**：不带修复时，`guard` 筛选 200 次 `inheriting_…` 失败 2 次，加压下 `router::`/`guard` 30 次 UDP 用例失败 2 次；带修复各 0 次。全量 `--lib` 连续 5 次 712 通过，加回归测试后 713 通过、1 忽略；clippy 通过。未提交。

### 2026-11-26 Gemini 网页登录：访问守护域名时旧伴随连接全部重连

- **现象**：Chrome 里 Gemini 登录不上；通知条“已断开不符合 Gemini 守护的连接 · ssl.gstatic.com:443 · 应受守护的连接未经守护”×8（06:00:30 美东）。
- **日志**（`/Library/Logs/Sluice/core.log`，11:00 UTC）：`egress guard gemini audit: closed … from Google Chrome Helper (Aperitif): unguarded (companion)` 共 9 条，目标是 `accounts.google.com`、`apis.google.com`、`ogs.google.com`、`ssl/www/fonts.gstatic.com`。这些连接在 Chrome 访问 `gemini.google.com` 之前建立，按规则走“境外”（恰好是同一个 RESIP 节点）。访问 Gemini 后它们成了伴随地址，4 秒一次的复核（`Guard::audit`）才发现并断开，登录途中被切断。
- **规则（用户确认，方案 B）**：程序访问服务后，它的伴随流量一律走守护。访问的那一刻断开该程序此前未经守护的伴随连接（不论出口），复核不设例外。讨论过的“出口被允许就保留”“出口须一致”两个中间方案都已撤回，未保留。
- **修复**：`Guard::visited` 返回是否开始新的伴随窗口；`matches_full` 在开始新窗口时调 `close_unguarded_companions`，在这条连接建立前断开（日志 `closed N earlier companion connection(s)`）。建连可能要几秒，路由判断在访问前、登记在断开后的伴随连接会漏过，所以 `Router::counted_live`（`connect` 与 `connect_decided` 共用，`stats::counted_registered`）在登记后调 `Guard::missed_companion` 再查一次并断开；两步一前一后，无论谁先都能抓到。复核本身不变。
- **未修（用户决定）**：在登录页停留超过 10 分钟、期间不请求 Gemini 域名时窗口过期，之后的伴随连接按普通规则出口发出，回到 Gemini 时会被断开一次。修它（伴随地址的使用也续期）会让 Chrome 的 Google 共享地址长期受 Gemini 守护，守护出口不可用时 Gmail、YouTube 登录也被拦，代价更大。
- **其余**：同时段的 `egress guard gemini: closed 1 connection(s)` 是网络变化时 `Guard::invalidate_all` 关闭旧连接；断网期间“could not check … Network is unreachable”导致的拒绝，均为预期。
- **测试**：`visiting_the_service_reconnects_earlier_unguarded_companion_connections`（直连、其他节点、已验证节点的旧伴随连接都断开，已守护、无关地址、其他程序保留，窗口内重复访问不再断开，`missed_companion` 在窗口内、未经守护时命中）；`the_audit_closes_connections_that_do_not_follow_the_guard` 改为访问时即断开。
- **验证**：内核全量 712 通过、1 忽略，clippy 通过。并行全量中 `router::tests::udp_setup_through_a_silent_tls_peer_ends_at_the_setup_deadline`、`inheriting_global_mode_does_not_close_guarded_connections` 各偶发失败一次，根本原因已在同日“偶发失败的内核测试”修复。未在真机 Chrome 上登录验证；已安装的 2.0.2 不含此修复。未提交。

### 2026-11-26 诊断包：桌面上的订阅文件被误报为“需要修复辅助程序”，重复规则被报为失败

- **起因**：用户转来另一台 Mac（2.0.2，增强模式由 Helper 以 root 运行内核）的事件截图与诊断包：两条“错误”——“没有足够的权限”（提示修复辅助程序）和“新建规则失败：已有相同的规则”。
- **原因**：诊断包里唯一的权限错误是节点库订阅 `zeng0` 指向 `~/Desktop/zeng0.yaml`，root 内核读取时得到 `Operation not permitted (os error 1)`：macOS 隐私保护（TCC）不让未授权进程读桌面、文稿、下载和 iCloud 云盘，与管理员权限无关。`FriendlyError` 把所有 permission denied / operation not permitted 都解释成“增强模式需要管理员授权、修复辅助程序”，修复也不会好。诊断包不含应用日志，Helper 日志止于 15:30Z，23:39 那条事件由哪个操作触发无法从包里确认。重复规则：`RequestRules.adding` 遇到条件和策略都相同的规则时抛错，被当成失败并附上“查看日志、导出诊断”的通用提示。
- **修复**（与用户讨论后按 Surge 的做法）：本地订阅文件在添加或改地址时复制到配置文件夹的 `subscription-files/`（`Core.importingSubscriptionFile`，相同内容复用副本，已在其中的文件和远程地址不变），订阅指向副本；增强模式的 root 内核由 Helper 启动，应用得到的隐私授权管不到它，所以不请求授权、也不同步原文件。已指向受保护文件夹的旧订阅：`FriendlyError` 写“macOS 不允许读取「桌面」里的文件”，事件带“复制到配置文件夹”（`Core.protectedFileAction` → `copySubscriptionFileIntoSluice`，只改 `policy-path`），`reportProblem` 与订阅更新失败共用；其余权限错误的提示同时写明两种原因；内核读本地文件被拒时在错误里加同样的说明（`ruleset::protected_folder_hint`）。相同规则改为 `RuleAlreadyExists`：发一条“信息”级事件“这条规则已经存在”，带“查看规则”跳到规则页，不再算失败。
- **顺带发现并修正的模板问题**（属于 PR 32 的改动）：带真实内核的 `NodeLibraryCoreTests` 暴露两处回归：没有节点时“以 Sluice 规则为起点”的配置里 `AI 自动`（smart）只剩 REJECT 占位而校验失败，改为 `GroupDef::empty` 标记占位，router 只放过占位（手写 `smart, REJECT` 仍报错）；`sluice:geosite` 未发布时每个 GEOSITE 类别各自请求一次网站（约 40 次 404），`sluice check` 从 1 秒变成 37 秒、超过应用 30 秒的检查时限，改为失败后 10 分钟内直接用回退源（3.6 秒）。
- **验证**：`swift build`；`FriendlyErrorTests`、`RequestActionsTests` 通过；`SLUICE_CORE=target/debug/sluice` 下 `NodeLibraryCoreTests` 9 项（含新增的复制与旧订阅改指向）与 `MainFlowTests` 通过；内核新增 `a_file_in_a_privacy_protected_folder_says_why_it_cannot_be_read`、`rules_copied_from_a_template_load_before_any_node_exists` 通过。未在真机复现（需要 Helper root 内核和桌面上的订阅文件）。未提交。

### 2026-11-26 智能配置模板重新设计，模板与 GeoSite 独立于应用发布

- **起因**：用户指出模板必须能随时更新、不跟着应用走，并质疑 Telegram 为何单独一组。核对发现：模板只在发版时发布；Telegram 组只匹配域名，而客户端按 IP 连接，内置 GeoIP 又没有 Telegram，组形同虚设；任何签过名的旧模板都会被接受；GeoSite 用 GitHub 的最新版，类别改名会让规则悄悄失效。用户确认按方案做，TikTok 这类特例以后再定。
- **模板**：`scripts/templates.py` 从同一份定义生成两套模板（CI `--check`）。分组按出口要求：默认出口、AI（首选 `smart` 组“AI 自动”，排除香港、中国、高倍率）、流媒体（拒绝 YouTube UDP 443）、社交（合并 Telegram 与社交媒体，加 Telegram 官方地址段）、回国（仅 global）、广告拦截（默认直连）；删去 Google、开发者、游戏平台、Apple、Microsoft 组，大陆模板改为规则直连 Apple、Microsoft、`steam@cn`。测速容差 50 → 100 ms，自动选择排除中国节点。类别名对照本机缓存的 meta-rules-dat geosite.dat 核实（`apple`、`microsoft@cn`、`steam@cn`、`google-gemini` 等）。
- **内核**：`# sluice-template-version:` 与防回滚（不低于内置和已接受版本）；`# sluice-template-renames:` 让旧组的选择带到新组（`Router::follow_renames`）；模板每 6 小时检查（`TEMPLATE_CHECK_SECS`）；`SubscriptionInfo.template` 报版本和来源；`sluice:geosite` 读签名的 geosite.dat，失败回退 MetaCubeX，正文下载失败时旧正文按原签名有效（自测时发现并修正了把新签名记成旧正文的错误）。
- **发布**：`scripts/check-templates.py` 用要发布的 geosite.dat 经 `sluice route` 核对两套模板共 67 个主机；`publish-templates.sh` 先检查再签名 geosite 与模板；`docs/release.md` 加“只更新智能配置模板”流程（灰度 → 全量，撤回用更高版本号）。
- **应用**：说明卡显示模板版本与来源，加“检查模板更新”；新建配置按地区或中国时区推荐大陆模板；两套模板的说明文字更新。
- **验证**：内核全量 `cargo test --lib` 709 项通过、1 项忽略；新增防回滚、改名解析、签名 GeoSite、两套模板规则全部转换与选择迁移的测试；clippy 无新增告警（仅 vendor/h3 原有警告）；`check-templates.py` 用本机缓存的 geosite.dat 67 项全部通过；Swift `SmartTemplateTests` 等通过、`swift build` 通过。未在真机运行智能配置（按约定不碰本机网络），未发布模板和 geosite 到服务器，未提交。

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
