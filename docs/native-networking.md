# 原生网络功能与验证边界

所有新增出站在 Rust 进程内实现，没有依赖外置代理内核。以下是 Sluice 自己的配置语法，不代表兼容其他客户端的所有同名参数。

## 协议与链式能力

| 协议 | TCP | UDP | 后续跳需要的通道 | 当前限制 |
| --- | --- | --- | --- | --- |
| SOCKS5 / SOCKS5-TLS | 支持 | UDP ASSOCIATE | TCP 控制连接及 UDP 数据通道 | 服务端须开放 UDP relay |
| HTTP(S) / HTTP2 CONNECT | 支持 | 无 | TCP | 标准 CONNECT 没有 UDP 功能 |
| SSH | direct-tcpip | 无 | TCP | 校验 SHA256 主机指纹或 known_hosts，不自动接受未知主机 |
| Shadowsocks | 支持 | 支持 | 分别使用 TCP / UDP | SIP004 AEAD 与已有插件范围 |
| Trojan / VLESS / VMess / AnyTLS | 支持 | 使用各自流式 UDP 协议 | TCP | 保留各协议已有的目标地址、UDP 开关限制 |
| Hysteria2 | 支持 | 支持 | UDP | 后续跳目前不能使用端口跳跃；单独/入口节点保留端口跳跃 |
| TUIC v5 | 支持 | 原生 datagram 或 QUIC stream | UDP | ALPN h3，UUID + TLS exporter 认证；未实现拥塞控制参数切换 |
| WireGuard | 支持 | 支持 | UDP | BoringTun + 进程内 IP 栈；支持 ICMP Echo；显式指定每个 IP 家族的本地地址 |
| Snell | v1–v4 | v3/v4 | TCP | 支持 http/tls obfs；version=5 使用服务端 v4 兼容模式，无连接池复用 |
| TrustTunnel | 支持 | HTTP/2 `_udp2` | TCP | 未实现 QUIC 和 ICMP 通道 |
| MASQUE | CONNECT-IP 内的 TCP | CONNECT-IP 内的 UDP | TCP / TLS / HTTP2 | RFC 9484 + DATAGRAM Capsule；固定地址须获服务端分配；无 HTTP/3、Cloudflare mTLS 或动态地址采用 |

`relay` 最多 16 跳，按顺序建立嵌套通道。TCP 协议可承载后续 TCP 握手，支持 UDP 的通道可承载后续 QUIC/WireGuard。SOCKS5 的 UDP 后续跳需要同时建立 TCP 控制路径和 UDP 路径。任何必需通道不可用都会报错，不会绕过链路直连目标。例如 `HTTP → TUIC` 缺少 UDP 通道，会失败；`Shadowsocks → TUIC → SSH` 可以建立所需通道。

```ini
[Proxy]
H2 = http2,h2.example,443,username=user,password=secret
SSH = ssh,ssh.example,22,username=user,private-key=keys/id_ed25519,host-key=SHA256:REPLACE
TUIC = tuic,tuic.example,443,uuid=11111111-1111-1111-1111-111111111111,password=secret
WG = wireguard,wg.example,51820,private-key=BASE64_32_BYTES,public-key=BASE64_32_BYTES,local-address=10.7.0.2/32|fd00:7::2/128
Snell = snell,snell.example,443,psk=secret,version=4,obfs=tls,obfs-host=www.bing.com
Trust = trust-tunnel,trust.example,443,username=user,password=secret
Masque = masque,masque.example,443,path=/connect-ip,local-address=10.8.0.2/32,username=user,password=secret

[Proxy Group]
Chain = relay,TUIC,SSH
Pool = load-balance,H2,SSH,persistent=true
```

WireGuard 可选 `preshared-key`、`reserved=0|0|0`、`keepalive=25`、`mtu=1420`。TUIC 可设 `udp-relay-mode=native|quic`。SSH 私钥和 known-hosts 的相对路径按配置目录解析。TLS 默认校验证书，`skip-cert-verify=true` 仅用于明确接受的测试环境。Clash YAML 和原生配置可导入新增节点，TUIC 分享链接也可导入；并非支持每种协议的所有分享格式。

Tailscale 的注册、控制面、节点发现与 DERP 仍未实现；普通 WireGuard 配置不能代替 Tailscale 登录。

## Network Extension

默认仍使用 helper 后端。包含系统扩展的应用可配置：

```ini
[General]
enhanced-mode = true
enhanced-backend = network-extension
tun-mtu = 1500
tun-excluded-routes = 10.0.0.0/8, 192.168.0.0/16
```

`NETWORK_EXTENSION=1 scripts/build-app.sh` 构建 Rust staticlib 和 Swift provider，放入 `Contents/Library/SystemExtensions/dev.sluice.Sluice.Tunnel.systemextension`。发布时还需要 `SIGN_IDENTITY`、`TEAM_ID`、`TUNNEL_PROVISIONING_PROFILE` 和 `APP_PROVISIONING_PROFILE`，证书与配置文件必须包含相应 Network Extension/System Extension 能力。普通临时签名只能用于构建检查，不能证明系统可批准扩展。

Provider 管理 NE 路由和 DNS，使用有长度前缀的 Unix socket 桥接 IP 数据。睡眠会停止 Rust runtime，唤醒或物理 Wi-Fi/以太网路径变化后重建；重建前读取物理服务 DNS，避免将自身 fake DNS 当作上游。重新打开应用会识别已连接的 provider。`includeAllNetworks=false`、`enforceRoutes=false` 允许系统按其他 VPN 和排除路由共同选路，不保证任意 VPN 组合都可同时激活。后端、MTU、DNS 与路由设置变化需要重启。

ICMP 当前转发 IPv4/IPv6 Echo，经 DIRECT 使用内核 ping socket，经 WireGuard 使用真实隧道 IP 包；WireGuard 也可作为链路 ICMP 出口。其他 TCP/UDP 协议不伪造 ping 成功，不支持的 ICMP 类型暂丢弃。

## 策略、HTTP 和 DNS

`persistent=true` 使用目标主机与节点名的稳定哈希，节点顺序变化不会重新分配目标；失败节点会从候选池排除，全部失败时重新尝试完整池。

```ini
[General]
always-real-ip = *.lan, game.example

[Map Local]
^https://example\.com/api/status data-type=text, data="ready", status-code=200, header="Content-Type:text/plain"
^https://example\.com/api/config data-type=file, data=responses/config.json
^https://example\.com/icon data-type=base64, data=aGVsbG8=
```

Map Local 在已有 HTTP/MITM 请求路径中匹配完整 URL：HTTPS 需要正常配置 MITM 和客户端信任。文件相对配置目录加载，文本/文件/Base64 响应上限 8 MiB；不允许覆盖消息定界头。`always-real-ip` 支持 `*`/`?`，忽略大小写与末尾点，匹配后查询真实上游，配置重载后对新查询生效。

## 已做与待做的验证

本地测试覆盖 HTTP/2 权限拒绝、认证、流控与半关闭；Shadowsocks 双跳 UDP；TUIC QUIC 认证和收发；WireGuard 双端真实加密的 TCP/UDP/ICMP；Snell 帧认证；MASQUE HTTP/2 地址分配、Capsule 和真实 IP/UDP 收发；IP 桥接分帧、persistent 分配、Map Local 与 DNS 例外。

Swift provider 已完成源码类型检查及 Rust 静态库链接。尚未验证签名安装、真实 NE 接管、其他 VPN 共存、真实睡眠唤醒和第三方生产服务端兼容。没有这些环境时不把编译或模拟双端测试当成真实部署验证。
