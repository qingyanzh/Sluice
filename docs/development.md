# 开发进度

只保留当前结论、一个当前任务和唯一待办表，历史在 git 里。开工先读本页；按任务只读相关章节。

## 1. 当前状态（2026-12-18）

- **已发布**：3.0.4（12-18），构建号 `20261218173232`，最低 macOS 26.1；ad-hoc 签名、未公证；只改应用界面，专用机各项仍未验证（见 `release.md` 发布历史）。官网保留 2.1.8 给 macOS 14–26.0。
- **主线**：3.0.4 打包自 `a218583`（含小组件配色、系统工具栏与活动页）；Codex 扩展线上仍是 0.2.11；服务端 `ac38d27` 之后没有改动。12-18 已推送到 `origin/main`。
- **CI**：GitHub 自 11-07 因账单停止运行（任务未启动）。检查清单只在 `scripts/ci/checks.sh`，由本机虚拟机 CI 离线跑（`acceptance.md` 1.1.1），结果在 `ci-logs/local-ci/`。最近一次：12-18 `f8eea00b` 全过（含完整 Swift 测试）。节点兼容 12-14 因 mihomo 新增参数失败，已重新生成 `mihomo-node-options.json` 并归类（`snell.userkey`、xhttp 接收缓冲）。
- **服务器迁移（12-17）**：`sluice.top` 从 `203.0.115.55`（旧机，仅停了 `sluice-account`，可回滚）迁到 Oracle ARM `203.0.115.210`，全新安装 `ac38d27` 服务端；密钥、数据库、下载区从旧机复制并逐文件核对。验证到域名级（健康、守护清单、未登录 401、HSTS、证书、公钥同旧机）；未验证真实邮箱注册、后台与支付。同机 sing-box 改 8443、clash-sub 改 8880。
- **本机节点（12-08）**：`203.0.115.251` 上 `sluice-node.service`（sing-box 1.14.8）提供 SS2022 `8388` 与 Hysteria 2 `443/UDP`，已加入 `Sluice-resip` 配置；服务器自检 204，本机未测速。延迟口径见待办 23。

## 2. 待办

### 当前任务

- **事项**：应用整改。最低系统 macOS 26.1、旧代码清理、Core 状态与扩展拆分、逐页整改（全部页面、面板与活动页）已做。
- **负责人**：当前会话统一集成验证。
- **范围**：`apps/macos/` 与相关文档，及配合界面补的内核能力（明细见 git）。服务端不动。
- **交付条件**：用户逐页确认界面。
- **验证**：12-17 单元与虚拟机各项通过（明细见 git）。未验证：小组件只验试验包，`build-dmg.sh` 的小组件架构核对未经打包。本机网络与 Helper 未动。
- **颜色（12-19，用户定）**：状态色用桌面卡片的值（`DS.ok`/`warn`/`fail`）；延迟单独一套，取菜单栏 `MenuPalette`（`Verdict.latencyColor`），两者不混用。少用红字：数字用正文色，状态由进度条表达；破坏性操作用普通按钮，红色只在确认框。
- **面板与请求表（12-20）**：常驻视图各在独立 `NSHostingView` 用 `isHidden` 切换（`PanelKeptHost`），切换不写 UserDefaults，列设置用 `StoredData`；最近、活动为原生 `NativeRequestTable`。实时数据下切回最近仍有一次约 125 ms，来源未定位。
- **账号页改版（交给 Codex）**：已做 `bf16dee5`：账号为一张列表（`SavedAccountsGrid`、`SavedAccountQuotaCell`），过了重置时刻显示“已重置 · 待刷新”，超 30 分钟标“已过期”。待做（Claude、ChatGPT 两页同结构）：
  - 列表上方加“当前账号”卡：首行邮箱、方案标签、更新时间；三栏主数据（数字 26 pt 半粗正文色，4 pt 进度条，下写“重置于 04:30 · 41 分钟后”）：5 小时、7 天，第三栏 Claude 为“7 天窗口构成”、ChatGPT 为“订阅续费”。
  - 卡内次要信息为 4×2 网格（标签 11 pt `ink2` 在上，值 13 pt）。Claude：订阅（方案·计费周期·状态）、续费、超额用量、额度重置券、登录方式、今日用量（`TokenUsage` 按账号）、本次使用（`ClaudeAccountTimeline`）、账号创建；ChatGPT：方案、计费周期·币种、订阅状态（含欠费）、本期到期、工作区·角色、额度重置卡、登录方式、账号创建。
  - 卡底一行建议：粗体结论加原因（“建议保留当前账号”“建议切换到 x”），ChatGPT 不再续费时改为到期提醒。列表加“续费”列（Claude 无日期时写 App Store；ChatGPT 已取消续费用 `attention` 色）。颜色阈值改用服务端 `meter.warning`/`critical`，不再固定 20%。
  - 数据（12-20 本机实测字段名）：Claude 网页会话（`ClaudeDesktopUsage`）`organizations/{uuid}/subscription_details`：`status`、`billing_interval`、`next_charge_date`、`plan_ending_at`、`app_store_app`（非空即应用商店订阅、无续费日）；用量接口去掉 `skip_spend=1` 后有 `seven_day_breakdown.rows[]`（`display_name`、`percent_of_limit`）、`meter`、`extra_usage`、`spend`、`cedar_ember`。
  - ChatGPT：`chatgpt.com/backend-api/accounts/check/v4-2023-04-27`，头 `Authorization: Bearer` 加 `chatgpt-account-id`（取自 Codex 的 `auth.json`），`accounts.<id>.entitlement` 有 `expires_at`、`renews_at`、`cancels_at`、`billing_period`、`billing_currency`、`subscription_plan`、`is_delinquent`；`account` 有 `plan_type`、`is_trial`、`structure`、`account_user_role`、`created_time`；另一子对象有 `will_renew`。
  - 约束：以上均为未公开接口，字段全部可选，读失败不影响额度读取；在扩展内读取，经 `SluiceClaudeShared`/`SluiceCodexShared` 的结构传给应用；解析用夹具做单元测试，测试不读本机；样式稿在用户的 claude.ai 画布。验收：浅深色、中英文、最窄宽度快照，`DesignTokenLintTests` 通过。
- **下一步**：用户 12-18：应用稳定后不再开发界面；待用户确认；T-90 真机部分待真实 Wi-Fi 认证网络（见“需要真机确认”）；待用户定待办 35 的 IP 类型数据来源；下次发布等用户决定。

### 待办表

按顺序做，不自行重排产品优先级。每行只写缺口与下一步；做完即删，只等真机的项在下一节，只等外部条件的项在“暂缓”。

| 序 | 事项 | 缺口 | 下一步 |
| --- | --- | --- | --- |
| 1 | 工程体系与架构演进 | 网络五层裁决阶段 2b 余下页面；CI、真实实验室、NE 验收未闭环；许可证公钥的 GitHub Secret 未配 | 2b 并入逐页整改；其余等 CI 恢复与专用机 |
| 2 | 协议未结案的失败 | 12-02 SS2022→TUIC 一次无唤醒证据的超时未归因 | 再现时先核对参考端 UDP 端口（UDP32/AnyTLS 为夹具问题、WireGuard 共用身份已修，见 `acceptance.md`） |
| 3 | 真机验收 | 下一节清单 | 无其他代理软件的专用 Mac |
| 4 | Developer ID 与公证 | 未做；ad-hoc 的调用方身份限制见 `architecture.md` 8.3 | 开发者账号与专用机 |
| 13 | netops 通道的 EBADF 来源 | 后果已修，诊断与自动重启已提交；起因未复现 | 再发生时看内核日志 `descriptor guard`（`atos` 还原栈）、`egress socket for …`；发布前在虚拟机走一次 Helper 自动重启 |
| 14 | 服务端改动待部署 | 名额已满的报错改为“取消授权”；依赖公告升级（锁文件） | 随下次部署，按 `deploy/UPGRADE-GUIDE.zh.md` 带上服务端源码与锁文件 |
| 23 | 节点测速历史 | 历史未按节点身份区分 | 未排期 |
| 24 | 切页慢 | 虚拟机发布版中位数节点 306、配置 272、策略 217 ms，其余约 200 ms 以内 | 节点页首帧只建可见内容 |
| 25 | 活动页首次出现的行 | 问题行首次出现仍把页面推下一行 | 逐页整改时处理 |
| 26 | 图标收尾 | 侧栏、策略组、手动节点仍是系统符号；菜单栏订阅项没有字标 | 定稿后并入 `IconPlate` |
| 27 | 菜单栏“进程与客户端” | 新列表（八个应用，窗口关着也更新）只过单元测试 | 虚拟机造多应用流量看菜单 |
| 35 | 活动页出口的 IP 类型 | ipwho.is 免费应答没有住宅/机房；换或加服务要把出口地址发给另一家 | 待用户定数据来源 |
| 36 | 用户逐页确认界面 | 当前任务的交付条件；账号页、配置页、桌面卡片 12-18 重做后用户未看 | 用户逐页看真实窗口，意见逐条改 |
| 37 | 3.0.1 表格闪退 | 滚动区域调整内边距时更新列约束抛异常（AppKit 内部）；`verdict/stress.sh` 150 轮未复现，未定根因 | 收集崩溃报告；再现后先定机制，不打补丁 |
| 38 | 小组件与菜单栏的真实桌面 | 只验过渲染脚本与虚拟机；`build-dmg.sh` 的小组件架构核对未经打包 | 下次打包时核对架构；专用机或用户桌面截图 |

### 需要真机确认

本机按约定不开代理、不碰 Helper（`acceptance.md` 第 2 节），下列各项只能在专用机上验证；用例细节在 `acceptance.md` 第 3 节，这里只列编号和没有用例的项。发布时与本版改动相关的项按 `release.md` 第 0 节的发布门槛处理。
- Helper：T-11、T-27、T-62、T-63、T-80–T-82、T-84、T-86 外网 6 项；协议 10 的受保护日志库与日志轮换（虚拟机 T-89 已过）、系统代理例外、utun `FD_CLOEXEC`。
- NE：T-18、T-19；同一进程连续开关两次后网络监视仍在、`includeAllNetworks` 与缺少 IPv6 设置合用、设置失败重试、隧道重启、配置路径同步、外部断开检测；系统扩展路径的 IPv6 只编译过。
- 网络：T-15、T-17，及同网卡换网时 DNS 跟随、暗唤醒期间不做后台更新、T-76（虚拟机 T-87 已过）、T-82（PAC 改回）；网关模式与局域网设备；无可用 IPv6 时直连不等满 10 秒；隧道先连上游再回应用握手后浏览不变慢（虚拟机已过）。
- 认证网络：T-90 的真机部分——真实 Wi-Fi 认证网络上系统自己弹出登录窗口，断网保护开着时同样能登录、登录后放行撤下。
- 升级：Sparkle 从安装退出到重新打开期间 pf 持续保护；两种辅助程序安装方式各走一遍更新（T-84）。
- 守护、活动页与 fake IP：T-85；Chrome 里 Gemini 登录不被复核断开；Meta 新会话的登录源 IP 与账号城市对照；邮件守护“异常/无数据”的原因；活动页出口“可访问”“地区受限”。
- 隐私：真实浏览器的 ECH 与 HTTP/3 协商、公网 DNS/STUN、服务商对不同目标的出口（T-88 的离线夹具不能代替）；隐藏敏感信息里的账号邮箱与真实出口 IP（`PrivacyDisplay`）。
- 模板与节点：T-83；模板灰度、出口地区每周复查、网站模板下载、“确认出口地区”；真实的公开模块；T-32 真实节点的建连、首次响应、往返与 100/200 ms 档位。
- 面板：表格点按多选的触控板手势。
- 其他：S-01–S-05；脚本子进程能否进入沙盒；72 小时长跑。

### 暂缓（等外部条件）

| 事项 | 恢复条件 |
| --- | --- |
| Linux 原生与 24/72 小时长跑 | Muse 交回带源码 SHA 的完整结果；任务书在 git 历史（`git show 2cff5fd:docs/muse-linux-testing.md`） |
| 节点兼容的下一项 | 取得脱敏导入频次及固定的独立参考服务端后，按需求选 |
| juicity v0.5.0 大包 | 上游修正 2048 字节截包后，原 4096 用例重验 |
| Snell 健康参考 | 4/5 需 Linux 官方服务端；v3 需健康参考；保留原负载与拒绝拆帧的独立控制证据 |
| 自动支付回调 | 用户已决定暂缓；待支付渠道与测试契约，现由管理员手动确认 |
| Brutal 吞吐、节点兼容定期执行 | 受控网络、CI 恢复 |

### 已定不做

- 对照 Surge（2026-11-25 定）：`generic` 脚本、WebView 引擎、媒体通知、Panel、`USER-AGENT`/`DEVICE-NAME` 规则、`#!include`、iCloud 同步、Ponte/远程管理、DHCP 服务、只为数量的协议变体。
- 协议：mieru 的 UDP 传输、sing-mux 的 yamux 与 `brutal-opts`、SSR `auth_chain_c` 及更新的协议、tailscale、openvpn。
- Core 按文件拆分（2026-11-27）：拆分是为了让各部分只通知自己的观察者，`@Observable` 已按属性做到；只为文件组织而拆会改动上百处调用。
- 服务端数据库（2026-11-27 核实）：已开 WAL，锁毒化已处理。

已完成事项的历史在 git 里，本页不保留交接流水和已被新结论取代的状态。
