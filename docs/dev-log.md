# 开发记录

每项工作结束时在最上面加一条（写法见 `engineering.md`“收尾”）。只详细保留最近两天，更早的按主题收成摘要，摘要标题下注明全文所在的提交（`git show <提交>:docs/dev-log.md`；2026-12-04 以前在 `docs/development.md`）。

## 2026-12-04：文档内容按新框架整理（L0 文档，未提交）

- **改了什么**：`dev-log.md` 把 11-29 至 12-02 的四十多条收成按主题的摘要，复盘表里 29 行开发中自己发现的缺陷与 `test-matrix.md` 的批次结果移到本文件末尾；`postmortems.md` 只留 7 次漏到用户的问题，改写成完整句子并归纳规律；`test-matrix.md` 换成一张当前覆盖表；`design-language.md` 改正代码已落实的活动页、工具栏、字号、控件高度四处并删掉对应冲突行；`codemap.md` 按内核 11 节、应用 10 节分组；`user-guide.md` 的活动页与策略页描述按当前代码改正。
- **为什么**：按 `engineering.md` 第 1.1 节与 `README.md` 第 3 节，状态类文档只写结论，复盘只收漏到用户的问题，同一件事只写一处。
- **验证到**：`docs_check.py` 通过；用户指南里 14 个 `sluice` 子命令和示例配置的 33 个键都在源码里找到；活动页、策略页的按钮名与源码一致。用户指南其余章节没有逐行对照代码。
- **待用户确认**：界面做法文档留下的三条冲突（日志行底色、列表放在卡片上、实心主按钮）是代码还没做到，已并入界面第二阶段。

## 2026-12-04：文档框架与开发流程重整（L0 文档与检查，已提交 `8248fcf`）

- **改了什么**：`engineering.md` 改写为主流程（九步，每步写到哪里、谁决定）加细则，新增状态与验证等级、决定权、收尾写法、多会话协作。`development.md` 只留状态、真机清单与唯一的待办表；关键设计移到 `design-notes.md`，开发记录移到本文件，发布历史移到 `release.md`，本机约束与环境的坑移到 `test-matrix.md` 第 5 节，产品定位移到 `architecture.md` 第 0 节，不变量与隐患清单移到 `architecture.md` 第 6、7 节，复盘表移到 `postmortems.md`。`AGENTS.md` 从 49 KB 收为 5.7 KB 的入口，模块约定移到 `codemap.md`。`docs/README.md` 重写文档地图与维护表。
- **为什么**：入口每次会话加载 49 KB；进度文档 1400 多行、状态与 git 不符；优先级散在七组字母规划里，与“最高优先级”的声明相互矛盾；观感改动未经用户确认就提交；多个会话互相接受对方的快照；“已验收”不分验证等级。
- **验证到**：新增 `scripts/ci/docs_check.py`（地图、引用、已移走的章节引用、入口与状态的篇幅、最新记录的篇幅），接入提交前检查与 CI；临时加入未登记文档、失效引用、旧章节引用和超长入口，四类都报出，还原后通过。章节搬移用脚本原样移动，没有改写内容。
- **没做**：`dev-log.md` 两天以前的条目、`postmortems.md`、`test-matrix.md`、`design-language.md` 的内容整理（见 `development.md` 待办）。

## 2026-12-04：“当前状态”压缩为一屏（L0 文档）

- **改动**：原来四十来条、多为逐批验证细节的“当前状态”改为四块：已发布、已提交未发布、等用户处理或确认、未结案，加上收紧措辞的“需要真机确认”（标题保留，`architecture.md` 与“规划”对它的引用不变）。逐批数字与经过本来就在开发记录和 `test-matrix.md`，删去的原文在提交 `201e67d` 版本的本文档里。
- **纠正过时内容**：界面重做原写“未提交，工作区在 main”，实际已在 `13d16a3` 提交并推送；改为按 `git` 实际状态写。“只在本机的测试数据”移到“验证 → 测试命令”；`Sluice-resip.conf` 的一次性说明删去（原值在应用历史里）。
- **验证**：`git status`、`git rev-list origin/main...HEAD`（0/0）、`git log 2f55fd1..HEAD`（36 个）核对；`需要真机确认` 的全部引用仍指向存在的标题。没有改代码。

## 2026-12-04：清理分支、工作树、旧令牌与缓存（L0，界面无变化）

- **分支与工作树**：按用户要求删除全部旧分支与工作树。已合并的 6 个（`claude/elegant-raman-d0ec80`、`codex/release-2.1.5`、`codex/snell-error-stages`、`codex/socks-udp-idle-ownership`、`codex/udp-fixture-evidence`、`codex/udp-worker-cancellation`）；未合并、方向已被 `design-system.md` 第 7 节否决的 5 个（`claude/docs-organize` d79311a、`claude/system-design-spec-d81edb` 485ea1f、`-icons-plain` c6a7b09、`-sidebar-polish` 3858264、`-toolbar` 0c39b1a，有用的部分已在 12-03 取回）。`docs-organize` 工作树里 2 处未提交的旧设计文档改动一并丢弃。需要时可按上面的提交号从 reflog 找回（约 90 天）。远端只有 `main`。
- **代码**：字号旧令牌名（`label`、`small`、`caption`、`title`、`sheetTitle`、`tag`、`codeSecondary`、`codeField`、`figureMedium`、`figureLarge` 等）在 70 个文件里换成 6.6 的角色名，别名删除；只留派生的 `captionStrong`、`figureSmall`、`figure`（6.6 已写明）。`design-language.md` 的旧字号表改为指向 6.6。
- **本机缓存**：删除被忽略的 `.codex-brief/`（11 月的 Codex 审查日志）、`ci-logs/`、`.DS_Store`、`__pycache__`，`cargo clean` 释放 329 GB 的 `target/`，随后重新编译内核 release 版（截图夹具与测试要用真实内核；删掉后夹具会显示“找不到 Sluice 内核”）。保留 `dist/`、`apps/macos/.build`、快照基线和 `promo/` 的宣传片。
- **验证**：设计检查 20 项通过；快照比对只剩亚像素差异（代理链弹框 1 pt 位移、守护弹框抗锯齿），记录后提交。

## 2026-12-04：请求页按 6.7 细节规则收拾（L1 界面，未提交，等用户看对比）

- **改动**：截断看内容（URL、规则值保留开头，节点名不截；策略列最小宽 88、理想 110，宽度不够时先隐藏）；没有读数写“—”（被拒绝或失败、两向都是 0 字节的请求，`DashboardRequest.bytesText`，表格与检查器共用）；只标例外（行首点只在拒绝或失败时出现，红色，判定取 `RequestDecision.verdict`；协议列改为次要色纯文字，不再是胶囊）；状态栏只放条数与例外（暂停、实时更新中断），“仅记录最近 2000 条”移到条数的悬停说明；检查器去掉与表格重复的“应用 · 协议”一行，字段改用 `Grid`（名称列右对齐、值左对齐、同一基线）。
- **表格列的根因修正**：第三次遇到列被裁、单元格空白。结论：SwiftUI `Table` 的列显隐交给它自己的 `TableColumnCustomization`；适配器只报告放不下的列并设置可见列的宽度（SwiftUI 不会按理想宽度排，交给它时时间列占满半张表，已实测否决）；可见列集合变化时表格按 `.id(visibleColumns)` 重建，旧布局的单元格不再残留（此前的“重载一次”只在部分情况下生效，已删）。重建会让表格回到顶部，只在跨过宽度切换点时发生。
- **验证**：虚拟机前台窗口 900 → 1100 → 1300 → 1500 → 1700 → 1300 → 1100 → 900 → 1500 → 1700 来回拖，每个宽度没有被裁或空白的单元格，节点名完整；状态栏、检查器字段对齐看过。设计检查与请求相关测试 60 项通过（1 项按条件跳过）。没看：深色、活动连接模式、面板窗口。
- **提交前**：应用全量 `swift test` 966 项，5 处失败已处理：面板窗口 960 宽时应用栏、检查器与表格放不下（检查器最大宽度改为给应用栏和表格留位，`DashboardTests` 通过）；`MenuLatencyControlTests`、`TakeoverInteractionTests` 期望按钮文字含“测试中”，而上次提交里的按钮已是“正在测试… 请稍候”（旧测试过时，改为检查“正在测试”）。快照：另一会话曾误接受全部基线（基线只在本机，无法从 git 恢复），之后的差异逐张看过后接受；字号与间距迁移带来的全局字形变化只在真实窗口的请求页与活动页核对过，其余页面待逐页核对。宣传片视频（`promo/*.mp4`，64 MB 与 680 MB）不属于本次改动，未提交。

## 2026-12-04：字号与间距落到令牌，补一致性检查（L1 界面，未提交）

- **规格**：`design-system.md` 6.6 改为直接取系统给的：字号是 macOS 文字样式（HIG：Title 2 17、Title 3 15、Headline 13、Body 13、Callout 12、Subheadline 11，SwiftUI `Font.TextStyle`），表格、列表、表单的行高与间距用系统容器；Sluice 只定页面版式的五个间距令牌（gutter 20、sectionGap 24、gap 12、inline 8、cardPadding 16）。例外只有侧栏导航 14、命令面板搜索行、10 pt 徽标字、固定图块内按比例缩放的符号。
- **令牌**：`DS` 的字号令牌改为文字样式（`display` .title2 半粗、`toolbarTitle` .title3 半粗、`heading` .headline、`body`、`bodyStrong`、`footnote` .subheadline、`code`/`codeStrong` .callout 等宽、`codeSmall` .subheadline 等宽）；旧名（label、small、caption、figure* 等）暂为别名；删去 `figure(_:)`、`figureUnit(_:)`。视图里的 100 处字号与 501 处非网格间距由 Codex 按固定规则迁移（排除活动页会话负责的四个文件和我负责的请求页文件，后者我自己改），我审查了排除名单与抽样替换。
- **检查**：`DesignTokenLintTests` 新增 `testTypeTokensAreTheSpecTable`（读 6.6 的表逐项核对 `DS`）、`testViewsWriteNoPointSizes`、`testSpacingIsOnTheGrid`；临时把 `heading` 改回 14、把一处间距改为 10，两项检查都报出后还原。活动页会话的四个文件暂列 `migrating`，由它迁移后删除。20 项设计检查通过。
- **验证**：release 版在虚拟机前台窗口看了请求页（1500）与活动页（1280）。没做：快照比对（字号变化影响全部快照，提交前统一核对）、其余页面逐页核对、6.7 细节规则（截断方向、空值写“—”等）的落地。

## 2026-12-04：界面底层规格与“底层先行”流程（L0 文档，没有改代码）

- **起因**：用户指出设计了两天、规范里的字号却没落到代码（`DS` 仍是 14、12.5、12 等），页面一轮轮推翻，“纯浪费时间浪费钱”；要求先把规范和流程定好再改代码。
- **文档**：`design-system.md` 新增 6.6（字号、间距、尺寸、表面与颜色用量的唯一数值表，含每个令牌的现值与目标值、允许的例外）与 6.7（截断、空值、数字、对齐、重复、常驻说明、强调手段、选中八条细节规则）；第 8 节改为四层落地（底层规格 → 令牌 → 部件 → 页面），下层没定稿不做上层；第 7 节记下这条决定。`engineering.md` 5.5 加“底层先行”；`design-review.md` 加第 0.5 节。全局 `~/.claude/CLAUDE.md` 与记忆加同一条教训。
- **待办**：6.6 的数值等用户确认；确认后按第 8 节步骤 2 迁移令牌、补一致性检查，再用请求页与活动页做样板对比。请求页检查器与应用栏方案 C 的代码已在工作区，等令牌迁移后一起核对。

## 2026-12-04：活动页按 9.4 收成四块（L1 界面，分出的会话，未提交，等用户看对比）

- **设计**：`design-system.md` 9.4 定稿。页面只回答“现在正常吗、不正常怎么办、流量从哪出去”，从上到下是结论、开始使用（未完成时）、出口路线、实时流量与活动连接；运行状态、接管开关、事件分别由侧栏、工具栏、铃铛负责，页面不重复。不新增判断。经过：草图前后改了六版，用户指出只顾被点到的一处、忘了规范、加了不必要的新判断；最后按任务、整窗分工、信息分级、规范与用户决定一起定。评审表第 0 节补了“草图同样按本表核对，参照物只取它负责的维度”。
- **改动**：`ActivitySummary` 加“下一步”（只在要动手时有，不复述按钮）和订阅留意项（`Core.subscriptionAttention` 读 `SubscriptionStatus.urgency` 1）；`ConclusionHeader` 把按钮放在下一步那行，按钮全是标准按钮；去掉信号带（`SignalTile`/`SignalStrip` 删除）与结论区重载按钮。`GettingStartedCard` 改为步骤行。`ExitRouteCard` 拆出策略组与节点两环（节点用 `Verdict.latency` 读 `LatencyClassification`）、出口 IP 为 18 半粗等宽并可复制、IPv6 出口在其下，去掉“出口 IP 详情”折叠与图标刷新，改为一个“重新检测”标准按钮；`RouteStep` 只追加 `verdict`、`prominent`、`copy`、`extra`（请求检查器共用，原字段与签名不变）。数据块只留实时流量与活动连接（顶端对齐，活动连接跳请求页）；请求排行、订阅流量卡删除；`TrafficStatsView` 搬到面板“流量统计”页（替换原累计表，`DashboardView.swift` 只改这一处）。没有流量时不再浮出“等待流量”，峰值写“—”。系统代理那一步的说明改为“打开侧栏或工具栏的系统代理”。
- **细节打磨（用户指出“和 20 分钟前没变化”后）**：没接管或内核未运行时，两块数据只写一句“接管后显示……”，不再显示 0 读数、空折线和 0 图例（`ActivityView.waiting(for:)`；运行且有流量才显示读数，接管后空闲写“暂无活动连接”）；去掉两块上方多余的“流量与连接”标题；Sluice 一环只写模式与接管方式，未接管不再重复“未接管流量”；经节点检测出口失败写“经这个节点检测失败”（节点就在左边一环），直连失败才用 `NoticeCatalog.explain`；复制图标改为次要色小号。
- **我造成的问题**：最后一次 `review.py --accept` 写入了 246 张基线，其中大部分是另一会话同时在改的共用字体令牌带来的全局字形变化，不是我审过的；已告知原会话。快照基线不进 git（只在本机），无法从 git 恢复；原会话提交前逐张目视核对全部快照并记录接受人和时间。约定：共享工作区里只由一处统一运行 `review.py --accept`，其他会话要记录核对先告诉它。
- **验证**：虚拟机 sluice-test（期间停过一次，已按有窗口方式重启）附着模式前台窗口：未接管 + 开始使用 + 节点超时（示例节点、无外网）在 1280、900 浅色与深色下看过；“不再显示”启动带焦点框、两块数据不对齐两处已修。`ActivitySummaryTests`（新增下一步不复述按钮、订阅留意项）、`DesignTokenLintTests`、`NetworkFeatureTests` 共 41 项通过。没看：接管后的正常态与出口 IP 成功（虚拟机无外网）、订阅留意项的真实数据、面板窗口“流量统计”页、两种工具栏显示模式（工具栏未改）。出口 IP 失败写“操作未完成”是改前就有的文案问题，未改。`IPInfoContent` 界面已不用，只剩 `NetworkFeatureTests` 引用，待定是否删除。

## 2026-12-04：请求页应用栏按方案 C 收拾（L1 界面，未提交，等用户看对比）

- **经过**：用户指出应用栏顶部“乱”（两排分段叠在顶部、带描边的“全部请求”）。先做了邮箱栏式的单选列表（处理结果与应用、主机混成一份），用户认为不如原来清晰，已撤回；再出草图比较，用户选方案 C，并否决了其中“拒绝后标红色数字”和“栏宽缩到 190 pt”两条。决定写进 `design-system.md` 第 7 节。
- **改动**：`DashboardRequestsView.applicationSidebar`：顶边“应用 / 主机”小分段、底边“全部 / 代理 / 直连 / 拒绝”小分段，各与表头和状态栏同高（`edgeHeight` 28 pt，表格状态栏也固定为这个高度）同线；中间“全部请求”与各行用主侧栏的行样式和选中（`SidebarSelection`）；含被拒绝或失败请求的行在条数前加红点（判定取 `RequestDecision.verdict`，与检查器同一来源）；按名称排序；主机名从前面截断。处理结果筛选为空时只由表格的空状态说明，列表不再重复。
- **顺带修的问题**：列从隐藏变回显示时已有行的这一列空白（SwiftUI `Table` 不为已有行补画），`fittingColumns` 在显隐生效后 `reloadData()` 一次。
- **验证**：虚拟机前台窗口 1500 宽浅色、深色；切到“主机”、选“直连”（表格只剩直连、主机行带条数）、选“拒绝”（空，只有表格空状态）；1100、900 宽应用栏按宽度收起。顶边、底边与表头、状态栏的分隔线逐像素对齐。没看：活动（连接）模式下的应用栏。

## 2026-12-04：请求页右侧检查器与决定链（L1 界面，第二阶段第一页，未提交，等用户看对比）

- **改动**：请求详情从表格下方的面板改为右侧检查器 `RequestInspector`（`RequestInspector.swift`，替换 `DashboardDetailPanel`）：主机与结果一行（判定点只在拒绝、失败、HTTP 错误时出现）→ 决定链（共用 `RouteChain`：规则 → 策略组 → 节点 → 节点服务器或目标服务器；规则点开规则页；手动策略组点开停留式列表就地切换，`RouteChoiceLink`）→ “新建规则”与“更多”（右键菜单的同一份 `RequestMenu`）→ 概要 / 处理过程 / HTTP 三段，区块只用小标题与细线。决定链由纯函数 `RequestDecision` 给出（`RequestDecisionTests`）；`DashboardRequest.hops` 记下策略的原名。工具栏“详情”改名“检查器”（`sidebar.right`）。
- **实测后改的设计**：系统 `.inspector` 在这个窗口里让表格和检查器失去工具栏下方的安全区（表头被压住），改为页面自己的右侧栏（`ResizablePane`，260 pt 起，至多留给表格 420 pt），`design-system.md` 模板 B 同步写明。最近请求的内核记录只有首个策略和出站，嵌套组（Proxy → 自动选择 → 香港 01）按各组当前选择补出，走不到记录的节点时照实写“现在选 X”；出口 IP 不按请求记录，链的最后一环是连接到的服务器。
- **顺带修的旧问题**：`RouteStep` 以标签作标识，两个“策略组”一环被画成同一个（链里出现两个“自动选择”、丢了 Proxy），改为按位置。请求表的列适配一直没生效（改前截图里末列被截断也存在）：直接改 `NSTableColumn.isHidden` 会被 SwiftUI 在更新时还原，强行改则重新显示的列单元格空白；改为列的显隐由 SwiftUI 的 `TableColumnCustomization` 持有，`fittingColumns(_:hide:)` 只报告放不下的列并设置可见列宽度，同时观察各列宽度与显隐，SwiftUI 还原后再适配一次。策略与下载量改为最后隐藏（检查器里都有）。弹出列表首项的焦点框去掉。
- **验证**：虚拟机 sluice-test 用 CI 附着模式（`~/ui-review/attach.sh`：手动起内核、应用 `SLUICE_E2E` 附着，不接管网络；虚拟机没有外网，请求都是失败，正好覆盖“失败”判定）与真实点击（`~/ui-review/click`，CGEvent）在前台窗口核对：直连、经两层策略组、单个手动组三种链；弹出列表切换；处理过程页签；“仅图标”“图标和文本”两种模式下 900、1000、1100、1300 来回拖，工具栏没有项进 `>>` 或并进同一胶囊，表格在每个宽度都没有被截断的列；深色模式 1280。相关测试 61 项通过（含 `DesignTokenLintTests`）。没看：活动连接（“活动”）下的检查器、HTTP 页签有内容时（需要 MITM 或明文 HTTP 成功的请求，虚拟机无外网）、面板窗口里的同一视图、深色模式窄窗口。

## 2026-12-04：接管开关移到侧栏，工具栏只放本页的东西（L1 界面，未提交）

- **起因**：用户看了照访达改好的工具栏，认为一排九项太多太乱；出了草图，用户选“侧栏加接管区、活动页工具栏也保留”，通知留在工具栏最右。
- **改动**：`SidebarTakeover`（侧栏底部“接管”组，系统开关，macOS 26.1 起）；`WindowToolbarTail(takeover:)` 只在活动页（`MainWindowToolbar(takeover:)`）放接管开关；策略页出站模式改为出口链开头的下拉（`modeStep`），引用关系进“更多”；节点页“刷新列表”进“更多”；各页 `ToolbarFit` 切换点按少了接管开关的宽度下调约 230 pt。
- **验证**：虚拟机（期间 sluice-test 停过一次，已按有窗口方式重启）看过策略、活动页宽窗口，以及请求、节点、策略、日志在“图标和文本”模式最窄 900 宽：都没有项进 `>>`；侧栏接管组与下方窗口行对齐。没看：深色模式、点按接管开关的实际切换（虚拟机里内核未运行，开关可点但未实测接管）。

## 2026-12-04：全部页面的工具栏与表面照访达（L2 界面，第一阶段，未提交）

- **规范**：`design-system.md` 第 9 节定稿：工具栏部件（`PageItem`、`PageChoice`、`PageSearch`、`PageStateButton`、`ToolbarFit`、`ToolbarShowsTextReader`）、内容区通则和每页方案；第 3 节骨架改为“标题单独在左、其余靠右”。
- **页面**：日志、请求、策略、节点、规则、出口守护、账号切换、配置页，高级配置窗口的规则集、模块、脚本、重写、DNS、代理服务（后六页由 Codex 按样板改，我审查并补了脚本分隔线和英文）。标题单独在左、不带副标题（macOS 26.1 起），页面操作行全部进窗口工具栏；表格平铺、条数进底部状态栏；策略组改为模板 C 的分组列表（`PolicyGroupRow`）；节点页去掉第二侧栏，加计数行（`NodeVerdicts`）；规则测试改为工具栏弹出框；守护页空状态不重复服务网格；活动页结论区去掉接管大按钮，出口 IP 失败原因用 `NoticeCatalog.explain`。
- **全局修正**：内容区系统分段被强调色染成实心蓝（第 7 节否决过），`GlassSegmented` 改用 `controlColor` 着色；空状态按钮改为次要；`ToolbarShowsTextReader` 观察窗口换工具栏（原先挂在主窗口时读不到显示模式）；搜索与通知 `visibilityPriority(.high)`。
- **验证**：虚拟机 sluice-test（macOS 27.2）release 版逐页在前台窗口看过，日志、请求、节点在“仅图标”和“图标和文本”两种模式、多个宽度下核对没有项被系统合并或进 `>>`（节点页最窄显示名称时由系统把刷新/添加收进 `>>`，搜索与通知保留）；策略页用虚拟机里的示例配置（`Default.conf` 已改为 5 节点 5 组，原文件备份为 `Default.conf.orig-before-ui-review`）。没在虚拟机里看：设置窗口、面板窗口（未改）、深色模式、macOS 26.1 以前的旧路径；配置页只看了概况视图。
- **检查与测试**：`impact.py`、`review.py`（92 张快照差异逐类看过后接受；第二轮无变化）；`swift test --filter "DesignTokenLintTests|NodeVerdictsTests|PageSnapshotTests|RulesLogsPageTests|ActivitySummaryTests"` 全部通过。设计检查拦下的问题已修：工具栏菜单统一声明 `toolbarMenu`（检查规则同步认它）、11 pt 与工具栏标题改用 `DS.footnote` / `DS.toolbarTitle`、规则测试弹出框用 `solidPopover`、代理服务页按钮用项目样式、英文键去重。`sheet-status-colours` 里旧开关胶囊多了浅灰底，部件本次未改，疑为本会话前已有的 `SystemGlass.swift` 未提交改动，未深查。
- **第二阶段（未做）**：请求页检查器决定链、出口守护已守护服务与保护选项改为列表和系统表单、重写与 DNS 页的卡片改为表格或表单、几页仍常驻的说明脚注、设置与面板窗口。

## 2026-12-04：主窗口工具栏照访达（L1 界面，日志页为样板，未提交）

- **做法**：主窗口改为常规工具栏（`.unified`），全部项用系统接口：`.toolbar(id: MainWindowToolbar.id)` + `ToolbarItem(id:)`，每项是 `Label` 图标，项间 `ToolbarSpacer(.fixed)` 各成一个胶囊；右键工具栏可选“图标和文本 / 仅图标”。日志页经 `PageToolbar` 声明整行：筛选 → 跟随最新 → 更多 → 搜索（`SystemSearchField`）→ 通知 → 系统代理 → 增强模式；其他页由 `MainWindowToolbar` 给出命令搜索、通知和接管开关（`WindowToolbarTail`）。接管开关是系统 `Toggle`；“跟随最新”是普通按钮，跟随时符号用强调色、暂停时正文色；通知是系统按钮，角标颜色表示最严重的一条。
- **实验结论**（虚拟机 macOS 27.2 实测）：`ToolbarItemGroup` 或相邻项会被系统合进一个胶囊，`ToolbarSpacer(.fixed)` 分开；`.searchable` / `DefaultToolbarItem(kind: .search)` 无论位置参数都被放到最右；紧凑工具栏不显示图标下的名称；系统 `Toggle` 开时总是实心填色（灰色调色后图标看不清）。页面与主窗口的尾部项若用同一标识，切到日志页时 AppKit 抛异常崩溃（已用 `owner` 前缀区分）。
- **验证**：release 版在虚拟机 sluice-test 里看过日志页（仅图标、图标和文本、跟随开/暂停）与活动页；没跑截图比对和测试（按要求设计定稿后再跑）；macOS 14–25 的旧路径只编译通过，没有实机看；其他页面的页内操作行仍在，待逐页迁移。
- **联网失败（用户选方案 A）**：删去每页顶部的 `NetworkHealthNotice` 卡片；状况由 `NoticeStrip.standingItems` 作为通知列表顶部的“当前”项给出（带“重新检测”），宣告它的 `app.network_offline` 事件在状况持续时由 `covers` 隐去，不重复。已在虚拟机看到“当前”项和按钮；去重后的列表没截到图（用户当时在操作虚拟机）。
- **筛选四段**：按用户要求用文字“全部 路由 系统 问题”（先做过图标，被否），系统分段控件。页面变窄时先把搜索框 200 → 120 pt，再把四段收成下拉；切换点按工具栏显示模式分两组（仅图标：830 / 750 pt；图标和文本：880 / 820 pt），`ToolbarShowsTextReader` 观察 `NSToolbar.displayMode`。用户发现的问题：最初在同一个工具栏项里换内容和宽度，拉宽跨过切换点后整行间隔丢失、通知叠进搜索框；改为每种形态一个独立标识的项后，900→1300→1000→1080→1130→1040 来回拖都正常。虚拟机实测：仅图标 960/965/1040/1045/900、图标和文本 1025/1035/1085/1095/900，以及在 1045 宽时切换显示模式，均无项进 `>>`，标题与四段间至少约 45 pt。SwiftUI 没有访达那种自动收起（实测五种写法），用户决定不改 AppKit 工具栏。这套工具栏因 `visibilityPriority` 要求 macOS 26.1，26.0 走旧路径（未实机看）。
- **接管开关**：按用户要求名字写在胶囊里，用图标加文字视图避免“图标和文本”模式下重复，文字定为 13 pt 常规；虚拟机里两种模式都看过。

## 2026-12-04：界面文档去重（L0 文档，没有改界面代码）

- **结论**：全局 `ui-change` skill 保留，但只作入口和通用兜底：在有自己依据的项目里只指向项目文档（Sluice：`design-system.md`、`design-review.md`、`engineering.md` 5.5 与 `scripts/ui/`），原第 6–8 节的检查清单与设计原则只给没有评审表的项目（EasyGPT 等）用；与 `~/.claude/CLAUDE.md`“界面”重复的原则从 skill 删除。
- **仓库**：`design-review.md` 改为只列检查项并注明出处，删去与 `design-system.md` 冲突的旧条目（页面操作行、页面 → 卡片层级、主按钮用实心强调色、强调色给主操作），补上导航、反馈、原始分辨率核对和官网管理后台三条；间距数值不再复述。`design-language.md` 开头加“已知冲突”对照表（活动页、页面操作行、字号表、控件高度两处自相矛盾、日志整行底色、卡片承载列表、主按钮），改正部件时删行。`docs/README.md` 文档地图更新 `design-language.md`、`design-review.md` 两行，“改界面”的阅读顺序注明 skill 只是入口。
- **没做**：`design-language.md` 冲突处的正文没有改写（等对应部件改到时一起改）；`design-system.md` 6.1 留给日志页工具栏的会话。

## 2026-12-04：界面设计标准与活动页样板（L1 界面，大档，等用户看样板）

- **标准**：新建 `docs/design-system.md`，作为界面设计的唯一依据。顺序是用户任务 → 窗口与入口 → 主窗口骨架（一层工具栏）→ 信息呈现（结论先行、数字带判定和参照、只突出例外、关系画成链、判定只有一个来源）→ 四种页面模板与各页归属 → 按维度分工的控件与视觉 → 用户决定。`design-review.md` 第 0 节改为结构检查，`design-language.md`、`AGENTS.md`、`engineering.md`、`docs/README.md`、`ui-change` skill 都指向它。
- **样板（活动页，模板 A）**：`ActivityOverview.swift` 新增判定词汇 `Verdict`；结论 `ActivitySummary`（纯函数，读取内核状态、接管、`NetworkHealth`、问题板，不另做判断）；部件 `SignalTile`、`RouteChain`（以后请求检查器的决定链也用它）。活动页的大卡片和三项事实换成结论区与四个信号格（接管、网络、默认出口、问题）；“IP 与归属地”卡片换成 `ExitRouteCard`（本机网络 → Sluice → 默认出口 → 出口 IP，完整详情默认收起）。接管开关只留在工具栏，结论区只在需要用户动手时给按钮。`AppEvents.standingProblems` 是“当前问题”的唯一读取处。
- **验证**：`ActivitySummaryTests` 8 项（优先级、各状态的判定与操作）；`DesignTokenLintTests`、`NetworkFeatureTests` 通过；`review.py` 渲染 73 个受影响快照，只有活动页 4 张变化（浅深色、820/680），已核对并 `--accept`。
- **第二轮（用户指出两处）**：①样板仍是一叠卡片，“出口 IP 详情”展开后 IPv4/IPv6 各带边框，落在路线卡片里（卡片套卡片）；②卡片 #FAFAF9 与页面 #F5F5F3 只差 2%，整页发灰。改为平铺：`Components.swift` 加 `flatSurfaces` 环境值与 `flatBlock()`（无底、无阴影，上方一条细线），活动页开启后 `card()`、流量区块、“开始使用”都按平铺画；四个信号合成一条 `SignalStrip`；详情去掉内层边框，只有一块网卡时不再重复“本机网络”。标准第 4 节加第 7 条“一个区块一个表面”，评审表加对应检查。
- **复盘**：①属于“只看了默认状态”——快照只有折叠状态，展开后的样子从没渲染过；②属于标准有漏洞——只写了不要大主卡、不套卡片，没写卡片什么时候能用。补的检查：快照新增 `activity-route-expanded`（详情展开）和 `activity-conclusions`（八种结论状态），以后改这里会在比对里看到；评审表第 0 节要求展开、折叠、悬停后都看表面。
- **快照不稳定**：两次渲染中“添加节点”“诊断”弹框各有一次整张变化（这次没改它们），属于已有的渲染不稳定，没有接受为新基线，保留原图。
- **没验证**：运行中的真实数据（流量、连接）在平铺下的样子只看了空状态；没有在真实窗口里看（玻璃效果、非活动窗口）；平铺只在活动页，其他页面仍是卡片，迁移前整窗会有两种做法并存；没做独立审查。

## 2026-12-04：界面流程收拢（只改文档与检查，没有改界面代码）

- **起因**：两个界面会话（已归档）一天在 `claude/system-design-spec-*` 五个分支上提交 20 多次，配色、图标、分段控件来回改，文档同时把 HIG 和 CDS 各写成“唯一依据”，界面没有变好。这些分支都没有合并，`claude/system-design-spec-toolbar` 的 `0c39b1a` 是归档前保存的未提交改动（未审核）。
- **从分支取回**：用户的界面决定与否决过的做法、整窗一致性检查，写进 `design-review.md` 第 0 节（依据按维度分工：控件跟系统、用量跟 CDS 的克制原则、识别保留 Sluice）；`design-language.md` 开头注明冲突时以第 0 节为准。提交前检查 `.githooks/pre-commit`（只做截图核对门禁和开发记录提醒，不跑测试）、`scripts/setup-hooks.sh`、会话开始时自动启用。`impact.py` 不再把注释、命令面板关键词和预览代码当成旧文案副本。
- **没取回**：分支的三层令牌、四档尺寸和配套测试（和未合并的界面代码绑在一起）；截图夹具不读本机状态的修复（混在界面提交里，以后单独做）。
- **流程**：`engineering.md` 5.5 改为流程不超过所在档，小档只交前后对比；一次一页，由用户看过再继续。
- **验证**：`impact.py`、`gate.py`、提交前检查各运行一次；临时改一处界面文案并暂存，提交前检查拒绝并给出指引，随后还原。没有运行 `swift test`（没改代码）。

## 2026-12-03：界面改动的机器核对（L1 流程与测试设施）

- **起因**：用户指出界面改动反复漏改、漏检，也少有主动的设计提升。原因是规则只写在文字里，靠写代码时记得；验证靠抽样截图；改动范围从用户点名处往外推，没有先查全。
- **做法**（流程见 `engineering.md` 5.5 节，评审表 `design-review.md`）：
  - `scripts/ui/impact.py`：按声明（类型、扩展、修饰符）建视图依赖图，从 diff 找出受影响的快照、没有快照覆盖的改动视图、别处还留着旧说法的文案、缺英文的新文案。模型不会连到视图，否则经 `Core` 每页都会连到全部页面。
  - `SnapshotBaseline`：图像不同时写出变化区域的前后对比图（原始分辨率）和 `changes.tsv`；无基线的新图也会列出。空与出错状态（`AcceptanceSnapshotTests`）改为默认比对，加载状态仍只导出。新增窄窗口 680 的页面基线（只存本机）。
  - `scripts/ui/review.py`：只渲染受影响的夹具（浅色、深色、默认宽与 680），只列出有变化的图，超过六张另拼总览；`--accept` 更新基线并写核对记录，`--waive` 记录不影响显示的理由；没有快照覆盖的视图要写明怎么看过。
  - `scripts/ui/gate.py` 接入项目 Stop hook（`.claude/settings.json`）：有视图或界面文案改动、但没有绑定当前 diff 的核对记录时，不让会话结束。
  - 新增 lint `testCopyFollowsTheGlossary`（设计语言用词表、第二人称、“…中…”）与 `testTranslationKeysAreWrittenOnce`。
  - 全局 `~/.claude/CLAUDE.md` 的界面清单、设计原则和管理类界面规则原样移入用户级 skill `ui-change`，全局只留一条指引。
- **顺带修正**（工具首次运行时查出）：45 处“测试中…/处理中…”等改为“正在…”，“兜底规则”“还没有节点”“由你负责”“你的密码”按用词表改；英文表去掉 14 条重复键（保留实际生效的后一条），补 5 条缺失英文。`AccountRefreshButton` 原先靠隐藏的长标题预留宽度，“正在刷新…”多一个字，就把 680 宽的“已保存账号”标题行挤成两行；改为刷新时在原处显示小转圈，标题宽度不变（设计语言“加载反馈在原处”）。
- **验证**：故意改一句文案，影响清单、裁剪图、accept、门禁放行、再改即重新拦截、还原，整个来回走通；两条新 lint 临时还原旧写法后确实报出；这次自身的改动用 `review.py` 核对：11 处变化，扩展页的换行修复后剩 6 处，均为预期；`sheet-profile-entry-dark` 一次 1.14% 的差异重跑后消失，属偶发渲染，未查明。`swift test` 全量通过（947 项，0 个意外失败）。
- **未验证**：Stop hook 只用命令行模拟过（退出码 2 和提示），没有在新会话里实际被它拦下过；桌面账号卡片的文案改动没有在真实窗口里看过，依据是同一位置更长的文案已能放下；时间约 45 秒（单页文案）到 3 分钟（改到共用部件）。

## 2026-12-03：当前源码完整互通矩阵复跑（验证，未改代码）

- **起因**：用户追问已列问题是否仍存在。核对发现最后一次完整矩阵 `matrix-socks-activity-final` 跑在 `3f3dfe2` 之前，当前源码只有短重复证据，因此重跑完整矩阵。`3f3dfe2..1e9b105` 未改 `src/`、`vendor/`。
- **条件**：`cargo build --release --locked`，内核 SHA-256 `89c34c5f…`；protocol-peer 由当前源码重建（旧二进制早于 `34ea1a8` 的源码改动）；hysteria1 与官方 darwin-arm64 摘要一致，juicity 为官方 v0.5.0 包；其余参考程序沿用 `/tmp/sluice-history-interop/tools`；SSR 用 Homebrew OpenSSL 4.1.0 libcrypto 与自编译 libsodium 1.0.22（与上次相同）。只用 loopback，未改系统代理、Helper、TUN 或电源设置。
- **第一轮 `matrix-head-1e9b105`**：134PASS/23FAIL/2缺参考。其中 21 项（SSR 20 组合与 ss-chacha20-original）是我漏传 `--ssr-libcrypto`/`--ssr-libsodium`，参考服务端未启动（`libsodium not found`），属设置错误；其余失败只有 juicity 两项。结果原样保留。
- **第二轮 `matrix-head-1e9b105-2`（有效）**：155PASS/2FAIL/2缺参考。失败仅 juicity/juicity-cubic 的 4096 字节 UDP 被参考端截为 2058 字节（与历史相同，参考端缺陷）；snell-server-4.1.1/5.0.1 缺 macOS 参考。与上次相比，`relay-ss-2022-…-tuic-native-cubic` 由 FAIL（休眠恢复主动关闭）变为 PASS，没有由 PASS 变 FAIL 的项。两轮内核日志均只有首代 `network online`，无唤醒或恢复关闭事件。
- **对照修改记录后的分类**（逐批失败与提交时间对照）：
  - WireGuard 并发超时只出现在 12-02 13:51、13:54 两批，`34ea1a8`（19:32）把两个测试节点改为独立参考身份后，8 次完整矩阵未再出现：夹具问题，已修。
  - SS2022→TUIC 与 SS2022 并发：12-02 22:06 一次与 `matrix-isolated-2` 的直连并发 RST 有 `woke … renewing` 与恢复关闭日志，属休眠恢复主动关闭；12-02 13:49–13:54 的几次无唤醒证据，此后没有相关行为修复（`34ea1a8` 对 `src/tuic.rs` 只加错误阶段；`64ee3be` 换用的 vendored quinn-proto 与原 crates.io 0.11.19 归档摘要相同，补丁默认不变），未查明。
  - Snell v3 obfs-tls TCP EOF：有数字码证据的一次是固定 mihomo 参考端拒绝合法拆帧（`92e98b4` 记录），其他旧 EOF 未逐个对上。
  - UDP32 首个回包丢失（Trojan TLS、Trojan/VLESS gRPC、Snell v3）：没有对应修复提交；最近一次 12-03 02:08 所用内核已含全部 SOCKS UDP 修复，未查明。
- **结论边界**：当前源码完整矩阵中以上各项均未复现，但未查明的两类（UDP32 首包丢失、无唤醒证据的 SS2022→TUIC）不以重跑通过结案。juicity 截断与 Snell 4/5 缺参考是参考端条件，不是 Sluice 的失败。上一版本条记录曾把 WireGuard、带唤醒证据的 SS2022→TUIC 与 Snell obfs-tls 也写成“根因未取得”，与证据不符，已按本分类改正。

## 2026-12-03：打包 2.1.9 Apple Silicon DMG（本地，未发布）

- **范围**：用户明确要求一个 Apple 芯片 DMG；以已提交源码 `1e9b105` 运行 `BUILD_ARCH=arm64 scripts/build-dmg.sh`，使用官方 API 的授权公钥和仓库 Sparkle 公钥。版本沿用源码 2.1.9，构建号 `20261203100851`，ad-hoc 签名、hardened runtime，未公证。
- **产物**：`dist/Sluice-2.1.9-apple-silicon.dmg`，25,279,231 字节；SHA-256 `27cbfe410cfe9ebd2831ecfaa7e9e22a44d9f9bc2e2788211828e9a4e98947a8`，旁置 `.dmg.sha256`。构建日志在忽略目录 `ci-logs/package-2.1.9-arm64/build.log`。
- **验证**：Rust 与 Swift release 构建成功；`hdiutil verify` 通过，只读挂载核对版本、构建号、arm64 更新源、授权公钥及 Sparkle 公钥；主程序、Helper、内核、菜单栏程序及两份独立账号扩展均为 arm64，严格代码签名验证通过，前四者 hardened runtime 通过，应用深层签名与 Applications 链接通过。内核 CLI 不支持 `--version`（退出 2），不将该调用记为版本检查通过；本轮未重跑源码测试，沿用前条同源码相关验证记录。
- **交付边界**：只生成本地安装包，未构建 Intel 包、安装应用、操作 Helper/代理、提交推送或部署，未更新官网、更新源和远程模板；既有真机/NE/协议稳定性待验项保持，见“当前状态”和“规划”。

## 2026-12-03：控件改用系统Liquid Glass（L1，已提交 `e096a6a`）

- **起因**：用户要求按Apple Liquid Glass规范设计，按钮尺寸与字体按官方，参照访达与Claude。Claude桌面端是当前运行的宿主应用，按规则不能截图，以访达和系统控件实测值为准；尺寸由SDK里系统控件自报，不按截图估计。
- **改动**：新增`SystemGlass.swift`；四种按钮样式改为系统`.glass`/`.glassProminent`，下拉、分段、`controlSurface`、`solidPopover`、滚动边缘改用系统实现；`DS.controlHeight`等改为系统尺寸，旧尺寸改名`legacy…`；切换按钮与搜索框改用系统13 pt常规字体；新增`DesignTokenLintTests.testGlassComesFromTheSystemStyles`（临时违规文件确认能报出）；页面快照新增`SLUICE_LIVE_CAPTURE`实窗审查。文档：design-language、test-matrix、AGENTS。
- **验证**：在实窗审查里亲眼看过（非活动窗口外观）：状态色、交互状态、外观设置（浅/深）、活动（浅/深）、请求页；尺寸24/28/36、胶囊、13 pt常规字体、系统下拉箭头、分段控件与访达一致，深色有玻璃。`swift test` 940项，2项截图对照因基准图未重录失败（预期），第一轮另3项失败第二轮未复现。
- **活动窗口复核**：审查窗口挂起时处理事件，用户点击后成为前台。前台下确认：主按钮为系统蓝色玻璃、白字常规；活动、请求、策略、守护（浅/深）、通用设置、交互状态、状态色逐张看过。顺带修了三处：下拉菜单被SwiftUI画成灰色实心胶囊（改为系统玻璃包无边框菜单，度量同玻璃按钮）；调用处给标题/图标设小字号会把按钮撑小（固定系统16 pt内容区，常规24、图标正圆）；`TogglePill`在内容里误用工具栏36 pt（加`toolbar`参数，只有工具栏两处为36）。
- **控件层收尾（同日）**：用户确认按“控件层统一、内容层保留”。补齐：请求详情三个菜单（原为灰色实心弹出）、自绘分段开关（请求排行、新建配置模板）改系统分段控件、请求详情页签胶囊选中、通知条与面板铃铛（铃铛改常规24 pt）、设置侧栏搜索（28 pt）、桌面卡片图钉（系统圆形按钮）、“…”按钮（24 pt圆）、节点地区标签对齐24 pt/13 pt、16处只有图标的按钮改`InlineIconStyle`（命中区≥20 pt，原最小13 pt）、聚焦框等描边统一`ControlShape`。状态圆球试过系统玻璃后改回：系统在非活动窗口把着色玻璃压灰，状态颜色会消失。**审查中发现验证环境缺口**：每个窗口根部设`.tint(DS.accent)`，系统会给`.glass`染色——真实应用里普通按钮全部变蓝，而夹具没有根部tint，之前的截图没暴露；已让普通玻璃按钮`.tint(nil)`、菜单按角色定标题色，并让四个截图测试的根部与应用一致。新增自动检查3条（菜单必须声明样式、图标按钮命中区、夹具根部tint），每条都用临时违规确认能报出。全部对话框与页面在实窗中逐个看过（浅色全量、深色抽查；部分在非活动窗口外观下），基准图重录，`swift test` 943项全部通过。
- **合并与推送**：用户要求提交、合并、推送并停止测试。`claude/elegant-raman-d0ec80`（`640d79b`，测试夹具首次执行移出时限）已合入`main`；合并后没有再跑测试（两条线改动的文件不重叠，开发文档冲突已手工合并）。两个宣传片视频（4K 680 MB 超过GitHub 100 MB单文件上限，1080p 63 MB）未纳入版本管理，保留在本地`promo/`。
- **未验证/待定**：620 pt窄窗口与空/加载/出错状态未在实窗里看；深色只抽查了活动、守护、节点、设置外观、引导等；macOS 14–25旧外观未在旧系统验证；页面头部控件未移入窗口工具栏；真实安装的应用（带真实内核）未运行。

## 2026-12-03：复审最近提交与历史互通失败复测（L2，已提交 `3f3dfe2`）

- **审查范围**：`376b751`..`92e98b4` 六个提交（暗唤醒测试隔离、gRPC/SOCKS返回链日志、UDP源站证据、SS/SS2022/SSR关闭传播、SOCKS UDP关联回收、Snell错误阶段）。关闭传播、Snell阶段上下文、互通设施证据拆分未发现问题。
- **发现与修复**：`77d8709` 中flow元数据仍只按上行60秒淘汰，关联按双向活动保留。仅下行的目标在上行静默60秒后被移出`live`列表并删除回复标记，关联照常回包：`Guard::audit`与`/v1/connections`关闭只作用于列出的连接，此后既看不到也关不掉这条流。改为flow与回复任务共享同一活动时间（成功上行移交、完整回送给客户端时更新），淘汰与TUN入口`UDP_IDLE`语义一致；标记结构`SocksUdpMarker`只是同一事实的共享引用，不是副本。原测试补断言：t=92仅下行仍在列、t=153仍在列、关闭后不再回包；修复前两种关联方式均报红（`a downstream-only flow must stay listed`），修复后23项入站回归通过。网络登记仅SOCKS回复闭包指纹变化，生命周期不变，复核后记录。用户指南与测试矩阵同步。
- **验证**：完整`cargo test --locked`为812PASS/1既有忽略，采样7PASS/1子进程入口，Clippy all-targets通过。
- **历史失败复测（当前源码正式bin `89c34c5f…`）**：trojan-tls、trojan-grpc-tls、vless-grpc-tls、snell-v3-mihomo、snell-v3-obfs-tls、ss-2022-blake3-aes-256-gcm、SS2022→TUIC relay各12轮、每轮3次新UDP关联，84PASS/0FAIL，内核日志无唤醒/恢复事件。Trojan UDP32历史失败（`matrix-udp-owner-final`）取证：xray记录accepted udp、源站`echo_sent`到xray端口，Sluice无首个回包、无读取错误，五秒内下载循环没有收到任何帧。独立对照同一xray服务端：Sluice与mihomo客户端（配置无DIRECT成员）各300次新关联、900次回包0超时。单独负载下两端都不复现，无法归因于Sluice或xray；历史失败均出现在完整矩阵负载中，保留FAIL不结案，下一步在完整矩阵中同时开启xray debug与内核debug捕获失败窗口。
- **提交说明**：SOCKS UDP修复单独提交为`3f3dfe2`；当时工作区里的按钮样式改动属于同日的Liquid Glass改造，另行提交为`e096a6a`。

## 2026-12-03：测试脚本夹具的首次执行移出时限（L1测试设施，已验收）

- **取证**：`CodexWorkerPipeTests.testCancellingAndTimingOutAWorkerKillsItsTermIgnoringDescendant` 在全量 `swift test` 偶发“worker did not initialize”。加临时计时后跑 4 轮全量（均通过，未自然复现失败），从 `Process.run` 到 Python 脚本执行第一行用了 0.03～1.61 秒（8 次，多数 0.5～1.3 秒），而脚本自身从第一行到写出子进程标记只要 2～3 ms，单独执行 `/usr/bin/python3 -c pass` 也只要 0.02 秒。
- **根因（实验确认）**：新写出的可执行文件带 `com.apple.provenance`（不能移除），macOS 在它第一次执行时做安全评估；同一脚本第一次执行 0.3～1.1 秒、第二次 0.00～0.03 秒，内容相同的新文件仍要重新评估，把脚本交给解释器当参数则不触发（0.02 秒）。测试的 2 秒时限从启动算起，把这段随系统负载变化的评估也算了进去：评估超过约 2 秒时，时限先到，子进程还没 fork，标记文件也不存在。12-01 的“冷启动”重试和 `testClosedWorkerInput` 的 30 秒时限是同一原因的补丁。
- **设计**：新增测试支持库 `Tests/SluiceTestSupport`（`SluiceTestSupport` 目标，只给测试用）。`FixtureExecutable.write` 是测试创建可执行脚本的唯一入口：写入后在 shebang 下插入只响应 `--sluice-fixture-prepare` 的退出行，先在任何时限之外执行一次，确认正常退出才返回（不正常即测试准备失败，而不是被测结论）。之后的计时只包含已评估文件的普通启动。时限阈值、被测代码和“取消与超时都要结束忽略 TERM 的子孙进程”的断言都不变；`testDeadlineKillsAndReaps…` 去掉三次重试，改为必须在时限内到达 TERM 陷阱。同类夹具一并改用：`CodexWorkerPipeTests`、`GroupTestStreamTests`、`SystemTests`（配置检查）、`CodexRPCTests`、`CodexServerLifecycleTests`。
- **自动检查**：`FixtureExecutableLintTests` 扫描全部测试源码，写入文本后三行内设置执行权限即报错；临时还原 `SystemTests`、`CodexRPCTests` 旧写法时报出 `SystemTests.swift:127`、`CodexRPCTests.swift:30`。另测 sh 与 python 夹具准备时不运行正文、真正启动时运行一次。
- **验证**：修复后带计时连跑 6 轮全量 `swift test`，941 项（11 项既有跳过）全部通过，启动间隔 0.022～0.037 秒（修复前 0.03～1.61 秒）。相关 6 个测试类单独通过。用 28 个占满 CPU 的进程加 12 路新脚本首次执行做合成压力，旧写法 4 次仍通过（评估只拉长到 0.5～1.1 秒），所以旧失败本身没有在本机复现，结论依据是上面的计时与对照实验。只改测试，未改生产代码；未改本机网络。

## 2026-12-03：Snell错误阶段与独立拆帧控制（L2诊断，已验收）

- **诊断根因与实现**：TCP try_join错误原本只经is_ok决定复用，内部认证/截断/服务端拒绝被丢弃，TLS客户端只见EOF。先以盐截断红例确认缺阶段，再给Framing标盐/长度/正文读取与认证Context；TCP worker匿名单调trace、version/obfs枚举、upload/download及数字command/errorcode记录错误链，不输出远端原始错误文字、key/salt/nonce/payload/path。原try_join取消、成功复用条件/容量、阈值和重试均不变；UDP同用Framing阶段，但其worker错误传播不在本项验收范围，客户端drop没有结束日志也不能反推成功。
- **自然失败证据**：snell-stage-repeat两类25轮49PASS/1FAIL/3缺参考，TLS obfs首轮0.01秒顺序EOF对应Snell TCP9 download server rejected tunnel。数字码版snell-origin-tap-codes两类20轮39PASS/1FAIL/3缺参考，TLS obfs第13轮并发EOF，TCP205收到Command2/error101；通过origin_peer55957、单调时间与阶段对齐，tap flow205向源站完整转发0字节即EOF，源站回7字节TLS alert后关闭。后续tap shutdown的ENOTCONN发生在两侧EOF之后，不是最初关闭原因；两个205编号相同本身不作为强身份。其他3并发等待barrier超时属于同项传播，不删原结果。
- **独立机制控制（未启动Sluice）**：固定当前mihomo参考，经受控loopback SOCKS上游，raw Snell v3客户端发目的头后等reference开始上游握手；完整帧在放行上游前发送时目标ping/返回pong；合法拆分先发18字节认证长度，再放行握手、最后发原正文时，参考Command2/code101 RemoteEOF，目标0字节。每次随机salt、独立临时二进制，主侧4完整/4拆分与独立监督2完整/2拆分结果一致，无fixture错误。pinned源码tunnel/tunnel.go在dial成功后SetReadDeadline(now)取消预读；shadowaead.Reader.read已认证length并推进nonce后，正文ReadFull超时直接退出而不保存长度/部分正文，下次从新length重来，不能恢复该读取进度。证实固定参考对合法拆帧失败，不需要修改Sluice合包或延时；自然失败同拒绝路径有证据，但不泛化所有旧EOF、UDP或其他握手超时。需要健康参考/官方服务端完成互通结案，原FAIL仍保留。
- **控制边界与保留批次**：最初主侧固定salt full/split/full/split均满足前置并同样2成功/2拒绝；监督最初固定salt批次只有首项有效、另3项协调超时，明确是fixture前置FAIL，不能追认重放或协议失败。随机盐/独立编译的新批次才作监督确认。额外完整帧在SOCKS完成后延迟50ms控制三类4轮12PASS，只说明简单延迟不稳定复现；不能以此修改正式用例。先前tap-1为39PASS/1plain Snell UDP32超时，TCP320连接均握手完成，该UDP源站echo_sent有效、仍未解回包，不用TCP拆帧缺陷解释。tap只取初次recv前12字节不能普遍当完整TLS记录；sendall错误时计数仅已确认完整转发量，不估算部分字节。参考build revision0455d0d28c4526937380505153e65a843d8612e8，保留buildinfo与实际二进制摘要，不把dirty标记推断为已知补丁内容。
- **验证与交付**：5类帧错误（盐/头/体截断，头/体认证破坏）及既有全版本认证/复用/关闭共Snell6PASS，独立监督两次6PASS。最终全量812PASS/1既有忽略、采样7PASS/1子进程入口，Clippy all-targets、正式bin与登记/diff通过；只更新已复核TCP worker闭包指纹。按授权提交、合并并push，2.1.9源码仍不打包/部署。原始脚本/日志、独立raw客户端、pinned上游源码与私有测试身份在/tmp/sluice-local-completion/snell-*及reference-source/pinned；测试私钥目录不上传。健康参考、Linux/NE/公网及Muse长跑条件见规划，余下UDP/握手本机调查继续，不标全部完成。

## 2026-12-03：SOCKS UDP关联回收与仅下行兼容（L2，已验收）

- **取证与根因**：原flows的4096限制与60秒淘汰不约束assocs，后者只get/insert，alias/guard逐目标通道跨空闲窗口保留；已关闭tx条目也不删除。真实SOCKS+raw测试pipe、暂停/推进/恢复Tokio时钟确认目标已淘汰而关联仍持rx，两项红例分别在首alias/最后共享引用退出检查失败。不是把普通全锥每目标都称为泄漏，也不把此缺陷作为历史首包丢失原因。
- **实现与兼容**：flow同处持LiveConn、完整关联键与成功上行时间；条目持tx/回复AbortHandle，删除/替换即取消对应回复，控制JoinSet仍总回收并清完成句柄。关联map硬限4096，先清理再拒新key，不驱逐活跃，共享复用仍受目标数4096限制。首批发送失败不登记新flow/关联/子任务，closed通道可重建。合入前自审补出合法仅下行兼容：旧flow上行TTL只是记录淘汰，不能直接当transport寿命；t92实包断流红例保留后，改为关联独占最后实际双向活动（成功上行队列移交或完整OS回送才更新，锁不跨await），无活跃引用且双向空闲60秒才回收。最后引用显式关闭则立即退休，入口提前删除closed与周期清理都覆盖，共享其他活跃引用保留。常规清理依赖主循环，不承诺阻塞发送中绝对60秒销毁；已移交数据不追溯撤回。
- **红绿与独立监督**：原alias/shared两红、下行兼容一红均转绿；23项入站回归覆盖真实TCP/UDP、t61部分空闲保留/t92仅下行仍活/再静默61秒回收及重开，guard键隔离/marker、4096真实键map边界、首send失败无新flow、失效通道重建。冻结时钟并保持测试可运行，断言下一包的显式关闭重开发生在同一时刻，避免cleanup偶然掩盖入口缺口；另验共享一关闭保留/最后关闭优先。独立只读监督纠正并复核仅下行兼容及23PASS，无阻断，原21PASS只作中间批次。
- **最终验证**：完整cargo test --locked为811PASS/1既有忽略，采样7PASS/1显式子进程入口，Clippy all-targets、正式bin构建、登记与diff检查通过；未改Swift不重复全量。source/core身份在socks-activity-inputs.json，独立监督7源码摘要及core摘要均MATCH；仅已复核SOCKS回复闭包更新登记。中间809项与matrix-socks-idle-final155PASS/2FAIL/2缺参考不冒充最终源码结果。
- **完整互通与精确归因**：最终matrix-socks-activity-final154PASS/3FAIL/2缺参考，juicity两项4096截2048保留；SS2022→TUIC在sequential_tcp0.55秒Remote end closed。03:05:50Z起日志明确woke after238s→network代次3→system-woke config reload→closed1connections opened while network came back→relay ended closed via control API；四条TLS源站握手均ready，此条有直接恢复策略关闭证据，不应说成8秒握手黑洞。独立监督另确认旧matrix-isolated-2的SS2022四并发RST窗口00:41:08Z woke365s→00:41:09Z四个并发TLS全EOF→closed4恢复连接，同属该具体恢复关闭。其他历史握手/AEAD/UDP首包故障及最新短批Snell EOF窗口未见恢复事件，不能由同批存在wake泛化。随后不抑制真实恢复行为、不重试改PASS，以同源正式bin做六类各6轮短验证，socks-activity-short35PASS/1FAIL/3缺可选参考（筛选批次），Snell TLS EOF失败窗口无wake事件，原FAIL保留。未改系统电源/代理/Helper，未启动长跑。
- **交付与后续**：按授权提交、合并并推送main，源码2.1.9未打包/发布/部署。下一步继续按具体失败窗口取证，不把本轮PASS当历史稳定性结案；客观暂缓原因/恢复条件与Muse长跑分工保留在规划。原始证据在/tmp/sluice-local-completion/socks-idle-*、socks-activity-*及matrix-socks-activity-final，测试私钥原始目录不上传。

## 2026-11-29 – 2026-12-02 的记录（按主题摘要）

逐条全文：`git show 201e67d:docs/development.md`（“开发记录”一节）。

- **协议与 UDP 的正确性**（12-01–12-02）：SS、SS2022、SSR 的 UDP 在发送队列满时也能响应客户端关闭（关闭改为包住整个 worker）；SOCKS 回复任务归控制关联所有，关联结束即取消；UDP 出口守护论证后保留独立的出口证据，许可在交给发送队列的同一把锁里复核（`8deae57`）；H1 只放宽 DATAGRAM 帧上限、接收端同样校验；WebSocket 短帧在等待下一事件前提交；H2 无效参数不再悄悄退回默认传输。设计见 `design-notes.md` 对应各节。
- **网络事实与自检**（12-01）：NE 的物理 DNS 与恢复判断收回 Rust；路由、DNS、转发与 pf 的持续复核及结构化自检；Helper 的 pf 意图与执行分开，限时工具运行；生产异步与系统调用登记（`resources/network-audit.json`）；Linux 路由器实验室开发完成，没有真实拓扑可执行。验证到虚拟机。
- **隐私与守护**（12-01–12-02）：ECH 显式开启时经已验证的出口重建 HTTPS 记录；UDP/QUIC 独立出口检测；部分或空节点范围贯穿全局出口和停机菜单；Muse 桌面应用 `com.meta.endo` 与图标；Claude Duet 并入 Claude 守护；模板服务地区排除（AI、TikTok）。
- **审查与服务端**（12-01–12-02）：历史改动续审完成；闲置服务的访问标识与守护明细改由维护器按保留期清理；网关正文接收加总期限；订单 CSV 与列表共用筛选；永久席位可保存；Token 用量只采信日志 workspace 与桌面时间线，旧聚合保留；关闭账号扩展后恢复与通知任务随之退休（`69b38a7`、`357dde1`）。服务端未部署。
- **验证设施**（12-02）：互通源站把“收到、已发送、失败”分开记录，更正了此前“源站已回送”的过度结论；单元测试不再读取宿主的暗唤醒状态；加入 Hysteria v1、juicity、sing-box 服务端的官方参考；长跑采样支持 Linux（短测 67,558 连接、0 失败）；Muse Linux 任务书；配置复制、删除与整包恢复整组撤回。
- **界面验收**（12-02）：常规页面、表单与高级配置页补浅深色原图与窄窗口、空、加载、错误夹具；修复节点来源摘要挤压、未打包时的语言判断、规则编辑器截图的顺序依赖。
- **IPv6 与出口保护**（11-29–11-30）：IPv6 由 `ipv6net` 唯一判定、增强模式与系统扩展双向跟随（根治“微信图片”问题，复盘见 `postmortems.md`）；维护循环始终运行；IPv6 替换期间不撤保护、NE 设置串行确认、升级退出保留断网保护、STUN 覆盖原生与未知进程；Meta 二十个域名族。对“账号中心显示上海”和“更新后是否泄漏 IP”只读核查，没有取得登录源 IP，未归因。
- **网络是否可用**（11-29）：唤醒后成批的更新失败与出口检测失败，根因是各处自己判断网络；改为 `netstate` 唯一判定，后台联网工作先等它（根治）。
- **发布与部署**：2.1.3（11-29，`6e674f9`）、2.1.4（`6df3341`）、2.1.5（`15df853`）、2.1.6（11-29，`28a3ec7`）、2.1.7（11-30，`4321af8`）、2.1.8（12-01，`2f55fd1`），细节见 `release.md`“发布历史”。期间取消通用包、发布复用缓存、部署改为只做改动对应的步骤，网关在 `/api` 响应里带最新构建号让在线的应用立即得知新版本。
- **界面与体验**（11-29–11-30）：排序、实时数字、加载状态、出现与消失的过渡统一；规则页键盘操作；弹框统一外壳；额度提醒改为滑动条；账号页卡顿按类消除（页面重绘时不再整体重算用量报表）；字号与次要文字对比度按 Claude 桌面端校准（用户已确认）。
- **管理后台**（11-29）：守护审核混入 IP 地址（应用与服务端的域名判断只看字符集）已修；后台重做，概览以待处理队列开头，状态只有一种说法。
- **文档与方法**（11-30）：建立文档地图、开发规范与架构文档；2026-12-04 又按单一主流程重整（见本文件最上面）。

## 2026-11-26 – 2026-11-28 的记录（按主题摘要）

只留结论和仍然有用的线索；逐条全文见 `git show 58a3c4b:docs/development.md`。这期间发布了 2.0.3–2.0.6、2.1.1、2.1.2，见“发布历史”；用户要求时打过多份 Apple 芯片测试包（`dist/archive/`）。

**网络接管、隧道与断网保护**
- 隧道对连不上的目标不回应（11-28，根治）：ipstack 收到 SYN 立即回 SYN-ACK，连接丢弃时不发复位，应用只能等超时。补丁（`vendor/ipstack/SLUICE-PATCH.md`）把 SYN-ACK 推迟到连上上游之后，失败回 RST；UDP 失败回 ICMP 端口不可达（`IpStackUdpStream::refuse`）。设计见“关键设计”与 `engineering.md` 第 2 节“出错的回答要和真实网络一致”。
- 微信 IPv6（11-28）：首次用阻断路由处理“启动时没有 IPv6”，11-30 发现不完整，由“IPv6 跟随网络”取代。
- 退出后重开误报泄漏（11-28，根治）：泄漏扫描把只发出连接请求（SYN_SENT）也算作泄漏。重定义为“流量确实离开”：TCP 只算已建立（`process::tcp_reached_peer`），断网保护开着时的 UDP 不算。
- 负载高时误判换网、断开全部受守护连接（11-27，根治）：读网络的外部命令超时返回空，被当成“没有网络”。改为进程内读取（`sysconfig`），读不到就是未知、保留上次读数（`policy::NetworkEnvironment::read`）。
- 断网保护拦住全部账户（含 root 与系统账户），只按内核组 `CORE_GID` 和内核自己的 utun 放行；配置属于 root、不拆分进程时内核同样设这个组。
- 辅助程序更新偶尔失败（11-28）：重新注册后只等 3 秒，常落在新旧版本切换中间。`HelperClient.waitUntilReady` 每 0.5 秒检查、最多 20 秒。

**内核降权**（11-28）
- 第 4 步：辅助程序启动的内核降为配置所属用户，netops 留 root（设计见“关键设计 → 内核降权”）。
- 出站套接字由 netops 建立：开着隧道时 macOS 的“本地网络”隐私拒绝普通用户进程自建套接字连局域网（虚拟机实验确认）。
- 本机虚拟机测试脚本 T-86（`scripts/vm/`）。

**出口守护与 fake IP**
- Gemini 桌面应用登录不了（11-26）：fake IP 原有两张表、只有隧道会还原，改为一张表 `fakeip::Pool` 与唯一入口 `Router::destination`（见“关键设计”）。
- Gemini 网页登录（11-26）：程序访问受守护服务的那一刻，断开它此前未经守护的伴随连接（用户确认的规则，`Guard::visited`、`close_unguarded_companions`）；登录页停留超过 10 分钟后伴随窗口过期，用户决定不修。
- “未经 Sluice 连接”误报（11-28）：`guard::in_tunnel` 漏了隧道的 IPv6 网段。
- 只开系统代理时守护显示“守护中”（11-28）：改为“部分生效”并给出“开启增强模式”（`Core.guardCoverageGap`）。
- 守护主机审核被多家共用的主机淹没：服务端 `guard::SHARED_HOSTS` 不保存这类上报；守护使用统计（`guard_usage`，schema 14）。

**问题与提示**（11-27–28）
- 内核按代码上报问题，应用只有一份文案目录（`problem`、`NoticeCatalog`，见“关键设计”）。
- 提示重新设计、额度提醒专用卡片、新手引导独立窗口（`Guide.swift`）。
- 接管状态的说法与“系统代理指向已停止的内核”的判断收成唯一来源（`Core.takeoverDescription`、`Core.proxyWithoutCore`）。之前只改了首页，设置页的副本照旧错，这是“搜全部副本”规则的来源。

**节点兼容**
- 订阅节点以 mihomo 为参照（11-27）：`resources/mihomo-node-options.json` 判断哪些参数忽略、哪些让节点“暂不支持”；分享链接按读过的参数上报。
- 外部程序节点（11-28，`src/external.rs`、`ExternalNode.swift`）：常见协议原生实现，小众协议交给用户的程序；只在严格解析里接受，系统扩展里不能启动程序。HTTP/2 传输、`routing-mark`。

**界面**
- 设置改为普通 `Window`（可调整大小，侧栏与主窗口一致）；整体间距收紧一档；状态图标改为玻璃按钮（`GlassLens`）；空状态按原因区分。
- `SLUICE_RETINA_SNAPSHOTS` 导出原始分辨率截图，`previewHover` 让快照画出悬停状态；页面快照不再读本机网络和当天日期。
- 日志字重：只有需要逐字对齐的用等宽；浅灰的等宽一律中等字重（`DS.codeSecondary`）。
- 历史版本窗口按设计语言重做；术语与对话框边距全量核查；无障碍名称检查（`testIconOnlyButtonsHaveAName`）。
- 设计系统整体改版（11-26）被用户否决并撤回，只保留问题修复；规则写入记忆与 `~/.claude/CLAUDE.md`。

**Claude 与 Codex 账号**
- Claude 各账号共用一份 Code 会话列表（11-27–28）：不用符号链接，列表随账号文件夹移动（`ClaudeCodeSessions.swift`，设计见 `AGENTS.md`）。
- 账号扩展 worker 退出时把 EPERM 当作“进程已结束”（11-26）。

**可靠性、性能与安全**（11-26–27）
- 偶发失败的内核测试找到根因并修复（11-26）：进程共用的连接表被并行测试互相关闭；暂停时钟下的超时断言。
- 内核锁改用 `parking_lot`（std 锁被一次 panic 毒化后永远失败），release 改 thin LTO。
- `Core` 改为 `@Observable`，主循环不再每秒醒来，请求列表原地合并；应用热路径设耗时上限。
- 属性测试、模糊测试（`scripts/fuzz.sh`）、`unsafe` 审查；`cargo deny` 进 CI，安全公告清零。
- 安全审查（11-26）：修了开机空档（Helper 开机即运行并恢复断网保护）、Helper 调用方可被注入（要求 hardened runtime）、WebRTC 只认端口（按首包识别 STUN）；断网保护只管 TCP/UDP 写进文档。代码审查高风险部分（11-27），5 条发现全部修复。
- Helper 内核日志不再滞后。

**清理**（11-28）
- 删除整份配置转换与旧配置写法、升级迁移与过渡代码，只保留现行逻辑。
- 按用户要求删除其他分支，只留 `main`；`admin-analytics` 上未合并的提交 `9c59de8` 随之放弃（访问统计 `main` 已另行实现）。

**模板、官网与后台**
- 智能配置模板重新设计，模板与签名 GeoSite 独立于应用版本发布（11-26，见“关键设计 → 导入、模板与兼容”）。
- 管理后台重新设计（单独的 `admin.css`，概览按经营、走势、待处理、动态、构成组织）；官网访问统计只存每日汇总（服务端 `visits.rs`，迁移 15）。

**流程上的教训**（已写入 `engineering.md` 与 `~/.claude/CLAUDE.md`）
- 测试内核把日志写进了用户的 `~/Library/Logs/Sluice/sluice.log`：测试实例的日志、缓存、偏好一律指向独立目录。
- 只改一处说法而漏掉副本：改文案或判断前先搜全部副本。
- 截图按每点一像素保存会压平质感：看质感用原始分辨率截图。

## 2026-11-24 – 2026-11-25 的记录（按主题摘要）

只留结论和仍然有用的线索；逐条全文见 `git show ad52497:docs/development.md`。发布见“发布历史”；期间多次只打 Apple 芯片开发包（1.0.10、2.0.1 构建），旧包归档在 `dist/archive/`。

**网络接管与断网保护**
- 增强模式起不来、随后受守护应用带本机 IP 直连（11-25）：Helper 以 root 启动的内核没有 `HOME`，MITM CA 的默认路径变成相对路径。改为按配置所属用户解析（`resource_cache::user_home` / `profile_path`）。断网保护原来跟着配置开关，启动失败恰好会解除；改为 `KillSwitchPolicy`，只有用户的操作解除。
- 断网保护只放行 Sluice 自己的 utun（11-25）：原规则按 `198.18.0.0/15` 源地址放行，Surge 的隧道也用这个段。Helper 用 `TunnelOwner` 从内核进程的 utun 控制套接字认出隧道，内核退出即撤销；IPv6 经隧道的流量也随之放行。
- 不被其他程序抢占（11-25）：`TakeoverKeeper.swift` 监听系统代理变化立即改回（PAC 与自动发现也算被占用），内核 `sysnet::reclaim_routes` 每 4 秒复核隧道路由；`Guard::sweep` 不再把其他网卡持有的 fake IP 段地址当作经过 Sluice；其他代理软件运行时也开启断网保护。Helper 协议 7：应用崩溃时 Helper 保留内核和系统代理（`ProxyLease.kept`），重开的应用经 XPC `adopt` 接管。EasyGPT 逐个服务写 PAC 导致改回确认失败后，`ProxyReclaimPacer.keepTrying` 按 1–30 秒退避重试，进行中的变化记在 `proxyReclaimAgain`。
- 换网后增强模式的限定默认路由没有补回，守护因无法检测出口拒绝了上千次请求（11-24）：内核网络监视在网络变化后和每 30 秒补回（`repair_pinned_route`），`refresh_pinned` 加互斥；守护计数拆成真实拒绝 `blocked` 与等待验证 `held`，两类各保留最近 40 条记录。
- 无可用 IPv6 时直连等满 10 秒（11-25，微信）：网卡只有链路本地 IPv6 时 `util::bind_egress` 立即返回 `NetworkUnreachable`（`util::ipv6_unroutable`），双栈目标先去掉不可用的 IPv6。
- NE 三项（`startedIncludeAllNetworks` 变化后重启隧道、热切换后用 provider message 同步配置路径、`NetworkExtensionLiveness` 识别外部断开）、同网卡换网 DNS 跟随（`sysnet::follow_dhcp_dns`）、HTTP/3 上传尾部截断（`vendor/h3-quinn` 补丁，`poll_finish` 等对端确认）在 11-25 修复，均待真机验证。

**规划 F、G 与内核降权**（11-25）
- 对照 Surge 补的功能：系统代理例外（Helper `localExceptions`）、`reject-200|img|dict|array` 与 `REJECT-*` 别名、节点网卡与 `block-quic`、模块逐行忽略（`module::sift`）、`sluice://` 链接控制、DoH3、局域网设备、脚本子进程（`sluice script-worker`；本机任何程序进入命名沙盒都被 SIGKILL，只能在别的机器确认）。
- 工程质量：`capability` 能力状态；`benches/perf.rs` 与 `scripts/perf-check.py`，规则匹配加 `rule_index` 后从约 1,600 次/秒提到约 5 万次/秒，`.cargo/config.toml` 为 Apple 芯片开启 `polyval_armv8`/`aes_armv8`（AES-GCM 约 195 → 1,200 MB/s，用 `RUSTFLAGS` 构建时要一并带上）；`benches/soak.rs`；拆分 `router.rs` 与 `Core.swift`；`MainFlowTests`（写它时把四处写死真实 Helper 的路径改为经 `Core.takeoverSystem`）。
- 安全与专业功能：控制 API 除 `/v1/status` 外全部要令牌（应用事件流此前未带令牌）；`mitm::write_ca` 用 `O_EXCL|O_NOFOLLOW` 临时文件写入，私钥对他人可读时告警；降低保护的链接每次询问；配置历史、配置包、路由追踪、节点质量历史、局域网设备 `SRC-IP` 分流。
- 内核降权第 1–3 步：`src/privileged.rs`、`sluice netops --fd`、`SCM_RIGHTS` 传 utun 与 53 端口。只验证过拒绝路径，没有在 root 下端到端跑过。
- MITM 宽泛通配（`*`、`*.com`）第一次出现时写入可见的常见 API 排除项（`MitmSettings.commonAPIExclusions`，26 项），不在内核加隐藏名单。

**Claude 与 Codex 账号**
- Claude 从程序坞打开直接是上次的账号（11-25）：从“退出再用 `--user-data-dir` 重开”（11-24 的 `ClaudeDesktopRestore`）改为交换真实文件夹（`ClaudeDataLayout`），设计见 `AGENTS.md`。中途放弃过符号链接方案：卸载清理 Sluice 会带走所有账号。
- 卡顿（11-25）：Codex 私有 app-server 派生的 `git fetch` 在已删除的目录上空转（`CodexStragglers.kill(under:)` 清理）；侧栏状态点与活动页圆环的无限动画让整窗每帧重新测量（改为静止，空闲 CPU 约 24% → 3.7%）。验证时用错误的 `-SluiceE2EPane` 名称启动开发版，停掉了用户正在用的内核，由此有了“本机约束”里核对页面名称的规定。
- 账号桌面卡片几经调整：去掉柱图，中尺寸用圆环、大尺寸用大号百分比。

**界面与信息架构**（11-24 为主）
- 外观经过“清澈 / 极光”双风格、极光收敛、“浅色清澈 + 深色卡片”，最后深色重做为“墨蓝石板”（`DS.dynamic` 第三个参数）。现行规范见 `docs/design-language.md`。
- 侧栏经过五次调整，定为：日常去处三组（概览、代理、扩展），规则集、模块、脚本、重写与解密、DNS、代理服务进“高级配置”窗口；搜索在工具栏（⌘K），运行状态并入配置切换行。设置窗口与主窗口同样的侧栏与卡片（`SidebarMaterial`），可调整大小（`Settings` 场景本身不带 `.resizable`，由 `SheetResizeObserver` 补上）。代理服务（监听、局域网共享、网关模式）属于配置，从设置移到主窗口一页。
- 引用关系窗口重写（`PolicyFlowLayout`，规则与组经 `Core.loadedRulesAndGroups` 同一次载入）；节点页改为主从布局；首页订阅流量只列当前配置用到的订阅。
- 11-25 清理：删除 `PolicyGraph`、`Core.deleteProxyChain` 等无用代码和 103 条无用英文文案，README、AGENTS、测试矩阵同步。

## 2026-11-19 – 2026-11-23 的记录（摘要）

全文见 `git show ff03f7e:docs/development.md`。

- **11-19–20 导入与智能配置**：Clash/mihomo 导入重构（合并键、provider、`include-all`/`filter` 等）、智能配置与侧栏调整；mihomo 对照接进 CI；订阅里无法使用的节点可见并上报（`SkippedNode`）；AI 组全香港时的提示；Hysteria v1。订阅库第一版（`subscriptions.library`）在 11-21 被节点库取代。
- **11-20 产品定位**：专业网络代理软件，自定义配置是主线，智能配置是新手兼容选项；节点全局共享。
- **11-20–21 规划 A 节点库改造**（8 步）：内核节点库 → 导入只取节点 → 应用数据层 → 节点页、新建配置、节点范围、首页与命令面板、英文文案 → 升级迁移 → 删除过时代码与节点级对照 → 用真实配置文件夹验证迁移（`SLUICE_MIGRATION_SAMPLE`）。
- **11-21 规划 B、C**：sing-mux、juicity、Brutal、mieru；模块、规则集管理、局域网连接与网关模式、策略编辑器。
- **11-21 JavaScript 脚本**（阶段 0–5）：QuickJS-NG 执行宿主与 HTTP 钩子，规则、DNS、事件和定时任务，应用脚本页与通知，集成测试与用户指南第 7 节。
- **11-21 服务端**：待付订单报价 24 小时有效、待付上限；授权流水（`entitlement.rs`）与菜单进程身份校验。
- **11-21–22 审查**：codex 分 28 片全量审查，发现核实后分批修复（`.codex-brief/fix/`）。
- **11-22**：Claude 桌面账号额度提醒与一键切换；客户端布局、DNS、重写与配置列表编辑入口整改。
- **11-23**：断网保护误拦本机回环（`lo0` 无状态放行）；联网可用性与守护重复提示（`NetworkHealth`）；配置流程与全局界面改版后按用户要求回退整体改版、保留问题修复；请求图标、配置、Token、桌面卡片整改。

## 已完成的规划（按主题，2026-12-04 从 development.md 移来）

- **优先级 3、4：隔离视觉验收与文档状态校准**（2026-12-02）：补高级配置页、窄窗口和空/加载/错误/多数据夹具，修复节点摘要挤压、语言资源误判与规则编辑器截图的滚动条顺序依赖；发布/提交/工作区/环境验收分开记录。证据与验证见最新开发记录。

- **协议隐私与节点范围**（2026-12-01）：统一能力、出口验证、ECH 查询及缓存生命期；Muse 应用/图标、全局范围修复已实现；本地验收与公网边界见最新开发记录。

- **Claude Duet 守护**（2026-12-01）：并入 Claude 同一账号出口，已随 2.1.8 发布；覆盖与旧守护升级兼容检查通过，真实环境验收仍按当前待验清单。

- **A. 节点库与配置改造**（2026-11-20–21，8 步）：内核节点库、导入只取节点、应用数据层与界面、升级迁移、删除过时代码、节点级 mihomo 对照、文档。设计见“关键设计 → 节点库与配置”。
- **B. 节点协议**（2026-11-21）：sing-mux、juicity、Hysteria 的 Brutal 拥塞控制、mieru（TCP）。
- **C. 自定义配置的专业能力**（2026-11-21）：模块、脚本、局域网网关、规则集管理、策略编辑器（拖动排序、引用关系、从请求打开规则）。
- **审查**（2026-11-21–25）：28 个分片的发现已核实处理，不需真机的遗留项已于 2026-11-25 修复。
- **F. 对照 Surge 的取舍**（2026-11-25）：系统代理例外、拒绝空响应、节点网卡与禁用 QUIC、模块逐行忽略、链接控制、DoH3、局域网设备、脚本子进程。
- **G 的大部分**（2026-11-25）：能力状态、性能基线与两处提速、拆分 router 与 Core、主流程测试、控制 API 全部要令牌与 CA 写入加固、配置历史与配置包、路由追踪、节点质量历史、局域网设备分流、内核降权第 1–3 步。
- **H 的不需真机部分**（2026-11-26–27）：模板与签名 GeoSite 独立发布、配置包带本地订阅文件、诊断包补应用日志、模板改名的本地版本跟随；2.0.3–2.0.5 发布。
- **J 的分享链接对照与常用规则集**（2026-11-27）：链接列表进入每周 mihomo 对照，规则编辑器的“常用规则集”。
- **E 的小问题**（2026-11-27）：规则集命中次数跨重载保留、预览不计；只勾部分节点的订阅出现新节点时提示；`include-all` 顺序与 mihomo 一致（`use-by-name=`）；“规则”页可拖动排序。
- **I 的大部分**（2026-11-27）：`parking_lot` 锁与 thin LTO（aes 吞吐 +43%，体积 −30%）、批量测速一次写入、重记性能基线；`cargo deny` 进 CI、安全公告清零（`serde_yaml` 换成 `serde_norway`）；`AppTimingBudgetTests`（请求筛选 52 → 12 ms）；`@Observable` Core；内核 `policies` 事件与最近请求原地合并；删去按日志文字推断状态的代码；模糊测试（`fuzz/` 六个目标、`scripts/fuzz.sh`）与属性测试（规则索引、fake IP 表、守护复核）；`unsafe` 审计；图标按钮无障碍名称检查（`scripts/ci/icon_buttons.py`）与截图基准比较；高风险部分代码审查。崩溃收集早已实现（`ReportCenter`）。

## 开发中发现的缺陷（原复盘表的其余各行，2026-12-04 移出）

这些是开发、审查或测试中自己发现、没有到用户那里的缺陷，按 `engineering.md` 第 10 节不进复盘表。

| 日期 | 问题 | 根因 | 为什么没拦住 | 补的检查 |
| --- | --- | --- | --- | --- |
| 2026-12-03 | 全量应用测试偶发“worker did not initialize”（另一会话发现） | 新写的脚本第一次执行时 macOS 先做安全评估（0.3～1.6 秒，随负载变化），测试时限从启动算起，把评估算了进去 | 单独运行时评估较快，全量 4 轮也未必触发；此前按“冷启动”加重试和放宽时限，没有找机制 | `FixtureExecutable.write` 在时限外完成首次执行；`FixtureExecutableLintTests` 禁止测试手动给脚本加执行权限（还原旧写法时报出） |
| 2026-12-03 | Snell内部错误只表现为客户端TLS EOF | try_join错误只用于复用布尔条件，帧读/认证没有阶段 | 正常互通没注入截断/认证破坏，也没保留服务端拒绝码 | 5类故障阶段回归与匿名trace/数字码；独立参考完整/合法拆帧控制保留FAIL，不以延时或合包伪修复 |
| 2026-12-02 | 长寿SOCKS控制连接累积闲置alias/guard关联与回复任务 | flows淘汰/4096上限未约束assocs，关联不记活跃引用也不移除关闭条目 | 原测试只验流消失/控制关闭，没在控制仍开时跨空闲窗口验证通道释放 | flow持完整关联引用与时间，最后引用且双向空闲/tx关闭则Drop取消回复，显式关闭优先于近期活动，map硬4096先清后拒；真实SOCKS虚拟时钟alias/shared红绿、guard独立回收、容量与失败重建回归 |
| 2026-12-02 | SS/SS2022/SSR UDP在满队列等待时忽略客户端关闭，SOCKS独立回复任务保留接收端 | 顶层select不覆盖已进入分支的await；SOCKS控制关闭只drop上传tx，独立回复rx形成等待环 | 旧正常关闭/流消失测试没有在满队列且不释放槽时确认任务和通道结束 | 外层关闭取消整个run；回复任务归关联JoinSet并回收完成句柄；3类协议满队列全关闭/仅rx关闭、真实SOCKS控制关闭与未移交旧包回归 |
| 2026-12-02 | UDP互通源站失败被报成协议无回包、echo被误读成已发送 | sendto之前写echo；线程异常未传回；并发map只暴露首个异常 | 旧夹具只测正常回包，未注入发送/证据写入错误与并发混合失败 | received/sent/failed分开；发送异常、短写、线程/主线程ENOSPC、ASSOCIATE拒绝清理、并发混合错误及真实32/1024/4096回环回归；旧echo结论更正但不替历史FAIL归因 |
| 2026-12-02 | 宿主暗唤醒导致回环后台回归超时与无限等待 | 单元测试读取真实电源输入；启动刷新取消夹具accept无截止 | 平时显示器亮时通过，没有覆盖宿主Maintenance | 单元电源输入隔离、显式dark/settled与惰性读取、50ms实际wait_ready、accept截止；正式IOKit路径不变，真实休眠仍单列 |
| 2026-12-02 | H1兼容补丁审查发现帧广告与接收校验未同时约束 | 只限制发送API与广告，接收仍只查大队列 | 合法对端不会越过自己的发送API，普通互通测不到恶意超限 | 实际帧编码长度校验；LEN/非最短长度/1100与1101边界；加密peer绕过发送API注入，超限PROTOCOL_VIOLATION且不交付；接收队列突发保留 |
| 2026-12-02 | UDP排队期间撤销许可后仍能移交、客户端关闭后挂起工作恢复 | 验证与队列send之间有await，packet分支脱离关闭select；关联键缺guard | 原测试只覆盖探测迟到与正常逐包过滤，未占满真实传输队列后撤销 | 有界队列阻塞后变更TCP/网络/relay/测量证据或关闭；许可复核与同步槽移交同一代次锁；SOCKS建关联迟到及跨guard键隔离回归 |
| 2026-12-02 | 规则编辑器截图随测试顺序改变列数，窄节点来源摘要挤成色点 | AppKit 在首个滚动视图缓存传统滚动条；来源摘要强制同一行 | 原夹具只在页面入口设置偏好，窄图没有带完整健康和额度数据 | 独立 XCTest 渲染并核对执行标记和退出状态，阻断全量测试缓存串扰；SnapshotEnvironmentTests 先造传统滚动条再核对内容宽度/偏好恢复；NodesLayoutTests 检查 330 pt 来源摘要实际分行；真实数据浅深色原图复核 |
| 2026-12-02 | 未打包截图的中文页面混入英文地区标签 | XCTest 宿主仅有英文元数据，没有应用译文 | 语言判断只看 bundle 声明 | ConfigurationPagesLocalizationTests 验证缺少译文不启用英文，有真实英文资源时仍启用 |
| 2026-12-02 | 完整 Rust 并发回归偶发丢失 HTTP API 夹具 | 容量测试向全局 HTTP 表填满 300 项，淘汰其他测试记录；锁 panic 测试的 ID 还与 API 缺失 ID 相同 | 单独跑及先前一次完整库回归不重叠 | 容量/锁测试改持有私有表，调用同一生产插入函数；保留 API/MITM 并发完整回归 |
| 2026-12-02 | CSV 与列表筛选不一致、永久授权无法保存 | 导出与列表各自解析参数；无期限零值被按有期限拒绝 | 只测未筛选导出与带到期日授权 | 同一 FindQuery；API 比较日期/方案筛选结果、无期限及非法期限正反例 |
| 2026-12-02 | 账号/Token 工作取消后仍发布、守护上报等待期间许可被撤回 | await 后缺少取消/许可复核，detached 扫描没有取消检查 | 原回归只让请求正常完成 | 挂起回复后取消/撤回共享、退休扫描晚回复、新一轮成功、并发上报合并回归 |
| 2026-12-02 | 脚本事件及异步测速脱离旧配置退休 | runtime.spawn 只有执行句柄，没有配置生命周期归属；去重分两次加锁 | 原测试没有保留旧 Router 再退休 | Router.Maintenance 统一包围；退休后事件、挂起测速、槽位释放与无旧结果回归 |
| 2026-12-02 | UDP 首包挂起与忽略 TERM 的程序不能及时收尾 | 关闭只包围收包；进程只发 TERM；runTool 的 detached 未传取消 | 原测试正常握手、正常退出 | XUDP 待定 future、AnyTLS 静默 TLS、真实子进程忽略 TERM 后取消/回收 |
| 2026-12-02 | Helper 取消误触发修复、旧出口测量覆盖新一轮 | 通用 catch 吞取消；结果没有当前代检查 | 未制造取消与迟到回复 | CancellationError 原样传播、两轮测量交错回复回归 |
| 2026-12-02 | 历史审查发现网关慢正文长期占用任务 | reqwest 时限只包住上游请求，入口只限大小 | 原正常/超限测试都完成正文，没保持 Body pending | 普通/报告待定正文及持续小块的虚拟时钟红绿回归；总接收期限与接收端释放 |
| 2026-12-02 | 历史审查发现闲置服务可超期保存访问标识与守护明细 | 保留期删除只挂在新上报写入上 | 原回归总有后续请求，没有跨日后零流量维护 | 现有服务 sweeper 调用数据所有者；无新访问/上报、当日保留、跨日删除与 400 天聚合过期红绿回归 |
| 2026-12-02 | 协议负向用例可能把源站不可用当作拒绝成功 | 错凭据测试只验证请求失败 | 没有先证明同一参考路径正常 | 每个负向用例立即先做正确凭据内容验证；源站故障不能计 PASS 的离线回归 |
| 2026-12-02 | 用量重启重归属、复制日志可能重记 | 当前邮箱被当作历史证据；账本只用在已删日志，重建时丢原标签；派生 delta 被当事件身份 | 原回归只测删除后重启，没保留磁盘日志并换账号/截去累计前缀 | 精确行身份与历史保留、旧槽迁移、未知/工作区冲突、原 owner 优于副本、截短/多次重启回归 |
| 2026-12-02 | 关闭账号扩展后恢复/通知仍继续 | stop 仅移除观察者，异步任务及 detached 未取消，sleep 吞取消 | 只测目标选择纯函数 | 同所有者代次/任务退休、跨 key 新代阻断、真实临时目录取消后不移动、日志发布前复核 |
| 2026-12-02 | 无效 H2 参数悄悄降成默认传输 | 新布尔/嵌套键漏进已有校验注册 | 正常互通不覆盖配置错误 | 原生布尔、YAML 容器/host/path 类型、未知键报告及原生往返 |
| 2026-12-01 | 传输审查发现 WebSocket 短帧可留在底层缓冲 | 数据/Pong 只 write_all，未在等下一事件前 flush | 原内存与 TCP 夹具没有带缓冲的底层，未覆盖 write 已接受但尚未提交 | BufStream 短数据/Pong 红绿回归，同 writer 锁内提交帧；互通原偶发超时保持独立证据 |
| 2026-12-01 | 验证设施把冷启动或共享 TLS 源站异常当成产品失败 | 一秒内假定脚本首行必已执行；在 accept 线程做阻塞握手；测试证书缺少 AKI/SKI | 原夹具没有 ready 证据、半握手隔离与严格证书验证 | 保持 deadline 阈值并要求 ready 后回收；真实 TLS 慢连接/坏握手与严格证书回归；TLS1.3 前置检查 |
| 2026-12-01 | 配置复制/删除或整包恢复在失败、校验并发下可能损失状态 | 多文件顺序写入缺少完整变更与校验后复核；按秒备份可能重名 | 只测正常迁移与单文件结果 | 配置/sidecar 逐步写入失败、校验窗口冲突、UUID 独立备份及撤回失败显式报告 |
| 2026-12-01 | 自检盘点发现 Held/屏障未复核，删除半区后恢复失败 | 只检查 Captured；缺失精确路由时 change 可命中 fallback 路由；同接口忽略 REJECT | 旧检查只看接口、没删除真实阻断路由 | add 优先、REJECT/BLACKHOLE 确认、停止取消并发夹具、VM 故障注入 |
| 2026-12-01 | Helper 状态文件可在 pf 失效时仍报开启 | 意图被当成执行结果，未检查规则表、主规则挂载及接口 skip | 只测 engage/release 成功路径 | 限时查询与串行协调器，pf disabled/锚点清空/父调用丢失/非 lo0 skip 与显式解除回归 |
| 2026-12-01 | 旧规则集刷新与自动联网入口的生命周期缺口 | 资源 Weak 不等于活动配置；初次/即时自动入口绕过主循环闸门 | 原测试没保留旧 Router 连接，也没让自动入口等待时撤回许可 | 刷新绑定 Router.Maintenance，回环延迟回复退休测试；自动 gate 的等待/撤权/取消测试 |
| 2026-12-01 | 网络实验室发现手动 DNS 改变未触发网络代次 | 物理网络只读取 State 的 DHCP DNS，未读 Setup 的手动 DNS | 原有夹具仅含 DHCP DNS | 手动覆盖与移除的单元测试、VM 最简/守护双配置 DNS 改变；只过滤本运行时 fake DNS，避免自身覆盖成为上游 |

## 测试批次记录（2026-12-04 从 test-matrix.md 移出）

早期新增设施批次17项中13通过、4失败：H1-singbox含4096UDP、8项sing-mux及新增拒绝验证通过；当时旧H1/obfs的大包阻塞和juicity/cubic的2048截断均保留FAIL。后续H1专项通过独立广告/接收上限并保留大队列修复；官方plain/obfs补32/1024/4096/32及四路并发关联，完整当前批次见 `dev-log.md`，juicity参考截断仍保留FAIL。测试设施已补齐不等于全部协议通过；Linux与原生NE、公网及长跑分别验收。下载可用 `--only hysteria1,juicity/juicity` 只取新增参考；`--only apernet/hysteria` 同时取v1/v2，二者文件名不冲突。

**macOS 本机对照（2026-11-27）**：用 Homebrew 的 Xray 26.11.9、mihomo 1.19.34、Hysteria 2.13.0 作参考实现（`--tools` 目录放这三个程序的链接），去掉 REALITY 与 Vision 的 57 个用例中 55 个通过。本次新增并通过真实服务端互通：VMess TCP + HTTP 头伪装（Xray `tcpSettings.header`，`vmess-http-header`）、sing-mux 的 h2mux、smux、带填充三种（mihomo Shadowsocks 监听）和 VMess + sing-mux（mihomo），mieru TCP 与会话内 UDP（mihomo `type: mieru` 监听）以及错误密码被拒。两个未通过的是环境原因：`ssh-openssh` 在 macOS 上以普通用户运行的 sshd 无法切换到测试用户（认证已成功）；`snell-v2-obfs-tls` 三次中两次通过，失败的一次 TCP 已通过、出错在测试源站。macOS 自带的 Python 3.9（LibreSSL）不能要求 TLS 1.3，REALITY 用例在它上面必然失败并会拖住测试源站，要在本机跑 REALITY 需另装 Python。Hysteria v1、juicity、sing-box 服务端本机没有，仍只在 CI 的 interop 任务或 Linux 矩阵里验证。

**macOS 本轮复核（2026-12-01，本地未发布）**：使用支持 TLS1.3 的 Python 3.13 与按官方摘要核对的原生参考程序；最终 WebSocket 修补内核的独立矩阵 **102 PASS、0 FAIL**，另有 6 类缺失参考（原版 SSR、protocol-peer、Snell 4/5、TrustTunnel、v2ray-plugin），未记为通过。涵盖 REALITY/Vision、Shadowsocks、VMess/VLESS/Trojan、TUIC、AnyTLS、Hysteria2、Snell 1/2/3、SSH 与三条链路等现有用例。先前一轮链式 WebSocket 读超时在单独和整批重跑未复现，缺 flush 另由 BufStream 确定复现并修复，不将两者强行归因。该结果不代替六类缺口、旧 Linux 矩阵的本轮重跑或真实公网验证。

**macOS 补齐参考（2026-12-02，本地未发布）**：SSR、用户态 WireGuard/MASQUE、TrustTunnel 与 v2ray-plugin 已实际运行；完整矩阵两轮均 **140 PASS、0 FAIL**，仅 Snell 4/5 缺参考。另做重复关联时 AnyTLS UDP 仍失败；逐包证据证明首包已到源站（旧echo记于sendto之前，不能证明回送），官方 v0.0.13 客户端源码对照（未启动 Sluice）也在第 39 次超时。参考实现/共享夹具/本机回环条件根因未定，不能据此彻底排除独立内核问题，或以单次完整矩阵通过代替稳定性验收，保留独立 Linux 复核。工具身份、各轮失败与取证范围见 `dev-log.md`。

已执行的独立 Linux 矩阵为 **138/138 通过**，包含上述协议、SSR 20 个组合、VMess none/zero 与 legacy、Snell v5 HTTP/3、IPv4/IPv6 大包、mTLS 及五条链式出口。每个用例只采用修复后最后一次结果；初次失败不计作通过。内核 Linux 回归 400 通过、1 个特权所有权用例保持忽略；3 个依赖 macOS `ditto` / 扩展属性的用例在 Linux 过滤，macOS 的诊断测试 14 项全部通过。相关 Swift 测试执行 57 项、1 项跳过、0 失败；`cargo clippy --all-targets -- -D warnings` 通过。

当前导入兼容回归在 macOS 上验证了 YAML 节点 24 项、完整/节点导入 24 项、原生配置 23 项、订阅 45 项和 TUIC v5 内存 QUIC 互通 5 项；DNS 回退使用注入的上游响应验证完整查询路径。该轮未执行真实节点网络互通或本机网络接管。完整 `cargo test` 在本机回环 TCP 连接超时的环境下未能跑完，不能视为全套通过。

早前的逐节点实际链路检查通过每节点五轮 HTTPS、1 MiB 下载和四并发。三个 Clash 来源明确关闭 UDP。两个 JSON 来源的四个节点对 `1.1.1.1`、`8.8.8.8`、`9.9.9.9` 的 UDP DNS 均超时，同一节点用官方 sing-box 测得相同结果。

该组本地回归中，Rust 守护相关 51 项通过，Swift 相关 33 项通过，`cargo clippy --all-targets -- -D warnings` 通过，并检查了守护页宽窄布局及出口结果截图。入口测试 `inbound::tests::a_proxy_request_for_a_bare_address_is_guarded_by_the_name_it_sends` 两次在建立 loopback TCP 连接时超时，独立 Python TCP 连接同样超时，该项未通过。断网保护撤销使用模拟 Helper 响应验证，本轮未执行真实 pf、系统代理或 TUN 接管。

原覆盖口径表（2026-12-02 校准）：

**当前覆盖口径（2026-12-02 校准）**：以下是不同源码/二进制和用例集合的证据，不相加成一个“全部协议通过”。本轮新增完整协议批次与早期截图批次分开记账，最新结果见development.md开发记录。

| 证据 | 已验证范围 | 不能据此声称 |
| --- | --- | --- |
| macOS 2026-12-02，内核 SHA-256 `bdb004a06a726e4e554bbcad460509bdb71b4008ad91a3c195aded273ee3501b` | 两轮各 140 PASS；SSR、用户态 WireGuard/MASQUE、TrustTunnel、v2ray-plugin 等已补；该矩阵内 Snell 4/5 缺本机参考 | 优先级 1、2 修改后的工作区已重跑；Hysteria v1、juicity、sing-box 服务端的 sing-mux 或 Brutal 吞吐已由这 140 项覆盖 |
| AnyTLS UDP 追加重复关联 | 有超时及逐包证据，官方客户端源码对照不启动 Sluice 也复现 | 稳定性已通过，或已排除独立内核问题；仍待独立 Linux 复核 |
| 此前 Linux 138/138 | 仅证明下述历史批次与当时的参考集合 | 本轮源码、Linux 专用网络拓扑或公网环境已验收 |
| 本轮已提交源码2.1.9，当前内核身份见 `dev-log.md` | 最终两轮159行：153PASS/4FAIL/2缺参考、152PASS/5FAIL/2缺参考；H1/MASQUE正负及隔离后WG通过 | 所有协议稳定性已过；juicity大包与其他UDP/并发异常仍待结案，完整失败见development.md |
| 当前工作区 | 最新本地单元、API 与生命周期回归见 `dev-log.md` | 单元夹具等同独立参考互通、原生 NE 或 24/72 小时长跑 |
