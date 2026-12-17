# Sluice

Sluice is a professional rule-based network proxy for macOS, with a Rust core, a SwiftUI app, privileged network helpers, an account service and a static website.

Custom profiles are the main workflow: define policy groups, ordered rules, DNS, HTTPS decryption and rewrites. Smart profiles provide managed Sluice templates for beginners. Subscriptions, manual nodes and proxy chains are shared in one node library; importing another client's configuration takes nodes only.

## Install and use

Download the Apple Silicon or Intel installer from the [official download page](https://sluice.top/download.html). Published versions, signing state and accepted verification limits are recorded in the [release history](docs/release.md#发布历史). Unreleased source changes are tracked separately in [development status](docs/development.md).

End users read the help on the website (`website/help.html`, `website/guide.html`). The [usage and configuration reference](docs/user-guide.md) (Chinese) is the complete record of features, configuration syntax, control API and behaviour limits, for development, testing and advanced configuration:

| Task | Reference |
| --- | --- |
| Install, add nodes and enable a proxy | [Installation and first run](docs/user-guide.md#1-安装) |
| Choose protocols or build proxy chains | [Protocols and chain capabilities](docs/user-guide.md#协议与链式能力) |
| Import subscriptions or use managed templates | [Subscriptions](docs/user-guide.md#4-添加和更新订阅) |
| Define rules and outbound modes | [Routing](docs/user-guide.md#5-规则与出站模式) |
| Capture traffic with the helper or Network Extension | [Enhanced mode](docs/user-guide.md#6-增强模式tun) |
| Configure service exit protection | [Egress Guard](docs/user-guide.md#出口守护) |
| Decrypt HTTPS, rewrite requests or run scripts | [MITM and automation](docs/user-guide.md#7-mitm重写与脚本) |
| Diagnose a problem | [Troubleshooting](docs/user-guide.md#9-故障排查) |

## Capabilities and boundaries

- HTTP and SOCKS5 inbounds; direct, reject and multiple native proxy protocols, with TCP/UDP and chain support varying by protocol.
- Ordered domain, IP, process and logical rules; local and remote rule sets; policy groups and hot reload.
- Plain and encrypted DNS, fake IPs, network-specific DNS and IPv6 handling.
- System proxy and enhanced-mode capture; observed egress guards, runtime checks and redacted diagnostics.
- Optional desktop account and Token-usage extensions, with separate extension installation and data-access boundaries.

The [protocol matrix and compatibility limits](docs/user-guide.md#10-兼容范围与未实现功能) distinguish configuration support from independently tested interoperability. [Acceptance](docs/acceptance.md) lists what still needs a VM or a dedicated machine. Neither a successful build nor one protocol run proves every backend or network scenario.

## Build and contribute

Read [AGENTS.md](AGENTS.md) before working in this repository. The everyday development Mac runs other proxy software: do not change its proxy, start or stop a core, install a helper or take over its network. Network takeover tests belong in the isolated VM or a dedicated machine.

Ordinary build and static configuration checks from the repository root:

```sh
cargo build --release
./target/release/sluice check --structure examples/sluice.conf
(cd apps/macos && swift build)
```

[AGENTS.md](AGENTS.md) holds the working rules. [Acceptance](docs/acceptance.md#2-开发机约束与已知的坑) lists what may and may not run on the everyday Mac. App/DMG packaging, merging, pushing and deployment require the user's instruction; use the [release checklist](docs/release.md#0-发布一个版本的可执行清单) when authorized.

## Repository and documentation

| 路径 | 内容 |
| --- | --- |
| `src/` | Rust 内核（crate `sluice`）：入站、各出站协议、规则与路由、DNS、TUN、MITM、订阅、控制 API。 |
| `apps/macos/` | SwiftUI 应用（Swift Package）。`SluiceApp` 是界面，`SluiceHelper` 是特权辅助程序（系统代理、启动增强模式的内核、断网保护、受保护日志），`SluiceTunnel` 是 Network Extension，`SluiceHelperShared` 是应用与辅助程序共用的 XPC 协议，`SluiceCoreHash` 是写进辅助程序的内核校验值；`SluiceMenuBar`（与 `SluiceMenuKit`、`SluiceMenuIPC`）是全屏时也能用的菜单栏程序，`SluiceWidget` 是出口守护与账号额度的系统小组件；`SluiceCodexExtension`、`SluiceClaudeExtension` 及各自的 `Shared` 是桌面账号扩展。 |
| `server/` | 独立 Rust 项目：账户服务 `sluice-account` 与网关 `sluice-gateway`（许可证、订单、管理后台）。不参与内核构建。`entitlement.rs` 保存只追加的授权流水与重放，`licenses` 是事务内更新的投影；旧订单不能可靠重建时标 `manual_review`，不能自动退款。 |
| `website/` | 官网，纯 HTML/CSS/JS，无构建步骤。API 约定见 `website/AUTH.md`。后台逻辑在 `assets/admin.js`，仅 `admin.html` 加载；通过 `window.SluiceSite` 复用站点工具。后台样式独立在 `assets/admin.css`，不加载 `site.css`；不要再往 `site.js` / `site.css` 加后台页面逻辑或规则。 |
| `deploy/` | 服务器部署（Docker、Caddy、systemd）与升级手册。 |
| `scripts/` | 打包、发布、本地检查和 CI 脚本（`scripts/ci/`）；界面改动的影响清单与截图比对在 `scripts/ui/`。 |
| `vendor/h3/`、`vendor/h3-quinn/`、`vendor/ipstack/`、`vendor/quinn-proto/` | 打过补丁的 h3 与 h3-quinn（`finish` 等对端确认上传）、ipstack（先连上游再回 SYN-ACK，丢弃即 RST，UDP 可回 ICMP 不可达）、quinn-proto（H1独立DATAGRAM广告上限，保留大接收队列；其他协议默认不变），补丁说明见各自的 `SLUICE-PATCH.md`。 |
| `resources/` | 内置数据：GeoIP 数据库、智能配置模板、服务检测特征、问题与失败代码表、网络归属登记、Sparkle 公钥等；来源和校验值见 `resources/README.md`。 |
| `docs/` | 全部文档；地图与维护规则见 `docs/README.md`。 |

| Area | Entry |
| --- | --- |
| Product architecture, ownership, invariants and the privileged helper's trust boundaries | [Architecture](docs/architecture.md) |
| Current work and the ordered backlog | [Development status](docs/development.md) |
| How work is done | [AGENTS.md](AGENTS.md) |
| UI rules, the user's decisions and copy | [Design standard](docs/design-system.md) |
| Test environments and manual acceptance cases | [Acceptance](docs/acceptance.md) |
| Account service and API | [Server](server/README.md), [account contract](website/AUTH.md) |
| Website development | [Website](website/README.md) |
| Initial server installation and production upgrades | [Deployment](deploy/README.md), [upgrade procedure](deploy/UPGRADE-GUIDE.zh.md) |
| Bundled data and local dependency patches | [Resources](resources/README.md), [document map](docs/README.md) |

The [document map](docs/README.md) names each document's responsibility. Where code lives is found by searching the code; there is no separate code map.
