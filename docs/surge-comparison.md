# Sluice 与 Surge 的功能差距

截至 2026-11-03，本页对照当前 Sluice `main` 源码与 [Surge 官方手册](https://manual.nssurge.com/)。比较对象是 **Surge Mac**；iOS/tvOS 单独列出。这里的“未支持”指当前源码没有相应实现，不表示两款产品需要采用相同架构或完全兼容配置。实际速度、稳定性和功耗没有做同机基准测试，不作优劣结论。

Sluice 已有 HTTP/SOCKS5 入口、系统代理、macOS TUN 接管 TCP/UDP、fake-IP DNS、规则和规则集、常用手动与自动策略组、部分代理链、订阅、流量与请求视图，以及指定主机的 HTTPS 解密和 URL/Header/Body 重写。DNS 支持普通 UDP、DoH（HTTP/2）、DoT 和 DoQ。实现入口见 [`src/config.rs`](../src/config.rs)、[`src/tun.rs`](../src/tun.rs)、[`src/dns.rs`](../src/dns.rs) 和 [`src/mitm.rs`](../src/mitm.rs)。

| 建议优先级 | 差距 | 当前 Sluice 状态与影响 | Surge 依据 |
| --- | --- | --- | --- |
| 高 | 增强模式的系统集成 | 已有 helper/utun 与可选 Network Extension 后端、分帧 IP 桥接、DIRECT/WireGuard ICMP Echo、包含/排除路由及物理网络变化与睡眠唤醒恢复。扩展已完成本机构建链接；签名激活、复杂 VPN 共存及真实网络行为尚未验证。 | [Enhanced Mode](https://manual.nssurge.com/features/enhanced-mode.html) |
| 高 | Surge 配置兼容性 | 未知节、未知 `[General]` 选项和未支持的节点/策略组参数会明确报错；整份配置导入也会拒绝将被丢弃的活动节。受支持配置子集仍不等于完整 Surge 兼容，导入器只转换节点、组和规则，不承诺无损导入。 | [Profile/Module](https://manual.nssurge.com/profile/module.html)；本地 [`src/config.rs`](../src/config.rs)、[`src/profile_import.rs`](../src/profile_import.rs) |
| 中 | 出站协议覆盖 | 已新增 HTTP/2 CONNECT、SSH、TUIC v5、WireGuard、Snell 1–4（v5 服务端使用 v4 兼容通道）、TrustTunnel HTTP/2、MASQUE HTTP/2 CONNECT-IP 原生实现，并接入跨协议链路。Tailscale 控制面/DERP、MASQUE HTTP/3/Cloudflare mTLS、TrustTunnel QUIC 尚未实现。参数与 Surge 并非逐项兼容，生产服务端互操作尚需验证，见[能力矩阵](native-networking.md)。 | [Policy Overview](https://manual.nssurge.com/policies/overview.html)、[UDP Relay](https://manual.nssurge.com/policies/udp.html) |
| 中 | 自动策略的选择算法 | 当前组类型为 `select`、`url-test`、`fallback`、`load-balance` 和 `relay`；尚无结合真实连接质量与站点历史的 `smart`、按 SSID/网络环境选路的 `subnet`，现已实现 `load-balance persistent=true` 按目标主机稳定选择健康出口。 | [Policy Groups](https://manual.nssurge.com/policy-groups/overview.html)、[Smart Group](https://manual.nssurge.com/policy-groups/smart.html)、[Subnet Group](https://manual.nssurge.com/policy-groups/subnet.html) |
| 中 | HTTP 自动化与配置扩展 | 已有 MITM 和静态 URL/Header/Body 重写；没有 `[Script]` 的请求、响应、规则、DNS、事件及定时 JavaScript 钩子，没有 Surge Module 叠加机制，现已支持 `[Map Local]` 的文本、Base64 与文件响应。Script/Module 相关节仍明确报不支持。 | [Scripting](https://manual.nssurge.com/scripting/overview.html)、[Module](https://manual.nssurge.com/profile/module.html)、[Map Local](https://manual.nssurge.com/http/map-local.html) |
| 中 | DNS 与网络环境细节 | 已有加密 DNS、`[Host]`、fake IP 与 DNS 劫持；已支持 `always-real-ip` 域名 glob 例外并随配置热更新；按 Wi-Fi/子网覆盖 DNS 设置仍未支持。 | [Advanced DNS](https://manual.nssurge.com/dns/advanced.html)、[DNS Servers](https://manual.nssurge.com/dns/dns-server.html) |
| 低，除非要服务局域网设备 | 网关与设备管理 | 目前没有让 Mac 成为局域网三层网关的模式、DHCP 服务、按设备名/MAC 的分流及相应设备视图。单纯将其他设备的代理指向 HTTP/SOCKS5 监听口不等于三层网关。 | [Gateway Mode](https://manual.nssurge.com/features/gateway.html)、[DHCP](https://manual.nssurge.com/features/dhcp.html) |
| 低，除非要跨设备使用 | 平台与工具生态 | 当前产品是 macOS 应用和命令行内核；没有 Surge iOS/tvOS 客户端，也没有 Surge Dashboard 的远程设备管理、Ponte 等对应产品能力。 | [Surge Manual](https://manual.nssurge.com/) |

**优先顺序建议：**先解决会造成错误预期或网络中断的配置兼容提示和增强模式边界，再按实际订阅与使用场景补协议、DNS 与策略组。脚本、网关和跨平台属于较大的独立产品范围。此排序是基于当前实现和用户影响的推断，不是性能实测。
