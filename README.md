# Sluice

Sluice is a professional rule-based network proxy for macOS, with a Rust core, a SwiftUI app, privileged network helpers, an account service and a static website.

Custom profiles are the main workflow: define policy groups, ordered rules, DNS, HTTPS decryption and rewrites. Smart profiles provide managed Sluice templates for beginners. Subscriptions, manual nodes and proxy chains are shared in one node library; importing another client's configuration takes nodes only.

## Install and use

Download the Apple Silicon or Intel installer from the [official download page](https://sluice.top/download.html). Published versions, signing state and accepted verification limits are recorded in the [release history](docs/release.md#发布历史). Unreleased source changes are tracked separately in [development status](docs/development.md).

Start with the [Chinese user guide](docs/user-guide.md):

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

The [protocol matrix and compatibility limits](docs/user-guide.md#10-兼容范围与未实现功能) distinguish configuration support from independently tested interoperability. The [test matrix](docs/test-matrix.md) records which evidence is unit, fixture, VM or dedicated-machine evidence. Neither a successful build nor one protocol run proves every backend or network scenario.

## Build and contribute

Read [AGENTS.md](AGENTS.md) before working in this repository. The everyday development Mac runs other proxy software: do not change its proxy, start or stop a core, install a helper or take over its network. Network takeover tests belong in the isolated VM or a dedicated machine.

Ordinary build and static configuration checks from the repository root:

```sh
cargo build --release
./target/release/sluice check --structure examples/sluice.conf
(cd apps/macos && swift build)
```

The [engineering workflow](docs/engineering.md) defines scope, design, implementation, validation and delivery. The [test matrix](docs/test-matrix.md#5-开发机测试命令约束环境的坑与代码审查) defines safe test selection. App/DMG packaging, merging, pushing and deployment require the user's instruction; use the [release checklist](docs/release.md#0-发布一个版本的可执行清单) when authorized.

## Repository and documentation

| Area | Entry |
| --- | --- |
| Product architecture and ownership | [Architecture](docs/architecture.md) |
| Source modules and implementation conventions | [Code map](docs/codemap.md) |
| Current work and the ordered backlog | [Development status](docs/development.md) |
| UI decisions, components and review | [Design standard](docs/design-system.md), [component guide](docs/design-language.md), [review checklist](docs/design-review.md) |
| Privileged helper and trust boundaries | [Helper](docs/helper.md) |
| Account service and API | [Server](server/README.md), [account contract](website/AUTH.md) |
| Website development | [Website](website/README.md) |
| Initial server installation and production upgrades | [Deployment](deploy/README.md), [upgrade procedure](deploy/UPGRADE-GUIDE.zh.md) |
| Bundled data and local dependency patches | [Resources](resources/README.md), [document map](docs/README.md) |

The [document map](docs/README.md) names each document's responsibility and when it changes. Keep user instructions, implementation conventions, current status and historical evidence in their respective owners; do not append change reports to this overview.
