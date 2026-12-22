# Sluice 工作入口

Sluice 是 macOS 上的专业网络代理软件：Rust 内核（`src/`）、SwiftUI 应用与特权辅助程序（`apps/macos/`）、账户与网关服务（`server/`）、官网（`website/`）。产品定位见 `docs/architecture.md` 第 0 节，全部文档见 `docs/README.md`。

这份文件每次会话都会加载，只放硬约束、约定和常用命令。

## 硬约束

- **不碰本机网络**：这台电脑是用户日常使用的，正运行着已安装的 Sluice 和其他代理软件。不开系统代理或增强模式，不启动、停止或接管内核，不安装或更新 Helper。会改动网络的测试在虚拟机（`scripts/vm/README.md`）或专用机上做，边界见 `docs/acceptance.md` 第 2 节。
- **用户要求时才做**：提交、推送、打包（`scripts/build-app.sh`、`scripts/build-dmg.sh`）、发布、部署。构建检查和测试可以直接执行。发布按 `docs/release.md`，部署按 `deploy/UPGRADE-GUIDE.zh.md`，只做改动对应的步骤。
- **同一判断只在所有者一处**（`docs/architecture.md` 第 3 节）：内核判断，应用、辅助程序、系统扩展只执行和显示。
- **密钥不进仓库、日志和对话**。

## 工作约定

- 开工读 `docs/development.md`，只读和任务相关的文档章节；结束时更新它，写清验证到哪一级、没验证什么。
- 每个会话用独立工作目录，不在别人用着的目录里切分支；一组文件同一时间只有一个写者。
- 提交说明用英文：首行祈使句约 72 字符内，空一行写为什么和怎么验证；AI 参与的加 `Co-Authored-By`。
- 提交前检查由 `.githooks/pre-commit` 运行（`scripts/setup-hooks.sh` 启用），只跑与改动相关的快速检查。推送后看 GitHub 的 `Gate` 结果再说通过。

## 代码规范

- **不留无用代码**：没人用的函数、文案、脚本和资源直接删，历史在 git 里。只给测试用的 Rust 函数标 `#[cfg(test)]`。
- **注释用英文，写代码表达不了的原因和约束**：不复述代码，不写改动经过、日期或对话，不引用文档里会变的小节号。平台行为的假设写明实测依据。
- **一个函数只做一件事**：超过 200 行的 Rust 函数 clippy 会拒绝（`clippy.toml`），Swift 同此标准。拆解析、转发这类函数前，先用旧代码录下答案（测试，或新旧两个版本跑同一批输入），拆完逐条对照。
- **Rust**：格式按 `rustfmt.toml`，锁用 `parking_lot`（`clippy.toml`）；模块测试超过约 300 行时放进同名文件夹的 `tests.rs`。`vendor/` 只按 `vendor/README.md` 改。
- **Swift**：Swift 6 语言模式。系统可能在后台线程回调的闭包写 `@Sendable`，否则运行时会因主线程检查崩溃；`@unchecked Sendable`、`nonisolated(unsafe)` 写明理由。
- **界面**：用系统组件和 `apps/macos/Sources/SluiceApp/DesignSystem/` 里的令牌与组件，不写死字号、颜色和间距；浅色深色、中文英文、最窄窗口都要看。能从源码判定的规则写成源码检查测试（`DesignTokenLintTests`、`SpecChecklistLintTests`）。
- **文案**：中文写在代码里，英文放在 `apps/macos/Localization/`。
- **测试**：不读所在机器的真实状态（网络、系统设置、偏好、时钟），外部依赖做成可注入。Python 测试文件命名为 `test_*.py`。

## 构建与测试

```bash
cargo build --release                 # 内核
cargo test                            # 内核单元测试
cargo clippy --all-targets -- -D warnings
cargo fmt                             # server/ 与 fuzz/ 各跑一次，vendor/ 不动
(cd server && cargo test && cargo clippy --all-targets -- -D warnings)
node --test website/tests/*.test.js   # 官网脚本
(cd apps/macos && swift build)        # 应用
(cd apps/macos && swift test --skip 'MainFlowTests|TakeoverLifecycleTests|GlobalNodeTestTests|AppBatchRegressionTests|NodeLibraryCoreTests|ProxyChainTests') # 跳过会启动真实内核的组；其余用 target/release/sluice
scripts/ci/checks.sh fast             # 几秒的脚本检查（文档、本地化、网络登记等）
python3 -I scripts/ui/impact.py       # 界面改动影响清单
python3 -I scripts/ui/review.py       # 只渲染受影响的快照；--accept 更新基线
```

按需运行：`cargo test --manifest-path vendor/quinn-proto/Cargo.toml --locked --lib`（QUIC 补丁）、`cargo deny check`、`scripts/fuzz.sh 300`、`python3 -I scripts/perf-check.py`、`cargo bench --bench soak -- --minutes 60`、`scripts/local-check.sh --help`。

- **CI**：检查清单只在 `scripts/ci/checks.sh`。`gate.yml` 在每个拉取请求和推送到 `main` 时运行；`node-compat.yml` 每周一对照最新 mihomo；`integration.yml`（端到端、协议互通、TUN、辅助程序等套件）和 `snapshots.yml`（界面图片）手动触发，改动协议、接管、控制 API 或订阅后要跑 `integration.yml`。
- **网站预览**：`.claude/launch.json` 里的 `website`（端口 8765）。要看后台或真实 API，先启动 `account`（8081，管理员 `admin@sluice.test`，验证码在它的日志里），再启动 `gateway`（8080）。
- **版本号**以根目录 `Cargo.toml` 为准，其余位置见 `docs/release.md` 第 0.1 节。
