# Sluice 中文用户指南

Sluice 是采用 Surge 风格配置的规则代理，包含命令行内核和 macOS 应用。普通模式提供 HTTP、SOCKS5 代理；增强模式通过 TUN 接管不遵循系统代理设置的应用。

本文依据当前仓库的[示例配置](../examples/sluice.conf)、[增强模式示例](../examples/tun-test.conf)、[配置解析器](../src/config.rs)及相关实现编写。Surge 风格不代表兼容 Surge 的全部配置；功能和参数以当前源码为准，主要差别见[兼容范围与未实现功能](#10-兼容范围与未实现功能)。当前支持通过 `[MITM]` 解密指定主机的 HTTPS，并进行 URL、Header 和 Body 重写；启用前需生成并信任 CA，详见[MITM 与证书信任](#7-mitm-与证书信任)。普通转发和仅开启增强模式不需要安装 CA。

首次使用可依次阅读[安装](#1-安装)、[首次运行](#2-首次运行)、[节点](#3-添加节点)或[订阅](#4-添加和更新订阅)。需要调整分流时阅读[规则](#5-规则与出站模式)；需要接管不遵循系统代理的应用时阅读[增强模式](#6-增强模式tun)。遇到问题可直接查看[故障排查](#9-故障排查)。

## 1. 安装

### 从源码构建 macOS 应用

应用要求 macOS 14 或更新版本；构建需要 Rust/Cargo 和 Swift 工具链，Swift 包声明的工具版本为 5.10。以下命令均在仓库根目录执行：

```sh
scripts/build-app.sh
open dist/Sluice.app
```

脚本会构建 Rust 内核和 SwiftUI 界面，将内核嵌入 `dist/Sluice.app`。可把该应用复制到“应用程序”目录后使用。

构建拖放安装包会一次生成三种架构的 DMG：Apple 芯片版（arm64）、Intel 版（x86_64）和通用版（arm64 + x86_64）：

```sh
scripts/build-dmg.sh
```

产物分别为 `dist/Sluice-<版本>-apple-silicon.dmg`、`dist/Sluice-<版本>-intel.dmg` 和 `dist/Sluice-<版本>-universal.dmg`。通用版可在 Apple 芯片和 Intel Mac 上运行。打开对应 DMG 后将 Sluice 拖入 Applications。

本地构建默认使用临时签名（ad hoc），不自动公证。仓库的 [Release 工作流](release.md)可在配置 Developer ID 和 Apple 凭据后签名、公证并发布通用版 DMG；未配置这些凭据时发布产物仍是临时签名。

### 只使用命令行内核

```sh
cargo build --release
./target/release/sluice check examples/sluice.conf
./target/release/sluice route examples/sluice.conf www.google.com
./target/release/sluice run examples/sluice.conf
```

`examples/sluice.conf` 包含占位节点和远程规则集。检查可能需要联网，示例节点不能直接用于实际代理；请先替换服务器及凭据。前台运行时用 `Ctrl+C` 停止。

## 2. 首次运行

1. 打开应用。首次启动会创建 `~/Library/Application Support/Sluice/sluice.conf`。
2. 在“配置”查看文件；在“设置”可查看当前配置路径，也可在“配置”中“选取…”其他文件。
3. 点击“启动”，确认状态为“运行中”。默认配置没有可用代理节点，`Proxy` 组只有 `DIRECT`，所以此时流量仍为直连。
4. 按下一节添加节点或订阅，然后到“策略”中选择实际节点或订阅组。
5. 将 Sluice.app 复制到“应用程序”目录，在“设置”打开“系统代理”。首次使用需安装或批准辅助程序；完成后由同一辅助程序设置网络服务的 HTTP、HTTPS 和 SOCKS 代理，日常切换无需重复输入管理员密码。
6. 访问目标网站，在“请求”查看匹配规则和实际出站，在“日志”查看错误。

仅启动内核不会让应用自动使用代理；从界面开启系统代理时会按需启动内核。自动启动与手动开关使用同一切换队列，启动期间的新选择会替换待执行模式。反复点击系统代理或增强模式时，界面先显示最后一次选择，后台按顺序完成切换；失败时会恢复实际状态并显示错误。不遵循系统代理的软件需要单独设置代理，或使用增强模式。

如果 macOS 正在更新网络设置，辅助程序会短暂等待并自动重试。若仍提示网络设置正在更新，请稍等片刻再切换。

默认监听地址如下；如果你修改了配置，请使用自己的端口：

| 用途 | 地址 |
| --- | --- |
| HTTP 代理，也用于 HTTPS 的 CONNECT 隧道 | `127.0.0.1:6252` |
| SOCKS5 代理 | `127.0.0.1:6253` |
| 应用控制 API | `127.0.0.1:6170` |

例如，可以先用显式代理测试，排除系统代理设置的影响：

```sh
curl --proxy http://127.0.0.1:6252 https://example.com/
curl --proxy socks5h://127.0.0.1:6253 https://example.com/
```

默认情况下，关闭主窗口后应用仍在菜单栏运行。关闭接管时，应用先恢复系统代理再停止内核；退出应用时也会先恢复系统代理。内核意外退出后，界面会重新读取系统代理状态，此时可在“设置”中关闭残留的系统代理。

### 命令面板

在主窗口按 `⌘K`，或点击侧栏顶部的“搜索与命令”，打开命令面板。输入关键词（空格分隔的每个词都要匹配，中文标题和英文关键词如 `logs`、`reload` 均可）即可：

- 跳转到任一页面；
- 开启或关闭系统代理、重载配置、测试全部节点、更新全部订阅；
- 切换出站模式（内核运行时）；
- 切换到另一套配置；
- 在桌面显示或隐藏出口守护卡片、账号卡片；
- 在可手动选择的策略组里切换节点（内核运行时；不输入关键词时不列出节点，避免淹没其他项）。

用 `↑` `↓` 选择，回车执行，`Esc` 或点击面板外关闭。内核正在重载、重启或接管网络时，会暂时隐藏不能执行的项。

### 桌面卡片

“设置 → 桌面卡片”里有两张卡片，各有自己的开关和大小（中、大），默认都关闭；出口守护页和扩展页的标题行也有同一个“桌面卡片”开关。卡片按 macOS 桌面小组件的网格排布：系统小组件每格 180 点，中卡片占两格（344×164），大卡片占四格（344×344），与系统小组件一样内缩、相邻时间隔 16 点。没有小尺寸：一格放不下服务状态或两个账号的额度。

- **出口守护卡片**：左上是守护状态（与守护页顶部相同：守护中、部分生效、出口异常、未运行），卡片顶部按状态铺一层淡色（守护中绿色、需要注意时橙色或红色，未运行时不着色），右上是累计拦截次数。中尺寸下面是服务小块（图标、名称和状态点，最多 4 个，多出的合成“另有 N 个服务”）和最近一次拦截；大尺寸另有状态说明（服务数、拦截次数、断网保护）、每个服务一行带状态标签，以及最近 3 次拦截。点拦截那一行打开面板窗口并选中那条请求。还没有守护时提供“添加守护”。
- **账号卡片**：ChatGPT 和 Claude 账号管理扩展各占一块。中尺寸左右两栏，各有当前账号一行，以及五小时和周额度：剩余百分比用额度颜色的大号数字显示，下面是额度条；大尺寸每个服务一块面板，两块平分卡片高度，账号行带套餐标签（Claude 未运行时另有“未运行”标签），额度下面写明重置时间。卡片上没有单独的切换按钮：点账号那一行，弹出这个服务的全部已保存账号，每个账号显示套餐和五小时、周额度，正在使用的打勾；点另一个账号即切换，与扩展页一样先确认，再退出并重开桌面端。Claude 没有运行时显示上次打开的账号，点列表里的账号会直接打开它。列表底部的“管理账号…”打开扩展页。两个扩展都未启用时提供“打开扩展”。

卡片放在桌面图标之上、所有应用窗口之下，出现在每个桌面空间里，不会抢走当前应用的焦点；回到桌面（或用触发角显示桌面）即可看到。拖动卡片空白处移动，松开时靠近系统小组件、另一张卡片或屏幕边缘（14 点以内）会自动对齐，按 16 点间距排开，位置会被记住；拔掉显示器后，留在它上面的卡片回到主屏幕右上角；右键可以改大小、打开对应页面或隐藏卡片。鼠标移到卡片上时右上角出现图钉按钮（右键菜单也有“固定在窗口上方”）：点按后卡片固定在所有窗口上方，再点放回桌面层，每张卡片分别记住。卡片随 Sluice 一起显示和退出，外观跟随“外观”设置。出口守护卡片每 5 秒刷新一次守护状态；账号卡片开启时，正在使用的 ChatGPT 和 Claude 账号的额度每 30 秒刷新一次（其他已保存账号仍每三分钟），并每 15 秒检查一次 Claude 当前打开的账号。Mac 休眠或显示器关闭时，额度停止刷新，唤醒后继续。它们不是系统小组件，不会出现在“编辑小组件”里。

### 面板窗口

菜单栏或侧栏的“面板”打开独立的检查窗口，关闭主窗口时它继续实时更新。“最近请求”和“活动连接”的表格列依次是：状态（绿色进行中、灰色已完成、红色已拒绝）与编号、时间、客户端（应用图标和名称）、URL（主机用正文色，协议头、端口和路径用浅色）、规则（类型标签加匹配值）、策略、协议（HTTPS、HTTP、TCP、UDP）、上传、下载和时长，点表头排序。左侧可按应用或按主机筛选。客户端按以下方式命名：应用包内的进程用应用名；不在应用包里的 macOS 服务用常见名称（如“Apple 推送服务”“证书验证”“网页内容（WebKit）”），未收录的系统服务显示为“进程名（系统服务）”；`node`、`python` 等解释器显示为它运行的脚本，如“Gemini CLI（node）”；其余命令行工具显示进程名。

选中一行后，下方的详情面板显示这条请求的全部信息，拖动面板上沿可调整高度，工具栏的“隐藏详情”可以收起它：

- **概要**：标题是目标主机，下面是应用、协议和时间。信息分四组：路由（规则、出站、策略链、远端地址，以及国家或地区与 ASN，远端是 IP 时才有）；HTTP（方法、状态码、耗时和 URL，只有明文 HTTP 或经 MITM 解密的请求才有）；流量（上传、下载、峰值即每秒速率的最高值、活动连接的当前速度、时长）；来源（应用、进程 ID、进程路径、本机地址和开始时间）。状态码 400 及以上显示为红色。
- **时序与备注**：开始时间、总时长，以及规则匹配（含 IP 规则所需的 DNS 解析）、建立连接（含与节点的握手）、等待 HTTP 响应各用了多久；备注按顺序列出命中的规则和交给的策略、每次连接尝试的结果（成功、失败原因、超时）、智能策略组改用其他节点的重试，以及按策略拒绝。活动连接只有流量信息，处理过程在“最近请求”里看。
- **请求头、响应头、请求正文、响应正文**：明文 HTTP 或经 MITM 解密的请求才有，内容与[HTTP 详情](#http-详情curl-与重放)相同。

应用识别：内核记录每条连接所属进程的 PID 和完整可执行文件路径，应用据此找到所在的 `.app`，显示它的图标和名称，应用已经退出也能识别；应用包里的辅助进程（如浏览器的 Helper）归到外层应用名下，命令行工具显示可执行文件名和图标。Sluice 自己发出的请求（订阅、规则集下载等）显示为“Sluice 内部”。来自局域网其他设备的请求没有本机进程，显示为“设备 192.168.1.20”这样的来源地址。只开系统代理时内核以当前用户身份运行，macOS 不让它看到其他用户的进程（多为以 root 运行的系统服务，如推送服务 apsd），这类请求显示为“系统进程”，悬停可看说明；开启增强模式后内核以管理员身份运行，可以识别。仍显示“未识别应用”的，是连接建立前进程已经退出等少数情况，以及 ping（ICMP）。经其他代理软件（如 Surge）转发到 Sluice 的请求，来源是那个代理软件本身。

### 日志

“日志”页每行依次是时间、级别和内容。信息和调试是浅色文字；信息以上的级别用各自的颜色显示在同色浅底标签里：警告为琥珀色，错误为红色，应用（Sluice 自己的操作）为蓝色；警告和错误所在行另有一层很淡的同色底。日志内容本身保持黑色；各行深浅交替，便于横向阅读。顶部可切换“全部”“路由”（每条连接的去向）、“系统”（其余内核消息）和“问题”（警告与错误，条数显示在页面标题旁），搜索也匹配级别名称。选中的行以浅灰底标出。

路由日志按“协议、主机、应用、规则类型和匹配值 → 策略 › 出站”排列，全部为黑白灰文字。

### 请求的操作

“请求”页的最近请求、活动连接，以及“面板”窗口的请求表，共用同一套操作和同一个详情栏。

每一行第一行是主机名（端口以浅色跟在后面）和出站，第二行是协议、命中的规则、上传、下载和时间。选中后右侧详情栏分“路由”“流量”“来源”三组显示，活动连接还会显示实时速率。

在请求上点右键，或用详情栏顶部的按钮：

- **复制**：目标、主机名、匹配的规则、策略链、进程路径，或把全部信息复制成一段文本。
- **筛选**：只看此主机的请求，或只看此应用的请求。
- **新建规则**：用请求的域名（`DOMAIN-SUFFIX`，取主域名）、完整主机名（`DOMAIN`）或应用（能找到应用包时用 `PROCESS-BUNDLE`，连同它的辅助进程一起匹配；否则用 `PROCESS-NAME`）生成一条规则，指向任一策略组、直接连接或拒绝。新规则放在 `[Rule]` 最前面，因此对之后的连接立即生效；如果已有条件相同的规则，只改它的策略而不重复添加。目标是 IP 地址时只提供按应用的规则。内核正在启动或应用配置时这些项不可用。
- **断开连接**：仅活动连接可用。

#### HTTP 详情、cURL 与重放

内核能读到请求内容时（明文 HTTP，或 `[MITM]` 的 `hostname` 命中后解密的 HTTPS），最近请求的详情栏会多出一组“HTTP”：

- 请求方法、完整 URL、响应状态码，以及从发出请求到收到响应头的耗时；请求失败时显示失败原因。
- “请求头”和“响应头”可以展开查看、逐项选择或整体复制。请求头是改写规则生效之后、实际发给服务器的内容。
- **复制为 cURL**：生成等价的 `curl` 命令。`Host`、`Content-Length` 等由客户端自己决定的头不会写入；原请求带 `Accept-Encoding` 时用 `--compressed` 代替；请求正文是完整的文本时写成 `--data-raw`。
- “请求正文”和“响应正文”显示各自开头的 32 KB。文本直接显示，完整的 JSON 会自动缩进；可以整体复制。gzip 和 deflate 压缩的正文会先解压；br、zstd 等内核不解码的压缩格式，以及图片等非文本内容，只显示大小。
- **重放**：通过 Sluice 的 HTTP 监听把这个请求再发一次，结果显示在按钮下方，新请求也会出现在请求列表里。请求正文被完整记录时连同正文一起重放。

限制：

- 正文只记录开头 32 KB，记录时不缓存、不延迟转发。请求正文超过这个大小、或本身经过压缩时，这个请求不能原样重放，导出的 cURL 会注明需要自行补上正文。
- 内核只保留最近 300 个请求的 HTTP 详情，单个头的值超过 4096 字节会被截断；更早的请求会提示详情已不再保留。
- 没有被 MITM 解密的 HTTPS 请求只有主机名，没有这一组。
- 这些头和正文里有 Cookie、令牌和业务数据。读取它们的接口 `GET /v1/connections/<id>/http` 需要控制 API 令牌，其他只读接口不需要。

### 首页 IP 与归属地

首页分别检测 IPv4、IPv6 的出口地址，归属地和运营商信息来自 `ipwho.is`。中文界面将地区名称转为简体；中国大陆、香港、澳门和台湾显示省市，其他地区仅显示有中文名称的州或省，城市国家仅显示国家名称。

繁简转换不会自动统一地区译名。中国以外的州、省优先按“国家代码 + ISO 行政区代码”查询内置简体中文表，不依赖服务商具体用了哪种译法。美国 50 州和哥伦比亚特区全部使用大陆常用译名，例如“马萨诸塞州”“康涅狄格州”“艾奥瓦州”“佐治亚州”。服务商返回英文地区名时，只要代码已收录，也能显示中文。

为控制安装体积，本地仅保留美国、日本和人工核对的热门出口，共 412 个名称，名称纯数据约 10.3 KiB；生成器和测试限制为最多 512 条、24 KiB，不附带翻译模型或第三方 SDK。首尔、曼谷、法兰西岛、新地区（赫尔辛基所在地区）等热门名称仍保留在本地。日本“琦玉县”纠正为“埼玉县”，繁简转换保留“大阪府”中的“阪”。

本地未收录时，已有中文的服务商名称继续转为简体显示；仍为英文的州、省名称会通过 MyMemory HTTPS 接口在线翻译为中文，并附带国家名减少歧义。IP 地址先显示，翻译完成后仅更新归属地。翻译请求内容只包含地名和国家名，不附加检测到的 IP、运营商或策略；连接遵循 macOS 当前网络设置，不另行修改系统代理或启动内核。单次请求最多等待 6 秒，网络失败、无效翻译或服务限额均不影响 IP 显示。MyMemory 的匿名使用限额见[服务说明](https://mymemory.translated.net/doc/usagelimits.php)；检测到额度耗尽后暂停在线请求一小时，其他失败按地名等待十五分钟再试。

成功译名缓存 90 天，存放在 `~/Library/Caches/Sluice/ip-region-translations-v1.json`，最多 128 条且不超过 64 KiB；缓存由应用运行时生成，不进入安装包。英文界面不请求中文翻译，保留服务返回的州、省和城市名称。生成器仍完整检查美国、日本、韩国、加拿大、澳大利亚、新西兰、德国、瑞典、芬兰、挪威在固定 ISO 快照中的代码覆盖；其他地区按热门名称保留并配合在线补充。没有代码或使用旧版内核时保留原有回退逻辑。这是译名处理，不改变第三方 IP 定位本身。完整范围、数据版本、授权与更新方式见[资源说明](../resources/README.md)。

### ChatGPT账号管理

在侧栏“扩展”的左侧页签选择“ChatGPT”，可管理**已有的 ChatGPT 桌面应用**的登录。主程序只包含界面、安装器和通信协议，账号功能在独立的 `SluiceCodexExtension` 进程运行；不需要特权 Helper，也不改变系统代理或 TUN。

1. 在“安装位置”点击“更改…”选择扩展存放目录，再“下载扩展”，或通过“从文件安装…”选择可信、已签名的 `SluiceCodexExtension` 文件。文件选择器支持 `⌘⇧G` 输入完整路径。安装后，更新、安装位置和卸载操作收起在卡片右上角“扩展设置”中。官方扩展需按[独立发布流程](release.md#codex-账号扩展的独立发布)部署后才能下载；下载未发布时会显示错误。
2. 在桌面应用中登录后点击“保存当前账户”。点击“添加账号…”会正常退出桌面，保存当前最新凭据，再重开官方登录页。先保存工作并结束独立 Codex CLI 任务，然后在桌面端选择 ChatGPT 授权或 API Key 登录，Sluice 自动保存登录结果，无需填写备注。桌面无法重开时会尝试恢复原登录；等待登录时可取消，超过五分钟可在完成后点击“保存当前账户”，原账号可从已保存卡片切回。此流程需要更新后的账号扩展。
3. 默认每三分钟刷新已保存订阅账号的用量，也可手动“刷新用量”。在卡片底部的“更多”菜单修改备注或移除账号。300 分钟显示“五小时额度”，10080 分钟显示“周额度”，其他周期按实际时长显示。每项额度显示剩余百分比与重置时间，查询失败时保留旧数据并提示错误。剩余百分比表示该周期内的余量。查询只使用访问令牌，授权过期后重新登录。卡片展示备注、邮箱和套餐，内部标识仅用于校验账号身份。
4. 保存工作、结束独立 Codex CLI 任务，点击目标账号“切换”，确认“退出并切换”。Sluice 请求正常退出 ChatGPT，等待桌面及其后台组件退出后保存当前文件中的最新凭据，再原子替换目标登录并重新打开桌面。ChatGPT 运行中也可发起切换，当前账号显示绿色“本地登录”。若 ChatGPT 拒绝退出、退出超时或仍有独立 CLI，会停止操作。写入前可取消；写入与重开阶段等待完成。失败或取消后会尝试恢复已退出的桌面；账号已切换但打开失败时，提示手动打开 ChatGPT。重开后检查实际登录账号。

两种账号卡片都提供默认折叠的“额度重置卡”。展开后显示类型、数量和到期时间，单张也显示数量。数据来自官方用量响应，缺少详情时显示未提供。服务明确返回无到期限制时才这样标记。参见 [Codex 重置说明](https://help.openai.com/en/articles/20001498-how-resets-work-in-codex) 和 [Claude 重置说明](https://support.claude.com/en/articles/17007452-what-is-a-limit-reset)。

“刷新状态”重新检查本地登录，并更新所有已保存订阅账号的五小时额度、周额度和重置卡。新版扩展优先查询当前账号，每批最多并行两个账号，完成后分批更新卡片。旧版扩展仍可逐个查询。卡片上的“刷新用量”更新单个账号。两种操作都在原按钮位置显示进度和结果，部分账号失败时保留其缓存，悬停按钮可查看结果。

自动刷新随 Sluice 运行，离开扩展页或关闭主窗口仍会继续，退出应用、停用或卸载扩展后停止；Mac 休眠或显示器关闭期间暂停，唤醒后继续。打开桌面账号卡片时，正在使用的账号每 30 秒刷新一次。手动刷新也会延后下一次自动查询，避免短时间重复请求；操作正在进行时顺延。API 按量计费账号不自动查询订阅额度。

账号卡片每行两张，套餐以醒目的蓝色标识显示在账号名称右侧，五小时额度与周额度在卡片内纵向排列。按钮直接显示操作名称，“打开 ChatGPT”打开对应桌面应用，当前账号用绿色“本地登录”标记。更新时间显示月日与时分；五小时额度显示“X 小时 X 分钟后重置”，周额度显示“X 天 X 小时 X 分钟后重置”，每分钟更新，不足一分钟按一分钟显示。重置时间已到时显示“等待额度重置”，等待下次刷新确认；悬停可看完整重置日期。剩余额度低于 20% 时线条为稍深的正红色，20%–50%（含边界）为应用的标准蓝色，高于 50% 与“已刷新”状态同为绿色，额度条略微调淡，使大面积填充与绿色文字的视觉浓度更接近。低额度红色随额度减少略微加深。

当前支持默认 `~/.codex` 目录中的 ChatGPT 和 API Key 文件凭据。配置明确设置 `keyring`、`auto` 或 `ephemeral` 时会拒绝捕获与切换；需要自行在 `~/.codex/config.toml` 顶层设置 `cli_auth_credentials_store = "file"`，通过 ChatGPT 桌面端重新登录后使用。API Key 卡片显示“API 按量计费，无五小时或周额度”，不查询订阅额度；密钥仅保存在钥匙串和桌面原有凭据文件，不显示密钥内容。其他 `CODEX_HOME` 和仅通过环境变量提供的密钥不在本功能范围内；切换会检查配置指定的登录方式和工作区，不会重写配置、系统或组织要求。桌面端与 CLI 可能共用凭据，切换会影响随后启动的客户端。

切换只替换 `auth.json`，不读取或写入 `sessions/`、历史记录、会话数据库、项目目录或应用设置。**保留本地文件不等于已经验证跨账号无缝续聊**：云端历史、工作区权限、客户端内存状态及原会话续接由桌面应用决定。此版本不导出或向另一个账号自动发送对话内容。

账号凭据存于钥匙串服务 `top.sluice.codex.accounts`；备注、账号标识与用量缓存存于 `~/Library/Application Support/Sluice/ExtensionData/codex-desktop/`。扩展程序默认位于同级 `Extensions/codex-desktop/`；自定义位置会在所选文件夹内创建 `codex-desktop` 子目录，选择已有同名目录时直接使用该目录。目标目录须为空，避免覆盖其他文件。已安装时更改位置会校验并迁移程序、保存新位置，再清理旧程序；“恢复默认”按相同步骤迁回默认目录，账号数据和钥匙串保持原位。安装和迁移均验证 SHA-256、文件大小与代码签名；官方下载还限定 HTTPS 来源，正式签名主程序要求相同开发者 Team ID。临时签名构建只验证签名完整性，手动安装前需确认文件来源。独立进程隔离崩溃，不代表额外的文件系统沙箱，因此当前仅提供官方扩展。

“停用”后不运行账号进程，也不后台刷新。“卸载”默认删除扩展程序、保留账号；可勾选“同时清除账号与凭据”。卸载和迁移仅清理该扩展管理的程序与安装记录，保留目录中的其他文件。两种卸载方式都保留 ChatGPT 登录和对话。未安装或停用时不会自动捕获个人账号。

### Claude账号管理

先安装 Claude 账号扩展。点击“下载扩展”在线安装，或在“从文件安装…”选择签名的 `SluiceClaudeExtension`。安装前可以更改“安装位置”；安装后这些入口收起在“扩展设置”里，操作方式与 ChatGPT 一致。

安装新版 Sluice 不会自动替换已独立安装的扩展，显示的版本号相同也不代表构建相同。测试 DMG 更新后，请从其中的“扩展”文件夹重新安装 `SluiceClaudeExtension`；保留原有账号、登录和对话。主程序会校验 Claude 扩展是否支持当前登录检查、API 账号和重置卡功能，不兼容时直接提示更新扩展。

扩展默认安装在 `~/Library/Application Support/Sluice/Extensions/claude-desktop/`，自定义位置会创建 `claude-desktop` 子目录。“更改…”会迁移已安装程序，“恢复默认”迁回默认目录。“卸载”删除扩展程序，账号卡片、登录和对话留在原处。停用或未安装时不会运行查询进程。

在“扩展”页左侧选择“Claude”。原有桌面登录对应的卡片直接显示真实邮箱，套餐显示在右侧。要加另一个账号，先保存工作，再点击“添加账号…”，Sluice 会重开 Claude 并进入新档案的官方登录界面。按 [Claude 官方登录流程](https://support.claude.com/en/articles/13189465-log-in-to-your-claude-account) 登录后，Sluice 自动读取邮箱、套餐和额度。备注可在“更多 → 修改备注…”填写或清空。

等待登录时可以点击“取消等待”。超过五分钟会提示稍后刷新状态，已经创建的账号入口会保留。登录完成后也可用“刷新状态”补取资料。

账号区与 ChatGPT 共用工具栏、双列卡片及额度颜色规则，字体、间距和额度行对齐。卡片以邮箱为标题，自定义备注显示在下方。刷新时读取官方套餐，旧版缓存也会自动补齐邮箱和套餐。切换前请保存工作，Sluice 会请求 Claude 正常退出并重开目标账号。已确认的桌面档案显示绿色“本地登录”。“保存当前账户”可将正在使用的默认档案加回列表，“刷新状态”先在本机检查 Claude 进程和登录。客户端关闭或未登录时，按钮显示“已检查”，全程不发联网请求。桌面端已打开并登录时，也会刷新其他仍有有效桌面登录的已保存账号。“打开 Claude”会激活已运行的 Claude，或重新打开上次使用的卡片。

Claude 默认每三分钟刷新当前已启动且已登录的桌面订阅账号，并定期在本地检查桌面进程、实际使用的档案和登录凭据。仅启动登录窗口不算已登录；关闭 Claude 后，即使缓存凭据还在，也会停止联网刷新并禁用卡片上的“刷新用量”。其他已保存账号保留缓存，不后台查询。未登录、登录状态未知或已被服务判定过期时，“刷新用量”不可用；打开目标账号并完成登录后恢复。每次手动或自动查询前再次确认客户端正在使用这个档案及其登录凭据，本地状态检查不查询额度。点击卡片的“刷新用量”，Sluice 用该桌面登录直接查询五小时和全模型周额度，并同步重置卡资料。后台检查不弹钥匙串授权；首次需要授权时，在 Claude 已启动的情况下点击“刷新状态”，再允许 macOS 钥匙串访问。客户端退出时会取消正在进行的查询。查询按桌面端最近使用的组织选择额度，登录已过期时请在 Claude 桌面端重新登录。

无需安装、登录或关联独立的 Claude Code。旧版卡片的 Claude Code 关联会自动改为读取对应桌面档案，不再用独立 CLI 的账号替代桌面账号。Claude 桌面端既可通过 Google 或邮箱登录订阅账号，也可在“Use your Claude API account”中选择 Claude Console 或“Use an API key instead”，参见 [Claude API 桌面登录说明](https://claude.com/docs/third-party/claude-desktop/claude-api#which-devices-offer-the-claude-api-account-sign-in)。是否显示入口由 Claude 的版本和设备策略决定。

API 登录也通过官方桌面端完成。Sluice 从该档案已选中的 API 配置识别登录类型，卡片显示“API”和“API 按量计费，无五小时或周额度”，不调用订阅额度接口或模型接口。Console 登录有邮箱时显示邮箱，单独 API Key 没有邮箱资料时显示“API Key”，不伪造邮箱或套餐。已过期的 Console 登录提示在桌面端重新登录，Sluice 不自行续期；本地 API Key 配置识别不代表已验证密钥的服务器有效性或余额。

新增卡片的数据目录在 `~/Library/Application Support/Sluice/ClaudeDesktop/`，登录和会话由 Claude 写入各自目录。Claude 的 API 模式可能使用同名加 `-3p` 的相邻目录，切换与当前账号检测同时识别这两个目录；API 密钥和 Console 凭据保留在 Claude 原有存储里，Sluice 只缓存登录类型等非敏感资料。“更多”可以改备注或移除卡片，移除只影响列表。这个切换方式依赖桌面版的目录参数，若 Claude 更新后不再使用目标目录，Sluice 会提示切换未确认。各账号的云端对话归属由 Claude 决定。

### 出口守护

侧栏“代理”下的“出口守护”页为 ChatGPT、Claude 等服务指定**必须使用的出口 IP**。受守护的流量只经过出口已核实的节点；出口不符、在轮换或无法检测时一律拦截，不会以本机真实 IP 连到对方。拦截逻辑在内核里，不是可卸载的扩展。

1. 点“添加守护”，在预设里选一个服务：常用的 ChatGPT、Claude、Gemini、Grok、Cursor、Telegram、邮件与 Safari 网页内容直接列出，GitHub Copilot、Windsurf、Perplexity、Poe、Midjourney、Mistral、TikTok、Netflix、Disney+、Spotify、X、Discord 收在“更多服务”里，这些服务会按访问来源的 IP 判断、限制或封禁账号，或在“应用”里点“选择应用…”，也可以“自定义…”。选择应用的窗口会一直停留到你选完：上方可以按名称或应用标识搜索，下面先列正在运行的应用、再列已安装的应用（带图标），已经守护的应用标为已选；回车选中第一个匹配项，“其他位置的应用…”可以从任意文件夹选。编辑守护时的“添加应用…”用同一个窗口，可以一次勾选多个应用。选中的应用属于某个预设时，直接从该预设开始，带上它的域名和检测地址。预设尽量列全服务自己的域名（如 ChatGPT 包括 chatgpt.com、chat.com、openai.com、oaistatic.com、oaiusercontent.com、sora.com 等）和桌面应用，应用按它实际报告的包标识符登记（已对照安装的应用核实）：

   - **ChatGPT**：ChatGPT（`com.openai.chat`，新版报告为 `com.openai.codex`）、ChatGPT Atlas，以及 Codex CLI 应用（`com.openai.codex.cli`）和放在 `~/.codex` 里的 Codex 电脑操作组件（`com.openai.sky.CUAService`）。
   - **Claude**：Claude 桌面端和 Claude Code 自带的 `claude.app`（`com.anthropic.claude-code`）；Claude Code 上报遥测用的 Datadog 地址是伴随地址。
   - **Gemini**：Gemini 桌面应用（`com.google.GeminiMacOS`），以及 Gemini CLI 用 Google 账号登录时调用的 `cloudcode-pa.googleapis.com`。
   - **Telegram**：Telegram Desktop（`com.tdesktop.Telegram`）和 App Store 版（`ru.keepcoder.Telegram`）。Telegram 直接按 IP 连接服务器，只能靠应用识别守护。

   按应用识别时，应用包内的辅助进程一并受守护，与目标是域名还是 IP 无关。用 `node`、`python` 等解释器运行的命令行工具，按它运行的脚本识别：npm 全局安装的包写作 `npm:包名`（预设已包含 `npm:@google/gemini-cli`、`npm:@anthropic-ai/claude-code`、`npm:@openai/codex`），其他脚本写作 `script:文件名`；内核从进程的启动参数读出脚本，所以 Gemini CLI 等工具发出的任何请求都按应用守护。以下情况仍认不出应用，要靠域名和伴随地址守护：没有 `.app` 包、也不是由解释器运行的命令行程序，以及浏览器访问。服务使用的、与其他网站共用的第三方地址（如 Google 的登录与统计地址 `oauth2.googleapis.com`、`play.googleapis.com`，网页里的通用统计和验证服务）不作为普通域名，而是作为伴随地址守护（见下文）。另外，Telegram 等不读取系统代理设置的应用，只有开启增强模式后才经过 Sluice，所以守护这类应用要开启增强模式。

   **所有请求都经过 Sluice，并识别出域名**：开启严格模式和增强模式（含断网保护）后，本机用户进程的 TCP 和 UDP 只能经 Sluice 的隧道发出，直接绑定网卡、绕过路由的应用也会被拦下，只有本地网络和系统守护进程例外；使用系统扩展时由系统的 `includeAllNetworks` 做同样的事。域名按以下顺序识别：经系统 DNS 解析的连接，由 fake IP 映射回域名；应用自带的加密 DNS 在严格模式下被拦截，应用只能改用系统 DNS；直接连接 IP 的请求，Sluice 读取 TLS 和 QUIC 握手中的服务器名（SNI），以及明文 HTTP 的 `Host` 头，并据此判断守护，不会因为目标是 IP 就漏掉。仍然没有域名的连接（应用写死 IP、没有 SNI），按发起的应用守护；Telegram 这类直接连 IP 的服务，预设还带有它公布的地址段（`ips=`），任何程序连接这些地址都受守护。只开系统代理时，不读取系统代理设置的应用不经过 Sluice，所以要做到所有请求都经过，必须开启增强模式。域名按后缀匹配、对所有应用生效：Safari、Chrome 等浏览器打开这些网站，与服务自己的应用一样受守护；增强模式下浏览器自己用 DoH 解析时，内核从 TLS 和 QUIC 握手里读出域名，同样识别。各预设的域名另有一份在线清单（`https://sluice.top/guard/presets.json`，源文件在仓库的 `website/guard/presets.json`），清单还可以补充应用的包标识符、伴随地址和厂商的包标识符前缀，也可以宣布某些域名或应用已废弃。这份清单保存在 Sluice 服务器的数据库里，所有设备共享同一份。应用每 10 分钟向服务器确认一次（清单没有变化时服务器只回复“未修改”，几乎不产生流量），切换网络后、以及自己提交的发现被服务器采纳后立即重新读取；服务器不可用时改读网站上的静态清单，并保留本机缓存。每次读到清单：新出现的加入；清单明确标为废弃的，或者上一份清单有、这一份已不再列出的，从预设中剔除（内置的域名不会因为没被列出而剔除）。由预设建立的守护在每次启动和清单变化时自动对齐：补上新的应用、域名和伴随地址，移除废弃项（守护至少保留一个应用或域名），并在通知条提示“出口守护已更新”及增删数量。编辑守护时也会列出尚未加入的推荐应用和域名，可一键加入。

此外，应用每 6 小时（以及启动后不久）全面检查一次有没有漏掉的应用：查看正在运行的应用、最近发起连接的程序，以及“应用程序”文件夹、应用支持文件夹和 `~/.codex`、`~/.claude`、`~/.local` 等工具安装目录里的应用包。凡是包标识符属于某个已守护服务的厂商（例如以 `com.openai.`、`com.anthropic.` 开头，或是 `com.google.GeminiMacOS`），而守护里还没有的，立即加入，并在通知条提示“出口守护发现未守护的应用，已加入”。

**共享守护发现**（守护页“保护选项”中的开关，默认开启）：本机发现的厂商应用，以及受守护的应用访问的、清单里没有的地址，提交给服务器。厂商应用由服务器立即加入共享清单；新地址在 30 天内有 3 台设备报告后，作为伴随地址加入。所有设备随即读到更新，一台设备遇到的遗漏很快在所有设备上补上。提交的内容只有应用的包标识符和这些地址，附带一个随机生成、与账号无关的安装编号；每项每天最多提交一次。关闭开关后只接收清单，不再提交。管理员可以在服务器上加入或废弃条目，废弃的条目会从所有设备的守护中移除，之后的报告也不会再把它加回来。

**伴随地址**：服务的网页和工具还会用到一些与其他网站共用的地址，例如网页里的统计和人机验证服务、Google 的登录地址、Claude Code 的 Datadog 遥测。这些地址不按普通域名守护，否则所有应用访问它们都会受影响。它们只对“刚刚用过这个服务”的程序生效：某个程序（包括浏览器和用 `node` 运行的命令行工具）在 10 分钟内访问过守护的域名，它此后访问这些伴随地址时同样受守护，其他程序不受影响。所以在浏览器里打开 chatgpt.com 时，页面加载的统计和验证请求也会经过守护的出口。以命令行方式安装、没有 `.app` 包的 Claude Code 无法按应用识别，只能靠域名守护：它访问的 `api.anthropic.com` 和上述遥测地址都在 Claude 预设里。
2. **允许的出口 IP**：逐条添加 IP 或网段，可以有多个，列表较长时可滚动。内核运行时，“获取出口 IP…”打开一个停留式窗口：可以按名称搜索、按策略组分组勾选节点（组标题上可一键全选），上方的“本守护的出口节点”“规则当前使用的节点”可以一键选中对应节点；点“检测所选 N 个节点”后，每个节点一行，逐个显示实测到的出口 IP、标出“新”或“已在列表”，失败的写明原因；新出口默认勾选，看过结果后点“加入 N 个出口”才写入列表。
3. **流量走向**：
   - **按规则分流**（只守护，默认）：流量照常按你的规则和出站模式走，看门狗只检查规则选中的节点：出口相符就放行，不符就拦截，从不改道、不换节点；规则或直连模式把它分到直连时也会拦截。不需要另选什么：后台按规则检测服务当前会用的节点，以及最近用过的节点。
   - **接管路由**：不看规则和出站模式，只用你选的出口承载它的流量。“出口”列表的第一项是“自定义节点组”：用“添加节点…”打开可搜索的节点窗口，加入单个节点或整个策略组，调整先后，再选组内怎么选（故障转移、自动测试、手动选择）；保存时 Sluice 把它们写成一个策略组并使用它，组名默认是「服务名-出口」（如「ChatGPT-出口」），可以在“组名”里改成自己的名字（改名时重命名原来的组，不会多出一个）；之后在这里修改会同步更新这个组。列表其余各项是配置里已有的策略组，显示类型、节点数和当前选中的节点，选中即使用它，组的自动测试、故障转移照常工作。无论哪种，守护只放行出口相符的节点：组当前选中的节点出口不符时，按组内顺序换用下一个相符的节点，都不相符就拦截；组里的 DIRECT 不会被使用（含直连的组会标出）。
4. **保护对象**：**应用**按包标识符匹配，全部连接都受守护，包括 `.app` 里的辅助进程；同一应用的多个版本（例如 ChatGPT 的 `com.openai.chat` 与 `com.openai.codex`）里，本机已安装的显示为一行，未安装的收在“也匹配未安装的版本”里，装上后同样受守护。**域名**含全部子域名，浏览器访问这些域名同样受守护。“邮件与 Safari 网页内容”始终是它自己的一张卡片：其他服务的编辑页只显示它是否已守护，没有时可以“一并添加”，用这个服务的出口和流量走向建好那张卡片，之后在它自己的卡片里修改，两张卡片不会互相改动对方的出口。同一个请求同时符合几个守护时，按域名匹配的守护优先（例如 Safari 打开 chatgpt.com 由 ChatGPT 守护），其余按卡片先后。
5. “高级”里可以改**检测地址**（默认使用服务自己的接入点，如 `https://chatgpt.com/cdn-cgi/trace`，没有时用 ipify）、限定**应用端口**（如 `80, 443`，只限应用，不限域名），以及“允许 UDP”。UDP 默认拦截，应用会改用 TCP；只在节点的 UDP 出口与 TCP 相同时才打开。

页面顶部是守护状态（守护中、部分生效、出口异常、未运行）、服务数、累计拦截次数和断网保护状态、默认隐藏的本机 IP，以及“立即检测”（重新检测每个受守护服务实际会用到的节点：按规则分流时是策略里的节点，固定出口节点时是列出的那些节点，并重新获取本机 IP）；下面是四个保护选项开关。Wi-Fi、有线网络或网关变化后，网络稳定约 5 秒，应用自动对所有守护重新检测一次，页面和桌面卡片不会停留在旧网络的结果上。每张卡片列出允许的出口（超过 4 个时可展开），以及当前出口落在其中的节点；出口不符的节点不逐个列出。最近一分钟内有请求被拒绝时，卡片右上角显示“正在拦截”。“最近拦截”滚动显示最新被拒绝的请求：发起请求的应用（图标和名称）、目标主机、经过的节点和它的出口 IP（没有出口可显示时写明原因，如“UDP 已拦截”“规则直连”）和时间；同一应用、同一主机、同一原因的重复请求合并为一行并显示次数。点一行查看详情：时间、应用、进程名和 PID、可执行文件路径、目标、协议、节点、出口 IP 和拦截原因，可以“在面板中显示”（打开面板窗口，在最近请求里选中这一条并展开它的详情；记录已经滚出列表时改为按主机搜索）或“复制详情”。

**已建立的连接也会重新检查**：节点切换（手动或自动测速切换）、出站模式或全局出口改变、配置重载（包括新增或修改守护）时，受守护的连接都会被断开，应用随即按当前路径重新连接并重新检查。像 Codex、ChatGPT 这样一直开着的对话连接，切换到出口不符的节点后，下一句就会被拦截，不会沿用旧连接继续对话；守护生效前已经建立的直连连接也会在配置重载时断开。只拨动保护选项开关、或改动与路由无关的设置时，守护规则、规则、策略组、节点和选中的节点都没变，已有连接不会被断开，开关立即生效；守护判定一直在内核里进行，切换过程中没有放行的空档。

四个保护选项都默认开启：**严格模式**；在它之下的**断网保护**和**拦截应用自带的加密 DNS**（严格模式关闭时一并不生效）；以及独立的 **DNS 本地回答**。

**判断方式**：内核知道每条连接实际交给了哪个节点。对每个节点，内核经该节点向检测地址连发三次请求，每次都是新连接：三次结果必须相同、在允许范围内，而且不是本机公网地址（启动和网络切换时经直连测得），才记为“出口相符”。结果有效期默认 60 秒；过半时在后台复检，过期后新连接先等复检完成，最多 12 秒，不先放行。节点连接失败、切换节点、重载配置或网络变化都会提前复检；一个节点不再相符时，经它的受守护连接立即断开。

| 状态 | 含义 | 处理 |
| --- | --- | --- |
| 出口相符 | 三次一致、在范围内、不是本机地址 | 放行 |
| 出口不在允许范围内 | 节点出口不是指定的 IP | 拦截；接管路由时，组里有其他已核实的节点会改用它 |
| 出口在轮换 | 三次结果不同 | 拦截 |
| 出口是本机地址 | 节点实际从本机直接出去 | 拦截，并在事件中紧急提醒 |
| 检测失败 / 尚未检测 | 检测没完成 | 拦截，同时立即检测 |

**目标是不让对方公司拿到真实 IP**，所以除了它自己的域名，与它相关的流量也要走指定出口：

- **DNS**（“DNS 本地回答”）：增强模式下，受守护域名的所有 DNS 查询都由 Sluice 在本地回答，A 记录给假 IP，其他类型（AAAA、HTTPS/SVCB）给空结果，不发给任何上游。上游 DNS 不知道你在访问它，浏览器也拿不到 ECH 密钥，握手里的域名始终可见。
- **应用自带的加密 DNS**（“拦截应用自带的加密 DNS”）：严格模式下拒绝应用和浏览器直连公共 DoH 服务（如 `dns.google`、`cloudflare-dns.com`、`1.1.1.1`）以及 853 端口的 DoT/DoQ，它们会改用系统 DNS，也就是 Sluice。Sluice 自己的加密 DNS 不受影响。
- **按地址连接的节点**：WireGuard 和 MASQUE 节点需要先把域名解析成地址。受守护的域名改为经同一个节点用 DoH 解析，本机 DNS 看不到这次查询。
- **邮件**：苹果“邮件”和 Safari 的网页内容都由系统的 WebKit 网络进程（`com.apple.WebKit.Networking`）加载，邮件里的跟踪像素、远程图片和链接也一样。“邮件与 Safari 网页内容”守护这个进程以及 Outlook、Thunderbird 发往 80 和 443 端口的连接，收发信不受影响。代价是 Safari 的全部网页浏览也走这个出口，出口异常时一并拦截。建议同时打开“邮件 › 设置 › 隐私 › 保护邮件活动”。
- **对方网页里的第三方服务、邮件跳转链接的发送商**：这些域名不属于对方，无法预先列全。最彻底的做法是用一个专用浏览器访问对方，把这个浏览器整个加入守护。也可以在请求页右键请求，选“交给出口守护 › 服务名”，把**此主机**或**此应用**加入守护。

无论哪种守护方式，受守护的流量都不会直连：只守护时规则把它分到直连会被拦截，接管路由时不看规则和出站模式。没有允许 IPv6 出口时，受守护的 IPv6 地址连接被拦截；ICMP 一律拦截。增强模式下，应用自己用 DoH 解析出地址再连接时，内核从 TLS 和 QUIC 握手里读出域名，同样按守护处理。被拦截的请求在请求页显示为拒绝，规则一栏为 `GUARD`，“时序与备注”写明原因；卡片上显示每个节点的出口和拦截次数。

**严格模式**（默认开启）负责 Sluice 不运行时的情况：

- 严格模式需要增强模式。只开系统代理时，不遵循代理设置的应用不经过 Sluice，页面会提示并提供“开启增强模式”。
- 打开“断网保护”时，Helper 后端开启增强模式前，辅助程序先装上**断网保护**（pf 规则）：用户进程的 TCP 和 UDP 只能经 Sluice 的隧道地址（假 IP 段）发出，或发往本机、局域网等本地网络，其他一律立即拒绝。内核以 root 运行，系统服务也不受影响。内核崩溃、被结束或重启时保护保持，重启电脑后辅助程序启动时重新装上。用户主动停止 Sluice 或关闭增强模式时解除。断网保护会拒绝其他代理软件（如 Surge、ClashX、Stash）自己直接发出的流量，同时运行会让它们不断重试、占满系统网络缓冲区，因此检测到其他代理软件在运行、或系统代理由其他程序占用时不开启，在保护选项和通知栏里写出那些软件自己的名称（如“与 Surge、ClashX 冲突”）。识别范围：常见代理软件的应用标识（Surge、ClashX/Meta、Clash Verge、FlClash、Mihomo Party、Stash、Shadowrocket、Quantumult X、Loon、V2RayU、ShadowsocksX-NG、NekoRay、Hiddify、sing-box、Proxyman、Charles、Cloudflare WARP 等），名称里带 Clash、V2Ray、sing-box 等字样的应用，以及 `scutil --nc list` 中正处于连接状态的其他 VPN 或隧道；退出那个程序后重新开启增强模式即可。出口守护本身只在受守护的连接上多一次判断，每个节点约每 30 秒复检一次，每次 3 个请求，不会给系统网络带来明显负担。
- Network Extension 后端改用系统自带的 `includeAllNetworks`：隧道配置存在期间，流量不会绕过隧道。
- 断网保护开启时退出 Sluice，会询问“保留并退出”或“解除并退出”。选择保留后，在再次打开 Sluice 之前本机应用都无法联网；页面上的“解除”按钮可以随时解除。

配置写在 `[Egress Guard]` 节，由 Sluice 管理，保存时整节重写：

```ini
[Egress Guard]
strict = true
kill-switch = true
block-encrypted-dns = true
local-dns = true
recheck = 60
chatgpt = apps="com.openai.chat,com.openai.codex", domains="chatgpt.com,openai.com", expect-ip="203.0.113.7/32", probe=https://chatgpt.com/cdn-cgi/trace
claude = domains="claude.ai,anthropic.com", mode=route, policy=US-Static, expect-ip="198.51.100.0/28"
```

`mode=route` 为固定出口节点，需要 `nodes="策略组或节点,…"`（按顺序使用；旧写法 `policy=` 视为只有这一个策略组），省略即只守护，此时 `policy=` 可选，只用于提前检测该组当前的节点；`kill-switch`、`block-encrypted-dns` 只在 `strict = true` 时生效；`recheck` 为结果有效期（10–3600 秒），`udp=allow` 允许 UDP，`ports="80,443"` 把应用匹配限定在这些目的端口（需要 `apps=`）。`companions="host1,host2"` 是伴随地址（需要 `domains=`）：只对 10 分钟内访问过本守护域名的同一个程序生效。`ips="91.108.4.0/22,…"` 是服务自己的地址段（不能宽于 /8），任何程序连接这些地址都受守护；只有地址段也可以组成一个守护。控制 API 的 `GET /v1/guard` 返回状态（含每个守护最近 40 条拦截），`POST /v1/guard/check` 立即检测，`POST /v1/guard/exits?policy=` 实测一个策略组全部节点（或单个节点）的出口，事件流在节点结果变化时发送 `guard`。

**边界**：两次检测之间，节点服务商若悄悄换出口，新连接最迟在有效期内被发现。出口轮换的节点只能拦截，无法使用。只有 IP、没有域名的连接，要靠应用匹配才能识别；无法识别进程时（例如 Sluice 未以 root 运行时的其他用户进程），只按域名判断。断网保护按用户进程判断，以 root 或系统账户运行的程序不在其范围内。

### 可从零开始的最小配置

下面与应用首次生成配置的主要内容一致，不包含远程资源，可保存为 `sluice.conf` 后检查和运行。它只用于验证本地代理服务，出站为直连：

```ini
[General]
http-listen = 127.0.0.1:6252
socks5-listen = 127.0.0.1:6253
api-listen = 127.0.0.1:6170
loglevel = info

[Proxy]

[Proxy Group]
Proxy = select, DIRECT

[Rule]
DOMAIN-SUFFIX,local,DIRECT
FINAL,Proxy
```

macOS 应用通过 `127.0.0.1` 上的 API 管理内核，应保留示例中的 `api-listen`。单独使用命令行时可以省略它。上述监听端口来自应用初始配置和示例文件；内核不会自动补上被省略的 HTTP 或 SOCKS5 监听项。

### 编辑配置时的约定

配置使用 UTF-8 文本，节名按 `[General]`、`[Proxy]`、`[Proxy Group]`、`[Host]`、`[Rule]`、`[MITM]`、`[URL Rewrite]`、`[Header Rewrite]`、`[Body Rewrite]`、`[Map Local]` 的大小写书写。以 `#`、`;` 或 `//` 开头的整行可以作为注释；示例中的说明应另起一行，不要放在参数末尾。节点和组的名称、规则引用应保持一致，避免重名或循环引用。

后续代码块除明确标为完整配置外，均为片段。编辑已有配置时，将内容合并到同名节；规则插在 `FINAL` 之前，不要直接把整段追加到文件末尾。节点、策略组和规则参数用逗号分隔，给值加引号不能转义其中的逗号；重写行使用空白分隔，语法见第 7 节。不要直接粘贴其他客户端的完整配置后就认为全部功能已生效：未知节、未知 General 选项及未支持的节点/组参数会明确报错。

## 3. 添加节点

### 在应用中导入

打开“节点”→“添加节点”，粘贴**一个**分享链接或**一行**代理定义，再点击“添加”。当前可识别 `ss://`、`ssr://`、`vmess://`、`vless://`、`trojan://`、`anytls://`、`hysteria2://`（也接受 `hy2://`）、`tuic://`、`wireguard://`（也接受 `wg://`）、`snell://`、`ssh://`，以及 `socks5://`、`socks5-tls://`、`http://`、`https://` 代理地址；订阅里的分享链接同样按这些格式解析。具体参数仍需在内核支持范围内；Shadowsocks 支持内置混淆和部分 SIP003 插件，不能保证任意插件均可用。

- `wireguard://私钥@服务器:端口?publickey=…&address=10.0.0.2/32,fd00::2/128`：v2rayN、Hiddify 等客户端的写法。地址可以不带前缀长度（按单个地址处理），`reserved` 写成 `1,2,3` 或三字节的 base64 均可，`presharedkey`、`mtu`、`keepalive` 可选；`allowedips` 只接受全隧道 `0.0.0.0/0,::/0`。
- `ssh://用户名:密码@服务器:端口?hk=…`：`hk` 可以是 `SHA256:` 开头的主机指纹，也可以是 OpenSSH 格式的主机公钥（自动换算成指纹）。链接里不能带私钥；使用私钥登录时，在配置中写 `private-key=<文件路径>`。
- `snell://PSK@服务器:端口?version=4&obfs=http&obfs-host=…`：`version`、`obfs`、`obfs-host`、`reuse`、`udp-port` 与配置行中的同名参数相同。

链接里出现无法使用的参数时会报错并说明是哪一个，不会悄悄忽略。MASQUE 和 TrustTunnel 没有通用的分享链接格式，请写成配置行，或从 Clash YAML 导入。

应用会转换并检查输入，保存到 `[Proxy]`，并尝试加入 `FINAL` 指向的 `select` 组。默认配置中的这个组就是 `Proxy`。如果你把 `FINAL` 改成了节点、`DIRECT` 或其他类型的组，需要自行在配置中安排引用。新增节点不会自动取代当前选择；到“策略”中选择它。

命令行也可以转换分享链接；将 `实际分享链接` 替换为提供方给出的内容：

```sh
./target/release/sluice convert '实际分享链接'
```

输出是一行可放进 `[Proxy]` 的定义，不会自动修改配置文件。

### AnyTLS

支持 AnyTLS v2（anytls-go、sing-box、mihomo），使用 TLS、流复用与填充；空闲会话最多保留 4 个，30 秒后关闭。UDP 使用 sing-box UoT v2，每个目标地址独立建立流。

Clash 的 `padding-scheme`（包含字面量 `\n` 的订阅也可识别）和 sing-box 的 `padding_scheme` 字符串列表会转为经验证的初始填充方案，随后仍接受服务端更新。原生配置可使用 `padding-scheme=base64:<UTF-8 方案的 Base64>`。`client-fingerprint=chrome` 是 rustls 的 Chrome 风格密码套件/密钥组排序，并非完整 uTLS 指纹；其他指纹不能静默替代。

```ini
[Proxy]
AnyTLS = anytls, proxy.example.com, 443, password=change-me, sni=proxy.example.com, udp=true
```

可选 `skip-cert-verify=true`、`alpn=h2|http/1.1`；默认校验证书、不发送 ALPN，并启用 UDP。`udp=false` 禁用 UDP。`tfo` 会保留配置值，但当前仍使用普通 TCP 连接。YAML 的 `type: anytls` 也可导入，`client-fingerprint` 仅接受 `none` 与上述 `chrome` 风格选项。分享链接示例：`anytls://password@proxy.example.com:443?sni=proxy.example.com&insecure=1#Name`，其中 `insecure=1` 表示跳过证书验证，密码和名称可使用百分号编码。

### 手动编辑配置

以下节点定义来自 `examples/sluice.conf`。将片段合并到配置中的同名节，替换服务器、端口、密码或 UUID；不要保留重复的节点或组定义。

```ini
[Proxy]
HK-SS = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=change-me
JP-Trojan = trojan, jp.example.com, 443, password=change-me, sni=jp.example.com
SG-VMess = vmess, sg.example.com, 443, username=b831381d-6324-4d53-ad4f-8cda48b30811, encrypt-method=auto, tls=true, sni=sg.example.com
KR-Hy2 = hysteria2, kr.example.com, 443, password=change-me, sni=kr.example.com
CDN-VMess = vmess, cdn.example.com, 443, username=b831381d-6324-4d53-ad4f-8cda48b30811, tls=true, ws=true, ws-path=/ray, ws-headers=Host:cdn.example.com
US-VLESS = vless, us.example.com, 443, uuid=b831381d-6324-4d53-ad4f-8cda48b30811, tls=true, sni=us.example.com

[Proxy Group]
Proxy = select, Auto, HK-SS, JP-Trojan, US-VLESS, DIRECT
Auto = url-test, HK-SS, JP-Trojan, US-VLESS, url=http://www.gstatic.com/generate_204, interval=300, tolerance=50
Backup = fallback, HK-SS, JP-Trojan, interval=120
Spread = load-balance, HK-SS, JP-Trojan
```

节点存在于 `[Proxy]` 并不意味着会被使用：它必须被规则直接引用，或加入规则所用的策略组。上例中的 `SG-VMess`、`KR-Hy2`、`CDN-VMess` 仅展示语法；要使用它们，请将名称加入 `Proxy` 等组。

| 组类型 | 行为 |
| --- | --- |
| `select` | 在“策略”或菜单栏手动选择选项；新启动时默认第一项 |
| `url-test` | 按健康检查延迟选择；`tolerance` 为切换所需的延迟改善值，单位毫秒 |
| `fallback` | 按配置顺序选择第一个健康选项 |
| `load-balance` | 默认每个新连接在健康选项中随机选择；`persistent=true` 按目标主机稳定选择 |
| `smart` | 综合真实 TCP 首响应、UDP 首回复、探测历史与失败惩罚，按目标站点选择并保持相近质量下的稳定出口 |
| `subnet` | 根据当前出站网络的 SSID、BSSID、网关、网络类型或本机地址范围，按条件声明顺序选择出口 |

`load-balance` 的 `persistent=true` 使用目标主机与节点名的稳定哈希，节点顺序变化不会重新分配目标；失败节点会从候选池排除，全部失败时重新尝试完整池。

组可以嵌套；`smart` 成员必须是实际代理节点，不能是内置策略、普通策略组或链路组，错误成员会明确报错。被当前路由方案引用的测速自动组按 `interval` 秒探测，默认 600 秒，最小 10 秒；`select` 只沿当前选项继续查找，切换到新的自动组后会及时探测。规则模式从所有规则入口查找，全局模式从选定的全局出口查找，直接连接模式不安排内核后台组探测。默认测试地址为 `https://www.gstatic.com/generate_204`。探测地址支持 `http://` 和 `https://`；HTTPS 会正常校验证书。可在“策略”点“测试”或“测试全部”，主动测试不受引用关系限制；这里测的是经节点访问测试地址的 HTTP HEAD 响应耗时，包含连接、代理握手（HTTPS 还包括目标 TLS 握手），不是 ICMP Ping 或带宽。只有 HTTP 2xx 响应计为成功，重定向及错误响应显示失败。节点详情可查看实际出站、测试地址和 HTTP 状态。AnyTLS 等协议可能复用已建立的会话，后续测速不保证重新完成代理 TLS 握手；节点名称也不能证明实际出口国家。

macOS 应用会另外自动补齐当前配置的节点延迟，优先测试当前出口，去除同一节点的重复别名，每次最多并发 4 个。成功结果保留 5 分钟，失败结果 1 分钟后可以重试；打开菜单或后台刷新时补测过期项。此功能在未开启代理时也可运行，不会启动接管服务。菜单显示嵌套组当前选中节点的延迟，测速期间保持菜单和选项位置。关闭系统代理后保留节点、策略组和测速结果，图标按实际接管状态置灰（可在菜单栏显示设置中关闭置灰）。

自动组不会保证所有连接成功。`url-test`、`fallback` 全部探测失败时保留原选择；`load-balance` 把未测试的选项视为可用，全部失败时仍会从原有选项中尝试。可在“策略”和日志中确认当前选项及探测结果。

### 智能策略与网络环境

```ini
[Proxy Group]
Adaptive = smart, HK-SS, JP-Trojan, url=https://www.gstatic.com/generate_204, interval=300, policy-priority="^HK-SS$:0.9;JP:1.2"
Network = subnet, default=Adaptive, SSID:Home-*=DIRECT, ROUTER:192.168.8.1=Adaptive, TYPE:WIRED=DIRECT, IP-CIDR:10.20.0.0/16=DIRECT
Proxy = select, Network, Adaptive, DIRECT
```

把已有的 `Proxy` 组改为上面的成员，或让规则引用 `Network`/`Adaptive`。节点名称必须对应本配置或订阅中的真实节点。`smart` 也支持 `use=订阅名` 和过滤；`policy-priority` 是分号分隔的“正则:正数倍率”，第一条匹配生效，小于 1 更优先、大于 1 降低优先级；订阅节点按其原始名称匹配。

Sluice 的智能策略使用时间加权的首响应延迟均值，加上逐渐衰减的失败惩罚；同等质量时保留当前偏好，避免反复切换。每个目标站点的成功/失败记忆保留一小时，最多 4096 条。真实 TCP 连接的打开失败、EOF 或读写错误会影响评分；主动取消未收到响应的连接不会算失败。首次成功响应和 HTTP HEAD 探测都可恢复质量。常规 HTTP/SOCKS/TUN 转发入口的 TCP 新连接打开失败时最多尝试 3 个候选，每次打开最多等待 10 秒；已经发送的应用数据不会重放。MITM 上游连接池会贡献连接质量，池内请求与按具体节点打开的内部下载不在原请求上重试，质量变化影响后续选择。TCP 首响应没有固定的 3 秒超时，上传和长轮询可以继续等待。

UDP 每个目标的首回复耗时参与评分，已发送报文超过 3 秒没有回复时施加启发式惩罚，以影响后续关联的选择；这也可能是服务本身不回复，不会断开现有通道或重放报文。底层协议返回解析后的 IP、且关联内同时有多个域名等待回复时，无法可靠关联的响应不会归给某个域名。当前模型不采集系统 TCP 重传比例，也不复现其他产品的私有智能模型；后台探测仍使用可配置的 `interval`，菜单显示的是通用质量偏好，特定站点实际选择可不同。

`subnet` 要求 `default=策略`，可以仅写默认出口。支持 `SSID:名称`、`BSSID:地址`（均可含 `*`/`?`）、`ROUTER:网关IP`、`TYPE:WIFI` / `TYPE:WIRED` / `TYPE:CELLULAR`；`IP-CIDR:网段` 是 Sluice 扩展，匹配当前出站接口的本机地址，不匹配请求目标地址。SSID 区分大小写，BSSID 和网络类型忽略大小写；条件按声明顺序首个匹配生效，没有命中时用默认出口。旧的 `ssid` 类型及裸 SSID 条件可继续读取；不支持运营商 `MCCMNC` 和弃用的 `cellular=` 参数。按网络切换 DNS 见[按网络切换 DNS](#按网络切换-dns)。

macOS 从系统主网络服务读取当前网络；主服务是 VPN 或其他代理的 Network Extension（包括 Sluice 自己的 Network Extension 模式）这类隧道接口时，改用服务顺序中第一个有地址的物理服务，所以 SSID、网关和网络类型条件仍描述真实网络，增强模式的 TUN 路由也不会被当作新的家庭/办公网络；启动后异步采样，之后每 2 秒重新采样（系统命令耗时会延长周期），切换网络后新连接采用新的出口，已建立连接保持原通道。SSID/BSSID 如果因系统位置隐私被隐藏，会视为未知，继续匹配网关/类型/IP 或默认出口，不会把隐藏占位文本当作网络名称。网络条件可在“配置 → 策略组”编辑；`subnet` 不使用普通成员、订阅来源或测速参数。规则所引用的 `subnet` 只沿当前环境选中的分支安排后台测速。

语法参考 [Surge Smart Group](https://manual.nssurge.com/policy-groups/smart.html) 与 [Subnet Group](https://manual.nssurge.com/policy-groups/subnet.html)，实际支持范围与差异以上述说明为准。

### 协议与链式能力

VMess 的 `encrypt-method` 支持 `auto`、`aes-128-gcm`、`chacha20-poly1305`、`none` 和 `zero`；`none` 保留分块框架，`zero` 使用原始正文流，两者均保留 VMess 请求/响应头验证。VLESS 与 VMess 的 UDP 使用 XUDP，数据报可以跨流式分块。所有原生和 YAML 节点均保留显式 `udp=false`，并在 UDP 链路中执行；该开关不影响 TCP。WireGuard/MASQUE 支持 IPv4 分片；IPv6 UDP 在 IP 栈外完成源分片及有界重组，保留数据报边界。重组最多同时保留 32 个数据报，30 秒失效，丢弃重叠分片。WireGuard 与 MASQUE 的链式会话仅按内核已解析的相同前缀复用，不能复用其他出口的连接。切换 WireGuard 前缀时停止旧隧道，避免同一密钥的两条会话反复改变服务端端点。

建立一条出站连接（包含 TCP 连接和各协议的握手）最长等待 30 秒；`smart` 策略组的候选节点为 10 秒。节点接受了 TCP 连接却不再回应时，请求会在这个时限后失败并写入日志，而不是一直挂起。节点选择（`POST /v1/policies/<组>?select=`）不会等待正在进行的订阅下载或配置重载：选择立即生效，下载完成后换入的新路由会保留它。

所有出站均在 Rust 进程内实现，不依赖外置代理内核。以下是 Sluice 的配置语法，不代表兼容其他客户端的所有同名参数。

| 协议 | TCP | UDP | 后续跳需要的通道 | 当前限制 |
| --- | --- | --- | --- | --- |
| SOCKS5 / SOCKS5-TLS | 支持 | UDP ASSOCIATE | TCP 控制连接及 UDP 数据通道 | 服务端须开放 UDP relay |
| HTTP(S) / HTTP2 CONNECT | 支持 | 无 | TCP | 标准 CONNECT 没有 UDP 功能 |
| SSH | direct-tcpip | 无 | TCP | 校验 SHA256 主机指纹或 known_hosts，不自动接受未知主机 |
| Shadowsocks | 支持 | 支持 | 分别使用 TCP / UDP | AEAD（SIP004）、Shadowsocks 2022（含多用户身份头）和旧式流加密；插件范围见下 |
| ShadowsocksR | 支持 | 支持（不经过混淆） | 分别使用 TCP / UDP | 协议 origin、auth_aes128_md5/sha1、auth_chain_a/b；混淆 plain、http_simple、http_post、tls1.2_ticket_auth |
| Shadowsocks + ShadowTLS v3 | 支持 | 直连服务端 UDP 端口 | TCP | 只支持 v3；TCP 外层为真实 TLS 1.3 握手，UDP 不经过 ShadowTLS |
| Trojan / VLESS / VMess / AnyTLS | 支持 | 使用各自流式 UDP 协议 | TCP | 保留各协议已有的目标地址、UDP 开关限制 |
| Hysteria2 | 支持 | 支持 | UDP | 支持入口及后续跳端口跳跃；前缀须提供 UDP 通道 |
| TUIC v5 | 支持 | 原生 datagram 或 QUIC stream | UDP | ALPN h3，UUID + TLS exporter 认证；可选 Cubic、NewReno、BBR 拥塞控制 |
| WireGuard | 支持 | 支持 | UDP | BoringTun + 进程内 IP 栈；支持 ICMP Echo；显式指定每个 IP 家族的本地地址 |
| Snell | v1–v5 | v3/v4 UDP；v5 QUIC 代理 | TCP；v5 QUIC 另需 UDP | 支持 http/tls obfs、v2/v4/v5 TCP 复用；v5 使用原生 QUIC 首包封装 |
| TrustTunnel | 支持 | `_udp2` | HTTP/2 用 TCP；HTTP/3 用 UDP | 支持 HTTP/2、HTTP/3 和官方 `_icmp` Echo 通道 |
| MASQUE | CONNECT-IP 内的 TCP | CONNECT-IP 内的 UDP | HTTP/2 用 TCP；HTTP/3 用 UDP | RFC 9484、Capsule/QUIC DATAGRAM；支持动态地址、客户端 mTLS 和隧道 ICMP |

`relay` 最多 16 跳，按顺序建立嵌套通道。TCP 协议可承载后续 TCP 握手，支持 UDP 的通道可承载后续 QUIC/WireGuard。SOCKS5 的 UDP 后续跳需要同时建立 TCP 控制路径和 UDP 路径。任何必需通道不可用都会报错，不会绕过链路直连目标。例如 `HTTP → TUIC` 缺少 UDP 通道，会失败；`Shadowsocks → TUIC → SSH` 可以建立所需通道。

```ini
[Proxy]
H2 = http2,h2.example,443,username=user,password=secret
SSH = ssh,ssh.example,22,username=user,private-key=keys/id_ed25519,host-key=SHA256:REPLACE
TUIC = tuic,tuic.example,443,uuid=11111111-1111-1111-1111-111111111111,password=secret
WG = wireguard,wg.example,51820,private-key=BASE64_32_BYTES,public-key=BASE64_32_BYTES,local-address=10.7.0.2/32|fd00:7::2/128
Snell = snell,snell.example,443,psk=secret,version=4,obfs=http,obfs-host=www.bing.com
Trust = trust-tunnel,trust.example,443,username=user,password=secret
Masque = masque,masque.example,443,path=/connect-ip,local-address=10.8.0.2/32,username=user,password=secret

[Proxy Group]
Chain = relay,TUIC,SSH
Pool = load-balance,H2,SSH,persistent=true
```

WireGuard 可选 `preshared-key`、`reserved=0|0|0`、`keepalive=25`、`mtu=1420`。TUIC 可设 `udp-relay-mode=native|quic`。SSH 私钥和 known-hosts 的相对路径按配置目录解析。TLS 默认校验证书，`skip-cert-verify=true` 仅用于明确接受的测试环境。YAML 和原生配置可导入新增节点，TUIC 分享链接也可导入；并非支持每种协议的所有分享格式。

TUIC 使用 `congestion-controller=cubic|new_reno|bbr`（默认 `cubic`），也接受 `congestion-control` 别名。Snell 的 `reuse=true` 启用有界 TCP 连接池，支持 v2/v4/v5；v2 固定复用。v5 可用 `udp-port` 指定 QUIC 代理端口。链路内不会复用绕过前缀的直连会话。

TrustTunnel 和 MASQUE 默认使用 HTTP/2，设置 `http-version=h3` 切换到 QUIC/HTTP/3；链路前缀也必须支持 UDP。MASQUE 的 `local-address=auto` 或省略该项时采用服务端分配的地址；显式地址仍须获服务端分配。mTLS 使用 PEM 格式的 `client-cert`、`client-key`，可用 `ca-cert` 增加代理服务端的可信 CA，路径相对配置文件解析。例如：

```ini
[Proxy]
Trust = trust-tunnel,trust.example,443,username=user,password=secret,http-version=h3
Masque = masque,masque.example,443,path=/connect-ip,http-version=h3,local-address=auto,client-cert=keys/client.pem,client-key=keys/client.key,ca-cert=keys/ca.pem
```

上述 mTLS、动态地址和 QUIC 数据报经过本地真实客户端/服务端测试；尚未使用真实 Cloudflare 账户、设备证书验证其特定服务端，不应把通用 mTLS 支持当作该服务已完成互通。

Tailscale 的注册、控制面、节点发现与 DERP 仍未实现；普通 WireGuard 配置不能代替 Tailscale 登录。

#### Shadowsocks 加密方式

```ini
[Proxy]
New = ss, ss.example, 443, encrypt-method=2022-blake3-aes-128-gcm, password=BASE64_KEY
Multi = ss, ss.example, 443, encrypt-method=2022-blake3-aes-256-gcm, password=IDENTITY_KEY:USER_KEY
Old = ss, ss.example, 8388, encrypt-method=aes-256-cfb, password=pw
```

- AEAD：`aes-128-gcm`、`aes-256-gcm`、`chacha20-ietf-poly1305`。
- Shadowsocks 2022：`2022-blake3-aes-128-gcm`、`2022-blake3-aes-256-gcm`、`2022-blake3-chacha20-poly1305`。密码是 base64 编码的密钥本身，长度必须与加密方式一致（AES-128 为 16 字节，其余 32 字节），可用 `openssl rand -base64 32` 生成。多用户服务器写成 `身份密钥:用户密钥`（仅 AES 两种）。服务器会拒绝时间偏差超过 30 秒的请求，系统时间不准时连接会失败。
- 旧式流加密：`aes-128/192/256-cfb`、`aes-128/192/256-ctr`、`chacha20`、`chacha20-ietf`、`rc4-md5`。它们没有完整性保护，仅为兼容旧服务器提供。
- 订阅链接、Clash YAML 和代理行三种写法都支持以上加密方式；SIP002 链接中的 2022 密钥可以是 URL 编码的原文或 base64 userinfo。

#### ShadowTLS

ShadowTLS v3 作为 Shadowsocks 的外层，写在 `ss` 代理行上：

```ini
[Proxy]
HK = ss, hk.example, 443, encrypt-method=aes-128-gcm, password=ss-pass, shadow-tls-password=stls-pass, shadow-tls-sni=www.apple.com, shadow-tls-version=3
```

- `shadow-tls-sni` 是服务端配置的握手服务器域名，必须与服务端一致；`shadow-tls-version` 可省略，只接受 `3`。不能与 `obfs` 或其他插件同时使用。
- 订阅中的 SIP002 链接 `plugin=shadow-tls;host=...;password=...;version=3` 和 Clash YAML 的 `plugin: shadow-tls`（`plugin-opts` 含 `host`、`password`、`version`）都会导入为同样的节点。
- 握手服务器的证书不按 CA 校验，改由 ShadowTLS 服务端用密码给每条握手记录打 HMAC 标签来证明身份；密码错误、服务端不是 v3 或连接被劫持时会拒绝连接，并在日志中说明。
- 只有 TCP 经过 ShadowTLS。Shadowsocks 的 UDP 仍按原端口直连服务端，服务端未开放 UDP 时 UDP 不可用。
- 与 sing-box 的 ShadowTLS v3 服务端（严格模式）互通测试在 CI 的 interop 套件中，需手动触发。

#### ShadowsocksR

```ini
[Proxy]
JP = ssr, jp.example, 8388, encrypt-method=aes-256-cfb, password=pw, protocol=auth_chain_a, protocol-param=12:key, obfs=tls1.2_ticket_auth, obfs-param=cdn.example
```

- 加密：`none`、`aes-128/192/256-cfb`、`aes-128/192/256-ctr`、`chacha20`、`chacha20-ietf`、`rc4-md5`。协议：`origin`、`auth_aes128_md5`、`auth_aes128_sha1`、`auth_chain_a`、`auth_chain_b`。混淆：`plain`、`http_simple`、`http_post`、`tls1.2_ticket_auth`；名称带 `_compatible` 后缀时按不带后缀处理。
- `protocol-param` 写 `用户ID:密钥` 时按多用户方式认证，留空时使用节点密码。`obfs-param` 是混淆用的主机名，多个主机用 `|` 分隔（订阅里的逗号会自动转换），每次连接随机选一个；`http_simple` / `http_post` 的参数可带 `#` 加自定义请求头。
- 订阅中的 `ssr://` 链接和 Clash YAML 的 `type: ssr` 都可导入。
- UDP 按 SSR 的方式逐包加密，不经过混淆层。不支持 `auth_chain_c` 及更新的协议、`auth_sha1_v4`、`random_head` 混淆和 salsa20 等其他加密。
- SSR 的流加密没有完整性保护，仅为兼容旧订阅提供，新部署应使用 Shadowsocks AEAD 等协议。
- 与原版 Python 服务端（shadowsocksr akkariiin/dev）的互通测试在 CI 的 interop 套件中，需手动触发。

其他参数如 REALITY、gRPC、XHTTP、Vision 和 Hysteria2 端口跳跃，在当前解析器和对应协议实现中已有支持。高级组合应按服务端参数核对 [config.rs](../src/config.rs) 和[互通脚本](../scripts/ci/interop.sh)；**本文未验证你的服务端组合是否兼容**，不要仅凭协议名称套用其他客户端的参数。

## 4. 添加和更新订阅

内核正在运行时，导入配置和校验订阅可通过当前 HTTP 代理入口下载；内核内的订阅和规则集更新遵循当前运行配置的路由规则。内核停止时使用直连及已有缓存。如果订阅地址在当前网络无法直连，可先启动已有可用配置，再导入或更新。下载连接中断会最多尝试三次，直连重试会切换解析出的服务器地址；HTTP 拒绝访问和证书错误不会自动重试。

订阅页的“编辑”可修改名称、地址、过滤和更新间隔；“更多”→“修改名称”也可单独重命名。名称修改会同步更新策略组的订阅来源、指定节点、导入组和规则引用，并保留可用的手动选择。导入 Surge / Clash 完整配置时，新订阅默认与填写的配置名称一致；原生 Sluice 配置保留已有订阅名称。

在“节点”→“添加订阅”填写 HTTP/HTTPS 或 `file://` 订阅地址，可选填写名称及名称过滤正则，例如 `香港|HK`。保存前应用会获取订阅内容并检查配置。新订阅保存在 `[Subscription]`，作为独立的节点来源，并自动加入 `FINAL` 所指 `select` 组的订阅来源；不会切换已有的手动选择。

在“配置”→“策略组”添加或编辑策略组：

- 在“订阅来源”勾选一个或多个订阅，动态导入它们的全部节点。自动测速组会逐个比较合并后的节点。
- 在“添加成员”→“某订阅的节点”中挑选单个节点，可以混选不同订阅的节点。
- “节点名称过滤”只筛选动态导入的节点，支持正则表达式；显式添加的单个节点不受它影响。

例如，下面的策略组同时使用两个订阅。URL 是占位地址，使用前请替换：

```ini
[Subscription]
Airport-A = policy-path="https://a.example/sub", update-interval=86400
Airport-B = policy-path="https://b.example/sub", update-interval=86400

[Proxy Group]
Proxy = select, DIRECT, Auto, use=Airport-A|Airport-B
Auto = url-test, use=Airport-A|Airport-B, node-filter="香港|HK|日本|JP", url=http://www.gstatic.com/generate_204, interval=300
Pinned = select, @Airport-A/HK, @Airport-B/JP

[Rule]
FINAL,Proxy
```

`use=` 用 `|` 分隔订阅名称，按列出的来源顺序合并、去重；固定成员排在动态节点之前。`@订阅名称/节点名称` 是来源限定引用，与其他订阅的同名节点相互独立。空格及配置分隔字符会被百分号编码，界面会显示可读名称；用 `sluice nodes <config.conf>` 可以列出准确引用，不包含节点凭据。普通节点在订阅内改名后视为新节点；同一个独立订阅内部出现重名会报错，避免引用指向错误节点。

更新后，仍存在的引用会保留手动选择；消失的指定节点会被跳过，改用组内剩余成员。没有可用成员的组回退 `REJECT`，不会自动直连。删除订阅会移除各组的来源与指定节点引用；直接引用该订阅节点的规则仍需手动调整，保存时会检查。

旧的 `Group = select, policy-path=…` 写法继续兼容：它仍是一个策略组，也可作为 `use=Group` 的节点来源；在新组中选择其来源限定节点可避免依赖旧的全局重名编号。仅把两个旧订阅组作为嵌套成员时，自动测试仍比较它们各自当前选中的节点。

### 停止代理服务时查看与测速

节点等页面的工具栏在空间充足时显示图标和按钮文字，窗口变窄时自动只显示图标，变宽后恢复文字。鼠标移到按钮上立即显示名称，停留约 0.65 秒后显示操作说明；移出或点击后提示消失。日志、请求、DNS 缓存和独立面板中的同类按钮遵循相同规则。

“节点”页会独立读取订阅，显示节点协议、服务器及所属来源；无需启动代理服务。在列表右键、详情页或“测试全部”可测速。停止状态下使用短时探测进程，不绑定 HTTP/SOCKS/API 端口、不创建 TUN，也不修改系统代理或系统 DNS。节点批量测速及每个策略组内部最多同时测试 4 个成员，结果在节点页与策略页共享，切换配置时清空。测速请求失败或流中断时仅在节点结果与日志中显示原因，不弹出全局错误窗口；已完成的结果保留，切换配置时旧策略组测速任务失效。默认超时为 10 秒；超时详情会说明正在连接节点、建立 HTTPS 或等待目标响应。

命令行同样支持：

```sh
./target/release/sluice catalog /path/to/profile.conf
./target/release/sluice probe /path/to/profile.conf '@Airport-A/HK'
```

`probe` 可再传一个 HTTP/HTTPS 地址作为本次测试目标；不指定时复用相关策略组的测试 URL。`sluice probe-group <config.conf> <group>` 测试整个组，使用相同的探测实现。`catalog` 同时返回节点和策略组，不执行自动组的后台探测。离线查看会优先复用有效缓存；尚未缓存的网络订阅仍需要联网获取。

### 订阅与策略组

订阅只导入节点和流量、到期信息，不导入订阅自带的策略组和规则。策略组在「策略」页自行编写，成员可以来自不同订阅。旧配置中显式写了 `import-groups=true` 的订阅仍会导入其策略组。订阅按 `update-interval` 自动更新；节点有增减时，「订阅」页会显示变动，并发送系统通知。

旧配置兼容：显式导入时支持 `select`、`url-test`、`fallback`、`load-balance`、`smart`，以及原生/Surge 配置中的 `subnet`（保留条件顺序与出口引用），保留成员顺序、嵌套引用及受支持的测速参数。导入后组名形如 `@Airport-A/group/Main`，界面显示“Airport-A / Main · 策略组”，与其他订阅的同名组隔离。在“配置”→“策略组”→“添加成员”中可引用这些组；“策略”页停止状态下也能查看组结构，启动后可切换选择。停止状态下可点击节点、组的“测试”或“测试全部”执行独立测速。

```ini
[Subscription]
Airport-A = policy-path="https://a.example/full-config", import-groups=true

[Proxy Group]
Proxy = select, @Airport-A/group/Main, DIRECT
```

此处 `Main` 必须是上游配置实际存在的组。外部 `proxy-providers`、组内再引用远程订阅，以及不受支持的组类型会明确报错；可关闭组导入，仅使用该订阅内支持的节点。节点过滤后不再存在的成员会跳过，空组使用 `REJECT`。

订阅导入支持：

- 分享链接列表，明文或整体 Base64 编码。
- Surge 风格的代理行，或完整的 Surge 托管配置；支持导入 `[Proxy]` 和 `[Proxy Group]`。
- 含 `outbounds` 或 WireGuard `endpoints` 的 sing-box JSON，可导入受支持的出站节点。完整配置也可导入兼容的策略组、分流、DNS 和目标域名/IP 二进制规则集。
- 含 `proxies:` 的 YAML，可同时导入 `proxy-groups:` 中的策略组；不会将其中的规则、DNS 或监听设置覆盖到当前配置。

手写配置也支持旧式订阅组。以下片段继续兼容，将 `policy-path` 替换为实际地址：

```ini
[Proxy Group]
Proxy = select, Airport, DIRECT
Airport = url-test, policy-path=https://example.com/your-subscription, policy-regex-filter=香港|HK, update-interval=86400
```

这是示例 URL，不能直接获取真实节点。`policy-regex-filter` 可省略，表示保留全部节点；`policy-path` 也可写本地文件路径，相对路径以配置文件所在目录为基准。应用的“添加订阅”表单接受 HTTP/HTTPS 和 `file://` 地址；相对路径请在“配置”中编辑。

默认请求 User-Agent 为 `clash.meta mihomo/1.18.10 Sluice/<版本>`。如服务商要求，可在“添加订阅”的可选 User-Agent 栏填写，或在订阅组添加 `user-agent="自定义值"`。下载支持最多 5 次重定向、chunked、gzip/deflate；HTTP 错误会显示状态码及响应正文摘要。

控制 API `GET /v1/subscriptions` 返回各订阅的组名、地址、流量用量（字节）、总量、到期时间、服务端建议更新间隔（小时）、最后成功下载时间、下载错误及过滤后节点数。时间使用 Unix 秒，未提供的信息为 `null`；用量元数据随磁盘缓存保存。服务端建议间隔仅展示，实际更新仍使用配置中的 `update-interval`。

`update-interval` 单位为秒，默认 86400，最小 60。内核运行期间会按订阅更新间隔触发重新载入。相同来源及 User-Agent 的组共享导入节点，也可以使用不同过滤条件。不支持或格式有误的订阅条目会被跳过并记录原因；过滤后若组没有任何可用选项，内核会放入 `REJECT`，不会自动直连。保存成功只表示配置可加载；仍需到“策略”确认实际导入了哪些节点。

“节点”页显示配置中的独立节点和订阅入口；订阅展开后的节点在“策略”页查看和选择。要修改订阅地址、过滤条件，或删除节点和订阅，在“配置”中编辑相应定义，并同步删除组和规则中对它们的引用，再检查和保存。

远程订阅、规则集和域名库统一使用配置文件所属用户的 `~/Library/Caches/Sluice`。普通模式、Helper 增强模式、Network Extension 和配置检查读取同一份缓存，不再随进程的 `$HOME` 或 root 身份切换目录。已有用户缓存直接沿用；旧 root 私有缓存仅作只读后备，读取到有效内容后迁入用户缓存，保留原更新时间。root 写入的缓存归配置所属用户所有，内容权限为 `0600`，切回普通模式仍可读取；旧 root 所有权也会在有效缓存校验后修复。

启动内核时优先读取已有缓存，即使缓存已过期，也不会先等待远程下载超时。控制 API 与监听服务就绪后，后台按当前路由更新过期订阅、规则和域名库；完成后热加载并保留手动选择。下载期间仍可切换节点和配置；已切换到新配置时，旧后台任务不会覆盖它。更新失败保留缓存并记录错误，随后按 5、15、30、60、120 秒的间隔最多重试五次；之后继续遵循正常更新周期。手动重载、编辑文件或切换配置会取消旧任务的后续重试。没有缓存或缓存损坏的远程资源会尝试首次下载，但整个启动阶段的下载共用 15 秒预算（包括重定向和重试）；预算耗尽后先启动监听和控制 API，再按当前路由在后台下载与热加载，避免超过应用的接管等待时间。资源就绪前，缺失的远程规则不会生效，空节点组拒绝流量；可在日志和订阅状态中查看下载错误。独立订阅下载失败时，日志会记录脱敏后的失败原因，API 尚未就绪时也能据此排查，不会只有“0 个节点”。此策略同时用于普通模式和 Network Extension，手动更新和 `check` 的行为保持原有语义。

下载不会先删除或截断旧缓存。新内容、订阅节点引用和完整路由配置校验通过后，才以原子替换提交缓存；任一阶段失败、任务取消或后台任务已被新配置取代，都不提交候选缓存。远程空白、仅注释、只有套餐通知或无效响应不会覆盖旧节点；明确返回 `proxies: []` 或空 `[Proxy]` 的有效空订阅仍按主动清空处理。本地订阅文件由用户明确清空时保留原有语义。

配置切换优先读取目标配置已有的订阅与规则缓存（包括过期缓存），完成切换后再在后台更新；需要重启时，预检查也优先使用缓存，避免先等待下载。命令行 `sluice check --cached <config.conf>` 保留严格校验并复用缓存；普通 `check` 的联网校验语义保持不变。

“重新载入配置”最多等待 120 秒以完成远程下载。重载或后台刷新时，如果订阅下载失败且没有可用缓存，会保留当前运行配置、节点和 DNS，而不把下载失败当成空订阅；订阅明确返回有效空列表时仍可移除节点。

“重新载入配置”会重新构建配置，但缓存未过期时不保证重新下载订阅；“节点”页的“刷新列表”只更新显示。下载失败且有旧缓存时会回退到旧缓存，因此看到旧节点不一定是重新载入失败。请结合日志判断。

## 5. 规则与出站模式

### 自上而下匹配

`[Rule]` 按顺序匹配，第一条命中即停止。策略可以写节点名、组名，或内置的 `DIRECT`（直连）、`REJECT`（拒绝）。最后一条必须是 `FINAL,策略名`，名称必须与定义一致。

下面基于 `examples/sluice.conf`，省略需要外部资源的规则，适用于已定义 `Proxy` 组的配置：

```ini
[Rule]
DOMAIN-KEYWORD,adservice,REJECT
DOMAIN-SUFFIX,google.com,Proxy
DOMAIN-SUFFIX,github.com,Proxy
DOMAIN,localhost,DIRECT
IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
FINAL,Proxy
```

`DOMAIN` 精确匹配域名，`DOMAIN-SUFFIX` 匹配本域及其子域名，`DOMAIN-KEYWORD` 匹配域名中的字符串。`no-resolve` 表示不为这条 IP 规则主动解析目标域名；它仍可匹配原本就是 IP 的目标。

内核还支持以下规则，详见 [rule.rs](../src/rule.rs)：

| 类型 | 条件及限制 |
| --- | --- |
| `IP-CIDR6` | IPv6 地址段 |
| `GEOSITE` | 域名分类，例如 `GEOSITE,category-ads-all,REJECT`；原生读取 `geosite.dat`，支持 `google@cn` 属性筛选及 `!category` 取反 |
| `GEOIP` / `IP-ASN` | 国家或 ASN；分别需要 `[General]` 的 `geoip-db` / `asn-db` 指向有效 MaxMind 数据库，否则相应规则不会命中 |
| `PROCESS-NAME` | 客户端进程名；TUN 模式识别其他用户的进程需要 root |
| `PROCESS-BUNDLE` | 客户端所属应用的标识（如 `com.tencent.meeting`，不区分大小写），应用包内的辅助进程也匹配；在规则编辑里可以用“选择应用…”挑选，规则列表显示应用图标和名称 |
| `DST-PORT` / `IN-PORT` | 目标端口 / 本地代理入口端口；入口端口条件不适用于 TUN |
| `SRC-IP` | 客户端源 IP 或网段 |
| `PROTOCOL` / `NETWORK` | `TCP`、`UDP`、`HTTP`、`HTTPS`、`QUIC`；具体分类取决于入口提供的连接信息 |
| `URL-REGEX` | 明文 HTTP 请求及 MITM 解密后的 HTTPS 请求可匹配完整 URL（含路径和查询）；未解密的 HTTP CONNECT 仅提供 `https://host/`，不能匹配隧道内 HTTPS 的路径 |
| `AND` / `OR` / `NOT` | 组合条件；子规则不用填写策略 |

组合语法示例，插入 `FINAL` 之前：

```ini
AND,((DOMAIN,a.com),(DST-PORT,443)),Proxy
```

### 在应用里添加和编辑规则

“配置”页切到“规则”，点“添加”或双击一条规则，打开规则窗口：

- **左侧选类型**：全部类型按“域名与网址”“IP 与地区”“端口与协议”“来源与应用”“规则集”“组合条件”“兜底”分组，每项写中文名和规则关键字，可按名称搜索。
- **右侧说明与填写**：选中类型后先说明它匹配什么、什么时候用、要注意什么（如 `DOMAIN-SUFFIX` 与 `DOMAIN` 的区别、`URL-REGEX` 只对明文 HTTP 或 MITM 解密的请求生效、`GEOIP` 不包括局域网地址）。“匹配内容”按类型给出输入方式：域名、网段、端口等直接填写，下方的“示例”可一键填入；“协议”用分段选择；“应用”用“选择应用…”挑选；“组合条件”逐行添加子条件（“不满足”只能有一个）。内容边填边检查，写错时在下方说明原因，改对之前不能保存。
- **不解析域名**：IP 类条件（IPv4/IPv6 网段、国家或地区、自治系统号、规则集）提供“不解析域名（no-resolve）”开关，并说明开与不开的区别。
- **命中后使用**：按“内置”（直连、拒绝）、“策略组”“节点”分组选择，下方说明这个选择的效果。
- **位置**：新规则默认放在兜底规则 `FINAL` 之前；选“最前面”则放在第一条，优先于所有已有规则。
- **将写入配置**：显示保存后写进配置的那一行。配置里原有、表单没有对应项的附加参数在“其他选项”里原样保留。

策略组窗口的“类型”下方同样说明所选类型的选择方式和适用场景。

### 外部规则集

`GEOSITE,category-ads-all,REJECT` 可直接放在 `[Rule]` 中、`FINAL` 之前；导入配置会保留原规则和策略。首次使用自动下载 [MetaCubeX 域名库](https://github.com/MetaCubeX/meta-rules-dat)，随后缓存并按 `rule-set-update-interval` 更新。数据库中的精确域名、后缀、关键词及正则均参与匹配。可选的 `[General]` 设置 `geosite-db = /path/to/geosite.dat` 使用本地库，或填写自己的 HTTP(S) 下载地址；相对路径以配置目录为基准。未知分类、属性筛选无结果和无效数据库会报错；更新失败保留已加载数据，下载失败可回退到有效缓存。首次下载失败且无缓存时运行内核会警告，`check` 命令则失败。此时不能认为广告规则已经生效。

规则编辑器提供 `GEOSITE` 类型；停止内核时的离线预览会跳过此类规则，实际命中可通过内核规则测试查看。

以下片段同样放在 `[Rule]` 中、`FINAL` 之前；本地文件需自行提供：

```ini
RULE-SET,rules/custom.list,Proxy
DOMAIN-SET,https://raw.githubusercontent.com/Loyalsoldier/surge-rules/release/gfw.txt,Proxy
```

`RULE-SET` 读取 Surge 风格的规则列表，策略由引用行统一指定；`DOMAIN-SET` 读取域名列表，其中 `.example.com` 表示包含本域及子域。也接受 Clash 的 `payload:` 列表。本地相对路径以配置文件目录为基准。规则集中的不支持条目会被跳过；远程文件下载成功并不表示其中每一条都受支持，可在运行日志中查看加载数量和跳过数量。

远程规则集默认每 86400 秒更新，可用 `[General]` 中的 `rule-set-update-interval` 调整（单位秒，最小 60）。缓存与下载失败回退机制见订阅一节。首次下载失败且没有缓存时，运行内核可警告后以空规则集继续；检查命令会报错，不能把“内核在运行”等同于远程规则已生效。

### 出站模式和规则测试

菜单中“仅直连”表示该策略组没有代理节点，只提供直连（可能含拒绝选项）；地区名称不证明存在该地区的代理出口。导入会保留订阅明确提供的直连成员，不会虚构地区节点。

策略页点击每个策略组标题或左侧箭头可折叠、展开成员列表。折叠后仍可查看当前选择及执行测速，展开状态按配置分别记住。搜索时自动展开匹配组，清除搜索后恢复之前的折叠状态。

“策略”及菜单栏提供三种出站模式：

- **规则判定**：按 `[Rule]` 匹配。
- **直接连接**：所有进入 Sluice 的流量直接出站。
- **全局代理**：所有进入 Sluice 的流量使用“全局出口”选择的节点，初始值来自 `FINAL`。菜单只显示全局出口选择，包含节点及配置默认入口；选择不会改变规则模式下其他策略组的选项。选择 `DIRECT` 时仍为直连。出站模式及全局出口由 macOS 应用按配置分别记住。

直接连接模式的菜单隐藏策略组；切回规则判定后恢复显示。请求页的“最近”和“活动”列表都可按应用筛选，未能识别进程的请求归为“未识别应用”。

出站模式只决定进入 Sluice 后的处理方式。接管范围仍由系统代理、应用自身代理设置或增强模式决定。

在“规则”页输入主机进行测试。内核运行时使用实时判定；停止时只有离线预览，会跳过部分需要 DNS、数据库或规则集的条件。命令行也可执行：

```sh
./target/release/sluice route "$HOME/Library/Application Support/Sluice/sluice.conf" www.google.com:443
```

命令会加载文件并显示规则、策略、最终出站，不会实际访问该目标；它新建路由器，不反映正在运行的内核中的手动选择或探测状态。要判断当前行为，以运行中的应用测试和“请求”为准。路由测试通过也不保证节点能连通。

## 6. 增强模式（TUN）

增强模式适合接管不遵循系统代理设置的应用或 UDP 流量。默认 helper 后端直接创建 `utun` 并调整路由和 DNS，需要 root；可选 `enhanced-backend=network-extension` 使用应用内的 Rust Packet Tunnel，构建与签名要求见[发布流程](release.md#network-extension-构建与签名)。应用通过 [特权辅助程序](helper.md)启动和停止 root 内核；首次安装或批准后，日常切换复用辅助程序，不会每次弹出管理员密码框。命令行独立运行增强模式仍需 `sudo`。

### 开启与关闭

在“设置”或菜单栏打开“增强模式”。应用先切换界面状态，再由后台准备辅助程序、保存模式设置并启动或重启内核；内核就绪后才应用系统代理。首次安装辅助程序需要 macOS 管理员授权，已注册的后台项可能需要在系统设置中批准。关闭时先解除系统代理，再停止或切换内核。切换期间开关仍可点击，以最后一次选择为准；后台失败时界面回到确认过的状态并显示错误。辅助程序不可用时请在“设置”→“代理辅助程序”修复。

手动配置时，将以下设置合并到现有 `[General]`；保留原来的节点、策略组和规则：

```ini
[General]
enhanced-mode = true
fake-ip-range = 198.18.0.0/15
# 可选：加入物理接口本地网段，或让指定网段绕过代理
tun-included-routes = 192.168.0.0/16, 10.20.0.0/16
tun-excluded-routes = 203.0.113.0/24
```

路由例外值必须是比 `/1` 更具体的 CIDR；包含路由指向 TUN，排除路由指向当前物理默认网关。两者不能重复或覆盖 fake-IP 网段。IPv6 例外要求系统有 IPv6 默认网关。启动会添加这些系统路由，正常停止时移除。

命令行启动示例：

```sh
sudo ./target/release/sluice run "$HOME/Library/Application Support/Sluice/sluice.conf"
```

切勿同时让应用和命令行启动同一套监听端口或两套增强模式内核。

### Network Extension 与 ICMP

包含系统扩展的应用可配置：

```ini
[General]
enhanced-mode = true
enhanced-backend = network-extension
tun-mtu = 1500
tun-excluded-routes = 10.0.0.0/8, 192.168.0.0/16
```

Provider 管理 NE 路由和 DNS，使用有长度前缀的 Unix socket 桥接 IP 数据。睡眠会停止 Rust runtime，唤醒或物理 Wi-Fi/以太网路径变化后重建；重建前读取物理服务 DNS，避免将自身 fake DNS 当作上游。重新打开应用会识别已连接的 provider。`includeAllNetworks=false`、`enforceRoutes=false` 允许系统按其他 VPN 和排除路由共同选路，不保证任意 VPN 组合都可同时激活。后端、MTU、DNS 与路由设置变化需要重启。

ICMP 支持 IPv4 Echo、Timestamp、Information、Address Mask 查询及 IPv6 Echo。DIRECT 使用内核 ping/raw socket，WireGuard、MASQUE 使用真实隧道 IP 包；TrustTunnel 使用官方 `_icmp` Echo 通道，均可作为满足前缀通道要求的链路出口。查询相关的真实 Unreachable、Time Exceeded、Parameter Problem 和 IPv6 Packet Too Big 会保留错误并修正引用包与校验和，不会伪造成功。raw socket 可能需要 root。当前转发查询的 TTL 为 64，返回的外层来源沿用原目标或 fake-IP，不是完整的 traceroute 或中间路由器来源透传。仅提供 TCP/UDP 的协议没有通用 ICMP 承载，邻居发现和其他未支持类型不作虚假转发。

Swift provider 已完成类型检查和 Rust 静态库链接；签名激活、真实路由接管、VPN 共存及睡眠唤醒尚未验证。构建检查不能替代这些实际部署验证。

### 网络与 DNS 行为

以下路由和系统 DNS 恢复说明以默认 helper 后端为主；Network Extension 后端由 provider 管理对应设置。

- IPv4 的 `0.0.0.0/1`、`128.0.0.0/1` 路由进入 TUN；默认 TUN 地址为 `198.18.0.1`，系统各网络服务的 DNS 指向 `198.18.0.2`。
- `tun-included-routes` 可将更具体的 CIDR（例如本地网段）加入 TUN；`tun-excluded-routes` 把 CIDR 交还给系统默认路由，不经过 Sluice；连着其他 VPN 时，这些网段走该 VPN。
- 普通 A 查询返回 fake IP，内核再将它映射回域名，使域名规则可用于 TUN 流量。普通 AAAA 查询返回空结果，使域名连接使用 IPv4；`[Host]` 指定的静态或分域 DNS 答案优先，不遵循这套普通 fake-IP 回答流程。
- 系统存在 IPv6 默认路由时，也接管 `::/1` 和 `8000::/1`，处理直接连接 IPv6 地址的应用。不要将此理解为 fake-IP DNS 会生成 IPv6 地址。
- 默认接管进入 TUN 的 UDP 53 端口 DNS 查询。应用自带的 DoH/DoT 等加密 DNS 不会因此被解密；若目标以真实 IP 进入 TUN，域名规则可能无法匹配。
- 内核自身连接（直连流量、连接代理服务器、上游 DNS 查询）绑定物理接口，避免流量回到 TUN。即使另一个 VPN 或代理的 Network Extension 占着系统默认路由，也按服务顺序选用第一个物理网络（Wi-Fi 或有线），使用它的网关和 DNS，不经过对方的隧道，与谁先启动无关。
- 因此连着公司 VPN 时，Sluice 判为 `DIRECT` 的流量也不经过公司 VPN。需要经公司 VPN 访问的内网，用绑定网卡的直连策略，再用规则把内网分给它（见下）；也可以把内网网段写入 `tun-excluded-routes`，按 IP 访问时交给系统路由。
- 其他代理软件的增强模式与 Sluice 同时运行仍会争抢路由和 DNS，应先停止其中一个。

#### 绑定网卡的直连策略

`[Proxy]` 中可以定义带参数的直连策略，让匹配的连接从指定网卡出去，例如经公司 VPN 访问内网：

```ini
[Proxy]
Corp = direct, interface=utun4, allow-other-interface=true, dns-follow-interface=true

[Rule]
DOMAIN-SUFFIX,corp.example.com,Corp
IP-CIDR,10.0.0.0/8,Corp,no-resolve
```

- `interface`：网卡名，可在终端用 `ifconfig` 或 `scutil --nwi` 查看。VPN 的 `utun` 编号可能在重新连接后变化，变化后需要改配置。
- `allow-other-interface=true`：网卡不存在时改用默认出口；不写时连接直接失败。
- `dns-follow-interface=true`：域名改用该网卡所属网络服务的 DNS 服务器解析（如公司 VPN 推送的内网 DNS），查询也从这个网卡发出；该网卡没有 DNS 服务器时使用正常的解析器。
- 增强模式下，Sluice 会自动为绑定的网卡补一条限定该网卡的默认路由，退出时删除。
- 只写 `Name = direct` 时等同于 `DIRECT`。

上游 DNS 默认复用启动时检测到的物理网络的 DNS 服务器（不含 VPN 推送的服务器），也可像示例配置那样设置 `dns-server`。加密 DNS 与静态域名的写法见 `examples/tun-test.conf`，例如：

```ini
[General]
encrypted-dns-server = https://1.1.1.1/dns-query, tls://8.8.8.8
always-real-ip = *.lan, game.example

[Host]
sluice-static.test = 10.9.8.7
example.net = server:https://1.1.1.1/dns-query
iana.org = server:tls://8.8.8.8
wikipedia.org = server:quic://dns.adguard-dns.com
```

`encrypted-dns-server` 支持 DoH（`https://`）、DoT（`tls://`）、DoQ（`quic://`），用于解析器的真实查询；普通 A 查询仍可走 fake-IP 流程。应按实际网络选择可达的上游；配置了加密 DNS 也不代表所有 DNS 请求都不会回退到普通上游。

`always-real-ip` 支持 `*`/`?` 域名匹配，忽略大小写与末尾点；匹配后查询真实上游，不返回 fake IP，配置重载后对新查询生效。

#### 按网络切换 DNS

`[Network DNS]` 按当前网络选择上游 DNS，例如在家用路由器的 DNS、在公司用内网 DNS：

```ini
[General]
dns-server = 223.5.5.5
encrypted-dns-server = https://1.1.1.1/dns-query

[Network DNS]
SSID:Home-* = 192.168.1.1
TYPE:WIRED = 10.0.0.53, tls://10.0.0.53
IP-CIDR:10.20.0.0/16 = 10.20.0.2
```

- 每行是“条件 = DNS 服务器列表”。条件与 `subnet` 策略组相同：`SSID:`、`BSSID:`、`ROUTER:`、`TYPE:WIFI` / `TYPE:WIRED` / `TYPE:CELLULAR`、`IP-CIDR:`，必须写前缀。按声明顺序首个匹配的行生效；都不匹配时使用 `[General]` 的 `dns-server` 和 `encrypted-dns-server`。
- 服务器列表可混写普通地址和 `https://`、`tls://`、`quic://`。与 `[General]` 一样，有加密服务器时优先使用加密服务器，普通地址用于解析加密服务器自身的域名；只写普通地址时直接使用。
- 匹配的行替换的是默认上游；`[Host]` 中的静态答案和 `server:` 分域服务器仍然优先。
- 网络每 2 秒重新采样一次，与 `subnet` 组共用。切换到另一行或回到 `[General]` 时，DNS 缓存会清空，日志会记录当前使用的条件。内核启动后完成第一次采样前，查询使用 `[General]` 的设置。
- 增强模式下系统 DNS 仍指向 fake-IP 服务器，`[Network DNS]` 只改变 Sluice 向哪里发真实查询；`dns-server` 关于裸 IP 的限制不适用于这里。

若使用 `dns-server`，按 `examples/sluice.conf` 的注释填写裸 IP 地址，以逗号分隔；增强模式启动时不接受在这里写 DoH URL 或 `IP:端口`。加密上游应填写在 `encrypted-dns-server` 或 `[Host]` 的 `server:` 项中。

正常停止时，内核恢复路由和原 DNS。崩溃可能留下 DNS 指向 fake-IP 服务器；下次以增强模式启动时，会尝试从 `/var/tmp/sluice-dns-backup` 恢复，再进行接管。不要在恢复前删除该备份。

## 7. MITM 与证书信任

MITM 对 `[MITM]` 的 `hostname` 列表命中的 TLS 连接动态签发网站证书，解密后按每个 HTTP 请求单独分流。HTTP 代理的 CONNECT、SOCKS5 和增强模式的 TCP 流量均支持；客户端可使用 HTTP/1.1 或 HTTP/2。未命中的 HTTPS 仍按原方式转发。明文 HTTP 也支持重写，无需 CA；SOCKS5 和 TUN 的明文 HTTP 重写入口限目标端口 80。

### 生成 CA 并在钥匙串中信任

在仓库根目录，以日常用户身份运行：

```sh
./target/release/sluice mitm gen-ca
```

命令在 `~/Library/Application Support/Sluice/` 写入 `ca.crt` 和 `ca.key`，证书名称为 `Sluice MITM CA <随机标识>`，新建私钥文件权限为 `0600`。**Sluice 不会自动安装或信任 CA**，命令会打印对应的 macOS 信任命令：

```sh
sudo security add-trusted-cert -d -r trustRoot \
  -k /Library/Keychains/System.keychain \
  "$HOME/Library/Application Support/Sluice/ca.crt"
```

也可打开“钥匙串访问”，将 `ca.crt` 导入“系统”钥匙串，打开该证书，在“信任”中将 SSL 设为“始终信任”，保存并按提示授权。使用独立证书库的客户端还需在其自身信任设置中导入 CA。仅导入公开证书 `ca.crt`；妥善保管 `ca.key`，不要分享私钥。

已有 `ca.crt` 时生成命令会拒绝覆盖。确需更换时用 `./target/release/sluice mitm gen-ca --force`，随后重新信任新证书、移除旧 CA 的信任并重新载入配置；已有连接需重新建立。

### 主机列表与 CA 配置

将以下片段合并到配置，替换成你需要解密的主机：

```ini
[MITM]
hostname = example.com, *.example.com, alt.example.net:8443, -skip.example.com
skip-server-cert-verify = false
h2 = true
enable = true
http-capture = false
```

`enable = false` 保留主机列表但暂停解密，此时不需要证书；`http-capture = true` 让所有明文 HTTP 请求经过 HTTP 引擎，记录它们的请求头、响应头和正文开头（不需要证书，也不需要改写规则）。两项都可以在“面板”窗口工具栏的“MITM”里切换。

也可以完全不手写配置：在“面板”窗口点工具栏的“MITM”，打开解密开关，“生成证书”后点“信任证书…”在“钥匙串访问”里把 SSL 设为“始终信任”，再添加主机，或点“解密当前请求的主机”；在任一请求上右键选“解密此主机的 HTTPS（MITM）”效果相同。

`hostname` 用逗号分隔，匹配不区分主机名大小写。`example.com` 只匹配该主机；`*.example.com` 匹配子域名，不包含根域名。包含项未写端口时只匹配 443，其他 TLS 端口须显式写成 `host:port`。以 `-` 开头的排除项优先于包含项，当前排除主机的所有端口。未填写主机列表时 MITM 关闭。`h2` 默认 `true`，控制是否向解密客户端提供 HTTP/2。

未指定 CA 时，内核从**自身进程的 `$HOME`** 下读取上述默认文件。增强模式以 root 运行，不能假定与普通用户使用同一 `$HOME`。为使应用检查和 root 内核读取同一份 CA，建议在 `[MITM]` 显式设置 PEM 文件的绝对路径（将 `你的用户名` 换成实际用户名；路径不用加引号）：

```ini
[MITM]
ca-cert = /Users/你的用户名/Library/Application Support/Sluice/ca.crt
ca-key = /Users/你的用户名/Library/Application Support/Sluice/ca.key
```

这两项与前面的主机列表合并。路径中的 `~/` 按内核进程的 `$HOME` 展开；相对 CA 路径以进程工作目录为基准，不是配置文件目录。不要在配置里写 `$HOME` 期待变量替换。

也可以用含 CA 证书及私钥的 PKCS#12：设置 `ca-p12 = /绝对路径/ca.p12` 或 `ca-p12 = <Base64 内容>`，并用 `ca-passphrase = 密码` 指定口令（省略为空）。`ca-p12` 优先于 PEM 设置；客户端仍须信任该 CA 的公开证书。这些选项及匹配行为见 [mitm.rs](../src/mitm.rs)。

### URL、Header 与 Body 重写

下面的片段适用于上面已启用 MITM 的 `example.com`；`https?` 表示也匹配明文 HTTP。重写行按空白分隔，含空格的值用双引号包住；不要添加行尾注释。

```ini
[URL Rewrite]
^https?://example\.com/old(.*)$ https://example.com/new$1 302
^https://example\.com/temp$ https://example.com/new 307
^https?://example\.com/ads/ _ reject
^https://example\.com/api/(.*)$ https://example.com/v2/$1 header

[Header Rewrite]
http-request ^https?://example\.com/ header-add X-Sluice yes
http-request ^https?://example\.com/ header-replace User-Agent "Sluice Test"
http-response ^https?://example\.com/ header-del Server
http-response ^https?://example\.com/ header-add X-Sluice-Rewrite ok

[Body Rewrite]
http-response ^https?://example\.com/ "Example Domain" "Sluice Domain"
```

- `[URL Rewrite]` 格式为 `URL正则 替换内容 302|307|reject|header`，第一条命中即决定结果。`302`、`307` 返回对应重定向；`reject` 返回 404，仍须填写占位替换值（上例为 `_`）；`header` 在内部修改请求 URL 后继续转发，不是修改某个 Header。替换支持 `$1` 等正则捕获组。
- `[Header Rewrite]` 格式为 `http-request|http-response URL正则 操作 头名称 [值]`。`header-add` 追加，`header-del` 删除，`header-replace` 仅替换已存在的头。所有同方向且命中的行依次执行；未写方向时默认为请求。
- `[Body Rewrite]` 格式为 `http-request|http-response URL正则 内容正则 替换内容 [内容正则 替换内容…]`，同方向命中的行按顺序执行，每对内容正则替换全部匹配，也支持捕获组；未写方向时默认为请求。适合文本内容，当前按 UTF-8 文本处理，不适合二进制。匹配响应 Body 重写时会移除请求的 `Accept-Encoding`；若响应仍带非 `identity` 的内容编码，则跳过响应 Body 重写。需重写的 Body 最多缓冲 8 MiB，超限会导致请求失败（502）。

URL 重写先于分流；内部 `header` 重写后的 URL 用于后续 Header、Body 匹配和路由。MITM 解密后，`URL-REGEX` 能按 HTTPS 的路径和查询匹配，例如将 `URL-REGEX,^https://example\.com/blocked,REJECT` 插入 `[Rule]` 的 `FINAL` 之前。已进入路由的解密请求会在 `/v1/connections` 中包含完整 `url` 和 `"mitm": true`；直接由 URL 重写返回的重定向或拒绝不会进入该路由记录。

保存并应用配置后，可用以下命令检查示例的响应头和文本替换；`--cacert` 显式为这次 curl 请求指定 CA，不依赖 curl 是否使用钥匙串：

```sh
curl --proxy http://127.0.0.1:6252 \
  --cacert "$HOME/Library/Application Support/Sluice/ca.crt" \
  -D - https://example.com/
```

预期响应头包含 `X-Sluice-Rewrite: ok`，正文中的 `Example Domain` 变成 `Sluice Domain`。也可参考仓库的 [MITM 检查脚本](../scripts/ci/mitm.sh)和 [TUN 检查脚本](../scripts/ci/tun.sh)。

### Map Local 本地响应

`[Map Local]` 在 URL 重写后匹配完整 URL，返回配置的文本、文件或 Base64 数据。HTTPS 请求需要配置 MITM 并让客户端信任 CA。

```ini
[Map Local]
^https://example\.com/api/status data-type=text, data="ready", status-code=200, header="Content-Type:text/plain"
^https://example\.com/api/config data-type=file, data=responses/config.json
^https://example\.com/icon data-type=base64, data=aGVsbG8=
```

文件相对配置目录加载；文本、文件和 Base64 响应上限为 8 MiB，不允许覆盖消息定界头。

### 信任范围与限制

客户端对 Sluice CA 的信任与内核对真实网站、代理节点的证书校验是两回事。`[MITM]` 的 `skip-server-cert-verify` 默认 `false`，控制解密后连接真实网站时的证书校验；`[Proxy]` 的 `tls=true`、`sni=...`、`skip-cert-verify` 属于代理节点连接参数。不要用跳过服务端验证来解决客户端不信任 Sluice CA 的问题。

内核的普通 TLS/QUIC 校验使用依赖内置的公共根证书集合，见 [trojan.rs](../src/trojan.rs)，不读取 macOS 钥匙串。`[MITM]` 的 `ca-cert` / `ca-key` 用于签发解密证书，不是添加上游可信根；在钥匙串中信任一个私有 CA，不会自动让内核接受它签发的网站或节点证书。MASQUE `[Proxy]` 的 `ca-cert` 则专门用于增加代理服务端可信根，与 MITM 的同名选项作用不同。

MITM 支持 TCP HTTPS 和 QUIC v1 上的 HTTP/3，共用 CA、逐请求路由以及 URL/Header/Body 重写。TUN 中真实 IP 连接也会有界读取 TLS ClientHello 或 QUIC Initial 中的 SNI，并按主机列表判断是否解密；排除、不匹配或非 HTTP/3 流量原样转发。QUIC Initial 嗅探识别 v1/v2，但当前 QUIC 解密传输使用 v1，v2 客户端需版本协商回退；不绕过 ECH 隐藏的 SNI。采用证书固定（certificate pinning）的应用仍可能拒绝动态证书，可用 `-hostname` 排除该主机。

## 8. 保存、检查与重新载入

在“配置”编辑后，可先点“检查”，再点“保存并应用”（停止状态下显示“保存”）。应用先用 `sluice check` 校验，失败时保留草稿并提示原因；若磁盘文件被外部修改，会要求载入磁盘版本，可先复制草稿保留修改。

命令行检查实际文件：

```sh
./target/release/sluice check "$HOME/Library/Application Support/Sluice/sluice.conf"
```

检查不仅解析语法，还会加载订阅和规则集、检查策略引用及数据库等；配置了 MITM 主机列表时，还会读取 CA 证书和私钥。远程资源不可达也可能导致检查失败。`check` 不会验证客户端是否信任 CA，也不会绑定监听端口、创建 TUN 或测试节点连接；部分增强模式参数也在启动时才校验。因此仍需启动内核并确认日志，不能把检查成功当作连通性验证，也不能据此判断未知参数有效。

运行内核每约 2 秒检查配置文件变化，也支持菜单栏“重新载入配置”和控制 API 触发重新载入（`SIGINT`、`SIGTERM`、`SIGHUP` 均会退出内核并恢复网络）。新连接使用新配置，已有连接继续使用旧配置；仍存在的组和选项会继承手动选择及健康检查状态。构建新配置失败时保留运行中的配置。

`[MITM]` 和三个重写节支持重新载入；已有的 TLS / HTTP 长连接继续使用旧配置，验证修改时应新建连接。仅替换 CA 文件而未改配置时，应主动重新载入，并确认客户端信任的新证书与内核使用的 CA 一致。

HTTP/SOCKS5/API 监听地址，以及增强模式开关、`tun-mtu`、`fake-ip-range`、TUN 启动所用的 `dns-server` 更改后需要**重启内核**。手动选择在热重载时可继承，但不要假定完整停止再启动后仍会保留。

### 按完整方案切换配置

“策略”页按“配置 → 我的策略组 / 各订阅策略组”折叠，展开状态按配置记忆。当前配置可操作，其他配置展开后只读预览；展开、折叠不会切换路由。“切换并启用”才会选择对应配置，内核停止时保持停止。

页面顶部展示 `FINAL` 的默认出口链，每组标出“默认出口”“规则引用”“组引用”或“未引用”。规则按顺序匹配，组的展示顺序和数量不决定执行；“未引用”的导入组不会承担流量。组菜单可查看引用、设为默认出口，或关联域名、域名后缀及进程规则；专用规则插在 `FINAL` 之前，仍遵循已有规则顺序。

点击“新建组”选择类型、固定成员和多个订阅来源，可选择只保存、设为默认出口或关联专用规则。订阅导入组由来源维护；用“复制为我的组”建立可编辑副本，再调整成员、筛选及测速参数。复制后的上游组引用仍会跟随订阅更新，自己的组定义保存在当前配置中。保存先校验引用及循环，失败时保留表单；外部文件变化时拒绝覆盖。

在“导入独立配置”中勾选“仅导入节点”，可读取分享链接、原生/Surge 节点、Clash YAML 和 sing-box JSON。该模式沿用本机网络与 DNS 设置，创建可选节点的默认出口。命令行对应 `sluice import-profile <来源> <本机配置> <配置名> --nodes-only`。取消勾选可导入完整的原生/Surge、Clash 或 sing-box 配置。两种模式共用节点解析与参数校验。连通性仍取决于服务端，来源中的 `udp=false` 会在转发时执行。

“导入独立配置”创建新方案，“添加节点来源”给当前方案增加节点和策略组。原生 Sluice 配置可直接使用。Surge 输入保留受支持的 DNS、Host、MITM、重写和 Map Local。Clash 输入转换受支持的策略组、规则、hosts、DNS、GeoSite 与 GeoIP 数据。sing-box 输入转换 selector、urltest、有序路由、DNS 规则和目标域名/IP 型 `.srs` 二进制规则集。两种外部格式沿用当前配置的监听端口、增强模式和本机接管设置。相对文件路径按来源解析。远程配置使用的私钥和证书应放在本地，或使用内嵌 `ca-p12`。遇到无法转换的活动选项、规则或节点时，应用显示对应报错。策略和规则可以编辑，节点随订阅更新。导入完成后可手动启用。

完整配置的 DNS 分流保存在 `[DNS Rule]`。每行是一个 JSON 对象，可用 `match` 指定域名、域名规则集或 `FINAL`，用 `servers` 指定服务器，用可选的 `outbound` 为 DoH 或 DoT 指定出站。导入会保留来源指定的引导 DNS。若它无法在 1.5 秒内解析代理节点地址，`dns-bootstrap-system-fallback = true` 允许仅对这个地址使用系统 DNS。可在 `[General]` 改为 `false`。普通请求继续按导入的 DNS 分流解析。

一份本地配置是一套独立方案，包含订阅、固定节点、策略组及规则。“本地配置”列表切换时整体替换这套方案，不会把上一份配置的同名策略组选择带过去。该配置以前保存过的手动选择会从 `<配置名>.conf.selections.json` 恢复；第一次使用则采用配置中的默认成员。只有同一份配置重新载入时才继承现有选择。

将原生配置放入本地 `profiles` 文件夹后，列表会自动刷新；支持 `.conf` 扩展名大小写。外部重命名或删除也会更新列表，不会自动切换当前配置或启动代理。其他格式应使用“导入配置”转换后保存。

例如，工作配置可包含“工作订阅 / 办公策略 / 工作规则”，旅行配置包含“旅行订阅 / 地区优选 / 旅行规则”。即使两份文件都叫 `Proxy` 组，其选择也互相独立。复制配置时复制选择快照，之后分别保存；重命名会一并迁移选择文件，删除配置会清理其选择文件。

监听设置相同时热切换，原有连接继续完成。监听地址或增强模式不同时，应用先检查目标配置，再停止旧内核、切换配置并重新启动。节点页及策略页同时切换到目标配置内容；未保存草稿仍走已有的保留/放弃提示。

## 9. 故障排查

先查看“日志”的第一条具体错误，再核对“请求”中的规则和实际出站。普通模式的内核输出显示在应用日志页或运行它的终端；应用启动的增强模式内核还写入 `~/Library/Logs/Sluice/core.log`。

主窗口工具栏右侧、系统代理和增强模式按钮左边的通知条（始终显示，没有内容时写“没有新通知”，不占页面的行；面板窗口在工具栏右侧的铃铛）集中收录本次运行的状态、警告和错误。通知条按时间从新到旧排列未读消息，持续存在的情况（如系统代理正由其他程序使用）排在最后；有几条时每 6 秒轮换一条，并显示“第几条/共几条”，鼠标停在通知条上或打开事件列表时暂停，新消息到来时立刻回到它，所以长期存在的提示不会一直占着通知条；说明在鼠标停留时显示，窄窗口下文字截短。需要你动手解决、不解决就无法继续的问题（安装、批准、更新或修复辅助程序）用对话框询问，对话框里的操作同时记入事件历史；辅助程序版本过旧时不会自动请求管理员授权，点对话框里的“更新”后才进行；每次出问题只用一个对话框询问：点了“更新”或“修复”之后，两分钟内不会再因同一件事弹出“需要修复”等其他辅助程序对话框（需要到系统设置里批准后台运行时例外）。系统拒绝登记后台项（如提示“Requestor lacks required entitlement”）时，应用直接改用兼容方式安装辅助程序（macOS 请求一次管理员授权），不再反复询问；仍然失败时，原因和“重试”放在通知条里。更新 Sluice 后第一次打开时，应用先检查辅助程序还能否应答：系统后台项方式安装的会自动重新登记（不需要密码），兼容安装方式会弹出一次“更新”对话框，所以不会因为旧的辅助程序登记而反复提示“需要修复”；菜单栏和 ⌘K 的“查看事件”也可打开它。普通启动/切换失败、订阅更新、授权和辅助程序提示、后台版本更新不再自动打开主窗口或弹窗。点击通知条打开全部事件，打开后标记已读；窗口内按时间倒序显示级别、时间、原因、可展开的详情及处理按钮，可“全部清除”或“查看日志”。最多保留最近 100 条，60 秒内同类事件合并；退出应用后不保留。网络接管回滚未完成等可能影响联网的紧急故障仍会弹窗。主动打开的登录、更新流程、删除/切换确认，以及 macOS 的管理员授权和权限确认仍按操作显示。休眠时代理保持接管（系统代理和增强模式都不关闭），唤醒后应用只检查系统代理仍指向 Sluice、内核仍在运行，所以唤醒后不会有一段应用直接联网、暴露真实 IP 的空档；内核在休眠中退出或系统代理被别的程序改掉时，才按原模式静默恢复。休眠中 Wi-Fi 断开、唤醒后回到同一个网络，不算网络变化，增强模式不重启；唤醒到另一个网络时才像平时切换网络一样重启增强模式以更新出口和 DNS。恢复过程中的普通网络错误仅记录到事件和日志。

| 现象 | 排查与处理 |
| --- | --- |
| 应用提示找不到内核 | 从源码重新运行 `scripts/build-app.sh`；仅运行 Swift 界面时需先构建 Rust 内核 |
| 应用提示缺少 API，或一直启动中 | 在 `[General]` 配置 `api-listen = 127.0.0.1:6170`；检查日志中 API 是否监听成功，修改端口后重启 |
| `Address already in use` | 停止其他 Sluice 内核或占用该端口的代理；也可修改相应监听端口并同步应用自身代理设置，然后重启 |
| 检查报 `line N`、未知策略、重复名称或 `the last rule must be FINAL` | 按行号核对语法；确保节点及组名唯一、引用存在，最后一条是 `FINAL` |
| “运行中”但仍直连 | 默认配置仅有 `DIRECT`；检查是否已开启系统代理、选中实际节点，以及出站模式是否为“直接连接” |
| 浏览器能代理，其他应用不能 | 确认该应用是否遵循系统代理；单独设置 HTTP/SOCKS5 代理或使用增强模式 |
| 添加订阅后没有节点或全部被拒绝 | 检查地址返回的是节点列表、过滤正则是否过严、日志中是否有跳过原因；空订阅组会使用 `REJECT` |
| 重新载入后订阅仍旧 | 检查更新间隔和磁盘缓存；重新载入不保证绕过缓存，下载失败时可能使用旧缓存 |
| `GEOIP` / `IP-ASN` 不生效 | 配置正确的 `geoip-db` / `asn-db` 文件；示例注释中的路径不是可用数据库，未设置时不会匹配 |
| 自动组测试全部失败 | 核对凭据和传输参数，检查 HTTP/HTTPS 测试 URL 是否可达；探测失败不一定表示所有目标都不可达 |
| TLS 或认证错误 | 核对密码、UUID、SNI、TLS/REALITY 与服务端要求；分享链接可解析不等于端到端可用 |
| MITM 后出现不受信任证书或握手失败 | 确认客户端信任的是内核实际使用的 CA；独立证书库需单独导入。核对 `hostname`、端口和排除项；证书固定的应用可排除该主机；HTTP/3 解密使用 QUIC v1，v2 需协商回退，ECH 隐藏的主机名无法嗅探 |
| MITM 提示无法读取 CA，尤其是开启增强模式后 | 先以普通用户运行 `sluice mitm gen-ca`；在 `[MITM]` 用 `ca-cert` / `ca-key` 指定同一份 CA 的绝对路径，核对文件存在且当前检查进程和 root 内核均可读取 |
| HTTPS 重写或路径规则不生效 | 确认主机命中 `[MITM]`、客户端已信任 CA，且使用 TCP HTTPS 或受支持的 HTTP/3；查看 `/v1/connections` 的 `url` / `mitm`，重新建立连接，并核对重写行的空白分隔语法 |
| 增强模式提示需要 root、辅助程序未批准或安装失败 | 将应用放入“应用程序”目录，按提示完成一次管理员安装或在系统设置批准后台项；之后在“设置”→“代理辅助程序”检查、修复。命令行运行增强模式用 `sudo ... run`。取消首次授权后确认旧内核已退出再重试 |
| 增强模式提示 `198.18.0.1` 已被其他接口占用 | 应用会在停止现有内核、保存模式或改动网络设置前检查 TUN 地址；冲突时保留原状态，在“事件”中提示，可选“使用系统代理”。先关闭其他代理的增强模式，待虚拟网卡释放再重试。自定义 `fake-ip-range` 允许 `/8` 至 `/24`，但仅换网段不能避免两套全局 TUN 争用路由 |
| 增强模式开启后断网，出现 egress self-test 失败 | 查看日志中的物理接口和上游 DNS，停止其他 VPN/网络扩展后重试；不要反复叠加接管服务 |
| 增强模式重启后，个别应用仍访问旧 fake IP，日志出现 `unknown fake IP` | 旧 DNS 缓存中的地址可能已没有映射；让应用重新解析域名，必要时退出并重开该应用 |
| 停止 Sluice 后仍无法联网 | 应用退出或崩溃后会由辅助程序恢复原系统代理；确认已更新并启用辅助程序，查看日志中的恢复错误。若仍有残留代理可在系统设置中关闭；若 DNS 仍指向 `198.18.0.2`，按下述恢复步骤处理 |

### 崩溃报告与问题反馈

控制 API 在内核重启时会更新本地控制凭据。请求因旧凭据被拒绝时，应用仅在检测到新凭据后自动重试一次；凭据缺失或仍无效时，提示关闭并重新开启代理后重试。此提示与订阅服务器的访问授权无关。

- 命令行请求取消或应用关闭造成的标准输出／错误管道关闭会正常退出，不生成崩溃报告；其他写入错误仍按故障处理。扫描历史报告时也会忽略旧内核留下的这类正常管道关闭记录，不弹出发送询问、不上传，原始文件保留；其他崩溃照常处理。内核 panic 报告按文件内记录的实际内核版本上报，不再把当前上传应用的版本当作崩溃内核版本；无法识别时留空，摘要显示具体失败原因。
- 应用或内核崩溃后，下次启动时 Sluice 会在“事件”中提供“发送”操作，点击后才发送崩溃报告，不再弹窗询问；在“设置 › 诊断”中打开“自动发送崩溃报告”后按原设置自动发送。报告只含调用栈、应用和 macOS 版本、Mac 型号，路径中的用户名和 macOS 的设备标识会去除。
- 打开自动发送后，内核异常退出时也会上报退出状态（不含日志）。应用仅检测到 root 内核消失、无法取得实际退出码时，会明确标记“退出码未知”，不会当作状态码 1；自动重启前的 Helper 内核日志保留在 `core.previous.log`，随诊断包脱敏导出。
- 遇到问题时，在“设置 › 诊断”中点击“描述问题并发送…”，写下现象，Sluice 会先遮盖描述和摘要中的链接、令牌及密码，再附上已脱敏的诊断包一起发送，并显示一个报告编号；联系支持时附上这个编号。“联系邮箱”默认是账户邮箱，可以改成其他地址，开发者会通过它回复；留空则不回复。诊断包遮盖了密码、密钥、订阅地址和服务器地址，但日志中可能有访问过的域名。
- 可点击“添加附件…”选择最多 5 个截图或文件，发送前也可以移除。附件按原样上传，请先遮盖其中的敏感信息。附件原始大小合计和最终报告 ZIP 各限 8 MB。发送失败时，描述和附件仍可在当前表单中修改后重试。
- 已登录时报告与账户关联，未登录时匿名发送；报告保存 90 天，删除账户时一并删除。只想自己查看时，用“导出诊断信息…”保存到本地即可。导出成功提示可点击右侧“×”关闭，已保存的 ZIP 文件仍保留，也可点击“在 Finder 中显示”定位文件。

### 增强模式诊断与网络恢复

仓库提供以下诊断脚本，在仓库根目录运行：

```sh
scripts/tun-diag.sh
scripts/tun-check.sh
```

`tun-diag.sh` 用于查看绑定物理接口的路由情况。`tun-check.sh` 是针对默认地址和 `examples/tun-test.conf` 的联网检查，包含规则、静态域名及加密 DNS 测试，会下载约 10 MB 测试数据，并通过 API 清空内核 DNS 缓存；用于其他配置时，部分失败可能只是测试预期不同。运行检查还需 `curl`、`dig` 和 Python 3。要复现该示例，请先停止现有内核，再运行：

```sh
sudo ./target/release/sluice run examples/tun-test.conf
```

在另一个终端执行检查。这个配置的默认出站为 `DIRECT`，用于验证 TUN，并不提供真实代理节点。停止后再检查清理情况：

```sh
scripts/tun-check.sh after
```

如果崩溃后 DNS 残留，可先重新启动增强模式，再正常停止，让内核尝试恢复备份。如仍无法恢复，在 macOS 当前网络服务的 DNS 设置中，恢复你原来的服务器；原来使用自动 DNS 的，应移除残留的 fake-IP DNS。避免在不知道原配置时覆盖手动 DNS。

需要反馈问题时，提供相关错误、出站模式、是否使用增强模式、复现步骤及脱敏后的配置。请遮去订阅 URL 中的令牌、节点密码、UUID 等凭据。

## 10. 兼容范围与未实现功能

Sluice 使用 Surge 风格的配置语法，功能范围以本指南和当前实现为准。对照 [Surge Mac 官方手册](https://manual.nssurge.com/)，当前仍有以下差异：

| 范围 | 当前边界 |
| --- | --- |
| 配置导入 | 原生配置及受支持的 Surge DNS/Host/MITM/重写、YAML DNS/hosts 均可保留或转换；未知活动功能明确拒绝。脚本、Module、供应商专有功能仍需相应执行引擎，不能承诺任意其他客户端配置都可完整无损运行。 |
| 自动策略 | 支持 `select`、`url-test`、`fallback`、`load-balance`、`relay`、`smart` 和 `subnet`。智能评分采用本地首响应/失败历史模型，不采集系统重传比例；网络环境读取当前以 macOS 为准，不支持运营商条件。 |
| HTTP 自动化 | 支持 MITM、静态重写和 Map Local；未实现 `[Script]` 的 JavaScript 请求、响应、规则、DNS、事件及定时钩子，也没有 Module 配置叠加机制。实现方案见[脚本与 Module 的实现设计](#脚本与-module-的实现设计尚未实现)。 |
| DNS 环境切换 | 支持加密 DNS、`[Host]`、`always-real-ip` 和按网络切换上游的 `[Network DNS]`；不支持按网络切换其他 `[General]` 设置。 |
| 局域网设备 | 没有三层网关模式、DHCP 服务、按设备名/MAC 分流及相应设备视图。其他设备使用 HTTP/SOCKS5 监听口不等于三层网关。 |
| 平台与远程管理 | 当前提供 macOS 应用和命令行内核；没有 iOS/tvOS 客户端、Ponte 或远程设备管理产品。 |

协议参数和传输限制见[协议与链式能力](#协议与链式能力)，系统扩展的验证边界见 [Network Extension 与 ICMP](#network-extension-与-icmp)。未进行两款产品的同机速度、稳定性或功耗对比测试。

### 脚本与 Module 的实现设计（尚未实现）

本节是 `[Script]` 与 Module 的设计，供实现时对照。功能落地后，把用户需要的用法移到第 7 节，并更新上表“配置导入”和“HTTP 自动化”两行。语义以 [Surge 脚本手册](https://manual.nssurge.com/scripting/overview.html) 和 [Module 手册](https://manual.nssurge.com/profile/module.html) 为准；与其不同的地方在下文写明。

#### 目标与范围

- 导入使用 `http-request`、`http-response`、`rule`、`dns`、`event`、`cron` 脚本的 Surge 配置时，不再拒绝，而是按原语义执行。
- 支持 Surge 风格的 Module（`.sgmodule`），可在配置中启用、传参，并叠加到当前配置上。
- 不支持的部分仍然在导入时明确拒绝：`generic` 脚本（只给 `[Panel]` 使用）、`engine=webview` 依赖的 Web API、`policy-descriptor`、iOS 专有的 `wake-system`。

#### 执行引擎：内核内嵌 QuickJS

在 Rust 内核里通过 `rquickjs`（QuickJS-NG）执行脚本，不经过 macOS 应用的 JavaScriptCore。

| 方案 | 结论 |
| --- | --- |
| 内核内嵌 QuickJS（`rquickjs`） | **采用。** 内核有三种运行方式：命令行、Helper 下的 root 进程、`SluiceTunnel` Network Extension，三种都能用，而且不需要应用在运行。请求路径上没有跨进程往返。QuickJS 提供中断回调（用来实现超时）、按 Runtime 限制内存和栈、字节码预编译；支持 ES2023，体积约 1 MB；Linux CI 也能跑测试；MIT 许可。 |
| 应用的 JavaScriptCore（经控制 API 或 XPC） | 不采用。应用退出后脚本就停了。每个 HTTP 请求都要往返一次本机 API，内核还得等应用处于唤醒状态。命令行内核和 NE 没有可用的宿主，而且 JSC 的执行时限接口不公开。 |
| 内核通过 FFI 调用 JavaScriptCore | 不采用。只能在 macOS 上用，不能在 Linux CI 上测；内存和执行时限同样没有公开接口。 |
| Boa（纯 Rust） | 备选。不需要编译 C 代码，但性能和标准覆盖都不如 QuickJS，社区脚本里常见的正则和 `async` 写法风险较大。 |
| V8 / deno_core | 不采用。体积几十 MB，内存占用超出 NE 的限制。 |

`engine` 参数会被接受，但没有作用（`auto`/`jsc` 都由 QuickJS 执行）。`engine=webview` 在导入时拒绝，并提示需要的 Web API（见待定问题）。

#### 运行模型（新模块 `src/script/`）

- **ScriptHost**：由 N 个工作线程组成。默认 N=2，与 Surge 的 JSC 并发上限一致；NE 中也是 2。每个线程有自己的 `rquickjs::Runtime`。**每次执行都新建一个 Context**，所以两次执行之间不共享全局变量，这与 Surge 一致。脚本源码按“路径 + 内容哈希”缓存编译好的字节码。
- **异步桥接**：`$httpClient`、`setTimeout`、DNS 和 GeoIP 查询都由工作线程把操作交给内核的 tokio 运行时，结果再回到该线程的任务队列。线程循环执行待处理任务，直到 `$done` 被调用或超时。
- **队列**：有上限（默认 256）。队列满时，HTTP 脚本按“原样放行”处理，并在请求记录里加注；规则脚本按“不匹配”处理；DNS 脚本回退到常规解析；cron/event 本次跳过。所有情况都会记录日志。
- **失败语义**（与 Surge 一致）：未捕获的异常、超时、内存超限和没有调用 `$done`，都视为“没有效果”。`$done` 只有第一次调用有效。
- **重入保护**：脚本自己发出的 `$httpClient` 请求和 DNS 查询都标记为内部请求（`ConnInfo.internal`），不会再触发任何 HTTP/规则/DNS 脚本，也不会被 MITM。DNS 引导阶段（`bootstrapping()`）和代理服务器域名解析（`PROXY_ENDPOINT`）中不执行 DNS 脚本，以免出现死锁。
- **配置**：`[General] scripting = true|false`（默认 true）是全局开关，应用里的“脚本”开关改写这个键。每条脚本可加 `enabled=false`。

#### 沙箱与限制

| 项目 | 默认值 | 说明 |
| --- | --- | --- |
| 执行时限 | 脚本行的 `timeout`，默认 5 秒 | 由中断回调强制执行。QuickJS 的中断异常脚本无法捕获。中断或内存超限后，这个 Runtime 会被丢弃并重建。 |
| 内存 | 每个 Runtime 32 MB，NE 中 16 MB | `JS_SetMemoryLimit`；栈上限 512 KB。 |
| 可用能力 | 只有下文列出的全局对象 | 不提供 `require`、文件系统、进程、`fetch`、`eval` 以外的任何宿主接口。 |
| `$httpClient` 目标 | 拒绝本机控制 API、内核监听口、回环地址和链路本地地址 | 防止脚本操作控制 API，或借助内核访问本机服务（见待定问题 2）。 |
| 远程脚本 | 按 `script-update-interval`（默认 86400 秒）经 `resource_cache` 更新 | 应用的脚本页显示来源和内容哈希；哈希变化时记一条事件。 |
| Module 里的本地路径 | 远程 Module 不允许引用绝对本地路径（Map Local 文件、脚本路径） | 防止远程内容读取本机文件。 |

root 后端（Helper）和 NE 都在高权限或长期运行的进程里执行 QuickJS。实现时把 ScriptHost 放在一个 trait 后面，之后可以改为独立的非特权子进程（`sluice script-host`，通过管道通信），见待定问题 3。

#### 脚本类型与接入点

`[Script]` 行沿用 Surge 写法：`名称 = type=…, script-path=…, …`。解析在 `config.rs`，参数和默认值与 Surge 一致：`pattern`、`requires-body=false`、`max-size`、`binary-body-mode=false`、`full-header-mode=false`、`timeout=5`、`argument`、`debug=false`、`script-update-interval=86400`、`cronexp`、`event-name`。未知参数一律报错。

| 类型 | 接入点 | 语义 |
| --- | --- | --- |
| `http-request` | `mitm.rs` 的 `Session::forward`，位于 URL 重写和 Map Local 之后、Header/Body 重写之前 | 按完整 URL 匹配 `pattern`，只执行第一个匹配的脚本。`$request` = `{url, method, headers, body?, id}`。`$done` 可返回 `url`、`headers`（整体替换）、`body`（需要 `requires-body`）、`response`（`{status=200, headers, body}`，直接应答，不联网）、`abort: true`（断开连接）；`$done()` 和 `$done({})` 表示原样继续。改了 URL 之后重新计算目标，路由仍由 `decide_logged` 决定。请求体超过 `max-size` 时断开连接（与 Surge 一致）。 |
| `http-response` | 同一函数，收到上游响应之后、Header/Body 重写之前 | `$response` = `{status, headers, body?}`。`requires-body` 时去掉请求的 `Accept-Encoding`，响应仍被压缩时用 `flate2` 解开 gzip/deflate（brotli 见待定问题）。`$done` 可返回 `status`、`headers`、`body`、`abort`。响应体超过 `max-size` 时跳过脚本、原样转发，并在请求记录里加注。没有 `requires-body` 时，在收到响应头时执行，正文流式转发。 |
| `rule` | `rule.rs` 新增 `Matcher::Script { name, requires_resolve }`，规则写法 `SCRIPT,名称,策略[,requires-resolve]`；在 `Router::eval` 中执行 | `$request` = `{hostname, destPort, sourceIP, sourcePort, listenPort, protocol, processPath, userAgent, url, dnsResult}`，取不到的字段为 `null`。`$done({matched:true})` 表示命中；超时或出错算不匹配。结果在同一次决策内缓存，与 `match_rule` 的 `resolved` 缓存放在一起。不能用作 DNS 规则。`/v1/route` 解释路由时也会真正执行规则脚本。 |
| `dns` | `[Host]` 的 `域名 = script:名称` → `HostValue::Script`；在 `Resolver::query` 中，静态 Host 之后、选择上游之前执行 | 输入 `$domain`。`$done` 只能返回 `address`、`addresses`、`server`、`servers` 中的一个，`ttl` 可选；`{}` 表示回退到常规解析。返回地址时按 `ttl` 写入现有缓存，没有 `ttl` 时不缓存。增强模式的 Fake-IP 应答不受影响；脚本只在需要真实地址时执行。 |
| `event` | 内核事件 | `network-changed`：`Router::update_network_environment` 检测到变化时。`engine-started`：启动就绪后。`profile-reloaded`：重载成功后（启动时的首次加载不算）。`notification`：脚本调用 `$notification.post` 时，此时 `$event.data` 带 `title/subtitle/body/script-options`；这类脚本自己调用 `$notification.post` 会抛异常，避免循环。 |
| `cron` | 内核里的调度任务（`croner` 解析 5 段或 6 段表达式） | 系统睡眠期间错过的触发不补跑。`wake-system` 接受但不生效。可以手动执行：`POST /v1/scripts/<名称>/run`。每小时触发超过 10 次时记一条警告。 |

请求详情 `HttpExchange` 新增 `scripts: [{name, type, ms, outcome, error, notes}]`。`debug=true` 时，`console.log` 的输出会写进 `notes`，面板的请求详情会显示出来。

#### 首批 API

脚本接口分两层：Sluice 自己的接口（`$sluice`，按内核的能力设计，例如读写策略选择、出口守护状态、请求记录）和一层兼容接口。兼容接口沿用 `$httpClient`、`$done` 等全局名，只是因为用户要导入的现成脚本是按这些名字写的；名字之外的行为、限制和数据都以 Sluice 为准。下表是首批要提供的兼容接口，`$sluice` 见待定问题 1。

| 全局对象 | 首批覆盖 | 说明 |
| --- | --- | --- |
| `$done` | 全部 | 语义见上表。 |
| `$request` / `$response` / `$domain` / `$event` / `$argument` / `$script` | 全部 | `$script` = `{name, type, startTime, sessionID}`。 |
| `$httpClient` | `get/post/put/delete/head/options/patch(options, callback(error, response, data))`；选项包括 `url`、`headers`、`body`（字符串、对象自动转 JSON、TypedArray）、`timeout=5`、`policy`、`insecure`、`auto-redirect`（最多 10 次）、`auto-cookie`（只在本次执行内有效）、`binary-mode` | 经 `Router::connect` 发出，`policy` 必须是已有的策略或节点；不写时按规则分流，并标为 Sluice 自己的请求（`AppNames.internalClient`）。每次执行最多 20 个并发，正文上限 16 MB。不支持 `policy-descriptor`。 |
| `$persistentStore` | `read([key])` / `write(value, [key])`，只存字符串，写 `null` 表示删除 | 存在 `resource_cache::directory()` 旁边的 `script-store.json`，按 `script-path` 分隔不同脚本的数据，采用原子写入并合并短时间内的多次写入。单个键最大 1 MB，总量最大 16 MB。 |
| `$notification` | `post(title, subtitle, body, {url, action, text, sound, auto-dismiss})` | 内核不弹窗，而是通过 `/v1/events` 发出 `notification` 事件，并保留最近 50 条，可从 `GET /v1/scripts/notifications` 读取。应用用 `UNUserNotification` 弹出通知，同时写入通知条（`AppEvents`）。命令行内核只记日志。`media-url`/`media-base64` 第二阶段再做。 |
| `console` | `log/info/warn/error` | 写入内核日志，target 为 `script:<名称>`，日志页按此筛选。 |
| `setTimeout` / `clearTimeout` | 支持，最多 64 个待执行 | 仍受执行时限约束。 |
| 辅助 | `atob/btoa`、`TextEncoder/TextDecoder` | 社区脚本常用。 |
| `$utils` | `geoip`、`ipasn`、`ipaso`（有 ASN 库时）、`ungzip` | 第二阶段；数据库沿用 `Router` 已加载的那份。 |
| `$network` / `$environment` | `$network.wifi.ssid/bssid`、`v4/v6.primaryAddress`、`dns`；`$environment` = `{system:"macOS", "sluice-version", language}` | 第二阶段。只报告 Sluice 自己的版本，不报告 `surge-version`，不冒充其他客户端。 |
| `$surge` | `setSelectGroupPolicy`、`selectGroupDetails`、`setOutboundMode`、`retestGroup` | 第三阶段，直接调用 `Router`。`setEnhancedModeEnabled` 等需要 Helper 的操作返回 `false`。 |
| `$httpAPI` | 只读端点，以及切换策略组和出站模式 | 第三阶段，把 Surge 的路径翻译成 `/v1/*`，进程内调用，不经过网络。 |

Quantumult X（`$task`、`$prefs`、`$notify`）和 Loon（`$loon`）的 API 不提供。常见的跨客户端封装（Env.js 一类）检测到 `$httpClient` 存在且 `$loon` 不存在时，会按 Surge 的方式运行，这样就够用了。

#### Module

- **配置写法**：新增 `[Module]` 节，每行 `名称 = 路径或 URL, enabled=true, argument="policy=节点选择&count=3", update-interval=86400`。参数采用 URL 编码的 `键=值&键=值`。Surge 把 Module 存在应用设置里，Sluice 改为存在配置中，这样切换配置时启用的 Module 会一起变（见待定问题 5）。
- **叠加位置**：新增 `src/module.rs` 的 `apply(profile_text, modules) -> effective_text`。在 `Config::parse` 之前对文本做叠加，配置文件本身不改。远程 Module 经 `resource_cache` 缓存。应用的配置编辑器显示原文件；`GET /v1/modules` 返回每个 Module 的状态和它加入的行。
- **头部**：支持 `#!name`、`#!desc`、`#!system`（不是 `mac` 时跳过）、`#!arguments=名称:默认值,…`、`#!arguments-desc`、`#!requirement`（变量 `CORE_VERSION`、`SYSTEM`、`SYSTEM_VERSION`、`LANGUAGE`；条件不满足时跳过）。
- **参数替换**：`{{{名称}}}` 先替换成配置里的值，没有就用默认值，再解析各节。
- **合并规则**（与 Surge 一致）：
  - `[General]`：只允许改可移植的键（`profile_import.rs` 的 `PORTABLE_GENERAL` 再加 `scripting`），不能改监听口、`api-listen`、增强模式。值可以用 `%APPEND%`（追加）或 `%INSERT%`（插到最前）。
  - `[MITM]`：只能改 `hostname`，可以用 `%APPEND%`/`%INSERT%`；不能改 CA 和校验设置。
  - `[Rule]`、`[Script]`、`[URL Rewrite]`、`[Header Rewrite]`、`[Body Rewrite]`、`[Map Local]`、`[Host]`：这些行插到配置中同名节的最前面，所以 Module 的规则优先于配置的规则。
  - 禁止 `[Proxy]`、`[Proxy Group]`、`[Subscription]`、`[Module]` 等其他节。规则只能引用内置策略或配置中已有的策略组和节点。
  - Module 里的相对路径按 Module 的来源定位，复用 `absolute_reference`/`rebase_resources`。
- **出错处理**：运行时某个 Module 无效（下载失败且没有缓存、含禁止的节、引用了不存在的策略等）时，**只跳过这一个 Module**，配置照常加载，并在通知条显示原因。Module 的远程更新不应该让网络中断。导入时则严格检查，有问题就报错。

#### 导入映射（`profile_import.rs`）

| 来源 | 处理 |
| --- | --- |
| Surge `[Script]` | `reject_unimported_sections` 不再拒绝这一节。每行先用 `ScriptConfig::parse` 严格校验，然后原样保留。`script-path` 按来源改为绝对路径，与 `RULE-SET` 的处理相同。`type=generic`、`engine=webview` 和未知参数仍然报错。 |
| Surge `[Rule]` 中的 `SCRIPT,名称,策略` | 策略名和其他规则一样映射到本地策略组或节点，同时检查脚本名在 `[Script]` 中存在。 |
| Surge `[Host]` 中的 `script:名称` | 原样保留，检查脚本名存在。 |
| Surge 配置里的 `#!include` 或 Module 引用 | 不出现在配置中，所以不转换。`.sgmodule` 文件走单独的“导入 Module”入口（以 `#!name=` 识别），写成一条 `[Module]` 行。 |
| 原生配置（含 `[Subscription]` 或 `api-listen`） | 照旧直接交给 `Config::parse`，解析器支持这两节后就能通过。 |
| Clash/mihomo 的 `script:` 和 `SCRIPT` 规则（Python/Starlark） | 继续拒绝，引擎和语义都不同。 |
| Loon `[Script]` / `[Plugin]`、Quantumult X 的 `rewrite_local` 脚本 | 第四阶段再考虑转换（见待定问题 15）。 |

`config.rs` 中拒绝 `[Script]`、`[Module]` 的测试，以及 `profile_import.rs` 中拒绝 cron 脚本的测试，要随实现同步修改。

#### 分阶段计划

| 阶段 | 内容 | 完成标准 |
| --- | --- | --- |
| 0. 验证 | 引入 `rquickjs`，测量内核和 NE 的体积与常驻内存；在 `staticlib` 下编译进 `SluiceTunnel`；验证中断和内存上限。 | NE 内同时有 20 个脚本时，内存仍在系统限制以内；死循环脚本在时限内被终止，进程不崩溃。 |
| 1. HTTP 脚本 | ScriptHost、`[Script]` 解析、`http-request`/`http-response`、`$done`/`$request`/`$response`/`$argument`/`$script`/`console`/`setTimeout`/`$persistentStore`/`$httpClient`、`binary-body-mode`、`full-header-mode`，请求记录里的脚本信息，`GET /v1/scripts`，导入时放行这两类脚本。 | 导入含这两类脚本的 Surge 配置能成功并生效；其他类型仍然报错。 |
| 2. 其余脚本类型 | `rule`、`dns`、`event`、`cron`，`$notification` 与应用通知，`$utils`、`$network`、`$environment`，手动执行端点。 | 六种类型都能导入；拒绝 `[Script]` 的逻辑只剩 `generic` 和 `webview`。 |
| 3. Module 与界面 | `[Module]`、`.sgmodule` 导入、`GET /v1/modules`；应用新增“脚本”页（列出脚本，显示类型、匹配条件或 cron、上次执行的耗时和错误、开关）和 Module 列表（启用和参数编辑），命令面板加“运行 cron 脚本”；`$surge`、`$httpAPI` 子集。 | 用户能在应用中安装、启用并配置 Module；第 7 节写好用法；第 10 节表格更新。 |
| 4. 可选 | root 后端改为独立的非特权子进程执行脚本、Loon/QX 转换、brotli、`media-url` 通知。 | 视待定问题的结论而定。 |

#### 测试方案

- **内核单元测试**（`cargo test`）：`ScriptConfig` 的默认值和错误；按表驱动测试 `$done` 的各种返回（`url`/`headers`/`body`/`response`/`abort`/`{}`/重复调用/抛异常）；死循环和内存炸弹（应被中断，之后 Runtime 重建，下一次执行正常）；`$persistentStore` 的持久化、作用域和上限；cron 使用固定时钟计算下次触发时间；Module 合并的金样测试（`%APPEND%`/`%INSERT%`、插入顺序、`{{{arg}}}`、禁止的节和键、引用不存在的策略时整个 Module 被跳过、`#!system`/`#!requirement`）；导入测试（Surge 的 `[Script]` 与 `SCRIPT` 规则、`script:` Host、相对路径改写、`generic`/`webview` 被拒绝）。
- **集成测试**：沿用 `mitm.rs` 测试中的本地 origin 夹具，覆盖请求脚本改头和改 URL、模拟响应、`abort`、响应脚本改 gzip 正文、超出 `max-size` 时跳过、`$httpClient` 经 DIRECT 访问本地服务、访问控制 API 被拒绝；`router.rs` 测试规则脚本命中、不命中、超时后落到下一条规则、`dnsResult`；`dns.rs` 测试脚本返回地址、上游或 `{}`，以及 ttl 缓存；并发压测（2 个工作线程、200 个请求，队列满时放行并加注）。
- **兼容样例**：在 `tests/fixtures/scripts/` 放自己编写的样例脚本，覆盖社区脚本的常见写法（Env.js 式的客户端检测、回调嵌套、JSON 改写、存储读写）。不复制第三方脚本。
- **应用测试**（`swift test`）：`LiveAPI` 解码 `notification` 事件，脚本页和 Module 列表的视图模型。
- **手工验证**：实现后在 `docs/test-matrix.md` 增加用例：NE 和 Helper 后端下执行脚本、应用退出时的通知缓冲、睡眠唤醒后的 cron、远程脚本更新后的提示。

#### 待定问题

1. `$sluice` 原生接口在哪个阶段提供、首批包含哪些能力（策略选择、出站模式、出口守护状态、请求记录、规则测试），以及兼容接口是否只做成它的一层封装。
2. `$httpClient` 是否允许访问回环地址和局域网？建议默认拒绝回环地址和控制 API，允许局域网。是否要提供 `[General]` 开关？
3. root 后端（Helper）在第一阶段就在进程内执行 QuickJS，还是要等子进程隔离做完才开放？NE 中没有办法做进程隔离，只能依靠内存和时限限制。
4. `engine=webview` 的脚本是拒绝导入（建议），还是用 QuickJS 尽量执行（缺少 `fetch`、`crypto.subtle` 时会在运行时出错）？
5. Module 存在配置里（建议，便于移植），还是像 Surge 那样存在设备级设置里，对所有配置生效？
6. 运行时 Module 无效时只跳过这个 Module（建议），还是让整个重载失败？
7. 多个 Module 都插到最前面时的相对顺序：按 `[Module]` 中的书写顺序，排在前面的优先（建议）。需要和 Surge 的实际行为核对。
8. 静态重写和脚本的先后：建议请求方向先 URL 重写/Map Local，再请求脚本，再 Header/Body 重写；响应方向先响应脚本，再 Header/Body 重写。需要和 Surge 核对。
9. 默认 `max-size`：Surge Mac 是 10 MB，iOS 是 1 MB。NE 内存紧张，建议 Sluice 统一默认 1 MB，可以调大，硬上限 16 MB。
10. 规则脚本在建立连接的路径上，默认 5 秒超时会直接拖慢连接。是否为 `rule` 类型单独设更短的默认值（例如 1 秒）？
11. 远程脚本内容变化时是像 Surge 那样静默更新，还是在应用里确认后才启用新版本？
12. `$httpAPI` 和 `$surge` 的翻译范围：哪些 Surge 端点值得映射，写操作开放到什么程度。
13. 应用没有运行时，`$notification` 只保留最近 50 条，应用启动后补发。是否也要在内核侧调用 `osascript` 或 NE 的通知接口？
14. 依赖与体积：`rquickjs` 需要编译 C 代码；它是否会影响 `scripts/ci/` 的安全检查和 `cargo clippy -D warnings`，要在阶段 0 确认。
15. Loon 的 `[Script]`/`[Plugin]` 和 Quantumult X 的脚本重写是否纳入导入范围，排在哪个阶段。
