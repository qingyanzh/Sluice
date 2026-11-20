# 开发进度与规划

开始新的开发前先读这份文档：它记录做完了什么、现在到哪一步、接下来做什么，以及验证方法和本机环境的坑。每次开发结束时更新它（“开发记录”加一条，“当前状态”“规划”按实际情况改），这样新会话不需要回看对话历史。

用户可见的行为写在 `user-guide.md` 和 `README.md`，测试用例写在 `test-matrix.md`；这里只写进度、规划和开发时需要知道的背景。

## 当前状态

- 版本：`Cargo.toml` 为 1.0.10，下一次发布为 1.0.11。下面的功能都已合并到 `main`，尚未发布。
- 配置有三种来源：智能配置（Sluice 模板）、完整导入（跟随 Clash/Surge 来源）、自定义。侧栏顶部的切换器显示当前配置和类型。
- 导入兼容性以 mihomo 的实际行为为准，用 `scripts/ci/import_compat.py` 对照（见“验证”）。
- **优先级（2026-11-20 定）**：先把智能配置做完整；完整导入（跟随 Clash/Surge 来源的组和规则）保留现状，缺口慢慢补。节点层面的缺口（协议、参数）两者都受影响，算在智能配置里。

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
- **订阅库**：`subscriptions.library`（`subscription::LIBRARY_FILE`）在配置目录里，和配置放在一起，系统扩展和 Helper 的内核按配置路径就能读到。配置里 `名称 = library[, 过滤]` 解析成 `SubscriptionDef { shared: true, path: "" }`，载入时 `subscription::resolve_library` 补全地址、User-Agent、更新间隔（`reload::build_inner`、`catalog`、`nodes` 三个入口）；没补全的引用在 `expand` 里直接报错，不会去下载。库里缺少的名称用 `sluice-library-missing:` 占位，只让这条订阅报“订阅库中没有「X」”。应用改库之后对当前配置 `reload()`；其他配置切换过去时重新读取。库订阅改名先在库里加新名称的副本，再逐份改配置（当前配置经内核校验并重载，其他直接写文件，节点选择文件跟着改），全部成功才删旧名称，所以任何时候都没有配置指向库里没有的名称。条目按地址加 User-Agent 识别。下载缓存本来就按地址和 User-Agent 放在用户缓存目录里，各配置共用。
- **模板组的说明**：`GroupDef::note`（只在载入时设置，不解析）。`prune_empty_template_groups` 发现一个原本按地区组选择的模板组（如 AI）的地区组全被去掉时，标记 `regions-unavailable`；经 `/v1/policies` 和 `sluice catalog` 的 `note` 字段到应用，`PolicyGroup.noteText` 在策略页组卡片上显示。
- **Hysteria v1**：`src/hysteria.rs`，协议版本 3，按上游 v1.3.5 `core/cs` 实现；控制流在连接存续期间保持打开，每个 UDP 会话占一条保持打开的流。xplus 混淆与 Hysteria2 的 Salamander 共用 `salamander::Salamander`（`Scheme::XPlus`）。速率在配置里以 Mbps 保存（`hysteria::parse_rate_mbps` 读 `50`、`100 Mbps`、`1 Gbps` 等）。
- **订阅里跳过的节点**：解析失败或无法构建的条目记为 `subscription::SkippedNode`（名称、原因、上报键），经 `SubscriptionInfo.skipped` 出现在 `/v1/subscriptions` 和 `sluice catalog`，按订阅过滤后再列出。上报键由 `yaml_nodes::issue_key` 或 `subscription::key_from_error`（文本行、分享链接、sing-box）生成，只含协议名或参数名。应用 `SkippedNodesRow` 显示，`ReportCenter.submitSubscriptionIssues` 自动上报键的计数（`format:subscription`），后台在“导入兼容”里与导入问题一起汇总。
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

先做完智能配置，完整导入慢慢来。

1. **智能配置：在真实环境验证**：用真实订阅创建智能配置，确认分组、规则和“确认出口地区”；看订阅卡片上被跳过的节点。给终端开屏幕录制权限后截图确认侧栏切换器、规则页、节点页“订阅”视图（含新的“无法使用的节点”一行）和新建配置窗口。
2. **智能配置：补节点协议**：按后台“导入兼容”里 `format:subscription` 报告中设备最多的 `node-type:*` / `node-option:*` 依次支持。Hysteria v1 已支持（待 CI interop 与官方服务端跑一次确认）；还会被跳过的：smux（sing-mux，挂在 ss/vmess/trojan 等上的多路复用）、mieru、juicity。Hysteria v1 的 Brutal 拥塞控制（本机发送）也没做，目前用 quinn 默认算法。
3. **手动跑一次 CI 的 interop**：确认新加的 `Hysteria1`、`Hy1-Obfs` 与官方 v1.3.5 服务端互通（本机不允许运行下载的服务端二进制）。
4. **发布 1.0.11**：按 `release.md` 第 0 节执行，`site-release.sh` 会一并发布签名模板。发布后用“全部更新”确认网站上的签名模板能下载并被采用。
5. **完整导入（慢慢来）**：按上报补组和规则层面的缺口（带 `override` 的 provider、sniffer `override-destination`、Stash 扩展、第三方 `smart` 组）；`include-all` 中配置内节点的顺序与 mihomo 不同。每周的 `import-compat` 任务报出的新差异也在这里处理，可以往 `import-compat-corpus.json` 加更多热门模板（加完重写基线）。
6. **其他格式只导入节点**：Quantumult X、Loon、Xray JSON、SIP008 等，按需求逐个做语法前端，转成 Clash 结构后复用现有管线。
7. 尚未定的问题：服务器下发的模板是否需要灰度；“确认出口地区”是否要提供定期自动复查（默认关闭）。

## 开发记录

新的放在最上面。每条写做了什么、在哪、怎么验证的，以及留下的问题。

### 2026-11-20 订阅库补全

- **改名**：库订阅可以改名，所有使用它的配置里的引用、策略组、规则和节点选择一起改；某份配置里名称冲突时整个改名不做；中途失败时新旧两个名称都留在库里。
- **订阅库窗口**：订阅页右上角和命令面板的“订阅库”，列出全部条目和使用它们的配置，可以改名、编辑（对所有使用者生效）、复制地址、删除没人用的条目，以及“全部合并到订阅库”。
- **合并与导入**：`SubscriptionLibrary.migrate` 把一份配置自己的订阅移进库（相同地址和 User-Agent 共用一条，名称不同时改名并同步引用；托管来源和模板不动）。导入配置和带订阅的自定义配置创建后自动合并。
- **下载缓存**：核对后发现本来就按地址和 User-Agent 在用户缓存目录里共用，不需要改，只改了文档。
- **验证**：`SubscriptionLibraryTests`（含合并）和用真实内核跑的 `SubscriptionLibraryCoreTests`（改名、冲突、删除保护、两份配置合并）通过；Swift 完整测试结果见下一行。
- **留下的问题**：界面没截图确认；“全部合并”没有撤销，只能逐条改回。

### 2026-11-20 订阅库

- **数据模型**：配置目录里的 `subscriptions.library` 保存订阅来源（地址、User-Agent、更新间隔）；配置用 `名称 = library` 引用，可带本配置的过滤。内核载入时补全，库里没有的名称只让这条订阅报错。
- **应用**：新建智能配置时订阅都存入订阅库（同一地址复用原条目）；“添加订阅”默认存入订阅库，可从库里选；订阅卡片显示“订阅库”标记，编辑会改库里的条目并列出其他在用的配置；自己的订阅可“移到订阅库…”；删除引用只影响这份配置。
- **验证**：内核 `library_references_…` 测试和应用 `SubscriptionLibraryTests` 通过；用真实内核对同目录下三份配置（智能配置、带过滤的自定义配置、引用缺失名称）跑 `sluice catalog`，节点数和错误都符合预期；内核相关测试 199 个和 clippy 通过；`reload::tests` 里 5 个下载测试在未改动的提交上同样失败（本机回环），与本次无关。
- **留下的问题**：库订阅暂不能改名；没有集中管理订阅库的页面；自定义配置和导入配置仍写本地订阅；没有自动迁移；界面没截图确认。

### 2026-11-20 AI 组全香港时的提示、Hysteria v1

- **AI 组提示**：订阅里只有香港节点时，模板的 AI 组只剩“默认出口”。内核给这种组打上 `regions-unavailable`，策略页组卡片显示一行说明（只能经哪些成员、AI 服务可能不可用、可以加其他地区的订阅或确认出口地区）。正常订阅、或有无法识别地区的节点时不显示。
- **Hysteria v1**：新协议 `hysteria`（原生行、Clash YAML 的 `type: hysteria`、`hysteria://` 链接、sing-box `hysteria` 出站），支持 auth、xplus、端口跳跃、ALPN、链式前缀。顺带修了 sing-box 的 Hysteria2 / TUIC 节点开着 TLS 时会被多出的 `tls` 键拒绝的问题。
- **CI**：interop 任务加 `install-hysteria1.sh`（按发布的 hashes.txt 校验）和 `Hysteria1`、`Hy1-Obfs` 两个节点。
- **验证**：内存 QUIC 测试服务端按上游源码逐字节实现，TCP、分片 UDP、xplus、认证失败、混淆不符都通过；四种写法解析一致；内核相关测试和 clippy 通过；应用 `PolicyGroupNoteTests` 通过。本机运行官方 v1 服务端被权限拦下，真实互通要等 CI。
- **留下的问题**：interop 未实际跑；Brutal 拥塞控制没做；策略页提示没截图确认。

### 2026-11-20 订阅里无法使用的节点可见并上报

- **起因**：用一份 33 条的测试订阅（含提示节点、各地区、倍率、Hysteria v1、smux、mieru）跑智能配置，分组和倍率都正确，但 3 个不支持的节点被悄悄丢掉，`warnings` 为空，界面上也看不到。
- **内核**：新增 `subscription::SkippedNode`，YAML、sing-box、分享链接和 Surge 行的解析，以及 `usable_nodes`（无法构建的节点）都记下名称、原因和上报键；`SubscriptionInfo.skipped` 按订阅过滤后输出，为空时不出现在 JSON 里（旧应用不受影响）。
- **应用**：`SubscriptionStatus.skipped`、订阅卡片的 `SkippedNodesRow`（数量、按原因归并、展开看节点、复制详情），`ReportCenter.submitSubscriptionIssues` 按键计数上报（每个版本、每组计数只发一次）。英文文案已补。
- **验证**：新测试 `smart_profiles_list_the_subscription_entries_they_cannot_use` 和 `SubscriptionSkippedTests` 通过；内核相关测试除 5 个需要回环的 `api::` 测试外全部通过（这 5 个改动前同样失败）；clippy 通过；`swift build` 通过，订阅相关 Swift 测试只有已知的 `SubscriptionRenameTests.testStoppedRename…` 失败。
- **留下的问题**：卡片没有截图确认；Hysteria v1、smux、mieru 仍不支持，只是现在看得见。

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
