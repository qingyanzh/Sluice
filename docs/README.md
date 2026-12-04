# 文档总览

Sluice 的所有文档从这里进入。每份文档只管一件事，同一内容只写在一处，别处写“见某文档某节”；什么变了改哪份，按第 3 节的表。`scripts/ci/docs_check.py` 检查这些规则里能机器检查的部分（提交前自动运行）。

## 1. 文档地图

按用途分四组。“谁改”一列是触发条件。

**每次工作都读**

| 文档 | 写什么 | 什么时候改 |
| --- | --- | --- |
| `AGENTS.md`（根目录） | 入口：硬约束、九步流程摘要、构建与测试命令。每次会话自动加载，只放这些 | 硬约束或命令变化时 |
| `docs/development.md` | **唯一的进度文档**：当前状态、需要真机确认、待办（唯一的优先级表）、已定不做 | 每项工作结束时 |
| `docs/engineering.md` | 流程：主流程、状态与验证等级、分级与决定权、排查、设计说明、界面流程、测试分层、发布门槛、复盘、版本控制、多会话协作 | 流程变化时 |

**改代码前读要改的那一节**

| 文档 | 写什么 | 什么时候改 |
| --- | --- | --- |
| `docs/architecture.md` | 产品定位、组成、事实与决定的归属、目标架构与重构路线、网络不变量与两种后端、隐患清单 | 新增事实或所有者、不变量、架构阶段推进时 |
| `docs/codemap.md` | 每个模块在哪、怎么分工、约定与禁忌 | 代码结构或模块约定变化时 |
| `docs/design-notes.md` | L2、L3 改动的设计说明（规则、状态与切换表、归属、验证方案），新的在最上面 | 设计一个 L2、L3 改动时 |
| `docs/helper.md` | 特权辅助程序的安装、协议与安全边界 | 辅助程序行为变化时 |
| `website/AUTH.md` | 账户与许可证的接口约定 | 接口变化时 |
| `resources/README.md`、`vendor/*/SLUICE-PATCH.md` | 内置数据的来源与校验值、第三方补丁说明 | 更新数据或补丁时 |

**改界面时读**

| 文档 | 写什么 | 什么时候改 |
| --- | --- | --- |
| `docs/design-system.md` | 界面的唯一依据：用户任务、窗口与页面模板、信息呈现、底层规格（6.6 是令牌的数值表）、细节规则、用户的决定、逐页方案 | 用户对界面做出决定或纠正时当天更新 |
| `docs/design-review.md` | 评审表：只列检查项并注明出处，标出已自动检查的项 | 上面两份文档或自动检查变化时 |
| `docs/design-language.md` | 各部件现在的具体做法（令牌、控件、动效、文案）；开头列出与 `design-system.md` 的已知冲突，以后者为准 | 部件做法变化时；冲突改正后删掉那一行 |

**验证、发布与记录**

| 文档 | 写什么 | 什么时候改 |
| --- | --- | --- |
| `docs/test-matrix.md` | 自动测试覆盖、执行环境与夹具、发版前手工用例、验证边界、开发机的约束与环境的坑 | 新增需要环境或人工验证的行为、发现环境的坑时 |
| `docs/muse-linux-testing.md` | 交给 Muse 的 Linux 协议矩阵与长跑任务书 | 任务或交接边界变化时 |
| `docs/release.md` | 发布清单、签名与密钥、扩展的独立发布、发布历史 | 发布时；流程变化时 |
| `deploy/UPGRADE-GUIDE.zh.md`、`deploy/README.md` | 服务器部署与升级 | 部署方式变化时 |
| `docs/dev-log.md` | 开发记录：每项工作一条，新的在最上面；末尾是已完成规划的摘要 | 每项工作结束时 |
| `docs/postmortems.md` | 复盘表：漏到用户那里的问题、根因、补的自动检查 | 修完用户发现的问题时 |
| `docs/user-guide.md`、`README.md`（根目录） | 用户可见的全部行为与配置语法；项目介绍 | 用户可见的行为变化时 |

不另建按日期或按改动划分的报告；临时材料（截图、日志、实验数据）放在会话的临时目录或被忽略的 `ci-logs/`，结论写进上表的文档。

## 2. 按角色的阅读顺序

- **第一次接手**：`AGENTS.md` → `development.md` → `engineering.md` 第 1–3 节 → `architecture.md` 第 0–4 节 → 要改的模块在 `codemap.md`、`design-notes.md` 里的那一节。
- **每次开始一项工作**：`development.md`，再按 `engineering.md` 第 1 节走。
- **排查用户报告的问题**：`engineering.md` 第 4 节；不变量在 `architecture.md` 第 6 节，归属在第 3 节。
- **改界面**：`design-system.md` → `design-review.md`（部件细节查 `design-language.md`），流程按 `engineering.md` 第 6 节。AI 助手的全局 `ui-change` skill 在本项目只是指向这些文档的入口。
- **发布**：`release.md` 第 0 节，加 `engineering.md` 第 9 节的门槛；部署看 `deploy/UPGRADE-GUIDE.zh.md`。
- **真机或虚拟机验证**：`test-matrix.md` 第 2、3、5 节。

**环境**（2026-11-30 在用的版本）：macOS 26 以上（开发机为 27），Xcode 27.2（Swift 6.4），Rust 1.99（edition 2021），Python 3（脚本用 `python3 -I`），Node（网站测试）。可选：`cargo-deny`、nightly 与 `cargo-fuzz`（模糊测试）、Tart（虚拟机测试，`scripts/vm/prepare.sh` 安装）。第一次建议依次跑通 `cargo build --release`、`cargo test`、`(cd apps/macos && swift build && swift test)`、`(cd server && cargo test)`。

## 3. 文档维护

**什么变了，改哪份**：

| 发生了什么 | 改哪里 |
| --- | --- |
| 每项工作结束 | `dev-log.md` 最上面加一条；`development.md` 的状态与待办按实际调整（写法见 `engineering.md` 第 1.1 节） |
| 用户可见的行为或配置语法变了 | `user-guide.md`；功能面变化时同时改 `README.md` |
| 模块结构、约定或禁忌变了 | `codemap.md`；硬约束或命令变了改 `AGENTS.md` |
| 设计了一个 L2、L3 改动 | `design-notes.md` |
| 新增一个事实或决定，或所有者变了 | `architecture.md` 第 3 节 |
| 新增网络行为（L3） | `architecture.md` 第 6 节（不变量、后端能力） |
| 新增需要环境或人工验证的行为 | `test-matrix.md`；只能真机验证的项同时写进 `development.md`“需要真机确认” |
| 用户对界面做了决定或纠正 | `design-system.md` 第 7 节，当天写 |
| 用户发现了问题 | 修完在 `postmortems.md` 加一行；同类隐患登记到 `architecture.md` 第 7.2 节 |
| 发布 | `release.md`“发布历史” |
| 流程变了 | `engineering.md`；涉及入口和硬约束时同时改 `AGENTS.md` |

**写法**：

- 中文文档与界面文案：专业、简洁、准确，用完整的句子，不口语化，不用只有写的人看得懂的缩写。
- 说事实，不说打算；验证写到哪一级（`engineering.md` 第 2 节），没做的写“未验证”。
- 代码、命令、标识符用反引号。引用代码写“文件 · 符号”，不写行号。
- 同一件事只写在一处：要在别处提到，写“见某文档某节”，不复制。
- 状态类文档（`development.md`）只写结论；经过与证据写在 `dev-log.md`。

**整理**：

- `dev-log.md` 只详细保留最近两天，更早的按主题收成摘要，摘要标题下注明全文所在的提交（`git show <提交>:docs/dev-log.md`）。
- 发现文档与代码不符时，以代码和实测为准改正文档，并查同一说法的其他副本。
- 文档里写的流程必须是实际在做的：做不到的规则要么改成能做到，要么删掉，不留空头规定。
