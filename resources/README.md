# 内置数据

内置数据的来源、许可证、校验值和更新方法。

<!-- toc -->
- [1. GeoIP 数据库](#1-geoip-数据库)
- [2. 地区中文名](#2-地区中文名)
- [3. 地区名在线翻译](#3-地区名在线翻译)
- [4. 问题与失败代码](#4-问题与失败代码)
- [5. 服务检测特征](#5-服务检测特征)
- [6. 其他文件](#6-其他文件)
<!-- /toc -->

## 1. GeoIP 数据库

`geoip-cn.mmdb` 是 [Loyalsoldier/geoip](https://github.com/Loyalsoldier/geoip) 的 `Country-only-cn-private.mmdb`，未修改，许可证 [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/)（`geoip-LICENSE`）。它内嵌在内核里，供 `geoip-db = builtin:cn` 使用，只含 CN 与 PRIVATE 两类。

- 来源：<https://raw.githubusercontent.com/Loyalsoldier/geoip/release/Country-only-cn-private.mmdb>
- Git blob：`99b9e382ab649c7afef44cf2059d70f131588953`
- SHA-256：`81f981310fb3e44459c6bc7822b63d619af9a55c61108b201086fb792a1fb50f`
- 取得日期：2026-10-30

更新时从同一来源替换文件，核对上游 SHA-256，更新这里的三项，再跑内核测试。

## 2. 地区中文名

`apps/macos/Sources/SluiceApp/Support/IPRegionNames.swift` 由 `python3 scripts/generate-region-names.py` 生成，不要手改。数据取自 [iso-codes](https://salsa.debian.org/iso-codes-team/iso-codes) 提交 `447f63e93d573420160bfdd48b309f064056793b` 的中文翻译，以 ISO 3166-2 代码为键，常用地区的更正写在 `ip-region-overrides.json`。

- **许可证**：LGPL-2.1-or-later。版权声明保留在生成的文件里，全文是 `iso-codes-LICENSE`，打包时随应用附带。
- **离线生成**：`--source-dir DIR`，目录里放 `zh_CN.po`、`iso_3166-2.json` 和 `iso-codes-LICENSE`。生成器先核对下表的摘要。
- **覆盖要求**：美国各州与特区全部覆盖；US、JP、KR、CA、AU、NZ、DE、SE、FI、NO 缺任何一项翻译时生成失败。上限 512 个名称、24 KiB。
- **旧代码保留**：IP 服务商仍会返回历史代码，所以不按现行区划删除。未知代码走第 3 节的翻译或服务商原文。
- **升级来源版本**：复核翻译与更正，更新这里的提交和摘要，再跑 `swift test --filter 'NetworkFeatureTests|IPRegionTranslatorTests'`。

| 文件 | SHA-256 |
| --- | --- |
| `iso_3166-2/zh_CN.po` | `704e0bf33beefc53313ecbfc482b499c84275d8ccf7c346cad8c24c30bce9a9c` |
| `data/iso_3166-2.json` | `78c90ef7fc25b5c2631aac5f089bc9ff6ec22c025c05b6ddbc087a1f1be2e46a` |
| `LICENSES/LGPL-2.1-or-later.txt` | `5749785c8bdefafcb5d798270ed0a967036fe2ca63dcedade1627565dfef81d2` |

核对名称用的参考：

- [中国外交部的美国州名列表](https://www.fmprc.gov.cn/gjhdq_676201/gj_676203/bmz_679954/1206_680528/1206x0_680530/)。
- [Unicode CLDR subdivision names](https://github.com/unicode-org/cldr/blob/release-48/common/subdivisions/zh.xml) as a cross-check, with mainland usage and current names corrected explicitly.
- [Saitama prefecture's Chinese guide](https://www.pref.saitama.lg.jp/a0306/tabunkakyousei/seikatsu-guide_chinese.html).
- [Korean local government names](https://www.gaok.or.kr/front/cityIntroList.do?searchOp1=02&searchOp2=48&searchOp7=CHN) and [Jeonbuk's current name](https://www.jeonbuk.go.kr/chn/board/view.jeonbuk?boardId=BBS_0000125&dataSid=542143&menuCd=DOM_000000805001000000&paging=ok&startPage=9).
- [Korean government province-code list](https://www.nrc.go.kr/hmpd/organ/selectSidoSigunguList.do) for domestic compatibility codes and [Canada's ISO terminology entry](https://www.btb.termiumplus.gc.ca/tpv2alpha/alpha-eng.html?i=&index=frt&lang=eng&srchtxt=IN-TG) for IN-TG.
- [Canada's provinces and territories](https://interview.mofcom.gov.cn/detail/201605/1408.html) and [New Zealand consular map](https://christchurch.china-consulate.gov.cn/lsfws/lqhf/202311/P020231123425677046179.pdf).
- [German federal states](https://www.deutschland.de/zh-hans/topic/politik/deutschland-europa/laender), [Sweden's southwestern provinces](https://gothenburg.mofcom.gov.cn/lqgk/art/2025/art_8f59690cd53a40a799b018bea1a36be6.html), and [Statistics Norway's current county codes](https://dataportal.ssb.no/classifications/104/codes).
- Ministry of Commerce country guides for [France](https://www.mofcom.gov.cn/dl/gbdqzn/upload/faguo.pdf), [Finland](https://www.mofcom.gov.cn/dl/gbdqzn/upload/fenlan.pdf), [Thailand](https://www.mofcom.gov.cn/dl/gbdqzn/upload/taiguo.pdf) and [India](https://www.mofcom.gov.cn/dl/gbdqzn/upload/yindu.pdf).

## 3. 地区名在线翻译

中文界面里，没有汉字的地区名用 [MyMemory GET API](https://mymemory.translated.net/doc/spec.php) 译成简体中文（`IPRegionTranslator`）。不需要密钥，有[匿名用量限制](https://mymemory.translated.net/doc/usagelimits.php)。

- **发送的内容**只有 `地区 | 英文国家名`，不含检测到的 IP、运营商和策略。
- 翻译在 IP 显示之后进行，六秒超时；失败不影响 IP 结果，同名十五分钟后再试，超出配额暂停一小时。
- 结果缓存在 `~/Library/Caches/Sluice/ip-region-translations-v1.json`，90 天过期，最多 128 条、64 KiB。

## 4. 问题与失败代码

两张表各自独立，内核与应用的测试都读它们，只改一边会失败。

- `problem-codes.txt`：要告诉用户的问题，顺序同 `src/problem.rs` 的 `Code`，应用在 `NoticeCatalog.swift` 里每个代码有一条文案。
- `connection-failure-codes.txt`：单条连接的失败代码，对应 `src/connection_failure.rs` 的 `Code`。应用直接读 API 的代码，不解析 notes。

| 代码（前缀 `connection.`） | 含义 |
| --- | --- |
| failed | 已知失败，但协议只给成功/失败或没有足够类型信息 |
| connect | 底层连接建立失败，没有更具体的 I/O 分类 |
| handshake | 节点握手关闭、损坏回复或不支持的请求 |
| authentication | 节点认证或认证方法被拒绝 |
| denied | 权限或访问策略拒绝 |
| refused | TCP 被拒绝，或 SOCKS 明确报告目标拒绝 |
| unreachable | I/O 或 SOCKS 明确报告主机/网络不可达 |
| timeout | 类型化时限、I/O 超时、SOCKS TTL 到期或 HTTP CONNECT 504 |
| dns | 本地或受守护的名字解析失败，包括没有地址 |
| tls | 节点 TLS/REALITY 或 MITM 目标 TLS 建立失败 |

`failure_stage` 独立表示观察到失败的连接段：直连的连接和 DNS 属于 target；代理端点的连接、TLS、认证和握手默认 node；SOCKS CONNECT 的明确失败、HTTP CONNECT 403/502/504、Hysteria 的目标失败和 MITM 目标 TLS 属于 target。HTTP 401/407 属于 node；其他 HTTP 状态保留 node/handshake，不猜服务器文字。relay 中间跳的目标重新归 node。它不等同于认定物理故障根因：代理静默关闭、隧道断连等可能无法辨认是代理本身还是它后面的目标造成。

## 5. 服务检测特征

`service-checks.json` 内嵌于 `src/services.rs`，只管检测，不改变守护域名或路由，随内核构建交付，没有远程更新。

- `version` 是格式版本，只在格式不兼容时增加；`updated` 是人工复核日期。
- 每个服务有 `name`、`url`、`domains`、`features`。特征有稳定的 `name`、允许的 `statuses`、`body_contains` 或同源的 `redirect_path`、`sources` 和适用边界 `scope`。
- `body_json_pointer` 把文字限定到完整 JSON 的某个字段；`body_json_prefix` 从 HTML 的指定赋值后读取一个完整 JSON 值，截断的对象不算证据。
- 域名按完整主机匹配；跳转只认同源的确切路径，不跟随。普通 403 或 451 不等于地区受限。

| 服务 / 特征 | 公开依据及范围 |
| --- | --- |
| ChatGPT / `chatgpt.unsupported_country` | [RegionRestrictionCheck 的 MediaUnlockTest_ChatGPT](https://github.com/1-stream/RegionRestrictionCheck/blob/main/check.sh) 记录 ios.chat.openai.com 的 `unsupported_country_region_territory`；[OpenAI 官方说明](https://help.openai.com/en/articles/9131992-chatgpt-and-api-services-in-unsupported-countries-and-territories) 解释 unsupported-country 错误。该代码不代表普通 Cloudflare 拒绝，也不保证 chatgpt.com 首页会返回它。 |
| Claude / `claude.unavailable_redirect`、`claude.unavailable_region_page` | 同一公开检测脚本的 AIUnlockTest_Claude 观察 unavailable 目标；[Claude 官方安装排查](https://code.claude.com/docs/en/troubleshoot-install) 明确解释 `App unavailable in region`。本实现只接受同源 `/unavailable` 跳转，或应答中完整的明确地区文案；没有沿用公开脚本把连接错误算作不可用地区的做法。跳转路径归属是公开检测观察，并非官方稳定 API 契约。 |
| Netflix / `netflix.title_region_message` | [官方错误 10013](https://help.netflix.com/en/node/59986) 给出当前地区不能观看该标题的文字。只证明该应答所述内容受限，不证明全站或全片库；官方没有承诺匿名首页会暴露此文字，statuses 仅为保守匹配门槛，不是已抓取的状态码样本。 |
| YouTube / `youtube.video_country_reason` | [Vevo 官方地域策略说明](https://support.vevo.com/hc/en-us/articles/16537396139291-How-to-Update-a-Video-s-Available-Territories) 给出版权地区限制的播放器文字；[yt-dlp 原始实现](https://github.com/yt-dlp/yt-dlp/blob/master/yt_dlp/extractor/youtube/_video.py) 读取 playabilityStatus 下的 errorScreen.playerErrorMessageRenderer.subreason。本实现解析完整 JSON，只在该路径的值里匹配；网页仅支持 `ytInitialPlayerResponse = ` 前缀后完整的 JSON。对象在 16 KiB 上限处截断、前缀不同或文字仅在翻译字典时不判受限；仍是单视频范围。 |
| Gemini、Disney+ | 暂无经复核的匿名小 GET 明确受限特征，`features=[]`，只做可达性判断；不从支持地区表、IP 属地或未公开 RPC 标记猜测。 |

维护时逐条打开来源，核对主机、文字或跳转路径和含义；失效的特征删除或收紧。新增特征要写来源、适用范围和最小的正反样例。改完跑 `cargo test --lib k3_`。

## 6. 其他文件

由本仓库生成或维护，不要手改生成的文件。

| 文件 | 内容 | 来源与更新 |
| --- | --- | --- |
| `templates/smart-{cn,global}.yaml` | 智能配置模板，内置在内核里 | `python3 -I scripts/templates.py` 从同一份定义生成，`--check` 核对；发布见 `scripts/publish-templates.sh` |
| `mihomo-node-options.json` | mihomo 各类节点读取的参数，订阅导入的兼容契约 | `scripts/ci/mihomo_options.py <mihomo 源码> --write` 从 mihomo 源码生成，`--check` 核对（每周节点兼容任务） |
| `network-path.txt` | 网络路径各层、状态与代码的名称（`/v1/status` 的 `path`） | 手写；内核测试 `the_path_tables_match_the_contract` 与应用解码共用 |
| `network-audit.json` | 联网、子进程、回调等生产调用点的归属登记 | `python3 -I scripts/ci/network_inventory.py --record-reviewed`，只在逐个审过改动的调用点后运行；提交前检查核对 |
| `sparkle-public-key.txt` | Sparkle 更新与模板签名的公钥 | 密钥记录见 `docs/release.md` 第 3 节；打包可用 `SPARKLE_ED_PUBLIC_KEY` 覆盖 |
