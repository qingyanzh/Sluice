# 文档地图

只留代码表达不了的东西：怎么构建运行、规则和它的归属、用户的决定、对外的契约、需要人工的验收。历史在 git 里，代码在哪里用搜索定位。

## 1. 文档清单

| 文档 | 职责 |
| --- | --- |
| `README.md` | 项目介绍、能力边界、构建入口、仓库结构 |
| `AGENTS.md` | 会话入口：硬约束、工作约定、代码规范、常用命令 |
| `docs/development.md` | 当前状态、待办、需要真机确认的清单 |
| `docs/architecture.md` | 产品定位、组成、事实与决定的归属、不变量、两种后端、安全模型 |
| `docs/surge-comparison.md` | 与 Surge 的功能对照、兼容的写法、取舍理由与待补清单 |
| `docs/acceptance.md` | 测试环境、开发机约束、手工用例、目前做不到的验证 |
| `docs/release.md` | 打包、签名、发布清单与门槛、发布历史 |
| `docs/design/activity/README.md` | 活动页的定稿设计 |
| `docs/design/quality.md` | 质量整改的目标、问题、控件清单、统一方案与自行决定 |
| `deploy/README.md` | 服务器首次部署 |
| `deploy/UPGRADE-GUIDE.zh.md` | 生产升级：按改动选择步骤、检查与回滚 |
| `server/README.md` | 账户服务与网关的本地运行、配置和约束 |
| `website/README.md` | 官网文件分工、预览、测试 |
| `website/AUTH.md` | 账户、授权、订单、报告与守护的 API 契约 |
| `resources/README.md` | 内置数据的来源、许可证、校验值与生成方法 |
| `scripts/vm/README.md` | 测试虚拟机的准备与各套件 |
| `tests/fixtures/local-check/README.md` | 离线综合检查的夹具与局限 |
| `vendor/README.md` | 打过补丁的依赖、核对与升级 |
| `vendor/h3/SLUICE-PATCH.md` | h3 的补丁范围与来源 |
| `vendor/h3-quinn/SLUICE-PATCH.md` | h3-quinn 的补丁范围与来源 |
| `vendor/ipstack/SLUICE-PATCH.md` | ipstack 的补丁范围与来源 |
| `vendor/quinn-proto/SLUICE-PATCH.md` | quinn-proto 的补丁与回归入口 |
| `vendor/quinn-udp/SLUICE-PATCH.md` | quinn-udp 的补丁与回归入口 |

最终用户看的帮助是 `website/help.html` 和 `website/guide.html`。第三方 README 保留上游原文。

## 2. 写法

- **一件事只写在一处**：行为写官网帮助，接口写契约，规则与归属写架构，进度写 `development.md`，别处引用。界面规则写成源码检查测试，不另写规范文档。
- **随代码改**：改动让文档不再成立时，在同一个提交里改。直接替换旧说法，不加“旧写法”注记，不写“已修”“已完成”的流水。
- **写现在，不写经过**：只在日期影响判断时写日期（发布历史、服务器状态、外部条件）。
- **语言**：`docs/`、`AGENTS.md`、`README.md` 和部署升级指南用中文；`server/`、`website/`、`deploy/README.md` 用英文。同一份文档不混用两种语言。
- **不新建**按日期或按改动划分的报告；新增长期文档时登记到上表。

`python3 -I scripts/ci/docs_check.py` 核对清单、章节引用、链接与锚点，以及提到的路径、文件、符号与测试名是否存在；提交前会自动运行。
