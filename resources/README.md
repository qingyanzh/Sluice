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
