# Sluice 工作入口

Sluice 是 macOS 上的专业网络代理软件：Rust 内核（`src/`）、SwiftUI 应用与特权辅助程序（`apps/macos/`）、账户与网关服务（`server/`）、官网（`website/`）。产品定位见 `docs/architecture.md` 第 0 节。

这份文件每次会话都会加载，只放入口和硬约束。其余内容各有一份文档，地图与维护规则见 `docs/README.md`。

## 硬约束

- **不碰本机网络**：这台电脑是用户日常使用的，正运行着已安装的 Sluice 和其他代理软件。不开系统代理或增强模式，不启动、停止或接管内核，不安装或更新 Helper。真实网络测试在测试虚拟机（`scripts/vm/`）或专用机上做（`docs/test-matrix.md` 第 5 节）。
- **只在用户要求时**提交、推送、打包（`scripts/build-app.sh`、`scripts/build-dmg.sh`）、发布、部署。正常的构建检查和测试可以执行。
- **部署**按 `deploy/UPGRADE-GUIDE.zh.md`：先对比上次发布的提交，只做改动对应的步骤（`server/` 不变就不上传源码、不构建、不备份数据库、不重启服务）。部署前用一条命令查空间、挂载、构建任务和服务状态；数据盘可用不足 2 GB 时才清理，只删已确认无用的失败构建残留和传输临时文件。
- **改界面**先读 `docs/design-system.md`（含用户已做的决定，被否决的做法不再提），流程按 `docs/engineering.md` 第 6 节：一次一页，由用户看前后对比定。提交前检查（`scripts/setup-hooks.sh` 启用，Claude Code 会话开始时自动启用）会拦下未核对的界面改动。
- **同一判断只在所有者一处**（`docs/architecture.md` 第 3 节）：应用、辅助程序、系统扩展只执行和显示。
- 界面文案以中文为主，英文放在 `apps/macos/Localization/`。不新建按日期或按改动划分的报告。

## 每项工作的流程

执行规则只在 `docs/engineering.md` 第 1 节维护。每个会话只推进一个明确交付物：

1. 读 `docs/development.md`，确认工作区；在“当前任务”写清负责人、范围、交付条件、验证和下一步。按需读模块章节，不通读历史。
2. 按级别完成证据、设计、失败测试、实现与验证；已有决定和有效验证直接复用，不擅自扩题或反复重做。
3. 交付具体差异或证据，明确未验证项；同步当前状态后收尾。需要用户确认的方向或观感停在确认点，不自行进入下一项。
4. 提交、合并、推送、打包、发布、部署仍只在用户要求时执行。

## 构建与测试

```bash
cargo build --release                 # 内核
cargo test                            # 内核单元测试
cargo test --manifest-path vendor/quinn-proto/Cargo.toml --locked --lib # QUIC补丁及上游回归
cargo clippy --all-targets -- -D warnings
cargo deny check                      # 依赖的安全公告、许可证与来源（deny.toml；服务端在 server/ 里另跑一次）
scripts/fuzz.sh 300                   # 六个解析器的模糊测试，各 300 秒（需 nightly 与 cargo-fuzz）
(cd apps/macos && swift build)        # 应用
(cd apps/macos && swift test --skip 'MainFlowTests|TakeoverLifecycleTests|GlobalNodeTestTests|AppBatchRegressionTests|NodeLibraryCoreTests|NodeLibraryMigrationCoreTests|ProxyChainTests') # 日常 Mac 选定测试；完整集在隔离环境
(cd server && cargo test && cargo clippy --all-targets -- -D warnings)
scripts/local-check.sh --help         # 离线综合检查（依赖须已缓存）
python3 -I scripts/perf-check.py      # 性能基线对比（benches/perf.rs；--save 记录本机基线）
python3 -I scripts/ui/impact.py       # 界面改动影响清单（受影响快照、未覆盖视图、旧文案副本、缺英文）
python3 -I scripts/ui/review.py       # 只渲染受影响快照并列出变化裁剪图；--accept / --waive "理由" 记录核对
cargo bench --bench soak -- --minutes 60   # 长时间运行查泄漏（只用 127.0.0.1）
```

- 网站预览：`.claude/launch.json` 里的 `website` 配置（端口 8765，演示模式）。要看后台管理或真实 API，先启动 `account`（端口 8081，管理员是 `admin@sluice.test`，验证码写在它的日志里，数据库在 `server/target/dev-accounts.db`），再启动 `gateway`（端口 8080）。
- `scripts/build-app.sh` 和 `scripts/build-dmg.sh` 属于打包，按上面的约定，用户要求时才运行。
- CI（`.github/workflows/ci.yml`）每次推送都跑 `build`（依赖审计、内核测试、clippy、安全检查、带真实内核的 `swift test`）和 `server`（依赖审计、测试、clippy）。最近的 CI 阻塞与实时核对状态见 `docs/development.md`；账单恢复后按需运行 `gh workflow enable CI`，不以仓库中的工作流定义推断它已执行。`e2e`、`interop`、`tun`、`helper`、`rules`、`mitm`、`subscription` 只在手动触发时运行。`.github/workflows/node-compat.yml` 每周一和手动触发时拉最新 mihomo 和公开文件，用 `scripts/ci/node_compat.py` 逐节点对照，与 `scripts/ci/node-compat-baseline.json` 比较（见 `docs/test-matrix.md`）。
- 系统代理、Helper 安装和真实 TUN 接管会改动本机网络，只在没有其他代理软件的机器上测试。用例和验证边界见 `docs/test-matrix.md`。

## 版本与发布

- 版本号以根目录 `Cargo.toml` 为准；`apps/macos/Tunnel/Info.plist` 要与它一致。打包时 `VERSION` 环境变量可以覆盖。内核版本由 `build.rs` 从 `SLUICE_VERSION` 读取（回退到 `Cargo.toml`），不需要另外同步。
- 发布的可执行清单见 `docs/release.md` 第 0 节，门槛见 `docs/engineering.md` 第 9 节。
