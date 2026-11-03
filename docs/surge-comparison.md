# Sluice 与 Surge 的功能差距

截至 2026-11-03，本页对照当前 Sluice `main` 源码与 [Surge 官方手册](https://manual.nssurge.com/)。比较对象是 **Surge Mac**；iOS/tvOS 单独列出。这里的“未支持”指当前源码没有相应实现，不表示两款产品需要采用相同架构或完全兼容配置。实际速度、稳定性和功耗没有做同机基准测试，不作优劣结论。

Sluice 已有 HTTP/SOCKS5 入口、系统代理、macOS TUN 接管 TCP/UDP、fake-IP DNS、规则和规则集、常用手动与自动策略组、部分代理链、订阅、流量与请求视图，以及指定主机的 HTTPS 解密和 URL/Header/Body 重写。DNS 支持普通 UDP、DoH（HTTP/2）、DoT 和 DoQ。实现入口见 [`src/config.rs`](../src/config.rs)、[`src/tun.rs`](../src/tun.rs)、[`src/dns.rs`](../src/dns.rs) 和 [`src/mitm.rs`](../src/mitm.rs)。

| 建议优先级 | 差距 | 当前 Sluice 状态与影响 | Surge 依据 |
| --- | --- | --- | --- |
| 高 | 增强模式的系统集成 | 直接创建 utun、修改系统路由和 DNS，由 root 辅助程序管理；没有 Network Extension 封装，也没有 Surge VIF 的 ICMP 转发及 `tun-included-routes` / `tun-excluded-routes` 一类细粒度控制。复杂 VPN 共存、路由例外与唤醒恢复仍需重点验证。 | [Enhanced Mode](https://manual.nssurge.com/features/enhanced-mode.html) |
| 高 | Surge 配置兼容性 | Sluice 只解析列出的节和参数；未知节及部分 `[General]` 参数会被忽略。把完整 Surge 配置直接粘入 Sluice，可能在检查通过后仍缺失原有行为。导入器只转换受支持的规则、节点和组，不承诺无损导入。 | [Profile/Module](https://manual.nssurge.com/profile/module.html)；本地 [`src/config.rs`](../src/config.rs)、[`src/profile_import.rs`](../src/profile_import.rs) |
| 中 | 出站协议覆盖 | 当前有 SOCKS5、HTTP(S) CONNECT、Shadowsocks、Trojan、AnyTLS、VLESS、VMess、Hysteria2；尚无 TUIC、WireGuard、Snell、MASQUE、Trust Tunnel、SSH、Tailscale、HTTP/2 CONNECT 等 Surge 出站。已有协议的参数和 UDP 行为也不是逐项兼容。Sluice 另有 VLESS/REALITY、Vision 等实现，不能仅按协议数量判断覆盖。 | [Policy Overview](https://manual.nssurge.com/policies/overview.html)、[UDP Relay](https://manual.nssurge.com/policies/udp.html) |
| 中 | 自动策略的选择算法 | 当前组类型为 `select`、`url-test`、`fallback`、`load-balance` 和 `relay`；尚无结合真实连接质量与站点历史的 `smart`、按 SSID/网络环境选路的 `subnet`，也没有 Surge `load-balance` 的 `persistent` 按目标固定出口行为。 | [Policy Groups](https://manual.nssurge.com/policy-groups/overview.html)、[Smart Group](https://manual.nssurge.com/policy-groups/smart.html)、[Subnet Group](https://manual.nssurge.com/policy-groups/subnet.html) |
| 中 | HTTP 自动化与配置扩展 | 已有 MITM 和静态 URL/Header/Body 重写；没有 `[Script]` 的请求、响应、规则、DNS、事件及定时 JavaScript 钩子，没有 Surge Module 叠加机制，也没有 `[Map Local]` 的本地响应映射。相关 Surge 节目前会被忽略。 | [Scripting](https://manual.nssurge.com/scripting/overview.html)、[Module](https://manual.nssurge.com/profile/module.html)、[Map Local](https://manual.nssurge.com/http/map-local.html) |
| 中 | DNS 与网络环境细节 | 已有加密 DNS、`[Host]`、fake IP 与 DNS 劫持；尚无 Surge `always-real-ip`、按 Wi-Fi/子网覆盖 DNS 服务器等配置。需要真实 IP 的游戏、局域网或 VPN 场景可用性较弱。 | [Advanced DNS](https://manual.nssurge.com/dns/advanced.html)、[DNS Servers](https://manual.nssurge.com/dns/dns-server.html) |
| 低，除非要服务局域网设备 | 网关与设备管理 | 目前没有让 Mac 成为局域网三层网关的模式、DHCP 服务、按设备名/MAC 的分流及相应设备视图。单纯将其他设备的代理指向 HTTP/SOCKS5 监听口不等于三层网关。 | [Gateway Mode](https://manual.nssurge.com/features/gateway.html)、[DHCP](https://manual.nssurge.com/features/dhcp.html) |
| 低，除非要跨设备使用 | 平台与工具生态 | 当前产品是 macOS 应用和命令行内核；没有 Surge iOS/tvOS 客户端，也没有 Surge Dashboard 的远程设备管理、Ponte 等对应产品能力。 | [Surge Manual](https://manual.nssurge.com/) |

**优先顺序建议：**先解决会造成错误预期或网络中断的配置兼容提示和增强模式边界，再按实际订阅与使用场景补协议、DNS 与策略组。脚本、网关和跨平台属于较大的独立产品范围。此排序是基于当前实现和用户影响的推断，不是性能实测。
