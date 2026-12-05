# 特权 Helper（增强模式）

<!-- toc -->
- [当前兼容安装路径](#当前兼容安装路径)
- [组成](#组成)
- [流程](#流程)
- [调用方校验与安全性](#调用方校验与安全性)
- [核心校验与暂存](#核心校验与暂存)
- [ad-hoc 签名下 SMAppService 是否可用](#ad-hoc-签名下-smappservice-是否可用)
- [CI](#ci)
- [菜单栏辅助程序的通信边界](#菜单栏辅助程序的通信边界)
- [DNS 恢复文件与内核暂存](#dns-恢复文件与内核暂存)
- [嵌入内核的停止边界](#嵌入内核的停止边界)
- [受保护日志库](#受保护日志库)
<!-- /toc -->

## 当前兼容安装路径

ad-hoc 构建优先复用已能正常握手的辅助程序；不可用时使用用户选择的兼容安装方式。必须从 `/Applications/Sluice.app` 运行，首次安装或更新辅助程序时由 macOS 请求一次管理员授权。它将辅助程序和内核安装到 root 所有的 `/Library/PrivilegedHelperTools/dev.sluice.Sluice`，使用绝对路径的传统 LaunchDaemon plist 加载；系统代理和增强模式随后共用该辅助程序，不在每次切换时运行管理员脚本。

安装文件先复制到受保护的临时目录并验证预先捕获的签名哈希；plist 校验 SHA-256。辅助程序用内核执行的 `cdhash` 要求限制连接方为已安装的应用构建，继续保留原有内核签名/内嵌哈希校验和进程退出清理。升级应用导致哈希改变时，设置页的“代理辅助程序”卡片显示「需要更新」，开启代理时明确提示一次重新授权，授权后复用已装辅助程序；该卡片也可修复或卸载兼容辅助程序。

正式 Developer ID 构建仍支持下面的 SMAppService 注册路径。注册成功并不代表启动成功：设置与开关都会核验真实 XPC 回复；失败后只修复一次，并明确报告错误。

启动检查、设置页和代理接管共用 `HelperClient.once` 的修复任务；修复结束前不会启动另一份安装器。应用直接进入修复，需要密码时只显示系统授权框；只有后台项待批准时显示应用的“打开系统设置”对话框。成功后重试等待的操作，失败或取消后停止，事件里的按钮仍可重试。兼容安装先等待旧 launchd 任务卸载，再复制并装载新版本；装载有界重试，最后通过新 XPC 连接确认版本与权限。

增强模式的系统操作需要 root。Helper 以 root 启动并拆出 netops，业务内核降为配置所属用户；应用不再为每次接管执行管理员脚本。协议版本以 `SluiceHelperShared/HelperProtocol.swift` 为准，当前工作区为 10；已安装版本须实际握手确认。

## 组成

| 文件 | 位置 |
| --- | --- |
| `SluiceHelper`（`apps/macos/Sources/SluiceHelper`） | `Sluice.app/Contents/MacOS/SluiceHelper` |
| `dev.sluice.Sluice.helper.plist`（`apps/macos/Helper`） | `Sluice.app/Contents/Library/LaunchDaemons/` |
| XPC 协议（`apps/macos/Sources/SluiceHelperShared`） | App 与 Helper 共用 |
| 核心哈希槽（`apps/macos/Sources/SluiceCoreHash`） | 编译进 Helper 的每个架构切片 |

`scripts/build-app.sh` 负责拷贝和签名（Helper 的签名标识为 `dev.sluice.Sluice.helper`，核心为 `dev.sluice.core`）。先签名核心，再用 `scripts/record-core-cdhash.sh <helper> <core>` 将核心各架构的 cdhash 写入 Helper，最后签名 Helper 和 App。写入会改变 Helper 的字节，因此必须在 Helper 签名前完成。

## 流程

1. 首次打开增强模式时，App 调用 `SMAppService.daemon(plistName:).register()`，系统提示用户到「系统设置 › 通用 › 登录项与扩展」允许 Sluice。在用户批准之前，App 打开该设置页并提示完成首次批准，不再自动回退到反复弹出的密码框。
2. 批准后，App 通过 Mach 服务 `dev.sluice.Sluice.helper`（`NSXPCConnection`，`.privileged`）发送 `start(config:appPID:)`。
  Helper 将 `Contents/Resources/sluice` 复制到受保护的暂存目录，校验副本签名后，以 root 运行副本的 `run --as-owner <config>`（协议 9 起）。
  配置文件属于普通用户时，这个进程在任何线程启动之前就拆成两个（`privileged::prepare`）：自己留作 root 的 netops，再以 `run --netops-child <uid> <config>` 启动内核本体；内核本体一开始就换成配置所属用户（带该用户的附加组），有效组是专用组号 `1397506885`（`privileged::CORE_GID`，系统里没有这个组，只有 root 能把它给进程），然后经继承来的描述符 3 连接 netops；描述符 4 是只有 netops 持有写端的管道，netops 不在了内核立即退出。
  路由、DNS、IP 转发、utun、53 端口、DNS 恢复记录和读取其他进程的套接字都经 netops 执行；内核自己连接用的 TCP/UDP 套接字也由 netops 建好（只建空套接字，不带地址和选项），经描述符 5 这条单独通道交给内核，由内核绑定网卡和连接（`privileged::egress_socket`）。
  原因是开着隧道时，macOS 的“本地网络”隐私会拒绝普通用户进程自己建的套接字连接局域网（路由器 DNS、NAS、局域网代理），并把它记在无法弹出授权的 SluiceHelper 名下，而 root 建的套接字不受限。
  接收和回应局域网客户端不受影响，监听套接字仍由内核自己建。
  命令按白名单检查（`privileged::check`）；netops 记下内核加过的路由、改过的转发开关和恢复记录，内核没有自己恢复就退出（崩溃、超过 8 秒的退出期限）时，由 netops 依次恢复 DNS、转发和路由后再退出。
  Helper 看到的仍是一个进程：停止请求发给 netops，由它转给内核，内核经它恢复系统设置；`/v1/status` 报告的 PID 也是 netops 的，与 Helper 交给应用的一致。
  配置属于 root 时照旧整个以 root 运行；旧版 Helper 不带 `--as-owner`，新内核在它下面也照旧以 root 运行。
  “内核实际状态”的“权限”一项显示内核以哪个账户运行。
  核心路径由 Helper 自己决定，调用方不能指定要执行的程序。
  Helper 通过管道读取核心的 stdout/stderr，读到即写到 `/Library/Logs/Sluice/core.log`（root 拥有，0644），不等凑满一块；运行中每满 10 MiB 轮转到 `core.previous.log`，两份文件各不超过 10 MiB。
  文件或日志目录被清理后，下次输出自动重建；App 在后台有界跟读这个文件。
  资源缓存按配置文件所属用户定位到同一份 `~/Library/Caches/Sluice`，不使用 Helper 自己的 HOME；root 通过固定目录描述符和原子替换写入，缓存文件归该用户所有、权限为 `0600`，不跟随缓存目录或临时文件符号链接。
  下载、配置构建失败或任务取消时保留旧缓存。
3. 停止时调用 `stop`：Helper 发送 SIGINT，核心恢复路由和 DNS；如果 10 秒内没退出就 SIGKILL（utun 随进程关闭；系统 DNS 是 netops 写入的 configd 临时键，随 netops 消失，见 `design-notes.md`“认证网络与系统 DNS”）。
4. **App 崩溃时代理不中断**：Helper 用 `DispatchSource.makeProcessSource(.exit)` 监视 App 的 PID。
  正常退出时 App 先请求停止（`stop`）；App 没有请求停止就结束（崩溃、被强杀）时，增强模式核心继续运行，路由、DNS、断网保护和系统代理保持原样，等待重新打开的 App 用 `adopt` 接管（同一配置、控制 API 报告同一 PID 才接管，否则照旧停止后重启）。
  核心在没有 App 的情况下自己退出时，才恢复为它保留的系统代理。
  没有 Helper 核心运行时（普通系统代理模式），App 结束仍立即恢复系统代理。
  普通系统代理同样绑定实际开启代理的 App 进程和 XPC 连接；无关的状态查询连接断开不会触发恢复。
  代理租约独立于核心重启。
5. 系统代理也通过同一个 Helper 的 `setSystemProxy` XPC 接口设置：仅接受本机回环地址和有效端口，通过 SystemConfiguration 在持锁事务中更新网络服务。
  首次接管前，将各服务的 HTTP/HTTPS/SOCKS/PAC/WPAD 原设置保存到 root 所有、仅所有者可读写的 `/Library/Application Support/Sluice/ProxyState/system-proxy.plist`；重复开启不会用 Sluice 自己的设置覆盖原值。
  关闭时按协议组恢复仍由 Sluice 接管的字段，保留其他程序后来改动的代理以及例外列表；恢复失败保留备份。
  正常退出时先同步请求恢复代理，再关闭内核监听；崩溃或所属连接断开时，没有 Helper 核心运行就由 Helper 立即恢复，有核心运行就为它保留（见上一条）。
  Helper 重启会恢复残留备份，恢复失败按 1、2、4、8、16、30 秒退避重试（此后保持 30 秒），新的接管会取消旧恢复任务。
  辅助程序协议版本为 9（内核以 `run --as-owner` 启动、降为配置所属用户，断网保护按内核的专用组放行它自己的连接；8 为开机启动与调用方校验；7 为断网保护只放行 Helper 内核自己的 utun、新增 `adopt`，App 崩溃时内核和系统代理保持运行），旧版需更新后才能使用新流程：应用发现辅助程序版本过旧时进入共用修复流程，重新注册或安装；需要管理员权限时只由系统询问一次。
  新版本 Sluice 第一次启动时（`HelperUpgrade`，按 `CFBundleVersion` 记录上次登记时的构建），先发送 `hello`：能应答就只记录构建号；不能应答时，SMAppService 方式直接注销并重新注册，兼容方式进入同一安装任务并由系统请求管理员授权。
  这样旧构建留下的登记（ad-hoc 签名下按代码签名识别）不会让新应用连不上辅助程序。
  没有备份的旧安装只能安全解除匹配的 Sluice 代理，无法重建从未记录的原设置。
  辅助程序不可用时明确提示批准或修复。
6. 点击系统代理会先等待内核控制 API 就绪，再设置系统代理；验证或启动失败时不修改代理。开启增强模式时记录此前是否已启用 Sluice 普通系统代理：关闭增强模式后，仅此前已启用时回到普通代理，否则退出接管并恢复原系统代理。关闭系统代理也会退出增强模式。
7. **出口守护的断网保护**：`setKillSwitch(enabled:tunnelSource:)` 在 pf 锚点 `com.apple/250.SluiceGuard`（系统自带 `/etc/pf.conf` 会加载 `com.apple/*`）写入规则，`killSwitchStatus` 查询状态。
  开启后，用户进程（uid ≥ 501）的 TCP 和 UDP 只能经 Helper 内核自己的 utun 发出，或发往本机、私有和链路本地网段、组播与广播；其余立即拒绝（`tunnelSource` 已不使用）。
  哪块 utun 属于内核，由 `TunnelOwner.core(launched:)` 从进程自己持有的 utun 控制套接字读出：拆分后的内核要 netops 和内核本体持有同一块才算。
  内核自己的连接按账户放行：以 root 运行的内核和系统账户本来就不在 uid ≥ 501 之内，降为用户的内核出站用的套接字由 netops（root）建立，同样不在其内；对降为用户的内核另有一道按组放行，由 Helper 读出 netops 子进程的有效组，确认是专用组号且系统里没有这个组之后，才加一条按该组放行的规则（`KillSwitch.rules(tunnel:group:)`），同一用户的其他程序没有这个组，照样被拒绝。
  内核一退出，放行立即撤销。
  Helper 用 `pfctl -E` 取得引用令牌，解除时用 `pfctl -X` 归还，不关闭其他程序启用的 pf。
  解除时先确认锚点已清空，再移除启用状态；清空失败保留状态和引用令牌，归还引用失败则保留令牌供重试，并返回对应错误。
  状态记录在暂存目录的 `kill-switch` 文件；核心退出时保持，Helper 启动时按记录重新装上，只有显式关闭才解除。
  Helper 的 launchd 配置带 `RunAtLoad`（SMAppService 与兼容安装两种方式都有，协议版本 8 起），开机时在任何用户登录之前启动，所以断网保护在登录项（包括受守护的应用）运行之前就已恢复；以前只在 App 第一次连接时才启动，登录到 Sluice 打开之间有一段空档。
  pf 的 `user` 条件只对 TCP 和 UDP 生效，所以 ICMP 不在断网保护范围内。
  规则文本见 `KillSwitch.rules`。
8. 模式重启前先解除系统代理，等待旧内核清理后启动新内核，确认就绪再接回系统代理。Helper 的启动、退出恢复和下一次启动在同一串行队列执行；DNS 恢复未完成时拒绝启动替代内核。Helper 与 Rust 内核共用 `/var/tmp/sluice-dns-backup.lock` 的文件锁，内核在接管 DNS 期间持锁，恢复时仅删除仍属于本次恢复的备份，避免旧恢复覆盖新 DNS。恢复失败时不让代理指向未就绪的监听端口。当前 DNS 使用隧道服务的临时注册键，退出时撤销；物理服务 DNS 的备份恢复仅用于旧版本遗留记录，随后清理路由。
9. **更新与重新注册**：Sluice 更新后第一次启动（`HelperUpgrade.refreshAfterAppUpdate`）、更新弹窗和接管前的检查（`HelperClient.ensureReady`）都走 `HelperRecovery.ensure`：先检查一次，回答是旧版本就立刻重新注册；没回答时先等最多 5 秒（刚注册或刚批准的 Helper 还在启动，这时重新注册可能又要求批准），仍不行才重新注册。
  重新注册或安装兼容辅助程序之后，每 0.5 秒用新连接检查一次，最多 20 秒，直到新版本回答——launchd 要先结束旧的 Helper 再按需启动新的，只检查一次常常落在切换中间。
  同一时间只做一次重新注册（`HelperClient.repairRegistration` 合并并发调用），启动检查、弹窗和接管不会互相注销对方刚注册的 Helper。

网络偏好设置锁忙或会话已过期时，Helper 用新会话重试，累计退避最多 2.5 秒。取得锁后才读取并写入网络服务和代理备份。若始终无法取得锁，本次操作不变更代理租约。应用只恢复这次切换中已经变更的步骤，保留仍在工作的内核和代理。

休眠时关闭已有错误提示，但不停止代理：系统代理、增强模式的 TUN 和路由都保留，内核随系统挂起，唤醒后立即继续工作，避免唤醒后到恢复完成之间应用直接联网。
内核自己判断刚睡醒（比较计入和不计入睡眠的两个系统时钟，睡了 20 秒以上才算）：等物理网络有网关（最多 20 秒），按需改指增强模式的出口路由，然后用缓存的订阅和规则集重建路由器（新的出站会话池和 DNS 连接，选择和测速结果保留），关闭睡前打开的连接，让应用立即重连。
休眠期间进程内的计时停止，旧的代理会话、DoH/DoT 连接看起来仍然新鲜，实际早已断开，以前要关掉代理再打开才能恢复。
唤醒后应用检查系统代理仍指向 Sluice：休眠前指向 Sluice、等到 macOS 有了主网络服务、连续两次（每 0.25 秒一次）仍不是时（唤醒后 DHCP 完成前没有主服务，全局代理设置读出来是空的，最多等 30 秒），只重新设置系统代理，不重启内核；内核在休眠中退出、或重新设置系统代理失败时，才启动静默恢复，持续到代理恢复成功或用户主动操作，不依赖固定 10 秒窗口。
物理网络在唤醒后一分钟内回到休眠前的同一网络（接口和网关相同）不触发增强模式重启。
后台网络恢复失败只记录日志，用户主动启动或切换代理失败仍显示错误提示。

应用在唤醒时重新开始计算网络稳定等待时间。控制端口可能在 TUN 和路由就绪前开始监听，应用会等 `GET /v1/status` 的 `ready` 为真才确认启动并应用系统代理。旧版内核没有该字段时沿用原来的就绪判定。休眠或用户操作可以取消后续自动重试，已经开始的代理切换会完成或回滚。

命令行调试：`Sluice.app/Contents/MacOS/Sluice --helper status|register|unregister|hello`，以及 `SluiceHelper client hello|status|start <config> [watch-pid]|stop|killswitch on [cidr]|off|status`。

## 调用方校验与安全性

- **Developer ID 签名**（Helper 读到自己的 Team ID 时）：对每个连接执行 `setCodeSigningRequirement("anchor apple generic and identifier \"dev.sluice.Sluice\" and certificate leaf[subject.OU] = \"<TEAM>\"")`。这项检查由内核基于 audit token 完成，不受 PID 复用影响。
- **ad-hoc 签名（当前状态）**：没有身份可以校验。
  连接时检查调用进程的可执行文件路径（`proc_pidpath`）等于同一 bundle 里的 `Contents/MacOS/Sluice`，并把磁盘上这个程序的 cdhash 设为每条消息的签名要求（`setCodeSigningRequirement`，由内核按 audit token 检查，不受 PID 复用影响）；兼容安装钉住安装时的 cdhash，并要求磁盘上的程序仍是它。
  两种方式都要求这个程序带 hardened runtime（`hardenedCDHash`，按文件身份缓存）：runtime 标志在 cdhash 覆盖的签名里，所以有这个 cdhash 的进程不可能被 `DYLD_INSERT_LIBRARIES` 注入代码。
  2.0.2 及以前的发布包是不带 runtime 的 ad-hoc 签名，同一用户的任何程序都能这样注入 Sluice 进程并通过路径检查，从而驱动 Helper（已在本机用只读的 `Sluice --helper status` 验证注入生效）；`scripts/build-app.sh` 现在给 App、Helper、核心和菜单栏程序加 hardened runtime，App 另加 `com.apple.security.cs.disable-library-validation` 以加载 ad-hoc 的 Sparkle（库验证比较 Team ID，ad-hoc 没有），DYLD 变量仍被禁止。
  仍然存在的弱点：
  - 能写入 `Sluice.app` 的任何人（同一用户，例如 App 放在 `~/Applications` 里）都能替换 `Sluice` 本体（换成另一个带 runtime 的 ad-hoc 程序），从而请求 Helper 启动已经通过校验的内核及 root netops；
  - root 会读取调用方给出的任意配置文件路径，配置可以让核心监听端口、改路由和 DNS。
  Helper 不接受调用方传入的可执行文件，而且会独立校验核心；但在 ad-hoc 构建中，调用方身份校验仍然较弱。正式发布应使用 Developer ID。上述模型以 launchd 运行的 Helper 本身可信为前提，不能防止攻击者替换 Helper 本身。

## 核心校验与暂存

- 默认暂存目录是 `/Library/Application Support/Sluice/Helper`，只允许通过守护进程 plist 的 `EnvironmentVariables` 中的 `SLUICE_HELPER_STAGE_DIR` 覆盖，XPC 请求不能指定。
  缺失目录以 0700 创建；用 `lstat` 检查最终目录必须是目录、归 `geteuid()` 所有（系统 daemon 即 root），且不能被组或其他用户写入。
  祖先目录也拒绝符号链接及组/其他用户可写目录，所有者必须是 root 或 Helper 的有效用户，防止暂存路径被重命名替换。
  覆盖路径必须是绝对路径，不能使用 `/tmp` 等符号链接或公共可写目录。
- 每次启动都建立独立的 0700 子目录，将核心的字节复制到新的 0500 文件；不继承来源的 ACL、所有权或硬链接。来源必须是普通文件，拒绝符号链接。**只验证并执行暂存副本**，所以校验期间或之后替换 bundle 中的核心不会改变本次执行的文件。启动失败、校验拒绝或核心退出后清理本次副本。
- **Developer ID 签名**：Helper 读到自己的 Team ID 时，使用 `SecStaticCodeCheckValidity`，标志为 `kSecCSCheckAllArchitectures | kSecCSStrictValidate`，要求 `anchor apple generic and identifier "dev.sluice.core" and certificate leaf[subject.OU] = "<TEAM>"`。只接受同一团队、指定标识的有效签名核心。
- **ad-hoc 签名**：先用相同标志校验完整签名（不附加 requirement），再读取 `kSecCodeInfoUnique`，将十六进制 cdhash 与 Helper 内嵌的构建时列表比较。有效签名本身不足以获得信任：替换成其他有效签名程序也会被拒绝。
- `SluiceCoreHash` 的 C 槽是带 `volatile`、`used` 的 200 字节数组，以 `SLUICE-CORE-CDHASH:` 开头，其余初始为零。记录脚本通过 `lipo -archs` 和每个架构的 `codesign -d -a <arch> -vvv` 获取 cdhash，用 Perl 写入逗号分隔列表，并修补通用 Helper 中的全部槽。槽为空时明确报错并拒绝启动；只运行 `swift build` 得到的 Helper 需要先记录哈希，再重新 ad-hoc 签名，才能启动核心。
- 校验或目录检查失败均通过 `start` 的错误回复返回给 App，由 App 显示错误并提示修复辅助程序。

## ad-hoc 签名下 SMAppService 是否可用

本机实测（macOS 27，ad-hoc 构建）：`register()` 成功，状态变为 `requiresApproval`，`unregister()` 也正常。
也就是说，**注册本身不需要 Developer ID**。
本机没有点击批准（这台机器同时运行其他代理软件，不在本机启用 TUN），所以「批准后 launchd 能否拉起 ad-hoc 签名的 daemon」没有在本机验证。
已知 macOS 会对后台项做签名和 Gatekeeper 评估：未公证或被隔离（quarantine）的下载版可能被拒绝，或者每次构建后需要重新批准，因为 cdhash 会变。
这种情况下 XPC 调用失败，App 提示修复或重新批准辅助程序，不再反复请求密码。

结论：开发构建可以用 ad-hoc；面向用户分发时，App 和 Helper 都应使用同一个 Developer ID 签名，并启用 hardened runtime 和公证。签名后 Helper 自动切换到代码签名校验，无需改代码。

## CI

`.github/workflows/ci.yml` 的 `helper` job（`scripts/ci/helper.sh`）：CI 无法点击「批准」，所以先记录核心 cdhash 并用 `codesign -f -s -` 重新签名 Helper，再用 `launchctl bootstrap system` 加载一个等价的 plist（`Program` 指向构建出的 Helper，用环境变量指定核心路径和允许的客户端），然后用 `SluiceHelper client` 依次验证：XPC 握手以 root 运行、拒绝其他可执行文件、无 TUN 启停、将核心临时替换为 `/usr/bin/true` 后 `client start` 必须报错拒绝（随后恢复原核心）、通过 Helper 启动增强模式并通过 `tun-check.sh` 检查，再结束显式传入的 CLI watch-pid，确认该测试内核退出并还原。
这里不是正常 App 所有者崩溃路径：App/XPC 所有者消失时保留内核等待 adopt，不能用 CLI watch-pid 用例声称已验证 App 崩溃接管。

日志的唯一留存处是 Helper 管理的受保护日志库 `/Library/Logs/Sluice`（协议 10 起，设计见 `design-notes.md`“受保护的日志库”）：`core.log` 收 Helper 启动的内核输出，以及应用经 XPC `appendLog` 交来的、应用自己启动的内核输出；`events.log` 收应用的事件。
每个文件写到 10 MB 切成 `core-<UTC 时间>.log.gz` 归档；72 小时内的归档从不删除，超过 7 天的删除，其间总量超过 1 GB 时从最旧的删起。
目录和当前文件带 root 才能设和清的只可追加标记（`sappnd`），归档带不可变标记（`schg`），普通用户、清理工具和不先清标记的 `sudo rm -rf` 都删不掉，只有 Helper 删除时自己先撤下标记；持有管理员权限并专门清掉标记的人仍能删除。
`~/Library/Logs/Sluice` 里的文件只是工作副本。
诊断包收集用户日志目录、受保护目录的当前文件和最近 72 小时的归档（解压后脱敏），并在 `helper-logs-state.txt` 写明日志库是否受保护。
日志统一脱敏，跳过符号链接。
配置切换可能需要加载订阅和规则集，客户端为该操作保留 120 秒请求时间，普通控制请求仍使用原超时。

辅助程序的安装、更新和就绪检查属于同一次提示流程：处理期间重复触发不会再次打开安装提示；安装后仍未就绪时显示明确失败，不自动循环要求授权。静默网络恢复不会因 root 内核启动失败反复弹出辅助程序提示。

单个 XPC 请求超时只结束该请求，不注销应用持有的共享连接，避免把一个请求失败误当作整个所有者会话结束；App 所有者消失时的保留/adopt 与 CLI watch-pid 的停止规则分别处理。
真实连接失效和应用退出仍按原规则清理。
每次启动 root 内核前，将旧 `core.log` 保留为 `core.previous.log`（接管旧版超大日志时限制到 10 MiB）；诊断包同时包含两者。
Helper 排空旧进程输出并写入实际退出码或终止信号后才允许新进程使用日志，避免混入新进程日志。
SSE 不可用时，App 在后台每次最多读取最近 256 KiB、保留至多 2000 行，按字节线性分行；超出 64 KiB 的单行会截断。
文件轮转、截断或积压超限时从最近记录继续并显示缺口提示。

启动时清理遗留内核由正式应用的根 `Core` 实例显式启用（`discoverExisting: true`），许可证到期回调也只由该实例注册。测试和预览创建的实例默认不发现或停止现有内核，也不覆盖正式应用的到期处理；即使测试配置与正在运行的应用使用相同 API 端口，构造状态对象也不会触发关闭请求。

## 菜单栏辅助程序的通信边界

`SluiceMenuBar` 和主应用使用独立的命名 Mach 端口。
每个请求和回复都从内核 trailer 取得 audit token，以其中的 PID 查询 `proc_pidpath`，并通过 audit-token 绑定的 SecCode 查询签名。
只接受可执行文件位于同一外层 Sluice.app 包内的进程；路径先规范化并解析符号链接，Developer ID（及其他带团队 ID 的构建）还要求相同团队与有效签名。
无法取得身份、缺少 trailer、越界消息和其他来源均丢弃并记日志。
单条正文上限 2 MiB，发送和等待回复均有超时；应用只有收到通过身份校验的 ping 回复才认为菜单辅助程序已重连。
未打包的开发构建没有这条通信通道，使用主应用菜单图标。

路径/团队/符号链接及未打包发送者被拒绝的测试不启动菜单进程。真正的跨进程菜单测试须显式设 `SLUICE_E2E_MENUBAR_HELPER=1` 并使用打包版本；日常单元测试不会启动辅助程序。

## DNS 恢复文件与内核暂存

增强模式现在不再改物理网络服务的 DNS，也不再写 DNS 备份；以下备份与恢复只用于旧版本留下的备份。
内核和 Helper 共用 `/var/tmp/sluice-dns-backup.lock` 的终身锁。
降为用户的内核不直接碰这两个文件，而是经 netops 加锁、读写和清除（`sysnet::journal`、`privileged::JournalOp`），所以文件始终属于 root；netops 写入前检查每行都是服务名加地址，锁一直持有到它退出。
恢复前都用描述符校验：普通文件、属于当前有效用户（正式运行时为 root）、不允许组或其他用户写入、只有一个硬链接；不跟随符号链接，并用非阻塞打开避免 FIFO 卡住。
DNS 备份最多 1 MiB，读取途中也检查上限。
内核先完整写入私有临时文件并同步，再以不覆盖已有路径的方式发布；恢复失败或内容已换代时保留备份，不猜测并改写 DNS。
安全检查不通过时拒绝恢复和继续接管，不能把不可信文件当作网络设置。

Helper 暂存的内核文件最多 512 MiB；复制期间增长或缩短都拒绝，失败后删除本次私有暂存目录。不会因为调用方提供了一个不断增长的文件就无限复制。相关测试只操作测试目录和模拟 DNS setter，不执行本机网络设置。

## 嵌入内核的停止边界

Network Extension 的 C ABI 使用“已停止 / 运行中 / 正在停止”三态。停止时先发取消，再等待工作线程退出，最后才允许下一次启动；并发的停止调用等待当前清理结束，不会误停随后启动的新内核。正在停止时来自嵌入 API 的关闭请求仍算已接受，不退回向宿主进程发送 SIGTERM。相关 Rust 测试使用模拟工作线程、同步通道和 Unix socketpair，不启动内核、监听 TCP 或运行实际隧道。

## 受保护日志库

协议 10 新增 `appendLog`，由 Helper 的 `LogVault.swift` 管理日志目录和 core/events 流；应用通过 `ProtectedLogForwarder` 追加。当前活动文件按约 10 MB 归档 gzip，普通清理保留至少 72 小时、超过 7 天删除，中间按 1 GB 总量从旧清理。新策略不会补回之前已丢失的日志。

目录和活动文件使用 `sappnd`，归档使用 `schg`；已授权 Helper 在受控队列中轮转/清理。标志在测试虚拟机验证，不是对 root、系统恢复或磁盘故障的绝对防护承诺。Helper 不兼容或不可用时，应用有未保护的本地回退并在诊断中注明。行为设计见 `design-notes.md`“受保护的日志库”，当前验收缺口只在 `development.md`。
