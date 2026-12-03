#!/usr/bin/env python3
"""Routes known hosts through both smart-profile templates with a given GeoSite database and
fails when one lands somewhere the template design does not intend. publish-templates.sh runs
it on the exact database it is about to sign, so a template never ships with a category the
database renamed or dropped.

    python3 -I scripts/check-templates.py --sluice target/release/sluice --geosite geosite.dat

Only local files are read; no host is resolved (every case is matched by a domain or an
address rule before GEOIP needs a lookup).
"""
import argparse
import pathlib
import subprocess
import sys
import tempfile
import urllib.parse

NODES = ["🇭🇰 香港 01", "🇺🇸 美国 01", "🇯🇵 日本 01", "🇸🇬 新加坡 01"]

# host, expected policy (template group, DIRECT or REJECT), options for `sluice route`.
COMMON = [
    ("chatgpt.com", "AI"), ("claude.ai", "AI"), ("api.anthropic.com", "AI"), ("gemini.google.com", "AI"),
    ("www.perplexity.ai", "AI"), ("copilot.microsoft.com", "AI"),
    ("www.youtube.com", "流媒体"), ("www.netflix.com", "流媒体"), ("www.disneyplus.com", "流媒体"),
    ("open.spotify.com", "流媒体"), ("www.tiktok.com", "TikTok"), ("tv.apple.com", "流媒体"),
    ("t.me", "社交"), ("web.telegram.org", "社交"), ("91.108.4.1", "社交"), ("149.154.167.51", "社交"),
    ("[2001:b28:f23d::1]", "社交"), ("x.com", "社交"), ("www.instagram.com", "社交"), ("discord.com", "社交"),
    ("doubleclick.net", "广告拦截"),
    ("192.168.1.1", "DIRECT"), ("10.0.0.8", "DIRECT"),
    ("www.google.com", "默认出口"), ("github.com", "默认出口"), ("store.steampowered.com", "默认出口"),
    ("1.1.1.1", "默认出口"),
    ("www.youtube.com:443", "REJECT", ["--proto", "udp"]),
]
VARIANTS = {
    "smart-cn": COMMON + [
        ("www.baidu.com", "DIRECT"), ("www.bilibili.com", "DIRECT"), ("114.114.114.114", "DIRECT"),
        ("apps.apple.com", "DIRECT"), ("www.icloud.com", "DIRECT"), ("download.windowsupdate.com", "DIRECT"),
        ("steamserver.net", "DIRECT"),
    ],
    "smart-global": COMMON + [
        ("www.baidu.com", "回国"), ("www.bilibili.com", "回国"), ("114.114.114.114", "回国"),
        ("apps.apple.com", "默认出口"),
    ],
}
# Groups that must never leave through a Hong Kong node with these fixture nodes.
NOT_HONG_KONG = {"AI", "TikTok"}
TEMPLATE = "@Sluice 模板/group/"


def route(sluice, profile, host, options):
    out = subprocess.run([sluice, "route", str(profile), host, *options], capture_output=True, text=True, timeout=120)
    if out.returncode != 0:
        raise RuntimeError(f"sluice route {host}: {out.stderr.strip() or out.stdout.strip()}")
    fields = {}
    for line in out.stdout.splitlines():
        key, _, value = line.strip().partition(":")
        if key in ("rule", "policy", "outbound"):
            fields[key] = urllib.parse.unquote(value.strip())
    return fields


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--sluice", required=True)
    parser.add_argument("--geosite", required=True)
    args = parser.parse_args()
    sluice = str(pathlib.Path(args.sluice).resolve())
    geosite = pathlib.Path(args.geosite).resolve()
    failures = []
    with tempfile.TemporaryDirectory(prefix="sluice-template-check-") as tmp:
        tmp = pathlib.Path(tmp)
        nodes = tmp / "nodes.yaml"
        nodes.write_text("proxies:\n" + "".join(
            f'  - {{name: "{name}", type: trojan, server: n{i}.example, port: 443, password: x}}\n' for i, name in enumerate(NODES)), encoding="utf-8")
        base = tmp / "base.conf"
        base.write_text(f"[General]\ngeosite-db = {geosite}\ngeoip-db = builtin:cn\n", encoding="utf-8")
        for variant, cases in VARIANTS.items():
            made = subprocess.run([sluice, "smart-profile", str(base), variant, f"机场={nodes.as_uri()}"], capture_output=True, text=True, timeout=120)
            if made.returncode != 0:
                sys.exit(f"{variant}: smart-profile failed: {made.stderr.strip()}")
            profile = tmp / f"{variant}.conf"
            profile.write_text(made.stdout, encoding="utf-8")
            for case in cases:
                host, expected, options = case[0], case[1], (case[2] if len(case) > 2 else [])
                try:
                    got = route(sluice, profile, host, options)
                except Exception as error:  # noqa: BLE001 - reported with the case
                    failures.append(f"{variant} {host}: {error}")
                    continue
                policy = got.get("policy", "").removeprefix(TEMPLATE)
                if policy != expected:
                    failures.append(f"{variant} {host} {' '.join(options)}: expected {expected}, got {policy} ({got.get('rule')})")
                elif expected in NOT_HONG_KONG and "香港" in got.get("outbound", ""):
                    failures.append(f"{variant} {host}: {expected} left through {got.get('outbound')}")
            print(f"{variant}: {len(cases)} hosts checked")
    if failures:
        sys.exit("template routing check failed:\n  " + "\n  ".join(failures))
    print("template routing check passed")


if __name__ == "__main__":
    main()
