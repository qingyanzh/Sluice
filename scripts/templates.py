#!/usr/bin/env python3
"""Builds the smart-profile templates resources/templates/smart-{cn,global}.yaml from one
definition, so the two variants cannot drift apart.

    python3 -I scripts/templates.py           write both templates
    python3 -I scripts/templates.py --check   fail if a written template is out of date

Design (see docs/design-notes.md "导入、模板与兼容", 分组原则): a group exists only when users switch it
for a real reason and switching it really moves that traffic. Groups follow what the
traffic needs from its exit, not what kind of site it is:

  默认出口   everything abroad that has no stronger need
  AI/TikTok  avoid mainland China and Hong Kong addresses; flags accounts whose address
             keeps changing, so its first choice is a `smart` group that keeps one exit per
             site among non-HK, non-mainland, normal-rate nodes
  流媒体     catalogues differ by region; YouTube's QUIC is refused so it falls back to TCP,
             which most shared nodes carry far better than UDP
  社交       Telegram (its domains and its own address ranges: the app connects by IP),
             X, Meta, Discord, Signal, LINE
  回国       (global only) mainland sites direct, or through a mainland node for
             region-locked music and video
  广告拦截   off by default: broad ad lists also block sign-in and analytics requests,
             and a beginner only sees "the site is broken"

Apple, Microsoft and Steam downloads go direct by rule in the mainland variant (their
mainland CDNs are faster and keep airport traffic for what needs it); GitHub, Google and the
Steam store follow 默认出口. Region groups appear only when the node scope has such nodes.

Restricted services offer only their filtered nodes and their filtered smart group; empty
candidates reject. Confirmed exit regions take precedence over name guesses.

Bump VERSION for every published change. RENAMES maps removed group names to the group that
took over their traffic, so saved choices follow; list each old name once.
"""
import pathlib
import sys

VERSION = "2026121101"
# 2.0.3: the first core that loads a smart group with no nodes yet and carries renamed
# groups' choices; 2.0.2 keeps its built-in template.
# Region-exclusion metadata was added after the published 2.1.8 core.
MIN_APP = "2.1.9"
RENAMES = [("Telegram", "社交"), ("社交媒体", "社交")]

REGIONS = [  # name, code, pattern
    ("香港", "HK", r"香港|港深|深港|🇭🇰|(?<![a-z])hk(?![a-z])|hong ?kong"),
    ("台湾", "TW", r"台湾|台灣|台北|🇹🇼|(?<![a-z])tw(?![a-z])|taiwan|taipei"),
    ("日本", "JP", r"日本|东京|大阪|🇯🇵|(?<![a-z])jp(?![a-z])|japan|tokyo|osaka"),
    ("新加坡", "SG", r"新加坡|狮城|🇸🇬|(?<![a-z])sg(?![a-z])|singapore"),
    ("美国", "US", r"美国|美國|洛杉矶|圣何塞|西雅图|硅谷|🇺🇸|(?<![a-z])us(?![a-z])|united states|america|los angeles|san jose|seattle"),
    ("韩国", "KR", r"韩国|韓國|首尔|🇰🇷|(?<![a-z])kr(?![a-z])|korea|seoul"),
]
# Mainland nodes ("中国 回国 01"), not "中国香港" and not line names such as "CN2 GIA".
MAINLAND = ("中国", "CN", r"中国(?!香港|台湾|澳门)|大陆|回国|🇨🇳|(?<![a-z])cn(?![a-z0-9])")
# Multiplied-rate nodes: "x2", "2×", "10倍", "高倍" — not "0.5x" or "1x".
SLOW = r"高倍|(?<![\d.])(?:[2-9]|[1-9]\d+)(?:\.\d+)?\s*(?:x|×|倍)|(?:x|×)\s*(?:[2-9]|[1-9]\d+)(?:\.\d+)?(?![\d.])"
TEST_URL = "https://www.gstatic.com/generate_204"

PRIVATE_IPS = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "169.254.0.0/16",
               "100.64.0.0/10", "fc00::/7", "fe80::/10", "::1/128"]
# Telegram's published ranges (core.telegram.org/resources/cidr.txt, as merged in
# meta-rules-dat geoip.dat "telegram").
TELEGRAM_IPS = ["91.105.192.0/23", "91.108.4.0/22", "91.108.8.0/21", "91.108.16.0/21", "91.108.56.0/22",
                "95.161.64.0/20", "149.154.160.0/20", "185.76.151.0/24", "2001:67c:4e8::/48",
                "2001:b28:f23c::/47", "2001:b28:f23f::/48", "2a0a:f280::/32"]
AI = ["openai", "anthropic", "google-gemini", "xai", "perplexity", "category-ai-!cn"]
SOCIAL = ["telegram", "twitter", "facebook", "instagram", "whatsapp", "discord", "signal", "line"]
STREAMING = ["youtube", "netflix", "disney", "hbo", "primevideo", "apple-tvplus", "spotify", "twitch"]

# Region restrictions are source-candidate filters, not a live egress guarantee.
SERVICE_EXITS = [("AI", ["CN", "HK"], AI), ("TikTok", ["CN", "HK"], ["tiktok"])]

ROOT = pathlib.Path(__file__).resolve().parent.parent / "resources" / "templates"


def quote(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def anchor(name, pattern):
    return f"x-{name}: &{name} {quote('(?i)(' + pattern + ')')}"


def build(variant):
    mainland = variant == "cn"
    names = [r[0] for r in REGIONS]
    known = "|".join(r[2] for r in REGIONS + [MAINLAND])
    title = "中国大陆" if mainland else "其他地区"
    out = [
        f"# Sluice 智能配置模板（{title}）。由 scripts/templates.py 生成，不要直接修改。",
        f"# sluice-template-version: {VERSION}",
        f"# sluice-template-min-app: {MIN_APP}",
        "# sluice-template-renames: " + ", ".join(f"{old}={new}" for old, new in RENAMES),
        "# 分组按出口要求划分：默认出口；AI与TikTok（避开中国大陆与香港地址，按网站固定出口）；流媒体（按地区）；社交（含 Telegram 地址段）；"
        + ("广告拦截（默认不拦截）。Apple、Microsoft、Steam 下载与国内网站直连。" if mainland else "回国（中国网站默认直连，可改走中国节点）；广告拦截（默认不拦截）。"),
        "# 没有节点的地区组不显示；确认过出口的节点按出口地区（sluice-region）归类，否则按名称。",
        "",
    ]
    for (name, code, pattern) in REGIONS:
        out.append(anchor(code.lower(), pattern))
    out.append(anchor("cn", MAINLAND[2]))
    out.append(anchor("slow", SLOW))
    out.append(anchor("other", "^(?!.*(" + known + ")).*$"))
    out.append(anchor("not-default", r"(?:" + MAINLAND[2] + r")|(?:" + SLOW + r")"))
    patterns = {code: pattern for _, code, pattern in REGIONS + [MAINLAND]}
    for service, excluded, _ in SERVICE_EXITS:
        out.append(anchor("exclude-" + service.lower(), "|".join("(?:" + patterns[code] + ")" for code in excluded)))
    out.append(f"x-auto: &auto {{type: url-test, include-all-providers: true, url: {quote(TEST_URL)}, interval: 300, tolerance: 100, latency-metric: rtt}}")
    out.append("")

    regions = names + ["其他地区"]
    out.append("proxy-groups:")
    group = lambda text: out.append("  - " + text)
    group("{name: 默认出口, type: select, proxies: [" + ", ".join(["自动选择"] + regions + ["全部节点", "DIRECT"]) + "]}")
    for service, excluded, _ in SERVICE_EXITS:
        restrictions = f"include-all-providers: true, sluice-exclude-regions: [{', '.join(excluded)}], sluice-exclude-region-filter: *exclude-{service.lower()}, exclude-filter: *slow"
        group(f"{{name: {service}, type: select, proxies: [{service} 自动], {restrictions}}}")
        group(f"{{name: {service} 自动, type: smart, url: {quote(TEST_URL)}, interval: 300, {restrictions}}}")
    group("{name: 流媒体, type: select, proxies: [" + ", ".join(["默认出口"] + regions + ["全部节点"]) + "]}")
    group("{name: 社交, type: select, proxies: [" + ", ".join(["默认出口"] + regions + ["全部节点"]) + "]}")
    if not mainland:
        group("{name: 回国, type: select, proxies: [DIRECT, 中国]}")
    group("{name: 广告拦截, type: select, proxies: [DIRECT, REJECT]}")
    group("{name: 自动选择, <<: *auto, exclude-filter: *not-default}")
    for (name, code, _) in REGIONS:
        group(f"{{name: {name}, <<: *auto, sluice-region: {code}, filter: *{code.lower()}, exclude-filter: *slow}}")
    if not mainland:
        group("{name: 中国, <<: *auto, sluice-region: CN, filter: *cn, exclude-filter: *slow}")
    group("{name: 其他地区, type: select, include-all-providers: true, sluice-region: OTHER, filter: *other}")
    group("{name: 全部节点, type: select, include-all-providers: true}")
    out.append("")

    out.append("rules:")
    rule = lambda text: out.append("  - " + text)
    rule("GEOSITE,private,DIRECT")
    for cidr in PRIVATE_IPS:
        rule(f"{'IP-CIDR6' if ':' in cidr else 'IP-CIDR'},{cidr},DIRECT,no-resolve")
    rule("GEOSITE,category-ads-all,广告拦截")
    for service, _, tags in SERVICE_EXITS:
        for tag in tags:
            rule(f"GEOSITE,{tag},{service}")
    rule("AND,((NETWORK,UDP),(DST-PORT,443),(GEOSITE,youtube)),REJECT")
    for tag in STREAMING:
        rule(f"GEOSITE,{tag},流媒体")
    for tag in SOCIAL:
        rule(f"GEOSITE,{tag},社交")
    for cidr in TELEGRAM_IPS:
        rule(f"{'IP-CIDR6' if ':' in cidr else 'IP-CIDR'},{cidr},社交,no-resolve")
    if mainland:
        rule("GEOSITE,github,默认出口")
        rule("GEOSITE,steam@cn,DIRECT")
        rule("GEOSITE,apple,DIRECT")
        rule("GEOSITE,microsoft,DIRECT")
        rule("GEOSITE,geolocation-!cn,默认出口")
        rule("GEOSITE,cn,DIRECT")
        rule("GEOIP,CN,DIRECT")
    else:
        rule("GEOSITE,cn,回国")
        rule("GEOIP,CN,回国")
    rule("MATCH,默认出口")
    return "\n".join(out) + "\n"


def main():
    check = "--check" in sys.argv[1:]
    stale = []
    for variant in ("cn", "global"):
        path = ROOT / f"smart-{variant}.yaml"
        text = build(variant)
        if check:
            if not path.exists() or path.read_text(encoding="utf-8") != text:
                stale.append(path.name)
        else:
            path.write_text(text, encoding="utf-8")
            print(f"wrote {path.relative_to(ROOT.parent.parent)}")
    if stale:
        sys.exit("out of date (run python3 -I scripts/templates.py): " + ", ".join(stale))


if __name__ == "__main__":
    main()
