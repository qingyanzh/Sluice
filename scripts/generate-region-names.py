#!/usr/bin/env python3
"""Generate the offline IP region name table from a pinned iso-codes translation.

Usage: python3 scripts/generate-region-names.py [--source-dir DIR]
DIR contains zh_CN.po, iso_3166-2.json and iso-codes-LICENSE; otherwise download
them from the pinned upstream commit. Fuzzy/untranslated entries are excluded
unless a reviewed local override exists in resources/ip-region-overrides.json.
Only US/JP and the reviewed overrides are shipped; other names are translated online.
"""

import argparse
import ast
import hashlib
import json
from pathlib import Path
import re
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
COMMIT = "447f63e93d573420160bfdd48b309f064056793b"
BASE = f"https://salsa.debian.org/iso-codes-team/iso-codes/-/raw/{COMMIT}/"
SOURCES = {
    "zh_CN.po": "iso_3166-2/zh_CN.po",
    "iso_3166-2.json": "data/iso_3166-2.json",
    "iso-codes-LICENSE": "LICENSES/LGPL-2.1-or-later.txt",
}
SHA256 = {
    "zh_CN.po": "704e0bf33beefc53313ecbfc482b499c84275d8ccf7c346cad8c24c30bce9a9c",
    "iso_3166-2.json": "78c90ef7fc25b5c2631aac5f089bc9ff6ec22c025c05b6ddbc087a1f1be2e46a",
    "iso-codes-LICENSE": "5749785c8bdefafcb5d798270ed0a967036fe2ca63dcedade1627565dfef81d2",
}

# Full 50-state + DC list, checked against the Chinese Ministry of Foreign Affairs:
# https://www.fmprc.gov.cn/gjhdq_676201/gj_676203/bmz_679954/1206_680528/1206x0_680530/
# Overrides also avoid ambiguous upstream names shared with other countries.
US_NAMES = {
    "AK": "阿拉斯加州", "AL": "亚拉巴马州", "AR": "阿肯色州", "AZ": "亚利桑那州",
    "CA": "加利福尼亚州", "CO": "科罗拉多州", "CT": "康涅狄格州", "DC": "哥伦比亚特区",
    "DE": "特拉华州", "FL": "佛罗里达州", "GA": "佐治亚州", "HI": "夏威夷州",
    "IA": "艾奥瓦州", "ID": "爱达荷州", "IL": "伊利诺伊州", "IN": "印第安纳州",
    "KS": "堪萨斯州", "KY": "肯塔基州", "LA": "路易斯安那州", "MA": "马萨诸塞州",
    "MD": "马里兰州", "ME": "缅因州", "MI": "密歇根州", "MN": "明尼苏达州",
    "MO": "密苏里州", "MS": "密西西比州", "MT": "蒙大拿州", "NC": "北卡罗来纳州",
    "ND": "北达科他州", "NE": "内布拉斯加州", "NH": "新罕布什尔州", "NJ": "新泽西州",
    "NM": "新墨西哥州", "NV": "内华达州", "NY": "纽约州", "OH": "俄亥俄州",
    "OK": "俄克拉何马州", "OR": "俄勒冈州", "PA": "宾夕法尼亚州", "RI": "罗得岛州",
    "SC": "南卡罗来纳州", "SD": "南达科他州", "TN": "田纳西州", "TX": "得克萨斯州",
    "UT": "犹他州", "VA": "弗吉尼亚州", "VT": "佛蒙特州", "WA": "华盛顿州",
    "WI": "威斯康星州", "WV": "西弗吉尼亚州", "WY": "怀俄明州",
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-dir", type=Path)
    args = parser.parse_args()
    sources = {}
    for name, path in SOURCES.items():
        sources[name] = ((args.source_dir / name).read_bytes() if args.source_dir
                         else urllib.request.urlopen(BASE + path, timeout=30).read())
        if hashlib.sha256(sources[name]).hexdigest() != SHA256[name]:
            raise ValueError(f"Source checksum mismatch: {name}")
    valid_codes = {row["code"] for row in json.loads(sources["iso_3166-2.json"])["3166-2"]}
    po = sources["zh_CN.po"].decode()
    names = {}
    for block in re.split(r"\n\s*\n", po):
        if re.search(r"^#,.*\bfuzzy\b", block, re.M):
            continue
        comments = "\n".join(line for line in block.splitlines() if line.startswith("#. Name for "))
        codes = re.findall(r"\b[A-Z]{2}-[A-Z0-9]+\b", comments)
        value, active = "", False
        for line in block.splitlines():
            if line.startswith("msgstr "):
                value, active = ast.literal_eval(line[7:]), True
            elif active and line.startswith('"'):
                value += ast.literal_eval(line)
        if value and any("\u3400" <= c <= "\u9fff" for c in value):
            for code in codes:
                if code in valid_codes:
                    names[code] = value
    assert len(US_NAMES) == 51
    names.update({f"US-{code}": name for code, name in US_NAMES.items()})
    reviewed = json.loads((ROOT / "resources/ip-region-overrides.json").read_text())
    overrides = {f"{country}-{code}": name
                 for country, regions in reviewed["countries"].items() for code, name in regions.items()}
    extra_codes = set(reviewed["extra_codes"])
    unknown = overrides.keys() - valid_codes - extra_codes
    if unknown or extra_codes - overrides.keys():
        raise ValueError(f"Invalid reviewed code list: {sorted(unknown | (extra_codes - overrides.keys()))}")
    for code, name in overrides.items():
        if not re.fullmatch(r"[A-Z]{2}-[A-Z0-9]+", code) or not name.strip():
            raise ValueError(f"Invalid reviewed name: {code} {name!r}")
    names.update(overrides)
    names = {code: name for code, name in names.items()
             if code.startswith(("US-", "JP-")) or code in overrides}
    for country in reviewed["complete_countries"]:
        codes = {code for code in valid_codes if code.startswith(country + "-")}
        if not codes or codes - names.keys():
            raise ValueError(f"Incomplete priority country {country}: {sorted(codes - names.keys())}")
    payload_size = len(json.dumps(names, ensure_ascii=False, separators=(",", ":")).encode())
    if len(names) > 512 or payload_size > 24 * 1024:
        raise ValueError(f"Local names exceed size budget: {len(names)} entries, {payload_size} bytes")
    countries = len({code[:2] for code in names})
    credits = "\n".join("// " + line.removeprefix("# ") for line in po.splitlines()[:15])
    header = (f"// Generated by scripts/generate-region-names.py; do not edit.\n"
              f"// Source: {BASE}iso_3166-2/zh_CN.po\n"
              f"// Compact table: {len(names)} names / {payload_size} UTF-8 JSON bytes; cap 512 names / 24 KiB.\n"
              "// US states/DC use the complete MFA list; reviewed hot regions: resources/ip-region-overrides.json.\n"
              "// License and source details: resources/README.md, resources/iso-codes-LICENSE.\n"
              f"{credits}\n\nenum IPRegionNames {{\n    static let chinese: [String: String] = [\n")
    rows = [f"        {json.dumps(code)}: {json.dumps(name, ensure_ascii=False)},"
            for code, name in sorted(names.items())]
    output = ROOT / "apps/macos/Sources/SluiceApp/Support/IPRegionNames.swift"
    output.write_text(header + "\n".join(rows) + "\n    ]\n}\n")
    (ROOT / "resources/iso-codes-LICENSE").write_bytes(sources["iso-codes-LICENSE"])
    print(f"Generated {len(names)} names / {countries} country codes; "
          f"{len(valid_codes - names.keys())} source ISO codes remain uncovered; "
          f"{len(reviewed['complete_countries'])} priority countries pass complete snapshot coverage.")
    for name, data in sources.items():
        print(f"{name}: SHA-256 {hashlib.sha256(data).hexdigest()}")


if __name__ == "__main__":
    main()
