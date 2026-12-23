# 对照 Surge

Sluice 的代理功能与 Surge Mac 的逐项对照：各自怎样、差在哪、值不值得做。Surge 一栏取自官方手册（`manual.nssurge.com`，2026-12-22 查阅，手册覆盖到 Mac 6.13），Sluice 一栏按源码核对，括号里是位置。

<!-- toc -->
- [1. 怎么取舍](#1-怎么取舍)
- [2. 节点与协议](#2-节点与协议)
- [3. 策略组](#3-策略组)
- [4. 规则与规则集](#4-规则与规则集)
- [5. DNS](#5-dns)
- [6. 重写、解密与脚本](#6-重写解密与脚本)
- [7. 模块与配置](#7-模块与配置)
- [8. 接管、网关与局域网](#8-接管网关与局域网)
- [9. 控制接口、命令行与面板](#9-控制接口命令行与面板)
- [10. 还缺的，按价值排序](#10-还缺的按价值排序)
<!-- /toc -->

## 1. 怎么取舍

- Surge 只作参考（`architecture.md` 第 0 节）。优先补“常见配置会直接写到、缺了会报错或静默出错”的；同类能力换个写法的，只在会被导入的地方兼容。
- 会被导入的只有四处：订阅和粘贴的节点、远程规则集、模块、用户手写的配置。整份 Surge 配置不导入，只取节点，所以策略组和 `[General]` 的写法不求兼容。
- 用户已定不做的见 `development.md`“已定不做”，这里标“已定不做”，不再讨论。
- 结论：**有** 两边都有；**已补** 这次对照时补上；**待做** 有价值但还没做，排在第 10 节；**不做** 写明理由。

## 2. 节点与协议

Surge 的节点行在 `src/config/surge.rs` 换成 Sluice 的写法，其余代码只认一种写法。

| 项目 | Surge | Sluice | 差距与价值 | 结论 |
| --- | --- | --- | --- | --- |
| 协议种类 | HTTP(S)、HTTP/2 CONNECT、SOCKS5(-TLS)、SS、Snell 1–6、VMess、VLESS、Trojan、TUIC v4/v5、Hysteria 2、MASQUE、AnyTLS、Trust Tunnel、SSH、WireGuard、Tailscale、外部程序 | 除 Snell 6、TUIC v4、Tailscale 外都有，另有 SSR、Hysteria 1、Juicity、mieru（`config/proxy.rs` 的 `take_definition`） | TUIC v4 已被 v5 取代，Snell 6 只有 Surge 自家服务端 | 有；Tailscale 已定不做；TUIC v4、Snell 6 不做，导入时说明原因 |
| 不写名字的用户名和密码 | `http, 主机, 端口, 用户, 密码` | `surge.rs` 的 `named_credentials` | 原来整条报错，节点丢失。机场和自建都常见 | 已补 |
| `h2-connect` | HTTP/2 CONNECT 的类型名 | 本名 `http2`，两者都认 | 原来不认识，节点丢失 | 已补 |
| `udp-relay` | SS、SOCKS5 默认关，须写明 | 默认开；写 `udp-relay=false` 则关 | 服务器不支持 UDP 而订阅没写时，UDP 会超时而不是被拒。Sluice 对各种来源统一默认开，不为一种来源改 | 有，默认值不同 |
| `udp-port` | SS、Snell 的 UDP 可走另一端口 | 只有 Snell 有（`proxy/snell.rs`）；SS 忽略并在订阅里说明 | 只影响 SS 叠加 ShadowTLS 时的 UDP | 待做 |
| ShadowTLS | v2、v3，可套在多数 TCP 协议外 | v3，套 SS 和 Snell | Snell 套 ShadowTLS 是手册的示例写法，原来丢掉外层、节点连不上。v2 已被 v3 取代；套在 TLS 协议外没有意义 | 已补 Snell；v2 不做；其他协议遇到时跳过节点 |
| Hysteria 2 | `download-bandwidth`、`salamander-password`、`gecko-password`、端口跳跃 | 带宽、Salamander、端口跳跃都有 | Salamander 的写法不同，原来被忽略、节点连不上。Gecko 混淆只有新版服务端有 | 已补前两个；Gecko 待需求，遇到时跳过节点 |
| VMess、Trojan 的 `ws-http-upgrade` | HTTPUpgrade 传输 | 本名 `http-upgrade`，两者都认 | 原来按普通 WebSocket 连，失败 | 已补 |
| VMess 旧头部 | 不写 `vmess-aead` 时用旧头部 | 不写时用 AEAD，旧头部要写 `alter-id` | 现在的服务端都要求 AEAD，按 Surge 的缺省反而连不上 | 不跟随 |
| VLESS | Vision、REALITY、XHTTP、VLESS Encryption | 前三项有 | 加密是新功能，忽略它等于连不上 | Encryption 待做；遇到时跳过节点 |
| `sni=off` | 不发送 SNI | TLS、Hysteria 2、TUIC 都支持（`transport.rs` 的 `sni_off`） | 原来把 `off` 当成域名发出去 | 已补 |
| `server-cert-fingerprint-sha256` | 固定服务器证书，取代常规校验 | 相同，写法一致；另认 Clash 的 `fingerprint`、分享链接的 `pinSHA256` 与 `pcs`（`proxy/server_check.rs`；VMess、TUIC、Hysteria 1、HTTPS 链接同样认，其他写法的固定参数或没有 TLS 的节点则跳过）。只比对服务器自己的证书，不比对签发者 | 自签证书的 Hysteria 2、TUIC 常用。指纹不符一律拒绝，同时写了 `skip-cert-verify` 也不放宽；握手签名照常校验 | 已补 |
| `server-cert-verify-name` | 用另一个名字校验证书 | 相同；写了 `skip-cert-verify` 时不起作用 | — | 已补 |
| `client-cert`、`ech-config` | 客户端证书、ECH | 没有；遇到时跳过节点，节点页的订阅行写跳过数量，检查器写原因和节点名 | 少见；忽略会连不上或暴露 SNI | 待需求 |
| `client-fingerprint` | 复刻 Safari 26、Chromium 155 的 ClientHello | `none` 或近似 Chrome（`transport.rs` 的 `tls_crypto_provider`） | `chromium-*` 按近似 Chrome 处理。逐字节复刻要换 TLS 库 | 不做 |
| `alpn` | 逗号分隔 | 竖线分隔，两者都认 | 写法 | 已补 |
| `block-quic` | `auto`、`on`、`off`、`adaptive`，缺省自动判断；另有全局开关 | `true`、`false`，缺省不拦（`NodeEgress`） | 写法已兼容。自适应可省去手动判断，但会让每个域名的首个 QUIC 请求失败一次 | 写法已补；自动判断待做 |
| `underlying-proxy` | 经另一节点或策略组连接 | 链路（`relay`），或订阅里的前置节点（`subscription.rs` 的 `dialers_of`） | 原来被忽略，节点绕过前置直接从本机连出去 | 已补：前置是同一来源的节点时变成链路，是策略组时跳过并说明 |
| `interface`、`allow-other-interface`、`dns-follow-interface` | 固定网卡 | 相同（`direct.rs`） | — | 有；VPN 重连后路由丢失已修 |
| `test-url`、`test-timeout`、`test-udp` | 每个节点自己的测试地址 | 测试地址写在策略组上（`GroupDef`） | 换了位置，能力相当 | 不做，忽略并说明 |
| `ip-version`、`tfo`、`tos`、`ecn`、`hybrid` | 连接细节 | 没有；忽略并说明。IPv4、IPv6 同时尝试（`util.rs`） | 只影响性能 | 不做 |
| `headers`、`max-streams`、`always-use-connect` | HTTP 代理的细节 | 没有 | 少见 | 待需求 |
| WireGuard | `[WireGuard 名称]` 段，多个对端，可当服务器 | 写在节点行上，一个对端（`proxy/wireguard.rs`） | 换写法；多对端和服务器属于组网 | 导入 `section-name` 待做，现在跳过并说明；其余不做 |
| 外部程序 | `external` | 相同，另限制只能在本机配置里写（`external.rs`） | — | 有 |
| 行尾注释 | 空格后 `//`、`#`、`;` | 节点和规则行认 ` //` 和 ` #!` | 原来并进最后一个值，密码因此出错。`HK #1` 这类名字很常见，所以不认 ` #` | 已补 ` //` |
| `[Keystore]` | 集中存放证书和私钥 | SSH 私钥写路径 | 换写法 | 不做 |

## 3. 策略组

| 项目 | Surge | Sluice | 差距与价值 | 结论 |
| --- | --- | --- | --- | --- |
| 类型 | select、url-test、fallback、load-balance、smart、subnet | 相同，另有 relay（`config/group.rs` 的 `GroupKind`） | — | 有 |
| url-test 比较什么 | 复用连接上第二次请求的耗时 | 相同，另可选首次响应（`LatencyMetric`） | — | 有 |
| 换网后重测 | 网络变化使结果失效 | 唤醒和清醒时换网都重建并重测（`reload.rs` 的 `renew_on_network`）；旧地址上的连接在新会话就绪后才关，应用重连不会回到旧会话 | 原来清醒时换网要等到下个测试周期 | 已补 |
| `timeout`（按延迟过滤） | 超过即视为不可用 | 没有 | fallback 里“太慢就换”有用，但 url-test 和 smart 已覆盖多数情况 | 待做 |
| `evaluate-before-use` | 首次使用前等测试完 | 没有；内核启动后立即测试用得到的组（`router/health.rs`） | 只差启动后几秒 | 不做 |
| `persistent` | 按目标域名固定节点 | 相同，另有三种策略（`BalanceStrategy`） | — | 有 |
| smart 按站点记忆 | 按注册域名，部分大站合并；另测大文件速度 | 按站点记忆和失败惩罚（`policy.rs`） | 登录跨域名的站可能从两个出口出去；出口守护已专门处理 ChatGPT、Claude、Gemini | 不做 |
| `policy-priority` | 节点权重 | 相同 | — | 有 |
| subnet 条件 | SSID、BSSID、ROUTER、TYPE、MCCMNC | 前四种，另有 `IP-CIDR`（`policy.rs` 的 `validate_condition`） | MCCMNC 只对蜂窝网络有意义 | 有 |
| 引入成员 | `policy-path`、`include-all-proxies`、`include-other-group`、改名和改参数 | `use=`、`use=*`、按名称、类型、地区筛选；来源统一在 `[Subscription]` | `include-other-group` 可用嵌套组代替 | 不做 |
| 组级 `underlying-proxy` | 整组经一个前置 | 用链路 | 订阅节点很多时，逐个建链路不现实 | 待做 |
| 临时指定、临时避开 | 自动组可手动指定或避开某节点 | 自动组不能手选（`router/groups.rs` 的 `select`） | 节点能通但慢时有用；现在要改配置 | 待做 |
| `hidden`、`category`、`icon-url`、`no-alert` | 只影响显示 | 应用自己管理分组和图标 | — | 不做 |

## 4. 规则与规则集

| 项目 | Surge | Sluice | 差距与价值 | 结论 |
| --- | --- | --- | --- | --- |
| DOMAIN、-SUFFIX、-KEYWORD、-WILDCARD、DOMAIN-SET | 有 | 有，另有正则和 GEOSITE（`rule.rs` 的 `Matcher`） | 通配符不支持 `[…]` 字符组，少见 | 有 |
| IP-CIDR、IP-CIDR6 | 可写单个地址；分别比较首个 IPv4、IPv6 | 相同（`Cidr::parse_or_host`、`router/rules.rs` 的 `Addresses`） | 原来单个地址报错；双栈域名拿先回来的那个地址比较，同一域名会时而命中时而不中 | 已补 |
| GEOIP、IP-ASN | 有，另可写 `UNKNOWN` | 有；没有数据库时提示 | `UNKNOWN` 是新写法，少见 | 不做 |
| PROCESS-NAME | 名称、通配符、完整路径、`/…/` 整个应用 | 相同（`Matcher::ProcessPattern`），另有正则、路径、应用标识符 | 原来后三种静默不命中，公开规则集里常见 | 已补 |
| `include-children` | 连同应用启动的子进程 | 没有；`PROCESS-BUNDLE` 覆盖应用包内的程序 | 编辑器启动的 `git`、`node` 不算在内。出口守护已有这种归属判断 | 待做 |
| PROTOCOL | HTTP、HTTPS、TCP、UDP、QUIC、STUN、DoH 等 | 前六种和 ICMP | STUN 常用来防止真实地址泄漏，原来报错。DoH 等只匹配自己发出的查询 | STUN 已补；其余不做 |
| HOSTNAME-TYPE、SUBNET | 有 | 有 | 原来报错 | 已补 |
| DEST-PORT、SRC-PORT、IN-PORT、SRC-IP | 有 | 有 | — | 有 |
| MAC-ADDRESS | 按局域网设备 | 没有 | 只对网关模式有用，可用 SRC-IP 加路由器固定地址代替 | 待需求 |
| USER-AGENT、DEVICE-NAME | 有 | 没有 | — | 已定不做 |
| URL-REGEX | 有；含逗号时加引号 | 相同（`rule.rs` 的 `split_top`） | 原来不认引号，逗号后面的部分被当成策略 | 已补 |
| AND、OR、NOT、SCRIPT | 有 | 有 | — | 有 |
| `RULE-SET,LAN`、`SYSTEM` | 内置 | 内置（`ruleset/builtin.rs`）；旁边有同名文件时用文件 | 原来当成文件名，读不到 | 已补 |
| `[Ruleset 名称]` | 写在配置里的规则集，可嵌套 8 层，模块可追加 | 相同（`ruleset/inline.rs`）；段内可引用其他段、文件和地址，互相包含时报错并指出是哪几段；`[Host]` 的 `RULE-SET:名称` 也可用 | 写错的行 Surge 跳过，Sluice 指出行号（模块里的只跳过该行） | 已补 |
| 外部规则集 | 下载、缓存、逐条选项、行尾注释 | 相同，另支持 sing-box 和 mihomo 的二进制格式（`ruleset.rs`） | 行尾注释原来并进域名，静默不命中。不支持的行原来只写日志 | 已补：检查器显示不支持的行数 |
| 每个规则集的 `update-interval` | 有 | 只有全局的 `rule-set-update-interval` | 少见 | 不做，提示该选项未生效 |
| `no-resolve` | 有 | 有；行尾注释不再让它失效 | — | 有 |
| `extended-matching` | 另比较 SNI 和 Host | 打开嗅探后始终比较（`sniff-tls` 等） | 开关位置不同 | 有 |
| FINAL 的 `dns-failed` | 解析失败时才用 FINAL，否则报错 | 解析失败就继续往下，直到 FINAL | Sluice 始终如此 | 有 |
| `pre-matching` | 提前到 DNS 和握手阶段拒绝，优先级最高 | 没有；按书写顺序，隧道在握手前拒绝（`tun.rs`） | 省开销，不改变多数配置的结果 | 不做，提示该选项未生效 |
| REJECT 的变体 | DROP 静默丢弃、TINYGIF、NO-DROP，频繁时自动转 DROP | DROP 相同（`router.rs` 的 `REJECT_DROP`）：TUN 不应答握手和 UDP，HTTP、SOCKS 不回复，TCP 等 20 秒后才拒绝，同时最多等 256 条、超出立即拒绝；NO-DROP、TINYGIF 按 REJECT | 有的程序被拒后立刻重试，DROP 能压住。Sluice 从不自动把 REJECT 转成 DROP，所以 NO-DROP 与 REJECT 相同 | 已补 |
| `notification-text`、`always-capture` | 命中时通知、强制抓包 | 没有 | 调试用，面板可按规则筛选 | 不做，提示该选项未生效 |
| 不认识的选项 | 静默忽略 | 规则照常生效，发一条通知（`rule.option_ignored`） | 写错的 `no-resolve` 会让域名被解析，必须让人知道 | 已补 |

## 5. DNS

| 项目 | Surge | Sluice | 差距与价值 | 结论 |
| --- | --- | --- | --- | --- |
| 普通、DoH、DoH3、DoQ、DoT | 有 | 有（`dns/upstream.rs` 的 `Server`） | — | 有 |
| `tcp://` | 不加密的 TCP 查询 | 没有，报错 | 少见，有加密方式可用 | 不做 |
| `dns-server` 带端口或加密地址 | 有；加密地址自动移到加密一栏 | 有（`dns.rs` 的 `plain_servers`） | 原来检查能过、系统代理能用，但增强模式拒绝启动 | 已补 |
| `dns-server = system, 地址` | 两者都问 | 去掉 `system`，只问写明的 | 跟随会把现有配置的查询多发给网络运营商 | 不跟随 |
| `encrypted-dns-follow-outbound-mode` | 有 | 有，另可按 `[DNS Rule]` 指定出口 | — | 有 |
| 跳过加密 DNS 的证书校验 | 有 | 没有 | 不安全 | 不做 |
| `[Host]` 地址、通配符、`server:`、`script:` | 有 | 有（`dns/hosts.rs`）；完整名字先于通配符；名字带端口、路径或无法识别的规则集时跳过该行并发通知（`host.line_ignored`） | Surge 按书写顺序 | 有 |
| `[Host]` 别名 | `a = b`，可带 `server:` | 相同（`HostValue::Alias`） | 原来报错，模块常用 | 已补 |
| `[Host]` 里的规则集 | `DOMAIN-SET:`、`RULE-SET:` | 指定服务器时变成 DNS 规则（`config.rs`） | 原来当成域名，静默不生效 | 已补 |
| `/etc/hosts` | 默认读取 | 没有 | 开发者常改它；增强模式下系统仍先读它，只差系统代理模式 | 待做 |
| `use-local-host-item-for-proxy` | 用 `[Host]` 的地址去连代理 | 没有，代理按域名连 | 少见 | 不做 |
| fake IP、`always-real-ip`、`hijack-dns` | 有 | 有（`dns.rs` 的 `FakeDns`） | `always-real-ip` 不支持 `-` 排除 | 有 |
| SVCB、HTTPS 记录 | 默认拒绝，迫使改查 A 记录 | 回答无记录 | 原来转发真实记录，其中的地址让应用绕过 fake IP，域名规则不命中 | 已补 |
| `use-application-dns.net` | 回答不存在，让 Firefox 关掉自带的 DoH | 没有 | Firefox 用系统 DNS 时才有意义；它自带的 DoH 仍经隧道 | 待做 |
| 按网络换 DNS | `[SSID Setting]` 的 `dns-server` | `[Network DNS]` | 换写法 | 有 |

## 6. 重写、解密与脚本

| 项目 | Surge | Sluice | 差距与价值 | 结论 |
| --- | --- | --- | --- | --- |
| URL 重写 | `header`、302、307、`reject`；不写类型即 `header` | 相同，另有四种空应答（`rewrite.rs`） | — | 已补 |
| 头重写 | 增、删、替换、正则替换 | 同左 | — | 已补 |
| 正文重写 | 正则，可连写多组；jq | 同左；jq 在脚本子进程里运行，限 1 秒和 512 MB；正则替换的结果限 32 MB，超出则原样放行 | 网络扩展后端没有子进程，jq 不生效 | 已补 |
| Map Local | 选项用空格分隔；`file`、`text`、`tiny-gif`、`base64`；缺省 `file` | 空格和逗号都认（`map_local.rs`） | 只有一个选项的行按旧含义当文本，Surge 当文件 | 已补 |
| 解密主机列表 | 通配符、排除、`:端口`、`:0`、`<ip-address>` 等 | 相同（`mitm.rs` 的 `HostPat`）；排除不分先后 | `:0` 和尖括号写法原来不匹配任何主机 | 已补 |
| 证书 | p12、钥匙串条目、指定主机用自己的证书 | p12 或证书加私钥 | 调试自己的应用时才需要自带证书 | 不做 |
| `client-source-address` | 只解密部分设备 | 没有 | 只对网关模式有用 | 待需求 |
| 解密 HTTP/3 | 拦掉 QUIC，迫使改用 TCP | 可直接解密（`mitm/http3.rs`） | Sluice 更多 | 有 |
| 脚本类型 | http-request、http-response、rule、dns、event、cron、generic | 除 generic 外都有（`script/config.rs`） | — | 有；generic、WebView 引擎已定不做 |

## 7. 模块与配置

| 项目 | Surge | Sluice | 差距与价值 | 结论 |
| --- | --- | --- | --- | --- |
| 模块语法、参数、平台限制 | 有 | 有（`module.rs`） | — | 有 |
| 模块里不支持的段 | — | 略去该段并说明，其余生效 | 原来带 `[Panel]` 的模块整个被拒 | 已补 |
| 模块改 `[MITM]` 的其他选项 | `h2`、`skip-server-cert-verify` 等 | 只能改 `hostname` | 不让外来文件放宽校验 | 不做 |
| 托管配置 | 整份由远程更新 | 订阅只取节点；分流用模板 | 产品定位 | 不做 |
| `#!include` | 分文件 | 没有 | — | 已定不做 |
| `#!REQUIREMENT` 行条件 | 按版本和平台启用某行 | 没有；当成注释 | 放在行首时整行被略过，放在行尾时照常生效 | 不做 |
| `[SSID Setting]` 的 `suspend` | 在某网络上暂停 | 没有；可用 subnet 组选直连 | 增强模式仍接管，但流量直连 | 不做 |
| `skip-proxy` | 写入系统代理的例外 | 保留系统里已有的例外，另加本机和局域网（`SystemProxy.swift`） | 想多加例外时在系统设置里加 | 不做 |

## 8. 接管、网关与局域网

| 项目 | Surge | Sluice | 差距与价值 | 结论 |
| --- | --- | --- | --- | --- |
| 增强模式 | 系统扩展 | 辅助程序或系统扩展（`architecture.md` 第 6 节） | — | 有 |
| VIF Lockdown（测试版） | 用拒绝路由挡住，绑定网卡的程序仍能绕过 | pf 断网保护，绑定网卡也拦（`KillSwitch.swift`） | Sluice 更严 | 有 |
| `tun-included-routes`、`tun-excluded-routes` | 有 | 有（`sysnet.rs` 的 `RoutePlan`） | 换网后排除的地址不可达，已修 | 有 |
| IPv6 | 开关和三种模式 | 自动跟随网络 | — | 有 |
| `icmp-forwarding` | 可关，防止 ping 泄漏地址 | 按规则决定，`PROTOCOL,ICMP,REJECT` 即可关掉（`icmp.rs`） | — | 有 |
| `udp-policy-not-supported-behaviour` | 缺省 REJECT，可改 DIRECT | 始终拒绝 | 直连会泄漏真实地址 | 不做 |
| 网关模式 | 有；设备列表、DHCP、IPv6 RA、UDP 快速路径 | IP 转发和 DNS（`main.rs`、`sysnet/forwarding.rs`） | — | 有；DHCP 已定不做，其余待需求 |
| 局域网限制 | 只接受同网段，默认开 | `lan-allowed-ips`、`lan-auth`（`inbound.rs`） | 写法不同 | 有 |
| 多个监听地址 | 逗号分隔 | HTTP、SOCKS5 各一个 | 少见 | 不做 |
| SOCKS5 UDP | 有 | 有（`inbound/socks_udp.rs`） | — | 有 |
| 端口转发 | 监听本机端口，经策略转到目标 | 没有 | 连数据库等场景，SSH 自己能做 | 待需求 |
| `[IP Rewrite]` | 按地址拒绝或丢弃包 | 用规则 | — | 不做 |
| 内置 Snell、MTProto 服务器 | 有 | 没有 | 不是客户端的事 | 不做 |
| Ponte、远程管理 | 有 | 没有 | — | 已定不做 |

## 9. 控制接口、命令行与面板

| 项目 | Surge | Sluice | 差距与价值 | 结论 |
| --- | --- | --- | --- | --- |
| HTTP API | 开关、策略、请求、配置、模块、脚本、DNS、设备 | 对应的都有，路径不同（`api/routes.rs`）；只供本机应用使用 | 第三方面板不能直接用 | 不求兼容 |
| Prometheus、网页面板、MCP | 有 | 没有 | 常驻网关才需要 | 待需求 |
| 命令行 | `surge-cli`，可操作运行中的程序 | `sluice check`、`route`、`probe` 等离线命令（`cli.rs`）；运行中的操作用 `sluice://` 链接 | — | 不做 |
| 规则解释 | `rule explain` | 路由追踪（`router/trace.rs`） | — | 有 |
| 临时规则 | 立即生效，退出即失效 | 没有；从请求添加规则，可撤销 | 撤销已覆盖 | 不做 |
| 抓包会话 | 存到磁盘，可限时限量 | 内存中保留（面板） | 见质量整改第 3 步 | 面板另做 |
| 信息面板 `[Panel]` | 有 | 没有 | — | 已定不做 |

## 10. 还缺的，按价值排序

1. 组级前置（整组经一个节点）；自动组临时指定或避开某节点。
2. SS 的 `udp-port`、WireGuard 的 `section-name`、VLESS Encryption。
3. `include-children`；`/etc/hosts`；`use-application-dns.net`。
4. fallback 的 `timeout`；`block-quic` 自动判断。
