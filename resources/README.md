# 内置资源与数据来源

`geoip-cn.mmdb` is the unmodified `Country-only-cn-private.mmdb` from
[Loyalsoldier/geoip](https://github.com/Loyalsoldier/geoip), distributed under
[CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) (see `geoip-LICENSE`).
It is embedded in the core for `geoip-db = builtin:cn`; other database paths
continue to use the configured file. It contains CN and PRIVATE classifications.

Source: https://raw.githubusercontent.com/Loyalsoldier/geoip/release/Country-only-cn-private.mmdb
Git blob: `99b9e382ab649c7afef44cf2059d70f131588953`
SHA-256: `81f981310fb3e44459c6bc7822b63d619af9a55c61108b201086fb792a1fb50f`
Retrieved: 2026-10-30. No changes were made to the database.

To update, replace the file from that source, verify its upstream SHA-256,
and update the blob/hash/date here. Run the offline routing tests before shipping.

<!-- toc -->
- [Simplified Chinese subdivision names](#simplified-chinese-subdivision-names)
- [Online region translations](#online-region-translations)
- [Name sources and regeneration](#name-sources-and-regeneration)
- [Problem codes](#problem-codes)
- [连接失败代码](#连接失败代码)
- [服务检测特征（K3）](#服务检测特征k3)
- [其他生成或登记的文件](#其他生成或登记的文件)
<!-- /toc -->

## Simplified Chinese subdivision names

`apps/macos/Sources/SluiceApp/IPRegionNames.swift` is generated from the non-fuzzy,
nonempty Chinese translations in [iso-codes](https://salsa.debian.org/iso-codes-team/iso-codes),
commit `447f63e93d573420160bfdd48b309f064056793b`. Names are keyed by ISO 3166-2 code,
so common exits do not depend on the IP provider's choice of translation. The shipped
table contains **412 names across 30 country/region codes**, selected from US/JP entries
and the reviewed overrides. Its compact UTF-8 JSON representation is **10,526 bytes**;
generation and Swift tests enforce at most **512 names / 24 KiB**. The complete upstream
database is used only by the development generator, not bundled. The source-size comparison was recorded at generation time; current source formatting can change without changing bundled name coverage.
These figures describe the name data/source, not a measured DMG size.
For the table alone, a same-toolchain `swiftc -O -emit-object -module-name RegionNames`
comparison reduced the generated object from 136,880 to 28,528 bytes. This is a
compiler-output comparison, not a measurement of the compressed installer.

All 50 US states and DC are overridden with a complete list checked against the
[Chinese Ministry of Foreign Affairs](https://www.fmprc.gov.cn/gjhdq_676201/gj_676203/bmz_679954/1206_680528/1206x0_680530/),
including 马萨诸塞、康涅狄格、佐治亚、艾奥瓦、蒙大拿、俄克拉何马、罗得岛、南卡罗来纳、
得克萨斯、西弗吉尼亚、威斯康星. Reviewed popular-region names and source corrections
are maintained in `ip-region-overrides.json`, including `JP-09` 栃木县 and `JP-11` 埼玉县.
The app applies Hant-Hans conversion at display time with 阪 excluded, so 大阪府 and
東大阪市 are not corrupted into 大坂府 and 东大坂市.

The generator fails on invalid override codes or missing translations in any of these
10 priority countries' **pinned snapshot** code sets: US, JP, KR, CA, AU, NZ, DE, SE, FI, NO.
Other countries retain selected reviewed popular exits. The UK, Czech Republic,
Spain and Russia have common exits covered (England/Scotland/Wales/
Northern Ireland, London/Manchester/Belfast/Cardiff, Prague, Madrid/Catalonia/Valencia,
Moscow/St Petersburg/Novosibirsk and other major Russian exit regions).

The old snapshot is not a statement of current administrative boundaries. Historical
codes are retained for IP providers that still return them; reviewed additions include
Norway's 2024 county codes, Korean domestic province codes 51/52 alongside ISO 42/45,
and IN-TG alongside the snapshot's IN-TS. Newly assigned or other unknown codes still
use the online/provider fallback. Singapore remains country-only, while mainland China/HK/MO/TW retain the
existing province/city display.

## Online region translations

`IPRegionTranslator` uses Foundation URLSession and the documented HTTPS
[MyMemory GET API](https://mymemory.translated.net/doc/spec.php). No model, SDK,
API key, full database download or new package dependency is shipped. In Chinese mode,
nonlocal region names that lack Han characters are translated from English to zh-CN.
Existing Chinese provider names remain available immediately. Request text is
`region | English country name`, with no detected-IP/ISP/policy parameters. Only
validated Chinese region/country pairs are accepted; malformed/error responses fall back.
The original provider fields are preserved for English mode.

Translation runs after IP publication, uses current macOS network settings and has a
six-second resource timeout. Identical concurrent IPv4/IPv6 requests are shared.
Failures back off for fifteen minutes per name; quota exhaustion pauses requests for
one hour. [Anonymous service limits](https://mymemory.translated.net/doc/usagelimits.php)
apply. A failed translation never changes the detected IP or its lookup error state,
and old completions cannot overwrite a changed exit.

Successful translations expire after 90 days. Runtime cache:
`~/Library/Caches/Sluice/ip-region-translations-v1.json`, at most 128 entries / 64 KiB.
The cache is separate from the app bundle. Tests cover persistence, expiration,
concurrent deduplication, quota/backoff, malformed output and stale UI completions.

## Name sources and regeneration

References used to check names and compatibility:

- [Unicode CLDR subdivision names](https://github.com/unicode-org/cldr/blob/release-48/common/subdivisions/zh.xml) as a cross-check, with mainland usage and current names corrected explicitly.
- [Saitama prefecture's Chinese guide](https://www.pref.saitama.lg.jp/a0306/tabunkakyousei/seikatsu-guide_chinese.html).
- [Korean local government names](https://www.gaok.or.kr/front/cityIntroList.do?searchOp1=02&searchOp2=48&searchOp7=CHN) and [Jeonbuk's current name](https://www.jeonbuk.go.kr/chn/board/view.jeonbuk?boardId=BBS_0000125&dataSid=542143&menuCd=DOM_000000805001000000&paging=ok&startPage=9).
- [Korean government province-code list](https://www.nrc.go.kr/hmpd/organ/selectSidoSigunguList.do) for domestic compatibility codes and [Canada's ISO terminology entry](https://www.btb.termiumplus.gc.ca/tpv2alpha/alpha-eng.html?i=&index=frt&lang=eng&srchtxt=IN-TG) for IN-TG.
- [Canada's provinces and territories](https://interview.mofcom.gov.cn/detail/201605/1408.html) and [New Zealand consular map](https://christchurch.china-consulate.gov.cn/lsfws/lqhf/202311/P020231123425677046179.pdf).
- [German federal states](https://www.deutschland.de/zh-hans/topic/politik/deutschland-europa/laender), [Sweden's southwestern provinces](https://gothenburg.mofcom.gov.cn/lqgk/art/2025/art_8f59690cd53a40a799b018bea1a36be6.html), and [Statistics Norway's current county codes](https://dataportal.ssb.no/classifications/104/codes).
- Ministry of Commerce country guides for [France](https://www.mofcom.gov.cn/dl/gbdqzn/upload/faguo.pdf), [Finland](https://www.mofcom.gov.cn/dl/gbdqzn/upload/fenlan.pdf), [Thailand](https://www.mofcom.gov.cn/dl/gbdqzn/upload/taiguo.pdf) and [India](https://www.mofcom.gov.cn/dl/gbdqzn/upload/yindu.pdf).

The upstream translation is licensed under LGPL-2.1-or-later. Copyright notices
are retained in the generated file; the full license is in `iso-codes-LICENSE`
and is copied into app bundles by the existing packaging script.

Pinned upstream files (paths relative to that commit):

| File | SHA-256 |
| --- | --- |
| `iso_3166-2/zh_CN.po` | `704e0bf33beefc53313ecbfc482b499c84275d8ccf7c346cad8c24c30bce9a9c` |
| `data/iso_3166-2.json` | `78c90ef7fc25b5c2631aac5f089bc9ff6ec22c025c05b6ddbc087a1f1be2e46a` |
| `LICENSES/LGPL-2.1-or-later.txt` | `5749785c8bdefafcb5d798270ed0a967036fe2ca63dcedade1627565dfef81d2` |

Regenerate with `python3 scripts/generate-region-names.py`. For offline regeneration,
use `--source-dir DIR` containing `zh_CN.po`, `iso_3166-2.json` and `iso-codes-LICENSE`.
The generator checks all source hashes before writing. These hashes identify pinned inputs, not a live statement about upstream changes. When updating the source version,
review the translations and overrides, refresh the counts/hashes here and in the user docs,
then run `swift test --filter 'NetworkFeatureTests|IPRegionTranslatorTests'`
and `cargo test ip_info::tests --offline` when the core API changes.

## Problem codes

`problem-codes.txt` lists every problem code in the order of `Code` in `src/problem.rs`. The
app catalog (`NoticeCatalog.swift`) has one entry per code; kernel and app tests both read
this file, so a code added on one side only fails the build.

## 连接失败代码

`connection-failure-codes.txt` 是 `src/connection_failure.rs::Code` 的稳定名称清单，由内核测试核对顺序、唯一性和序列化；与 `problem-codes.txt`、应用 `NoticeCatalog` 分开，原问题板的三方契约不变。应用后续应直接读取 API 的代码，不解析 notes。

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

## 服务检测特征（K3）

`service-checks.json` 内嵌于 `src/services.rs`，结构沿用出口守护的 `website/guard/presets.json`：`version`（schema）、`updated`（人工复核日期）和按服务键组织的 `presets`。守护预设本身不在 resources 下；本文件只管检测，不改变守护域名或路由。当前没有远程自动更新或运行时覆盖；更换数据后随内核构建交付。初版人工复核于 2026-12-05，没有对公网服务发送检测请求。

每个服务有 `name/url/domains/features`。特征有稳定 `name`、允许的 HTTP `statuses`、`body_contains` 或同源的 `redirect_path`、`sources` 和适用边界 `scope`。`body_json_pointer` 可把文字匹配限定到完整 JSON 的具体字段；`body_json_prefix` 允许从 HTML 中指定的赋值前缀后读取一个完整 JSON 值，不能把截断对象当成证据。域名按完整主机匹配，显示名称不能扩大作用范围；跳转只认同源的确切路径，跳转始终不跟随。状态码只是特征的条件，普通 403/451 不等于地区受限。字符串来自公开应答观察或服务方文档，测试只合成最小应答，不冒充抓取的真实服务页面。

| 服务 / 特征 | 公开依据及范围 |
| --- | --- |
| ChatGPT / `chatgpt.unsupported_country` | [RegionRestrictionCheck 的 MediaUnlockTest_ChatGPT](https://github.com/1-stream/RegionRestrictionCheck/blob/main/check.sh) 记录 ios.chat.openai.com 的 `unsupported_country_region_territory`；[OpenAI 官方说明](https://help.openai.com/en/articles/9131992-chatgpt-and-api-services-in-unsupported-countries-and-territories) 解释 unsupported-country 错误。该代码不代表普通 Cloudflare 拒绝，也不保证 chatgpt.com 首页会返回它。 |
| Claude / `claude.unavailable_redirect`、`claude.unavailable_region_page` | 同一公开检测脚本的 AIUnlockTest_Claude 观察 unavailable 目标；[Claude 官方安装排查](https://code.claude.com/docs/en/troubleshoot-install) 明确解释 `App unavailable in region`。本实现只接受同源 `/unavailable` 跳转，或应答中完整的明确地区文案；没有沿用公开脚本把连接错误算作不可用地区的做法。跳转路径归属是公开检测观察，并非官方稳定 API 契约。 |
| Netflix / `netflix.title_region_message` | [官方错误 10013](https://help.netflix.com/en/node/59986) 给出当前地区不能观看该标题的文字。只证明该应答所述内容受限，不证明全站或全片库；官方没有承诺匿名首页会暴露此文字，statuses 仅为保守匹配门槛，不是已抓取的状态码样本。 |
| YouTube / `youtube.video_country_reason` | [Vevo 官方地域策略说明](https://support.vevo.com/hc/en-us/articles/16537396139291-How-to-Update-a-Video-s-Available-Territories) 给出版权地区限制的播放器文字；[yt-dlp 原始实现](https://github.com/yt-dlp/yt-dlp/blob/master/yt_dlp/extractor/youtube/_video.py) 读取 playabilityStatus 下的 errorScreen.playerErrorMessageRenderer.subreason。本实现解析完整 JSON，只在该路径的值里匹配；网页仅支持 `ytInitialPlayerResponse = ` 前缀后完整的 JSON。对象在 16 KiB 上限处截断、前缀不同或文字仅在翻译字典时不判受限；仍是单视频范围。 |
| Gemini、Disney+ | 暂无经复核的匿名小 GET 明确受限特征，`features=[]`，只做可达性判断；不从支持地区表、IP 属地或未公开 RPC 标记猜测。 |

维护时逐条打开来源，核对服务主机、确切文字/跳转路径和含义；来源变更或特征失效时删除或收紧，不能用普通 403/验证码代替。新增来源、适用范围和最小正反样例，更新 `updated`；仅 schema 不兼容时增加 `version` 并同步解析器。运行 `CARGO_TARGET_DIR=/Users/aurora/Code/Sluice/target cargo test --lib k3_ --offline` 与严格 clippy；回环测试必须在允许 bind(127.0.0.1) 的环境补跑。纯内存的数据唯一性/来源、分类和限频测试可单独用 `-- --skip k3_loopback` 运行。

## 其他生成或登记的文件

不是第三方数据，由本仓库生成或维护；不要手改生成的文件。

| 文件 | 内容 | 来源与更新 |
| --- | --- | --- |
| `templates/smart-{cn,global}.yaml` | 智能配置模板，内置在内核里 | `python3 -I scripts/templates.py` 从同一份定义生成，`--check` 核对；发布见 `scripts/publish-templates.sh`，设计见 `docs/design-notes.md`“导入、模板与兼容” |
| `mihomo-node-options.json` | mihomo 各类节点读取的参数，订阅导入的兼容契约 | `scripts/ci/mihomo_options.py <mihomo 源码> --write` 从 mihomo 源码生成，`--check` 核对（每周节点兼容任务） |
| `network-path.txt` | 网络路径各层、状态与代码的名称（`/v1/status` 的 `path`） | 手写；内核测试 `the_path_tables_match_the_contract` 与应用解码共用 |
| `network-audit.json` | 联网、子进程、回调等生产调用点的归属登记 | `python3 -I scripts/ci/network_inventory.py --record-reviewed`，只在逐个审过改动的调用点后运行；提交前检查核对 |
| `sparkle-public-key.txt` | Sparkle 更新与模板签名的公钥 | 密钥记录见 `docs/release.md` 第 3 节；打包可用 `SPARKLE_ED_PUBLIC_KEY` 覆盖 |
