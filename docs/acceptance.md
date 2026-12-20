# 验收用例与测试环境

自动测试覆盖不到、必须在真实环境里做的验证：用什么环境、本机能做什么不能做什么、发版前逐条手工验证的用例，以及目前做不到的验证。自动测试本身不在这里描述，测试名就是它的说明；验证等级从低到高是单元、夹具、虚拟机、专用机、用户确认。

<!-- toc -->
- [1. 执行环境](#1-执行环境)
- [2. 开发机约束与已知的坑](#2-开发机约束与已知的坑)
- [3. 发版前手工验证](#3-发版前手工验证)
- [4. 目前做不到的验证](#4-目前做不到的验证)
<!-- /toc -->

## 1. 执行环境

| 环境 | 能验证 | 不能验证 |
| --- | --- | --- |
| 单元与夹具（本机） | 判定逻辑、协议互通（`scripts/ci/protocol_interop.py`）、界面快照（`scripts/ui/review.py`）、隔离启动的界面 | 任何改动系统网络的行为 |
| 测试虚拟机（本机 Tart，`scripts/vm/`） | Helper、增强模式、断网保护、崩溃恢复、IPv6 与认证网络的模拟（T-86、T-87、T-90） | Wi-Fi 换网、真实休眠唤醒、Network Extension、需要稳定外网的项 |
| Linux 路由器实验室（`scripts/network-lab/`） | 断网、DNS 超时与劫持、丢包、延迟、MTU、只给路由不给前缀、强制门户 | 尚未部署，矩阵待执行 |
| 专用机（无其他代理软件的真实 Mac） | 第 3 节全部用例、签名与公证、Network Extension | 目前没有，相关项按 `release.md` 第 0 节的发布门槛作为未验证项交用户决定 |

### 1.1 测试虚拟机

- `scripts/vm/prepare.sh`：首次安装 Tart、下载 macOS 镜像（约 32 GB），建虚拟机 `sluice-test`（默认 20 GB 内存、10 核、80 GB 磁盘，`SLUICE_VM_MEMORY_GB`、`SLUICE_VM_CPUS`、`SLUICE_VM_DISK_GB` 可调），放入 `~/.ssh/sluice-vm` 公钥、关掉休眠，并复制一份干净的 `sluice-test-clean`。
- `scripts/vm/run-t86.sh [--fresh] [--no-build] [--test t86|ipv6|privacy|network|logvault|captive]`：在宿主机构建内核和 Helper（不打包），复制进虚拟机后台运行，15 分钟看门狗恢复虚拟机网络，日志取回 `ci-logs/vm-t86/`，退出码是失败项数；`--fresh` 从干净副本开始。
- 虚拟机只有一块 NAT 网卡，流量经过宿主机：宿主机开着代理的增强模式时会接管它（DNS 返回 fake IP，直连公网不通），所以 T-86 以虚拟机 DHCP 的 DNS 作上游、fake IP 段用 `100.100.0.0/16`，需要外网的项在这种情况下记为未验证。
- 不用 Tart 的桥接网络：桥接到宿主机正在用的网卡时，宿主机会断网。
- 两台测试机（2026-12-07）：`sluice-test` 与 `sluice-test-2`（由 `sluice-test-clean` 克隆），各 5 核、8 GB，合计约 16 GB（8 GB 与 CI 虚拟机相同，CI 在里面跑完整的 swift test 也够；界面截图和点按用不满），给宿主机日常使用留出余量；两台同时跑时不要再调大。macOS 只允许同时运行两台 macOS 虚拟机，所以两台测试机在跑时 CI 等着（`CI_WAIT_FOR`）。两个会话同时要真实窗口时各占一台：第二台的脚本用 `SLUICE_VM=sluice-test-2 SLUICE_VM_CLEAN=sluice-test-clean`；开工前在会话里写明占用哪台，不用别人占着的那台。
- 截屏与辅助功能授权（2026-12-07 核对）：`sluice-test-clean` 关了 SIP，系统 TCC 库里已给 `sshd-keygen-wrapper`、`osascript`、`org.python.python`、`tart-guest-agent` 截屏、辅助功能、模拟按键，由它克隆的 `sluice-test` 与 `sluice-test-2` 相同，不需要再改虚拟机安全设置。怀疑没有授权时先核对再下结论：经 ssh 跑 `screencapture -x /tmp/t.png` 能截到桌面，`osascript -e 'tell application "System Events" to UI elements enabled'` 为 `true`；系统 TCC 库用 `sudo sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "select service,client,auth_value from access"` 看。
- 从会话工具里用 `nohup` 拉起的虚拟机会随工具进程一起被结束；长时间使用时用 `launchctl submit -l dev.sluice.vm.sluice-test` 托管，停止用 `launchctl remove dev.sluice.vm.sluice-test`。

### 1.1.1 本机虚拟机 CI

`ci.yml` 停用期间，完整的 CI 在本机虚拟机里自动跑；检查清单只有一份 `scripts/ci/checks.sh`，`ci.yml` 的 `build`、`server` 和 `gate.yml` 的各任务也调用它。`gate.yml` 在 GitHub 上跑能跑的部分（见 `AGENTS.md`），不含启动真实内核的 Swift 测试，所以发布仍以虚拟机的完整结果为准。

- `scripts/vm/ci-prepare.sh [--rebuild]`：由 `sluice-test-clean` 复制出 CI 镜像 `sluice-ci`，装入宿主机的 Xcode 与 Rust 工具链（含 cargo-deny），版本与宿主机一致；宿主机升级 Xcode 或 Rust 后加 `--rebuild`。
- `scripts/vm/ci-run.sh [<提交>]`：宿主机克隆该提交、拉好 Rust 与 Swift 依赖和安全公告库，复制出一次性的 `sluice-ci-run`；客户机先关掉全部网卡、确认没有默认路由也连不上外网，再离线跑 `checks.sh all`，结果在 `ci-logs/local-ci/<时间>-<提交>/`（`summary.txt`、`checks/results.tsv`、各步日志；`latest` 指向最新一次），并发系统通知。退出码：0 通过，1 检查失败，2 环境错误（宿主机拉依赖、虚拟机、隔离失败，不是对代码的结论），3 超时，4 已有运行。
- `scripts/vm/ci-install.sh [--uninstall|--status]`：安装当前用户的 launchd 任务 `dev.sluice.ci`，每 5 分钟看一次本地 `main`，有未测的提交就跑；`sluice-test` 或 `sluice-test-2` 在运行时等它们停下（macOS 最多同时两台 macOS 虚拟机，内存也不够三台）；环境错误同一提交最多重试三次。日志 `~/Library/Caches/dev.sluice.ci/watch.log`，历史 `history.tsv`。
- 客户机离线运行，结果不受宿主机代理、增强模式或换网影响；宿主机只在准备阶段联网拉依赖，失败记为环境错误。只开关虚拟机，不改宿主机网络。
- 比 GitHub 多跑的：日常电脑上排除的六组启动真实内核的 Swift 测试（只用 127.0.0.1）。少跑的：`server` 在 Linux 上的构建与 Linux `/proc` 采样（部署时在服务器上构建）；手动触发的 TUN、Helper、e2e、互通等套件不在这里。
- 只在开机、不休眠时运行；合盖期间的提交醒来后补跑。

### 1.1.2 网络裁决各状态的真实窗口（测试虚拟机）

在测试虚拟机里造出五层裁决的每种状态，看侧栏、出口守护页、桌面守护小组件、通知列表“当前”项与节点页的真实窗口（2026-12-07 起）。只在虚拟机里改网络，宿主机不动。

- 准备：`SLUICE_VM=sluice-test scripts/vm/verdict.sh`（`NO_BUILD=1` 跳过构建）。它构建内核与应用，拼一个只为看界面的测试包 `SluiceCheck.app`（带 `en.lproj`，所以能看英文；带桌面小组件，标识符 `dev.sluice.Sluice.vmcheck.Widget`；不是发布包：没有 Helper、菜单栏程序和签名身份），连同 `scripts/vm/verdict/` 与假门户复制到虚拟机 `~/verdict`。
- 启动：虚拟机里 `~/verdict/app.sh start verdict.conf zh|en light|dark [页面]`（页面如 `rules`、`scripts`、`activity`）。内核由脚本启动，应用用 CI 附着模式连上（`-SluiceE2ECards 1` 让附着模式也给桌面小组件写快照；普通启动不能在未安装的 Sluice.app 里启动内核，它要找 Helper）。不接管系统代理、不开增强模式。
- 造状态：`~/verdict/state.sh normal|exit|internet|captive|login|offline|confirm|restore`，`state.sh verdict` 打印内核裁决。虚拟机没有真外网（宿主机 NAT 被挡，见 1.1），所以：
  - 正常：把内核的探测地址 1.1.1.1 挂在 en0 上，内核对它的第一跳被拒绝即证实外网（拒绝也算到达）；pf 锚点 `com.apple/verdict` 挡掉 en0 上发往虚拟机网段以外的一切，使外网不通与宿主机无关。
  - 出口异常：策略组选 `HK 01`（指向 TEST-NET 地址 203.0.113.9，没人回应），经它发三次请求，节点阶段两次失败即出口失败。
  - 外网不通：去掉 1.1.1.1，经 DIRECT 向两个公网地址发请求，第一跳超时，内核探测确认。
  - 需要网页认证：en0 别名 192.168.64.250 上起假门户（`scripts/vm/captive/fakeportal.swift`，所有域名解析到它、返回登录页），网络服务 DNS 指向它，请内核重测；`login` 模拟登录完成。
  - 断网：`offline 45` 关 en0 45 秒（ssh 随之断开，所以按下条整轮放后台跑）。
  - 确认中：断网后 en0 恢复、外网未证实且空闲，内核停在“正在确认联网”。
  - 只改虚拟机网络服务的 DNS 时才复位（DNS 一变就是新网络、新代次，会多出“网络已变化”）。
- 整轮：`nohup ~/verdict/tour.sh <名字> zh|en light|dark &`，依次正常 → 出口异常 → 外网不通 → 恢复 → 网页认证 → 登录 → 断网 → 确认中 → 恢复，每个状态截整屏（守护页加桌面小组件）和打开通知列表的一张，裁决记在 `shots/<名字>/verdicts.txt`，跑完生成 `shots/<名字>.done`，约 8 分钟。
- 节点页“无法读取订阅节点”：`app.sh start nodes.conf zh light nodes`（订阅地址 `127.0.0.1:8099` 此时没人监听），截图后 `python3 ~/verdict/serve.py &` 再点“重试”。
- 延迟读数（2026-12-11）：`~/verdict/latency.sh start zh|en light|dark nodes|policy` 起本地节点（`latency.py`：三档往返延迟约 30/140/260 ms、一个通过但关闭连接的“没有往返延迟”、一个拒绝连接），并经 API 先做几轮测试（含 `日本 01` 一段失败），再用 `app.sh shot` 截图。虚拟机无外网，读数是本地夹具，不代表真实节点的分布。
- 点按与拖动：`~/verdict/mouse click x y [cmd]`、`mouse drag x1 y1 x2 y2`（`scripts/vm/verdict/mouse.swift`，`verdict.sh` 编译）；System Events 的 `click at` 点不中 SwiftUI 表格的行，也拖不动。坐标是屏幕点（截图像素的一半，屏幕宽 1792 点）；经 ssh 运行时用 `sudo launchctl asuser 501 sudo -u admin` 进入登录会话。
- 用完关掉虚拟机（`tart stop sluice-test`）：本机虚拟机 CI 等测试机停下才跑。
- `-SluiceE2ECards 1` 让测试包写 `~/Library/Application Support/Sluice/Widgets/snapshot.json`，与已安装的 Sluice 共用这份快照，只在测试虚拟机里用；只看快照内容用截图命令 `widget-snapshot`（写成 JSON）。
- 做不到：真外网（“正常”是本地拒绝模拟的）；Wi-Fi 换网与休眠唤醒；系统代理与增强模式下的同一组状态（附着模式不接管）。

### 1.2 本地夹具

- “需外网”表示该行指定的测试是否需要公网；“否”不表示可以在装有其他代理软件的机器上改动系统网络。“需无其他代理软件的机器”是执行条件，不能以关闭界面代替隔离机器。涉及系统代理、增强模式/TUN、辅助程序安装，或真实代理节点/公网订阅的测试必须带此标记执行。
- 本地只用 DIRECT/REJECT 出站、loopback、`python3 -m http.server 18080 --bind 127.0.0.1 --directory <临时目录>` 和 `file://` 订阅；HTTP API 请求显式使用 `curl --noproxy '*'`，避免环境代理。配置、日志、证书与导出文件放临时目录；测试不得改动个人配置。依赖安装/构建联网不计入用例“需外网”。
- 普通本地基线：HTTP `127.0.0.1:18081`、SOCKS5 `127.0.0.1:18082`、API `127.0.0.1:18083`，无 enhanced-mode、无系统代理。端口占用时统一改为其他空闲 loopback 端口。所有组的 `url` 必须显式指向 loopback，包含手动组；否则默认健康检查地址在公网。

```ini
[General]
http-listen = 127.0.0.1:18081
socks5-listen = 127.0.0.1:18082
api-listen = 127.0.0.1:18083
[Proxy Group]
Local = select, DIRECT, REJECT, url=http://127.0.0.1:18080/, interval=600
Auto = url-test, DIRECT, REJECT, url=http://127.0.0.1:18080/, interval=600
[Rule]
DOMAIN,blocked.test,REJECT
IP-CIDR,127.0.0.0/8,Local,no-resolve
FINAL,REJECT
```

- 第二份 `.conf` 保持相同监听，将 FINAL 改为 DIRECT；用于切换/热重载对照。规则上下文测试可用 `tests/fixtures/local-check/rules.conf` 及同目录规则集；所有出站仍为 DIRECT/REJECT。
- 本地订阅文件可只含 `[Proxy]`、`DIRECT = direct`、`REJECT = reject`。当前解析器会跳过这两个内置类型，因此预期导入 **0 个真实节点**、无内联成员的订阅组回退 REJECT；不得把这当成真实节点导入成功。非空代理列表、代理类别、真实节点详情及公网连通成功在需无其他代理软件的机器上验证。`convert` 的假凭据 loopback 分享链接只做离线解析，不运行生成的节点配置。
- DNS 测试用独立 loopback DNS 服务（可参考 `scripts/ci/e2e_api.py` 的 DNSHandler），配置 `dns-server = 127.0.0.1:<本地DNS端口>`，仅解析测试域名到 loopback。不要为填充缓存查询公网。活动连接用本地大文件限速下载或保持 TCP 流；普通快速 HTTP 响应通常不足以留住连接。
- GUI 单节点测速没有 URL 输入，会使用 API 默认公网地址 `http://www.gstatic.com/generate_204`；即使组 URL 已改为 loopback，也不能据此把单节点成功测试列为纯本地。组测速可以使用配置内的 loopback URL。API 单节点测速必须显式传 `url=` 才能本地成功测试。
- 本地读界面可参考 E2E 附着模式，它不拥有内核且抑制部分系统操作，因此不能验证真实启动/停止、更新、系统代理、TUN 或 helper 成功。不要设置伪造的 CI 环境变量运行仓库限定 CI 的网络脚本。
- 增强模式启动当前会尝试 `apple.com` 的出站自检（`src/main.rs` `egress_self_test`）；本表该类功能本身不要求公网成功，因此标“否”，在需无其他代理软件的机器上允许自检失败并核对警告；如需验证自检成功则需外网。

### 1.3 Linux 路由器实验室

`scripts/network-lab/preflight.py <隔离配置.json>` 只生成可审阅的部署计划，`--apply` 只做两端只读 SSH 预检；控制器 `scripts/network-lab/lab.py`（示例 `example.json`）默认 dry-run，`matrix --apply` 才在两份配置（最简、守护/脚本/模块全开）上跑场景矩阵。每个场景先在 baseline 启动内核并确认 `core_ready`，再施加故障并确认实际条件，最后在同一内核上恢复 baseline 并确认业务恢复。路由器与 macOS 测试机要有独立管理通道，两端 `/etc/sluice-network-lab.json` 标记必须为 root 所有。Python 模拟与生成器测试不代表真实拓扑已跑。

## 2. 开发机约束与已知的坑

这台 Mac 是用户日常使用的电脑，运行着已安装的 Sluice（Helper 启动的内核）和其他代理软件：

- 不开系统代理或增强模式，不启动、停止或接管内核，不安装或更新 Helper；这些只在虚拟机或专用机上做。
- 开发版可以为截图或测 CPU 启动，前提是不改动本机网络：启动前核对 `-SluiceE2EPane` 是 `E2ELaunch.destinations` 里的名称（例如出口守护是 `guard`），名称不对时开发版按普通实例启动，会与已安装的应用共用 Helper、停掉用户的内核。
- 只看性能时可以对正在运行的进程只读采样（`sample <pid>`、`top -pid`）。
- 日常 Swift 检查排除会启动真实内核的测试组（`AGENTS.md` 的 `swift test --skip` 命令）。用真实内核的测试找 `SLUICE_CORE` 或 `target/release/sluice`，都没有时跳过。
- 离屏快照不画系统工具栏，也不切页：窗口级问题（工具栏残留、搜索框不对、侧栏移动、检查器反复开合）由 `WindowTourTests` 在真实窗口里逐页切两轮检查，窗口放在屏幕外，不抢焦点。改窗口、侧栏、工具栏或检查器后，用 `SLUICE_TOUR_SHOTS=<目录> swift test --filter WindowTourTests` 看带工具栏的截图。
- 界面快照基线只在本机（`apps/macos/Tests/SluiceAppTests/Snapshots/`，已忽略），新机器或新系统版本先用 `SLUICE_RECORD_SNAPSHOTS=1` 录一次。

已知的坑：

- 系统自带的 Python 3.9（LibreSSL 2.8.3）没有 TLS 1.3，读含很长中文行的源码会报 `Non-UTF-8 code`；需要 TLS 1.3 的测试在它上面跳过。
- 另一个工作目录与当前目录共用 `CARGO_TARGET_DIR` 编译，会让当前目录的测试二进制变成旧代码，需要 `touch src/lib.rs` 再编。
- 终端没有屏幕录制权限时截不到开发版窗口。
- 本机任何程序进入命名沙盒都被 SIGKILL，脚本子进程的沙盒只能在别的机器上确认。
- 旧版 Helper 的断网保护对回环只放行 SYN，回环监听可能超时；不要把所有回环超时都归因于其他代理。
- `target/` 会涨得很大，清理前确认没有构建或测试在跑。

## 3. 发版前手工验证

除标明“需外网”的项目外，全部使用第 1.2 节的本地夹具。涉及系统代理、辅助程序和增强模式的项目会改动本机网络，必须在专用机上执行。“结果”栏执行后填写结果和日期，未执行的保持空白；编译、扫描或帮助输出不算执行。

### 内核启停与系统代理

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-01 | 在活动页、侧栏底部和菜单栏分别启动、停止 Sluice | 状态依次显示启动中、运行中、已停止；停止后监听端口释放 | 否 | `apps/macos/Sources/SluiceApp/Activity/ActivityOverview.swift` `ActivityConclusion`<br>`apps/macos/Sources/SluiceApp/MenuBar/MenuBar.swift` `MenuBarStatusItem.menuNeedsUpdate` |  |
| T-02 | 重新载入配置（按钮和 ⌘R）、重启内核 | 重载不断开已有连接；重启后手动选择保留 | 否 | `apps/macos/Sources/SluiceApp/Core/Core+Lifecycle.swift` `Core.restart` |  |
| T-03 | 在侧栏底部、活动页工具栏和菜单栏开关系统代理，并查看设置窗口“网络接管”的当前接管状态 | `networksetup -getwebproxy/-getsecurewebproxy/-getsocksfirewallproxy` 与开关一致；各处状态同步 | 否 | `apps/macos/Sources/SluiceApp/App/ToolbarControls.swift` `SidebarTakeover`<br>`apps/macos/Sources/SluiceApp/Settings/SettingsViews.swift` `SettingsSectionContent.body` |  |
| T-04 | 系统代理开启时关闭接管 | 网络服务的代理设置恢复到开启前；内核保持运行（活动页写“未接管流量”），退出应用时才停止 | 否 | `apps/macos/Sources/SluiceApp/Takeover/TakeoverTransition.swift` |  |
| T-05 | 系统代理开启时退出应用（菜单和 ⌘Q） | 退出前恢复系统代理，内核不残留 | 否 | `apps/macos/Sources/SluiceApp/Core/Core+Lifecycle.swift` `Core.stopForQuit` |  |
| T-06 | 系统代理开启时用 `kill -9` 结束内核 | 菜单栏提示“系统代理已开启，Sluice 未运行”；在设置中可关闭残留代理 | 否 | `apps/macos/Sources/SluiceApp/Core/Core.swift` `Core.refreshSystemProxy` |  |
| T-07 | 先用 `networksetup` 设置其他代理，再打开应用 | 显示其他代理的说明，开启 Sluice 不静默覆盖 | 否 | `apps/macos/Sources/SluiceApp/MenuBar/MenuBar.swift` `MenuBarStatusItem.menuNeedsUpdate` |  |
| T-08 | 快速连续点击系统代理和增强模式开关 | 界面显示最后一次选择，后台按顺序完成；失败时恢复实际状态并提示错误 | 否 | `apps/macos/Sources/SluiceApp/Core/Core.swift` `Core.requestTakeover` |  |

### 辅助程序与增强模式

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-11 | 全新机器首次开启系统代理或增强模式 | 直接进入安装修复；需要权限时只有系统的一次管理员授权，后续切换不再要密码；取消后可从事件重试 | 否 | `apps/macos/Sources/SluiceApp/Takeover/Helper.swift` `HelperPrompt.ask` |  |
| T-12 | 在系统设置的登录项中拒绝、再批准辅助程序 | 设置页依次显示待批准、就绪；“打开系统设置”“刷新状态”“重试”可用 | 否 | `apps/macos/Sources/SluiceApp/Takeover/Helper.swift` `HelperStatus.action` |  |
| T-13 | 开启、关闭增强模式 | 创建 utun 和 `0.0.0.0/1`、`128.0.0.0/1` 路由，系统默认解析器（`scutil --dns`）指向 `198.18.0.2`，物理网络服务的 DNS 不变；关闭后用 `scripts/tun-check.sh after` 确认路由和 DNS 恢复 | 否 | `apps/macos/Sources/SluiceApp/App/ToolbarControls.swift` `SidebarTakeover` |  |
| T-14 | 增强模式下验证不走系统代理的程序 | TCP、UDP、fake-IP DNS 和域名规则生效；Sluice 自身连接不回环 | 否 | `src/tun.rs` |  |
| T-15 | 有可用 IPv6（有路由器，且有链路本地以外的地址）的网络开启增强模式 | 额外捕获 `::/1`、`8000::/1`，隧道带 `fdfe:dcba:9876::1`；AAAA 为空；直连 IPv6 地址经过 Sluice；“内核实际状态”的 IPv6 为“经隧道” | 是 | `src/ipv6net.rs` · `usable`<br>`src/sysnet.rs` · `Ipv6Routes::follow` |  |
| T-16 | 增强模式运行中强制结束内核，再次启动 | 系统 DNS 的临时键随进程消失，DNS 立即回到网络自己的设置；旧版本留下的 `/var/tmp/sluice-dns-backup` 仍在下次启动时恢复 | 否 | `src/sysnet.rs` |  |
| T-17 | 增强模式下睡眠、唤醒，切换 Wi-Fi 和有线 | 休眠前后系统代理和增强模式一直保持（唤醒后立即访问网页，面板里没有直连、出口不是真实 IP）；唤醒回到同一网络时增强模式不重启，换网后重启并恢复流量，不残留错误路由；全程不弹窗；通知列表里没有订阅、规则集、数据库的更新失败，没有“出口检测失败”，网络 30 秒内恢复时也没有“网络不可用/已恢复”；日志有 `network connected (generation N, after sleep)` 和随后的 `network online`，过期资源在其后各下载一次 | 否 | `apps/macos/Sources/SluiceApp/Core/Core+SystemProxy.swift` `Core.systemWillSleep` `Core.systemDidWake` `Core.networkEnvironmentChanged`<br>`apps/macos/Sources/SluiceApp/App/SluiceApp.swift` · `SleepPaths.isNewNetwork` |  |
| T-18 | 已签名构建启用 Network Extension 模式 | 系统扩展批准、VPN 配置建立和断开正常；ICMP 可用 | 否 | `apps/macos/Sources/SluiceApp/Takeover/NetworkExtensionController.swift` `NetworkExtensionController` |  |
| T-19 | 连着另一个全局 VPN（公司 VPN 或其他代理的 Network Extension）时开启增强模式，再先后反过来启动一次 | 两种顺序下 Sluice 自身连接都走物理网卡（`lsof` 看本端地址）；`direct, interface=<VPN 的 utun>, dns-follow-interface=true` 的策略经该 VPN 访问内网并用它的 DNS；退出后限定该网卡的默认路由被删除 | 否 | `src/policy.rs` `physical_network`<br>`src/direct.rs` `BoundDirect`<br>`src/sysnet.rs` `ensure_bound_scoped_default` |  |

地址冲突的离线测试：`EnhancedModePreflightTests` 覆盖默认/自定义 fake-IP 网段、地址归一化和接口识别；`TakeoverLifecycleTests` 在模拟系统边界下验证冲突前不安装辅助程序、不保存配置、不切换系统代理，并保留正在运行的普通内核及 PID。
测试不创建真实 TUN、不改动本机网络。
源码：`apps/macos/Sources/SluiceApp/Takeover/EnhancedModePreflight.swift` · `EnhancedModePreflight.conflict`，`apps/macos/Sources/SluiceApp/Core/Core+Profiles.swift` · `Core.changeTakeover`。

事件提示的离线测试：`NoticeCatalogTests` 检查每个问题代码在内核、`resources/problem-codes.txt` 与目录三处一致、每条文案符合 design-language“Copy → Notices”，并覆盖订阅无节点、动作失败取内核原因、命令行 `@problem` 行和网络未恢复；`AppEventsTests` 覆盖历史容量、合并、未读、清除、内核问题按状态同步与“已恢复”、延迟执行操作和小窗口布局；`ProblemNoticeTests`、`SleepWakeTests` 验证普通失败仅入事件、日志行不生成事件、网络未恢复仍弹窗、休眠不弹窗；`HelperPromptTests`、`ReportCenterTests` 验证辅助程序修复只触发一次、取消后不追问及崩溃报告等待用户点击，后台更新不会自动打开窗口。
内核侧 `problem::tests` 验证分类只看类型（最内层 `Cause`、HTTP 状态、I/O、TLS）、分区整体替换后旧问题消失、配置问题带缓存日期。
源码：`src/problem.rs` · `Code`、`classify`、`Board`、`of_config`，`apps/macos/Sources/SluiceApp/Notices/NoticeCatalog.swift` · `NoticeCatalog`，`apps/macos/Sources/SluiceApp/Notices/AppEvents.swift` · `AppEvents.sync`，`apps/macos/Sources/SluiceApp/Core/Core.swift` · `Core.report`、`Core.fail`。

### 应用、菜单栏与更新

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-21 | 设置中打开“登录时打开”，注销后重新登录 | 应用自动启动，菜单栏图标出现；上次退出时主窗口已关闭的，登录后也会打开主窗口；之后点按程序坞或访达里的图标能显示主窗口；关闭开关后不再启动；待批准状态有提示 | 否 | `apps/macos/Sources/SluiceApp/Settings/SettingsViews.swift` `LoginItemCard.body`；`apps/macos/Sources/SluiceApp/App/SluiceApp.swift` `AppDelegate.showMainWindow` |  |
| T-22 | 依次使用三种菜单栏显示模式 | 图标和速度、仅图标、仅速度显示正确，宽度稳定不跳动 | 否 | `apps/macos/Sources/SluiceMenuKit/MenuBar.swift` · `MenuBarLabel.image` |  |
| T-23 | 打开“未接管时显示灰色图标”，分别在浅色和深色菜单栏下开关接管 | 未接管时图标变灰，接管后恢复；两种外观都清晰 | 否 | `apps/macos/Sources/SluiceApp/Settings/SettingsViews.swift` `MenuBarSettingsCard.body` |  |
| T-24 | 菜单打开时持续有流量和测速 | 菜单不闪烁、不重排，键盘可进入子菜单；关闭菜单后状态更新 | 否 | `apps/macos/Sources/SluiceApp/MenuBar/MenuBar.swift` `MenuBarStatusItem.menuNeedsUpdate` |  |
| T-25 | 分别隐藏菜单栏图标和 Dock 图标 | 立即生效；隐藏最后一个入口时另一个自动显示；重启应用后保持 | 否 | `apps/macos/Sources/SluiceApp/Support/ApplicationVisibility.swift` `ApplicationVisibilitySettingsCard` |  |
| T-26 | 设置和菜单栏中“检查更新…” | Sparkle 读取 appcast，签名校验通过，能下载并安装新版本 | 是 | `apps/macos/Sources/SluiceApp/App/Updater.swift` `CheckForUpdatesButton.body` |  |
| T-27 | 打包安装旧版本并开着，发布更高构建号的更新源；分别在关、开自动更新时观察，点按系统通知 | 约 10 分钟内收到一次系统通知，点按打开更新内容（自动更新时先询问再安装重启）；同一版本不再重复通知 | 否 | `apps/macos/Sources/SluiceApp/App/ReleaseHint.swift` · `ReleaseHintObserver`<br>`server/src/gateway.rs` · `announce_release` |  |
| T-30 | 导出诊断信息（设置和菜单栏） | 生成的文件包含日志和配置摘要，不含节点凭据 | 否 | `apps/macos/Sources/SluiceApp/App/DiagnosticsExport.swift` `DiagnosticsExporter` |  |
| T-28 | 账户登录、席位占满、离线超过令牌有效期 | 登录占用席位；席位满时提示；许可证失效后关闭接管 | 是 | `apps/macos/Sources/SluiceApp/App/License.swift` `LicenseManager` |  |
| T-29 | 在 macOS 26 保持 Sluice 的 Dock 图标可见，让另一个应用全屏，点 Sluice 菜单栏图标并切换菜单栏显示模式；退出 Sluice；重新打开后用 `kill -9` 结束 SluiceMenuBar | 全屏应用上方正常显示菜单，所选显示模式生效；退出 Sluice 后图标消失；辅助程序被结束后主应用自己的图标恢复，辅助程序重启成功后由它继续显示 | 否 | `apps/macos/Sources/SluiceMenuBar/main.swift` · `MenuBarHelper.menuNeedsUpdate`、`MenuBarHelper.perform`、`MenuBarHelper.applicationDidFinishLaunching`<br>`apps/macos/Sources/SluiceApp/MenuBar/MenuBarBridge.swift` · `MenuBarBridge.checkHelper`<br>`apps/macos/Sources/SluiceApp/MenuBar/MenuBar.swift` · `MenuBarStatusItem.helperConnectionChanged` |  |

### 真实节点与外部服务

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-31 | 添加真实订阅地址并手动更新 | 节点、用量和到期时间正确；更新后提示新增和删除的节点 | 是 | `apps/macos/Sources/SluiceApp/DesignSystem/Sheets.swift` `AddSubscriptionSheet.body` |  |
| T-32 | 对真实节点单个测速和整组测速 | 延迟合理；失败节点显示错误；自动组按结果选择 | 是 | `apps/macos/Sources/SluiceApp/Policy/PolicyBrowserView.swift` `PolicyView`、`Core.groupCommands` |  |
| T-33 | 首页 IP 检测，切换出口节点 | IPv4 和 IPv6 出口地址、位置、ISP 正确；热门中文名称与“埼玉”“大阪”正确；10 个优先国家固定代码覆盖不退化，本地表不超过 512 条/24 KiB；未收录英文地名异步在线翻译，失败不阻塞 IP，缓存跨启动且有上限，切换出口后旧译名不覆盖新结果；跨国代码不误配，英文保留服务原文；切换后刷新 | 是 | `apps/macos/Sources/SluiceApp/Activity/ExitList.swift` `ExitList`；`apps/macos/Sources/SluiceApp/Activity/IPInfoView.swift` `PublicIPInfo.location`；`apps/macos/Sources/SluiceApp/Support/IPRegionNames.swift` `IPRegionNames.chinese`；`apps/macos/Sources/SluiceApp/Support/IPRegionTranslator.swift` `IPRegionTranslator.translate` |  |
| T-34 | 生成 CA 并在钥匙串信任，开启指定主机的 MITM | 浏览器访问目标站点无证书警告；重写规则生效；未匹配主机不解密 | 是 | `src/mitm.rs` |  |

### Codex 桌面账号扩展

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-41 | 下载当前架构扩展；下载中断或修改包内容后安装 | 原扩展可继续使用；来源、大小、摘要或签名不匹配时拒绝安装 | 是 | `apps/macos/Sources/SluiceApp/Extensions/CodexExtensionManager.swift` · `CodexExtensionManager.download`、`CodexExtensionManager.install` |  |
| T-42 | 保存当前账号，通过桌面官方登录页添加 ChatGPT 或 API Key；另测拒绝退出、打开失败与取消等待 | 先备份最新登录，再重开官方登录页；完成后自动保存；打开失败尝试恢复原账号；取消或超时可手动保存；本地会话文件不变 | 是 | `apps/macos/Sources/SluiceApp/Extensions/CodexAccountLogin.swift` · `CodexAccountLogin.run`<br>`apps/macos/Sources/SluiceCodexExtension/CodexAccounts.swift` · `CodexAccountStore.beginDesktopLogin` |  |
| T-43 | 桌面运行时点击另一账号“切换”，确认退出并切换；另测独立 CLI 未结束的情况 | 正常退出桌面后保存最新原凭据，再替换登录并重开；独立 CLI 仍拦截；实际身份正确，原会话文件不变 | 是 | `apps/macos/Sources/SluiceApp/Extensions/CodexAccountSwitching.swift` · `CodexAccountSwitching.run`<br>`apps/macos/Sources/SluiceCodexExtension/CodexAccounts.swift` · `CodexAccountStore.activate` |  |
| T-44 | 跨个人、团队、API Key 账号切换并打开原会话；刷新有效和过期订阅账号用量 | 记录实际续接边界；不同工作区不混淆；按服务数据显示窗口；API Key 仅显示按量计费；授权过期提示重新登录 | 是 | `apps/macos/Sources/SluiceCodexExtension/CodexServer.swift` · `CodexAccountServer.useReadOnlyToken`、`CodexAccountServer.quotas` |  |
| T-45 | 停用；卸载后重装；勾选清除账号再卸载；拒绝钥匙串访问 | 停用不运行；默认保留账号，勾选才删除 Sluice 凭据；Codex 登录与会话保持原样；拒绝授权可重试 | 否 | `apps/macos/Sources/SluiceApp/Extensions/CodexExtensionManager.swift` · `CodexExtensionManager.setEnabled`、`CodexExtensionManager.uninstall` |  |
| T-46 | 安装前选择目录；安装后更改位置、重启应用、恢复默认；尝试非空或无写权限目录 | 安装位置正确保留，账号与凭据保持原位；迁移失败保留原安装；卸载保留其他文件；路径可截断与复制 | 否 | `apps/macos/Sources/SluiceApp/Extensions/CodexExtensionManager.swift` · `CodexExtensionManager.chooseInstallationDirectory`、`CodexExtensionManager.changeInstallationDirectory`、`CodexExtensionManager.restoreDefaultDirectory` |  |
| T-47 | 常用宽度和最窄宽度下打开“账号切换”页，工具栏分别选 ChatGPT 和 Claude，展开“额度重置卡”和“扩展设置”，打开“…”菜单，查看已缓存的 300/10080 分钟额度 | 两页都是系统分组表单，每个账号一组，命令行窄时分两行、不横向溢出；套餐位于账号行右侧；“打开 ChatGPT”文案正确；每项额度一行，系统进度条剩余低于 40% 为系统红色、40% 及以上为系统强调色；五小时额度按小时/分钟、周额度按天/小时/分钟倒计时，每分钟更新，时间已到显示等待重置，悬停显示完整日期；当前账号在“切换”的位置显示带勾的“本地登录” | 否 | `apps/macos/Sources/SluiceApp/Extensions/AccountManagementComponents.swift` · `SavedAccountCard`、`SavedAccountQuota.tint`<br>`apps/macos/Sources/SluiceApp/Extensions/ExtensionsView.swift` · `ExtensionsView` |  |
| T-48 | 切换时拒绝桌面退出、在写入前取消；模拟重开失败 | 拒绝退出或取消不写凭据；已退出时尝试恢复桌面；写入后打开失败提示手动打开 | 否 | `apps/macos/Sources/SluiceApp/Extensions/CodexAccountSwitching.swift` · `LocalCodexDesktopSession.quitAndWait`、`CodexAccountSwitching.run` |  |

| T-49 | 在扩展页添加两个 Claude 账户，无需备注，登录后往返切换，再切回原账户；另测取消等待、拒绝退出与未安装 | 各卡片打开自己的桌面登录和历史，原账户打开原有登录；登录完成后自动读取邮箱、套餐、额度；可选填或清空备注；拒绝退出或未安装时显示提示 | 是 | `apps/macos/Sources/SluiceApp/Extensions/ClaudeAccountsView.swift` · `ClaudeAccountsView.openDesktop`、`ClaudeAccountsView.finishLogin`<br>`apps/macos/Sources/SluiceApp/Extensions/ClaudeDesktopSession.swift` · `ClaudeDesktopSession.open` |  |
| T-50 | 已登录 Claude 桌面端时刷新卡片，切换组织后再次刷新；另测 API Key/Console 登录、登录过期与旧版 Claude Code 关联缓存迁移 | 卡片标题显示真实邮箱及套餐，不显示默认账户或组织名；额度按对应桌面档案和组织查询；旧缓存自动补齐资料；旧关联改为桌面登录，无关联入口或 CLI 登录要求；API 账号显示按量计费，不显示订阅额度或缺失登录；API 模式的相邻 -3p 目录可被识别；过期时提示重新登录 | 是 | `apps/macos/Sources/SluiceClaudeExtension/ClaudeDesktopUsage.swift` · `ClaudeDesktopUsage.query`<br>`apps/macos/Sources/SluiceClaudeExtension/ClaudeDesktopAPI.swift` · `ClaudeDesktopAPI.read`<br>`apps/macos/Sources/SluiceApp/Extensions/ClaudeAccountsView.swift` · `ClaudeAccountsView.refreshUsage` |  |

| T-51 | 在线或从文件安装 Claude 扩展，自定义安装目录后迁移、恢复默认、停用、卸载再装 | 两个扩展安装记录和下载来源隔离；迁移与卸载保留账号数据；未安装或停用时不运行 Claude 查询进程 | 是 | `apps/macos/Sources/SluiceApp/Extensions/CodexExtensionManager.swift` · `CodexExtensionManager.executeClaude`、`CodexExtensionManager.changeInstallationDirectory`<br>`apps/macos/Sources/SluiceClaudeExtension/Entry.swift` · `ClaudeExtensionMain.main` |  |

| T-52 | 两页分别点击“刷新状态”“刷新用量”，展开“额度重置卡”；等待三分钟；关闭 Claude、打开登录窗口、完成登录并切换档案；拒绝钥匙串授权 | 手动刷新在按钮原位显示进度和结果，刷新时布局稳定；重置卡默认折叠，展开后显示类型、数量和到期时间；ChatGPT 手动刷新所有订阅账号，后台按三分钟调度；Claude 关闭或未登录时只做本机检查，已登录时手动刷新有效账号，后台仅刷新当前档案；关闭时停止联网；后台不弹授权窗口；失败保留缓存 | 是 | `apps/macos/Sources/SluiceApp/Extensions/AccountUsageRefresh.swift` · `AccountUsageRefresh.tick`、`AccountUsageRefresh.refreshClaude`<br>`apps/macos/Sources/SluiceApp/Extensions/AccountManagementComponents.swift` · `SavedAccountCard`<br>`apps/macos/Sources/SluiceCodexExtension/CodexServer.swift` · `CodexAccountServer.resetCredits`<br>`apps/macos/Sources/SluiceClaudeExtension/ClaudeDesktopUsage.swift` · `ClaudeDesktopUsage.loginStatus`、`ClaudeDesktopUsage.resetCredits` |  |

### 出口守护

改动本机网络（断网保护的 pf 规则、增强模式），只在没有其他代理软件的机器上测试。

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| T-53 | 为 ChatGPT 添加两个允许的出口，路由方式选“指定出口”，策略组含一个出口已验证和一个不符的节点；选中不符的节点后访问 chatgpt.com；再把直连规则放到最前 | 卡片的“允许的出口”列出出口落在其中的节点，不符的节点不逐个列出；选中不符节点时改用已验证节点，没有已验证节点时请求被拒绝，“最近拦截”滚动显示该请求、节点出口 IP，面板显示 `GUARD` 规则和中文原因；直连规则、直连模式和全局模式都不会让它直连 | 是 | `src/router/guard.rs` · `Router::guard_route`<br>`src/guard.rs` · `Guard::record_block`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardView.swift` · `EgressGuardView.card`、`BlockFeed` |  |
| T-54 | 节点出口变更或轮换（换节点服务商的出口、改用轮换住宅 IP）后等待一个有效期；点“立即检测” | 有效期内复检发现变化，已建立的受守护连接断开，事件页提示出口异常；轮换出口记为“出口不固定”并拦截；恢复后提示已恢复 | 是 | `src/guard.rs` · `Guard::check`、`Guard::close_guarded` |  |
| T-55 | Helper 后端开启增强模式和严格模式后，用 `sudo pfctl -a com.apple/250.SluiceGuard -s rules` 查看规则；分别正常停止、`kill -9` 内核、重启电脑、退出时选择保留或解除 | 规则与 `KillSwitch.rules` 一致；内核被结束或崩溃时浏览器和 ChatGPT 都无法联网，局域网和本机服务正常；重启后规则仍在；正常停止或“解除并退出”后恢复联网；`pfctl -s info` 不因 Sluice 关闭其他程序启用的 pf | 是 | `apps/macos/Sources/SluiceHelper/KillSwitch.swift` · `KillSwitch.engage`、`KillSwitch.restoreAtLaunch`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardCore.swift` · `Core.engageKillSwitchIfWanted`、`Core.releaseKillSwitch` |  |
| T-56 | 在受守护的应用里使用 QUIC、语音通话（UDP）和 IPv6；在浏览器里开启安全 DNS 后访问受守护域名 | UDP 与 IPv6 被拦截并回退到 TCP/IPv4；安全 DNS 解析出的地址仍按 TLS/QUIC 中的域名受守护 | 是 | `src/tun.rs` · `handle_tcp`、`handle_udp` |  |
| T-57 | 增强模式下用 `dig chatgpt.com HTTPS @<假 IP DNS>`、`dig chatgpt.com AAAA`；在 Chrome 打开“使用安全 DNS”（Cloudflare）后访问 chatgpt.com；配置一个 WireGuard 节点作为守护策略 | HTTPS/AAAA 查询无记录且上游 DNS 没有收到查询；安全 DNS 请求被拒绝，面板显示 `GUARD-DNS`，Chrome 改用系统 DNS，chatgpt.com 仍受守护；WireGuard 节点的域名解析经节点完成，本机上游 DNS 没有 chatgpt.com 查询 | 是 | `src/dns.rs` · `FakeDns::handle_guarded`<br>`src/guard.rs` · `encrypted_dns`、`resolve_through`<br>`src/router/guard.rs` · `Router::encrypted_dns_decision`<br>`src/router/dial.rs` · `Router::open` |  |
| T-58 | 添加“邮件与 Safari 网页内容”守护后，在“邮件”中打开含远程图片的 OpenAI 邮件、点其中的链接；收一封新邮件；在面板右键一个跟踪域名“加入出口守护 › ChatGPT”；用“保护正在运行的应用”添加一个浏览器 | 图片、像素和链接请求经指定出口（面板规则为 `GUARD,mail`），IMAP/SMTP 照常；右键加入后该主机出现在 ChatGPT 的域名里；所选浏览器的全部连接受守护 | 是 | `src/guard/identity.rs` · `bundle_identifier`<br>`src/guard.rs` · `Guard::matches`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardView.swift` · `EgressGuardView.toolbarItems`<br>`apps/macos/Sources/SluiceApp/Panel/RequestActions.swift` · `RequestMenu.guardEntries` |  |
| T-59 | ChatGPT 守护用“仅验证”，规则把 chatgpt.com 分到含相符和不符节点的组：选已验证节点、选不符节点、改为直连模式；再改为“指定出口” | 仅验证时路径与规则一致，选不符节点或直连时被拦截且不改用其他节点；指定出口时不看规则，改用组内已验证节点；未受守护的流量路径不变 | 是 | `src/router/guard.rs` · `Router::guard_watch`、`Router::guard_route` |  |
| T-60 | 守护选“固定出口节点”，加入一个策略组和一个单个节点并调整先后；用“从节点获取 › 某策略组 › 组内全部节点”填写出口；为 ChatGPT 预设查看保护对象 | 出口节点按顺序使用，组成员变化后自动跟随；一次加入组内全部节点的出口并提示检测与新增数量；ChatGPT 只显示本机已安装的一行，未安装的版本收在说明里；卡片出口超过 4 个时可展开 | 是 | `src/router/guard.rs` · `Router::guard_route_nodes`<br>`src/api.rs` · `/v1/guard/exits`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardView.swift` · `EgressGuardEditor.exitsSection`<br>`apps/macos/Sources/SluiceApp/Nodes/NodePicker.swift` · `ExitFinder`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardApps.swift` · `GuardApps` |  |
| T-61 | 让另一个程序占用系统代理、替换为旧版辅助程序后开启增强模式；在各页面查看通知条，再缩窄窗口 | 通知条在窗口工具栏右侧，各页第一行左边是筛选和搜索、右边是操作按钮，先显示系统代理被占用，再显示“辅助程序需要更新”及“更新”按钮，修复期间只有系统的一次管理员授权；点通知条打开全部事件；窗口变窄时通知条文字截短，页面按钮不被挤掉 | 否 | `apps/macos/Sources/SluiceApp/Notices/AppEvents.swift` · `NoticeStrip`<br>`apps/macos/Sources/SluiceApp/DesignSystem/Components.swift` · `PageHeaderRow`<br>`apps/macos/Sources/SluiceApp/Takeover/Helper.swift` · `HelperClient.ensureReady` |  |
| T-62 | 在 Codex 中保持一段对话；把守护所在的组切到出口不匹配的节点后继续发送；再切回、改为全局模式、修改允许的出口后重载；用旧版辅助程序开启增强模式 | 切换后旧连接被断开，继续发送时请求被拦截并出现在“最近拦截”（带 ChatGPT 图标和名称）；切回已验证节点后恢复；每次模式、全局出口和配置变化都让受守护的连接重新检查；把 ChatGPT 从守护中移除后，进行中的对话不断开；辅助程序版本过旧时进入同一次修复，只有系统询问一次管理员密码 | 是 | `src/router.rs` · `Router::reroute_guarded`、`Router::reroute_after_reload`<br>`src/reload.rs` · `Reloader::reload`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardView.swift` · `BlockFeed`<br>`apps/macos/Sources/SluiceApp/Takeover/Helper.swift` · `HelperPrompt.ask` |  |
| T-63 | 同时运行 Surge（或其他代理软件）时开启增强模式和断网保护；在守护页反复拨动四个保护选项；为 ChatGPT 编辑页“一并添加”邮件与 Safari 后修改 ChatGPT 的出口；覆盖安装新版 Sluice 后打开 | 检测到其他代理软件时断网保护照样开启，通知写明“Surge 正在运行，断网保护会拦截它自己发出的流量”，观察 Surge 是否因重试造成网络负载；拨动开关立即生效，受守护的连接不中断、面板不出现直连；邮件卡片的出口不随 ChatGPT 改变；新版首次打开时辅助程序自动重新登记或进入同一次修复，需要密码时只由系统询问一次 | 是 | `apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardCore.swift` · `Core.engageKillSwitchIfWanted`、`Core.otherProxyApp`<br>`src/router.rs` · `Router::routes_like`<br>`apps/macos/Sources/SluiceApp/Takeover/Helper.swift` · `HelperUpgrade.refreshAfterAppUpdate` |  |
| T-64 | 用其他用户的进程和局域网另一台设备分别经 Sluice 发请求；Surge 与 ClashX 同时运行时开启断网保护；在守护页点一条“最近拦截”的“在面板中显示”；让辅助程序登记被系统拒绝后点“更新” | 面板显示进程名或“设备 IP”，不显示“未识别应用”；冲突提示写出“Surge、ClashX”；面板切到“最近”并选中那一条；只弹出一个辅助程序对话框，随后改用兼容安装，失败时原因留在通知条 | 是 | `src/process.rs` · `lookup_owner_asked`<br>`apps/macos/Sources/SluiceApp/Support/AppNames.swift` · `AppNames.remoteDevice`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardApps.swift` · `OtherProxyApps`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuard.swift` · `RequestFocus`<br>`apps/macos/Sources/SluiceApp/Takeover/Helper.swift` · `HelperPrompt.ask` |  |
| T-65 | 在桌面右键“编辑小组件…”搜索 Sluice，加入出口守护（小、中、大）与账号额度小组件；开启或关闭一个守护、让账号额度变化；退出 Sluice 半小时 | 系统小组件库列出两种 Sluice 小组件，外观、圆角与材质为系统的；小组件在内容变化后数秒内更新为页面同样的状态词与额度；点小组件打开主窗口对应页；Sluice 未运行超过半小时时守护小组件写“Sluice 未运行” | 否 | `apps/macos/Sources/SluiceApp/App/WidgetFeed.swift` · `WidgetFeed`<br>`apps/macos/Sources/SluiceWidget/SluiceWidget.swift` · `GuardWidget`、`AccountsWidget`<br>`apps/macos/Sources/SluiceApp/Settings/SettingsViews.swift` · `DesktopWidgetsSettingsCard` |  |
| T-66 | 出口守护用“固定出口节点”时点“立即检测”；切换 Wi-Fi 后等待 10 秒；在守护页“选择应用…”搜索并选中应用、在编辑页一次添加多个应用；系统代理被其他程序占用时连续产生几条新通知；只开系统代理时让系统服务（如推送）经 Sluice 联网 | 立即检测覆盖列出的出口节点并刷新本机 IP；换网后自动重新检测，旧警告消失；选择应用的窗口不会自行关闭，可搜索、可多选；通知条每 6 秒轮换并显示“第几条/共几条”，新消息立刻显示；系统服务的请求显示为“系统进程”并有说明 | 否 | `src/router/guard.rs` · `Router::guard_def_nodes`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardCore.swift` · `Core.networkChangedForGuard`<br>`apps/macos/Sources/SluiceApp/DesignSystem/AppPicker.swift` · `AppPicker`<br>`apps/macos/Sources/SluiceApp/Notices/AppEvents.swift` · `NoticeStrip.shown`<br>`src/process.rs` · `sees_all_processes` |  |
| T-67 | 面板右键为某应用“新建规则：应用 X”；规则页添加 `PROCESS-BUNDLE` 规则并“选择应用…”；守护编辑页“检测出口 IP…”检测几个节点；“指定出口”下分别选已有策略组和“自定义节点组”（加节点、选故障转移）后保存，再打开编辑 | 生成的规则是 `PROCESS-BUNDLE`，应用的辅助进程也按它走，规则列表显示应用图标和名称；检测出口 IP 先显示结果再加入；“自定义节点组”保存后配置里出现策略组「服务名-出口」，再次编辑时读回原来的节点和方式；组内当前节点出口不匹配时换用组内下一个已验证节点 | 否 | `apps/macos/Sources/SluiceApp/Panel/RequestActions.swift` · `RequestMenu.ruleEntries`<br>`src/rule.rs` · `Matcher::ProcessBundle`<br>`apps/macos/Sources/SluiceApp/Nodes/NodePicker.swift` · `ExitFinder`、`RouteNodePicker`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardView.swift` · `EgressGuardEditor` |  |
| T-68 | 面板“最近”视图选中一行；侧栏查看分组间距；菜单栏“功能”子菜单；守护编辑页把自定义节点组改名后保存；断网后启动 Sluice，再联网等待一天或手动清除 `guard.presetFeed.fetchedAt` | 选中行的文字和标签变为白色；分组之间不留大空白；功能子菜单是常用页面、显示和维护三段，文字左对齐；原策略组被重命名，配置里不会多出一个组；在线域名清单读取后由预设建立的守护补上新增域名并提示 | 否 | `apps/macos/Sources/SluiceApp/DesignSystem/SemanticColors.swift` · `OnSelection`<br>`apps/macos/Sources/SluiceApp/MenuBar/MenuBar.swift` · `MenuBarStatusItem`<br>`apps/macos/Sources/SluiceApp/EgressGuard/GuardPresetFeed.swift` · `GuardPresetFeed` |  |
| T-69 | 在“节点”→“添加节点”分别粘贴 `wireguard://`（含不带前缀的地址和 base64 `reserved`）、`ssh://`（`hk` 为 OpenSSH 主机公钥）、`snell://` 链接；再添加一个由这些链接 base64 编码而成的订阅，其中混入一条缺少公钥的 WireGuard 链接 | 三种链接各生成一行与手写配置等价的 `[Proxy]` 定义，SSH 主机公钥换算为 `SHA256:` 指纹；订阅导入三个节点，缺少公钥的那条被列为跳过并写明原因；带私钥的 SSH 链接或未知参数直接报错 | 否 | `src/subscription/links.rs` · `parse_wireguard`、`parse_ssh_link`、`parse_snell_link` |  |
| T-70 | 守护 ChatGPT（仅验证不接管，规则让其余流量直连）后用浏览器打开 chatgpt.com，再用另一个浏览器访问使用 Datadog 或 Statsig 的其他网站；新装一个包标识符以 `com.openai.` 开头的应用后等待 6 小时（或重启 Sluice 后等 1 分钟）；让在线清单去掉一个此前列出的域名后等 24 小时（或清除 `guard.presetFeed.fetchedAt`） | 第一个浏览器里页面的统计、验证请求显示为受守护并走守护出口，另一个浏览器访问同样地址不受影响；新应用自动加入 ChatGPT 守护并有通知；被去掉的域名从由预设建立的守护中移除并有通知，内置域名不受影响 | 否 | `src/guard.rs` · `Guard::matches_at`<br>`src/guard/config.rs` · `GuardDef::companions`<br>`apps/macos/Sources/SluiceApp/EgressGuard/GuardAppScan.swift` · `GuardAppScan.scan`<br>`apps/macos/Sources/SluiceApp/EgressGuard/GuardPresetFeed.swift` · `GuardPresetFeed.accept`、`GuardPresetFeed.reconciled` |  |
| T-71 | 两台 Mac 连同一服务器：在 A 上装一个 `com.openai.` 开头的新应用并等待扫描；在服务器后台把某个域名设为废弃；断开服务器后重启 Sluice；用一个写死 IP、TLS 握手带 `chatgpt.com` 的客户端访问；用任意程序连接 Telegram 的地址段 | A 本机立即加入并提交，B 在 10 分钟内读到并自动加入；废弃的域名从两台的守护中移除，报告不会把它加回；服务器不可用时改读静态清单、守护不受影响；写死 IP 的连接显示为受守护；连接 Telegram 地址段的请求受守护 | 否 | `server/src/guard.rs` · `record_reports`、`feed`<br>`apps/macos/Sources/SluiceApp/EgressGuard/GuardPresetFeed.swift` · `GuardPresetFeed.refresh`<br>`apps/macos/Sources/SluiceApp/EgressGuard/GuardAppScan.swift` · `GuardReporter`<br>`src/router/guard.rs` · `Router::guard_match`<br>`src/guard.rs` · `GuardDef::ips` |  |
| T-72 | 守护 Claude（仅验证）后，运行一个不在预设里、由 Anthropic 签名的程序（如从别处复制的 Claude Code），再运行一个未签名的自制命令行程序：先只抓取一次 claude.ai 的网页，再每 15 秒访问一次 `api.anthropic.com`、同时访问一个无关地址；在守护页对后者分别选“加入守护”和“忽略”；用 Safari 和 `curl` 访问 claude.ai | 签名程序的全部请求按 Claude 守护；只抓取一次网页时只有那几条连接按域名守护、不出现提示；反复访问约 30 秒后，它此前直连的连接被断开、走代理的保持不变，它访问无关地址也受守护，通知条和守护页出现“已临时守护”；加入后配置里出现 `exe:` 条目，忽略后不再提示、不再按 Claude 守护；Safari、`curl` 和其他开发者签名的应用（如 Telegram）不被视为疑似应用 | 否 | `src/guard.rs` · `Guard::app_match`、`Guard::suspect`、`close_direct_of`<br>`src/guard/identity.rs` · `team_identifier`、`never_suspect`<br>`src/api.rs` · `/v1/guard/suspects/dismiss`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardCore.swift` · `Core.confirmSuspect`、`Core.dismissSuspect`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardState.swift` · `EgressGuardState.receive` |  |
| T-73 | 守护 Telegram，只开系统代理、不开增强模式时启动 Telegram；再开增强模式但关闭断网保护，运行一个绑定物理网卡（`IP_BOUND_IF`）直连 Telegram 地址段的程序；同时用浏览器正常上网 | 约 10 秒内通知条和守护页报“未经过 Sluice 连接了 Telegram”，第一种情况提供“开启增强模式”，第二种提示开启断网保护；浏览器经 Sluice 的连接不报警；“全机监测”显示未发现泄漏或泄漏数，与守护无关的绕过只计数 | 否 | `src/guard/watch.rs` · `Guard::sweep`、`Guard::leak_guard`<br>`src/guard.rs` · `leaves_for_internet`<br>`src/process.rs` · `flows`<br>`src/router/health.rs` · `Router::spawn_health_checks`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardState.swift` · `EgressGuardState.receive`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardStatus.swift` · `GuardStatus.Monitor` |  |
| T-74 | 守护 Claude（仅验证、严格模式、断网保护关闭）：先让一个程序连接 Datadog，再让它访问 claude.ai；在守护检测出某节点出口不匹配时保持一个经该节点的长连接；只开系统代理时让 Telegram 直连 | 第一个程序访问 claude.ai 后 4 秒内，它之前连 Datadog 的连接被断开并提示“已断开不符合 Claude 守护的连接”；经出口不匹配节点的长连接被断开；Telegram 直连被发现后自动开启增强模式和断网保护，之后不再出现泄漏 | 否 | `src/guard/watch.rs` · `Guard::audit`、`Guard::expected_guard`<br>`src/guard.rs` · `Guard::close_guarded`<br>`src/router/health.rs` · `Router::spawn_health_checks`<br>`src/router.rs` · `Router::reroute_guarded`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardCore.swift` · `Core.lockDown` |  |
| T-75 | 守护 ChatGPT：只开系统代理，用 `curl -x http://127.0.0.1:端口 --resolve chatgpt.com:443:<IP> https://chatgpt.com` 与 SOCKS 方式各访问一次；`curl --connect-to` 请求一个无关域名但握手名为 chatgpt.com；以系统扩展运行 Sluice 时让 Telegram 绕过隧道 | 代理请求按握手里的名字受守护；无关域名带 chatgpt.com 握手名的请求受守护、仍发往原地址；系统扩展下“全机监测”照常发现泄漏 | 否 | `src/inbound.rs` · `names_first`、`open_after_name`<br>`src/router/guard.rs` · `Router::guard_match`<br>`src/tun.rs` · `handle_tcp`<br>`src/guard/watch.rs` · `Guard::sweep_fed`<br>`apps/macos/Sources/SluiceApp/EgressGuard/GuardFlowFeed.swift` · `SocketFlows`、`GuardFlowFeed` |  |
| T-76 | 增强模式在没有 IPv6 的网络启动，换到双栈网络（同一网卡），再换回；开、关“阻止 IPv6 绕行”各一次 | 开启时，没有 IPv6 的网络上 `::/1`、`8000::/1` 是隧道上的阻断路由（标志含 `B`）；换到双栈网络约 10 秒后改为接管，IPv6 网站走 Sluice（面板可见）；换回后立即恢复阻断；都不重启增强模式。`[General] ipv6 = false` 时双栈网络上也是阻断，应用立即改用 IPv4。关闭时，没有 IPv6 的网络上没有这两条路由。退出增强模式后 IPv6 路由全部删除 | 否 | `src/sysnet.rs` · `Ipv6Routes::follow`、`reconcile_ipv6`<br>`src/main.rs` · `start_tun` |  |
| T-77 | 增强模式下，规则把 `stun.l.google.com` 分到直连，用 Chrome 打开 WebRTC 泄漏检测页；再用腾讯会议发起通话 | 检测页只看到节点出口，面板里 Chrome 的 UDP 19302 显示规则 `WEBRTC`、已拒绝；腾讯会议的 STUN 按原规则直连，通话正常；关闭“防 WebRTC 泄漏”后 Chrome 的 STUN 恢复直连 | 否 | `src/router/guard.rs` · `Router::webrtc_would_leak`<br>`src/guard.rs` · `is_webrtc_discovery`、`is_browser` |  |
| T-78 | 守护 ChatGPT（指定出口，允许的出口只有某固定节点的 IPv4，配置 `ipv6 = false`），节点服务器同时有 IPv4 和 IPv6；先选“自动”，再点卡片上的“改为仅 IPv4”；另用“检测出口 IP”检测该节点 | 自动时卡片和通知条写“节点以 IPv6 出站”、说明本机地址未泄露，请求被拦截；改为仅 IPv4 后配置写入 `exit-family=ipv4`，检测相符，ChatGPT 正常使用，test-ipv6 一类页面经该节点只看到 IPv4；检测出口 IP 显示实际出口、IPv4、IPv6 三项并标“双栈” | 否 | `src/guard.rs` · `ExitFamily`、`resolve_through`、`dual_stack`、`Guard::measure_families`<br>`src/router/dial.rs` · `Router::open_as`<br>`src/router.rs` · `REMOTE_V6`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardStatus.swift` · `DualStackExit`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardCore.swift` · `Core.forceExitFamily`、`Core.allowExit`<br>`apps/macos/Sources/SluiceApp/Nodes/NodePicker.swift` · `ExitFinder` |  |
| T-79 | 保持 Wi-Fi 连接，让上游网络不可用或失去认证；反复访问守护服务，再恢复网络；另制造一个不符合允许范围的出口 | 连续两轮失败后显示联网不可用，重复检测不重复提醒；守护页和卡片等待联网，检测失败记录折叠且可查看；真实出口异常仍显示。恢复后重新检测出口，未验证前不放行，pf / 隧道保护不中断 | 是 | `apps/macos/Sources/SluiceApp/Core/NetworkReading.swift` · `Core.receiveCoreNetwork`、`Core.recheckNetwork`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardPresentation.swift` · `EgressGuardPresentation.badge`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardCore.swift` · `Core.networkChangedForGuard`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardView.swift` · `BlockFeed` |  |
| T-80 | 严格模式和断网保护开启、Sluice 停止时，在配置里打开 MITM 但不指定 `ca-cert`，开启增强模式；再让增强模式因其他原因启动失败（如另一个程序占用 fake IP 地址）；最后关闭增强模式 | 增强模式正常启动并解密（root 内核读到配置所属用户的 CA）；启动失败时断网保护开启并保持，绑定物理网卡的用户进程外网连接被拒绝，通知条显示“增强模式没有运行，断网保护保持开启”；关闭增强模式后断网保护解除 | 是 | `src/resource_cache.rs` · `user_home`、`profile_path`<br>`src/mitm.rs` · `default_dir`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardState.swift` · `KillSwitchPolicy`<br>`apps/macos/Sources/SluiceApp/EgressGuard/EgressGuardCore.swift` · `Core.settleKillSwitchAfterSwitch`、`Core.announceHeldKillSwitch`<br>`apps/macos/Sources/SluiceApp/Core/Core+Profiles.swift` · `Core.changeTakeover`<br>`apps/macos/Sources/SluiceApp/Core/Core+Lifecycle.swift` · `Core.startPrivileged` |  |
| T-81 | 断网保护开启时：先停止 Sluice，启动另一个使用 198.18.0.0/15 隧道的代理（如 Surge 增强模式）；再开启 Sluice 增强模式；然后结束 Sluice 内核进程 | 第一步受守护和普通用户进程的外网连接都被拒绝，不会经另一个隧道出去；开启后 `pfctl -a com.apple/250.SluiceGuard -sr` 只放行 Sluice 内核持有的那块 utun；内核结束后该放行立即消失 | 是 | `apps/macos/Sources/SluiceHelper/KillSwitch.swift` · `KillSwitch.rules`、`KillSwitch.adopt`、`TunnelOwner.utun`<br>`apps/macos/Sources/SluiceHelper/main.swift` · `CoreRunner.watchTunnel` |  |
| T-82 | Sluice 增强模式运行、断网保护开启：启动 Surge 并开启它的系统代理和增强模式；在“网络”设置里手动打开 PAC；`kill -9` Sluice 应用后重新打开；`kill -9` 内核进程 | 系统代理 1 秒内改回，通知写出 Surge；PAC 被关闭并改回；路由被覆盖时 4 秒内改回或提示“路由比 Sluice 更具体”，期间受守护应用的外网连接被拒绝；应用被结束后代理、路由和断网保护不变，重新打开后直接接管原内核（PID 不变）；内核被结束后按原模式自动重启 | 是 | `apps/macos/Sources/SluiceApp/Takeover/TakeoverKeeper.swift` · `Core.reclaimSystemProxy`、`RouteTakeoverEvent`<br>`src/sysnet.rs` · `reclaim_routes`<br>`apps/macos/Sources/SluiceHelper/ProxyLease.swift` · `ProxyLease.adopt`、`ProxyLease.coreEnded`<br>`apps/macos/Sources/SluiceHelper/main.swift` · `CoreRunner.adopt`<br>`apps/macos/Sources/SluiceApp/Core/Core.swift` · `Core.adoptHelperCore` |  |
| T-83 | 新建智能配置（中国大陆与其他地区各一份，订阅含香港、美国、日本节点）；把模板发布到测试站点（`SLUICE_TEMPLATE_BASE`）：先发版本号更高、带 `# sluice-template-renames: Telegram=社交` 的模板，再发一份签名有效但版本更低的模板；最后发 `geosite.dat` 后改坏它的签名 | 说明卡显示模板版本和“在线更新”；旧“Telegram”组里选的节点出现在“社交”；ChatGPT 走 AI 且不经香港，Telegram 客户端（按 IP 连接）走社交，YouTube 的 UDP 443 被拒绝后视频正常；低版本模板不被使用、说明卡版本不变；GeoSite 签名坏时日志写明改用公开数据库，分流不变 | 否 | `src/ruleset.rs` · `template`、`template_version`、`template_renames`、`sluice_geosite`<br>`src/router/groups.rs` · `Router::follow_renames`<br>`scripts/check-templates.py` · `VARIANTS`<br>`apps/macos/Sources/SluiceApp/Profiles/ProfileOverview.swift` · `ProfileOverviewCard` |  |
| T-84 | 打包安装新版（ad-hoc），更新辅助程序；开启严格模式与断网保护后重启电脑，登录前后观察；登录后让 Telegram 随登录启动；另用 `DYLD_INSERT_LIBRARIES=<任意 dylib> /Applications/Sluice.app/Contents/MacOS/Sluice --helper status`；再把 App 换成未带 runtime 的旧版本体后打开 | `launchctl print system/dev.sluice.Sluice.helper` 显示开机即运行，登录前 `pfctl -a com.apple/250.SluiceGuard -sr` 已有规则，Telegram 在 Sluice 打开前连不上外网；注入的库不运行；旧本体连不上辅助程序（日志写明不是带 hardened runtime 的版本），设置里提示更新辅助程序；Sluice 的自动更新（Sparkle）照常，安装退出不提示解除保护，退出到重开期间原有断网保护保持；普通退出默认保留 | 否 | `apps/macos/Helper/dev.sluice.Sluice.helper.plist` · `RunAtLoad`<br>`apps/macos/Sources/SluiceApp/Takeover/CompatibilityHelper.swift` · `Plan`<br>`apps/macos/Sources/SluiceHelper/CoreValidation.swift` · `hardenedCDHash`<br>`scripts/build-app.sh` · `hardened` |  |
| T-85 | 开启增强模式（同时开着系统代理）：在 Gemini 桌面应用登录 Google 账号；用 `dscacheutil -q host -a name <域名>` 得到它的 fake IP，再 `curl -x http://127.0.0.1:6252 --connect-to <域名>:443:<fake IP>:443 https://<域名>/`（curl 对代理发 `CONNECT <fake IP>:443`，握手里仍是域名）；重启内核后重复一次；最后 `curl -x socks5://127.0.0.1:6253 https://198.18.0.250/` | Gemini 登录完成，请求列表里它的连接显示域名而不是 198.18.x.x，有上下行数据；curl 经代理连 fake IP 成功，日志显示域名；内核重启后同一 fake IP 仍可用，“内核实际状态”的虚拟地址表为“跨重启保留”；表里没有的地址立即失败，`GET /v1/status` 的 `fake_ip.stale_refused` 增加，`dial_refused` 保持 0 | 是 | `src/router/destination.rs` · `Router::destination`、`Router::refuse_fake_dial`<br>`src/fakeip.rs` · `Pool`、`install`<br>`src/inbound.rs` · `open_after_name`、`socks5_udp_associate`<br>`src/tun.rs` · `handle_tcp`、`handle_udp` |  |
| T-86 | 自动执行：`scripts/vm/run-t86.sh`（本机虚拟机，见第 1.1 节）。安装协议 10 的辅助程序，用户自己的配置开启增强模式（开着断网保护）；`ps -o user,group,pid,ppid,command -ax \| grep 'sluice run'`；访问网页、ping 一个外网地址、用 `hping3 --icmp-ts` 发一次 Timestamp 查询；查看“内核实际状态”；再 `sudo kill -9` 内核本体（子进程），之后另做一次 `sudo kill -9` netops；最后正常停止 | 两个进程：`run --as-owner` 为 root，`run --netops-child` 为当前用户、组为 1397506885；网页正常，局域网地址的 DNS 上游可用（降权内核的出站套接字由 netops 建立），断网保护下 Sluice 自己的连接不被拦，当前用户、root（`sudo curl`）和系统账户（`sudo -u nobody curl`）绑定网卡的直连都被拒绝；Timestamp 查询有回应；“权限”为 user，进程识别能看到 root 的系统服务；杀掉内核本体后 netops 恢复 DNS（`scutil --dns` 不再指向 fake IP）和路由并退出，杀掉 netops 后内核本体随即退出；`core.log` 里有 `sluice netops:` 的恢复记录 | 是 | `src/privileged.rs` · `prepare`、`split`（netops 的有效组）、`become_user`、`serve`、`serve_sockets`、`egress_socket`、`Ledger::undo`<br>`src/util.rs` · `egress_socket`<br>`src/sysnet.rs` · `journal`<br>`src/process.rs` · `Query`、`answer`<br>`apps/macos/Sources/SluiceHelper/KillSwitch.swift` · `KillSwitch.rules`、`TunnelOwner.core` |  |
| T-87 | 自动执行：`scripts/vm/run-t86.sh --test ipv6`（本机虚拟机）。手动配置虚拟机网卡的 IPv6，用 `ifconfig` 去掉、加回地址，造出“有路由没地址”“可用”“完全没有”三种网络，开着增强模式依次切换；让地址在 10 秒内出现又消失一次；另用 `ipv6 = false` 的配置在有 IPv6 的网络上开启 | 有路由没地址、完全没有时：IPv6 为“已阻断”，两段是隧道上的阻断路由，隧道只有 `fe80::1`，除回环外没有网卡带链路本地以外的 IPv6 地址，连微信 IPv6 服务器的 TCP 与 UDP 在 200 ms 内得到 `EHOSTUNREACH`；地址出现约 10 秒后改为“经隧道”（两段指向隧道，隧道带 `fdfe:dcba:9876::1`，有限定 en0 的 IPv6 默认路由）；地址消失后 6 秒内恢复阻断并删去这些；短暂出现的地址不改变状态；`ipv6 = false` 时有 IPv6 也阻断；切换过程中连续采样两个 IPv6 半区，始终指向隧道；成功后不留临时 `/2` 阻断，停止后不留 IPv6 路由；netops 没有拒绝命令 | 是 | `src/ipv6net.rs` · `usable`、`Tracker`<br>`src/sysnet.rs` · `Ipv6Routes`、`reconcile_ipv6`<br>`src/privileged.rs` · `check`<br>`scripts/vm/ipv6.sh` |  |
| T-88 | 隔离内核的 HTTPS/SVCB、STUN 与回环 SOCKS UDP 夹具；`scripts/vm/run-t86.sh --test privacy`。公网/专用机另核对启用 ECH 的浏览器与 HTTP/3 | ECH 默认关闭；开启后仅经原守护出口查询，保留 ECH、不下发真实地址 hints；失败无物理 DNS 补查，跨域/别名及解密主机安全回退。UDP 三次采样匹配 TCP，错配/旧代次/过期不发送，后续 STUN 不能借 QUIC 流发出；旧配置/未知内核/窄窗口/浅深色可用。VM 抓包无守护域名 DNS 外发，HTTP-only 节点 QUIC 被拒绝；空范围重载后全局只剩 DIRECT，API 拒绝选择范围外节点，撤回配置后恢复 | 是（离线夹具与 VM）；公网浏览器待验 | `src/dns/https.rs`、`src/guard/udp.rs`、`src/router/privacy.rs`、`GuardPrivacyTests`、页面快照 |  |
| T-89 | 自动执行：`scripts/vm/run-t86.sh --test logvault`（本机虚拟机）。以 root 运行 Helper，预置不同年龄的归档与旧版 `core.previous.log`，经 `SluiceHelper client log` 写入，再以普通用户和 root 删除 | 72 小时内归档保留、超过 7 天删除、各流各管；10 MB 切出有效 gzip；目录与当前文件 `sappnd`、归档 `schg`；`rm -rf`、`sudo rm -rf`、`sudo mv`、root 清空当前文件都失败；Helper 启动的内核写入日志库 | 否 | `apps/macos/Sources/SluiceHelper/LogVault.swift` | 12-05 虚拟机 25 项通过 |
| T-90 | 自动执行：`scripts/vm/run-t86.sh --test captive`（本机虚拟机；`SLUICE_VM_EXTRA_CORES="sluice-2.1.8=<路径>"` 加旧内核对照）。en0 别名地址上的假认证网络（`scripts/vm/captive/fakeportal.swift`）接管全部域名并返回登录页，服务 DNS 指向它；`scopedprobe` 像系统检测一样把连接绑在 en0 上 | 不开 Sluice 与开增强模式时，绑 en0 的检测都到达认证页；未限定的查询仍经 Sluice；en0 的限定解析器不是隧道 DNS | 否 | `src/sysnet.rs`（`TUNNEL_DNS_KEY`）、`src/privileged.rs` | 12-05 虚拟机：修复后通过；2.1.8 对照 16 秒超时（复现）。12-17 加“开断网保护”一段（打包带 Helper 的应用）：认证页在本地网段时能到达；系统检测发往公网地址（如 captive.apple.com 17.253.144.10）的 SYN 不离开 en0（关断网保护时离开），即无内核时断网保护挡住系统的认证检测（仍作断言）；同日加“内核运行时只放行认证”一段：经 Helper 启动内核、假认证页跳转到 203.0.113.10，`_captiveagent` 与登录页 80/443 离开 en0，其他地址、端口、root 与其他系统账户都不离开，登录后与内核停止后撤下，全部通过。虚拟机是有线网卡，系统自己的 Wi-Fi 认证检测与弹窗要专用机或用户确认 |
| T-91 | 面板切换最近、活动、DNS、客户端、流量、日志；来回拖动窗口跨过工具栏宽窄切换点（仅图标、图标和文本两种显示模式）；⌥⌘R、窗口菜单、菜单栏“打开面板”、活动页工具栏“面板”各打开一次；关闭主窗口后看面板；在面板点规则、策略组、节点；活动页“正在失败的目标 → 查看”、规则右键“查看命中的请求”、通知“查看日志”、DNS 设置“DNS 缓存”；`sluice://open/requests?view=dns`、`open/logs`、`open/dashboard` | 六个视图固定在侧栏，侧栏没有别的列表；工具栏只有一个铃铛和当前视图自己的项；应用、主机与处理结果的筛选在表格上方，没有项进 `>>`；切走再切回筛选、排序与选中都在；面板只有一个，再次打开只提到最前；关闭主窗口后仍实时更新；跳转打开主窗口对应页；各入口打开面板并定位到对应视图与内容；主窗口侧栏没有请求和日志 | 否 | `apps/macos/Sources/SluiceApp/Panel/PanelView.swift` · `PanelView`、`PanelWindow`、`Core.showPanel`<br>`apps/macos/Sources/SluiceApp/App/URLCommand.swift` |  |

### JavaScript 脚本

自动测试不依赖回环套接字：`src/script/mod.rs` · `tests`、`phase_two_tests`、`boundary_tests`、`capability_limit_tests`、`history_tests`（每个脚本最近 20 次运行、重载后保留）验证严格参数/引用、首次 `$done`、异常（含未处理 Promise）、超时和内存炸弹后恢复、Realm 隔离、存储的作用域/持久化/1 MiB 单键与 16 MiB 总上限、64 个定时器/20 个 HTTP 回调、200 并发/满队列、取消执行、cron 固定时钟及通知防递归。
`tests/fixtures/scripts/` 是本仓库原创的客户端检测、嵌套回调/Promise、JSON 改写、存储、DNS 与通知样例。

`src/mitm_script.rs` · `tests`、`integration_tests` 使用内存正文和 `tokio::io::duplex` 验证 URL/头/正文顺序、模拟响应、gzip、超限原样继续、二进制/多值头、非法返回不产生部分修改、内部请求跳过及 abort 关闭连接并保留记录。
`src/script/http_client.rs` · `tests::script_http_client_routes_internal_callbacks_and_validates_policies_without_sockets` 验证真实 HTTP/1.1 回调、JSON POST、策略组、Cookie、原域名与 no-resolve 分流、内部标记和本地/无效策略拒绝；`cookie_tests` 验证 Cookie 的主机/路径/Secure/到期限制。
只有出站流替换成内存流，没有访问本机 HTTP 服务。

`src/dns.rs` · `script_tests::script_dns_addresses_cache_only_with_ttl_and_internal_queries_bypass` 验证 DNS 线包、显式 TTL 缓存、无 TTL 不缓存及引导/节点/内部排除条件；返回地址、上游与 `{}` 的类型和排他性另由 `src/script/mod.rs` · `phase_two_tests::script_dns_answers_are_exclusive_and_typed_and_cron_uses_fixed_clock` 验证。
`src/api.rs` · `script_tests::script_api_lists_runs_and_disables_cron_over_a_duplex_stream` 验证列表、缓冲通知、POST 鉴权、手动执行、开关及 404/409。
模块前置顺序、路径重定位与远程本地文件拒绝见 `src/module.rs` · `script_tests`；脚本配置的 generic、webview 引擎等非法选项拒绝见 `src/script/mod.rs` · `tests`。

应用的 `ScriptTests` 验证保留引用参数的配置编辑、状态与 HTTP 执行记录解码、旧内核兼容、通知 SSE/缓冲去重、只允许用户点击打开 Web 链接，以及命令面板的 cron 状态筛选；相关 `ModuleConfigTests`、`CommandPaletteTests`、`HTTPExchangeTests` 一起运行。不申请系统通知权限、不运行应用、不写用户 Library。

复现：`cargo test --lib -- script`；另跑 `cargo test --lib config::tests`、`rule::tests`、`module::tests` 和 clippy。
Swift：`swift build`、`swift test --filter 'ScriptTests|CommandPaletteTests|ModuleConfigTests|HTTPExchangeTests'`。
NE 只编译/链接：先按 macOS 26.1 的 C/Rust deployment target 构建 staticlib，再用 `SLUICE_BUILD_EXTENSION=1 SLUICE_CORE_LIB_DIR=<target/release 的绝对路径> swift build --product SluiceTunnel`；外部静态库变化时须让 Tunnel 源码重新编译以触发链接。

以下运行边界仍须在满足本节网络前提的真机上验证，自动测试和链接成功不代表已经执行：

| 编号 | 操作 | 预期 | 需外网 | 源码 | 结果（日期） |
| --- | --- | --- | --- | --- | --- |
| S-01 | Helper 和 NE 后端分别启用二十个脚本，覆盖六种触发，并连续制造超时/内存超限 | 内核不崩溃，后续脚本正常；记录实际常驻内存和 NE 系统限制，无异常退出 | 是 | `src/script/mod.rs` · `ScriptHost::new`、`run` |  |
| S-02 | 保持独立内核运行，退出应用后产生通知，再重新连接应用；断开/恢复事件流 | 最近五十条按 ID 去重补发；通知条和系统通知正常，未授权时仍在通知条可见，用户点击才打开 Web 链接 | 否 | `src/script/events.rs` · `notifications`；`apps/macos/Sources/SluiceApp/Rules/Scripts.swift` · `Core.receiveScriptNotification`、`ScriptNotificationPresenter` |  |
| S-03 | cron 临近触发时睡眠，错过多次后唤醒；再切换配置 | 错过的触发不补跑；下一次正常运行；旧配置的 cron 不再触发，network-changed/profile-reloaded 正确 | 否 | `src/script/events.rs` · `ScriptHost::start_cron`；`src/router.rs` · `set_network_environment`；`src/reload.rs` · `Reloader::install` |  |
| S-04 | 更新远程脚本并等更新周期；再模拟下载失败 | 成功后显示新 BLAKE3 和更新事件；下载失败使用可用缓存或只让脚本报错，不中断配置 | 是 | `src/script/mod.rs` · `load`；`src/reload.rs` · `Reloader::install` |  |
| S-05 | 在窄窗口和中英文下打开“脚本”页、开关脚本、运行 cron、查看 HTTP 脚本详情 | 控件不拥挤，开关失败回退，按钮原位显示进度，错误/耗时/notes 可见；模块开关的运行期范围明确 | 否 | `apps/macos/Sources/SluiceApp/Rules/ScriptsView.swift` · `ScriptsView`<br>`apps/macos/Sources/SluiceApp/Core/HTTPExchange.swift` · `ScriptExecutionDetails` |  |

## 4. 目前做不到的验证

以下内容尚未验证，不能从本地测试推断：

- Codex 账号扩展的正式下载源部署、真实 OAuth、钥匙串授权、真实账号用量，以及跨账号重启桌面后的实际登录与原会话续接。保留文件的离线测试不能证明原对话在另一个账号下可继续，也不能证明云端历史可用。

- Network Extension 的签名激活、真实 VPN 路由、与其他 VPN 共存，以及睡眠和唤醒后的行为。
- 出口守护的断网保护（pf 规则与 `user` 匹配，含网页认证放行在真实 Wi-Fi 上让系统弹出登录窗口）尚未在真实机器上验证，Network Extension 的 `includeAllNetworks` 同样依赖签名激活；已有证据包括规则/判定测试及部分 Helper 虚拟机场景，不能替代专用机保护连续性和原生 NE 验收；具体结果按源码批次见开发记录。
- 与 Cloudflare 真实设备账号的 MASQUE 互通；通用 CONNECT-IP / mTLS 测试不能证明某个厂商账户服务兼容。旧版 Snell v1/v2/v3 的官方历史安装包未取得，使用独立 Mihomo 服务端验证，不标为官方二进制验证。
- QUIC v2 的原生终结和 ECH 隐藏的 SNI；MITM 不会绕过 ECH。
- 与其他代理客户端的同机速度、稳定性和功耗对比。
- 合成性能测试（20,000 个选项、10,002 条规则、2,000 行日志）只说明索引和复用正确，不代表应用帧率或端到端性能。
