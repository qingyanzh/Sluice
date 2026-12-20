# Sluice 工作入口

Sluice 是 macOS 上的专业网络代理软件：Rust 内核（`src/`）、SwiftUI 应用与特权辅助程序（`apps/macos/`）、账户与网关服务（`server/`）、官网（`website/`）。产品定位见 `docs/architecture.md` 第 0 节。

这份文件每次会话都会加载，只放入口和硬约束。其余内容各有一份文档，地图与维护规则见 `docs/README.md`。

## 硬约束

- **不碰本机网络**：这台电脑是用户日常使用的，正运行着已安装的 Sluice 和其他代理软件。不开系统代理或增强模式，不启动、停止或接管内核，不安装或更新 Helper。真实网络测试在测试虚拟机（`scripts/vm/`）或专用机上做（`docs/acceptance.md` 第 2 节）。
- **只在用户要求时**提交、推送、打包（`scripts/build-app.sh`、`scripts/build-dmg.sh`）、发布、部署。正常的构建检查和测试可以执行。
- **部署**按 `deploy/UPGRADE-GUIDE.zh.md`：先对比上次发布的提交，只做改动对应的步骤（`server/` 不变就不上传源码、不构建、不备份数据库、不重启服务）。部署前用一条命令查空间、挂载、构建任务和服务状态；数据盘可用不足 2 GB 时才清理，只删已确认无用的失败构建残留和传输临时文件。
- **改界面**：用系统组件和 `apps/macos/Sources/SluiceApp/DesignSystem/` 里的令牌与组件，不写死字号、颜色和间距；浅色深色、中文英文、最窄窗口都要看。能从源码判定的界面规则写成源码检查测试（`DesignTokenLintTests`、`SpecChecklistLintTests`），不另写规范文档。
- **同一判断只在所有者一处**（`docs/architecture.md` 第 3 节）：应用、辅助程序、系统扩展只执行和显示。
- 界面文案以中文为主，英文放在 `apps/macos/Localization/`。不新建按日期或按改动划分的报告。

## 工作约定

- 开工读 `docs/development.md`（当前状态、当前任务、待办），只读和任务相关的文档章节。结束时更新它：做了什么、验证到哪一级（单元、虚拟机、专用机、用户确认）、没验证什么。
- 同一时间最多两个会话，各用独立工作目录，一组文件只有一个写者。
- Swift 用 Swift 6 语言模式：系统可能在后台线程回调的闭包写 `@Sendable`，否则运行时会因主线程检查崩溃；`@unchecked Sendable`、`nonisolated(unsafe)` 要写明理由。
- 测试不读所在机器的真实状态（网络、系统设置、偏好、时钟），外部依赖做成可注入。
- 提交说明用英文，首行祈使句约 72 字符内，空一行写为什么和怎么验证；AI 参与的加 `Co-Authored-By`。提交前检查（`.githooks/pre-commit`，`scripts/setup-hooks.sh` 启用）跑与改动相关的快速检查。

## 构建与测试

```bash
cargo build --release                 # 内核
cargo test                            # 内核单元测试
cargo test --manifest-path vendor/quinn-proto/Cargo.toml --locked --lib # QUIC补丁及上游回归
cargo clippy --all-targets -- -D warnings
cargo fmt                             # 格式按 rustfmt.toml；server/ 与 fuzz/ 各跑一次，vendor/ 不动
cargo deny check                      # 依赖的安全公告、许可证与来源（deny.toml；服务端在 server/ 里另跑一次）
scripts/fuzz.sh 300                   # 六个解析器的模糊测试，各 300 秒（需 nightly 与 cargo-fuzz）
(cd apps/macos && swift build)        # 应用（Swift 测试用 target/ 里的内核：清过 target/ 先 cargo build）
(cd apps/macos && swift test --skip 'MainFlowTests|TakeoverLifecycleTests|GlobalNodeTestTests|AppBatchRegressionTests|NodeLibraryCoreTests|ProxyChainTests') # 日常 Mac 选定测试；完整集在隔离环境
(cd server && cargo test && cargo clippy --all-targets -- -D warnings)
scripts/local-check.sh --help         # 离线综合检查（依赖须已缓存）
python3 -I scripts/perf-check.py      # 性能基线对比（benches/perf.rs；--save 记录本机基线）
python3 -I scripts/ui/impact.py       # 界面改动影响清单（受影响快照、未覆盖视图、旧文案副本、缺英文）
python3 -I scripts/ui/review.py       # 只渲染受影响快照并列出变化裁剪图；--accept 更新基线
cargo bench --bench soak -- --minutes 60   # 长时间运行查泄漏（只用 127.0.0.1）
```

- 网站预览：`.claude/launch.json` 里的 `website` 配置（端口 8765，演示模式）。要看后台管理或真实 API，先启动 `account`（端口 8081，管理员是 `admin@sluice.test`，验证码写在它的日志里，数据库在 `server/target/dev-accounts.db`），再启动 `gateway`（端口 8080）。
- `scripts/build-app.sh` 和 `scripts/build-dmg.sh` 属于打包，按上面的约定，用户要求时才运行。
- CI 的检查清单只在 `scripts/ci/checks.sh`。`.github/workflows/gate.yml` 在每个拉取请求和推送到 `main` 时用 GitHub 运行机跑它的 `linux`（Linux 上的内核测试、clippy 与 `vendor/` 补丁核对）、`server`，以及去掉应用测试的 `build` 和 `swift-parts`（GitHub 最新的 Xcode 26.6 还编译不了应用本体，只编译 Helper、隧道、两个账号扩展和小组件）。`.github/workflows/ci.yml` 每次推送跑它的 `build`（依赖审计、脚本检查、内核测试、clippy、安全检查、带真实内核的 `swift test`）和 `server`（依赖审计、测试、clippy）。GitHub 停用期间由本机虚拟机 CI 离线自动跑同一份（`scripts/vm/ci-*.sh`，见 `docs/acceptance.md` 1.1.1），结果在 `ci-logs/local-ci/`。最近的 CI 阻塞与实时核对状态见 `docs/development.md`；账单恢复后按需运行 `gh workflow enable CI`，不以仓库中的工作流定义推断它已执行。`e2e`、`interop`、`tun`、`helper`、`rules`、`mitm`、`subscription` 只在手动触发时运行。`.github/workflows/node-compat.yml` 每周一和手动触发时拉最新 mihomo 和公开文件，用 `scripts/ci/node_compat.py` 逐节点对照，与 `scripts/ci/node-compat-baseline.json` 比较。
- 系统代理、Helper 安装和真实 TUN 接管会改动本机网络，只在没有其他代理软件的机器上测试。用例、环境和验证边界见 `docs/acceptance.md`。

## 版本与发布

- 版本号以根目录 `Cargo.toml` 为准；`apps/macos/Tunnel/Info.plist` 要与它一致。打包时 `VERSION` 环境变量可以覆盖。内核版本由 `build.rs` 从 `SLUICE_VERSION` 读取（回退到 `Cargo.toml`），不需要另外同步。
- 发布的可执行清单与门槛见 `docs/release.md` 第 0 节。
