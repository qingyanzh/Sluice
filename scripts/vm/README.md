# 测试虚拟机

在 Tart 的 macOS 虚拟机里跑 Helper、增强模式、断网保护和真实窗口的检查，不改动宿主机的网络。用例的预期写在 [`docs/acceptance.md`](../../docs/acceptance.md) 第 3 节。

<!-- toc -->
- [1. 准备](#1-准备)
- [2. 网络套件](#2-网络套件)
- [3. 离线重跑 CI](#3-离线重跑-ci)
- [4. 真实窗口](#4-真实窗口)
<!-- /toc -->

## 1. 准备

`scripts/vm/prepare.sh` 首次安装 Tart、下载 macOS 镜像，建虚拟机 `sluice-test`，放入 `~/.ssh/sluice-vm` 公钥、关掉休眠，并留一份干净的 `sluice-test-clean`。大小用 `SLUICE_VM_MEMORY_GB`、`SLUICE_VM_CPUS`、`SLUICE_VM_DISK_GB` 调。

- **网络**：只有一块 NAT 网卡，流量经过宿主机；宿主机开着代理的增强模式时直连公网不通，需要外网的项记为未验证。不用桥接网络，它会让宿主机断网。
- **数量**：macOS 最多同时运行两台 macOS 虚拟机。第二台用 `SLUICE_VM=sluice-test-2 SLUICE_VM_CLEAN=sluice-test-clean`；两个会话各占一台，不用别人占着的那台。日常每台 5 核、8 GB 就够。
- **截屏与辅助功能**：`sluice-test-clean` 及其克隆已授权，不用再改安全设置。怀疑没有授权时先核对：经 ssh 跑 `screencapture -x /tmp/t.png` 能截到桌面，`osascript -e 'tell application "System Events" to UI elements enabled'` 为 `true`。
- **长时间运行**：用 `nohup` 从会话工具里拉起的虚拟机会随工具进程结束，改用 `launchctl submit -l dev.sluice.vm.sluice-test`，停止用 `launchctl remove`。
- **用完关掉**：`tart stop sluice-test`。

## 2. 网络套件

`scripts/vm/run-t86.sh [--fresh] [--no-build] [--test <套件>]` 在宿主机构建内核和 Helper，复制进虚拟机运行，看门狗负责恢复虚拟机网络，日志取回 `ci-logs/vm-t86/`，退出码是失败项数。`--fresh` 从干净副本开始。

| 套件 | 内容 |
| --- | --- |
| `t86`（默认） | Helper 启动内核、降权、断网保护、崩溃恢复（T-86） |
| `ipv6` | IPv6 跟随网络（T-87） |
| `privacy` | 离线隐私检查，含抓包（T-88） |
| `logvault` | 受保护日志（T-89） |
| `captive` | 认证网络（T-90）；`SLUICE_VM_EXTRA_CORES="名字=路径"` 加旧内核对照 |
| `network` | 网络路径与恢复 |
| `netpath` | 没有外网时的网络路径：空闲、节点不通、假门户 |
| `fdstress` | 高负载下查找误关 netops 通道的代码 |

## 3. 离线重跑 CI

CI 在 GitHub 上跑。只在要确认某个提交离线、不受宿主机代理影响时，手动在虚拟机里重跑：

- `scripts/vm/ci-prepare.sh [--rebuild]`：建镜像 `sluice-ci`，装入宿主机的 Xcode 与 Rust 工具链；宿主机升级后加 `--rebuild`。
- `scripts/vm/ci-run.sh [<提交>]`：在一次性副本里关掉全部网卡后跑 `checks.sh all`，结果在 `ci-logs/local-ci/`。退出码：0 通过，1 检查失败，2 环境错误，3 超时，4 已有运行。

## 4. 真实窗口

`scripts/vm/verdict.sh`（`NO_BUILD=1` 跳过构建，`RELEASE=1` 用发布配置，`MENUBAR=1` 带菜单栏程序）构建内核与应用，拼一个只为看界面的测试包，连同 `scripts/vm/verdict/` 复制到虚拟机的 `~/verdict`。它没有 Helper 和签名身份，应用以附着模式连上脚本启动的内核，不接管系统代理。

下面的脚本都在虚拟机的 `~/verdict` 里运行，先用 `app.sh start <配置> zh|en light|dark [页面]` 启动应用：

| 脚本 | 用途 |
| --- | --- |
| `state.sh normal\|exit\|internet\|captive\|login\|offline\|confirm\|restore` | 造出网络裁决的每种状态；`state.sh verdict` 打印内核裁决 |
| `tour.sh <名字> zh\|en light\|dark` | 依次走完各状态并截图，约 8 分钟；断网会断开 ssh，放后台跑 |
| `activity.sh start [bad]` | 活动页的本地流量；`bad` 加一个一直失败的目标 |
| `latency.sh start zh\|en light\|dark nodes\|policy` | 三档延迟、没有往返延迟、拒绝连接的本地节点 |
| `nodes.sh <名字>` | 订阅读取失败，再重试成功 |
| `library.sh start` | 由本地服务提供的节点库订阅 |
| `walk.sh prepare\|start\|stop` | 配合 `walk.conf`：每页都有内容，本地服务提供 JSON、图片、表单、GraphQL、大正文、慢响应与各类失败 |
| `pages.sh <前缀> [宽度]` | 逐页截图 |
| `perf.sh [轮数]` | 切页耗时与主线程卡顿；应用用 `PERF=1` 启动 |
| `cpu.sh [秒数]` | 每一页静止时的 CPU |
| `stress.sh [轮数]` | 切页、收放侧栏、改窗口大小，看应用是否还在 |
| `churn.sh start\|stop` | 不断出现和退出的客户端进程 |
| `menuprobe.sh open\|test` | 录下菜单栏菜单的打开过程 |

- **正常状态是模拟的**：把内核的探测地址 1.1.1.1 挂在 en0 上，被拒绝也算到达；pf 锚点 `com.apple/verdict` 挡掉其余出网流量。
- **点按与拖动**：`~/verdict/mouse click x y [cmd]`、`mouse drag x1 y1 x2 y2`，坐标是屏幕点（截图像素的一半）。System Events 点不中 SwiftUI 表格的行。经 ssh 运行时用 `sudo launchctl asuser 501 sudo -u admin` 进入登录会话。
- **只在虚拟机里用** `-SluiceE2ECards 1`：它写的小组件快照与已安装的 Sluice 共用。
- **做不到**：真实外网、Wi-Fi 换网、休眠唤醒，以及系统代理与增强模式下的同一组状态。
