# 文档地图

只留开发和设计必需的文档，写代码表达不了的东西：怎么构建运行、规则和它的归属、用户的决定、对外的契约、需要人工的验收。历史在 git 里，不另写记录。工作约定在 `AGENTS.md`。

## 1. 文档清单

| 文档 | 类别 | 唯一职责 |
| --- | --- | --- |
| `README.md` | 现行 | 项目介绍、能力边界、构建入口、仓库结构 |
| `AGENTS.md` | 现行 | 会话入口、硬约束、工作约定、常用命令 |
| `docs/development.md` | 现行 | 当前状态、当前任务、唯一待办表、需要真机确认的清单 |
| `docs/architecture.md` | 现行 | 产品定位、组成、事实与决定的归属、不变量、两种后端、隐患清单、特权边界与安全模型 |
| `docs/design-system.md` | 现行 | 界面规则、用户的决定、逐页方案、文案、交互约定 |
| `docs/acceptance.md` | 现行 | 测试环境、开发机约束、发版前手工用例、目前做不到的验证 |
| `docs/user-guide.md` | 现行 | 使用与配置参考（开发、测试与高级配置用）：功能、配置语法、控制 API、兼容范围与行为边界 |
| `docs/release.md` | 现行 | 打包、签名、公证、发布清单与门槛、发布历史 |
| `deploy/README.md` | 现行 | 服务器首次部署 |
| `deploy/UPGRADE-GUIDE.zh.md` | 现行 | 生产升级：按改动选择步骤、检查与回滚 |
| `server/README.md` | 现行 | 账户服务与网关的本地运行、配置和约束 |
| `website/AUTH.md` | 现行 | 账户、授权、订单、报告与守护 API 契约 |
| `website/README.md` | 现行 | 官网文件分工、预览、测试与发布入口 |
| `website/help.html`、`website/guide.html` | 现行 | 最终用户看的帮助与入门，保持精简；细节与边界以使用与配置参考为准 |
| `resources/README.md` | 现行 | 内置数据的来源、许可证、校验值与生成方法 |
| `tests/fixtures/local-check/README.md` | 现行 | 离线综合检查的夹具与局限 |
| `vendor/h3/SLUICE-PATCH.md` | 现行 | h3 的本地补丁范围与来源 |
| `vendor/h3-quinn/SLUICE-PATCH.md` | 现行 | h3-quinn 的本地补丁范围与来源 |
| `vendor/ipstack/SLUICE-PATCH.md` | 现行 | ipstack 的本地补丁范围与来源 |
| `vendor/quinn-proto/SLUICE-PATCH.md` | 现行 | quinn-proto 的本地补丁与回归入口 |
| `docs/design-notes.md` | 记录 | 内核与网络的设计决定（带日期）：当时的问题、规则、状态表与验证方案；代码注释引用它解释为什么 |
| `docs/apple-platform-report.md` | 记录 | Apple 平台研究与静态审计，设计标准 6.8 节的依据 |

第三方 README 保留上游原文，本地差异只写在对应的补丁说明里。

## 2. 维护

- **找所有者改**：用户行为改使用与配置参考，接口改契约，规则与归属改架构，界面决定改设计标准，进度改 `development.md`。同一件事只写在所有者那里，别处引用。
- **现行文档随代码改**：改了代码导致某份现行文档不再成立，在同一个提交里改文档。被取代的说法直接替换，不加“旧写法”注记。
- **自动核对**：`python3 -I scripts/ci/docs_check.py` 检查文档清单与实际文件一致、引用的文件与章节、链接与锚点、篇幅，以及文档提到的仓库路径、文件、符号与测试名是否存在。
- 不新建按日期或按改动划分的报告。
