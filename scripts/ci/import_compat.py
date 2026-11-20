#!/usr/bin/env python3
"""Batch-import real Clash/mihomo profiles and compare the result with mihomo itself.

Usage:
  import_compat.py <corpus dir> <work dir> [--sluice target/debug/sluice] [--mihomo mihomo]
                   [--mihomo-home target/compat-mihomo] [--only <name part>]
                   [--baseline scripts/ci/import-compat-baseline.json] [--write-baseline <file>]

Every *.yaml / *.yml in the corpus is a profile as its author published it. Each one is
normalised the same way for both cores: its proxy providers are replaced by one local
file of test nodes (documentation addresses, nothing is contacted through them), TUN,
listeners and the HTTP controller are turned off, and mihomo answers on a Unix socket.
Then:

  1. Sluice imports it twice (copied and managed, `sluice import-profile`), and the
     result is loaded with `sluice catalog` (groups after expansion, rules in order).
  2. mihomo loads the same file; its `/proxies` and `/rules` are read.
  3. Group membership and the ordered rule targets are compared.

The profile is edited as text, a whole top-level block at a time, so anchors and merge
keys reach both cores as the author wrote them. The original text is also imported on
its own. Prints one line per profile and writes report.json and summary.md to the work
dir. Exit status 1 when any profile fails to import or differs.

With --baseline, the known state of each profile (whether mihomo loads it, whether each
import mode works, and the differences already accepted) is read from that file, and
exit status 1 means something is new: a new difference, a new import error, a change in
whether mihomo loads it, or a profile the baseline does not list. Differences that went
away are reported as fixed without failing. --write-baseline saves this run's state. The
corpus list and the downloader are import-compat-corpus.json and fetch_compat_corpus.py.
Stdlib only.
"""
import argparse
import http.client
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path

# Test nodes: names cover the usual region, rate and notice patterns of provider lists.
NODES = [
    ("🇭🇰 香港 01", "ss"), ("香港 02 | IEPL", "vmess"), ("HK-03 x2", "trojan"), ("🇭🇰 Hong Kong 04", "hysteria2"),
    ("🇯🇵 日本 01", "ss"), ("日本 东京 02", "vless"), ("JP Osaka 03", "trojan"),
    ("🇸🇬 新加坡 01", "ss"), ("SG 狮城 02", "vmess"),
    ("🇺🇸 美国 洛杉矶 01", "trojan"), ("US San Jose 02", "ss"),
    ("🇹🇼 台湾 01", "ss"), ("🇰🇷 韩国 首尔 01", "vmess"), ("🇬🇧 英国 伦敦", "trojan"), ("🇩🇪 德国 法兰克福", "ss"),
    ("🇭🇰 香港 家宽 05 0.5x", "ss"), ("美国 高倍率 10x", "trojan"),
]
# Pseudo-nodes some providers add; Sluice shows them as notices, so they are not compared.
NOTICES = ["剩余流量：120.5 GB", "套餐到期：2027-01-01", "官网 example.test"]


def node(name, kind, index):
    server = f"203.0.113.{index + 10}"
    base = {"name": name, "server": server, "port": 443 + index}
    if kind == "ss":
        return {**base, "type": "ss", "cipher": "aes-128-gcm", "password": "fixture"}
    if kind == "vmess":
        return {**base, "type": "vmess", "uuid": "11111111-1111-1111-1111-111111111111", "alterId": 0, "cipher": "auto", "tls": True, "servername": "cdn.example.test"}
    if kind == "vless":
        return {**base, "type": "vless", "uuid": "11111111-1111-1111-1111-111111111111", "tls": True, "servername": "cdn.example.test", "network": "ws", "ws-opts": {"path": "/ws"}}
    if kind == "hysteria2":
        return {**base, "type": "hysteria2", "password": "fixture", "sni": "cdn.example.test"}
    return {**base, "type": "trojan", "password": "fixture", "sni": "cdn.example.test"}


TOP_KEY = re.compile(r"^([A-Za-z0-9_-]+):(.*)$")
DROPPED = {"port", "socks-port", "redir-port", "tproxy-port", "mixed-port", "external-controller", "external-controller-tls",
           "external-controller-unix", "external-controller-pipe", "external-ui", "external-ui-url", "external-ui-name", "secret",
           "listeners", "tunnels", "external-controller-cors", "tun", "allow-lan", "bind-address", "authentication"}


def blocks(text):
    """Top-level `key:` blocks in order, as (key, lines); comments stay with the block above."""
    out = [(None, [])]
    for line in text.splitlines():
        m = TOP_KEY.match(line)
        if m and not line.startswith(("#", " ", "-")):
            out.append((m.group(1), [line]))
        else:
            out[-1][1].append(line)
    return out


def provider_names(lines):
    names = []
    for line in lines[1:]:
        m = re.match(r"^  ([^\s#][^:]*?):", line)
        if m:
            names.append(m.group(1).strip().strip("'\""))
    return names


def direct_downloads(lines):
    """Rule sets download without the profile's own groups, whose test nodes lead nowhere."""
    out = []
    lines = [re.sub(r"^(\s+)proxy\s*:.*$", r"\1proxy: DIRECT", l) if re.match(r"^\s{4,}proxy\s*:", l) else l for l in lines]
    for i, line in enumerate(lines):
        flow = re.match(r"^(  [^\s#][^:]*?:\s*)\{(.*)$", line)
        if flow and re.search(r"[{,]\s*proxy\s*:", line):
            out.append(re.sub(r"([{,]\s*)proxy\s*:\s*[^,}]+", r"\1proxy: DIRECT", line))
            continue
        if flow:
            out.append(f"{flow.group(1)}{{proxy: DIRECT, {flow.group(2)}")
            continue
        out.append(line)
        block = re.match(r"^  [^\s#][^:]*?:\s*(#.*)?$", line)
        body = []
        for later in lines[i + 1:]:
            if re.match(r"^  \S", later):
                break
            body.append(later)
        if block and any(re.match(r"^\s+proxy\s*:", l) for l in body):
            continue
        if block:
            nxt = next((l for l in lines[i + 1:] if l.strip() and not l.strip().startswith("#")), "")
            indent = re.match(r"^(\s*)", nxt).group(1) if len(nxt) - len(nxt.lstrip()) > 2 else "    "
            out.append(f"{indent}proxy: DIRECT")
    return out


def yaml_string(value):
    return json.dumps(value, ensure_ascii=False)


def normalise(text, nodes_file, sock):
    """The profile both cores load: local nodes, no listeners or TUN, a socket controller.
    Edits whole top-level blocks only, so anchors and merges stay as the author wrote them."""
    out, names = [], []
    for key, lines in blocks(text):
        if key == "proxy-providers":
            names = provider_names(lines)
            continue
        if key in DROPPED:
            continue
        if key == "dns":
            # Groups and rules are compared, not resolvers: system DNS keeps rule-set
            # downloads working on machines whose resolver answers through another proxy.
            continue
        if key == "rule-providers":
            lines = direct_downloads(lines)
        out.extend(lines)
    names = names or ["airport"]
    out.append("proxy-providers:")
    for name in names:
        out.append(f"  {yaml_string(name)}: {{type: file, path: {yaml_string(str(nodes_file))}, interval: 3600}}")
    out.append(f"external-controller-unix: {yaml_string(str(sock))}")
    out.append("allow-lan: false")
    out.append("dns: {enable: false}")
    return "\n".join(out) + "\n"


def dump_nodes(nodes):
    return "proxies:\n" + "".join(f"  - {json.dumps(n, ensure_ascii=False)}\n" for n in nodes)


def local_name(reference):
    """`@Source/group/Name` or `@Source/Name` → `Name`, as mihomo names it."""
    if reference.startswith("@") and "/" in reference:
        rest = reference.split("/", 1)[1]
        if rest.startswith("group/"):
            rest = rest[len("group/"):]
        return urllib.parse.unquote(rest)
    return reference


def run(cmd, timeout=120):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost", timeout=10)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(10)
        self.sock.connect(self.path)


def mihomo_get(sock, path):
    conn = UnixHTTP(str(sock))
    conn.request("GET", path)
    body = conn.getresponse().read()
    conn.close()
    return json.loads(body)


def mihomo_state(binary, home, config, sock, log):
    """Group members and rules as mihomo loads them."""
    if sock.exists():
        sock.unlink()
    with open(log, "w") as out:
        # Providers and sockets live in the work dir, outside mihomo's home.
        env = {**os.environ, "SAFE_PATHS": str(Path(config).resolve().parent.parent)}
        proc = subprocess.Popen([binary, "-d", str(home), "-f", str(config)], stdout=out, stderr=subprocess.STDOUT, env=env)
    try:
        deadline = time.time() + 90
        while time.time() < deadline:
            if proc.poll() is not None:
                raise RuntimeError("mihomo exited: " + Path(log).read_text(errors="ignore").strip().splitlines()[-1][:200])
            if sock.exists():
                try:
                    proxies = mihomo_get(sock, "/proxies")["proxies"]
                    rules = mihomo_get(sock, "/rules")["rules"]
                    groups = {name: p.get("all", []) for name, p in proxies.items() if p.get("all") is not None}
                    Path(log).with_suffix(".json").write_text(json.dumps({"groups": groups, "rules": rules, "proxies": sorted(proxies)}, ensure_ascii=False, indent=1))
                    return groups, rules, set(proxies)
                except (OSError, ValueError, KeyError):
                    pass
            time.sleep(0.5)
        raise RuntimeError("mihomo did not answer within 90 s")
    finally:
        proc.terminate()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            proc.kill()


def sluice_import(binary, source, base, mode):
    args = [binary, "import-profile", source.as_uri(), str(base), "Fixture"] + (["--managed"] if mode == "managed" else [])
    out = run(args)
    if out.returncode != 0:
        return None, out.stderr.strip() or out.stdout.strip()
    return out.stdout, None


def sluice_catalog(binary, profile):
    out = run([binary, "catalog", str(profile)], timeout=300)
    if out.returncode != 0:
        raise RuntimeError((out.stderr or out.stdout).strip().splitlines()[-1][:300])
    return json.loads(out.stdout)


def issues_of(profile):
    for line in profile.splitlines():
        if line.startswith("# sluice-import-issues: "):
            return json.loads(line.split(": ", 1)[1])
    return {}


def lost(issues):
    # `dns:enable` is the normalisation's own `dns: {enable: false}`.
    return {k: v for k, v in issues.items() if k.split(":")[0] not in ("format", "count") and not k.split(":")[0].endswith("-degraded")
            and k != "dns:enable"}


def collapse(seq):
    out = []
    for item in seq:
        if not out or out[-1] != item:
            out.append(item)
    return out


def compare(catalog, mihomo_groups, mihomo_rules, mihomo_proxies=frozenset()):
    diffs = []
    sluice_groups = {local_name(g["group"]): [local_name(o["name"]) for o in g["options"]] for g in catalog["groups"]}
    sluice_groups.pop("默认出口", None)
    # mihomo's own GLOBAL lists every policy; only a GLOBAL the profile defines is compared.
    if "GLOBAL" not in sluice_groups:
        mihomo_groups = {k: v for k, v in mihomo_groups.items() if k != "GLOBAL"}
    same = {"REJECT-DROP": "REJECT", "COMPATIBLE": "DIRECT"}
    for name, members in mihomo_groups.items():
        # Sluice keeps one of each member once REJECT-DROP and REJECT are the same policy.
        members = list(dict.fromkeys(same.get(m, m) for m in members if m not in NOTICES and m != "PASS"))
        if name not in sluice_groups:
            diffs.append(f"group missing: {name} ({len(members)} members)")
            continue
        mine = [m for m in sluice_groups[name] if m not in NOTICES]
        if mine == ["REJECT"] and not members:
            continue
        # Every provider here reads the same test nodes, so with several providers a
        # name repeats and only the members, not their order, can be compared.
        repeated = len(mine) != len(set(mine)) or len(members) != len(set(members))
        if set(mine) != set(members):
            extra, missing = sorted(set(mine) - set(members)), sorted(set(members) - set(mine))
            diffs.append(f"group {name}: extra {extra[:4]}{'…' if len(extra) > 4 else ''} missing {missing[:4]}{'…' if len(missing) > 4 else ''}")
        elif mine != members and not repeated:
            diffs.append(f"group {name}: same members, different order")
    for name in sluice_groups.keys() - mihomo_groups.keys():
        # A node with dialer-proxy is a relay group in Sluice and a proxy in mihomo.
        if name not in mihomo_proxies:
            diffs.append(f"group only in Sluice: {name}")
    theirs = collapse([same.get(r["proxy"], r["proxy"]) for r in mihomo_rules])
    mine = collapse([local_name(r["policy"]) for r in catalog.get("rules", [])])
    if theirs != mine:
        at = next((i for i, (a, b) in enumerate(zip(theirs, mine)) if a != b), min(len(theirs), len(mine)))
        diffs.append(f"rule targets differ at #{at}: mihomo {theirs[at:at + 3]} sluice {mine[at:at + 3]} (mihomo {len(mihomo_rules)} rules, sluice {len(catalog.get('rules', []))})")
    return diffs


MODES = ("copied", "managed")


def state(entry):
    """What the baseline records for one profile: stable across runs and machines."""
    mihomo = entry.get("mihomo", {})
    out = {"mihomo": "rejects" if mihomo.get("error") else "loads" if mihomo else "unknown",
           "raw": "fails" if entry.get("raw", {}).get("error") or entry.get("error") else "imports"}
    for mode in MODES:
        m = entry.get(mode, {})
        out[mode] = {"error": True} if m.get("error") or entry.get("error") else {"diffs": sorted(m.get("diffs", []))}
    return out


def against(report, baseline):
    """(new, fixed, missing): what changed since the baseline, as readable lines."""
    new, fixed = [], []
    seen = set()
    for entry in report:
        name = Path(entry["profile"]).stem
        seen.add(name)
        now, was = state(entry), baseline.get(name)
        if was is None:
            new.append(f"{name}: not in the baseline (mihomo {now['mihomo']}, " +
                       ", ".join(f"{m} {'error' if now[m].get('error') else str(len(now[m]['diffs'])) + ' diffs'}" for m in MODES) + ")")
            continue
        if now["mihomo"] != was.get("mihomo"):
            new.append(f"{name}: mihomo {was.get('mihomo')} → {now['mihomo']}" +
                       (f" ({entry['mihomo']['error'][:160]})" if now["mihomo"] == "rejects" else ""))
        if now["raw"] != was.get("raw"):
            (new if now["raw"] == "fails" else fixed).append(f"{name}: the profile as published now {now['raw']}"
                                                            + (f" ({str(entry.get('raw', {}).get('error'))[:160]})" if now["raw"] == "fails" else ""))
        for mode in MODES:
            a, b = was.get(mode, {}), now[mode]
            if a.get("error") and not b.get("error"):
                fixed.append(f"{name} [{mode}]: imports again")
                a = {"diffs": []}
            if b.get("error"):
                if not a.get("error"):
                    new.append(f"{name} [{mode}]: import error: {str(entry.get(mode, {}).get('error') or entry.get('error'))[:200]}")
                continue
            before, after = set(a.get("diffs", [])), set(b["diffs"])
            new += [f"{name} [{mode}]: {d}" for d in sorted(after - before)]
            fixed += [f"{name} [{mode}]: no longer: {d}" for d in sorted(before - after)]
    missing = sorted(baseline.keys() - seen)
    return new, fixed, missing


def summary(report, new, fixed, missing):
    lines = ["# Clash import vs mihomo", ""]
    if new is not None:
        lines += ["## New since the baseline", ""] + ([f"- {l}" for l in new] or ["None."]) + [""]
        lines += ["## Fixed since the baseline", ""] + ([f"- {l}" for l in fixed] or ["None."]) + [""]
        if missing:
            lines += ["## Not run (download failed or not in the corpus)", ""] + [f"- {m}" for m in missing] + [""]
    lines += ["## All profiles", "", "| Profile | mihomo | copied | managed |", "| --- | --- | --- | --- |"]
    for entry in report:
        s = state(entry)
        cells = ["error" if s[m].get("error") else f"{len(s[m]['diffs'])} diffs" if s["mihomo"] == "loads"
                 else "imports, not compared" for m in MODES]
        lines.append(f"| {Path(entry['profile']).stem} | {s['mihomo']} | {cells[0]} | {cells[1]} |")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("corpus", type=Path)
    parser.add_argument("work", type=Path)
    parser.add_argument("--sluice", default="target/debug/sluice")
    parser.add_argument("--mihomo", default=shutil.which("mihomo") or "mihomo")
    parser.add_argument("--only", default="")
    parser.add_argument("--mihomo-home", default="target/compat-mihomo")
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--write-baseline", type=Path)
    args = parser.parse_args()
    baseline = json.loads(args.baseline.read_text())["profiles"] if args.baseline else None
    write_baseline = args.write_baseline.resolve() if args.write_baseline else None
    sluice = str(Path(args.sluice).resolve())
    work = args.work.resolve()
    corpus = args.corpus.resolve()
    work.mkdir(parents=True, exist_ok=True)
    # mihomo opens its socket in its home; Unix socket paths must stay under ~100 bytes.
    home = Path(args.mihomo_home).resolve()
    home.mkdir(parents=True, exist_ok=True)
    nodes_file = work / "nodes.yaml"
    nodes_file.write_text(dump_nodes([node(n, k, i) for i, (n, k) in enumerate(NODES)] +
                                     [node(n, "ss", 50 + i) for i, n in enumerate(NOTICES)]))
    base = work / "base.conf"
    base.write_text("[General]\nhttp-listen = 127.0.0.1:0\nsocks5-listen = 127.0.0.1:0\napi-listen = 127.0.0.1:0\n")
    # Unix socket paths are limited to about 100 bytes: mihomo opens `m.sock` in its home,
    # and this process connects to it by that relative name.
    os.chdir(home)
    report, failed = [], False
    for source in sorted(p for p in corpus.iterdir() if p.suffix in (".yaml", ".yml") and args.only in p.name):
        entry = {"profile": source.name}
        case = work / source.stem
        case.mkdir(exist_ok=True)
        try:
            raw = source.read_text(errors="ignore")
            # The text as published: anchors, merges and comments intact.
            text, error = sluice_import(sluice, source, base, "copied")
            entry["raw"] = {"error": error} if error else {"lost": lost(issues_of(text))}
            config = case / "config.yaml"
            config.write_text(normalise(raw, nodes_file, "m.sock"))
            for mode in ("copied", "managed"):
                text, error = sluice_import(sluice, config, base, mode)
                if error:
                    entry[mode] = {"error": error[:400]}
                    failed = True
                    continue
                target = case / f"sluice-{mode}.conf"
                target.write_text(text)
                entry[mode] = {"issues": issues_of(text), "catalog": None}
                try:
                    entry[mode]["catalog"] = sluice_catalog(sluice, target)
                except RuntimeError as e:
                    entry[mode]["error"] = f"catalog: {e}"
                    failed = True
            try:
                groups, rules, proxies = mihomo_state(args.mihomo, home, config, Path("m.sock"), case / "mihomo.log")
                entry["mihomo"] = {"groups": len(groups), "rules": len(rules)}
                for mode in ("copied", "managed"):
                    if entry.get(mode, {}).get("catalog"):
                        entry[mode]["diffs"] = compare(entry[mode]["catalog"], groups, rules, proxies)
                        failed |= bool(entry[mode]["diffs"])
            except RuntimeError as e:
                entry["mihomo"] = {"error": str(e)}
        except Exception as e:  # one broken profile must not hide the others
            entry["error"] = f"{type(e).__name__}: {e}"
            failed = True
        report.append(entry)
        line = [source.name[:48].ljust(48)]
        for mode in ("copied", "managed"):
            m = entry.get(mode, {})
            line.append(f"{mode}: " + ("ERROR" if m.get("error") else f"{len(m.get('diffs', []))} diffs, lost {sum(lost(m.get('issues', {})).values())}"))
        line.append("mihomo: " + (entry.get("mihomo", {}).get("error", "")[:60] or f"{entry.get('mihomo', {}).get('groups')} groups {entry.get('mihomo', {}).get('rules')} rules"))
        print(" | ".join(line), flush=True)
    for entry in report:
        for mode in ("copied", "managed"):
            for m in [entry.get(mode, {})]:
                m.pop("catalog", None)
    (work / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2))
    if write_baseline:
        write_baseline.write_text(json.dumps({
            "comment": "Known state of each profile in import-compat-corpus.json; written by import_compat.py --write-baseline.",
            "profiles": {Path(e["profile"]).stem: state(e) for e in report}}, ensure_ascii=False, indent=2) + "\n")
    if baseline is None:
        (work / "summary.md").write_text(summary(report, None, None, None))
        return 1 if failed else 0
    if args.only:
        baseline = {k: v for k, v in baseline.items() if args.only in k}
    new, fixed, missing = against(report, baseline)
    (work / "summary.md").write_text(summary(report, new, fixed, missing))
    for label, items in (("NEW", new), ("fixed", fixed), ("not run", missing)):
        for item in items:
            print(f"{label}: {item}")
    return 1 if new else 0


if __name__ == "__main__":
    sys.exit(main())
