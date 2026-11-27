# 开发进度与规划

开始新的开发前先读这份文档：它记录现在到哪一步、接下来做什么、改动前要知道的设计，以及验证方法和本机环境的坑。每次开发结束时更新它：“开发记录”最上面加一条，“当前状态”“规划”按实际情况改。这样新会话不需要回看对话历史。

用户可见的行为写在 `user-guide.md` 和 `README.md`，测试用例写在 `test-matrix.md`，代码分布写在 `AGENTS.md`；这里只写进度、规划和开发时需要知道的背景。

## 当前状态（2026-11-27）

- **全面优化**（2026-11-27）：规划 I 中不需真机、不需用户决定的各项已做完，合并进 `dialog-margins-terminology`（`1672e0c`）。剩下：GitHub Actions 账单（恢复 CI）、24 小时长跑的结果、约 2.7 万行未审代码、需用户决定的界面与产品项、需专用机或账号的项，见“规划 → I”。截图基准图与模糊测试语料只在本机（`apps/macos/Tests/SluiceAppTests/Snapshots/`、`fuzz/corpus/`，均被忽略），基准已按合并后的代码重录。
- **主线**（2026-11-27，已含于 2.0.5）：配置包带本地订阅文件、诊断包补应用事件与日志、Helper 日志按大小轮换、模板改名时本地版本跟随、规则集命中、部分节点订阅的新节点提示、`include-all` 顺序、规则拖动排序、脚本 worker 不再继承 utun 描述符；这些改动在 `da11422` 提交，`8821cd4` 继续修正 IP 与位置卡片等界面问题。详见开发记录。

- **已发布**：正式版 2.0.5（2026-11-27），发布源码快照 `891e8c3`（基于 GitHub 主线 `8821cd4`）。三架构 DMG 共用构建号 `20261127055128`（UTC），官网、三个签名 Sparkle 更新源及配套数据已上线。模板继续为 `2026112501`、最低应用 2.0.3，GeoSite 沿用已验证版本。服务端源码不变，两个服务进程和现有二进制保持运行，数据库仍为 schema 13；回滚备份 `/root/sluice-upgrade-backups/release-2.0.5.ljjt5gt0`。
- **安装包**：`dist/Sluice-2.0.5-{apple-silicon,intel,universal}.dmg` 已发布、未在本机安装。ad-hoc 签名，App、Helper、核心和菜单栏程序带 hardened runtime，未完成 Apple 公证。
- **订阅节点以 mihomo 为准**（2026-11-27，已提交）：mihomo 不读的参数忽略并上报，mihomo 读而 Sluice 不支持的让节点“暂不支持”，参数表从 mihomo 源码生成并每周检查，见开发记录与“关键设计 → 兼容策略”。
- **问题与提示重构**（2026-11-27，已提交 `53b7b8d`，未发布）：内核按代码上报问题，应用只有一份文案目录，见“关键设计 → 问题与提示”和开发记录。
- **本轮验证**：内核 731 项通过、1 项忽略；选定 Swift 测试 777 项、11 项跳过、零失败；全目标 Clippy、网站 10 项、更新源 2 项、模板生成一致性及两套模板 67 个主机路由检查通过。三架构包的镜像、版本、公钥、架构、代码签名和更新签名，以及官网与下载文件的公网验收均通过。应用测试排除七组真实内核相关测试，详见本次记录；CI 仍手动停用，T-83/T-84/T-85 真机验收未执行。
- **需要真机确认**（本机按约定不开代理、不碰 Helper，见“验证 → 本机约束”）：Helper 协议 8 的开机启动与调用方校验、协议 7 的网络保护（测试矩阵 T-80–T-82）；NE 隧道重启、配置路径同步、外部断开检测；同网卡换网 DNS 跟随；系统代理例外（需新 Helper）；脚本子进程能否进入沙盒（看“内核实际状态”里脚本是否为“沙盒子进程”）；网关模式与局域网设备；无可用 IPv6 时微信等直连不再等满 10 秒；其他程序（如 EasyGPT）逐个服务写 PAC 时 Sluice 最终改回；Chrome 里 Gemini 登录不再被复核断开（访问时旧伴随连接全部重连，已含于 2.0.3）；Gemini 桌面应用经系统代理连 fake IP 时能登录、虚拟地址表跨内核重启保留（测试矩阵 T-85，已合并，待真机验收）；24–72 小时长跑。详见“规划 → D”。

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

### 内核降权（第 1–3 步已实现，Helper 尚未使用）

**现状**：Helper 以 root 运行整个 `sluice run`，协议解析、订阅与模块下载、MITM、规则全在 root 下。真正需要 root 的只有：创建 utun（`tun::create`）与 `ifconfig`；增删路由（`sysnet` 里的 `route`）；改系统 DNS（`scutil`/`networksetup` 与 DNS journal）；网关模式的 `sysctl` IP 转发和在局域网地址上监听 53 端口；看到其他用户进程的套接字（`process::sees_all_processes`，进程规则和守护的 `sweep`）。断网保护（pf）已经在 Helper 里。

**目标**：把内核拆成两个进程，都由 Helper 启动。
- `sluice netops`（root）：只含上面这些操作，经 socketpair 接收**白名单命令**并逐条校验：路由只能指向它自己建的 utun，或者是物理网卡上带 `-ifscope` 的默认路由；DNS 只能设为 fake-IP 段里的地址或恢复 journal；IP 转发只在配置开了网关模式时开；套接字清单只返回五元组和 pid/路径。它持有系统状态，内核崩溃时由它恢复路由和 DNS（比现在更稳：恢复不依赖崩溃的那个进程）。
- `sluice run`（配置所属用户）：其余一切。utun 的文件描述符和 53 端口的监听套接字由 netops 创建后经 `SCM_RIGHTS` 传过来。
- 复用 Rust 现有代码：`sysnet` 的命令改经一个 `Privileged` 接口调用，root 时直接执行（今天的行为），降权时发给 netops。Swift Helper 基本不变，只是启动这一对进程。

**分阶段**（每步都能单独发布，行为不变的先做）：
1. ✅ `src/privileged.rs`：`sysnet::sh` 把改动系统的命令（`privileged::is_change`：`route add|delete|change`、`ifconfig <utun> …`、`networksetup -set…`、`sysctl -w`）交给 `privileged::exec`，读取照旧在本进程（`sysnet::run_local`）。没有连接 netops 时直接执行，行为不变。
2. ✅ `sluice netops --fd <n>`（`privileged::serve`，长度前缀 JSON）逐条按 `privileged::check` 白名单校验后执行：路由只能指向它自己建的 utun 或带 `-ifscope` 的接口，不改未限定网卡的默认路由，必须 `-n`；`ifconfig` 只能给自己的 utun 加 IPv6 地址；DNS 只能设为地址或 `Empty`；`sysctl` 只能改两个转发键。`sluice run --privileged-fd <n> <配置>` 连接后全部特权操作走 netops。用真实二进制验证过拒绝路径（`/bin/sh`、未限定默认路由被拒，非 root 建 utun 失败），未在 root 下端到端跑过。
3. ✅ 文件描述符传递（`SCM_RIGHTS`）：`OpenUtun` 由 netops 建好并配置 utun 后把描述符交给内核（`tun::create` 用 `raw_fd`），netops 自己也保留一份；`BindUdp` 只给 53 端口（网关模式 DNS）。`process` 看其他用户进程的套接字还没走 netops：非 root 时只看得到本用户进程，守护的 `sweep` 可由应用的 `GuardFlowFeed` 补充。
4. 未做：Helper 改为启动 netops（root）+ run（降为配置所属用户），`capability` 的 `privileges` 报 `user`；断网保护的 `TunnelOwner` 改认持有 utun 的进程（netops 创建、run 持有，两者都要认）。
5. 未做：真机验证：增强模式、换网、休眠、网关模式、断网保护、内核崩溃恢复，按测试矩阵 S 系列。

**风险**：NE 后端不受影响（扩展本来就不是 root）。断网保护的 utun 归属判断要同时改；Helper 协议号要升；旧 Helper 搭配新内核时回退为 root 运行（`capability` 报 `root`，诊断里看得到）。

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

**升级迁移**（一次性，升级后首次启动时自动进行）

- 实现：`NodeLibraryMigration.swift`。纯函数 `NodeLibraryMigration.migrate(profiles:library:legacyLibrary:reserved:)` 算出新节点库、每份配置的新文本、改名映射（迁移已选节点用）、给用户的说明和要内核解析的范围请求；`Core.migrateToNodeLibraryIfNeeded`（`MainView` 启动时、自动启动之前调用，E2E 不跑）做备份、对跟随型完整导入跑 `detach-profile`、调用纯函数、用 `sluice check --structure` 检查每份配置（含没迁移的那些，不通过的也不迁移并重新计算）、用 `sluice nodes` 把智能配置的过滤结果钉进节点范围、写文件、迁移选择、删除旧的 `subscriptions.library`，结果存为 `NodeLibraryMigrationReport`（偏好设置 `nodeLibrary.migration.v1`）。`restoreNodeLibraryBackup` 30 天内从备份恢复；`convertKeepingLocalRules` 把“需要处理”的配置去掉来源的组和规则后迁移。
- 名称规则补充：迁移时没动的配置，它自己的订阅、节点和组的名字都保留（`ownNames` 进 `reserved`），节点库不占用，否则它会因为重名载不进来。
- 内核补充：节点库里的订阅下载失败，只记为这条订阅的错误（`last_error`），即使是严格检查也不让配置载入失败（`Config::library_subscriptions`）；配置自己写的订阅仍然严格。否则一个坏订阅会让所有配置都保存不了。

1. 触发：任何配置里还有订阅、手动节点、链路、旧式 `policy-path` 组或跟随型完整导入，或存在 `subscriptions.library`。
2. 备份：全部配置、选择文件、出口地区文件、旧订阅库复制到 `<配置目录>/.backup-<时间>/`。
3. 跟随型完整导入：用缓存里最后一次下载的来源停止跟随，转成自定义配置，来源留作订阅。转不了的（没下载过、sing-box、解析失败）文件不动，标“需要处理”并写明原因，可选“只保留本地组和规则转为自定义”或删除。
4. 订阅进节点库，地址加 User-Agent 相同的合并；名称取第一次出现的，冲突加编号，各配置的引用、节点范围和选择跟着改。同一地址在不同配置的过滤不同时，节点库不放过滤，自定义配置里 `use=` 它的组加等价 `node-filter`，智能配置把过滤结果写成单节点范围。
5. 手动节点进节点库，定义相同的合并，同名不同定义的改为“名称（配置名）”。每跳都是节点的链路进节点库，含策略组的留在原配置作策略组。
6. 旧式 `组 = select, policy-path=…` 拆成一条订阅（“组名 订阅”，冲突加编号）和 `use=` 它的组，组名和参数不变。
7. 智能配置：节点库全部内容正好是它原来用的，设为全部节点；否则把原来用的整条订阅写进节点范围。
8. 校验：每份迁移后的配置经内核检查，并对一组目标域名比较迁移前后的路由判断；不一致或检查失败的，那份从备份恢复并标“需要处理”。
9. 完成后发一条通知，列出合并、改名和需要处理的配置；节点页菜单 30 天内可“恢复到升级前”。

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
- **兼容上报**：`# sluice-import-issues:` 的键由 `subscription::issue_key` 生成，只含族名和字段名。应用上报为 `import-compat`，后台在“报告 → 导入兼容”按键汇总（`/v1/admin/import-compat`）。
- **订阅库第一版**：已删除（第 6 步）。只留 `SubscriptionLibrary.swift` 里读旧文件的 `entries(in:)`、`isReference`，给升级迁移用；内核遇到 `名称 = library` 直接报错，提示打开 Sluice 迁移。
- **模板组的说明**：`GroupDef::note`（只在载入时设置，不解析）。`prune_empty_template_groups` 发现一个原本按地区组选择的模板组（如 AI）的地区组全被去掉时，标记 `regions-unavailable`；经 `/v1/policies` 和 `sluice catalog` 的 `note` 字段到应用，`PolicyGroup.noteText` 在策略页组卡片上显示。
- **Hysteria v1**：`src/hysteria.rs`，协议版本 3，按上游 v1.3.5 `core/cs` 实现；控制流在连接存续期间保持打开，每个 UDP 会话占一条保持打开的流。xplus 混淆与 Hysteria2 的 Salamander 共用 `salamander::Salamander`（`Scheme::XPlus`）。速率在配置里以 Mbps 保存（`hysteria::parse_rate_mbps` 读 `50`、`100 Mbps`、`1 Gbps` 等）。
- **订阅里跳过的节点**：解析失败或无法构建的条目记为 `subscription::SkippedNode`（名称、原因、上报键；`kept` 为真的是照常使用的节点上去掉的一个参数），经 `SubscriptionInfo.skipped` 出现在 `/v1/subscriptions` 和 `sluice catalog`，按订阅过滤后再列出。跳过节点的上报键由 `yaml_nodes::failure_key` 或 `subscription::key_from_error`（文本行、分享链接、sing-box）生成，只含协议名或参数名。应用 `SkippedNodesRow` 显示，`ReportCenter.submitSubscriptionIssues` 自动上报键的计数（`format:subscription`），后台在“导入兼容”里与导入问题一起汇总。
- **节点选择**：`<配置>.conf.selections.json` 按组名；`<配置>.conf.selection-nodes.json` 按服务器身份（`Router::node_identity`），节点改名后仍能选回。


## 验证

### 测试命令

- 提交前跑与改动相关的测试，常用命令见 `AGENTS.md`“构建与测试”。性能对比 `python3 -I scripts/perf-check.py`（基线在 `scripts/perf-baseline.json`），长时间运行 `cargo bench --bench soak -- --minutes <分钟>`（只用 127.0.0.1；跑长的时候把 `soak` 二进制复制到临时目录单独运行，避免占住 Cargo 的构建锁）。
- 导入与节点库相关的内核测试：`cargo test --lib -- profile_import singbox subscription:: yaml_nodes rule:: config:: dns::tests mrs:: geosite ruleset::tests::templ reload::tests::a_renamed hysteria salamander tuic`；应用 `swift test --filter 'NodeLibrary|NodeScope|SubscriptionSkipped|PolicyGroupNote'`。
- 用真实内核的应用测试（`NodeLibraryCoreTests` 等）找 `SLUICE_CORE` 或 `target/release/sluice`，都没有时跳过：在 `apps/macos` 里 `SLUICE_CORE=$PWD/../../target/debug/sluice swift test --filter NodeLibrary`（内核先 `cargo build`）。
- mihomo 节点对照：`brew install mihomo`，`python3 -I scripts/ci/fetch_compat_corpus.py scripts/ci/node-compat-corpus.json <目录>`，再 `python3 -I scripts/ci/node_compat.py <目录> <工作目录> --baseline scripts/ci/node-compat-baseline.json`（退出码 1 表示有新差异，整批约 3 秒）。结果与基线的说明见 `docs/test-matrix.md`。
- 真实 GeoSite 路由抽查：`sluice smart-profile` 生成配置后用 `sluice route <配置> <主机>`。
- E2E 启动：`GITHUB_ACTIONS=true SLUICE_E2E=1 SluiceApp -SluiceE2EAPI … -SluiceE2EConfig … -SluiceE2EPane …`，偏好设置和配置目录都是独立的。

### 本机约束（用户 2026-11-25 要求）

这台机器是用户日常使用的电脑，正在运行已安装的 Sluice（Helper 运行的内核）和其他代理软件。

- 不要在本机开启系统代理或增强模式，不要启动、停止或接管内核，不要安装或更新 Helper。真实的系统代理、增强模式、TUN 和 Helper 测试只在没有其他代理软件的机器上做（见 `docs/test-matrix.md`）。
- 开发版（截图、测 CPU）可以启动，前提是不改动本机网络：启动前核对 `-SluiceE2EPane` 是 `E2ELaunch.destinations` 里的名称（例如出口守护是 `guard`，不是 `egressGuard`）。名称不对时开发版按普通实例启动，与已安装的应用共用 Helper，会停掉用户正在用的内核。
- 只看性能时，可以对用户已在运行的进程做只读采样（`sample <pid>`、`top -pid`）。
- 不为验收切断当前工作的网络；联网状态与守护提示的验收在专用测试网络按 T-79 做。

### 本机环境的坑

- 旧版 Helper 的 pf 断网保护用默认 SYN-only 有状态规则放行本地地址，回环监听器的 SYN-ACK 可能落入用户进程拒绝规则，表现为本机回环超时；`lo0` 无状态放行后恢复。不要把所有回环超时都归因于其他代理；其他 TUN 仍可能影响 DNS（198.18.x.x 也可能是 Sluice 自己的 fake IP）。
- 测试和 `swift build` 共用 `target` 目录时，不要在另一个 worktree 里用同一个 `CARGO_TARGET_DIR` 编译：会让当前目录的测试二进制变成旧代码编出来的，需要 `touch src/lib.rs` 再编。
- 截不到开发版窗口：终端没有屏幕录制权限，桌面控制只认已安装的 Sluice。要截图，需要给终端开屏幕录制权限，或在用户要求时打包。
- 本机任何程序进入命名沙盒都被 SIGKILL，脚本子进程的沙盒只能在别的机器上确认。
- zsh 里不要用 `path` 作变量名，它会覆盖 PATH。
- 系统自带的 Python 3.9 读不了含很长中文行的脚本源码（报 `Non-UTF-8 code`）：改文档时把中文正文放在单独的数据文件里读入，或用 `python3 -X utf8` 跑只含短行的脚本。
- `target/` 会涨得很大（debug 缓存曾到 175 GB）。清理前确认没有构建或测试在跑（包括其他会话）。

### 代码审查（codex，本机脚本）

- **2026-11-27：本机已没有 codex CLI**（`~/.codex/plugins/` 下只剩插件缓存，脚本里的路径失效），`diff.sh` 会对每片立即失败。要继续用这套脚本，先装回 codex CLI 并改 `diff.sh` 里的路径；`last-reviewed` 仍是 `3ab1c6b`（2026-11-21），之后的改动只做过下面开发记录里写明范围的人工审查。
- `.codex-brief/` 被 `.gitignore` 忽略，只存在于本机。`review/shards.txt` 把源码分成 28 片，`BRIEF.md` 是给 codex 的统一说明（只找问题，每条写明文件、行、失败场景和修法）；`run.sh <分片> [强度]` 跑一片，`resume.sh` 跑所有缺报告的片（`JOBS` 控制并发，额度用完时每 20 分钟重试）。codex CLI 在 `~/.codex/plugins/.plugin-appserver/codex-cli/bin/codex`，不在 PATH 里。
- 以后只审改动：`review/diff.sh [基准提交]` 列出基准以来改过的源文件并按约 4 千行分片为 `D<n>`，基准默认取 `review/last-reviewed`；一轮发现处理完后 `git rev-parse HEAD > .codex-brief/review/last-reviewed`。界面、展示、CI 脚本、网站、打包类用 `medium`，内核、服务端、Helper、Tunnel、菜单 IPC 用 `high`。第一轮全量约 500 万 token。
- 每条发现都要读代码核实后再改；改完跑相关测试，并和会话开始前的提交对比失败清单。未修的发现以 `review/deferred.md` 为准，目前只剩需要真机或真实服务端验证的条目。

## 规划

### 进行中与待做（按优先级）

**I. 全面优化**（2026-11-27 定，按顺序做；标“需用户决定”的先问）

已完成（`7f1d9a3`，已合并进 `dialog-margins-terminology`）：内核锁改用 `parking_lot` 并用 `clippy.toml` 禁止 std 锁；release 配置开 thin LTO（aes 吞吐 +43%，体积 −30%）；批量测速结果合并后一次写入。详见开发记录 2026-11-27“全面优化第一批”。

未完成：
1. ✅ **合并与收尾**（2026-11-27）：分支已合并，`perf-check.py --save` 重记基线（负载约 8，aes-128-gcm 1205→1740 Mbps，直连 5742→6213 Mbps，规则判断、载入、chacha20、每连接内存持平），worktree 与分支 `perf/kernel-locks` 已删除。
2. ✅ **依赖审计**（2026-11-27）：内核与服务端各有 `deny.toml`，CI 的 `build`、`server` 两个任务都跑 `cargo deny check`；安全公告清零，`serde_yaml` 换成 `serde_norway`。见开发记录。
3. **恢复代码审查**（2026-11-27 部分完成）：高风险部分（Helper、Tunnel、菜单 IPC、内核路由与守护、服务端；`3ab1c6b..53b7b8d` 中 27 个文件、约 3750 行新增）已审，5 条发现全部修复，见开发记录。其余约 2.7 万行（其余内核、界面、脚本与网站）未审，下次按同样方法分块继续，基准从 `53b7b8d` 之后的改动另算。
4. **恢复 CI**（2026-11-27 部分完成，余下被 GitHub 账单挡住）：工作流已改好（依赖审计；`swift test` 用 `SLUICE_CORE` 指向刚编译的 release 内核，7 组真实内核测试不再可能被跳过），`docs/release.md` 0.2 写明发布前必须 CI 全绿、Actions 不可用时在本机跑同样的检查。**未启用**：GitHub 返回“recent account payments have failed or your spending limit needs to be increased”，11 月 7 日以来所有任务（含每周的节点对照）都在 3 秒内未启动即失败。需用户在 GitHub 的 Billing & plans 处理后运行 `gh workflow enable CI`，再推送一次确认全绿。
5. ✅ **性能基线测试**（2026-11-27）：`AppTimingBudgetTests` 给请求合并、请求筛选、策略组更新、测速结果应用测中位耗时并设上限（输出 `AUDIT_TIMING`）。顺带把请求筛选从 52 ms 降到 12 ms（5000 行）。
6. ✅ **Core 改为 `@Observable`**（2026-11-27）：见开发记录。拆分不再做：拆分的目的是让各部分只通知自己的观察者，`@Observable` 已按属性做到；只为文件组织而拆会改动上百处调用，没有收益。
7. ✅ **主循环与请求合并**（2026-11-27）：内核发 `policies` 事件，事件流连着时主循环每 5 秒一轮；最近请求按 ID 原地合并。见开发记录。
8. **可靠性**（2026-11-27）：
   - ✅ 按日志文字推断状态的代码：`Core.parse` 里的已在问题上报重构时删除；本次删去没有调用方的 `ListenConflict.port(in:)`/`message(for:)`，Helper 的“没有可用的代理监听端口”改用共享常量 `HelperReply.noProxyPort`；
   - 进行中：24 小时长跑 2026-11-27 09:07 开始，结果在 `~/Library/Logs/Sluice/soak/soak-20261127.log`（二进制复制在同目录，`nice` 运行）；跑完后看末尾的泄漏判断并记入开发记录，72 小时的那次另找机器空闲时跑；
   - ✅ 模糊测试：`fuzz/` 六个目标、`scripts/fuzz.sh`；首轮各 5 分钟共约 640 万次，没有崩溃，发现并修复配置解析的无上限正则缓存；
   - ✅ 属性测试：规则索引、fake IP 表、守护复核；守护复核找到并修复一处与路由判断不一致；
   - ✅ 崩溃收集：早已实现（`ReportCenter`，启动时查找应用与内核的崩溃报告，经用户同意或“自动发送”上传，服务端 `/v1/reports`），此前规划没更新。
9. **安全**：
   - ✅ `unsafe` 审计完成（见开发记录），修了两处；
   - 内核降权第 4、5 步，Developer ID 签名与公证：需专用测试机和开发者账号，本机做不了。
10. **界面与产品**（2026-11-27）：
    - ✅ 只有图标的按钮：核查后都已有无障碍名称（`actionHelp` 本身会设标签，此前“55 处标签”的统计没算它）；加了检查 `scripts/ci/icon_buttons.py` 防止回退；
    - ✅ 截图测试与基准图比较：`SnapshotBaseline`，见开发记录与 `test-matrix.md`；
    - 需用户决定（涉及界面结构与产品取舍，按约定改界面前先征得同意，本轮未动）：窗口结构（规则集、DNS、MITM 是否回到主窗口）、新手首次引导、账号切换和 Token 用量是否拆成可选扩展、出口守护的使用率统计（要上传使用数据）；
    - 支付回调：需要支付服务商账号，本机做不了。

核实后不列入：服务端数据库（已开 WAL，锁毒化已处理）。

**H. 2026-11-26 改动的收尾**（模板与 2.0.5 已发布，专用机验收继续待做）：
1. **发布模板与 GeoSite（已完成）**：模板 `2026112501`（最低应用 2.0.3）、签名 GeoSite 与全部签名已全量上线，公网六文件校验值及缓存策略核对通过，详见本次发布记录与 `deploy/UPGRADE-GUIDE.zh.md`。旧版继续用内置模板。
2. **macOS 真机验收（待做，应用已发布至 2.0.5）**：三架构安装包、官网与更新源已上线。仍需在没有其他代理软件的 Mac 上验收 T-83（模板版本与来源、改名迁移、路由、GeoSite）、T-84（登录前断网保护、注入拦截、调用方校验与辅助程序更新、Sparkle 更新）和 T-85（Gemini 桌面应用经系统代理连接 fake IP、虚拟地址表跨内核重启保留）；两种辅助程序安装方式都走一遍更新流程。本机继续遵守不安装、不接管网络的约定。

3. **配置包与本地订阅副本（已完成 2026-11-27）**：配置包带上节点库订阅读取的本地文件，恢复时放进配置文件夹的 `subscription-files` 并改写节点库地址，见开发记录。
4. **诊断包补应用日志（已完成 2026-11-27）**：`logs/app-report.txt`（事件与日志尾部，经内核脱敏），Helper 内核日志改为按大小轮换，见开发记录。
5. **模板特例**：TikTok 拒绝香港地址却留在“流媒体”（默认出口常是香港）；同类“拒绝某些地区”的服务要统一想办法（例如按服务声明要避开的地区，由模板生成对应的组或默认选项），用户 2026-11-26 决定以后再定。
6. **模板改名的边角（已完成 2026-11-27）**：内核报告 `renamed_overrides`，应用把本地版本连同引用改成新组名，见开发记录。
7. **断网保护的覆盖范围**：pf 的 `user` 条件只对 TCP/UDP 生效，root 与系统账户进程、ICMP 不在范围。根本办法是内核以独立账户运行（G 的内核降权第 4、5 步），之后断网保护可以按账户放行 Sluice、拦住其他一切。
8. **Developer ID**：ad-hoc 下仍可被“改写 Sluice.app 本体”的程序冒充；只有 Developer ID 签名能根除（D 中已列）。

**G. 工程质量**（2026-11-25 定）：1.1 能力状态、1.2 性能基线、2.2 拆分巨型文件、2.3 主流程 E2E、3 安全核实、4 专业用户功能已完成。剩下：
1. **内核降权第 4、5 步**（设计见“关键设计 → 内核降权”）：Helper 改为启动 netops（root）+ run（降为配置所属用户），`capability` 的 `privileges` 报 `user`，断网保护的 `TunnelOwner` 同时认 netops 和 run；然后按测试矩阵 S 系列真机验证增强模式、换网、休眠、网关模式、断网保护和内核崩溃恢复。Helper 协议号要升；旧 Helper 搭配新内核时回退为 root 运行。
2. **长时间运行**：工具已完成，只跑过 3 分钟；2026-11-25 的 4 小时长跑没有留下结论。还要跑 24–72 小时，记录内存、文件描述符和任务数。
3. **商业闭环**（暂缓，用户 2026-11-25 决定）：支付回调，取代管理员在后台手动确认付款。

**D. 真实环境与发布**（真机验收、重启 CI、签名公证由用户决定暂缓；真机验证与本地检查分开记录，不自动重新打包）：
2.0.5 的打包发布与网关公网验收已完成；以下真实环境项目继续待做。
- 真机验收：“当前状态”里列出的各项，加上测试矩阵 S-01–S-05（NE/Helper、通知、睡眠和远程更新）。安装新版 Helper 后复核回环规则、Gemini 登录、DeepSeek Harness 启动和换网恢复；邮件守护“异常/无数据”的原因还没确认。
- 重新启用 `CI`，跑完整测试与 interop。目前只和按文档或上游源码写的内存服务端测过、还没和真实服务端互通的有：Hysteria v1（官方 v1.3.5）与 Brutal 的实际吞吐（没有按速率发送的节拍器，突发比官方客户端大）、juicity、mieru（UDP 包在会话里的格式只按文档写）、sing-mux（sing-box、mihomo 服务端）、VMess HTTP 头伪装（Xray）。`node-compat.yml` 也还没在 GitHub 上实际跑过。
- 网关模式：IP 转发、53 端口、其他设备的流量进入隧道，以及 ipstack 是否接受非本机来源的包。
- 模板灰度（`# sluice-template-rollout:`）、出口地区每周复查（默认关闭）、网站模板下载和“确认出口地区”还没在真实环境用过；模块没有用真实的公开模块测试过。
- Developer ID 签名与公证（方法见 `docs/release.md`）。

**F. 节点兼容**（2026-11-27 定：保留自有内核，只导入节点，以 mihomo 为参照；规则见“关键设计 → 兼容策略”）：
1. 分享链接订阅加入每周与 mihomo 的逐节点对照（mihomo 能把链接列表当 provider 载入；需要链接语料，按 V2Board、Xboard、SSPanel 的常见写法自备）。
2. 按后台“导入兼容”的上报数量逐个实现“暂不支持”的协议和参数，每项与真实服务端互通验证。
3. 常用公开规则集一键添加并选择走向（替代完整配置导入的真实需求）。
4. 可选：外部代理程序（用户自己接的程序作为本机节点，兼容由用户负责）。

**E. 已知的小问题**（不阻塞，排在相关工作里顺手做）：
- 2026-11-27 已处理：规则集命中次数跨重载保留、预览不计；只勾部分节点的订阅出现新节点时提示；`include-all` 顺序与 mihomo 一致（`use-by-name=`）；“规则”页列表可拖动排序。
- 很多界面改动没有截图确认（开发记录里逐条写了），截图条件见“本机环境的坑”。

### 已定不做

- 对照 Surge（2026-11-25 定）：`generic` 脚本、WebView 引擎、媒体通知、Panel、`USER-AGENT`/`DEVICE-NAME` 规则、`#!include`、iCloud 同步、Ponte/远程管理、DHCP 服务、只为数量的协议变体。
- 协议：mieru 的 UDP 传输、sing-mux 的 yamux 与 `brutal-opts`、SSR `auth_chain_c` 及更新的协议、tailscale、openvpn。

### 已完成的规划

- **A. 节点库与配置改造**（2026-11-20–21，8 步）：内核节点库、导入只取节点、应用数据层与界面、升级迁移、删除过时代码、节点级 mihomo 对照、文档。设计见“关键设计 → 节点库与配置”。
- **B. 节点协议**（2026-11-21）：sing-mux、juicity、Hysteria 的 Brutal 拥塞控制、mieru（TCP）。
- **C. 自定义配置的专业能力**（2026-11-21）：模块、脚本、局域网网关、规则集管理、策略编辑器（拖动排序、引用关系、从请求打开规则）。
- **审查**（2026-11-21–25）：28 个分片的发现已核实处理，不需真机的遗留项已于 2026-11-25 修复。
- **F. 对照 Surge 的取舍**（2026-11-25）：系统代理例外、拒绝空响应、节点网卡与禁用 QUIC、模块逐行忽略、链接控制、DoH3、局域网设备、脚本子进程。
- **G. 工程质量的 1.1、1.2、2.2、2.3、3、4**（2026-11-25）：能力状态、性能基线与两处提速、拆分 router 与 Core、主流程测试、控制 API 全部要令牌与 CA 写入加固、配置历史与配置包、路由追踪、节点质量历史、局域网设备分流。

## 开发记录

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

- **范围**：用户要求发布 GitHub 最新主线 `8821cd4`，发布提交与网关源码快照为 `891e8c3`，包含配置包携带本地订阅、诊断包应用日志、Helper 日志轮换、模板本地版本改名迁移、规则与节点体验修正、脚本 worker 描述符隔离，以及 IP 与位置卡片等界面调整。版本同步到 2.0.5，三架构共用构建号 `20261127055128`（UTC）。
- **部署前检查与备份**：服务器没有构建任务，未发现新增失败构建或传输残留；保留现用 release 缓存、当前/回滚版本、数据库、备份、下载包和独立扩展。根盘可用约 22 GB、数据盘约 17 GB，两个服务正常。回滚备份 `/root/sluice-upgrade-backups/release-2.0.5.ljjt5gt0` 含 schema 13 的 SQLite 在线一致性快照（完整性通过）、原官网、更新源、模板与 GeoSite、服务二进制。
- **验证**：内核 `cargo test --locked --lib` 731 项通过/1 忽略，全目标 Clippy 通过；Swift 选定测试 777 项/11 跳过/零失败，排除 `MainFlowTests`、`TakeoverLifecycleTests`、`GlobalNodeTestTests`、`AppBatchRegressionTests`、`NodeLibraryCoreTests`、`NodeLibraryMigrationCoreTests`、`ProxyChainTests`。网站 10 项、更新源 2 项与模板生成一致性检查通过。按本机约定不安装应用、不更新 Helper、不启动代理内核或接管网络；T-83/T-84/T-85 继续待专用机验收。

- **打包与签名**：三份 DMG 镜像、版本与构建号、架构、授权/更新公钥、代码签名、hardened runtime 和 Helper RunAtLoad 均核验通过。三个包、两份模板与 GeoSite 的 Ed25519 签名用发布公钥独立验证通过。模板继续为 `2026112501`、最低应用 2.0.3，沿用已验证的 GeoSite；用新内核检查两套模板共 67 个主机路由通过，官网生成后网站 10 项与更新源 2 项测试再次通过。

- **网关部署**：源码归档、发布脚本及全部发布文件 SHA-256 在服务器核对通过，按安装包、GeoSite 与签名、模板与签名、官网、更新源的顺序上线。`server/` 与旧版逐项对比一致，服务二进制校验和及两个服务 PID/启动时间未变；独立扩展全部文件校验和未变。健康、守护预设 ETag/304、未授权请求 401、错误报告 400、授权公钥与 schema 13 检查通过；部署后根盘可用约 22 GB、数据盘约 17 GB。
- **公网验收**：官网、三个更新源、校验清单及模板/GeoSite 六个文件与本地一致，更新源和配套数据返回 `Cache-Control: no-cache`。六文件校验值与升级指南表格一致。三种 DMG 均 HTTP 200，大小依次为 27,136,089 / 28,912,957 / 51,872,655 字节；从网关以外完整下载 Apple 芯片包用时 14.34 秒，SHA-256 `8e725b557de6f26741d8248ba92c74eae69f977033776734580d866b64eb5901`。本机未安装应用、未更新 Helper、未接管网络；T-83/T-84/T-85、CI 恢复和签名公证继续待做。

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

- **范围**：用户要求发布 GitHub 最新主线 `01d9a5c`，发布提交与网关源码快照 `d9cd868`，包含 PR #33 的界面调整与 PR #34 的 fake IP 统一还原修复；同步应用、内核、README 与发布文档版本为 2.0.4。三架构构建号 `20261127043109`（UTC）。
- **部署前检查与备份**：服务器无构建任务、无新增失败构建/传输残留；保留现用服务 release 缓存、当前/回滚版本、下载包、数据库、备份与独立扩展。根盘可用约 22 GB、数据盘约 18 GB，两个服务正常。回滚备份 `/root/sluice-upgrade-backups/release-2.0.4.4toonn_h` 包含 SQLite 在线一致性快照（schema 13、完整性通过）、原官网、更新源、模板与 GeoSite、服务二进制。
- **验证**：内核 `cargo test --locked --lib` 728 项通过/1 忽略，全目标 Clippy 通过；网站 10 项与更新源 2 项通过，模板生成一致性检查通过；选定 Swift 测试 768 项/11 跳过/零失败，排除 `MainFlowTests`、`TakeoverLifecycleTests`、`GlobalNodeTestTests`、`AppBatchRegressionTests`、`NodeLibraryCoreTests`、`NodeLibraryMigrationCoreTests`、`ProxyChainTests`。不启动代理内核、不接管网络、不安装应用、不操作真实 Helper；T-83/T-84/T-85 继续待专用机验收。

- **打包与签名**：三份 DMG 镜像完整性、应用与菜单栏版本/构建号、全部可执行文件架构、公钥与代码签名、App/Helper/核心/菜单栏的 hardened runtime、Helper RunAtLoad 均核验通过。三个安装包、两份模板及 GeoSite 的 Ed25519 签名使用发布公钥独立验证通过。模板沿用 `2026112501`、最低应用 2.0.3；用已发布的 GeoSite 重新核对两套模板的 67 个主机路由通过。官网更新后网站 10 项与更新源 2 项测试再次通过。

- **网关部署**：源码归档与全部发布文件 SHA-256 在服务器核对通过；按安装包、GeoSite 与签名、模板与签名、官网、更新源顺序上线。`server/` 与旧版逐项对比一致，两个服务 PID/启动时间与安装二进制校验和保持不变；独立扩展全部文件校验和未变。健康、守护预设与 ETag/304、未授权请求 401、错误报告 400、授权公钥与 schema 13 检查通过。部署后根盘可用约 22 GB、数据盘约 17 GB。
- **公网验收**：官网、三个更新源、校验清单、两份模板及 GeoSite 和其签名均与本地产物一致；更新源与配套数据返回 `Cache-Control: no-cache`。模板/GeoSite 六文件校验值与升级指南表格一致。三种 DMG HTTP 200，大小依次为 27,001,674 / 28,805,480 / 51,601,669 字节；从网关以外完整下载 Apple 芯片包用时 30.4 秒，SHA-256 `d64a79f274b8720d92228ee203e8ac682284e67b1131035f2a033fa5e1ed050a`。本机未安装应用、未更新 Helper、未接管网络；T-83/T-84/T-85、CI 恢复与签名公证继续待做。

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

- **范围**：用户要求发布 GitHub 最新主线 `1527f99`；官网发布提交和网关源码快照为 `c4b2d52`。复用同构建号 `20261126131752` 的三架构 DMG，SHA-256 与已有打包记录一致；更新官网、三个签名更新源，以及模板 `2026112501`（最低应用 2.0.3）和签名 GeoSite，旧版继续用内置模板。
- **清理与备份**：部署前确认服务器无构建任务，清理约 2.9 GB 过期服务端 debug 测试缓存；清理后根盘可用约 22 GB、数据盘约 18 GB，服务正常。当前/回滚版本、下载包、数据库、备份、服务 release 缓存与独立扩展均保留。回滚备份 `/root/sluice-upgrade-backups/release-2.0.3.enpcazaj` 包含 SQLite 在线一致性快照（schema 13、完整性通过）、原官网、更新源、模板及服务二进制。
- **验证**：内核 `cargo test --locked --lib` 715 通过/1 忽略；全目标 Clippy 通过；Swift 759 项/11 跳过/零失败，排除 `MainFlowTests`、`TakeoverLifecycleTests`、`GlobalNodeTestTests`、`AppBatchRegressionTests`、`NodeLibraryCoreTests`、`NodeLibraryMigrationCoreTests`、`ProxyChainTests`。网站 10 项与更新源 2 项通过，模板生成一致性与两套模板 67 个主机路由检查通过。三份包的版本、构建号、架构、公钥、代码签名、hardened runtime 和 Helper RunAtLoad 已核验；三个 DMG、两份模板及 GeoSite 的 Ed25519 签名用发布公钥独立验证通过。本机没有启动代理内核、安装应用、操作 Helper 或网络接管；T-83/T-84 仍待专用机验收。

- **部署**：上传连接中断后经断点续传完成，源码归档与全部发布文件在服务器核对 SHA-256 通过；按安装包、GeoSite 与签名、模板与签名、官网、更新源的顺序上线。`server/` 与上版逐项对比一致，二进制校验和、两个服务 PID 与启动时间未变；独立扩展全部文件校验和保持一致。健康、预设 ETag/304、未授权请求 401、错误报告 400 与 schema 13 检查通过。
- **公网验收**：官网、三个更新源、校验清单及六个模板/GeoSite 文件与本地产物一致；更新源和配套数据均返回 `Cache-Control: no-cache`。六文件校验值与升级指南表格全部一致；GeoSite 4,357,159 字节，SHA-256 `ae35a23f40a8e0486f0ed1723780ba6805a9f917a51ff30441eb2c41f688244c`，模板版本 `2026112501`、最低应用 2.0.3，改名映射为 Telegram/社交媒体 → 社交。三种 DMG HTTP 200，大小依次为 26,936,277 / 28,772,745 / 51,529,281 字节。网关以外完整下载 Apple 芯片包用时 14.39 秒，SHA-256 `3153a793f938a8a4f20da5f0ba994b37dd9edbef539eefc0947a7e6e97b7b5ca`。T-83/T-84 专用机验收、CI 恢复与签名公证仍待执行。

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

### 2026-11-25 发布 2.0.2

- **范围**：基于 GitHub `main` 的 `8b74eac`，发布提交 `781176a`；同步应用、内核、官网与文档版本到 2.0.2，三架构构建号 `20261125144044`。三份 DMG 的包内版本、架构、授权/更新公钥、代码签名和镜像完整性均通过；三个更新源及两份智能模板的 Ed25519 签名用发布公钥独立验证通过。
- **清理与备份**：部署前确认服务器无构建任务，删除不再用于服务构建的旧内核缓存约 2.6 GB；部署后根盘可用约 22 GB、数据盘约 15 GB。当前与回滚版本、下载包、数据库、备份和独立扩展均保留。回滚备份 `/root/sluice-upgrade-backups/release-2.0.2.ngszi5oi` 含 SQLite 在线一致性备份（schema 13、完整性检查通过）、原官网、模板、更新源和二进制。
- **本地验证**：内核 705 项通过/1 忽略、Clippy 全目标、Swift 选定测试 755 项/11 跳过/零失败、网站 10 项与更新源 2 项通过；避开启动真实内核的应用测试，排除清单见“当前状态”。没有接管本机网络、安装应用或更新 Helper。
- **部署**：源码快照与官网已上线，上传后所有文件 SHA-256 一致；按安装包、模板、官网、更新源的顺序发布。与旧发布逐项对比确认 `server/` 不变，沿用服务二进制；两个服务 PID 与启动时间未变。独立扩展全部文件校验和保持一致。健康、授权拒绝、守护预设与 ETag/304 检查通过。
- **公网验证**：官网文件、三个更新源、校验清单与两份模板及签名均与本地产物一致，更新源和模板返回 `Cache-Control: no-cache`。三包 HTTP 200，大小依次为 26,851,413 / 28,656,423 / 51,330,950 字节；从网关以外完整下载 Apple 芯片包用时 16.84 秒，SHA-256 为 `0b77030257c77b8bfecc71ecd0dc1d5b19c4c2fc666f55b8813709b1b98161db`。真机验收、CI 恢复与签名公证仍按用户决定暂缓。

### 2026-11-25 设置窗口仍不能调整大小

- **原因**：11-24 给 `Settings` 场景加的 `.windowResizability(.contentMinSize)` 和视图的最小/最大尺寸不起作用：SwiftUI 的 `Settings` 场景创建的窗口样式里没有 `.resizable`，窗口边缘根本拖不动。
- **修复**：`SettingsWindow` 加上与表单共用的 `SheetResizeObserver`（最小 860×600），在窗口上补 `.resizable` 并取消最大尺寸。
- **验证**：`swift build`；`ResizableSheetTests` 新增 `testSettingsWindowMakesItsWindowResizable`（无 `.resizable` 的窗口装入设置视图后变为可调整）通过。没有在开发版里实际拖动（E2E 启动要附着运行中的内核）。未提交、未打包。

### 2026-11-25 系统代理被 EasyGPT 改走后未能改回

- **现象**：通知“系统代理被 easygpt-l 改走，未能改回”（09:06:24 美东）；15 分钟后 `scutil --proxy` 仍是 Sluice 的 HTTP/SOCKS 加 EasyGPT 的 PAC（`http://127.0.0.1:25601/easygpt-locale/….pac`），读 PAC 的应用经 EasyGPT 联网。
- **原因**：`/Applications/EasyGPT.app/Contents/MacOS/easygpt-locale-helper` 09:06:20 启动，用 `networksetup -setautoproxyurl/-setautoproxystate` 逐个网络服务写 PAC。Sluice 收到第一次变化就去改回，2 秒确认期间 EasyGPT 还在写后面的服务，确认失败；`systemProxySettingsChanged` 在改回进行中会丢掉新的变化，失败后也不重试，EasyGPT 写完后再没有变化可触发，PAC 就一直留着。名称“easygpt-l”是 `lsof` 把 COMMAND 截到 9 个字符。
- **修复**（`TakeoverKeeper.swift`）：`ProxyReclaimPacer.keepTrying` 失败后按 1、2、4、8、15、30 秒重试，连续 8 次失败才停下等下一次变化；进行中到来的变化记在 `Core.proxyReclaimAgain`，结束后再查一次。第一次失败只写日志，重试也失败才发“未能改回”的紧急通知。监听端口的占用者经 `proc_pidpath` 按应用名称显示（`ProxyIntruder.name(owner:path:)`，显示“EasyGPT”）。
- **验证**：`TakeoverKeeperTests` 新增 3 项（命名、失败重试与上报时机、进行中的变化），与 `TakeoverLifecycleTests` 共 12 项通过；`swift build` 通过。未在本机实际与 EasyGPT 争抢验证（按约定不改本机系统代理）。已安装的 Sluice 不含此修复；这台 Mac 上 EasyGPT 的 PAC 目前仍开着。未提交。

### 2026-11-25 清理无用代码与文件，更新文档，整理开发文档

- **范围**：用户要求审查整个项目文件夹、删除无用文件和代码、更新全部文档、整理开发文档。逐个检索 Swift、Rust、脚本、CI 与文档后确认无用才删；系统和 Sparkle 按名称回调的委托方法、测试用的注入点、设计规范里列出的部件不算无用。
- **删除**：`PolicyGraph.swift` 与 `PolicyGraphTests.swift`（引用关系早已改为 `PolicyFlow` 窗口，`PolicyGraphSheet` 没有入口）；`Core.deleteProxyChain` 与 `ProxyChainChanges.removing`（链路已移入节点库，配置自带的 `relay` 组在策略组编辑器里删除）；`Guard::invalidate`、`EgressGuardPresentation.latestBlock`（没有调用）；英文文案里中文原文已不在任何源码（含内核、网站、服务端）中的 103 条，以及 `ConfigurationPagesLocalizationTests` 里对应的 5 个已不存在的界面文案。被跟踪的脚本、示例和夹具都有引用（`e2e_editor.sh`、`e2e_screens.sh` 由 `e2e.sh` 按名称调用；`tests/fixtures/scripts/` 是测试矩阵列出的样例），保留。
- **文档**：`README.md` 的应用页面列表按现在的侧栏重写（概览、代理、扩展三组，配置页、高级配置窗口、面板、设置窗口），出口守护不再写在“扩展”下；链路改为写在节点库；补上 juicity、mieru、sing-mux 与 Brutal。`AGENTS.md` 的请求详情改为 `DashboardDetailPanel`、界面风格按外观决定（没有“极光”选项）。`docs/test-matrix.md` 修正已改名或移动的符号（`EgressGuardView.addMenu`、`EgressGuardEditor.exitsSection`、`ExitFinder`、`ScriptExecutionDetails`、`Core.changeTakeover` 在 `Core+Profiles.swift`），去掉已删除的托管配置测试。`docs/design-language.md` 的 “Styles” 标题改为 Clear and Dark。
- **开发文档**：“当前状态”按发布、`main`、分支、开发包、测试、需真机确认重写，去掉已过时的条目；“验证”分为测试命令、本机约束、环境的坑和 codex 审查；“规划”只列待做（G 剩余、D、E），已完成的 A、B、C、F 和 G 部分各收成一行，旧记录里仍未解决的问题（协议互通、网关模式、规则集命中计数等）并入 D 和 E；“关键设计”去掉“改造目标/第 N 步”的说法，脚本一节改为子进程执行。2026-11-24 之前的开发记录收成每条一行，全文在 `git show ff03f7e:docs/development.md`。
- **没有动的**：`dist/`（历史安装包和归档，属于发布物）、`.codex-brief/`（本机审查脚本和报告）、`target/`（175 GB 的 debug 缓存；同时有另一个会话在跑 `cargo test`，按约定不在构建运行时清理）、另一个会话未提交的 `src/util.rs` 改动。
- **验证**：`swift build`；`swift test` 全量 784 项、12 项按条件跳过、0 失败；`cargo clippy --all-targets -- -D warnings` 通过；`cargo test --lib guard` 61 项通过；`plutil -lint` 英文文案通过。未提交。

### 2026-11-25 按本机日志修复：无可用 IPv6 时直连立即失败

- **日志**（`/Library/Logs/Sluice/core.log`，11:17–14:10 UTC，约 1.6 万行，1012 条 WARN）：最多的是直连 IPv6 地址超时，约 1800 次（含节流合并的 1222 次），几乎都来自微信（`2409:8c20:…`，GEOSITE cn → DIRECT），每次等满 10 秒。原因：本机 en0 只有链路本地 IPv6，但路由器通告了 IPv6 默认路由，增强模式照常接管 IPv6；内核把套接字绑在 en0 上连全局 IPv6，SYN 只能从链路本地地址发出，永远没有应答。
- **修复**：`util::bind_egress` 对绑定到网卡的套接字，目标是全局或唯一本地 IPv6、而该网卡只有链路本地 IPv6 时立即返回 `NetworkUnreachable`（`util::ipv6_unroutable`，网卡地址经 `getifaddrs` 读取、缓存 2 秒，读不到时按可用处理）；TCP 和 UDP（含 QUIC、DNS 上游）都经这里。双栈目标先去掉不可用的 IPv6，IPv4 不再排在其后等 200 ms。测试：`util::tests::only_global_and_unique_local_ipv6_need_a_routable_source`、`ipv6_without_a_routable_source_fails_at_once`（绑 lo0）。
- **其余日志条目判断为预期行为，未改**：`测试` 订阅里部分节点健康检查超时（节点本身）；严格守护拒绝 Surge 的 223.5.5.5:443 和 mDNSResponder 的 one.one.one.one DoH/DoT；`block-webrtc-leak` 拒绝 STUN；`dot.invalid:853` 来自本机跑的内核测试二进制；没有进程名的 `223.5.5.5:853`/`120.53.53.53:853` 是 Sluice 自己的 DoT 上游。
- **验证**：内核全量 705 通过、1 忽略，clippy 通过。未在真机增强模式下验证（按约定不碰本机网络），需在新内核运行后看日志里微信 IPv6 是否改为立即失败、不再有 10 秒超时。未提交。

### 2026-11-25 打包 Apple 芯片 DMG（`ff03f7e`）

- **范围**：用户要求打包 Apple 芯片版本。基于 `main` 的 `ff03f7e`（含 MITM 可见 API 排除项、Plan G、内核降权第 1–3 步），`BUILD_ARCH=arm64 scripts/build-dmg.sh`；未提升版本号、未发布、未安装，Intel 与通用包未重建。上一个开发包（`0cf6988`，构建号 `20261125075918`）归档为 `dist/archive/Sluice-2.0.1-apple-silicon-20261125075918-0cf6988.dmg`。
- **产物**：`dist/Sluice-2.0.1-apple-silicon.dmg`，版本 2.0.1，构建号 `20261125140346`，26,855,413 字节，SHA-256 `f78c1f08…c232e`（同目录 `.dmg.sha256`）。
- **核对**：`hdiutil verify` 通过；只读挂载后应用深度严格签名通过（ad-hoc），主程序、Helper、内核均为 arm64，主程序与 `dist/Sluice.app` 一致，含常见 API 排除项代码；镜像内有 Sluice.app、Applications 链接和扩展文件夹。未在真机安装验证。

### 2026-11-25 内核降权第 1–3 步、AccountUsageRefresh 测试隔离、4 小时长跑

- **内核降权**：新增 `src/privileged.rs`，实现“关键设计 → 内核降权”的第 1–3 步：改动系统的命令经 `privileged::exec`，`sluice netops --fd <n>` 按白名单执行，`sluice run --privileged-fd <n>` 连接它；utun 和 53 端口经 `SCM_RIGHTS` 交给内核。默认（root 或未连接）行为不变。测试：分类、白名单（含 `sysnet` 实际发出的全部改动命令形状和 8 种应拒绝的形状）、经 socket pair 的完整往返（先建隧道才允许指向它的路由、一核一隧道、描述符是同一个、只给 53 端口、被拒的命令不执行）。真实二进制只验证了拒绝路径；root 下端到端和 Helper 改为启动 netops+run（第 4 步）未做。`capability` 的 `privileges` 在连接 netops 时注明。
- **AccountUsageRefreshTests**：实现无误，测试按本机真实 `Application Support` 解析文件夹，本机当前是已保存账号在用，所以原有登录解析成 `Default`。加可注入的 `claudeDirectory`，测试用临时目录的 `ClaudeDataLayout`；9 项全过。
- **长跑**：4 小时（`soak` 二进制复制到临时目录单独运行，避免占住 Cargo 的构建锁）进行中，结论待补。
- **验证**：内核 703 通过、1 忽略，Clippy 通过；`AccountUsageRefreshTests` 9 项通过。未提交。

### 2026-11-25 规划 G 第 3、4 部分：控制 API 全部要令牌、CA 写入加固、链接降低保护必问；配置历史、配置包、路由追踪、节点质量历史、局域网设备分流

- **范围**：用户要求做规划 G 的第 3、4 部分。与做第 1、2 部分（能力上报、性能基线、拆分 `Core.swift`/`router.rs`、E2E）的会话同时在一个工作区，各自只改并提交自己的文件；本条只记第 3、4 部分。
- **控制 API**：核实结果：写操作原本就要令牌，`Host` 只认本机、带 `Origin` 的请求一律拒绝（网页和 DNS 重绑定读不到），但最近请求、DNS 缓存、事件流等读取不要令牌，本机其他进程和其他用户能读到浏览记录。现在除 `GET`/`HEAD /v1/status` 外全部要令牌；未带令牌的 `/v1/status` 只有 `pid`、`ready`，`HEAD /v1/status` 回 200 作本机测速目标。应用的事件流此前不带令牌，已补（401 时换新令牌重试一次）。订阅地址按有无令牌截断的逻辑随之删除。同步了 `local-check/check.py`（原来用 `HEAD /v1/mode` 测速并期望 404 成功，按“只认 2xx”的规则早已不成立，改为 `/v1/status` 期望 200，并检查未带令牌读取得 401）、`tun-check.sh`、`ci/e2e.sh`、`ci/e2e_api.py`。
- **MITM CA**：核实结果：每次安装单独生成、P-256、只能签一层、诊断包会脱敏 `ca-p12`/口令，这些没问题。加固：`mitm::write_ca` 先写 `O_CREAT|O_EXCL|O_NOFOLLOW` 的临时文件（私钥 0600）并 fsync，私钥先、证书后改名到位；`--force` 不再沿用旧私钥文件的宽松权限，两个位置上的符号链接被替换而不是写穿。`key_exposure` 在载入时发现私钥对组或他人可读就告警，并把能力状态 `mitm` 记为 `error`（不替用户改文件）。
- **链接**：`URLCommand.lowersProtection`（关闭或切换关闭系统代理、增强模式，切到直连）即使允许链接控制也每次询问，询问框不给“始终允许”。
- **配置历史**：`ProfileHistory.swift`，每次保存前把被替换的版本存到 `.history/<配置文件名>/`（0600，目录 0700，每份 50 个，和上一个相同不重复存）；“配置”页“历史版本”窗口显示与当前的差异（首尾相同行直接对齐，中间用 LCS，超过预算整块显示）和带检查的恢复。
- **配置包**：`ProfileBundle.swift`，导出全部配置、节点库和节点选择为 zip（0600，不含 CA、历史、日志、账号数据）；恢复是替换整套而不是合并（名称跨配置唯一，合并另需设计），先 `sluice check --structure` 逐份检查，任何一份不通过不动；再备份当前整套到 `.backup-<时间>` 后替换，失败放回原样；只收配置、节点库、节点选择，有其他文件或符号链接就拒绝。
- **路由追踪**：内核 `src/router/trace.rs` 的 `Router::trace` 与 `GET /v1/trace`（`preview_route` 下只读）：出站模式、规则与序号（出站模式或守护改变结果时给出规则列表本来的选择）、守护、策略链、节点服务器、是否解密，带 URL 时还有 URL 重写、本地映射和请求/响应脚本。应用请求菜单“路由追踪…”（`RouteTrace.swift`）。没有做 DNS 解析的逐步记录：追踪若真去解析会产生网络请求。
- **节点质量历史**：`NodeQuality.swift`，监听 `Core.nodeLatencies` 的变化按小时记账（样本、失败、平均/最小/最大），14 天，`node-quality.json`；节点详情显示近 24 小时可用率，悬停看 14 天每天的可用率和平均延迟。限制：只有数值变化才算新结果（同值重复测得不计），节点按名称记，改名重新开始；内核侧的自动检测结果只在应用运行时被记录。
- **局域网设备分流**：`RequestRules.requestTypes` 加 `SRC-IP`；设备行的“分流”菜单经 `Core.addRequestRule` 在规则最前面加 `SRC-IP,<地址>,<策略>`，同一设备再选只改策略。
- **验证**：内核全量 700 通过、1 忽略，Clippy 通过；Swift 全量 787 项执行、12 跳过、0 项意外失败；`local-check` 的单元测试 5 项通过。**偶发失败（与本次无关，未处理）**：`api::tests::http_details_need_the_token_and_report_headers_in_order` 在全量并行时偶发失败一次（用例假设连接 id 1 没有 HTTP 记录，但最近连接日志是全局共享的），`router::tests::udp_setup_through_a_silent_tls_peer_ends_at_the_setup_deadline` 也偶发一次；单独重跑都通过。没有在真实界面点按验证，没有跑 `scripts/local-check.sh`（要启动内核进程）。未提交。

### 2026-11-25 规划 G 第 1、2 部分：能力状态、性能基线与两处提速、长时间运行、拆分 router 与 Core、主流程测试、降权设计

- **能力状态**：`src/capability.rs`，各模块登记实际状态（`scripts` sandboxed/in-process、`privileges` root/user、`enhanced-mode` tun/network-extension/off、`gateway`、`mitm`、`dns-upstream`），变化时写日志和日志目录的 `capabilities.json`（Helper 日志目录里的也随诊断包导出），`/v1/status` 带 `capabilities`；设置“诊断与反馈”的“内核实际状态”显示，退回或出错标黄。
- **性能基线**：`benches/perf.rs`（`cargo bench --bench perf`，只用 127.0.0.1，不启动内核）测配置载入、规则匹配、Shadowsocks AEAD、直连转发和每条连接内存；`scripts/perf-check.py` 取三次中位数与 `scripts/perf-baseline.json`（本机 M 系列、空闲时记录）比较，超阈值退出 1。基线随机器变化，换机器先 `--save`。
- **两处提速**（基准发现）：规则匹配原来逐条 `Box::pin` 求值，2.3 万条规则下每秒约 1,600 次；加同步快速路径（`Router::eval_plain`）后约 1.2 万次，再加 `src/rule_index.rs`（`DOMAIN`/`DOMAIN-SUFFIX` 按名称和各级父域哈希、`IP-CIDR` 按前缀长度哈希，查出最早命中，只逐条检查它前面的其他规则）后约 5 万次。首个命中规则不变，`the_rule_index_picks_the_same_rule_as_checking_in_order` 对照逐条检查。AES-GCM 在 Apple 芯片上 GHASH 走软件实现（约 195 MB/s），`.cargo/config.toml` 给 `aarch64-apple-darwin` 加 `polyval_armv8`/`aes_armv8` 后约 1,200 MB/s；用 `RUSTFLAGS` 构建时这两项会被覆盖，要一并带上。
- **长时间运行**：`benches/soak.rs`（`cargo bench --bench soak -- --minutes N`），40 个并发持续开关 TCP（部分长连接）和 UDP、每 3 秒重建路由并清 DNS 缓存，采样内存、文件描述符、线程和任务数，后四分之一对比第二个四分之一。3 分钟 10 万条连接、0 失败，各项不增长。24–72 小时的长跑尚未做。
- **测试修正**：`udp_setup_through_a_silent_tls_peer_ends_at_the_setup_deadline` 原用暂停时钟连接真实套接字，机器忙时会先触发 TCP 连接超时而偶发失败；改为对端收到握手后才暂停时钟。
- **拆分**：`router.rs` 3,800 行 → 1,530 行，其余在 `src/router/`（relay、rules、guard、health、tests、guard_tests），只移动代码，私有方法改 `pub(super)`。`Core.swift` 4,000 行 → 约 2,250 行，另有 `Core+Profiles.swift`、`Core+SystemProxy.swift`、`CoreModels.swift`；移出的扩展用到的 `private` 成员改为模块内可见（约 60 个），两个 `@Published` 存储属性留在类里。
- **主流程测试**：`MainFlowTests`（需要本地内核，`SLUICE_CORE`）开系统代理（注入的设置函数）→ 添加 `file://` 订阅 → 改规则保存 → 路由生效 → 错误修改被拒 → 运行中切换配置 → 关闭并释放端口。写这个测试时发现切换配置等四处路径写死用真实 Helper 改系统代理，测试无法替换：改为都经 `Core.takeoverSystem`（`takeoverSystemOverride`），测试设了就不会碰到本机 Helper。
- **内核降权**：只做了设计（见“关键设计 → 内核降权”），分 5 步，未实现。
- **验证**：内核全量 699 通过、1 忽略，Clippy 通过（含两个 bench）；Swift 全量 781 项、12 跳过，唯一失败仍是已知的 `AccountUsageRefreshTests`（Claude 文件夹命名，与本次无关）。同一工作区另有分叉会话在做规划 G 第 3、4 部分（API 令牌、配置历史等），双方分开提交、不改对方文件。

### 2026-11-25 对照 Surge 取舍后补的功能：系统代理例外、拒绝空响应、节点网卡与禁用 QUIC、模块逐行忽略、链接控制、DoH3、局域网设备、脚本子进程

- **范围**：用户要求对照 Surge 取其精华、不为兼容而做，CI 重启与签名公证暂缓，其余先完成。NE 三项、同网卡换网 DNS、HTTP/3 上传截断已由前一条记录修好，本条不重复。
- **系统代理例外**：Helper `HelperSystemProxy.localExceptions`（本机、`*.local`、私有/链路本地/CGNAT、IPv6 ULA 与链路本地）在接管时追加到用户原有例外之后并设 `ExcludeSimpleHostnames`，`ExceptionsList`/`ExcludeSimpleHostnames` 作为一组纳入快照，关闭时恢复；重复接管不重复追加。需要安装新 Helper 才生效，协议号不变。
- **拒绝空响应**：`rewrite::Rejection`，URL 重写新增 `reject-200|img|dict|array`（`reject` 仍为 404），MITM 按类型回应。规则里的 `REJECT-DROP`/`REJECT-TINYGIF`/`REJECT-NO-DROP` 在 `rule::policy_name` 归为 `REJECT`：此前模块检查放行它们但路由不认识，会让整个配置载入失败。
- **节点网卡与禁用 QUIC**：`config::NodeEgress`（`ProxyDef::Egress` 包装）；`Router::node_binding` 在 `open_raw`/`open_udp` 外套 `util::with_binding`，端口跳跃的建套接字闭包（`util::in_binding`）和 Snell UDP 任务带上绑定；`block-quic=true` 让 UDP 443 立即失败。
- **模块逐行忽略**：`module::sift` 对每行单独解析，不支持的行、引用不存在策略的规则、模块不允许改的设置只忽略本行，记入 `ModuleStatus.ignored`，模块卡片“已忽略 N 行”可展开；严格检查不因此拒绝。整体不合规（禁用节、跨行的 DNS 校验、远程模块引用本地文件）仍整块跳过。
- **链接控制**：`URLCommand.swift`，`AppDelegate.application(_:open:)`，打包脚本的 Info.plist 注册 `sluice` scheme。快捷指令用“打开 URL”调用；App Intents 需要 Xcode 的元数据处理，SwiftPM 构建做不了，所以不做。除打开页面外默认逐次询问，“设置 → 通用 → 允许链接控制 Sluice”可关闭询问。
- **DoH3**：`dns::Server::Https3`（`h3://`），每次查询一条 QUIC 连接，和 DoQ 一样只能直连；本地 HTTP/3 服务端测试覆盖。
- **局域网设备**：`LANDevices.swift`，“代理服务”页开启局域网共享时显示，按连接来源（`AppNames.remoteDevice`）汇总最近和活动连接，后台用反向解析和 `arp`/`ndp` 查名称与 MAC。不改内核。
- **脚本子进程**：`src/script/worker.rs`。`Bridge` 是脚本能访问内核的全部入口，`LocalBridge` 在内核里回答；`sluice run` 调 `enable_process_host` 后每个脚本线程用一个 `sluice script-worker` 子进程（`env_clear`，root 时降为配置所属用户，再 `sandbox_init("pure-computation")`），调用经长度前缀 JSON 帧往返，超过时限 2 秒未结束则结束并重建。NE、测试和子进程起不来时退回进程内执行。**本机无法验证沙盒**：在这台 macOS 27.2.1 上，从当前会话启动的任何程序（包括最简单的 C 程序和 `sandbox-exec -n pure-computation`）一进入命名沙盒就被 SIGKILL，在工具沙盒外也一样，所以真实子进程会在这里起不来并退回进程内执行。协议、取消、超时和子进程退出由管道上的进程内测试覆盖；需在用户机器上确认子进程能进入沙盒（看日志里有没有“script worker unavailable”）。
- **验证**：内核全量 695 通过、1 忽略，Clippy 通过；`swift build` 无警告；Swift 全量 769 项、12 跳过，意外失败 2 项：本地化测试的键已同步修复；`AccountUsageRefreshTests.testRefreshSavedClaudeUsesOnlyLocalChecksUntilDesktopSignsInAndStopsWhenClosed` 期望文件夹名 `Claude`、实际是 `Default`，来自提交 `3509dd6` 的 Claude 文件夹交换，与本次无关，未处理。未在真实界面上点按验证，未安装 Helper，未提交、未打包。

### 2026-11-25 MITM 通配时写入可见的常见 API 排除项；MITM 弹出框开关不再跳动

- **起因**：`hostname` 通配命中 `api.anthropic.com` 时，Claude Code（Node，不读钥匙串）报 `SELF_SIGNED_CERT_IN_CHAIN`。先试过在内核加隐藏排除名单，对照 Surge（只按 `hostname` 解密、排除由用户写 `-`，无内置名单）后改为可见排除项，内核 `src/mitm.rs` 未改。
- **改动**：`MitmSettings.commonAPIExclusions`（AI 服务、代码托管、包仓库共 26 项）；`excludeCommonAPIs(ifBroadenedFrom:)` 只在列表第一次出现宽泛通配（`isBroad`：`*`、`*.com`）时插到最前，跳过已有的项和会挡住列表点名主机的项。`include` 与“重写与解密”编辑表单保存时调用；手改配置不触发。面板把这些项合并为“已排除 N 个常见 API 域名”，可全部移除。`MitmPopover` 改为由调用方传入当前设置初始化，修复打开时开关先显示默认“开”再跳到实际状态。
- **验证**：新增 `testABroadWildcardWritesVisibleAPIExclusionsOnce`；Swift 全量 764 项执行、12 项跳过、0 项意外失败（3 项为预期失败）。未在真实界面上点按验证。与另一会话的遗留项修复（`97e2850`）分开提交。

### 2026-11-25 不需真机即可修复的遗留项：NE 三项、同网卡换网 DNS、HTTP/3 上传截断、StoppedProbe 与回归测试

- **范围**：用户要求除需要真机实测或缺少客观条件的以外全部修完。`.codex-brief/review/deferred.md` 中可在本机完成的条目和已知失败用例都已处理；需要真机的验证仍按测试矩阵执行。
- **StoppedProbe**：根因在应用，不在用例时序。`Core.test(node:)` 对 DIRECT 固定传 `directProbeURL`，忽略了策略组自己设的检测地址，与组测速（`option_probe_url`）不一致。改为不传地址，由内核 `Router::test_url` 决定；内核对不在任何组里的 DIRECT 也用 `DIRECT_PROBE_URL`。用例恢复通过。
- **A01-01**：`NetworkExtensionController.startedIncludeAllNetworks` 记录隧道启动时的值；`Core.reconfigureNetworkExtensionIfNeeded`（`syncKillSwitch` 和热切换配置后调用）在严格模式或断网保护变化后重启系统隧道。**A01-02**：热切换后经 `updateProfilePath` 用 provider message 把新配置路径交给扩展（`PacketTunnelProvider.handleAppMessage`），之后唤醒或换网恢复都用新配置；没有确认就重启隧道。**A01-06**：监听 `NEVPNStatusDidChange`，`NetworkExtensionLiveness.ended` 判定隧道在 Sluice 之外断开时按退出处理并写明原因。
- **K04-05**：`sysnet::follow_dhcp_dns` 在启动时比较所选上游和网卡 DHCP 租约（`ipconfig getpacket`）的 DNS，相同才跟随；`refresh_pinned` 在同一网卡换网时经 `followed_dns` 读新网络的服务器（动态存储里是自己的假 DNS 时改读 DHCP），更新 `util::set_egress_dns` 并清空缓存。`FakeDns` 的回退查询改用实时的出口 DNS。手动设置的 DNS 和 `dns-server` 不受影响。
- **K14-01（HTTP/3 部分）**：上游 h3-quinn 在 FIN 入队后就完成 `finish`，`h3_tunnel` 两个方向结束时关闭连接，会丢掉尚未确认的上传尾部。复制为 `vendor/h3-quinn`（说明见其 `SLUICE-PATCH.md`），`poll_finish` 等待 quinn `stopped()`（对端确认全部数据或停止流）。新增用例：4 MiB 上传在对端先结束响应时完整送达；未打补丁时稳定丢失约 230 KB。
- **回归测试**：K01-03（`tokio::test(start_paused)`，只握 TCP 不回 TLS 的 Trojan 对端在 `OPEN_TIMEOUT` 结束并关闭；新增 dev-dependency `tokio` 的 `test-util`）；K02-07/08（`TEST_TEMPLATES` 任务内覆盖模板地址和测试密钥、`resource_cache::with_test_directory` 隔离缓存：新签名不会让上一份签名模板失效，首次启动用内置模板、定时更新完成第一次下载）；K03-03（模块先正常、再返回维护页面和不合规内容时，缓存保留并仍然生效）。K03-03 同时补上报告：`ModuleStatus.stale` 记录更新失败，模块卡片提示“更新失败，仍在使用上次下载的版本”。
- **A08-02**：添加订阅在“添加”写入节点库期间禁用取消、Esc 和关闭表单（`saving`）；检查阶段只读取，仍可取消。
- **验证**：内核全量 688 通过、1 忽略；Clippy 无新增警告（`vendor/h3` 原有的两处除外）；`swift build` 无警告；Swift 全量 764 项执行、12 项跳过、0 项意外失败（含 StoppedProbe 和新增 `NetworkExtensionLivenessTests`）。**未在真机验证**：NE 隧道重启、provider message、外部断开检测要装上带系统扩展的构建后按 S 系列验证；同网卡换网 DNS 需在 Helper 增强模式下真实切换 Wi-Fi 验证。未提交、未打包。工作区里另一会话的 MITM 改动未混入本次改动。

### 2026-11-25 提交并打包 Claude 文件夹交换后的 Apple 芯片 DMG

- **范围**：用户要求提交、推送、打包 Apple 芯片版本。提交 `3509dd6`（Claude 账号文件夹交换）推送到远端分支 `network-protection-takeover`（另一会话已在该分支提交 `6aa7e2c` 网络保护改动，本次一并推送）；未合并到 `main`，未提升版本号、未发布官网、未安装。只构建 arm64（`BUILD_ARCH=arm64 scripts/build-dmg.sh`）。
- **产物**：`dist/Sluice-2.0.1-apple-silicon.dmg`，版本 2.0.1，构建号 `20261125075918`，26,344,807 字节，SHA-256 `13dabfcb…6cc2`（同目录 `.dmg.sha256`）。已发布的 2.0.1 Apple 芯片包先归档为 `dist/archive/Sluice-2.0.1-apple-silicon-release.dmg`（SHA-256 `8d5a5221…`），Intel 与通用包未重建。
- **核对**：`hdiutil verify` 通过；只读挂载后应用深度严格签名通过（ad-hoc），主程序、Helper、内核均为 arm64，主程序与 `dist/Sluice.app` 一致，含 Claude 文件夹交换代码。需要安装后在真机上验证：第一次切换 Claude 账号时文件夹对调、之后从程序坞打开直接是上次的账号。

### 2026-11-25 Claude 从程序坞打开直接是上次的账号（交换文件夹）

- **起因**：用户问关闭再打开 Claude 为什么先闪一下。原设计：程序坞启动不带参数，Claude 进原有登录所在的 `Application Support/Claude`，`ClaudeDesktopRestore` 几秒内识别后退出它，再用 `--user-data-dir` 打开上次账号。ChatGPT 不闪，是因为 Codex 的登录只是 `~/.codex/auth.json` 一个文件，换文件即可；Claude 的登录散在加密 Cookies、Local Storage、IndexedDB 里，和本地设置、Code/Cowork 会话列表绑在一起，只能整个文件夹为单位。
- **方案演变**：先做了“默认文件夹改为指向所选账号的符号链接”（未发布）；用户指出卸载并清理 Sluice 会带走所有账号，改为交换真实文件夹，等待中的账号放到 Sluice 数据之外。
- **做法**（`ClaudeDataLayout.swift`）：正在用的账号是 `Application Support/Claude`（和 `Claude-3p`）里的真实文件夹，其他账号在 `Application Support/Claude Accounts/`（`Default` 为原有登录，UUID 为已保存账号）。`activate(_:)`：先把旧版 `Sluice/ClaudeDesktop/` 里的账号移过来（`adoptLegacy`，在用的跳过）；检查全部移动：来源没有进程在用（`processUses` 按命令行匹配文件夹，含从里面运行的 Claude Code 和 `--user-data-dir=`，不误匹配 `Claude Accounts`、`Claude-3p`）、同一磁盘（`volumeIdentifier`，只改名不复制）、目标不存在；再移出当前账号、写 `.active`、移入目标。中途中断由下次切换接着完成；不删除、不覆盖。
- **接入**：`ClaudeDesktopSession.open` 退出 Claude 后最多等 10 秒让其子进程退出再对调，不带参数启动并按存储锁核对；对调失败（`Failure.inUse/conflict/otherVolume`）时发警告事件、这次用 `--user-data-dir` 打开。Claude 已在运行且就是目标账号时只把它切到前台。`dataDirectory`、`activeProfile` 用 `ClaudeDataLayout.directory(_:)`（当前账号是 Claude 自己的文件夹）。`ClaudeDesktopRestore.align` 在 Sluice 启动和 Claude 退出时对调到 `claudeDesktop.lastOpened`（关闭 `restoreLast` 时换回原有登录）；旧的退出重开只在启动的实例不是目标账号时兜底。
- **加固（用户要求确保稳定、不丢数据、不频繁移动）**：每个账号文件夹带身份标记 `.sluice-account`，`current` 先读 Claude 文件夹里的标记，再读 `.active`，记录丢失也认得出；等待中的文件夹标记与名称不符时视为冲突、不移入。是否在用另查存储锁（`lsof` 查 `Local Storage/leveldb/LOCK`、`Cookies`）。移出前、移入前各确认一次 Claude 没在运行（`claudeRunning`），途中被打开就停下，下次接着完成（“已记录但仍在等待”不再被当成已到位）。账号没变时 `activate` 直接返回、不跑任何检查；`ClaudeDesktopRestore.align` 在 Claude 退出后最多等 10 秒让子进程退出再移，移动期间暂停用量读取（`ClaudeDesktopSwitch.open` 同样暂停）。
- **验证**：`swift build`；`ClaudeDataLayoutTests` 10 项（来回对调且按 inode 确认是改名、旧位置迁移并跳过在用的、在用或冲突时一步不动、中途中断后完成、从未打开的账号、在用判断不误匹配兄弟文件夹、记录丢失靠身份标记、途中 Claude 启动后停下并由下次完成、错放的文件夹不移入、账号不变时不移动）与 `ClaudeDesktopRestoreTests` 通过，均在临时目录；全量 `swift test` 只剩已知 `StoppedProbeTests`。**未在真实 Claude 上验证**；用户当前的 Claude 数据未改动，装上新版本后第一次切换（或 Claude 退出）时才会对调。未提交、未打包。

### 2026-11-25 不被其他程序抢占代理（夺回）、应用崩溃时代理不中断

- **用户的决定**：被其他程序抢走系统代理或路由时由 Sluice 夺回，并说明是哪个程序；夺回过程中受守护的流量不能外泄。
- **系统代理**：新文件 `TakeoverKeeper.swift`。`SystemProxyWatch` 订阅 `State:/Network/Global/Proxies`，`Core.proxyClaimed`（切换到系统代理或增强模式成功为真，关闭或用户停止为假，启动时读到代理已是 Sluice 的也为真）为真且内核运行时改回。指向别的地址立即改回；只是读到空（唤醒后 DHCP 未完成）才隔 0.5 秒再读一次并要求有主服务。`ProxyReclaimPacer` 只限两次之间至少 1 秒，不再按次数加长等待（用户指出等待期间受守护流量会经对方出去）；反复发生只换成更强的通知。程序名由 `ProxyIntruder` 从监听端口（lsof）或进程路径得出，系统扩展按包标识符前缀对应到正在运行的应用。`SystemProxy.parseStatus` 把开启的 PAC 与自动发现计为“其他代理”：本机 easygpt-locale-helper 一直开着 PAC，旧判断会认为代理仍是 Sluice 的。
- **路由**：内核 `sysnet::reclaim_routes` 记住增强模式装的隧道路由（`OWNED_ROUTES`），网络监视每 4 秒用每段路由中间的一个地址 `route -n get`，不在自己的 utun 上就 `route change`（失败再 `add`），再查一次判断是否改回；对方的路由更具体时报告无法改回。`process::utun_owner` 读所有进程的内核控制套接字（`kcsi_unit`、`kcsi_name` 偏移用 offsetof 对 SDK 核对：284、288）认出是谁的 utun；本机实测 `utun6` → Surge（pid 89359）。经 live 事件 `takeover` 发给应用，`RouteTakeoverEvent.notice` 生成通知。
- **泄漏监测**：`Guard::sweep` 原把本地地址在假 IP 段的连接一律视为经 Sluice；Surge 的隧道也是 198.18.0.1。改为每次扫描前用 getifaddrs 找出其他网卡持有的假 IP 段地址（`sysnet::tunnel_addresses_held_elsewhere`），这些地址上的连接只有 Sluice 实际承载的才算经过 Sluice。
- **其他代理软件运行时也开启断网保护**：原先检测到 Surge 等在运行就不开断网保护、泄漏补救也直接放弃，这正是夺回过程中的外泄通道。现在照样开启并通知“X 正在运行，断网保护会拦截它自己发出的流量”；`lockDown` 继续接管。代价是对方自己的直连被拦，它可能不断重试（T-63 预期已改）。
- **内核崩溃后重启**：已有机制（`networkEnvironmentChanged`：系统代理仍指向 Sluice 时按原模式重启，10 秒起指数退避至 5 分钟）。修了一处缺口：切换成功后 10 秒冷却期内内核退出时直接返回、永不重试；现在等冷却结束再处理。
- **应用崩溃时不中断**：Helper 协议升到 7。应用没有请求停止就结束时，`CoreRunner` 不再停内核，`ProxyLease` 在内核仍运行时把系统代理标为 `kept` 而不恢复；内核在没有应用时退出才恢复（`coreEnded`）。新 XPC `adopt(appPID:)`（只接受调用连接自己的 PID）让重新打开的应用接管；`Core.adoptHelperCore` 要求控制 API 的 PID 与 Helper 一致、配置路径相同，否则照旧停止后重启。
- **验证**：内核新增 `tunnel_routes_are_probed_inside_and_read_back_from_route_get`、`utun_sockets_are_recognised_by_control_name_and_unit`、`a_tunnel_address_another_interface_holds_is_not_proof_of_sluice`；Helper 新增 `ProxyLeaseTests` 两项；应用新增 `TakeoverKeeperTests` 四项。内核全量 682 项通过，clippy 无错误；Helper 50 项通过；应用 752 项，失败只有已知的 StoppedProbe 用例。没有在真机上触发抢占、没有加载 pf、没有打包或提交；新 Helper 需要安装后才生效，测试矩阵加 T-82。
- **未做**：断网保护仍不拦 root 进程（对方系统扩展代为发出的流量只能由泄漏监测发现）；要从规则上堵住需要让内核以独立系统账户运行。邮件守护的原因仍待新版运行后查看。

### 2026-11-25 断网保护只放行 Sluice 自己的 utun；守护记录被等待验证的请求挤掉；邮件守护排查

- **断网保护按网卡放行**：原规则 `pass out from 198.18.0.0/15` 按源地址放行“走 Sluice 隧道的流量”，但这个地址段是公共保留段，其他代理的隧道也用它。本机实测：Sluice 内核停止时 Surge 持有 `utun6`、地址 198.18.0.1，旧规则会让用户流量经 Surge 出去。改为 `pass out quick on <utun> proto { tcp, udp } all flags any no state`，utun 由 Helper 自己判断：`TunnelOwner.utun(of:)` 用 libproc 读内核进程的文件描述符，找 `com.apple.net.utun_control` 内核控制套接字，单元号减一即 utun 编号（本机扫描结果与 `ifconfig`、Surge 的默认路由一致）。`CoreRunner.watchTunnel` 在内核启动后每 0.2 秒查一次直到找到，之后每 5 秒复核；内核退出时 `KillSwitch.adopt(tunnel: nil)` 立即撤销放行。网卡名只在内存里，状态文件只写 `on`，Helper 启动（含重启电脑后）恢复时不放行任何隧道。应用传的 `tunnelSource` 参数保留但不再使用（XPC 签名不变）。顺带修好：IPv6 经 Sluice 隧道的流量原来不匹配 IPv4 源地址规则，会被拒绝。`pfctl -nvf` 对有、无隧道两种规则文本解析通过。
- **Claude 守护只有计数没有记录**：内核每个守护只保留最近 40 条记录，真实拒绝和“等待验证出口”的请求共用这 40 条；出口无法验证时后者一次就是成百上千条，把真实拒绝全部挤出。桌面卡片隐藏等待验证的记录，于是只剩计数。改为两类各保留最近 40 条（`Guard::record_block`），测试 `held_requests_never_push_real_refusals_out_of_the_list`。
- **邮件守护“一直异常/没有数据”**：未能确认原因。内核没有运行，也没有当时的日志；用新内核以用户身份（另开端口、不开系统代理和 TUN）载入配置副本，四个守护的检测方式相同，邮件守护并没有被跳过，但 RESIP 两个节点此时全部 TLS 连接超时（Surge 在路径上），无法比较出口。已确认的设计问题：邮件预设匹配 `com.apple.webkit.networking`，这是 Safari、邮件和所有内嵌网页应用共用的网络进程，Safari 全部 80/443 流量都被这个守护强制经“自动”出口并要求 63.67.160.164。需在新版运行后看邮件卡片的实际状态再定。
- **验证**：Helper `KillSwitchTests` 6 项通过；内核全量 679 项通过、1 项忽略，clippy 对 Sluice 代码无警告（只有 vendor/h3 自身的旧警告）；应用全量 748 项，失败只有已知的 StoppedProbe 用例。没有在真机上加载 pf 规则、没有提交或打包。
- **未做**：泄漏监测（`Guard::sweep`）把本地地址在 198.18.0.0/15 的连接视为经 Sluice 发出，Surge 的隧道地址也是 198.18.0.1，无法按地址区分，需要改为检查路由是否指向 Sluice 自己的 utun，和“其他程序抢占代理”的处理一起做（等用户决定）。

### 2026-11-25 增强模式起不来与断网保护被失败路径解除（根因修复）

- **现象**：用户开启增强模式失败，随后受守护的应用带着本机 IP 直连。`/Library/Logs/Sluice/core.log` 两次（22:23:48、22:24:00 美东）都是 `read MITM CA ./Library/Application Support/Sluice/ca.crt … No such file`，内核立即退出。同期没有其他代理在运行（Surge 22:25:39 才连接，不是原因）。
- **根因一（路径依赖进程环境）**：配置在 11-22 之后打开了 `[MITM] enable = true`，未写 `ca-cert`。`mitm::default_dir` 按 `$HOME` 找证书，没有 `HOME` 时退回 `.`；Helper 由 launchd 以 root 启动内核，环境里没有 `HOME`，工作目录又是配置文件夹，于是去找 `profiles/Library/…`。用户身份的内核和应用的 `sluice check` 都有 `HOME`，所以检查通过、只有 root 内核失败。用户指南原来把这写成“建议显式写绝对路径”的限制，等于记录了缺陷而没修。用已安装内核 `env -i … sluice check --cached` 原样复现。
- **修复一**：内核已有“配置所属用户”的判定（缓存目录用它，`resource_cache::with_profile` 包住所有配置构建）。`Owner` 增加该用户主目录和配置文件夹，新增 `resource_cache::user_home`（作用域内为配置所属用户；作用域外为绝对的 `HOME`，否则查密码库，永不返回相对路径）和 `profile_path`（`~/` 为所属用户主目录，相对路径为配置文件夹）。`mitm::default_dir`、`ca-cert`/`ca-key`/`ca-p12` 都经它解析；诊断导出的崩溃报告目录也不再拼相对路径。Helper 不需要改：内核不再依赖启动方式。
- **根因二（断网保护跟着配置开关，而不是用户的选择）**：`killSwitchWanted` 要求配置里 `enhanced-mode` 为真；切换失败时 `TakeoverTransition` 把配置撤回，之后 `settleKillSwitchAfterSwitch` 的规则是“没有在运行就解除”（注释写明是有意的：失败不能让 Mac 断网）。所以启动失败恰好解除了保护。严格模式内的泄漏补救 `lockDown` 也是先开增强模式，同样失败后直接返回；内核没起来，泄漏检测本身也不运行。
- **修复二**：开关决策抽成纯函数 `KillSwitchPolicy`（`EgressGuard.swift`）。`killSwitchArmed`（严格模式 + 断网保护 + 有守护，Helper 后端）表示用户的选择，`killSwitchWanted` = armed 且配置要增强模式。只有用户的操作解除：切换成功到系统代理或关闭、主动停止、在守护页关闭严格模式或断网保护、退出时选择解除。切换失败从不解除；目标是增强模式且已 armed 时 `engageKillSwitchIfWanted(failClosed: true)` 直接开启。`changeTakeover` 和配置切换按真实结果（成功/失败/被新请求取代）调用 `settleKillSwitchAfterSwitch(to:succeeded:)`；Helper 启动顺序改为先确认 Helper、开启保护，再做预检和启动；失败、启动后立即退出时由 `announceHeldKillSwitch` 在通知条提示“增强模式没有运行，断网保护保持开启”及解除方法；`lockDown` 失败时据实提示“已用断网保护阻止直连”。
- **测试**：内核新增 `profile_paths_come_from_the_owner_and_the_profile_folder`、`the_default_mitm_ca_is_read_from_the_profile_owner`；应用新增 `testAFailedEnhancedStartHoldsTrafficBackInsteadOfLiftingTheKillSwitch`（本次事故）和 `testOnlyTheUsersChoiceLiftsTheKillSwitch`。测试矩阵加 T-80（真机）。
- **验证**：`cargo test` 678 项通过、1 项忽略，`cargo clippy --all-targets -- -D warnings` 通过；新内核用 `env -i`（无 `HOME`）对用户真实配置 `check --cached` 通过，已安装内核同命令复现原错误。应用 `EgressGuard|KillSwitch|Takeover` 87 项通过；全量 `swift test` 748 项、12 项按条件跳过，失败只有已知的 `StoppedProbeTests.testGroupClickDuringNodeProbeIsQueuedAndRepeatedClicksMakeFreshRequests`（4 条断言，与本次改动无关）。没有在真机上触发 pf、没有打包、没有提交；已安装的 2.0.1 仍是旧行为，用户可先在 `[MITM]` 写绝对路径或暂时关闭 MITM。
- **未做**：断网保护仍不拦截 root 进程，且放行源地址为 198.18.0.0/15 的流量；另一个 TUN 占用同一网段时这条放行也对它生效。这是规则设计本身的边界，需另行设计（例如按 Sluice 的 utun 接口而不是源地址放行）。

### 2026-11-25 卡顿排查：Codex 残留进程与常驻动画

- **现象**：用户反映切换深浅色、切换页面和点按钮都很卡。实测已安装的 2.0.1：Sluice 空闲约 100% CPU、近 1 GB 内存；另有三个 `git fetch` 进程各占约 155% CPU，已运行 5–6 天。
- **原因一（Codex 残留进程）**：“账号切换”刷新 Codex 用量时，`SluiceCodexExtension` 在 `ExtensionData/codex-desktop/run-…` 里启动私有 `codex app-server`；它会派生 `git fetch` 同步插件列表。旧代码只结束 app-server 就删除目录，git 被 launchd 接管，忽略 SIGTERM，在已删除的目录上空转。修复：`CodexStragglers.kill(under:)` 按命令行里的目录路径找出本用户的进程并 SIGKILL；`CodexAccountServer.stop()` 结束服务后对其目录执行一次，工作进程启动清理旧 `run-` 目录前也先清一次。测试 `CodexStragglerTests`（解析过滤、忽略 TERM 的进程被结束）。三个遗留进程已手动 SIGKILL。
- **原因二（常驻呼吸动画）**：采样显示主线程约 63% 时间在 Core Animation 提交里重算 `NSHostingView` 的最小尺寸并布局。侧栏状态点（`StatusDot`）和活动页“运行中”圆环（`StateOrb`）用 `phaseAnimator` 无限播放，每帧让整窗（`.windowResizability(.contentMinSize)`）重新测量。修复：两者改为静止标记（状态点加静止光晕，圆环加静止外圈），文档改为“不做无限循环动画”。开发版活动页空闲 CPU 从约 24% 降到约 3.7%。
- **未做**：计划中的“主窗口最小尺寸不再按内容测量”没有做（去掉动画后已无每帧刷新）。验证时以非法页面名 `egressGuard`（正确是 `guard`）启动开发版，按 E2E 约定会以普通实例启动；随后发现用户以 Helper 运行的 Sluice 内核（`sluice run …Sluice-resip.conf`）已不在，很可能是这次误启动造成的，未自行恢复，已告知用户。用户要求不要再启动开发版。
- **验证**：`swift build`；全量 `swift test` 只剩已知 `StoppedProbeTests`；Codex 扩展 23 项通过。未提交、未打包。

### 2026-11-24 设置窗口可调大小、侧栏方案 B、首页订阅流量按当前配置

- **设置窗口**：`SettingsWindow` 去掉固定的 860×600，改为最小 860×600、默认 1000×720；`Settings` 场景加 `.defaultSize(width: 1000, height: 720)` 与 `.windowResizability(.contentMinSize)`，可以拖动调整大小。
- **主侧栏**（先出三套草图，用户选 B「文字入口保留」）：去掉顶部的“搜索与命令”框，搜索改为工具栏通知条左侧的放大镜按钮（`MainView.topPills`，⌘K 不变）；去掉底部的 `StatusFooter`（已删除），运行状态并入配置切换行的第二行（`ProfileSwitcher.statusLine`，“● 运行中 · 智能”，网络异常时为“等待联网/网络已断开”，`ProfileKind.shortTitle`）；行间距从 2 pt 加到 8 pt（列表行上下内边距 4，底部三行间距 8），底部三行图标与上方列表对齐。
- **首页订阅流量**：`SubscriptionTrafficCard` 只列当前配置策略组成员里出现过的订阅（`PolicyFlowLayout.source(of:)` 解析 `@订阅/节点`），策略组未载入时显示全部；“统计”本来就是当前内核的数据，不变。
- **验证**：`swift build`；全量 `swift test` 746 项只剩已知 `StoppedProbeTests`，`CodexWorkerPipeTests` 全量时偶发失败、单独运行通过。开发版浅色与深色截图核对侧栏和工具栏，设置窗口截图确认默认 1000×720。订阅流量过滤未在截图中核对（开发环境内核运行的配置与界面配置不同）。未提交、未打包。

### 2026-11-24 正式发布 2.0.1

- 范围：按用户要求发布 GitHub 最新代码（基线 `27a8767`，运行代码提交 `4e38056`），同步根版本、应用与 Tunnel 为 2.0.1；三架构构建号 `20261124155039`，继续采用 ad-hoc 签名，未公证。官网三份 DMG、三个签名更新源及 `smart-cn.yaml` / `smart-global.yaml` 和签名一并更新，保留旧下载与独立账号扩展源。
- 发布前清理：确认没有运行中的服务器构建后删除约 481 MiB 旧编译缓存，保留当前/回滚发布、数据库与备份、下载包、扩展文件；下载目录的数据盘挂载和服务状态检查通过。
- 服务升级：Linux 上单线程运行服务器完整测试、Clippy 与 release 构建；补装构建机缺少的 Clippy 组件。用最终二进制在真实数据库副本上验证迁移 10 → 13，再停写、备份最新数据库、更新两个二进制与网站、执行迁移并逐字段复验后启动服务，最后发布模板和更新源；失败恢复脚本保留在服务器构建目录。新旧授权公钥一致，原授权未改变，历史订单需人工复核的数量为 0，守护 seed 合并 0 条（已有清单保留）。
- 验证：内核 676 项通过、1 项忽略；服务器单元 31 项、API 流程 36 项、网站 10 项通过；内核与服务端 Clippy 通过。Swift 已记录的一个 StoppedProbe 时序用例全量与单独重跑均失败；排除该项后主应用执行 745 项、12 项跳过、0 失败。三份安装包与两份模板的公钥签名、包内版本/架构/授权公钥/代码签名、文件长度和 SHA-256 通过。
- 上线：两个服务健康，数据库 schema 13；账户/授权/订单/设备/会话/试用旧字段一致，SQLite 完整性与外键检查正常。守护 ETag/304、未登录管理与下单 401、无效上报 400 正常，最近服务日志错误数为 0。公网官网/管理资源与本地一致，三个更新源和模板均 `no-cache`，三份 DMG 均 200；完整下载 Apple 芯片包 26,240,667 字节，13.56 秒，SHA-256 `8d5a5221a0a3a00538af79a22708c4d45ec35cab1e0c39281b353c6b105076e0`。
- 备份：服务器 `/root/sluice-upgrade-backups/release-2.0.1.0fxezcno`，含原数据库、切换前最新快照 `pre-switch.db`、迁移后快照 `post-migration.db`、旧网站、更新源与二进制。未改已有密钥、未安装本机应用、未重启本机代理或 TUN；规划 D 的真机/独立协议服务端验证和已知时序测试继续待办。

### 2026-11-24 引用关系窗口去掉系统标题栏、侧栏分组名、设置与高级配置侧栏放宽

- 引用关系窗口改用主窗口的框架：标题和计数在工具栏里、背景是页面色（不再有系统白色标题条），搜索与图例作为页面第一行，操作提示放在这一行右侧（固定路径后换成“显示全部”），不再浮在画布上；画布 `defaultScrollAnchor(.topLeading)`，列标题不再被遮住。
- 主侧栏三组加上名称：概览、代理、扩展（用户提议）；随后按用户要求收紧：主侧栏组间距 10（去掉组前额外留白），设置窗口侧栏行高 36、行距 4，高级配置窗口行高 35、上下 2。`SidebarOrderTests` 改为检查组名。
- 验证：`swift build`、相关测试通过；浅色、深色截图核对引用关系窗口、主侧栏、设置与高级配置窗口。未提交、未打包。

### 2026-11-24 深色模式重做：墨蓝石板

- **起因**：用户指出深色模式只是“颜色变深，加了两块彩色背景”，并问深色是否一定要黑。先给方案和草图（明度分层、语义色重调、去掉大面积渐变、控件统一，三种底色），用户选定 A「墨蓝石板」。
- **令牌**（`DesignSystem.swift`，`DS.dynamic` 的深色值）：页面 `#171B24`、侧栏薄层 `#1B2029`、卡片 `#212734`、抬升 `#2A3142`、凹槽 `#262D3B`、表单 `#1D222E`；文字 `#E8ECF4 / #A6AFC0 / #7A8396`（不再是半透明白）；强调 `#7DA2FF`、实色强调 `#4A72DE`（主按钮在深色下为单一实色）、正常 `#5BD4A0`、警告 `#F1B866`、失败 `#F08080`，紫、青、品红与图表系列同步降饱和；细线 7% 白、斑马纹 2.5% 白。
- **表面**：深色卡片（`CardSurface` 哑光路径）加细边与顶边高光，不用阴影；`heroCard` 在深色下改为普通卡片加 16% 渐隐的色调顶带，不再是整块渐变、不再设置 `onHero`。深色下布局与浅色一致：活动页路由改回一张带分隔的卡片，策略页出站路径用浅色样式，新建配置的选中类型改为描边，桌面卡片（守护与账号）与浅色同一版式；新建配置表单补上 `DS.sheet` 背景（之前深色下露出系统灰）。
- **验证**：`swift build`；全量 `swift test` 746 项只剩已知 `StoppedProbeTests`。开发版深色截图核对活动、策略、节点、请求、守护、账号切换、规则、日志、设置窗口、高级配置窗口、新建配置表单，桌面卡片经 `DesktopCardsTests` 深色渲染。引用关系窗口的深色截图被高级配置窗口挡住，未单独核对。未提交、未打包。

### 2026-11-24 打包高级配置窗口与设置窗口重做后的 Apple 芯片 DMG

- **范围**：用户要求打包 Apple 芯片版本。代码为 `076f52e` 加本日全部未提交改动（含主侧栏只放日常去处、高级配置窗口、设置窗口按主窗口设计语言重做、DNS/守护页/长名称/搜索聚焦修复、账号卡片大数字、守护计数拆分与增强模式路由自愈、Claude 账号恢复），未提交、未推送；未提升版本号、未发布官网、未安装。只构建 arm64（`BUILD_ARCH=arm64 scripts/build-dmg.sh`）。
- **产物**：`dist/Sluice-1.0.10-apple-silicon.dmg`，版本 1.0.10，构建号 `20261124152020`，26,245,234 字节，SHA-256 `cfa64f23…1d50`（同目录 `.dmg.sha256`）。上一份（构建 `20261124143022`）归档为 `dist/archive/Sluice-1.0.10-apple-silicon-20261124143022-076f52e-wip.dmg`。
- **核对**：`hdiutil verify` 通过；挂载后应用深度严格签名通过（ad-hoc），主程序、Helper、内核均为 arm64，主程序与 `dist/Sluice.app` 一致；包内含高级配置窗口与系统侧栏材质代码、新增英文文案和内核路由自愈。

### 2026-11-24 主侧栏只放日常去处、高级配置窗口、设置窗口按主窗口设计语言重做、四处界面问题

- **起因**：用户指出侧栏为了塞下 14 页把行高压到 29 pt、组间距 3 pt，“挤成一坨”，“HTTP”这种标题不该出现在侧栏；设置窗口难看、侧栏空间大却挤在一起、不按主窗口的设计语言。此前还列出四处问题（DNS 页一页两用、守护页空状态、长名称截断、设置搜索框自动聚焦）。
- **侧栏方案**（用户在三种方案中选定）：主侧栏只放日常去处，三块、用间距隔开、不加标题：活动、请求、日志；策略、节点、规则、出口守护；账号切换。行高恢复 32 pt、块间距 14 pt。规则集、模块、脚本、重写与解密、DNS、代理服务是 `Pane.advanced`，进新的“高级配置”窗口（`AdvancedConfigWindow.swift`，与主窗口同样的分栏、侧栏行、页标题和背景），从侧栏底部“高级配置”打开；`MainView` 收到这些页（⌘K、设置里的“打开”、其他页面的链接）时打开该窗口对应页。⌘ 数字与命令面板先列日常页，再列高级页。
- **设置窗口**：先后试过系统设置式彩色图标、原生 `List`/`NavigationSplitView`/`.searchable`（在设置窗口里 `List` 行不显示、分栏宽度不生效、工具栏标题被居中），最后定为：固定 216 pt 侧栏，底层是系统侧栏材质（`SidebarMaterial`），行与主窗口相同；右侧标题在左上角，字号与主窗口页标题一致，卡片和行与主窗口相同（去掉了单独的轻量样式）。辅助程序行把状态写成标题下的彩色文字（`SettingsRow` 新增 `status`），只留一个主按钮，“卸载”收进“⋯”；“本机代理与局域网共享”说明缩成一行。搜索框打开时不再自动聚焦，⌘F 聚焦。
- **四处问题**：DNS 页只放设置（服务器、静态域名、解析规则），“DNS 缓存”按钮打开面板的 DNS 缓存（`Core.dashboardTab`），缓存表格填满卡片不再多画一行；守护页未设置时标题改为“选择要守护的服务”并说明，服务方块加“+”、加宽到三列、同排等高、说明完整显示，“自定义”换图标；节点列表、组编辑器成员、账号卡与账号列表、引用关系方块、请求详情标题等长名称改为两行；策略卡片保留原有的“放得下显示全名，否则保留关键字的短名”（用户确认这是有意的设计，误改后已撤回）。
- **验证**：`swift build`；全量 `swift test` 746 项只剩已知 `StoppedProbeTests`；`SidebarOrderTests` 改为检查日常页、高级页与可达性。开发版 E2E 截图核对主窗口侧栏、高级配置窗口、设置窗口各页（浅色、深色）、DNS 页、守护页空状态、节点列表。未提交，之前的 DMG 不含这些改动。

### 2026-11-24 侧栏信息架构、设置窗口风格、账号卡片大数字

- **起因**：用户指出规则集、模块、脚本、重写与解密不该归到“规则”下面，不要折叠分组和嵌套行；设置窗口风格与应用不一致；桌面账号卡片不要柱图，恢复原来的大数字；要求先想清楚功能怎么分类、侧栏放什么、其他入口怎么设计，不要简单改来改去。
- **侧栏**：按“在做什么”分组，顺序与流量经过的先后一致：观察（活动、请求、日志，无标题）；代理（策略、节点、规则、规则集，规则集是规则的素材，与规则并列）；HTTP（重写与解密、脚本、模块，模块多半是解密主机、重写和脚本的组合，与 Surge/Loon 的归类一致）；网络（代理服务、DNS、出口守护：进、解析、出）；扩展（账号切换）。去掉 `Pane.children`、折叠与嵌套。“配置”页不再占一行，由顶部配置切换行进入，打开时该行显示选中（`SidebarSelection`，主窗口与设置窗口共用）。底部状态卡改为一行“● Sluice 运行中 · 增强模式”，页面列表与“面板/设置”之间加细线，行高 29、分组间距 3，780 pt 高的窗口可完整显示全部 14 页。
- **设置窗口**：之前照搬系统设置的彩色方块图标和大图标标题，与应用不一致。改为与主窗口相同：侧栏行（素色符号、选中样式）、标题样式（名称旁跟说明）、行内不再有悬停白框；开关旁不再显示“已开启/未启用”这类重复状态，只在开关表达不了时显示（系统代理已开但内核未运行、被其他程序占用）。
- **账号卡片**：去掉 14 天柱图；大尺寸恢复两个额度的大号百分比、进度条和重置时间（`QuotaGauge`），深色渐变卡上数字和进度条为白色，标签统一为“5 小时 / 本周”。
- **验证**：`swift build`；定向测试（侧栏、配置、命令面板、桌面卡片、本地化、设置、页面快照）通过，`SidebarOrderTests` 改为检查新分组与每页可达。开发版 E2E 截图核对浅色、深色的侧栏、配置页选中状态、设置窗口各分类、账号卡片两种尺寸。未提交、未打包。

### 2026-11-24 打包侧栏、设置窗口、守护修复与账号卡片之后的 Apple 芯片 DMG

- **范围**：用户要求打包 Apple 芯片版本。代码为 `076f52e` 加本日未提交的改动（侧栏与代理服务页、设置窗口、引用关系、Claude 账号恢复、增强模式路由自愈与守护计数、账号卡片），未提交、未推送；未提升版本号、未发布官网、未安装。只构建 arm64（`BUILD_ARCH=arm64 scripts/build-dmg.sh`），Intel 与通用包未重建。
- **产物**：`dist/Sluice-1.0.10-apple-silicon.dmg`，版本 1.0.10，构建号 `20261124143022`，26,260,674 字节，SHA-256 `2c09df5e…2424`（同目录 `.dmg.sha256`）。上一份（构建 `20261124105309`）归档为 `dist/archive/Sluice-1.0.10-apple-silicon-20261124105309-3f2a85b.dmg`。
- **核对**：`hdiutil verify` 通过；挂载后应用深度严格签名通过（ad-hoc），主程序、Helper、内核均为 arm64，主程序与 `dist/Sluice.app` 一致；包内英文文案含新增条目，内核含路由自愈日志文字，应用含代理服务页与外观选择器。需要安装后在真机上验证：换网或唤醒后增强模式自动补路由、守护计数拆分、Claude 从程序坞打开时回到上次账号、桌面账号卡片的真实数据。

### 2026-11-24 账号桌面卡片布局

- **问题**：大尺寸每个账号下约 22 pt 空着（用户指南写的“近 14 天每天的 Token 小柱图”实际没有画）；中尺寸栏宽约 150 pt，整条邮箱放一行，连“me@example.com”也被截成“me@e…le.com”，第二行重复图标已表明的服务名，套餐不显示。
- **修改**（`DesktopCards.swift`）：大尺寸恢复 `TokenBars`（14 根、16 pt 高，今天最右且最深，ChatGPT 绿、Claude 橙，深色卡上为白），与“今日 · 近 7 天”一行紧挨，放在原来的空白里；中尺寸账号行第一行是 @ 前的名字、第二行“服务 · 套餐”，去掉窄栏里的上下箭头（整行仍可点开账号列表），完整地址放进悬停提示。`TokenBars.daily` 按日汇总，新增 `AccountCardTests`。
- **验证**：`DesktopCardsTests`（各卡片放得进中、大尺寸）与 `AccountCardTests` 通过，浅色、深色两种尺寸渲染核对。开发版加载不了已安装的账号扩展，真实账号和 Token 数据下的卡片没有在桌面上看过；没有打包。

### 2026-11-24 出口守护“大量拦截”：增强模式路由在换网后没有恢复

- **现象**：用户看到出口守护有上千次拦截（chatgpt 1358、gemini 1193），以为是“网络连接但无法使用”的提示没修好。
- **定位**（`/Library/Logs/Sluice/core.log`，本机时间）：08:12 唤醒，08:13:45 Wi-Fi 回到 en0，内核记下“outgoing network environment changed on en0”，但之后 53 分钟 Sluice 自己连节点全部失败：先是 `connect to u9.vimovox.com:8443: Network is unreachable (os error 51)`，再是解析节点域名失败（bootstrap DNS 与系统回退都没有应答）。原因是增强模式给自己连接加的“限定 en0 的默认路由”随 Wi-Fi 断开被系统删掉，没有补回；09:07:29 “scoped default route now via 10.152.0.1” 之后立即恢复。守护在这段时间因“无法检测节点出口”拒绝了全部受守护请求，计数照样累加。之前的“联网不可用”修复只折叠了列表里的重复记录，不改计数，也不修路由。
- **为什么没补回**：`sysnet::refresh_pinned`（补路由）只在唤醒时（那时还没有网络，判断为不变）和应用调用 `POST /v1/network/refresh` 时运行；应用的换网恢复在 `Core.networkEnvironmentChanged` 里先要求系统代理指向 Sluice，这台机器只开增强模式、没接管系统代理，于是直接返回，从未请求内核。
- **修复**：内核的网络监视（每 2 秒）在网络变化后、以及每 30 秒检查并补回限定路由（`router.rs` 的 `repair_pinned_route`，换了网卡时写日志并经 live 发 `network` 事件）；`refresh_pinned` 加互斥，唤醒、应用请求和监视不会同时删加同一条路由。应用在增强模式下先问内核再看系统代理，换网卡时只开增强模式也会重启增强模式。守护计数拆开：`blocked` 只算出口不符、协议被拦等真实拒绝，“未检测/检测失败/检测过期”记为 `held`（`guard::held_for_check`，`/v1/guard` 新字段）；桌面卡片的数字和“最近拦截”只显示真实拒绝，另起一行写“N 次因无法验证出口暂停，未放行”，守护页写“共 N 次 · 另有 M 次等待验证出口”。
- **验证**：`cargo test` 676 项、`cargo clippy` 通过（新增 `refusals_waiting_for_an_exit_check_are_counted_apart`）；应用定向 114 项通过。没有在真机上断开 Wi-Fi 复现，也没有打包：已安装的 Sluice（构建 `20261124105309`）仍是旧行为，需要打包安装后验证。
- **桌面卡片**：本轮之前没看。用 `DesktopCardsTests` 渲染和开发版 E2E（新增 `card-guard` / `card-accounts` 截图入口，只读已安装应用的卡片与账号偏好）查看：守护卡片的大数字原先包含检测失败（已改）；账号卡片随后修改（见下一条）。

### 2026-11-24 侧栏、设置窗口、代理服务页、引用关系与 Claude 账号恢复

- **起因**：用户反馈五点：Claude 每次退出再打开都是默认账号；“规则扩展”让侧栏拥挤；代理服务与局域网连接放在设置里是否合理；引用关系窗口有百分号、布局乱、风格与应用不符；设置窗口布局要高级、交互流畅。
- **Claude 账号**：已保存账号是独立的 `--user-data-dir`，从程序坞等处启动的 Claude 没有这个参数，会用默认目录（原有登录）。新增 `ClaudeDesktopRestore`：监听 Claude 启动，按存储锁判断新实例用的是默认目录，且 `claudeDesktop.lastOpened` 是仍存在的已保存账号时，在启动后 20 秒内退出该实例并经 `ClaudeDesktopSwitch` 改开那个账号；Sluice 自己切换时不介入，失败进通知条。`claudeDesktop.restoreLast` 为 false 可关闭（无界面）。
- **侧栏**：`Pane.sections` 改为（活动、请求）、代理（策略、节点、规则、出口守护、代理服务）、工具、扩展；规则集、模块、脚本、重写与解密是 `Pane.rule.children`，在“规则”下以缩进子行显示，箭头展开（`sidebar.expanded`），打开其中一页时自动展开；分组标题点按收起（`sidebar.folded`），收起后保留当前页；行高 36→34。⌘ 数字顺序为父页后紧跟子页。
- **代理服务页**（`ProxyServicePage.swift`，`Pane.service`）：监听端口、局域网共享、认证、允许地址和网关模式都写在配置的 `[General]`，随配置切换，所以从设置窗口移到主窗口一页。主卡显示接入状态，本机代理行可改端口（`Core.saveProxyService` 一次写入局域网键和改动的监听地址），局域网地址逐个可复制，表单直接在页面里填写，页头出现“保存/还原”。设置窗口“网络接管”留一行入口。删除不再使用的 `LanAccessCard`、设置表单和复制按钮。
- **设置窗口**：改为系统设置式布局：左侧 216 pt 分类栏（彩色图标、搜索、三块分组：通用/网络接管，外观/菜单栏与桌面，账户/诊断与反馈），右侧大图标标题和说明，单组的分类不再重复组标题；行高 80→60；开关旁不再显示“已启用/已禁用”；外观用三张窗口缩略图选择；标题栏不显示文字（macOS 15+）。
- **引用关系**：`PolicyFlowLayout` 重写：去掉“规则”列，规则条数记在被选中的方块上（紫色数字，只被兜底选中写“兜底”），名称用 `subscriptionShortLabel` 去掉 `@Sluice%20模板/group/`；出口统一在最后一列，直连、拒绝各一个，节点相同的组共用“N 个节点”方块（说明写来源和第一个节点）；`untangle` 重心法排序减少交叉，第一列保持规则顺序。画布：卡片用 `groupedCard`、分类图标与组类型图标，连线平时浅灰，悬停预览路径、点按固定；顶部搜索、图例和计数。规则与组经 `Core.loadedRulesAndGroups` 同一次 `catalog` 载入（之前组取运行中内核，与文件里的规则可能不是同一份配置，E2E 中即出现过只认出 5 个组）。
- **验证**：`swift build`；全量 `swift test` 746 项只剩已知的 `StoppedProbeTests.testGroupClickDuringNodeProbe…`；新增 `PolicyFlowLayoutTests`、`SidebarOrderTests`、`ClaudeDesktopRestoreTests`。开发版 E2E 附着（新增 `window-settings` 经 `openSettings`、`window-flow` 两个截图入口，`service` 页）截图核对浅色、深色的侧栏、代理服务页、设置窗口各分类、引用关系窗口。未验证：Claude 实际从程序坞启动后的自动改开（需要已保存的第二个账号，没在本机操作）；代理服务页保存端口与局域网设置（E2E 附着在运行中的内核上，保存会重载它，没有点）；悬停高亮只能在真实窗口里看。
- **English**：新增文案写入 `Localization/en.lproj/Localizable.strings`。

### 2026-11-24 打包深色卡片重做后的 Apple 芯片 DMG

- **范围**：用户要求打包；代码为已推送的 `3f2a85b`（深色卡片重做与信息架构调整）。未提升版本号、未发布官网、未安装。
- **产物**：`dist/Sluice-1.0.10-apple-silicon.dmg`，版本 1.0.10，构建号 `20261124105309`，26,068,749 字节，SHA-256 `70adf986…69b6`（同目录 `.dmg.sha256`）。`build-dmg.sh` 默认同时生成了 Intel 与通用包（`dist/Sluice-1.0.10-{intel,universal}.dmg`，覆盖了 11-18 的旧包）。上一份 Apple 芯片包（构建 `20261124071834`）归档为 `dist/archive/Sluice-1.0.10-apple-silicon-20261124071834-f4259d5.dmg`。
- **核对**：`hdiutil verify` 通过；挂载后应用深度严格签名通过，主程序与 Helper 为 arm64，构建号一致；包内英文文案含本次新增的“规则扩展”等条目。

### 2026-11-24 深色卡片重做与信息架构调整（页面、窗口、术语）

- **起因**：用户指出深色只是浅色反色、Token 图表提示被遮挡、智能模板出现两个“默认出口”、桌面卡片拥挤、首页订阅流量布局不分数量、智能配置不能直接导入订阅、规则页和设置页功能堆在一起、侧栏“面板”入口消失、引用关系看不清、节点与订阅的关系不清楚，并要求“设计必须合理、交互顺畅、界面高级美观”，不要把功能挤在一页，术语和标点专业。
- **深色卡片**：哑光石墨色（页面 `0x1C1C1F`、卡片 `0x28282D`），不用玻璃和光晕；每页一张渐变主卡，活动页三张路由卡并排（出站模式青色、当前节点蓝色、系统代理按状态），守护服务和账号卡按品牌色（`HeroTone.brand`）。深色次要文字提到白 72% / 55%。视图读 `colorScheme`，`ThemeRoot` 不再用 `.id` 重建（重建会让侧栏钻到标题栏下）。
- **智能模板**：`resources/templates/smart-{cn,global}.yaml` 按流量来源重分组（默认出口、自动选择、地区组、AI、Telegram、社交媒体、流媒体、Google、开发者、游戏平台、Apple/Microsoft、广告拦截）；`subscription::drop_shadowed_fallback` 在模板的 FINAL 替换本地 FINAL 时去掉本地的同名兜底组，只剩一个“默认出口”。
- **页面与窗口**：规则集、模块、脚本、重写与解密各成侧栏一页（“规则扩展”分组）；设置改为 macOS 设置窗口（`SettingsWindow`，通用、网络、外观、入口与卡片、账户、诊断）；引用关系改为独立窗口 `PolicyFlowWindow`（规则 → 策略 → 成员 → 出口的流向图，点按方块只看上下游）；侧栏底部恢复“面板”和“设置”两行；节点页改为主从布局（左侧来源：全部节点、各订阅、手动添加、链路；选中订阅时右侧是该订阅的详情）。
- **其他**：Token 图表提示画在图内；桌面卡片只显示简要数据，点按打开对应页面；首页订阅流量按 1、2、3、更多分别排版；策略组类型选择改为带说明的列表；新建配置的“使用节点”可直接“添加订阅…”，新订阅自动勾选；规则集页改为一张表（条目、命中、更新、规则与策略），来源与更新时间用中文；重写页空分区收成一行，MITM 状态用徽标；去掉 UI 文案里串联分句的分号，拉丁文与中文之间加空格；补齐英文。
- **验证**：`swift build`；`swift test` 740 项中只有 `StoppedProbeTests`、`CodexWorkerPipeTests` 的进程时序用例失败（在未改动的提交上同样失败，与本次无关）；内核 `cargo test`、`cargo clippy` 在模板改动时通过。开发版 E2E 附着逐页截图核对浅色、深色（活动、策略、节点、规则、规则集、模块、脚本、重写、DNS、请求、守护、账号、配置、新建配置），PageSnapshotTests 覆盖设置窗口各页、流向图、类型列表、订阅流量各数量和 Token 提示。未推送、未打包。

### 2026-11-24 打包两种外观定型后的 Apple 芯片 DMG

- **范围**：用户要求先打包查看；代码为本地 `f4259d5`（浅色清澈、深色深色卡片），尚未推送；未提升版本号、未发布官网、未安装。
- **产物**：`dist/Sluice-1.0.10-apple-silicon.dmg`，版本 1.0.10，构建号 `20261124071834`，25,893,272 字节，SHA-256 `ed9a3d17…7e19`（同目录 `.dmg.sha256`）。上一份（含旧“极光”风格，构建 `20261124052026`）归档为 `dist/archive/Sluice-1.0.10-apple-silicon-20261124052026-b23a8ff.dmg`。
- **核对**：`hdiutil verify` 通过；挂载后应用深度严格签名通过，主应用、Helper、内核、菜单栏均为 arm64，主程序与构建产物一致；授权公钥与官网一致，Sparkle 公钥未变；包内含新外观说明文案，不再含“界面风格”选项；Helper 含 `lo0` 回环放行。

### 2026-11-24 两种外观定型：浅色清澈、深色深色卡片

- **决定**：用户看过单一主色的极光后仍不满意（“液态玻璃完全没有了，只有背景贴了一层颜色”），确定“浅色为清澈，深色为深色卡片，只保留这两种”。
- **做法**：`InterfaceTheme.current` 改为按应用实际外观计算（深色即深色卡片），`themeRoot()` 把“外观”设置同时应用到 `NSApp.appearance`，并在外观变化时重绘；删除“界面风格”设置项和存储键。`DS.dynamic` 的极光色只在深色下生效（浅色恒为清澈）。撤掉极光背景光晕与磨砂卡片：两种外观的卡片都是实色，侧栏恢复为系统液态玻璃上的薄页面色。深色卡片保留：近黑页面、深灰卡片、每页一张渐变主卡（紫色，状态卡按状态着色）、主色淡底图标、冷色系图表。删除不再使用的页面色调、图标调色板与 `AuroraBackdrop`，`ThemeTests` 改为验证外观决定风格。
- **验证**：`swift build`；定向测试 65 项（主题、桌面卡片、延迟、页面快照、布局、Token、设置、本地化；1 项跳过）通过。开发版截图核对深色的活动、策略、守护、账号切换、请求与浅色活动页。E2E 截图用 `cacheDisplay` 绘制，系统液态玻璃（侧栏、工具栏）的透明效果截不出来，需要在真实窗口里看。

### 2026-11-24 极光风格收敛：单一主色、磨砂卡片（已被上一条取代）

- **起因**：用户认为极光只是给个别图标和卡片加色，随后明确要求“不要简单堆砌颜色，信息都显示不清了”。逐页用开发版（E2E 附着、`SLUICE_THEME` / `SLUICE_APPEARANCE`）实机截图浅色、深色核对。
- **做法**：极光只用靛紫一个色系加状态色。`AuroraBackdrop` 作为窗口与侧栏背景（顶部两道同色系柔光）；`CardSurface` 在极光下为磨砂玻璃（材质 + 半透明表面 + 亮顶边 + 偏紫柔影）；侧栏两种风格都是线性图标，极光当前页为磨砂白底、图标填充为主色（撤掉渐变胶囊和曾短暂试过的彩色方块）；`ThemedGlyph` 改为主色淡底，非状态的类别色并入主色；设置分组图标不着色；图表系列与上传色改为冷色系；策略页“出站”卡改为紫色主卡（路径终点为白色胶囊）；配置说明卡与账号桌面卡片统一为紫色（原蓝、绿、橙会被误读为状态）；`GlassSegmented`、`CardTag`、`TokenAmount` 与桌面卡片文字在主卡上改为白色（`heroPrimary` / `heroSecondary`）。两种风格的延迟数字改为正文色，状态只在圆点上，失败标红；分级阈值不变。清澈的外观除延迟数字外不变。
- **验证**：`swift build`；定向测试 123 项（主题、桌面卡片、延迟、页面快照、布局、Token、节点库、配置、本地化；2 项跳过）通过。实机截图：极光浅色的活动、策略、请求、节点、规则、守护、配置、账号切换、设置、新建配置；极光深色的活动、策略、请求、守护、账号切换、节点、日志、设置；清澈浅色活动、策略与深色活动。桌面卡片经 `DesktopCardsTests` 渲染（极光）。没有打包、安装或推送。

### 2026-11-24 打包含双界面风格的 Apple 芯片 DMG

- **范围**：按用户要求推送 `main`（`b23a8ff`）并只打 Apple 芯片包；未提升版本号、未发布官网或更新源、未安装。
- **产物**：`dist/Sluice-1.0.10-apple-silicon.dmg`，版本 1.0.10，构建号 `20261124052026`，25,887,517 字节，SHA-256 在同目录 `.dmg.sha256`。上一份包（构建 `20261124045626`，含 11-23 界面整改、不含界面风格）归档为 `dist/archive/Sluice-1.0.10-apple-silicon-20261124045626-0e379ac.dmg`。
- **核对**：`hdiutil verify` 通过；只读挂载后应用深度严格签名通过，主应用、Helper、内核、菜单栏均为 arm64，包内主程序与构建产物一致，英文文案含“Aurora”；授权公钥与官网 `/api/v1/license/public-key` 返回的一致。

### 2026-11-24 双界面风格：清澈与极光

- **需求**：按参考的 iOS 记账应用（深色底、饱和渐变卡片、彩色图标）重新设计，原蓝白界面保留，设置里切换；用户随后要求名称更有质感、彩色风格也要有浅色。
- **实现**：`Theme.swift`（`InterfaceTheme`、`themeRoot`、`HeroCard` / `HeroTone`、`onHero`、`ThemedGlyph`）；`DS.dynamic` 增加 `vivid: (light, dark)`，为页面、卡片、弹窗、输入框、控件、选中态、墨色、强调色、状态色、图表色和按钮渐变给出极光的浅色和深色值（浅色淡紫白底配白卡，深色近黑底配深灰卡，强调色靛紫）。渐变主卡用在活动页状态、出口守护状态、配置说明卡、Token 总量；`IconTile`、卡片标题、活动页事实行、IP 与链路卡片图标改为彩色圆角方块；侧栏当前页为渐变胶囊；新建配置的已选类型卡为渐变；桌面卡片中守护卡整卡按状态着色，账号卡两服务各一块彩色卡，`QuotaRing` / `QuotaLine` 在卡上变白。卡内控件、主按钮、状态圆、配置徽标按 `onHero` 变成白色玻璃或白色。清澈风格的外观不变。
- **验证**：`swift build`；定向测试 241 项（3 项跳过）只剩已知 `StoppedProbeTests`；新增 `ThemeTests`。开发版以 E2E 附着模式分别用 `SLUICE_THEME` / `SLUICE_APPEARANCE` 截图核对极光浅色与深色的活动、守护、配置、设置、账号切换、节点、新建配置，以及清澈浅色的活动、设置；`DesktopCardsTests` 在两种风格下渲染并检查卡片放得下。测试窗口里桌面卡片的次级灰字按浅色解析，应用中卡内按深色解析（已在主窗口主卡上确认），桌面卡片本身没有在真实桌面上截图。

### 2026-11-24 打包界面整改后的 Apple 芯片 DMG

- **范围**：按用户明确要求只打 Apple 芯片包，代码为已推送的 `0e379ac`（界面与功能整改）；未提升版本号、未发布官网或部署服务器。
- **产物**：`dist/Sluice-1.0.10-apple-silicon.dmg`，版本 1.0.10，构建号 `20261124045626`，25,841,296 字节，SHA-256 `f043454f…278a`（同目录 `.dmg.sha256`）。上一版（回退界面，构建 `20261123145732`）归档为 `dist/archive/Sluice-1.0.10-apple-silicon-20261123145732-8108689.dmg`。
- **验证**：`hdiutil verify` 通过；只读挂载后应用深度严格签名通过（ad-hoc）；主应用、Helper、内核、菜单栏均为 arm64，主程序与构建产物一致；授权公钥与官网 `/api/v1/license/public-key` 和上一版一致，Sparkle 公钥与 `resources/sparkle-public-key.txt` 一致；Helper 含 `lo0` 回环放行，主程序含新界面文案。未安装、未重启应用、未改动当前网络；Intel / 通用包仍是 11-18 的旧包。

### 2026-11-19 – 2026-11-23 的记录（摘要）

每条只留标题和第一句；全文见 `git show ff03f7e:docs/development.md`。

- **2026-11-23 界面与功能整改（请求图标、配置、Token、桌面卡片）**：用户列出九类问题：请求图标错误、智能配置不能选节点、新建配置窗口难看且切换跳动、侧栏配置按钮不协调、托管智能配置说不清、节点库文本编辑的用途、全量界面核查、按 Apple 最新设计、桌面卡片和 Token 展示向参考…
- **2026-11-23 重新打包回退界面的 Apple 芯片 DMG**：按用户明确要求提交、推送和打 Apple 芯片包。
- **2026-11-23 回退整体界面改版，保留问题修复**：按用户要求，以改版前 `6e8ee25` 为基线恢复侧栏分组、配置创建 / 切换、节点页、配置页与其他主 / 二级页面、弹窗、按钮、间距、表面和动效。
- **2026-11-23 提交推送与 Apple 芯片 DMG**：按用户明确要求，将回环保护修复、配置与节点选择流程、全局界面重构和联网可用性提示一起提交并推送到 `main`，仅打 Apple 芯片安装包
- **2026-11-23 联网可用性与守护重复提示**：用户明确为 Wi-Fi 仍连接但网络不能用时不断出现拦截提示。
- **2026-11-23 配置流程与全局界面重构**：`NewProfileSheet` 分成“配置方式 / 使用节点”，默认自定义并复制推荐规则，也可选空白或智能托管
- **2026-11-23 修复断网保护误拦本机通信**：Gemini 的 Google 登录成功后，`localhost` 回调超时
- **2026-11-22 客户端界面整改**：用户反馈客户端布局、显示、交互和入口有很大问题。
- **2026-11-22 DNS、重写与配置列表编辑入口（codex）**：`DNSView.swift` 拆出缓存标签并限制少量记录的表格高度
- **2026-11-22 延后发现修复（codex 分批）与 S01、W01 补审**：codex 额度恢复后补跑 S01、W01 审查，然后按区域分三批交给 codex 修改（说明在 `.codex-brief/fix/`：`COMMON.md` 统一规则，`APP.md`、`KERNEL.md`、`…
- **2026-11-22 Claude 桌面账号额度提醒与一键切换**：参考 claude-swap 的自动切换选号规则（不移植其命令行凭据替换），给 Claude 桌面账号加额度提醒。
- **2026-11-22 分片审查：28 片中 26 片的发现已核实并处理**：按 `.codex-brief/review/shards.txt` 分 28 片，由 codex 并行只读审查（只报问题不改代码），每片要求逐文件读完并附覆盖表。
- **2026-11-21 Third resume：继续逐区审查（进行中）**：完整读取 ActivityView、TrafficStats/View、SubscriptionTraffic、IPInfoView、ProxyChainView
- **2026-11-21 Second resume：授权流水、菜单身份与恢复安全（未全量完成）**：按 coordinator note 跳过已完成的决定 1
- **2026-11-21 系统审查：恢复遗留修改与稳定性修复（未全量完成）**：先恢复 Resume notes 的 stash，修好服务器编译并提交 HTTP 导出/Token 计数与订单事务
- **2026-11-21 脚本阶段 5：使用说明与规划同步**：第 7 节加入六种脚本的配置、输入/输出、正文处理、接口、限制和 API
- **2026-11-21 脚本阶段 4：集成、边界和构建验证**：补充原创兼容夹具和内存 origin/控制 API 测试。
- **2026-11-21 脚本应用页与通知**：`Scripts.swift` / `ScriptsView.swift` 在“规则”增加“脚本”标签，显示类型、触发条件、来源/哈希、上次执行与错误，配置和全局开关写回配置，模块脚本提供本次内核的开关（热重载保留）
- **2026-11-21 脚本阶段 2：规则、DNS、事件和定时任务**：`Matcher::Script` 与每次决策缓存、`requires-resolve`，Host DNS 脚本与可选 TTL 缓存，内部/引导/节点域名解析跳过脚本
- **2026-11-21 脚本阶段 0/1：执行宿主与 HTTP 钩子**：`src/script/` 引入 QuickJS-NG（rquickjs），两个工作线程、256 项有界队列、每次新 Context、字节码缓存、强制时限与内存/栈限制
- **2026-11-21 无用代码与文案清理、审查遗留的测试回归**：应用里没有任何调用的 `ApplicationRequestPicker.swift`、`AppEvents.hasItems`、`splitRate`/`splitBytes`、`DS.accentFill`、`M…
- **2026-11-21 服务端订单：报价时效与待付上限（审查遗留决定 1）**：待付订单的报价 24 小时内有效，过期后状态改为 `expired`，不能再确认付款
- **2026-11-21 规划 C：策略编辑器**：批量编辑（多选、批量改、删、上下移）在 `StructuredConfigEditors` 里已经有。
- **2026-11-21 规划 C：局域网连接与网关模式**：`[General]` 新键 `allow-lan`（解析时把 HTTP、SOCKS5 监听的主机改成 0.0.0.0）、`lan-auth = user:password`、`lan-allowed-ips`、`g…
- **2026-11-21 规划 C：规则集管理**：内核的 `RuleSet` 记下每次载入的结果（`SetStatus`：更新时间、条目数、来自文件/网络/缓存、失败原因）和命中次数（`Router::eval` 里规则集或 GEOSITE 命中时加一）。
- **2026-11-21 规划 C：模块（Module）**：内核 `src/module.rs`：配置的 `[Module]` 行（`名称 = 路径或地址, enabled, argument, update-interval`）解析进 `Config::modules`
- **2026-11-21 规划 B：mieru**：`src/mieru.rs`，按 mieru 的协议文档和 `pkg/protocol` 写的 TCP 客户端：密钥 `PBKDF2-HMAC-SHA256(SHA256(密码‖0‖用户名), SHA256(按 2 …
- **2026-11-21 规划 B：Hysteria 的 Brutal 拥塞控制**：`src/brutal.rs` 是 quinn 的拥塞控制器，按 Hysteria 的算法：窗口 = 速率 × 平滑 RTT × 2 ÷ 确认率，确认率取最近 5 个一秒槽里确认与丢失的包数，样本不足 50 时为 1…
- **2026-11-21 规划 B：juicity**：`src/juicity.rs`，按参考客户端（daeuniverse/outbound）实现：QUIC（TLS 1.3，ALPN `h3`，拥塞控制 bbr/cubic/new_reno），每条连接在单向流上发一次…
- **2026-11-21 规划 B：sing-mux 多路复用**：`src/singmux.rs`。
- **2026-11-21 节点库改造第 8 步：验证**：新增只在设置 `SLUICE_MIGRATION_SAMPLE=<profiles 目录>` 时运行的 `NodeLibraryMigrationCoreTests.testARealProfilesFolderMo…
- **2026-11-21 节点库改造第 6 步：删除过时代码、节点级对照**：内核删除订阅库第一版（`resolve_library`、`LIBRARY_FILE`）和 `import-profile` 命令
- **2026-11-21 节点库改造第 5 步：升级迁移**：升级后首次启动时，把每份配置自己的订阅、手动节点、只由节点组成的链路、旧式 `policy-path` 组和订阅库第一版的引用移进节点库
- **2026-11-21 节点库改造第 4 步（4.6）：英文文案**：第 4 步新增的界面文案补了 90 条英文（`Localization/en.lproj/Localizable.strings`，`plutil -lint` 通过）。
- **2026-11-21 节点库改造第 4 步（4.5）：首页、命令面板、入口**：首页订阅流量卡片按紧急程度排序（过期或用完 → 一周内到期或用了九成 → 其余按今日流量），不列模板（`SubscriptionStatus.urgency`、`SubscriptionTrafficLedger.s…
- **2026-11-21 节点库改造第 4 步（4.4）：智能配置的节点范围**：配置列表里智能配置的菜单多了“节点范围…”（`NodeScopeSheet`）：默认“使用全部节点”，关掉后用 `NodeChecklist` 按订阅分组勾选，整组勾选写 `subscription =`，单个订阅节…
- **2026-11-21 节点库改造第 4 步（4.3）：新建配置**：新建配置窗口改为“自定义配置”（默认）和“智能配置（新手）”。
- **2026-11-21 节点库改造第 4 步（4.1、4.2）：节点页和添加流程**：节点页和订阅页改用节点库
- **2026-11-20 节点库改造第 3 步：应用数据层**：`NodeLibrary.swift` 的纯函数（名称、添加、改名、删除及影响分析）和 `Core` 上的操作（添加订阅、添加粘贴的节点、跨配置改名和删除、影响分析）
- **2026-11-20 节点库改造第 2 步：导入只取节点**：完整配置订阅的 `proxy-providers` 节点算在这一条订阅名下（不再拆成多条订阅），provider 用不了时记进跳过清单
- **2026-11-20 节点库改造第 1 步：内核节点库**：内核读 `nodes.library`（订阅、手动节点、链路），合并进每份配置并检查和配置里的名称冲突
- **2026-11-20 产品定位与节点库设计**：专业网络代理软件，自定义配置是主线，智能配置是新手兼容选项。
- **2026-11-20 订阅库补全**：库订阅可以改名，所有使用它的配置里的引用、策略组、规则和节点选择一起改
- **2026-11-20 订阅库**：配置目录里的 `subscriptions.library` 保存订阅来源（地址、User-Agent、更新间隔）
- **2026-11-20 AI 组全香港时的提示、Hysteria v1**：订阅里只有香港节点时，模板的 AI 组只剩“默认出口”。
- **2026-11-20 订阅里无法使用的节点可见并上报**：用一份 33 条的测试订阅（含提示节点、各地区、倍率、Hysteria v1、smux、mieru）跑智能配置，分组和倍率都正确，但 3 个不支持的节点被悄悄丢掉，`warnings` 为空，界面上也看不到。
- **2026-11-20 mihomo 对照接进 CI**：模板清单 `scripts/ci/import-compat-corpus.json`（上次的 16 份，取各仓库分支最新版）和下载脚本 `fetch_compat_corpus.py`。
- **2026-11-19 配置导入重构、智能配置与侧栏调整**：Clash/mihomo 导入支持合并键、只有 provider 的配置、`proxy-providers` 转订阅、`include-all`/`filter`/`exclude-filter`/`exclude-type`（零宽断言用 `…
