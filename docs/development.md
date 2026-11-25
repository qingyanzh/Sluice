# 开发进度与规划

开始新的开发前先读这份文档：它记录做完了什么、现在到哪一步、接下来做什么，以及验证方法和本机环境的坑。每次开发结束时更新它（“开发记录”加一条，“当前状态”“规划”按实际情况改），这样新会话不需要回看对话历史。

用户可见的行为写在 `user-guide.md` 和 `README.md`，测试用例写在 `test-matrix.md`；这里只写进度、规划和开发时需要知道的背景。

## 当前状态

- **分支 `fix/offline-review-items` 新的未提交改动（2026-11-25）**：内核降权第 1–3 步（`src/privileged.rs`、`sluice netops`、`run --privileged-fd`）；`AccountUsageRefreshTests` 改用隔离的文件夹布局后通过；4 小时长跑进行中。见同日开发记录。
- **分支 `fix/offline-review-items`（2026-11-25，未推送、未合并到 `main`、未打包）**：基于 `main` 的 `0cf6988`，五个提交：`97e2850` 不需真机的遗留项（NE 三项、同网卡换网 DNS、HTTP/3 上传、StoppedProbe 与回归测试）；`5cd6f66` MITM 宽泛通配写入可见的常见 API 排除项；`836fdc7` 对照 Surge 取舍后的功能（系统代理例外、拒绝空响应、节点 `interface=`/`block-quic=`、模块逐行忽略、`sluice://` 链接、DoH3、局域网设备、脚本沙盒子进程）；`e4f275c` 规划 G 第 1、2 部分；`36a70ab` 规划 G 第 3、4 部分。全部有测试，未在真机验证（见下一条）。
- **网络保护改动（`6aa7e2c`，已在 `main` 并推送，未发布）**：root 内核按配置所属用户解析 MITM 证书等路径；断网保护只由用户操作解除、启动失败时保持开启、只放行 Helper 内核自己的 utun、其他代理软件运行时也开启；被其他程序抢走系统代理或路由时立即夺回并说明是谁；应用崩溃时 Helper 保留内核和系统代理，重新打开后接管；守护记录分开保存真实拒绝与等待验证。Helper 协议升到 7。邮件守护“异常/无数据”原因未确认。
- **需真机确认（本机按约定不开代理、不碰 Helper）**：Helper 协议 7 的网络保护（T-80、T-81、T-82）；NE 隧道重启、配置路径同步、外部断开检测；同网卡换网 DNS 跟随；系统代理例外（需新 Helper）；脚本子进程能否进入沙盒（本机任何程序进入命名沙盒都被 SIGKILL，看“内核实际状态”里脚本是否为“沙盒子进程”）；网关模式与局域网设备；24–72 小时长跑（目前只跑过 3 分钟）。
- **测试**：内核 703 项通过；Swift 全量此前约 787 项通过，`AccountUsageRefreshTests` 的已知失败已修（原因是测试读了本机真实的 Claude 文件夹布局）。
- **正式版本 2.0.1（2026-11-24 已发布）**：`Cargo.toml`、应用、内核与 Tunnel 版本一致；Apple 芯片、Intel、通用 DMG 共用构建号 `20261124155039`，官网、三个 Sparkle 更新源和两份带 Ed25519 签名的智能配置模板均已上线。运行代码发布提交 `4e38056`，基于 GitHub `27a8767`，包含此前未发布的开发成果。
- **发布内容**：全局节点库与升级迁移、自定义配置主线、智能配置托管、脚本与模块、协议与审查修复；最新主侧栏与高级配置窗口、独立设置窗口、墨蓝石板深色外观、增强模式换网路由自愈、守护等待验证计数拆分、账号卡片和 Claude 账号恢复都已进入安装包。旧开发记录中的“未提交/未打包/未发布”描述当时状态，不再代表当前官网。
- **网关与账户服务**：两个 Linux release 二进制已更新，数据库从 schema 10 升到 13；副本和停机前最新快照均验证原账户、授权、订单、设备、会话及试用记录逐字段保留，完整性和外键正常，授权公钥未变。服务、守护 ETag/304、权限边界和公网下载验证通过，服务日志无新增错误。部署前清理约 481 MiB 旧编译缓存；备份 `/root/sluice-upgrade-backups/release-2.0.1.0fxezcno`（含停机前快照、迁移后快照与回滚二进制）。
- **本次验证**：内核全量 676 项通过、1 项忽略，内核与服务端 Clippy 通过；服务器 31 项单元测试和 36 项 API 流程测试通过；网站 10 项测试通过。Swift 全量仍只有已记录的 `StoppedProbeTests.testGroupClickDuringNodeProbeIsQueuedAndRepeatedClicksMakeFreshRequests` 失败，单独重跑同样失败；排除该项后主应用执行 745 项、12 项按条件跳过、0 失败。三个 DMG 的镜像、代码签名、架构、版本、授权公钥、Ed25519 更新签名与校验和均核对；模板签名与公网缓存策略通过；公网完整下载 Apple 芯片包 13.56 秒且 SHA-256 一致。
- **仍待真实环境验收**：当前 Mac 未由本任务安装新包，Helper 回环规则、换网/唤醒、真实账号切换、脚本/协议独立服务端互通、NE 和 TUN 的真机边界仍按测试矩阵执行；不为验收切断当前工作网络。线上账号扩展下载源仍独立发布，DMG 附带本次构建的两个账号扩展。GitHub `CI` 仍为手动停用状态，本次未把本地检查当作 CI 或真机验收。
- **审查与后续规划**：A、B、C 已实现；28 个分片的发现已核实处理。2026-11-25 起不需真机的遗留项（NE 三项、K04-05、K14-01 HTTP/3、四个回归测试、A08-02、StoppedProbe）已修复并有测试，`.codex-brief/review/deferred.md` 只剩需要真机或真实服务端验证的条目。规划 F 已完成；规划 G 只剩内核降权第 4、5 步（Helper 启动 netops 与真机验证）和长跑结论，支付回调暂缓；规划 D 的 CI 重启、真机验收与签名公证由用户决定暂缓。不另建进度报告。改造前实现与迁移背景见下方“关键设计”。

## 产品定位（2026-11-20 定）

- Sluice 是**功能强大的专业网络代理软件**。主线是**自定义配置**：策略组、规则、DNS、MITM、重写等能力要完整、专业，按专业用户的需要来做。
- **智能配置是给新手的兼容选项**：规则由 Sluice 托管、随模板更新，可以取消托管，取消后就是一份自定义配置。新功能先保证自定义配置完整，智能配置只要能用、不出错。
- **导入只取节点**：不论导入什么，只得到节点；配置的分流规则都在 Sluice 里写。
- **节点全局共享**：订阅、手动节点和链路属于整个应用，不属于某份配置；配置只决定怎么分流。

## 关键设计（改动前先看）

### 授权流水与本地通信边界

- `server/src/entitlement.rs`：只追加 baseline、purchase、admin、extension、refund；`licenses` 是事务内重放的投影。退款跳过相应购买，保留其余购买的原 plan/mode/付款时间；管理员绝对授权编辑在其流水位置生效，批量延长是相对操作。旧快照只有前后链与当前权益一致时才转成可退款流水；无法证明的保持当前授权并标 `manual_review`，后台隐藏自动退款操作。原有 `prev_*` 仅供历史详情，不再用于退款恢复。
- `MenuBridgeProtocol.swift`、`MenuPeerIdentity.swift`、`SluiceMenuIPC`：请求/回复都按内核 audit trailer 取 PID，经 `proc_pidpath` 与 audit-token 绑定的 SecCode 校验同一外层 Sluice 包；带 Team ID 的构建还要求同团队且签名有效。重连需要通过校验的 ping 回复，不能仅凭端口名字隐藏回退图标。共用常用 run-loop 模式保持菜单展开时刷新；单消息最多 2 MiB，发送/回复有超时。
- 特权 DNS journal/锁不接受链接、非当前有效用户所有、可由组/他人写入或非普通文件，备份最多 1 MiB；内核完整写入后不覆盖发布。Helper 暂存上限 512 MiB，复制过程中尺寸变化则拒绝。`tunnel_ffi` 到工作线程退出前保持 stopping，并发 stop 等待且不误停下一代。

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

### JavaScript 脚本（已实现）

- `src/script/`：两个工作线程、256 项有界等待队列；每次新 Context，异常/超时/内存/取消或残余 pending job 后重建 Runtime。普通 32 MiB、NE 16 MiB，栈 512 KiB；每 worker 最多约 4 MiB 的内存字节码缓存，按路径和 BLAKE3 键控，源码用 Arc 共用，不加载外部字节码。`ScriptExecutor` 是之后替换为进程宿主的边界，目前仍在内核进程内执行。
- HTTP 处理在 `mitm_script.rs`：URL/Map Local → 请求脚本 → 头/正文重写 → 路由；响应脚本 → 响应头/正文重写。超限响应重接已读帧和剩余流，保留原始编码；脚本返回的非法补丁原子回退。显式 abort 用服务错误关闭 HTTP/HTTP3，并保留 `HttpExchange.scripts`。
- `$httpClient` 先解析/校验目标与每次重定向，保留原域名参与分流，用任务内 pin 把实际连接固定到校验过的 IP；显式策略先经 `Router::resolve`。`ConnInfo.internal`、script::INTERNAL 与 DNS BOOTSTRAP/PROXY_ENDPOINT 一起阻止重入。测试出站流在 cfg(test) 下替换成 duplex，不能用于生产。
- 持久化按脚本路径隔离，使用 profile-owner 的资源缓存写入机制；一个执行里的写入在结束时合并原子保存。通知跨 router 热重载保留最近五十条，应用连接与隐藏窗口补取共用 ID 去重；应用退出后不依赖 osascript。cron 绑定 router 的停止令牌，用本地墙钟跳过睡眠错过的触发。
- 应用 `Scripts.swift` / `ScriptsView.swift`；配置开关写回配置，模块脚本开关只在内核运行期间继承。有限的 `$sluice`/`$surge`/`$httpAPI` 范围以用户指南第 7 节为准。

### 节点库与配置（改造目标）

**存储**
- **节点库** `nodes.library`：在配置目录里，所有配置共用，只由应用写入；内核（普通进程、Helper 的 root 进程、系统扩展）只读。三段：
  - `[Subscription]`：订阅（地址、名称、User-Agent、更新间隔、全局节点过滤）。一条订阅由地址加 User-Agent 识别。
  - `[Proxy]`：手动添加的节点。
  - `[Proxy Group]`：只允许 `relay`（链路），每一跳都是节点（订阅节点、手动节点或另一条链路）。
- **配置文件**：只有本机设置（监听、DNS、增强模式等仍每份配置各一套）、策略组、规则，以及 DNS、MITM、重写等配置级功能。
  - 智能配置另有模板来源行（`template=true`，即“托管”标志）和可选的 `[Node Scope]`：`subscription = <订阅>`（整条，新节点自动加入）、`node = <协议>|<地址>|<端口>`（单个订阅节点，按服务器身份）、`node = <名称>`（手动节点或链路）。没有 `[Node Scope]` 就是全部节点。
  - 前置节点由策略组来选的链路，写成自定义配置里的 `relay` 策略组，只属于这份配置。
- **名称**：订阅、手动节点、链路的名称全局唯一，并且不能和任何配置里的策略组重名。应用在添加和改名时检查全部配置；内核载入时遇到冲突就报错并写明是哪两个名字，不做取舍。模板组带 `@Sluice 模板/group/` 前缀，不参与冲突。
- 这几天写在 `main` 上、没有发布过的 `subscriptions.library`，迁移时并入 `nodes.library` 后删除。

**内核**
- 载入顺序：读配置 → 合并节点库（并检查名称）→ 展开订阅 → 智能配置展开模板（模板里的“全部”指节点范围内的节点）→ 建路由。三个进程入口和 `catalog`、`nodes`、`route` 等命令都走 `reload::build_inner` 这一条路。
- 引用：`@订阅/节点`、`use=订阅`、手动节点和链路直接写名称；`use=*` 是全局全部节点（订阅节点、手动节点、链路）。
- 实现：`subscription::merge_node_library`（`reload::build_inner`、`catalog`、`nodes` 三处调用）、`node_library`（只许三段、只许 relay、链路每跳都是节点）、`AllNodes`（按订阅、手动节点、链路的顺序列出范围内的全部节点，链路按最后一跳描述，用来过滤和归地区）、`Config::node_scope` / `library_chains` / `node_scope_missing`。模板的 `include-all-providers` 和 `use=*` 都展开成 `ALL_NODES`。导入时为 `dialer-proxy` 生成的链路才会顶替对应节点出现在组里（链路名就是节点名），节点库的链路和配置里自己写的 `relay` 组不会。
- 模板组的 `include-all-providers` 扩展为节点范围内的全部节点，手动节点和链路也算；地区先看已确认的出口，没有再按名称；链路按最后一跳。勾选过、但已从订阅里消失的节点忽略，数量报给应用用来提示。
- 运行中的内核载入全部订阅，每条按自己的间隔后台更新；`/v1/subscriptions` 返回全部订阅。下载缓存按地址和 User-Agent 共用（已是这样）。
- **导入只取节点**：节点列表、分享链接、Clash 或 mihomo YAML、Surge、sing-box 都只解析节点。完整配置取 `proxies` 和 `proxy-providers` 的节点，provider 的节点算在这条订阅名下（内部引用 `@订阅/provider名/节点`，界面显示原名），载入时下载，不变成单独的订阅。`dialer-proxy` 指向同来源的节点时生成链路节点，指向来源里的策略组时跳过并写明原因。参数分级规则不变。CLI：`sluice import-nodes <来源>` 取代 `import-profile`；`detach-profile` 只用于智能配置取消托管；`smart-profile` 不再需要订阅参数。
- 实现（第 2 步）：订阅载入时，完整配置的 provider 由 `provider_nodes` 下载并注册为 `@订阅/<provider>%2F<节点>`（`SubscriptionNode.name` 仍是原名），不跟随 provider 自己的 provider；`apply_dialers` 把 `dialer-proxy` 变成订阅内的链路：`@订阅/节点` 成为 `relay`（前置在先），节点本身改名为 `@订阅/节点#direct`，前置不是本来源的节点（是来源的策略组）或成环时跳过并写明原因。以前普通订阅里的 `dialer-proxy` 会被忽略、节点直连，这是一个已修的正确性问题。粘贴的节点由 `subscription::manual_nodes`（CLI `import-nodes <文件|->`，输出 JSON）转成节点库的 `[Proxy]` 行和链路，节点本身保留为“名称 直连”，名称去掉 `=`、`,` 并去重，重名时链路的前置指第一个。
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

- 实现（第 3 步）：`NodeLibrary.swift`。纯函数部分：`contents`、`takenNames` / `nameProblem`（名称对节点库和所有配置的策略组、配置自带的节点和订阅都唯一）、`addingSubscription`（地址加 User-Agent 相同就用已有的）、`addingNodes`（重名加编号，链路跟着改跳）、`editing`（配置里的组成员、`use=`、subnet 的网络策略、规则、`[Node Scope]`）、`editingLibrary`（定义和链路的跳）、`impact`（受影响的组、会变空的组，以及挡住删除的规则和网络策略）、`chains(through:)`。`Core` 扩展：`addLibrarySubscription`、`addManualNodes`（经 `sluice import-nodes`）、`renameLibraryItem`（全部配置一起改，任何一份保存失败就全部撤回）、`removeLibraryItem`（规则、网络策略或链路还在用时拒绝，请用户先改）、`libraryImpact`；`Core.saveProfileText(_:_:expected:choices:)` 保存一份配置并按映射迁移已选节点（当前配置经内核校验并重载，其他直接写文件）。
- 删除时，规则、subnet 组的网络策略直接用到它就拒绝，不会替用户删规则或改路由；组里的成员和 `use=` 会被去掉，变空的组在确认时单独列出。

**升级迁移**（一次性，升级后首次启动时自动进行）

- 实现（第 5 步）：`NodeLibraryMigration.swift`。纯函数 `NodeLibraryMigration.migrate(profiles:library:legacyLibrary:reserved:)` 算出新节点库、每份配置的新文本、改名映射（迁移已选节点用）、给用户的说明和要内核解析的范围请求；`Core.migrateToNodeLibraryIfNeeded`（`MainView` 启动时、自动启动之前调用，E2E 不跑）做备份、对跟随型完整导入跑 `detach-profile`、调用纯函数、用 `sluice check --structure` 检查每份配置（含没迁移的那些，不通过的也不迁移并重新计算）、用 `sluice nodes` 把智能配置的过滤结果钉进节点范围、写文件、迁移选择、删除旧的 `subscriptions.library`，结果存为 `NodeLibraryMigrationReport`（偏好设置 `nodeLibrary.migration.v1`）。`restoreNodeLibraryBackup` 30 天内从备份恢复；`convertKeepingLocalRules` 把“需要处理”的配置去掉来源的组和规则后迁移。
- 名称规则补充：迁移时没动的配置，它自己的订阅、节点和组的名字都保留（`ownNames` 进 `reserved`），节点库不占用，否则它会因为重名载不进来。
- 内核补充（第 5 步）：节点库里的订阅下载失败，只记为这条订阅的错误（`last_error`），即使是严格检查也不让配置载入失败（`Config::library_subscriptions`）；配置自己写的订阅仍然严格。否则一个坏订阅会让所有配置都保存不了。

1. 触发：任何配置里还有订阅、手动节点、链路、旧式 `policy-path` 组或跟随型完整导入，或存在 `subscriptions.library`。
2. 备份：全部配置、选择文件、出口地区文件、旧订阅库复制到 `<配置目录>/.backup-<时间>/`。
3. 跟随型完整导入：用缓存里最后一次下载的来源停止跟随，转成自定义配置，来源留作订阅。转不了的（没下载过、sing-box、解析失败）文件不动，标“需要处理”并写明原因，可选“只保留本地组和规则转为自定义”或删除。
4. 订阅进节点库，地址加 User-Agent 相同的合并；名称取第一次出现的，冲突加编号，各配置的引用、节点范围和选择跟着改。同一地址在不同配置的过滤不同时，节点库不放过滤，自定义配置里 `use=` 它的组加等价 `node-filter`，智能配置把过滤结果写成单节点范围。
5. 手动节点进节点库，定义相同的合并，同名不同定义的改为“名称（配置名）”。每跳都是节点的链路进节点库，含策略组的留在原配置作策略组。
6. 旧式 `组 = select, policy-path=…` 拆成一条订阅（“组名 订阅”，冲突加编号）和 `use=` 它的组，组名和参数不变。
7. 智能配置：节点库全部内容正好是它原来用的，设为全部节点；否则把原来用的整条订阅写进节点范围。
8. 校验：每份迁移后的配置经内核检查，并对一组目标域名比较迁移前后的路由判断；不一致或检查失败的，那份从备份恢复并标“需要处理”。
9. 完成后发一条通知，列出合并、改名和需要处理的配置；节点页菜单 30 天内可“恢复到升级前”。

**删除**：导入完整配置窗口、跟随来源与“完整导入”类型；订阅库第一版的引用写法、存入开关、移入、合并、撤销和窗口；外部来源的托管展开（`import-groups`、`SUBSCRIPTION-RULES` 只留给 Sluice 模板）；完整导入时转换 Surge、sing-box 的组、规则、DNS、重写、MITM 的代码（`singbox_profile.rs` 和 `profile_import.rs` 的对应部分）；`= library` 引用；只比较组和规则的 `import_compat.py`、基线和每周工作流（改为节点级对照）。

**会被用户察觉的行为变化**：完整导入不再跟随来源更新组和规则；所有订阅都在后台更新。写进迁移通知和发布说明。

### 现有实现（改造前，改代码时对照）

- **托管配置**：`[Subscription]` 的 `import-groups=true, import-rules=true`，`[Rule]` 里的 `SUBSCRIPTION-RULES,<名称>[,skip=<id>|<id>]` 标出上游规则位置。每次载入时在 `subscription::expand` 里展开；上游 FINAL 取代本地最后一条 FINAL。
  - 本地覆盖：本地写同名组 `@来源/group/X` 即覆盖上游组（`import_group_defs` 跳过上游的）。规则用稳定 ID 停用（`profile_import::rule_id`，按规则原文计算）。
  - 停止跟随：`profile_import::detach`（CLI `detach-profile`），应用里迁移选择记录（`SelectionFiles.rename`）。
- **转换核心只有一份**：`profile_import::convert_rules_with_ids`、`subscription::parse_group_defs_report`，导入时和运行时都用它，保证两边结果一致。
- **智能配置**：`[Subscription]` 带 `template=true` 的来源只提供组和规则，`include-all-providers` 取本配置其他订阅（`source_groups_context`）。
  - 模板在 `resources/templates/smart-{cn,global}.yaml`，内置；也可从 `https://sluice.top/downloads/templates/` 更新，但必须用发布（Sparkle）密钥签名，且只含组、规则和 `x-` 锚点（`ruleset::verify_template`）。
  - 没有节点的模板组在 `prune_empty_template_groups` 去掉。
  - 地区组带 `sluice-region`：已确认出口的节点按 `<配置>.conf.node-regions.json` 归类（`Config::node_regions`），否则按名称。
- **兼容策略**：节点和组的参数分四级。展示类忽略；可翻译的转换；只影响性能的降级（记 `*-degraded`）；改变协议或安全语义的跳过该项。见 `yaml_nodes::is_degradable_option`、`subscription::GROUP_COSMETIC/GROUP_DEGRADABLE`。
- **兼容上报**：`# sluice-import-issues:` 的键由 `subscription::issue_key` 生成，只含族名和字段名。应用上报为 `import-compat`，后台在“报告 → 导入兼容”按键汇总（`/v1/admin/import-compat`）。
- **订阅库第一版**：已删除（第 6 步）。只留 `SubscriptionLibrary.swift` 里读旧文件的 `entries(in:)`、`isReference`，给升级迁移用；内核遇到 `名称 = library` 直接报错，提示打开 Sluice 迁移。
- **模板组的说明**：`GroupDef::note`（只在载入时设置，不解析）。`prune_empty_template_groups` 发现一个原本按地区组选择的模板组（如 AI）的地区组全被去掉时，标记 `regions-unavailable`；经 `/v1/policies` 和 `sluice catalog` 的 `note` 字段到应用，`PolicyGroup.noteText` 在策略页组卡片上显示。
- **Hysteria v1**：`src/hysteria.rs`，协议版本 3，按上游 v1.3.5 `core/cs` 实现；控制流在连接存续期间保持打开，每个 UDP 会话占一条保持打开的流。xplus 混淆与 Hysteria2 的 Salamander 共用 `salamander::Salamander`（`Scheme::XPlus`）。速率在配置里以 Mbps 保存（`hysteria::parse_rate_mbps` 读 `50`、`100 Mbps`、`1 Gbps` 等）。
- **订阅里跳过的节点**：解析失败或无法构建的条目记为 `subscription::SkippedNode`（名称、原因、上报键），经 `SubscriptionInfo.skipped` 出现在 `/v1/subscriptions` 和 `sluice catalog`，按订阅过滤后再列出。上报键由 `yaml_nodes::issue_key` 或 `subscription::key_from_error`（文本行、分享链接、sing-box）生成，只含协议名或参数名。应用 `SkippedNodesRow` 显示，`ReportCenter.submitSubscriptionIssues` 自动上报键的计数（`format:subscription`），后台在“导入兼容”里与导入问题一起汇总。
- **节点选择**：`<配置>.conf.selections.json` 按组名；`<配置>.conf.selection-nodes.json` 按服务器身份（`Router::node_identity`），节点改名后仍能选回。

## 验证

- **分片审查**：`.codex-brief/review/shards.txt` 把源码分成 28 片（每片约 3–5 千行，按模块），`BRIEF.md` 是给 codex 的统一说明：只找问题、逐行读，每条发现写明文件和行、具体失败场景和修法，并附逐文件覆盖表。`run.sh <分片>` 跑一片，`resume.sh` 跑所有缺报告的片，codex 额度用完时每 20 分钟重试。每条发现都要读代码核实后再改；改完跑相关测试，并和会话开始前的提交对比失败清单（只拿 HEAD 对比不够，HEAD 已经包含前面的修改）。codex CLI 在 `~/.codex/plugins/.plugin-appserver/codex-cli/bin/codex`，不在 PATH 里。
- **审查的额度**：第一轮全量审查每片约 15–23 万 token（每行代码约 45 token），28 片共约 500 万。省额度的做法：
  - 以后只审改动：`.codex-brief/review/diff.sh [基准提交]` 列出基准以来改过的源文件（不含测试和生成数据），按约 4 千行分片为 `D<n>`，codex 只读改动的代码块和所在函数。基准默认取 `last-reviewed`（目前是会话开始前的 `3ab1c6b`，所以下一次会先审这轮修复本身）；一轮发现处理完后执行 `git rev-parse HEAD > .codex-brief/review/last-reviewed`。
  - 推理强度按风险分：`efforts.txt` 给界面、展示、CI 脚本、网站、打包类分片设 `medium`，其余（内核、服务端、Helper、Tunnel、菜单 IPC）为 `high`；`run.sh <分片> [强度]` 可临时指定。`diff.sh` 自动判断：碰到上述高风险目录就用 `high`。
  - `BRIEF.md` 不再要求每片通读 `AGENTS.md` 和文档，跨文件只读直接相关的调用方。
  - 并发不改变总量，只决定多快撞到额度窗口：`resume.sh` 默认同时 2 片（`JOBS=6 ./resume.sh` 可调）。
  - 这些脚本在被 `.gitignore` 忽略的 `.codex-brief/` 里，只存在于本机。
- 内核：`cargo test --lib -- profile_import singbox subscription:: yaml_nodes rule:: config:: dns::tests mrs:: geosite ruleset::tests::templ reload::tests::a_renamed hysteria salamander tuic`（目前 207 个），再加 `cargo clippy --all-targets -- -D warnings`。
- 应用：`swift build`；节点库相关 `swift test --filter 'NodeLibrary|NodeScope|SubscriptionSkipped|PolicyGroupNote|RegionRecheck'`。
- mihomo 节点对照：`brew install mihomo`，`python3 -I scripts/ci/fetch_compat_corpus.py scripts/ci/node-compat-corpus.json <目录>`，然后 `python3 -I scripts/ci/node_compat.py <目录> <工作目录> --baseline scripts/ci/node-compat-baseline.json`（退出码 1 表示有新差异，整批约 3 秒）。除了清单里的文件，总会加上 `scripts/ci/node-compat-fixture.yaml`（各协议和传输的典型写法）。CI 每周一跑一次（`node-compat.yml`）。2026-11-21 结果：自备样本 24 个条目和 mihomo 完全一致；mihomo 官方示例 55 个条目里 mihomo 接受 47 个，Sluice 取 21 个，其余 26 个是不支持的协议或已过时的选项（记入基线）。
- 真实 GeoSite 路由抽查：`sluice smart-profile` 生成配置后用 `sluice route <配置> <主机>`。
- **本机测试不要启动代理和增强模式**（用户 2026-11-25 要求）：这台机器是用户日常使用的电脑，正在运行已安装的 Sluice（Helper 运行的内核）和其他代理软件。测试时不要在本机开启系统代理或增强模式，不要启动、停止或接管内核，不要安装或更新 Helper。
  - 开发版（截图、测 CPU）可以启动，前提是不改动本机网络：启动前核对 `-SluiceE2EPane` 是 `E2ELaunch.destinations` 里的名称。名称不对时开发版会按普通实例启动，与已安装的应用共用 Helper，会影响用户正在用的内核（2026-11-25 用 `egressGuard` 启动后，用户的内核就不在了）。
  - 只看性能时，也可以对用户已在运行的进程做只读采样（`sample <pid>`、`top -pid`）。
  - 真实的系统代理、增强模式、TUN 和 Helper 测试只在没有其他代理软件的机器上做（见 `docs/test-matrix.md`）。
- **本机环境的坑**：
  - 2026-11-23 已定位本机回环超时的一处根因：旧版 Helper 的 pf 断网保护用默认 SYN-only 有状态规则放行本地地址，回环监听器的 SYN-ACK 仍可能落入用户进程拒绝规则。`lo0` 增加任意标志、无状态放行后，IPv4/IPv6 TCP、UDP 和两个真实桌面应用恢复；不要再把所有回环超时都归因于其他代理。其他 TUN 仍可能影响 DNS（198.18.x.x 也可能是 Sluice 自己的 fake IP）。内核与 server 之前失败的回环测试尚未重跑。
  - 修正运行规则后，`GlobalNodeTestTests`、`GroupTestHTTPStreamTests`、`GuardFlowFeedTests`、`E2ELaunchTests` 均通过，`StoppedProbeTests` 的三个用例中两个通过，`testGroupClickDuringNodeProbeIsQueuedAndRepeatedClicksMakeFreshRequests` 仍有请求次数/耗时断言失败。不设 `SLUICE_CORE` 时的 `SubscriptionRenameTests.testStoppedRename…` 与启动真实内核的 `TakeoverLifecycleTests.testSystemProxyAction…` 本轮未重跑。
  - 用真实内核的应用测试（`NodeLibraryCoreTests`、`SubscriptionLibraryCoreTests`）找 `SLUICE_CORE` 或 `target/release/sluice`，都没有时跳过：`SLUICE_CORE=$PWD/target/debug/sluice swift test --filter NodeLibrary`（在 `apps/macos` 里运行，内核先 `cargo build`）。
  - 测试和 `swift build` 共用 `target` 目录时，不要在另一个 worktree 里用同一个 `CARGO_TARGET_DIR` 编译：会让当前目录的测试二进制变成旧代码编出来的，需要 `touch src/lib.rs` 再编。
  - 截不到开发版窗口：终端没有屏幕录制权限，开发版是未打包的可执行文件，桌面控制只认已安装的 Sluice。要截图，需要给终端开屏幕录制权限，或在用户要求时打包。
  - E2E 启动用 `GITHUB_ACTIONS=true SLUICE_E2E=1 SluiceApp -SluiceE2EAPI … -SluiceE2EConfig … -SluiceE2EPane …`，偏好设置和配置目录都是独立的。
  - zsh 里不要用 `path` 作变量名，它会覆盖 PATH。
  - 系统自带的 Python 3.9 读不了含很长中文行的脚本源码（报 `Non-UTF-8 code`），改文档时把中文正文放在单独的数据文件里读入，或用 `python3 -X utf8` 跑只含短行的脚本。

## 规划（按优先级）

**A. 节点库与配置改造**（分支 `node-library`，每步一次提交，全部完成再合并）

| 步骤 | 内容 | 完成标准 |
| --- | --- | --- |
| 0 ✅ | 收拾工作区：提交模板灰度和出口地区每周复查；丢掉“全部合并”的撤销和写了一半的 `* = library` | 工作区干净 |
| 1 ✅ | 内核：节点库载入、名称检查、`use=*`、链路、`[Node Scope]`、模板把手动节点和链路也算进去 | 单元测试覆盖各种组合 |
| 2 ✅ | 内核：导入只取节点、provider 归到订阅名下、`dialer-proxy`、`import-nodes` | 各格式解析测试通过 |
| 3 ✅ | 应用数据层：节点库读写、增删改及影响分析、全局状态 | 单元测试 |
| 4 ✅ | 应用界面（分项见表下） | 编译通过，逐页检查 |
| 5 ✅ | 迁移：备份、各类配置转换、校验、恢复 | 各种形态的样本配置迁移前后路由一致 |
| 6 ✅ | 删除过时代码、测试和工作流；外部托管配置载入时报错；两处判断（`provider_nodes` 跳过已经是订阅的 provider、`apply_dialers` 跳过已有同名链路的节点）改为长期保留的兼容规则，手写配置也会遇到；节点级 mihomo 对照 | 全部测试通过 |
| 7 ✅ | 文档：用户指南第 2、3、4、8 节，README，test-matrix，AGENTS | 文档与行为一致 |
| 8 ✅ | 验证：完整测试、真实配置迁移；截图因正在运行的正式版无法在本机做（见开发记录） | 写进开发记录 |

第 4 步分项（按顺序做，每项完成可单独提交）：
- 4.1、4.2 的实现：节点页从节点库读手动节点和链路（`NodeRecord.inLibrary` / `libraryItem`），配置自带的另成“仅这份配置”一组；订阅页列节点库的订阅（`SubscriptionSource.inLibrary`），配置自带的标“仅这份配置”，模板不列出。共用表单在 `NodeLibraryViews.swift`：`LibraryRemovalSheet`（逐份配置列出受影响的组、会变空的组、挡住删除的规则和网络策略、经过它的链路，有挡住的就不能删）、`LibraryRenameItemSheet`。添加节点走 `Core.addManualNodes`，可读文件，显示添加和跳过的条目；添加订阅先 `Core.previewSubscription`（临时配置跑 `catalog`，看节点数、跳过原因、流量和到期）再 `addLibrarySubscription`；库订阅的编辑走 `editLibrarySubscription`（地址、排除节点、User-Agent、更新间隔）。链路编辑器有节点库模式（`ChainEditorRequest.library`），候选是节点库的节点和链路加订阅节点，保存走 `saveLibraryChain`，可删除。所有节点库写入经 `Core.writeLibrary`：先在配置目录旁的临时文件夹里用 `sluice check --structure`（新增，只检查节点库格式、名称和链路，不下载）和当前配置一起检查，通过才写入。订阅库第一版的入口（“订阅库”按钮、“移到订阅库”）已从界面去掉，代码在第 6 步删。
1. ✅ **节点页改为全局**：`Subscriptions.swift` / `NodeBrowser.swift` 从 `NodeLibrary.contents` 和内核的 `/v1/subscriptions` 取数据，按订阅分组，加“手动添加”“链路”两组；编辑、改名、删除走 `Core.renameLibraryItem` / `removeLibraryItem`，删除确认框显示 `libraryImpact`（受影响的组、会变空的组、挡住删除的规则和网络策略、经过它的链路）。延迟按节点全局显示。
2. ✅ **添加流程**：页头“添加”菜单（订阅地址 / 粘贴节点 / 从文件导入 / 新建链路）。订阅地址先预览再保存（用临时配置跑 `sluice catalog` 得到节点数、跳过原因、流量），保存走 `addLibrarySubscription`；粘贴和文件走 `addManualNodes`，显示添加了哪些、跳过了哪些。链路编辑器改为写节点库。
3. ✅ **新建配置窗口**：自定义（默认）可选“空白”（`默认出口 = select, use=*` 加 `FINAL,默认出口`）或“以 Sluice 规则为起点”（模板的组和规则复制成本地内容，不托管）；智能配置标“新手”，节点库为空时同一窗口填订阅地址。配置里不再写订阅。去掉“导入完整配置”入口（`IndependentProfileImportSheet` 在第 6 步删除）。
4. ✅ **智能配置的节点范围**：策略页配置菜单“节点范围…”，用 `NodeChecklist` 按订阅分组勾选，整组或单个节点，写 `[Node Scope]`（整组写 `subscription =`，单个订阅节点写服务器身份，手动节点和链路写名称）；内核报的 `node_scope_missing` 经 `catalog` 的输出传到应用（`Core.scopeMissing`），节点页提示并可直接调整。“取消托管”沿用停止跟随模板，确认框写明不再随模板更新。
5. ✅ **首页、命令面板、配置文件页**：首页订阅卡片显示全部订阅，过期、将用完、快到期的排前，四条以后收起；命令面板去掉“导入完整配置”，加“添加订阅”“添加节点”；“配置文件”页列表加“节点库”，编辑文本前后经内核校验。侧栏切换器显示“自定义”或“智能配置 · 托管”。
6. ✅ **英文文案**：新增文案同步写入 `Localization/en.lproj/Localizable.strings`。

**B. 节点协议**：按后台“导入兼容”里 `format:subscription` 报告的设备数排序。
- ✅ smux（sing-mux）：`src/singmux.rs`，smux 和 h2mux 两种会话、填充、UDP 包带地址模式；yamux 和 Brutal 不做（见开发记录）。
- ✅ juicity：`src/juicity.rs`（见开发记录）。
- ✅ Hysteria 的 Brutal 拥塞控制：`src/brutal.rs`，v1 和 v2 都用上（见开发记录）。
- ✅ mieru（TCP 传输）：`src/mieru.rs`（见开发记录）。mieru 的 UDP 传输不做。

**C. 自定义配置的专业能力**：
1. ✅ **Module**：`src/module.rs` 和应用的“规则 → 模块”页（见开发记录）。
2. ✅ **脚本**：`src/script/`、HTTP 钩子、SCRIPT 规则、Host DNS、事件、cron、通知与“规则 → 脚本”页；实现与验证见开发记录，真机边界在规划 D。
3. ✅ **局域网网关**：`allow-lan`、`lan-auth`、`lan-allowed-ips`、`gateway-mode`（见开发记录）；真实网络上的网关模式还没验证。
4. ✅ **规则集管理**：“规则 → 规则集”页（见开发记录）。
5. ✅ **策略编辑器**：批量编辑原来就有；新增拖动排序、引用关系图、从请求打开规则（见开发记录）。

**审查补项（先于 D）**：
- 2026-11-22 的分片审查覆盖了 `src/`、`apps/macos/Sources/`、`server/src`、`website/assets` 和 `scripts/` 的全部文件（共 28 片，约 10.8 万行，测试代码由各片按需读取）。S01、W01 已于 2026-11-22 补审并修复。
- 已知未修的发现以 `.codex-brief/review/deferred.md` 为准，按“需要真机/真实服务端”和“改动较大”分别处理；规划 D 的真机验证要覆盖其中 NE、Helper、DNS、隧道与协议生命周期的条目。

**D. 真实环境与发布**：2.0.1 已完成三架构打包、签名模板与更新源发布、网关/账户服务更新和公网验证。后续仍需重新启用手动停用的 `CI`，跑完整测试与 interop（含 Hysteria v1 官方服务端）、真实订阅与截图；按测试矩阵 S-01–S-05 验证 NE/Helper、通知、睡眠和远程更新。真机验证与本地检查分开记录，不自动重新打包。StoppedProbe 已于 2026-11-25 修复（根因是 DIRECT 单测忽略组的检测地址）；同日修复的 NE 隧道重启、配置路径同步、外部断开检测和同网卡换网 DNS 也在真机验收范围内。

2026-11-23 的界面回退及构建 `20261123145732` 是历史快照；2.0.1 已发布之后定稿的界面和保留的问题修复。安装新版 Helper 后仍需复核回环规则、Gemini 登录、DeepSeek Harness 启动和换网恢复，当前机器的规则热修复不能替代安装版验证。

联网状态与守护提示已完成源码和隔离测试；下次安装更新后，在专用测试网络按 T-79 验证 Wi-Fi 保持连接但上游断开、认证失效、代理出口失效及恢复，核对实际提示和保护连续性。不要为验收切断当前工作的网络。

**G. 工程质量（2026-11-25 定，按顺序）**：功能已不是主要缺口，验证、架构和权限欠账更要紧。进度：1.1、1.2 已完成，1.3 工具已完成但只跑过 3 分钟（`e4f275c`）；2.2、2.3 已完成，2.1 第 1–3 步已实现、第 4–5 步未做（见“关键设计 → 内核降权”）；3、4 已完成（`36a70ab`）；5 暂缓。
1. **验证与可观测**（1.1 ✅、1.2 ✅、1.3 工具 ✅ 长跑未做）
   1. 能力状态上报：内核报告关键能力的实际状态（脚本是否在沙盒子进程、为何退回；增强模式后端；Helper 与断网保护等），进 `/v1` 状态和诊断包，真机验证靠它看结果。
   2. 性能基线：单连接吞吐、上千并发连接的内存、大规则集的匹配耗时、配置载入耗时；发布前对比基线，退化超阈值报错。
   3. 长时间运行：连续开关连接、热重载、模拟换网，记录内存、文件描述符和任务数，查泄漏；默认短跑，可配置 24–72 小时。
2. **架构与代码健康**（2.1 第 1–3 步 ✅、2.2 ✅、2.3 ✅）
   1. 内核降权：内核以普通用户运行，TUN、路由、pf、DNS 经 Helper 的小特权接口完成（先出设计，分阶段实现）。
   2. 拆分巨型文件：`Core.swift` 按接管、配置、实时数据、账号拆；`router.rs` 把守护、脚本、健康检查拿出去。
   3. 主流程 E2E：开关代理、切换配置、添加订阅、编辑规则保存，用隔离的 `E2ELaunch`。
3. ✅（2026-11-25）**安全核实**：控制 API 的本机访问控制（有无令牌）；MITM CA 私钥的存放与权限；`sluice://` 以后若放开高风险操作需单独确认。
4. ✅（2026-11-25）**专业用户功能**：配置历史与回滚；单个请求的完整路由追踪；节点质量历史；局域网设备一键分流；配置导出导入包。
5. **商业闭环**（暂缓，用户 2026-11-25 决定先不做）：支付回调，取代管理员手动确认付款。

**F. 对照 Surge 的取舍（2026-11-25 定）**：Surge 只作参考，按对 Sluice 用户的价值决定做不做，不为兼容而做。已做：系统代理例外、拒绝空响应、节点网卡与禁用 QUIC、模块逐行忽略、链接控制、DoH3、局域网设备视图、脚本子进程。不做：`generic` 脚本、WebView 引擎、媒体通知、Panel、`USER-AGENT`/`DEVICE-NAME` 规则、`#!include`、iCloud 同步、Ponte/远程管理、DHCP 服务、只为数量的协议变体。暂缓（用户决定）：重新启用 CI 与真机验收、Developer ID 签名与公证。

**E. 已知的小问题**（不阻塞，排在相关步骤里顺手做）：
- ✅ `AccountUsageRefreshTests.testRefreshSavedClaudeUsesOnlyLocalChecksUntilDesktopSignsInAndStopsWhenClosed`：实现正确（在用账号读 Claude 自己的文件夹），测试读了本机真实的文件夹布局；`AccountUsageRefresh` 加可注入的 `claudeDirectory`，测试用隔离的 `ClaudeDataLayout`（2026-11-25）。
- ✅ provider 无法使用时跳过清单写 provider 名称；只调整 provider 的参数（如 `health-check`）不再算作跳过（2026-11-21）。
- Hysteria v1 只和按上游源码写的内存服务端测过，和官方 v1.3.5 服务端的互通要等 `CI` 工作流重新启用后跑 interop。
- 模板灰度（`# sluice-template-rollout:`）和出口地区每周复查（默认关闭）已经实现，还没在真实环境里用过。

## 开发记录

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
- **邮件守护“一直异常/没有数据”**：未能确认原因。内核没有运行，也没有当时的日志；用新内核以用户身份（另开端口、不开系统代理和 TUN）载入配置副本，四个守护的检测方式相同，邮件守护并没有被跳过，但 RESIP 两个节点此时全部 TLS 连接超时（Surge 在路径上），无法比较出口。已确认的设计问题：邮件预设匹配 `com.apple.webkit.networking`，这是 Safari、邮件和所有内嵌网页应用共用的网络进程，Safari 全部 80/443 流量都被这个守护强制经“自动”出口并要求 203.0.115.164。需在新版运行后看邮件卡片的实际状态再定。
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

### 2026-11-23 界面与功能整改（请求图标、配置、Token、桌面卡片）

- **起因**：用户列出九类问题：请求图标错误、智能配置不能选节点、新建配置窗口难看且切换跳动、侧栏配置按钮不协调、托管智能配置说不清、节点库文本编辑的用途、全量界面核查、按 Apple 最新设计、桌面卡片和 Token 展示向参考图（使用量 HUD）看齐。
- **请求图标与名称**（`AppNames`）：装在 Sluice 目录里的 Claude Code 曾因路径含 `Sluice` 显示 Sluice 图标；`ChatGPT.app` 里的 `CodexCLI.app` 被归为外层应用。新增 `nestedProducts`（按最内层包标识符命名并借用厂商图标）、`isDeveloperTool`（`.app/Contents/Developer/` 下的工具不算外层应用）、`vendorApplication`（`Application Support/<厂商>/` 下的程序借用同名应用图标，名为“应用名 后台服务”）。开发版没有本地化和图标：`Localization.isEnglish` 只在包里有英文时成立（否则服务名在中文界面显示成英文），`AppNames.sluiceIcon` 借用已安装应用的图标。
- **新建配置**（`NewProfileSheet.swift`）：类型用两张卡片（智能配置标“推荐新手”，默认），下面是名称、规则（智能：分流方式；自定义：空白 / 复制 Sluice 规则 + 地区）和“使用节点”（全部 / 指定订阅或节点，订阅行始终显示、未选时变淡，另可“挑选单个节点…”），两种类型都是两行规则，切换不改变窗口高度；“创建并使用”后直接切换。节点范围写入沿用 `createSmartProfile` / `createCustomProfile` 的 `scope`。`NodeScopeSheet` 改用同一组行，自定义配置也可设置。
- **侧栏与配置页**：`ProfileSwitcher` 去掉带边框的方框，改为与导航行同样的悬停底色、类型徽标 `ProfileBadge` 和弹出列表。“配置”页标题改为“配置”，顶部 `ProfileOverviewCard` 说明规则来源（模板与地区 / 自己写的组数和规则数）、使用的节点和可做的操作；配置文件文本标为高级；窄窗口去掉与侧栏重复的配置下拉；删除 `NodeLibraryTextSheet`、`Core.saveLibraryText` 和未使用的 `ConfigProfileList`。
- **Token 与桌面卡片**：`TokenUsageSection` 改为总量 + 输入 / 输出 / 读写缓存 + 缓存命中、按模型堆叠的柱状图（悬停显示明细）、模型比例条和图例、来源 / 账号两列；按日 30 天、按周 12 周。账号卡片中号为 `QuotaRing`，大号为 `QuotaLine`（重置时间）与 `TokenStrip`（今日 + 14 天）；守护卡片大号去掉每行的灰色标签。
- **其他核查**：守护页在增强模式已开时不再重复显示“严格模式尚未完全生效”，“桌面卡片”开关移到“受守护的服务”标题旁；节点列表每行的服务器图标改为按名称推断的地区旗帜（`NodeRegion`，台湾用文字，避免中国区系统显示方框），策略组编辑器候选同样；策略组名称为空时不能保存。E2E 截图模式可用 `sheet-new-profile` / `sheet-new-custom` 打开并截取弹窗，退出（含 SIGTERM）时删除临时偏好域——此前每次运行都在 `~/Library/Preferences` 留下一个 `dev.sluice.e2e.*.plist`，本机已累积约 1150 个，未删除，等用户确认。
- **验证**：`swift build`；定向 `swift test`（配置、节点库、Token、桌面卡片、AppNames、NodeRegion、本地化、页面快照等 221 项，2 项跳过）只剩已知的 `StoppedProbeTests` 次数断言；Token 测试随范围改为 30 天 / 12 周。开发版以 E2E 附着模式连运行中内核、用真实配置副本逐页截图（请求、活动、配置、新建配置两种类型、节点、策略、规则、DNS、守护、设置、账号切换），弹窗与桌面卡片经 `PageSnapshotTests` / `DesktopCardsTests` 渲染检查。没有打包、安装或改动当前网络；“指定订阅或节点”的保存、配置切换弹出列表的交互未在真实窗口里点击验证（截图模式无法点击）。

### 2026-11-23 重新打包回退界面的 Apple 芯片 DMG

- **范围**：按用户明确要求提交、推送和打 Apple 芯片包。代码采用已推送的回退提交 `f089c61`，原界面保留，回环保护、联网检测与守护提示修复继续保留；本轮仅新增打包记录，没有再次更改源代码或提升版本号。
- **产物**：`dist/Sluice-1.0.10-apple-silicon.dmg`，版本 1.0.10，构建号 `20261123145732`，25,684,159 字节；SHA-256 记录在同目录 `.dmg.sha256`。此前含改版界面的包归档为 `dist/archive/Sluice-1.0.10-apple-silicon-20261123144202-56fea97fd9.dmg`。
- **验证**：关键界面源码与改版前 `6e8ee25` 一致；沿用回退提交前已通过的应用定向集 171 项（2 项需外部夹具跳过）和 Helper 4 项测试。本次 arm64 发布构建、`hdiutil verify`、只读挂载核对、应用深度严格签名及独立扩展签名均通过；主应用、Helper、内核、菜单栏与两个扩展均为 arm64。包内应用 / Helper 与构建产物一致，Helper 含回环修复，联网不可用提示保留，授权公钥和 Sparkle 公钥核对通过。
- **交付**：提交并推送本次记录至 `main`。未自动安装、重启应用、改动当前网络、部署服务器或发布官网更新源；只生成 Apple 芯片包，Intel / 通用包和规划 D 的真机验证仍待后续明确安排。

### 2026-11-23 回退整体界面改版，保留问题修复

- **范围**：按用户要求，以改版前 `6e8ee25` 为基线恢复侧栏分组、配置创建 / 切换、节点页、配置页与其他主 / 二级页面、弹窗、按钮、间距、表面和动效。23 个界面源文件与基线逐字节一致；`Components.swift`、`Views.swift`、`EgressGuardView.swift` 只保留联网状态和重复检测失败记录的功能提示，原有外观、配置切换进度与编辑器尺寸恢复。
- **清理**：移除改版专用的 `ProfileNodes.swift`、`ProfileNodeSelectionTests`、`InterfaceReviewTests` 及其文案和说明；设计规范与代码地图恢复原有导航 / 生命周期约定。README、用户指南和测试矩阵撤下已回退的流程说明。
- **保留**：Helper 回环规则、联网探测与去重、休眠 / 换网的过期结果隔离、联网恢复复检、守护真实异常展示及其测试保持。配置层的节点范围在模板展开前写入、链路识别和空节点自定义配置测试保留，与界面解耦；不改用户配置、路由、pf 或安装版运行状态。
- **验证**：应用相关定向测试 171 项（2 项缺少真实迁移 / E2E 夹具跳过，无失败），包含原界面布局、配置管理、节点库、命令面板、事件、网络与守护。Helper 的 `KillSwitchTests` 4 项及最终 `swift build` 通过，格式与 strings 校验通过；既有完整套件的 `StoppedProbeTests` 次数 / 耗时断言记录保持，不扩大本轮范围。
- **交付边界**：本轮不自动打包或安装；现有 `dist/Sluice-1.0.10-apple-silicon.dmg`（构建 `20261123144202`）仍是回退前的包，不能当作回退后的产物。通过追加提交并推送 `main` 撤回界面改版，保护相关修复继续保留。

### 2026-11-23 提交推送与 Apple 芯片 DMG

- **范围**：按用户明确要求，将回环保护修复、配置与节点选择流程、全局界面重构和联网可用性提示一起提交并推送到 `main`，仅打 Apple 芯片安装包；未提升正式版本号、创建发布 tag 或更新官网。
- **验证**：提交前应用定向集 155 项（2 项因缺少真实迁移 / E2E 夹具跳过，无失败）；`swift test --build-system native --filter KillSwitchTests` 的 4 项通过。格式检查与英文 strings 校验通过。既有完整套件中的 `StoppedProbeTests` 次数 / 耗时断言失败记录保留，本轮未修改该逻辑。
- **产物**：`dist/Sluice-1.0.10-apple-silicon.dmg`，版本 1.0.10，构建号 `20261123144202`，25,860,462 字节；旁有 `.dmg.sha256` 校验文件。构建使用验证过的官网授权公钥，保留 Sparkle 公钥，ad-hoc 签名。旧包保存在 `dist/archive/Sluice-1.0.10-apple-silicon-20261123115635-35f669ae49.dmg`。
- **包核对**：`hdiutil verify` 通过；只读挂载后核对应用、Helper、内核与构建产物一致，主应用 / Helper / 内核 / 菜单栏及 Codex、Claude 扩展均为 arm64，应用深度严格签名和扩展签名验证通过。Helper 二进制含 `lo0` 无状态放行修复，授权与更新公钥符合预期。
- **边界**：未自动安装、重启应用或改动当前网络，安装版 Helper 仍需更新后验证；没有服务器部署或官网更新源发布，也没有 Intel / 通用包。规划 D 的真机与协议验证保持待办。

### 2026-11-23 联网可用性与守护重复提示

- **定位**：用户明确为 Wi-Fi 仍连接但网络不能用时不断出现拦截提示。当前机器三个 HTTPS 探测已恢复、内核就绪、守护没有新增拦截，因此没有主动切断真实网络复现。原实现只观察物理路径变化，没有判断实际联网能力，守护界面把未完成或失败的出口检测持续显示成拦截。
- **联网状态**：新增 `NetworkHealth.swift`，将物理连接与实际联网分开；汇总 Wi-Fi / 有线，避免未使用网卡断开造成误报。Google / Cloudflare 的 204 与 Apple 的成功页并发探测，每轮最长约 5 秒，拒绝重定向与错误页；正常间隔 15 秒，失败后 5 秒，连续两轮失败才报不可用。运行时绑定实际生效的 HTTP 监听器并禁用其他 PAC，停止时保留系统路由；不另建直连绕过。只在正式应用启动后台检测，隔离测试和附着模式不自动联网。
- **提示与恢复**：主窗口持续提示网络不可用并支持重试，侧栏状态和守护卡片显示等待联网；同一故障只发一个事件，恢复后替换为一次恢复事件。检测绑定配置、控制代次、出站模式、出口与网络代次；休眠暂停、旧响应和并发重试不写回，同网卡换网也清空旧失败次数。恢复后调用现有网络恢复及守护复检，延迟复检也校验配置与控制代次。
- **保护边界**：仅在确认联网不可用时折叠未检测、检测失败和过期造成的拦截记录，可点“查看记录”；计数和请求历史不删。出口不符、轮换、本机出口、直连和 UDP 等拒绝继续显示。未修改 Rust 守护、审计、泄漏监测或 Helper pf 规则，不解除断网保护，不添加直连回退；此前的回环修复保留。
- **验证**：`swift build` 通过；`NetworkHealthTests`、`EgressGuardTests`、`GuardAuditTests`、`SleepWakeTests`、`NetworkRecoveryGateTests` 与 `InterfaceReviewTests` 共 48 项通过（最终功能集 47 项，界面集 1 项），新增测试覆盖多网卡、连续失败、认证页、代理路径、提示去重、恢复、休眠、并发与过期结果、真实异常仍显示。布局测试覆盖 380 / 680 / 1100 pt，并渲染浅深色断网提示，截图在 `/tmp/sluice-network-ui/`。出站模式切换和取消检测的补测也通过。英文、README、用户指南和测试矩阵同步。没有重跑本轮之前已有一个失败用例的完整应用套件，见上一条记录。
- **边界**：没有打包、安装、提交或发布，没有改动当前网络、用户配置与防火墙。安装版仍需后续明确要求打包更新；真实失联与恢复场景留在 T-79。

### 2026-11-23 配置流程与全局界面重构

- **配置流程**：`NewProfileSheet` 分成“配置方式 / 使用节点”，默认自定义并复制推荐规则，也可选空白或智能托管；选择全部节点、整条订阅或部分节点，添加订阅使用独立预览表单，默认创建后立即使用，也可仅创建。有草稿时先处理，创建成功但切换失败可重试使用，不重复创建。`Core.createSmartProfile` / `createCustomProfile` 在校验和模板展开前写入节点范围。
- **共用节点选择**：新增 `ProfileNodes.swift`（`ProfileNodeSource`、`ProfileNodeSelection`、`ProfileNodePicker`），与 `NodeScopeSheet` 共用。整条订阅随更新，部分节点固定服务器身份；节点改名、下载失败和暂时缺失时保留选择，不把空选择保存成全部。订阅名与“手动添加”“链路”显示分组使用独立标识。零节点订阅不可绕过检查直接添加。
- **导航与管理**：侧栏按网络、监测、工作区分组，配置入口用短类型文字；`ProfileSwitcher` 改为可搜索常驻弹层，显示进度、错误和当前配置，草稿可保存后切换。`ConfigView` 分“配置概览 / 配置文件”，由 `ProfileOverview` 集中管理、切换、复制、重命名、删除、取消托管和迁移恢复；删除重复的配置侧栏。活动、请求、策略、节点和配置打开后驻留，节点和配置通过 `onPageVisibility` 刷新。
- **全局视觉与交互**：`DS` 统一 24 pt 页边距、18 pt 卡片内边距、14 pt 卡片圆角、36 pt 侧栏行；卡片减弱大阴影，普通控件减少玻璃叠层，表单统一 `sheetInset`。页头和错误提示在窄宽下换行，出口守护编辑器改为可调整大小。节点改为来源分组对齐列表，添加订阅、粘贴、文件和链路集中在一个菜单；普通说明按需打开，迁移恢复收进更多，未完成迁移仍显式提示。工具栏只显示通知铃铛与未读数量，保留最新提示、完整事件和处理操作，错误/保护缺口仍直接显示。
- **验证**：新增 `ProfileNodeSelectionTests`、`InterfaceReviewTests` 与真实内核的创建范围集成用例；已有布局、配置、命令面板和事件相关定向集通过。隔离配置与本地订阅渲染 17 个主/二级页面、11 个主要弹窗/选择界面/侧栏的浅深色截图，共 56 张，检查窄宽布局；截图在 `/tmp/sluice-ui-review/`。完整 `swift test` 执行 731 项（12 项跳过），只剩原已记录的 `StoppedProbeTests.testGroupClickDuringNodeProbeIsQueuedAndRepeatedClicksMakeFreshRequests` 一个用例的 4 个次数/耗时断言失败，其余通过。后续小幅通知无障碍/弹层尺寸调整及无节点时先创建自定义配置的补测共 12 项通过。英文新增文案在 `Localization/en.lproj/Localizable.strings`，README、用户指南、设计规范、测试矩阵和 AGENTS 同步。
- **边界**：没有打包、安装、提交或发布，也没有切换真实用户配置或网络接管。截图为真实 SwiftUI 视图和隔离数据，不能替代真实订阅、账号、多屏和系统权限弹层的全量交互验收；安装版仍是原界面。现有断网保护回环修复及临时 anchor 保留，未更改本轮之前的修复。

### 2026-11-23 修复断网保护误拦本机通信

- **起因与定位**：Gemini 的 Google 登录成功后，`localhost` 回调超时；Harness 启动报告 `fetch failed`，底层为连接 `127.0.0.1` 超时。Gemini 确实在监听，TCP 卡在 `SYN_RCVD`；普通用户进程的本机监听/连接也能复现，系统应用防火墙关闭。Sluice 旧 pf 规则虽然允许本地地址，但默认 TCP 标志与回环状态匹配会使握手回包落入拒绝规则。
- **修改**：`SluiceHelper/KillSwitch.swift · rules` 在隧道、本地网络和拒绝规则前增加 `pass out quick on lo0 proto { tcp, udp } all flags any no state`，同步 `KillSwitchTests`、README、用户指南和测试矩阵。最初只重载本机 `com.apple/250.SluiceGuard`，随后发现安装版旧 Helper 会重新覆盖旧规则（回环测试随之再次超时），改为在它前面的独立临时 anchor `com.apple/249.SluiceLoopbackFix` 放同一条回环放行规则。保留原隧道地址、本地地址表和外网拦截，没有关闭 pf、清空全局状态、切换出口或改写用户配置。
- **验证**：pfctl 语法检查通过；修复前本机 TCP 超时，修复后 IPv4/IPv6 TCP 双向与 UDP 回包通过；绑定物理网卡的用户 TCP 外网连接仍立即拒绝。控制 API 显示内核就绪、增强模式和断网保护开启、零泄漏/违规。Gemini 回调页显示授权完成并进入新用户引导，用户确认 Harness 正常打开。Swift 构建通过，`KillSwitchTests` 4 项及 `E2ELaunchTests`、`GlobalNodeTestTests`、`GroupTestHTTPStreamTests`、`GuardFlowFeedTests` 共 8 项通过；额外跑的 `StoppedProbeTests` 2 项通过、1 项的请求次数/耗时断言仍失败，本轮未修改该逻辑。
- **边界**：未打包、未替换已安装 Helper、未提交或发布。独立临时 anchor 生效后重跑上述 12 项全部通过；旧 Helper 的刷新不再覆盖它，但电脑重启或全局重载 pf 会清除它，后续明确要求打包更新时需验证持久生效。更新 Helper 并确认自身规则已含回环修复后，可用 `sudo pfctl -a com.apple/249.SluiceLoopbackFix -F rules` 撤下临时 anchor。DeepSeek 网页的 CloudFront 403 属于另一次探测，不能混作 Harness 启动故障。

### 2026-11-22 客户端界面整改

- **起因**：用户反馈客户端布局、显示、交互和入口有很大问题。逐页查看运行中的安装版后按四类整改：入口缺失与交互不清、显示错误、截断与密度、空白。
- **交互与入口**：策略卡片单击打开全部成员，手动组的“当前”一行是成员菜单，卡片上列出前几个成员并可点击切换（`PolicyGroupCard`）；规则页“添加规则”、双击修改、右键插入/上移/下移/删除，直接保存（`RuleView.localLines` 按类型/值/策略的第几次出现对应配置行），原编辑窗口改为“批量编辑”图标。DNS、重写/MITM、配置类型由 codex 实现（下一节）。
- **显示**：通知条的英文应用消息改成中文标题（`AppEvents.statusTitle`，原文留在详情）；IP 检测加 20 秒上限（`IPLookupDeadline`），超时显示原因。设置页“开关灰色但标签说已接管”是窗口在后台时系统的开关画法，不是状态错误。
- **截断与密度**：请求页窗口窄于约 1000 pt 时自动收起应用列表（工具栏按钮可切换，独立面板不自动收起），列宽重调，应用名悬停显示全名；日志默认折行（“换行”开关恢复单行横向滚动，`NativeLogTable.wrap`）；节点页多列网格、行更矮，节点名中间截断；侧栏“设置”和“面板”合为一行，矮窗口不再遮住最后一页。
- **截图方法**：开发版没有包标识，桌面控制和 `screencapture` 都看不到。E2E 模式（`GITHUB_ACTIONS=true SLUICE_E2E=1 SluiceApp -SluiceE2EAPI 127.0.0.1:6170 -SluiceE2EConfig <配置副本> -SluiceE2EPane policy -SluiceE2EReady <文件>`）连到运行中的内核后，发分布式通知 `dev.sluice.e2e.snapshot`（对象为页名，`页名+偏好键=值` 先切换标签，`@宽x高` 先改窗口大小）让应用把自己的窗口写成 `snap-*.png`。E2E 实例不会开关断网保护或进入严格模式锁定（截图时发现它曾尝试经 Helper 开启断网保护并失败）。
- **验证**：全量 `swift test` 中只剩已知的回环、release 内核用例；本轮改出的四处（窄窗口宽度、面板宽度、日志横向测试、规则页宽度）已修正，`RulesLogsPageTests.testRulePageFits…` 由此转为通过。新增 `RuleInlineEditTests`、`StatusTitleTests`、`WrappedLogTests`。

### 2026-11-22 DNS、重写与配置列表编辑入口（codex）

- **做了什么**：`DNSView.swift` 拆出缓存标签并限制少量记录的表格高度；`DNSSettingsView.swift` 提供当前配置的七个 General DNS 键、Host 与 DNS Rule 表单。`ModuleList.swift` 的规则切换器在脚本后加“重写”，保持 280 pt 宽度并用文字标签；`RewriteView.swift` 提供 MITM 三个设置、证书状态/操作及 URL、头、正文、Map Local 编辑。`ProfilePageConfig.swift` / `ProfileConfigSection.swift` 共用无损行编辑、斑马表格和增删改表单；正文保留多对替换，Map Local 支持文本、文件/地址和 Base64。`ConfigView.swift` 在本页的配置列表中显示自定义/托管类型和单击切换提示，保留原有配置操作。README、用户指南 DNS/MITM/重写说明同步，英文文案仅在文件末尾追加。
- **保存边界**：用 `StructuredConfig` 改指定物理行，未知行、注释、其他节和换行保持原样；只改实际变化的 General/MITM 键，去掉该键后续覆盖的重复项。MITM 复用 `MitmSettings` 和 `MitmCertificate`，本页另以无损写入保留 CRLF 与自定义 CA 键。保存走 `Core.readConfig()` / `saveConfig(_:expected:)`，绑定打开表单时的配置路径和文本快照；DNS 规则不显示 JSON，显式代理出站只允许 DoH/DoT。
- **验证**：`cd apps/macos && swift build && swift test --filter 'DNSPageConfigTests|RewritePageConfigTests|ConfigurationPagesLocalizationTests|Localization'` 通过，16 项（新增 DNS 7、重写/MITM 7、英文文案 1，另匹配现有 Localization 用例 1）；覆盖七个 General 键、重复节/键、未知行、CRLF/混合换行、Host/脚本、DNS JSON、代理出站限制、引号/反斜杠、空替换、多对正文替换、Map Local 数据类型和自定义 CA 保留。`plutil -lint`、`git diff --check` 通过。
- **未做**：任务禁止运行应用、访问实际用户 Library、提交和打包，因此未做窗口截图、实际证书生成/信任和 DNS/HTTPS 联网验证；配置页以外的并行改动没有处理。功能项没有跳过，不能无损表达的输入明确报错，未识别的已有行保留并提示到文本页编辑。

### 2026-11-22 延后发现修复（codex 分批）与 S01、W01 补审

- **做法**：codex 额度恢复后补跑 S01、W01 审查，然后按区域分三批交给 codex 修改（说明在 `.codex-brief/fix/`：`COMMON.md` 统一规则，`APP.md`、`KERNEL.md`、`SERVER.md` 各一批，结果在 `*.out`），三批互不碰对方的目录，可以并行。改完逐批读关键改动、自己重跑测试后提交。
- **服务端与网站（S01、W01）**：报告的伴随地址不再凑满 3 台设备就自动发布，改为管理员在后台批准（设备数只作参考，`user-guide.md` 已同步）；升级订单绑定报价时的授权流水修订号，期间授权有变化就不能结算；轮换密钥在替换事务里重新校验会话、旧密钥和停用状态，设备发起的轮换保留自己的座位；账号 ID 改由持久分配器发放（迁移 13），删除的试用账号 ID 不会被重用。网站重发验证码取新的人机验证、显示失败；后台列表丢弃过期响应；账号 CSV 中和公式前缀。`local-check` 带上控制 API token、隔离 token 目录、校验全部 8 份生成配置。
- **应用**：A04-02（托管配置“设为默认出口”按 catalog 的规则 ID 停用模板 FINAL）、A04-05（活动页链路卡片改用节点库）、A05-05/07/09、A06-02/03/04/06、A07 请求面板的几条、A08-04/06/07、A09-04/05、A10-02（菜单文档代次：菜单项没换就沿用，打开期间的实时更新仍原地刷新）、A10-03/04/05/07。核对时把 Helper 的 DNS 恢复重试从每秒一次改为 1 秒起翻倍、最多 60 秒。
- **内核**：K04-10、K10-07（REALITY/Vision 处理 KeyUpdate）、K12-04、K13-04/05、K14-01 的 HTTP/2 部分（上传完成后不再立即中止，由 h2 发完剩余帧；驱动仍归隧道流所有）、K15-01（WireGuard UDP 缓冲加大、可取消）、K15-02/04。K14-01 的 HTTP/3 部分没改：`h3-quinn` 拿不到等待 ACK 所需的原始发送流。
- **验证**：服务端 `cargo test` 除 3 个已知回环用例外通过（`turnstile_guards_code_requests_when_configured` 在基准提交上同样失败），clippy 通过；网站 `node --test website/tests/` 10 项、`local-check` Python 测试 5 项通过。内核：clippy 通过；改动涉及的模块加常用定向集 310 项通过，只剩 3 个 `process::` 回环用例；全量 `--lib` 里失败的 router、api、direct、map_local 用例在基准提交上同样失败，其余失败模块没有改动。应用：`swift build` 通过，全量 `swift test` 只有已知的 8 个用例失败（回环、release 内核、`RulesLogsPageTests` 宽度）。没有在真机上验证这轮改动，需要真机的项目列在 `deferred.md` 末尾。

### 2026-11-22 Claude 桌面账号额度提醒与一键切换

- **做了什么**：参考 claude-swap 的自动切换选号规则（不移植其命令行凭据替换），给 Claude 桌面账号加额度提醒。`ClaudeQuotaAlert.swift`：`ClaudeQuotaAdvisor` 是纯逻辑（当前账号五小时/周额度过线 → 推荐两种额度都在线下、较紧额度剩余最多的账号；已过重置时间的窗口按 100% 算，API 账号不参与），`ClaudeQuotaWatch` 在 `AccountUsageRefresh.record`（当前账号的读数）和当前账号变化时判断，按“账号|窗口|重置时间|阶段”去重（`claudeQuota.alerted` 留最近 50 条），发 `AppEvents`（带“切换到 …”动作）和系统通知（`ScriptNotificationPresenter.deliverClaudeQuota`，点击后确认切换）。`ClaudeDesktopSwitch` 统一了账号页、桌面账号卡片和提醒三处的打开/切换（写 `claudeDesktop.lastOpened`），`confirmDesktopSwitch` 从 `DesktopCards` 移出共用。账号页加提醒 Notice 和“额度提醒”菜单（`claudeQuota.threshold`，0 为关闭，默认 90）。
- **设计取舍**：桌面端切换要退出重开 Claude，所以只提醒、点了再确认，不做后台自动切换。非当前账号不后台查询，推荐依据可能是旧读数（重置时间已过的除外）。
- **验证**：`swift test --filter 'ClaudeQuota|AccountUsageRefresh|DesktopCard|Localization|AppEvents|Script'` 通过（新增 `ClaudeQuotaAdvisorTests` 7 项）；全量 `swift test` 688 项中失败的都是已知回环用例，另 `RulesLogsPageTests`、`StoppedProbeTests` 在改动前同样失败。`SLUICE_CODEX_SNAPSHOT_DIR` 渲染的 `claude-620.png` 确认提醒条和按钮显示（样例改为未来的重置时间，`ClaudeAccountsView.previewActive` 只供渲染）。没有在真实 Claude 桌面端和真实账号上跑过提醒和切换。

### 2026-11-22 分片审查：28 片中 26 片的发现已核实并处理

- **方法**：按 `.codex-brief/review/shards.txt` 分 28 片，由 codex 并行只读审查（只报问题不改代码），每片要求逐文件读完并附覆盖表。报告里的每条发现都先读代码核实，再修复、写回归测试、跑定向测试和 clippy，按片提交（`6f51f2f` 到 `68b1ea2`）。S01（服务端）和 W01（网站和打包脚本）的报告因 codex 额度未到，之后补。
- **内核（K01–K15）**：守护的出口地址族贯穿 MITM 和规则集下载，MITM 上游登记为活动连接；共享策略子图只展开一次，组环路按全部自动分支检查；UDP 建立有总超时。重载时读不到的规则集保留原内容，MRS `+.` 只匹配子域，规则行自带的 `no-resolve` 保留，陈旧缓存回退记为更新失败，模板与签名成对保留。模块段名规范化后再判断本地文件，模块的 DNS 设置在合并时校验，模块下载先校验格式。DNS 用随机事务 ID 并校验问题段，SERVFAIL 不打断其他服务器，DoH 有大小上限，DoQ 遵守跟随出站，缓存有代次，超过 MTU 的回复截断并支持 TCP DNS；读不到系统 DNS 时不接管。SOCKS5 UDP 做 QUIC 嗅探，守护断开后拦截回包，被拒目标会重试。导入时 dialer 链路按整张图判断，支持 provider 里的链路和 base64 订阅，URI 用户信息里的 `+` 保留；sing-box 的 SSH 主机密钥、端口跳跃和跳跃间隔正确转换。控制 API 的 token 文件按描述符设置属主，订阅地址对无 token 的请求脱敏，accept 失败会重试。诊断脱敏补漏；REALITY/DER 越界和握手总量有上限；SS2022 回包有重放窗口，SSR `table` 拒绝而不是当明文；端口列表和跳跃间隔有上限；WireGuard 拒绝非单播地址并校验 ICMP 回包来源。
- **应用（A01–A10）**：配置与选择文件一起回滚；节点库改名同步守护，`use=*` 配置的已选节点也迁移；导入链路重名、订阅表单保留过滤参数、节点范围里“手动添加/链路”组、带过滤的智能配置迁移。守护自定义组只认自己的，组改名同步守护和 DNS 规则，编辑框打开后条目被改时提示重开，预设更新会重试且等所有配置都应用后才清除退役记录。规则“插到最前面”放在模板标记之前，“在本机修改此组”可保存，策略组候选包含节点库。重启后系统代理指向新端口，唤醒检查绑定恢复代次，轮询结果做代次检查。HTTP 重放流式计数且请求完成后才可重放；反馈脱敏补漏；`setGeneral` 写生效的那一行；定位参数的翻译能填入。Token 用量溢出与日志替换、Claude 卡片跟随后台账号；从任何地方切换配置都保留未保存的草稿。CI 脚本恢复 MITM 证书和 pf 规则。
- **没有改的**：VMess 16 位 nonce 回绕是协议设计，改了会打断 1 GB 以上的传输。菜单行 ID 跨文档唯一的做法会破坏辅助程序按 ID 对比菜单，已撤回，以后在协议里加文档代次（A10-02）。其余见 `deferred.md`。
- **验证**：每片修完跑了相关的内核定向测试、clippy 和 Swift 测试。剩下的失败都是本机回环环境导致的已知用例，与会话开始前的提交逐项对比过（router、reload、ruleset、guard/process/inbound、mitm）。有一处是改出来的：MITM 连接池的键加了地址族，测试仍用旧键，已在 K08 修正。会话开始前与当前版本的完整测试对比见下一条。
- **完整对比（2026-11-22）**：在会话开始前的提交（`3ab1c6b`）和当前版本上分别跑全部内核测试（按模块分批，每批限时 240 秒）和全部 App 测试。内核：去重后基线 632 项全部在当前版本里跑到，当前版本另多 23 项新测试；只在当前版本失败的是 `ruleset::tests::rule_list`，原因是 K02-05 让带 `no-resolve` 的 CIDR 改为匹配器，测试仍断言快速列表，已改测试并加了走完整路由判断的回归测试。App：只在当前版本失败的 `StoppedProbeTests` 两项和 `TakeoverLifecycleTests.testSystemProxyAction…` 要用 release 内核，基线目录没有 release 内核所以被跳过；当前版本里它们因本机连不上 127.0.0.1 而失败，不是回归。`RulesLogsPageTests` 的布局断言在基线上就失败。

### 2026-11-21 Third resume：继续逐区审查（进行中）

- **活动页分区**：完整读取 ActivityView、TrafficStats/View、SubscriptionTraffic、IPInfoView、ProxyChainView；修复活动速率与策略合计的 UInt64 溢出、订阅账本的跨节点/跨内核运行/改名累计溢出；IPInfoCard 的任务绑定 pageActive，隐藏后不再每 15 秒查询，返回恢复。全仓引用检索后删除无调用的 inlineStat/statistic 两段旧控件。
- **节点库分区**：固定异步校验的目标路径，校验前后比对原文、取消后不发布；文本编辑器提交打开时的快照；临时检查目录在准备失败时也清理；修正改名/删除的排序比较，订阅小时转秒限制乘法范围。新增临时文件回归覆盖旧编辑器、校验期间并发修改、取消及成功发布。
- **迁移分区**：完整读取 NodeLibraryMigration、ProfileStore、ProfileSnapshotLoader、ProfileDirectoryMonitor、ConfigDraft；移除提前改写选择文件的副作用；不再忽略暂存写入错误或四轮后未检查的结果；保留的配置不兼容时中止，过滤节点不能列出时中止。`ProfileFileEdits` 预先准备原文/新字节、检查并发修改、拒绝链接/非普通文件，在写入失败时恢复全部已尝试的文件；迁移最后才删除旧库，恢复备份及双选择文件改名共用此逻辑。未声称多文件断电原子性。
- **策略分区**：读取 PolicyBrowserView/GroupEditor/GroupSection/Organization/Presentation/Graph/CollapseState、StructuredConfig；关系图用全局访问集合遍历菱形共享子图，避免指数级重复与递归栈；链路显示最多展开 256 次，循环校验改为显式栈。编辑器补列节点库订阅（含空订阅），SCRIPT 规则纳入改名和删除保护。
- **账号扩展宿主分区**：读取 AccountUsageRefresh、CodexExtensionManager、CodexAccountSwitching/Login、ClaudeDesktopSession/LoginMonitor、ClaudeAccountsView、AccountExtensionKind/Card；扩展管道改为带截止时间与取消检查的非阻塞读写，关闭输入不触发 SIGPIPE，限制请求 4 MiB，退出时 TERM→KILL 并等待回收；旧 stdout 被子进程持有时也不再无限等待。账号扩展自身实现/共用协议和其余账户控件尚未逐行闭环。
- **共用控件分区（继续）**：完整读取 Components、Sheets、DesignSystem、SemanticColors、ActionControls、ResizableColumns/Sheet、LiveRates、PageScrollAlignment、ScrollRoom、ProblemNotice、FriendlyError、InteractiveMainActor；订阅预览绑定提交时的 URL/User-Agent，隐藏状态标记停动画，面板宽度及拖动拒绝非有限值、鼠标移开/视图移除平衡 resize cursor。全仓源码/测试/脚本/CI/文档检索后删除无调用的 PaneHeader.heading、旧 PolicyView 折叠状态/方法及 PolicyGroupCollapseState.swift 和只测试它的旧测试文件，合并相同的 glassButton 系统版本分支。Swift build 和相关纯测试 24 项通过，未做 UI/性能实测；DesktopCards、结构化编辑器、账户共用控件等还没闭环。
- **出口守护分区**：完整读取 EgressGuard/View、GuardAppScan、GuardFlowFeed、GuardPresetFeed；守护刷新绑定内核代次、配置和请求顺序（脚本/模块/规则集状态同步加代次检查），全机套接字/应用扫描在完成后复核上下文；通知去重按当前快照裁剪、应用查找缓存限制 512 项；拦截总数饱和、极端时间戳不溢出、非法 CIDR 前缀不匹配。守护字段拒绝引号/换行，检测 URL 有逗号时引用；链路编辑增加打开时的节点库快照和改名前校验。共享发现完成时合并当前发送记录，避免覆盖并发完成的记录。新守护回归 5 项和相关纯测试 24 项、root guard（筛选含 WireGuard）28 项、build/clippy 通过。自定义节点组与守护仍分两次保存，完整 UI/实际接管没测。
- **报告/诊断分区**：完整读取 Reports、DiagnosticsExport、FeedbackAttachments；自动内核异常上报去掉路由日志，恢复文案承诺的隐私边界；崩溃扫描移到后台，先校验普通文件并限读 2 MiB，拒绝链接/FIFO；Mach-O fat 偏移用精确整数转换并校验 UUID 命令长度，避免损坏文件触发溢出或跨命令读取。报告测试改用内存偏好，新增 2 GiB 稀疏文件/链接/FIFO/恶意 Mach-O 回归，与更新/输入合并 50 项通过。诊断 CLI 的超时与完整导出仍未验证，不把主文件阅读等同运行闭环。
- **更新驱动分区**：完整读取 Updater 和 UpdateWindow；下载累计饱和、appcast 长度转 Int64 采用 clamping，解包进度拒绝非有限值并限制 0–1；取消/完成先清空回调和关闭旧窗口，再执行回调，避免同步的新回调被清掉。更新/feed 6 项纯测试通过，没有运行 Sparkle 安装。
- **规则/模块/配置输入分区**：完整读取 RuleView、RulePageLoader、RuleSetsView、ModuleList、Scripts/View、ConfigView/ProfilesView/NewProfileSheet、SettingsViews/MaintenanceSettingsView、LanAccess；模块新增字段校验，订阅小时转秒逻辑共用。模块回归发现 Swift 将 CRLF 当作一个 Character，原有字符集合检查漏掉单 LF/CR；修复 9 个文件的 16 处校验，另补 allowedIPs 换行检查，跨表单回归覆盖 LF/CR/CRLF/U+2028/U+2029。尚未将结构化编辑控件/RuleCatalog 等整套链路称为审完。
- **验证**：输入/请求/规则集/脚本/策略 28 项通过；与报告/更新合并筛选 50 项通过，Swift build、root clippy 和 util 非回环 5 项通过。临时 shell 夹具覆盖忽略 TERM、进度后取消、提前关闭 stdin，连同模拟账号切换/登录等共 25 项通过；加上更新/feed 6 项，合并筛选共 31 项通过，Swift build 和 root clippy 通过。util 一项既有 TCP 回环超时，排除此项后 5 项通过。没有启动真实账号扩展或桌面端。策略/结构化配置/节点库 39 项、Swift build、root rule 定向测试与 clippy 通过。迁移/范围/文件事务 17 项、Swift build、root config 23 项与 clippy 通过；新增故障注入覆盖最后一次写入后失败、旧库删除回滚、新文件清除、过期快照与选择 JSON 损坏。节点库/范围/订阅/策略纯逻辑 20 项与 Swift build、root clippy、节点行往返通过；另 root clippy、stats 3 项；Swift build、20 项纯流量/IP/速率测试通过（包含新增大计数跨节点/重启/改名持久化回归）。没有运行应用、真实网络或访问实际账户数据。其余分区审查继续，尚未宣称全量完成。

### 2026-11-21 Second resume：授权流水、菜单身份与恢复安全（未全量完成）

- **决定与提交**：按 coordinator note 跳过已完成的决定 1；`1bbcaae` 完成授权流水与迁移/乱序退款，管理员编辑和延长在写事务内重读；`3fefb0a` 完成双向 Mach audit token、同包与团队校验及认证 ping。没有恢复旧 stash 或重做前轮提交。
- **继续修复**：`963db1d` 消除 MRS 长分支的平方级前缀拷贝，限制 MRS/SRS 域名展开并拒绝损坏/尾随数据；`cb9f5b1` 提前身份缓存按 transport/client/peer-port 分开、绑定代次、限制 4096 项和 32 个预取；`8b81d8e` 供应商计数溢出饱和、零台数不可用、旧授权成功/401/反激活不覆盖新登录，注入内存凭据/偏好/HTTP 做回归；删除经全仓引用检查无调用的 Keychain.resetCache。
- **恢复与生命周期**：`40bda56` 校验特权 DNS 备份和锁的所有者/权限/类型/硬链接数、拒绝符号链接/FIFO/超大文件，不覆盖发布新备份；Helper 拒绝大于 512 MiB 或复制中变长/变短的内核并清理失败暂存。`b43283c` 嵌入内核清理完才准重启、并发 stop 等待且不误发宿主 SIGTERM，QUIC poller 避免关闭时丢唤醒与锁内回调。
- **覆盖与限制**：补读 main/process/MRS/SRS/GeoSite/FFI/QUIC Initial/ICMP、API/SSE/License/Updater 主文件、MenuBridge 两端和 Helper/NE 文件；没有完成所有剩余页面、传输/导入/MITM/脚本、诊断/迁移、资源/英文键/脚本的逐行闭环，**全量审查仍未完成**，余项列在本页规划和任务报告。未声称查完全部死代码或测得应用流畅度改善。
- **验证**：每个分区提交前 root clippy 和定向测试通过；最终合并筛选 37 项内核测试、Swift build 与 57 项菜单/授权/SSE/feed/Helper 夹具通过（37 Helper + 20 App）。另有 root config 23 项、server 27 单元 + 30 内存流程通过，server clippy 与网站 JS 语法检查通过；三个既有 gateway/Turnstile TCP 回环测试按 brief 跳过。筛选有重叠，不把各轮次数相加为唯一总数。未运行应用/Helper/NE/菜单进程、真实 TUN/代理/DNS/pf、官方互通、CI、部署、打包或推送；未读取/改写实际 Sluice/账号 Library 数据。依赖 h3 警告与 russh future-incompat 保留。
- **测试环境**：Swift 可执行目标的 main.swift 顶层常量在 XCTest 导入时不会执行初始化；供隔离测试调用的逻辑所用常量放在函数或其他文件内，避免得到零值。DNS/许可证回归只用临时文件、模拟 setter、内存偏好/凭据与 URLProtocol；嵌入生命周期只用假线程和 Unix socketpair。

### 2026-11-21 系统审查：恢复遗留修改与稳定性修复（未全量完成）

- **覆盖与边界**：先恢复 Resume notes 的 stash，修好服务器编译并提交 HTTP 导出/Token 计数与订单事务；保留首轮七个提交。继续检查网络与守护、各出站的关键生产路径、API/统计/缓存/诊断、Core/接管/Helper、请求/日志/DNS/菜单及服务端源码。没有完成任务要求的所有文件逐行遍历，余项见上面的“审查补项”；不能把本条当成全系统审查完成证明。任务指定的分区短报告为 `.codex-brief/audit-result.md`，不另建进度报告。
- **修复**：规则深度/输入与重载身份、CONNECT 已缓冲握手、失败网络设置回滚；守护网络代次避免旧探测污染缓存。SS/SSR/VMess/mieru/Snell 与 Vision/ShadowTLS/obfs/mux/HTTP CONNECT/Upgrade 的流拥有后台任务，关闭/取消后释放静默对端；sing-mux 清理注册并限制错误正文。Hysteria2 响应消费保持边界，v1/v2 共用有界 UDP 重组、校验分片且不发送截短报文；AnyTLS 限制填充放大。模块 Unicode、导入地址分隔符、满额脚本存储、API 缺少名称的切片 panic、诊断转义密码与全局节点库地址脱敏及日志超大写入均已处理。
- **应用/服务端**：保留跨读取片段的 UTF-8，地区检查绑定配置/内核代次，cURL 方法转义，Token 非负与饱和运算；团队签名预设更新、厂商前缀边界、请求详情拖动起点及菜单绘制/操作变化。订单状态/授权事务提交，退款不覆盖后续授权；登录事务复核当前密钥、名额和试用，Argon2 限并发/队列且取消后仍占用计算名额；报告文件名编码、计数溢出、管理员共享校验与守护决定归属、日期校验、限流存储上限与满表清理节流。
- **移除/共用**：删除无调用的旧节点添加/最终组编辑/非流式测速/订阅包装函数、被登录事务替换的五个存储函数、旧请求卡片与 `RequestApplicationGroup.swift` 及旧测试夹具；引用检索覆盖源码、脚本、CI 和文档。共用流持有器、JSON 转义、UDP 分片、缓存所有者定位、管理员鉴权和 `PaneResize`；AGENTS 代码地图、README、已有用户/API 文档同步。
- **验证**：各分区提交前 root clippy 与定向内核测试通过；网络/守护一组 59 项，SSR 14、VMess/VLESS 12、Hysteria v1/v2/分片 20、AnyTLS 13、mieru 3、sing-mux 5、Snell 5、HTTP CONNECT 4、obfs/ShadowTLS/Vision/Upgrade 15、API/统计/连接 14、诊断/缓存 20（1 个既有特权测试忽略）分别通过，筛选之间有重叠，不累加为总数。Swift build 及 HTTP/Token 16、Core/AppPicker/订阅组 15、守护 9、请求表现/速率/日志/守护 20、纯菜单协议 4 项分别通过。服务器最终 25 项单元 + 30 项内存流程通过，跳过已知 `gateway_*`/`turnstile_*` 三项 TCP 回环测试，server clippy 通过。
- **未验证/现有失败**：本机 TCP 回环既有问题仍在，早期 router 筛选 10 个回环用例失败；旧 HTTP 详情夹具同样在 connect 超时，已改 duplex 并通过。流式策略探测、token 清理等其余回环测试未全跑。未运行完整本机诊断导出、实际系统代理/TUN/Helper/NE 或菜单辅助程序，不改用户 Sluice/账号数据；未做官方独立服务端互通、性能压测、截图、打包、部署或发布。依赖 h3 生命周期警告、russh future-incompat 和未覆盖区域的 Swift 警告仍待另行处理。

### 2026-11-21 脚本阶段 5：使用说明与规划同步

- **做了什么**：第 7 节加入六种脚本的配置、输入/输出、正文处理、接口、限制和 API；第 10 节不再把 Script/Module 标为未实现，保持“导入只取节点”的产品边界。同步 README、AGENTS 代码地图和测试矩阵，移除已经过时的设计/待定问题，规划 C 第 2 项标完成。
- **验证**：沿用阶段 4 的 93 项脚本相关内核测试、配置/规则/模块 30 项、Swift 16 项、clippy、release/staticlib 与当前库的 NE 重链接；校对文档与接口、符号、链接，`git diff --check` 通过。所有手工项目的结果栏保持空白。
- **留下的问题**：S-01–S-05 真实验证尚未执行，未做打包/公证/发布；可选的非特权子进程、WebView/generic、Loon/QX、brotli 和媒体通知不在本次实现范围。未触碰用户 Library 数据、运行中的 Sluice 或系统网络。

### 2026-11-21 脚本阶段 4：集成、边界和构建验证

- **做了什么**：补充原创兼容夹具和内存 origin/控制 API 测试。修正 abort 关闭 HTTP/HTTP3 请求并保留记录、模拟响应也走响应脚本与静态重写、显式策略组解析、域名分流与已校验 IP 固定、防止 DNS 重入、跨 HTTP 回调的 Cookie、取消任务、未处理 Promise 异常和资源上限。CLI route 绑定宿主，能调用完整的脚本桥接。
- **验证**：`cargo test --lib -- script --skip reload:: --skip api::tests::subscriptions_endpoint` 93 项通过（含 200 并发、满队列、QuickJS 中断/内存/Realm、双工 HTTP 顺序/gzip/abort、HTTP 客户端、API 鉴权/手动运行、模块和导入）；另跑 config 23、rule 4、module 3 项通过。`cargo clippy --all-targets -- -D warnings` 通过；Swift build 与 ScriptTests/CommandPaletteTests/ModuleConfigTests/HTTPExchangeTests 共 16 项通过，英文 strings lint 通过。原始 `-- script` 会匹配 subscription，三个已知回环测试失败后中止，以上筛选避开它们。
- **体积与内存**：ARM64 release 内核约 35.7 MiB、staticlib 89.1 MiB；已编译并链接进 SluiceTunnel（Debug 可执行文件约 39.5 MiB）（仅构建，不打包、不运行）。20 个脚本、每 worker 16 MiB 限额的独立测试进程 RSS 从 10224 到 29504 KiB；这不是实际 NE 沙盒的常驻内存或系统上限验证。C 构建用 `MACOSX_DEPLOYMENT_TARGET=14.0 CFLAGS=-mmacosx-version-min=14.0`。
- **留下的问题**：依赖原有 h3 生命周期警告与 russh future-incompat 提示仍在；真实 NE/Helper、系统通知、睡眠后 cron、远程更新和界面视觉留在手工测试清单，不操作本机运行中的 Sluice 或网络。

### 2026-11-21 脚本应用页与通知

- **做了什么**：`Scripts.swift` / `ScriptsView.swift` 在“规则”增加“脚本”标签，显示类型、触发条件、来源/哈希、上次执行与错误，配置和全局开关写回配置，模块脚本提供本次内核的开关（热重载保留）；cron 可点“运行”或经命令面板执行。HTTP 详情显示脚本执行和 debug 输出。通知 SSE 与断线/隐藏窗口补取共用 ID 去重，进入 `AppEvents` 和 `UNUserNotificationCenter`，只在用户点击时打开 HTTP(S) 链接；新增文案补英文。
- **验证**：`swift build` 通过，新增纯模型测试覆盖文本保存、API 解码、通知去重/安全链接、命令面板和旧内核兼容；没有运行应用或写用户数据。相关完整测试结果在最终验证记录补齐。
- **下一步**：补内存集成、并发和边界测试，跑 clippy、Swift 测试、staticlib/NE 编译，然后整理用户文档。系统通知和页面视觉仍待手工验证。

### 2026-11-21 脚本阶段 2：规则、DNS、事件和定时任务

- **做了什么**：`Matcher::Script` 与每次决策缓存、`requires-resolve`，Host DNS 脚本与可选 TTL 缓存，内部/引导/节点域名解析跳过脚本；六种脚本类型、croner 五/六段表达式、睡眠期间不补跑、启动/重载/网络/通知事件。`$notification` 经 SSE 发布并保留 50 条，手动执行 cron 端点、全局 scripting 开关、网络与环境、GeoIP/ASN/ungzip 和有限的进程内策略接口；远程脚本按更新间隔重载，哈希变化发事件。
- **验证**：执行宿主和规则/事件/cron/引用检查共 11 项精确测试，另加 DNS 真实线包缓存与导入测试；均使用内存或临时目录，完整结果在最终验证记录补齐。
- **下一步**：macOS 的脚本标签、开关、运行与通知展示；NE/Helper 的真实运行和内存仍需发布前手工验证。

### 2026-11-21 脚本阶段 0/1：执行宿主与 HTTP 钩子

- **做了什么**：`src/script/` 引入 QuickJS-NG（rquickjs），两个工作线程、256 项有界队列、每次新 Context、字节码缓存、强制时限与内存/栈限制；配置严格解析，MITM 请求/响应脚本、二进制和多值头、压缩正文、存储、定时器和经 Router 的 HTTP 客户端；模块可前置脚本，相对资源按模块来源定位，远程模块禁止本地文件。请求详情和 `/v1/scripts` 返回执行状态。
- **验证**：执行宿主 6 项测试通过（返回值、超时、内存炸弹后的恢复、隔离、存储及地址限制）；HTTP 钩子使用内存正文验证，精确测试结果在后续阶段统一补齐。`cargo test --lib -- script` 同时匹配 subscription，命中了已知回环下载失败，改用精确模块筛选。
- **下一步**：规则、DNS、事件、cron 与通知，再接应用页；未启动应用或操作本机网络。

新的放在最上面。每条写做了什么、在哪、怎么验证的，以及留下的问题。
### 2026-11-21 无用代码与文案清理、审查遗留的测试回归

- **删除**：应用里没有任何调用的 `ApplicationRequestPicker.swift`、`AppEvents.hasItems`、`splitRate`/`splitBytes`、`DS.accentFill`、`MenuColumnView.arrowGap`、`RequestMenu.nsMenu`、`ExtensionsView.accountTool`、`TokenLogScanner.completeLines`、`Core.seedRequestsForTesting`/`upRate`/`downRate`（逐个在 Swift、Rust、脚本、CI 和文档里检索确认）；英文文案里中文原文已不在任何源码中的 505 条（只含格式符、无法靠文本确认的条目保留）。设计规范里列出的 `glassTile`、`sidebarSelection`、`warnFill` 保留；系统和 Sparkle 按名称回调的委托方法不算无用。
- **修复的回归**（审查期间引入、`swift test` 全量运行才发现）：规则编辑器缺少 `SCRIPT` 的类型说明；“规则”页第四个标签（脚本）让页头在最窄窗口下超宽，切换器从 340 缩到 280；出口守护的旧测试仍认为只剩团队标识的守护应被丢弃（团队标识守护是有意支持的，改测试）；菜单桥测试在未打包时期待请求成功，而身份校验会拒绝无法证明来源的请求（改为验证拒绝）。
- **验证**：`swift build`、`plutil -lint`；`swift test` 全量只剩已知依赖 127.0.0.1 的套件（E2ELaunch、GlobalNodeTest、GroupTestHTTPStream、GuardFlowFeed、StoppedProbe、TakeoverLifecycle）失败，改动前同样失败。
- **留下的问题**：全量逐行审查仍未完成（桌面卡片、结构化编辑器等界面，内核、导入、MITM、脚本的剩余文件），见 `.codex-brief/audit-result.md`。
### 2026-11-21 服务端订单：报价时效与待付上限（审查遗留决定 1）

- **决定**：待付订单的报价 24 小时内有效，过期后状态改为 `expired`，不能再确认付款；每个账户最多 3 笔待付订单，第 4 笔不再报错，而是取消最早的一笔。管理员改授权与付款结算各自在一个事务里、在事务内重新读取当前授权（`settle_order` 已是这样）。
- **做了什么**：`server/src/store.rs` 新增 `ORDER_TTL`、`MAX_PENDING`、`make_room_for_order`，`settle_order` 确认付款前检查报价时效；`billing::create_order` 改用 `make_room_for_order`。网站加了 `order.expired` 文案，`website/AUTH.md` 写明规则。
- **验证**：`store::tests::stale_quotes_expire_and_new_orders_make_room`；`tests/flows.rs` 的第 4 笔订单改为取消最早一笔；服务端 26 单元 + 30 流程测试和 clippy 通过（3 个回环测试跳过）。
- **留下的问题**：退款改成授权流水、菜单栏通信身份校验和剩余的逐行审查交给 Codex（`.codex-brief/audit.md` 的 “Second resume”）。
### 2026-11-21 规划 C：策略编辑器

- **做了什么**：批量编辑（多选、批量改、删、上下移）在 `StructuredConfigEditors` 里已经有。新增：拖动排序（`StructuredConfig.moveBatch(_:before:in:)`，拖一行或它所在的选中行放到目标行前面，规则和策略组都可以）；引用关系图（`PolicyGraph.swift`：纯模型 `PolicyGraph` 从已载入的组和规则算出入口、上下游、没被引用的组、循环引用和最终出口，`PolicyGraphSheet` 在“策略”页右上角打开，左边是可展开的树，右边是选中项的上下游）；从请求打开规则（`RequestIntent.showRule`，菜单项“在规则中查看”，`Core.focusedRule` 让“规则”页清除搜索、滚到那条并标出）。
- **验证**：`ConfigBatchEditingTests.testDraggingRowsPutsThemInFrontOfTheDropTargetInTheirOrder`；`PolicyGraphTests`（入口顺序、默认出口、上游、没被引用的组、循环、出口不因循环卡住；请求菜单有“在规则中查看”，规则名的宽松比较）；`swift build` 通过。
- **留下的问题**：界面没有截图确认；拖动只在配置的结构化编辑器里，“规则”页的只读列表不能拖。
### 2026-11-21 规划 C：局域网连接与网关模式

- **做了什么**：`[General]` 新键 `allow-lan`（解析时把 HTTP、SOCKS5 监听的主机改成 0.0.0.0）、`lan-auth = user:password`、`lan-allowed-ips`、`gateway-mode`。`inbound::LanPolicy`（在 `Router` 里，随重载更新）：非本机来源只接受允许的地址（默认私有地址）；设了认证时，HTTP 要 `Proxy-Authorization: Basic`（否则 407），SOCKS5 要 RFC 1929 用户名密码。系统扩展的监听经 `http_conn`/`socks5_conn` 走同样的检查。网关模式在 `start_tun`（Helper 后端）里：`sysnet::ForwardingGuard` 打开 IPv4/IPv6 转发并在退出时恢复，`tun::serve_lan_dns` 在 0.0.0.0:53 用假 IP DNS 回答允许的设备；系统扩展后端只记一条警告。没开增强模式时网关模式不生效也不报错（应用关闭增强模式时会写 `enhanced-mode = false`）。应用：`LanAccess.swift`（`LanSettings` 读写这几个键，“设置 › 代理服务”里的“局域网连接”卡片和设置表单），`ConfigSummary` 把 `allow-lan`、`gateway-mode` 算进需要重启的变化。
- **验证**：`inbound::tests::lan_clients_are_limited_to_private_addresses_and_may_have_to_authenticate`（监听改写、默认与自定义地址范围、HTTP 认证、SOCKS5 用户名密码对错、只提供无认证的客户端被拒）；应用 `LanSettingsTests`；clippy、`swift build` 通过。
- **留下的问题**：网关模式会改动本机网络，按约定没有在这台机器上实测（IP 转发、53 端口、其他设备的流量进入隧道都没验证）；ipstack 对非本机来源的包是否全部接受也要实测确认。
### 2026-11-21 规划 C：规则集管理

- **做了什么**：内核的 `RuleSet` 记下每次载入的结果（`SetStatus`：更新时间、条目数、来自文件/网络/缓存、失败原因）和命中次数（`Router::eval` 里规则集或 GEOSITE 命中时加一）。同一来源在每条规则里各有一份，`Router::rule_set_usage` 按来源归并，并列出用到它的规则（序号、规则、策略）。新端点 `GET /v1/rulesets`、`POST /v1/rulesets/update`（`Reloader::update_rule_sets`，逐个强制下载，失败的保留原内容）。应用 `RuleSetsView.swift` 是“规则”页的第三个标签：运行时显示上面这些，停止时从配置文本读出规则集（`RuleSetSources`，含嵌套在逻辑规则里的），另列其他配置用到的规则集。
- **验证**：`ruleset::tests::sets_record_their_last_load_hits_and_the_rules_that_use_them`（两条规则用同一文件归为一组、载入状态、文件不存在时记下原因、只有作出决定的规则计入命中）；应用 `RuleSetSourcesTests`；clippy、`swift build` 通过。
- **留下的问题**：命中次数在每次重载后从零开始；路由测试（`/v1/route`）也会计入命中；界面没有截图确认。
### 2026-11-21 规划 C：模块（Module）

- **做了什么**：内核 `src/module.rs`：配置的 `[Module]` 行（`名称 = 路径或地址, enabled, argument, update-interval`）解析进 `Config::modules`；`module::apply` 在 `reload::build_inner` 和 `catalog` 最开始，把启用的模块按设计文档的规则合并进配置原文（`Config::source`）再解析：可前置的各节插到最前（列在前面的模块优先，模块的 `FINAL` 不要），`[General]` 只许可移植的键、`[MITM]` 只许 `hostname`，支持 `%APPEND%`/`%INSERT%`、`{{{参数}}}`、`#!system`、`#!requirement`；规则引用的策略必须是配置或节点库已有的。载入时不合规或读不到的模块只跳过它自己，结果在 `Config::module_status`（`GET /v1/modules`、`catalog` 的 `modules`）；严格检查拒绝内容不合规和本地文件不存在，远程下载失败不拒绝。`sluice module-preview` 给应用的添加表单用。设计文档的待定问题按建议定：模块存在配置里、运行时只跳过出错的模块、列在前面的优先。应用：`ModuleList.swift`（`ModuleEntry` 读写 `[Module]` 行、`ModuleConfig.setting` 整节改写并保留注释、`ModulesView` 卡片列表、`AddModuleSheet` 先读取后添加、`ModuleArgumentsSheet`），“规则”页加“规则 / 模块”切换（`RulesPageSwitch`）。
- **验证**：`module::tests`（参数、列出顺序、`FINAL` 不要、`%APPEND%`/`%INSERT%`、Host；引用不存在的策略、改监听口、带节点、`#!system=ios`、文件不存在、停用的模块各自的结果，严格检查拒绝；行的读写、`#!requirement`、预览）；应用 `ModuleConfigTests`（行的往返、整节改写保留注释和其他节、删除最后一个模块去掉整节、状态解码）；`swift build`、clippy 通过。
- **留下的问题**：界面没有截图确认；含 `[Script]` 的限制已在脚本阶段解除；没有用真实的公开模块测试。
### 2026-11-21 规划 B：mieru

- **做了什么**：`src/mieru.rs`，按 mieru 的协议文档和 `pkg/protocol` 写的 TCP 客户端：密钥 `PBKDF2-HMAC-SHA256(SHA256(密码‖0‖用户名), SHA256(按 2 分钟取整的 Unix 秒), 64 次, 32 字节)`；每个方向 XChaCha20-Poly1305，24 字节初始 nonce 明文先发，之后每次加解密前加一，客户端的初始 nonce 末 4 字节是用户提示；段是 32 字节元数据单独加密（48 字节），数据段带前后填充；TCP 上没有确认和窗口。每个连接一条新的 TCP 连接、一个会话，打开会话的段里带 `05 01 00 地址` 请求，读到 `05 00 00 地址` 回复后才把数据交给应用；UDP 用 `UDP ASSOCIATE` 后按 `00 长度 SOCKS-UDP 包 ff` 在会话里传。节点行 `mieru, 服务器, 端口, username, password, port-range`，YAML `type: mieru`（只有 `port-range` 时也行）；在链路里作为最后一跳可用。
- **不做的**：mieru 的 UDP 传输（`transport: UDP`，有确认、重传和窗口，要另写一套）、低熵模式、多个会话复用一条连接（`multiplexing`，只影响性能）。
- **验证**：`mieru::tests` 用按文档写的测试服务端检查用户提示、请求随打开会话的段一起发出、回复分两段到达时正确去掉、30 KB 往返和关闭会话；密钥按 2 分钟一档，并和逐步写出的构造一致；nonce 按大端整数进位。节点对照里 mihomo 示例的 mieru 节点现在能导入（基线已更新）。
- **留下的问题**：没有和真实的 mieru 服务端互通；UDP 包在会话里的格式只按文档写，没有对照代码。
### 2026-11-21 规划 B：Hysteria 的 Brutal 拥塞控制

- **做了什么**：`src/brutal.rs` 是 quinn 的拥塞控制器，按 Hysteria 的算法：窗口 = 速率 × 平滑 RTT × 2 ÷ 确认率，确认率取最近 5 个一秒槽里确认与丢失的包数，样本不足 50 时为 1，最低 0.8。速率共享（`BrutalConfig.rate`），握手后可以调整。Hysteria v1 每次建连都用 Brutal，先按 `up`，服务器的 hello 给出接收速率后改用它（以前上传用 quinn 默认的 Cubic）。Hysteria 2 新增节点参数 `up`、`down`（节点行、YAML、sing-box 的 `up_mbps`/`down_mbps`；以前这两个参数被当作性能参数丢掉）：认证时把 `down` 填进 `Hysteria-CC-RX`，有 `up` 且服务器没回 `auto` 时上传改用 Brutal，速率取 `up` 和服务器接收速率的较小值，否则用 BBR。quinn 的连接不能中途换控制器，所以 Hysteria 2 用 `SwitchConfig`：两个控制器同时接收事件，由认证结果决定用哪个的窗口。新增依赖 `quinn-proto`（quinn 本身就用这个 crate，只为写出 `RttEstimator` 类型）。
- **验证**：`brutal::tests`（窗口随速率、RTT、确认率变化，丢包到下限为止，旧槽 5 秒后作废，共享速率可调；切换器先用 BBR 后用 Brutal）；`hysteria2::tests::uploads_use_brutal_only_with_an_up_rate_and_no_auto_from_the_server`；Hysteria v1 的内存服务端测试在 Brutal 下照常通过。
- **留下的问题**：quinn 的发送节奏按窗口和 RTT 计算，没有 Hysteria 自带的按速率发送的节拍器，突发会比官方客户端大一些；没有和官方服务端实测吞吐。
### 2026-11-21 规划 B：juicity

- **做了什么**：`src/juicity.rs`，按参考客户端（daeuniverse/outbound）实现：QUIC（TLS 1.3，ALPN `h3`，拥塞控制 bbr/cubic/new_reno），每条连接在单向流上发一次 `0x00 0x00 uuid token`（令牌是 TLS 导出值，标签是 UUID 原始字节，上下文是密码），不等回复；TCP 流以 `0x01 地址` 开头，UDP 流以 `0x03 地址` 开头，之后每个包 `地址 长度 数据`（和 sing-mux 的包格式相同，复用 `udp::Framing::SingMux`）。地址按参考客户端用 SOCKS 式类型字节（规范文档里的表与代码不一致，以代码为准）。`pinned-certchain-sha256` 用自定义证书校验比较整条链的哈希。节点行、`juicity://` 链接和 YAML `type: juicity` 都能读；mihomo 不支持 juicity，所以节点对照里没有它。
- **验证**：`juicity::tests` 用内存 QUIC 对端检查认证令牌、证书链哈希、TCP 和 UDP（两个不同地址的包），换一张证书时连接失败；链接与节点行往返。
- **留下的问题**：没有和真实的 juicity-server 互通。
### 2026-11-21 规划 B：sing-mux 多路复用

- **做了什么**：`src/singmux.rs`。Shadowsocks、VMess、VLESS（无 flow）、Trojan 节点的 `smux=true`（YAML `smux: {enabled: true}`）：每个节点一条会话（`Outbound::Mux`，经节点连接 `sp.mux.sing-box.arpa:444`），连接是会话里的流，流请求为 2 字节标志加 SOCKS 式地址，响应状态在第一次读取时检查（失败时把服务端的错误文字作为读取错误）。会话协议 `smux`（xtaci/smux v1，客户端流号 3、5、7…，帧头小端）和 `h2mux`（HTTP/2 直连，每个流一个 `CONNECT localhost`，默认）；`smux-padding` 按 sing-mux 的规则给前 16 次读写各加 256–767 字节填充；UDP 用包带地址模式（`udp::Framing::SingMux`），`smux-only-tcp` 时走节点自己的 UDP。会话断开后重建；在链路里每个连接单独建会话（`connect_unshared`），否则会绕过链路。配置里是 `ProxyDef::Muxed` 包装，节点行 `smux=true, smux-protocol=…, smux-padding=true, smux-only-tcp=true`。
- **不做的**：yamux（帧格式和窗口更新要另写一套，订阅里少见）；Brutal（要两端的 Linux 内核模块，macOS 做不了）。这两种节点跳过并写明原因。`max-connections` 等只影响会话分配，不使用。
- **验证**：`singmux::tests` 用测试服务端跑 smux 和 h2mux、有无填充，三个并发流（含 200 KB）、远端拒绝的错误文字、UDP 每个包保留自己的地址；`yaml_nodes::tests::smux_rides_on_ss_vmess_vless_and_trojan_and_survives_the_node_line`；节点对照样本加了两个 smux 节点，和 mihomo 一致。
- **留下的问题**：没有和真实的 sing-box、mihomo 服务端互通（等 `CI` 重新启用后加进 interop）。
### 2026-11-21 节点库改造第 8 步：验证

- **真实配置迁移**：新增只在设置 `SLUICE_MIGRATION_SAMPLE=<profiles 目录>` 时运行的 `NodeLibraryMigrationCoreTests.testARealProfilesFolderMovesWithTheSameRouting`：把目录复制到临时位置（原目录不写），迁移前后对每份配置的 9 个常见目标跑 `sluice route` 比较。用本机 3 份真实配置运行：移入 2 个订阅，没有需要处理的配置，27 个路由判断全部一致（含经真实订阅节点的出口）。
- **测试**：应用相关 43 个测试通过；内核按模块跑 profile_import、yaml_nodes、config、singbox、subscription、transport、vless、vmess、hysteria、tuic，只有已知的回环测试失败（本机 127.0.0.1 不通，和改动前相同）；clippy 通过；节点对照无新差异。
- **没做到的**：界面截图。本机正在运行正式版 Sluice（经 Helper 的增强模式），开发版没有单独的数据目录，启动它会对正式版正在用的配置做迁移，所以没有启动；需要在没有其他 Sluice 运行的机器上，或给应用加数据目录参数后再做。GitHub `CI` 仍被停用，interop 没跑。
### 2026-11-21 节点库改造第 6 步：删除过时代码、节点级对照

- **做了什么**：内核删除订阅库第一版（`resolve_library`、`LIBRARY_FILE`）和 `import-profile` 命令；外部来源的 `import-groups` 在载入时报错，提示打开 Sluice 转换（`Config::allow_followed_sources` 只给迁移用的 `detach-profile` 和测试打开）；完整导入的转换代码改为只在测试里编译，留作对照。应用删除导入完整配置窗口、订阅库第一版的界面和函数、导入上报，`SubscriptionLibrary.swift` 只剩迁移用的读取。两处判断留作长期兼容规则。
- **节点对照**：`scripts/ci/node_compat.py` 取代 `import_compat.py`：同一文件交给 `sluice import-nodes` 和 mihomo（每个条目单独 `mihomo -t`，再整体载入读 `/proxies`），逐节点比较取舍、协议和 `dialer-proxy` 链路。基线 `node-compat-baseline.json`，每周工作流 `node-compat.yml`。
- **对照发现并修好的**：VMess/VLESS 的 `uuid` 写成普通文字时按 Xray/mihomo 的规则映射成 UUID（`vless::parse_user_id`，最长 30 字节）；VMess `network: http`（TCP 上的 HTTP 头伪装）新增为传输层 `Layer::HttpHeader`，YAML `http-opts`、vmess 链接 `type: http`、vless/trojan 链接 `headerType=http` 都能读，节点行写作 `http-header=true, ws-path=…, ws-headers=…`；之前 vmess 链接里的 `type: http` 被静默忽略，现在按伪装处理。`subscription_live.py` 改用订阅配置。
- **验证**：`vless::tests`（Xray 文档里 `example` 的映射值）、`transport::tests::http_header_camouflage_sends_one_request_head_and_drops_one_response_head`、`yaml_nodes::tests::vmess_http_camouflage_keeps_its_path_host_and_headers_through_the_node_line`、`subscription::tests::to_line_roundtrips`（链接）；clippy 通过；节点对照无新差异。应用 `swift build` 通过。
- **留下的问题**：HTTP 头伪装没有和真实 Xray 服务端互通；mihomo 示例里还跳过的有 SSR `auth_sha1_v4`、snell 和 ss 配 shadow-tls 时的指纹、VMess `h2-opts`/`mkcp`、mieru（规划 B）以及 Sluice 不做的协议（tailscale、openvpn 等）。
### 2026-11-21 节点库改造第 5 步：升级迁移

- **做了什么**：升级后首次启动时，把每份配置自己的订阅、手动节点、只由节点组成的链路、旧式 `policy-path` 组和订阅库第一版的引用移进节点库；跟随型完整导入从最后一次下载停止跟随，转不了的不动并标“需要处理”（可“只保留本地组和规则”）；每份配置迁移后都经内核检查，不通过的保持原样；全部文件先备份，节点页 30 天内可恢复；完成后发一条通知，配置列表标出需要处理和需要检查的配置。
- **修的问题**：迁移时没动的配置会因为和节点库重名而载不进来（现在保留它们的名字）；节点库里一个下载不了的订阅会让所有配置的严格检查失败（现在只算这条订阅的错误）。
- **验证**：`NodeLibraryMigrationTests`（6 个纯函数测试：同地址合并、重名、过滤、智能配置范围、旧式组、订阅库第一版引用、过滤混用的提示）；`NodeLibraryMigrationCoreTests`（2 个，用真实内核：迁移前后 `sluice route` 结果一致、已选节点跟着改名、只迁移一次、恢复后文件和选择回到原样；完整导入一份转成自定义、来源读不到的一份原样保留并标出，之后可手动转换）；内核新增 `a_broken_library_subscription_is_its_own_error_not_every_profiles`；相关内核测试 209 个和 clippy 通过。
- **留下的问题**：启动时的检查只做结构检查（不下载），迁移前后的路由对照只在测试里做；界面没有截图确认。
### 2026-11-21 节点库改造第 4 步（4.6）：英文文案

- 第 4 步新增的界面文案补了 90 条英文（`Localization/en.lproj/Localizable.strings`，`plutil -lint` 通过）。查找方法：`git diff main...HEAD -- apps/macos/Sources` 里新增行的中文字面量，去掉已有的键；编译器的 `-emit-localized-strings` 对这些写法抽不出键，不能依赖。
- 第 4 步完成。
### 2026-11-21 节点库改造第 4 步（4.5）：首页、命令面板、入口

- **做了什么**：首页订阅流量卡片按紧急程度排序（过期或用完 → 一周内到期或用了九成 → 其余按今日流量），不列模板（`SubscriptionStatus.urgency`、`SubscriptionTrafficLedger.sources(for:)`），全部订阅本来就由内核载入。命令面板去掉“导入完整配置”和“订阅库”，加“添加订阅”“添加节点”（`PaletteCommand.Action.addNodes`，经 `Core.requestedNodesIntent` 打开节点页的表单，页面已打开时也生效）。侧栏切换器和“配置文件”页去掉“导入完整配置…”，智能配置显示“智能配置 · 托管”。“配置文件”页加“编辑节点库…”（`NodeLibraryTextSheet`，保存经 `Core.saveLibraryText` → 内核结构检查）。
- **验证**：相关 Swift 测试 51 个通过（含新的 `SubscriptionTrafficOrderTests`）。界面没有截图确认。
### 2026-11-21 节点库改造第 4 步（4.4）：智能配置的节点范围

- **做了什么**：配置列表里智能配置的菜单多了“节点范围…”（`NodeScopeSheet`）：默认“使用全部节点”，关掉后用 `NodeChecklist` 按订阅分组勾选，整组勾选写 `subscription =`，单个订阅节点写服务器身份，手动节点和链路写名称（`NodeScope.from` / `picked` / `read` / `write`，`Core.setNodeScope`）。`sluice catalog` 输出 `node_scope_missing`，节点页在范围里有节点消失时提示。“停止跟随模板…”改名“取消托管…”，确认框说明会变成自定义配置。
- **验证**：`NodeScopeTests`（2 个）通过；`swift build` 通过。界面没有截图确认。
- **留下的问题**：只勾了部分节点的订阅出现新节点时，暂时没有单独提示（分不清是新节点还是刻意没勾的）。
### 2026-11-21 节点库改造第 4 步（4.3）：新建配置

- **做了什么**：新建配置窗口改为“自定义配置”（默认）和“智能配置（新手）”。自定义可选起点：空白（`默认出口 = select, use=*` 加 `FINAL,默认出口`），或复制 Sluice 规则（中国大陆 / 其他地区，生成智能配置后立刻取消托管，组和规则变成本地内容）。智能配置不再往配置里写订阅：窗口里填的地址先存进节点库，节点库为空时必须填。`sluice smart-profile` 不再需要订阅参数，默认出口用 `use=*`。窗口里去掉了“使用其他配置中的订阅”和“导入完整配置”链接。
- **修了一个已有问题**：智能配置“取消托管”（停止跟随模板）以前会留下 `template=true` 而去掉 `import-groups`，生成的配置载入失败；而且复制出来的组只按配置自己的订阅取节点。现在模板那一行整行去掉，组按全部节点（`use=*`）取，和载入时一致（`profile_import::detach`、`detach_text` 的 `template` 参数）。
- **验证**：新增内核测试 `cancelling_management_of_a_smart_profile_leaves_its_rules_on_every_node`、应用测试 `testNewProfilesTakeNodesFromTheLibraryAndNeverHoldSubscriptions`（三种新建方式，用真实内核）。

### 2026-11-21 节点库改造第 4 步（4.1、4.2）：节点页和添加流程

- **做了什么**：节点页和订阅页改用节点库；删除和改名用共用表单（逐份配置列影响）；添加节点支持多条和文件，显示跳过原因；添加订阅先预览再保存；链路改存节点库；节点库写入前用新增的 `sluice check --structure` 检查。
- **验证**：`swift build` 通过；`NodeLibraryCoreTests` 新增 `testChainsAreNodesOnlyAndABrokenLibraryNeverReachesTheFile`（链路只能由节点组成，坏的节点库写不进去）；相关 Swift 测试 39 个通过；clippy 通过。界面没有截图确认。
- **留下的问题**：新文案的英文在 4.6 一起补。

### 2026-11-20 节点库改造第 3 步：应用数据层

- **做了什么**：`NodeLibrary.swift` 的纯函数（名称、添加、改名、删除及影响分析）和 `Core` 上的操作（添加订阅、添加粘贴的节点、跨配置改名和删除、影响分析）；`saveProfileText` 增加按任意映射迁移已选节点的版本，`profiles()`、`runDownloadTool` 改为内部可见。
- **验证**：`NodeLibraryTests`（4 个）和用真实内核跑的 `NodeLibraryCoreTests`（3 个：改名同步两份配置和已选节点、规则挡住删除、粘贴节点重名加编号）通过；需要 `SLUICE_CORE` 或 `target/release/sluice`，没有时跳过。
- **下一步**：第 4 步，界面。

### 2026-11-20 节点库改造第 2 步：导入只取节点

- **做了什么**：完整配置订阅的 `proxy-providers` 节点算在这一条订阅名下（不再拆成多条订阅），provider 用不了时记进跳过清单；普通订阅里的 `dialer-proxy` 变成订阅内的链路，前置是来源里的策略组或成环时跳过并说明；新增 `sluice import-nodes`，把粘贴内容转成节点库的节点行和链路。
- **修了一个正确性问题**：以前普通订阅（智能配置用的就是它）里带 `dialer-proxy` 的节点，前置代理被悄悄丢掉，节点直连。
- **顺序调整**：“外部托管配置载入报错”挪到第 6 步。
- **验证**：新增 `a_subscription_keeps_its_dialer_chains_and_never_drops_one_silently`、`a_full_configs_providers_are_nodes_of_that_one_subscription`、`pasted_nodes_become_library_lines_with_their_chains`；相关内核测试 207 个和 clippy 通过。
- **留下的问题**：两处过渡判断（见规划 A 第 6 步）要在删掉复制型完整导入后去掉；provider 无法使用时跳过清单里只有原因键，没有 provider 名称。

### 2026-11-20 节点库改造第 1 步：内核节点库

- **做了什么**：内核读 `nodes.library`（订阅、手动节点、链路），合并进每份配置并检查和配置里的名称冲突；`use=*` 和模板的“全部”统一成范围内的全部节点（订阅节点、手动节点、节点库链路）；`[Node Scope]` 按整条订阅、服务器身份、名称收窄；链路按最后一跳归地区和过滤；节点范围里消失的节点计入 `node_scope_missing`。
- **顺带修正**：两跳、最后一跳是订阅节点的手写 `relay` 组以前会被当成 `dialer-proxy` 链路，顶替那个订阅节点出现在 `use=` 它的组里；现在只有链路名等于节点名（导入生成的）才会这样。
- **验证**：新增 `the_node_library_is_every_profiles_nodes_and_all_nodes_means_all_of_them`、`library_names_never_shadow_a_profiles_own`、`a_node_scope_narrows_all_nodes_by_subscription_server_and_name`、`smart_templates_take_manual_nodes_and_chains_into_their_region_groups`；相关内核测试 204 个和 clippy 通过。
- **下一步**：第 2 步，导入只取节点。

### 2026-11-20 产品定位与节点库设计

- **定位**：专业网络代理软件，自定义配置是主线，智能配置是新手兼容选项。
- **需求**：导入只取节点；只有智能配置（托管、可取消托管）和自定义配置；节点（订阅、手动节点、链路）全局共享，按订阅展示；首页显示全部订阅；已有完整导入配置转成自定义配置，转不了的提示。
- **设计**：写在“关键设计 → 节点库与配置”，实施步骤在“规划 A”。这一版取代了订阅库第一版（`= library` 引用、存入、合并等），那些代码在改造中删除。
- **同时完成但未提交的**：模板灰度（`ruleset::rollout_admits`，签名模板里的 `# sluice-template-rollout: <百分比>`，按安装 ID 和模板内容稳定分桶，没轮到的继续用已有模板；`publish-templates.sh` 的 `TEMPLATE_ROLLOUT`）；出口地区每周复查（`Core.autoRecheckRegions`，默认关闭，节点页“确认出口地区”菜单里开关，`Core.regionRecheckDue` 有单元测试）。这两项在第 0 步提交。

### 2026-11-20 订阅库补全

- **改名**：库订阅可以改名，所有使用它的配置里的引用、策略组、规则和节点选择一起改；某份配置里名称冲突时整个改名不做；中途失败时新旧两个名称都留在库里。
- **订阅库窗口**：订阅页右上角和命令面板的“订阅库”，列出全部条目和使用它们的配置，可以改名、编辑（对所有使用者生效）、复制地址、删除没人用的条目，以及“全部合并到订阅库”。
- **合并与导入**：`SubscriptionLibrary.migrate` 把一份配置自己的订阅移进库（相同地址和 User-Agent 共用一条，名称不同时改名并同步引用；托管来源和模板不动）。导入配置和带订阅的自定义配置创建后自动合并。
- **下载缓存**：核对后发现本来就按地址和 User-Agent 在用户缓存目录里共用，不需要改，只改了文档。
- **验证**：`SubscriptionLibraryTests`（含合并）和用真实内核跑的 `SubscriptionLibraryCoreTests`（改名、冲突、删除保护、两份配置合并）通过；Swift 完整测试结果见下一行。
- **留下的问题**：界面没截图确认；“全部合并”没有撤销，只能逐条改回。

### 2026-11-20 订阅库

- **数据模型**：配置目录里的 `subscriptions.library` 保存订阅来源（地址、User-Agent、更新间隔）；配置用 `名称 = library` 引用，可带本配置的过滤。内核载入时补全，库里没有的名称只让这条订阅报错。
- **应用**：新建智能配置时订阅都存入订阅库（同一地址复用原条目）；“添加订阅”默认存入订阅库，可从库里选；订阅卡片显示“订阅库”标记，编辑会改库里的条目并列出其他在用的配置；自己的订阅可“移到订阅库…”；删除引用只影响这份配置。
- **验证**：内核 `library_references_…` 测试和应用 `SubscriptionLibraryTests` 通过；用真实内核对同目录下三份配置（智能配置、带过滤的自定义配置、引用缺失名称）跑 `sluice catalog`，节点数和错误都符合预期；内核相关测试 199 个和 clippy 通过；`reload::tests` 里 5 个下载测试在未改动的提交上同样失败（本机回环），与本次无关。
- **留下的问题**：库订阅暂不能改名；没有集中管理订阅库的页面；自定义配置和导入配置仍写本地订阅；没有自动迁移；界面没截图确认。

### 2026-11-20 AI 组全香港时的提示、Hysteria v1

- **AI 组提示**：订阅里只有香港节点时，模板的 AI 组只剩“默认出口”。内核给这种组打上 `regions-unavailable`，策略页组卡片显示一行说明（只能经哪些成员、AI 服务可能不可用、可以加其他地区的订阅或确认出口地区）。正常订阅、或有无法识别地区的节点时不显示。
- **Hysteria v1**：新协议 `hysteria`（原生行、Clash YAML 的 `type: hysteria`、`hysteria://` 链接、sing-box `hysteria` 出站），支持 auth、xplus、端口跳跃、ALPN、链式前缀。顺带修了 sing-box 的 Hysteria2 / TUIC 节点开着 TLS 时会被多出的 `tls` 键拒绝的问题。
- **CI**：interop 任务加 `install-hysteria1.sh`（按发布的 hashes.txt 校验）和 `Hysteria1`、`Hy1-Obfs` 两个节点。
- **验证**：内存 QUIC 测试服务端按上游源码逐字节实现，TCP、分片 UDP、xplus、认证失败、混淆不符都通过；四种写法解析一致；内核相关测试和 clippy 通过；应用 `PolicyGroupNoteTests` 通过。本机运行官方 v1 服务端被权限拦下，真实互通要等 CI。
- **留下的问题**：interop 未实际跑；Brutal 拥塞控制没做；策略页提示没截图确认。

### 2026-11-20 订阅里无法使用的节点可见并上报

- **起因**：用一份 33 条的测试订阅（含提示节点、各地区、倍率、Hysteria v1、smux、mieru）跑智能配置，分组和倍率都正确，但 3 个不支持的节点被悄悄丢掉，`warnings` 为空，界面上也看不到。
- **内核**：新增 `subscription::SkippedNode`，YAML、sing-box、分享链接和 Surge 行的解析，以及 `usable_nodes`（无法构建的节点）都记下名称、原因和上报键；`SubscriptionInfo.skipped` 按订阅过滤后输出，为空时不出现在 JSON 里（旧应用不受影响）。
- **应用**：`SubscriptionStatus.skipped`、订阅卡片的 `SkippedNodesRow`（数量、按原因归并、展开看节点、复制详情），`ReportCenter.submitSubscriptionIssues` 按键计数上报（每个版本、每组计数只发一次）。英文文案已补。
- **验证**：新测试 `smart_profiles_list_the_subscription_entries_they_cannot_use` 和 `SubscriptionSkippedTests` 通过；内核相关测试除 5 个需要回环的 `api::` 测试外全部通过（这 5 个改动前同样失败）；clippy 通过；`swift build` 通过，订阅相关 Swift 测试只有已知的 `SubscriptionRenameTests.testStoppedRename…` 失败。
- **留下的问题**：卡片没有截图确认；Hysteria v1、smux、mieru 仍不支持，只是现在看得见。

### 2026-11-20 mihomo 对照接进 CI

- 模板清单 `scripts/ci/import-compat-corpus.json`（上次的 16 份，取各仓库分支最新版）和下载脚本 `fetch_compat_corpus.py`。
- `import_compat.py` 加 `--baseline` / `--write-baseline`：基线记每份模板 mihomo 能否载入、原文和两种模式能否导入、已接受的差异；只在有新情况时退出码 1，消失的差异列为已修复；工作目录多一份 `summary.md`。基线在 `scripts/ci/import-compat-baseline.json`。
- 新 workflow `.github/workflows/import-compat.yml`：每周一 03:17 UTC 和手动触发，macOS 上编译内核、装最新 mihomo、跑对照，摘要写进任务页，产物带 `baseline-now.json` 方便更新基线。
- **验证**：本机 mihomo 1.19.34 + 当天模板，结果与 11-19 相同，用它写了基线；用基线跑退出码 0；改动基线（删一条已知差异、加一条不存在的差异、改 mihomo 载入状态）后能分别报出新增和已修复，退出码 1。
- **留下的问题**：workflow 还没在 GitHub 上实际跑过（需要推送后手动触发一次确认）；失败只靠任务失败通知，没有自动开 issue。

### 2026-11-19 配置导入重构、智能配置与侧栏调整

提交：`3bbce56`、`1de7004`、`6702963`，已合并到 `main`。

- **Clash/mihomo 导入**：
  - 支持合并键、只有 provider 的配置、`proxy-providers` 转订阅、`include-all`/`filter`/`exclude-filter`/`exclude-type`（零宽断言用 `fancy-regex`）、`empty-fallback`、`dialer-proxy` 转 relay、`type: direct`。
  - 规则集：inline 规则集，`.mrs` 用新写的 `src/mrs.rs` 读取（`MRS-SET`）。规则：`SUB-RULE`、逻辑规则里的规则集、`DOMAIN-WILDCARD`、`SRC-PORT`、`PROCESS-PATH(-REGEX)` 等。
  - 性能参数改为降级而不是跳过节点。默认出口落不到节点时拒绝导入。订阅里的坏节点只跳过它本身。
  - sing-box 改为逐项跳过。
- **托管配置**：`import-rules`、`SUBSCRIPTION-RULES`、本地覆盖、规则停用、停止跟随（`detach-profile`），以及组和规则变动的通知。
- **智能配置**：模板订阅、两份内置模板、`sluice smart-profile`、签名模板更新（`scripts/publish-templates.sh`，由 `site-release.sh` 调用，网关对模板目录不缓存）、按出口确认地区。
- **应用**：
  - 侧栏配置切换器；新建配置窗口（智能/自定义，可复用其他配置的订阅）。
  - 规则页：显示载入后的全部规则，可停用上游规则，本机规则在窗口里编辑。
  - 订阅并入节点页；“配置”页改为“配置文件”，只编辑文本；策略页可“在本机修改此组”；命令面板加入新建、导入和订阅入口。
- **上报与后台**：问题键细化，附带格式和数量；后台按键汇总导入兼容问题。
- **修复**：GeoSite 分类名中间带 `!`（如 `geolocation-!cn`）以前会被拒绝。
- **验证**：
  - 内核相关测试和 clippy 通过；16 份公开模板和 mihomo 对照（结果见上）。
  - 用真实 GeoSite 数据抽查了智能配置的路由。
- **留下的问题**：
  - 界面没有截图确认。
  - 网站模板下载和“确认出口地区”没有在真实环境跑过。
  - `include-all` 中配置内节点的顺序与 mihomo 不同。
  - 全部节点都在香港时，AI 组只能经默认出口，也就是仍走香港。
