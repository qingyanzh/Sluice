# 开发进度与规划

开始新的开发前先读这份文档：它记录做完了什么、现在到哪一步、接下来做什么，以及验证方法和本机环境的坑。每次开发结束时更新它（“开发记录”加一条，“当前状态”“规划”按实际情况改），这样新会话不需要回看对话历史。

用户可见的行为写在 `user-guide.md` 和 `README.md`，测试用例写在 `test-matrix.md`；这里只写进度、规划和开发时需要知道的背景。

## 当前状态

- 版本：`Cargo.toml` 为 1.0.10，下一次发布为 1.0.11。下面的功能都已合并到 `main`，尚未发布。
- 配置有三种来源：智能配置（Sluice 模板）、完整导入（跟随 Clash/Surge 来源）、自定义。侧栏顶部的切换器显示当前配置和类型。
- 导入兼容性以 mihomo 的实际行为为准，用 `scripts/ci/import_compat.py` 对照（见“验证”）。

## 关键设计（改动前先看）

- **托管配置**：`[Subscription]` 的 `import-groups=true, import-rules=true`，`[Rule]` 里的 `SUBSCRIPTION-RULES,<名称>[,skip=<id>|<id>]` 标出上游规则位置。每次载入时在 `subscription::expand` 里展开；上游 FINAL 取代本地最后一条 FINAL。
  - 本地覆盖：本地写同名组 `@来源/group/X` 即覆盖上游组（`import_group_defs` 跳过上游的）。规则用稳定 ID 停用（`profile_import::rule_id`，按规则原文计算）。
  - 停止跟随：`profile_import::detach`（CLI `detach-profile`），应用里迁移选择记录（`SelectionFiles.rename`）。
- **转换核心只有一份**：`profile_import::convert_rules_with_ids`、`subscription::parse_group_defs_report`，导入时和运行时都用它，保证两边结果一致。
- **智能配置**：`[Subscription]` 带 `template=true` 的来源只提供组和规则，`include-all-providers` 取本配置其他订阅（`source_groups_context`）。
  - 模板在 `resources/templates/smart-{cn,global}.yaml`，内置；也可从 `https://sluice.top/downloads/templates/` 更新，但必须用发布（Sparkle）密钥签名，且只含组、规则和 `x-` 锚点（`ruleset::verify_template`）。
  - 没有节点的模板组在 `prune_empty_template_groups` 去掉。
  - 地区组带 `sluice-region`：已确认出口的节点按 `<配置>.conf.node-regions.json` 归类（`Config::node_regions`），否则按名称。
- **兼容策略**：节点和组的参数分四级。展示类忽略；可翻译的转换；只影响性能的降级（记 `*-degraded`）；改变协议或安全语义的跳过该项。见 `yaml_nodes::is_degradable_option`、`subscription::GROUP_COSMETIC/GROUP_DEGRADABLE`。
- **兼容上报**：`# sluice-import-issues:` 的键由 `subscription::issue_key` 生成，只含族名和字段名。应用上报为 `import-compat`，后台在“报告 → 导入兼容”按键汇总（`/v1/admin/import-compat`）。
- **节点选择**：`<配置>.conf.selections.json` 按组名；`<配置>.conf.selection-nodes.json` 按服务器身份（`Router::node_identity`），节点改名后仍能选回。

## 验证

- 内核：`cargo test --lib -- profile_import singbox subscription:: yaml_nodes rule:: config:: dns::tests mrs:: geosite ruleset::tests::templates reload::tests::a_renamed`，再加 `cargo clippy --all-targets -- -D warnings`。
- mihomo 对照：`brew install mihomo`，`python3 -I scripts/ci/fetch_compat_corpus.py scripts/ci/import-compat-corpus.json <模板目录>`，然后 `python3 -I scripts/ci/import_compat.py <模板目录> <工作目录> --baseline scripts/ci/import-compat-baseline.json`（退出码 1 表示有新差异）。CI 每周一跑一次（`import-compat.yml`）。上次结果：mihomo 能载入的 12 份里 11 份完全一致，proxychain 有 2 处已知差异（已记入基线）。
- 真实 GeoSite 路由抽查：`sluice smart-profile` 生成配置后用 `sluice route <配置> <主机>`。
- **本机环境的坑**：
  - 这台机器可能有其他开着 TUN 的代理，DNS 会返回 198.18.x.x，127.0.0.1 的连接会超时。需要回环的测试（ruleset/reload 下载、api、process、server 的 gateway 测试）在改动前就失败，不代表回退。
  - Swift 稳定失败的 5 个测试：`GlobalNodeTestTests`、`GroupTestHTTPStreamTests`、`GuardFlowFeedTests`、`SubscriptionRenameTests.testStoppedRename…`、`E2ELaunchTests.testControlPort…`。
  - 截不到开发版窗口：终端没有屏幕录制权限，开发版是未打包的可执行文件，桌面控制只认已安装的 Sluice。要截图，需要给终端开屏幕录制权限，或在用户要求时打包。
  - E2E 启动用 `GITHUB_ACTIONS=true SLUICE_E2E=1 SluiceApp -SluiceE2EAPI … -SluiceE2EConfig … -SluiceE2EPane …`，偏好设置和配置目录都是独立的。
  - zsh 里不要用 `path` 作变量名，它会覆盖 PATH。

## 规划（按优先级）

1. **在真实环境验证**：用真实订阅试智能配置和“确认出口地区”。发布后用“全部更新”确认网站上的签名模板能下载并被采用。给终端开屏幕录制权限后截图确认侧栏切换器、规则页、节点页“订阅”视图和新建配置窗口。
2. **发布 1.0.11**：按 `release.md` 第 0 节执行，`site-release.sh` 会一并发布签名模板。
3. **看上报数据决定补哪些**：后台“导入兼容”汇总里影响设备最多的键优先；每周 `import-compat` 任务报出的新差异也在这里处理。可以往 `import-compat-corpus.json` 加更多热门模板（加完重写基线）。已知缺口：`smux`、Hysteria v1、mieru 等协议，带 `override` 的 provider，sniffer `override-destination`，Stash 扩展和第三方 `smart` 组。
4. **共享订阅库**：多份配置共用订阅，每份只引用订阅名。需要改配置的数据模型，单独设计。
5. **其他格式只导入节点**：Quantumult X、Loon、Xray JSON、SIP008 等，按需求逐个做语法前端，转成 Clash 结构后复用现有管线。
6. 尚未定的问题：服务器下发的模板是否需要灰度；“确认出口地区”是否要提供定期自动复查（默认关闭）。

## 开发记录

新的放在最上面。每条写做了什么、在哪、怎么验证的，以及留下的问题。

### 2026-11-20 mihomo 对照接进 CI

- 模板清单 `scripts/ci/import-compat-corpus.json`（上次的 16 份，取各仓库分支最新版）和下载脚本 `fetch_compat_corpus.py`。
- `import_compat.py` 加 `--baseline` / `--write-baseline`：基线记每份模板 mihomo 能否载入、原文和两种模式能否导入、已接受的差异；只在有新情况时退出码 1，消失的差异列为已修复；工作目录多一份 `summary.md`。基线在 `scripts/ci/import-compat-baseline.json`。
- 新 workflow `.github/workflows/import-compat.yml`：每周一 03:17 UTC 和手动触发，macOS 上编译内核、装最新 mihomo、跑对照，摘要写进任务页，产物带 `baseline-now.json` 方便更新基线。
- **验证**：本机 mihomo 1.19.34 + 当天模板，结果与 11-19 相同，用它写了基线；用基线跑退出码 0；改动基线（删一条已知差异、加一条不存在的差异、改 mihomo 载入状态）后能分别报出新增和已修复，退出码 1。
- **留下的问题**：workflow 还没在 GitHub 上实际跑过（需要推送后手动触发一次确认）；失败只靠任务失败通知，没有自动开 issue。

### 2026-11-19 配置导入重构、智能配置与侧栏调整

提交：`3bbce56`、`1de7004`、`6702963`，已合并到 `main`。

- **Clash/mihomo 导入**：
  - 支持合并键、只有 provider 的配置、`proxy-providers` 转订阅、`include-all`/`filter`/`exclude-filter`/`exclude-type`（零宽断言用 `fancy-regex`）、`empty-fallback`、`dialer-proxy` 转 relay、`type: direct`。
  - 规则集：inline 规则集，`.mrs` 用新写的 `src/mrs.rs` 读取（`MRS-SET`）。规则：`SUB-RULE`、逻辑规则里的规则集、`DOMAIN-WILDCARD`、`SRC-PORT`、`PROCESS-PATH(-REGEX)` 等。
  - 性能参数改为降级而不是跳过节点。默认出口落不到节点时拒绝导入。订阅里的坏节点只跳过它本身。
  - sing-box 改为逐项跳过。
- **托管配置**：`import-rules`、`SUBSCRIPTION-RULES`、本地覆盖、规则停用、停止跟随（`detach-profile`），以及组和规则变动的通知。
- **智能配置**：模板订阅、两份内置模板、`sluice smart-profile`、签名模板更新（`scripts/publish-templates.sh`，由 `site-release.sh` 调用，网关对模板目录不缓存）、按出口确认地区。
- **应用**：
  - 侧栏配置切换器；新建配置窗口（智能/自定义，可复用其他配置的订阅）。
  - 规则页：显示载入后的全部规则，可停用上游规则，本机规则在窗口里编辑。
  - 订阅并入节点页；“配置”页改为“配置文件”，只编辑文本；策略页可“在本机修改此组”；命令面板加入新建、导入和订阅入口。
- **上报与后台**：问题键细化，附带格式和数量；后台按键汇总导入兼容问题。
- **修复**：GeoSite 分类名中间带 `!`（如 `geolocation-!cn`）以前会被拒绝。
- **验证**：
  - 内核相关测试和 clippy 通过；16 份公开模板和 mihomo 对照（结果见上）。
  - 用真实 GeoSite 数据抽查了智能配置的路由。
- **留下的问题**：
  - 界面没有截图确认。
  - 网站模板下载和“确认出口地区”没有在真实环境跑过。
  - `include-all` 中配置内节点的顺序与 mihomo 不同。
  - 全部节点都在香港时，AI 组只能经默认出口，也就是仍走香港。
