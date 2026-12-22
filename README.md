# Sluice

Sluice 是 macOS 上的专业网络代理软件：Rust 内核、SwiftUI 应用、特权辅助程序、账户服务和静态官网。

主线是自定义配置：策略组、有序规则、DNS、HTTPS 解密和重写。智能配置是给新手的托管模板。订阅、手动节点和代理链放在同一个节点库里；导入其他客户端的配置时只取节点。

## 安装与使用

从[官方下载页](https://sluice.top/download.html)下载 Apple 芯片或 Intel 安装包，需要 macOS 26.1 或更高版本（macOS 14–26.0 可用页面上保留的 2.1.8）。使用说明在官网的帮助与入门页（`website/help.html`、`website/guide.html`）。

已发布的版本、签名状态和接受的验证限制见[发布历史](docs/release.md#发布历史)。

## 能力

- **入站**：HTTP、SOCKS5，系统代理与增强模式（TUN 或 Network Extension）。
- **出站**：直连、拒绝和多种原生代理协议，支持链式代理；TCP 与 UDP 的支持随协议不同。
- **规则**：域名、IP、进程和逻辑规则，本地与远程规则集，策略组，热重载。
- **DNS**：明文与加密 DNS、fake IP、按网络区分的 DNS、IPv6 跟随。
- **HTTPS 解密**：重写、本地映射、脚本与模块。
- **出口守护**：核对受守护服务的真实出口，可选断网保护；诊断信息脱敏。
- **账号扩展**：可选的 ChatGPT 与 Claude 桌面账号切换和 Token 用量，独立安装。

构建成功或某个协议互通，不代表每种后端和网络都已验证；边界见[验收](docs/acceptance.md)。

## 构建

```sh
cargo build --release
./target/release/sluice check --structure examples/sluice.conf
(cd apps/macos && swift build)
```

参与开发前先读 [AGENTS.md](AGENTS.md)：开发机上运行着其他代理软件，不能改动它的网络；打包、推送、发布和部署要用户明确要求。

## 仓库结构

| 路径 | 内容 |
| --- | --- |
| `src/` | Rust 内核（crate `sluice`）；出站协议在 `src/proxy/`，较大模块的测试在同名文件夹里 |
| `apps/macos/` | Swift Package：应用、辅助程序、系统扩展、菜单栏程序、桌面小组件与账号扩展 |
| `server/` | 账户服务 `sluice-account` 与网关 `sluice-gateway`，独立的 Rust 项目 |
| `website/` | 官网与管理后台，纯 HTML、CSS、JavaScript，没有构建步骤 |
| `deploy/` | 服务器部署文件与升级指南 |
| `scripts/` | 打包、发布、检查；CI 在 `scripts/ci/`，虚拟机在 `scripts/vm/`，界面在 `scripts/ui/` |
| `resources/` | 内置数据、模板与代码表 |
| `vendor/` | 打过补丁的依赖 |
| `benches/`、`fuzz/`、`tests/`、`proptest-regressions/` | 性能基准、模糊测试、夹具与回归样例 |
| `examples/` | 配置示例 |
| `docs/` | 架构、进度、验收与发布；清单见[文档地图](docs/README.md) |
