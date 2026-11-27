#!/usr/bin/env python3
"""Compare the nodes Sluice takes from Clash/mihomo files with the nodes mihomo itself loads.

Usage:
  node_compat.py <corpus dir> <work dir> [--sluice target/debug/sluice] [--mihomo mihomo]
                 [--only <name part>] [--baseline scripts/ci/node-compat-baseline.json]
                 [--write-baseline <file>]

Sluice imports only nodes (`sluice import-nodes`), so this is the comparison that matters:
for every *.yaml / *.yml in the corpus, plus scripts/ci/node-compat-fixture.yaml,

  1. Sluice reads the file with `sluice import-nodes` (nodes, relay chains, skipped entries).
  2. Each entry of the file's `proxies:` list is checked by mihomo on its own (`mihomo -t`),
     so one entry mihomo rejects does not hide the others.
  3. mihomo loads the entries it accepts; their types come from its `/proxies`.
  4. Per node: mihomo accepts it but Sluice skipped it (`skipped`), Sluice took a node
     mihomo rejects (`lenient`), the protocol differs (`type`), or a `dialer-proxy` node did
     not become a chain (`chain`).

Prints one line per file and writes report.json and summary.md to the work dir. With
--baseline, exit status 1 means something is new against the accepted differences;
differences that went away are listed as fixed.

Share-link lists (*.txt, plain or base64 as V2Board, Xboard and SSPanel serve them, plus
scripts/ci/node-compat-links.txt and its base64 form) are compared the same way, except that
mihomo reads the whole list as a file proxy provider: links it cannot parse are simply absent. Without it, any difference fails.
--write-baseline saves this run's state. Proxy providers are not downloaded: their
nodes are a subscription's, which the subscription tests cover. Stdlib only.
"""
import argparse
import base64
import http.client
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
FIXTURE = ROOT / "node-compat-fixture.yaml"
LINKS = ROOT / "node-compat-links.txt"
TOP_KEY = re.compile(r"^([A-Za-z0-9_-]+)\s*:")
# mihomo's type names → Sluice's line kinds.
TYPES = {
    "shadowsocks": "ss", "shadowsocksr": "ssr", "snell": "snell", "socks5": "socks5", "http": "http",
    "vmess": "vmess", "vless": "vless", "trojan": "trojan", "hysteria": "hysteria", "hysteria2": "hysteria2",
    "tuic": "tuic", "wireguard": "wireguard", "anytls": "anytls", "ssh": "ssh", "direct": "direct",
    "reject": "reject", "mieru": "mieru", "juicity": "juicity",
}
BUILT_IN = {"DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE", "GLOBAL"}


def blocks(text):
    """Top-level `key:` blocks in order, as (key, lines)."""
    out = [(None, [])]
    for line in text.splitlines():
        m = TOP_KEY.match(line)
        if m and not line.startswith(("#", " ", "-")):
            out.append((m.group(1), [line]))
        else:
            out[-1][1].append(line)
    return out


def entries(lines):
    """The items of a `proxies:` block, each as its own lines (block or flow style)."""
    items, indent = [], None
    for line in lines[1:]:
        m = re.match(r"^(\s*)- ", line)
        if m and (indent is None or len(m.group(1)) == indent):
            indent = len(m.group(1))
            items.append([line])
        elif items and (not line.strip() or line.startswith(" " * ((indent or 0) + 1)) or line.lstrip().startswith("#")):
            items[-1].append(line)
    return items


def entry_name(item):
    first = "\n".join(item)
    m = re.search(r"(?:^|[{,\s])name\s*:\s*(\"(?:[^\"\\]|\\.)*\"|'[^']*'|[^,}\n#]+)", first)
    if not m:
        return None
    value = m.group(1).strip()
    if value.startswith('"'):
        return json.loads(value)
    return value.strip("'").strip()


def anchors(text):
    """Top-level blocks other than nodes and groups: anchors an entry may merge from."""
    keep = []
    for key, lines in blocks(text):
        if key in (None, "proxies", "proxy-groups", "proxy-providers", "rules", "rule-providers", "sub-rules",
                   "listeners", "tun", "dns", "external-controller", "external-ui", "port", "socks-port",
                   "mixed-port", "redir-port", "tproxy-port", "hosts", "sniffer", "tunnels", "ntp", "profile"):
            continue
        if any("&" in l for l in lines):
            keep.extend(lines)
    return keep


def run(cmd, timeout=120, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, **kw)


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost", timeout=10)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(10)
        self.sock.connect(self.path)


def mihomo_proxies(binary, home, config, sock, log):
    if sock.exists():
        sock.unlink()
    env = {**os.environ, "SAFE_PATHS": str(Path(config).resolve().parent)}
    with open(log, "w") as out:
        proc = subprocess.Popen([binary, "-d", str(home), "-f", str(config)], stdout=out, stderr=subprocess.STDOUT, env=env)
    try:
        deadline = time.time() + 60
        while time.time() < deadline:
            if proc.poll() is not None:
                raise RuntimeError("mihomo exited: " + (Path(log).read_text(errors="ignore").strip().splitlines() or ["?"])[-1][:200])
            if sock.exists():
                try:
                    conn = UnixHTTP(str(sock))
                    conn.request("GET", "/proxies")
                    body = json.loads(conn.getresponse().read())
                    conn.close()
                    return body["proxies"]
                except (OSError, ValueError, KeyError):
                    pass
            time.sleep(0.3)
        raise RuntimeError("mihomo did not answer within 60 s")
    finally:
        proc.terminate()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            proc.kill()


def config_text(prefix, items, sock=None):
    out = list(prefix) + ["proxies:"]
    for item in items:
        out.extend(item)
    out += ["mode: global", "allow-lan: false", "dns: {enable: false}", "geodata-mode: false", "geo-auto-update: false"]
    if sock:
        out.append(f"external-controller-unix: {json.dumps(str(sock))}")
    return "\n".join(out) + "\n"


def sluice_nodes(binary, path):
    result = run([binary, "import-nodes", str(path)])
    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip()[:300])
    data = json.loads(result.stdout)
    nodes = {}
    for line in data["nodes"]:
        name, _, value = line.partition(" = ")
        nodes[name.strip()] = value.split(",")[0].strip()
    chains = {}
    for line in data["chains"]:
        name, _, value = line.partition(" = ")
        chains[name.strip()] = value.strip()
    # A `kept` entry is an option left out of a node that is still used, not a skipped node.
    skipped = {s["name"]: s["key"] for s in data["skipped"] if not s.get("kept")}
    return nodes, chains, skipped


def compare_file(path, work, args):
    text = path.read_text(errors="replace")
    name = path.stem
    folder = work / name
    folder.mkdir(parents=True, exist_ok=True)
    home = folder / "home"
    home.mkdir(exist_ok=True)
    nodes, chains, skipped = sluice_nodes(args.sluice, path)
    proxies_block = next((lines for key, lines in blocks(text) if key == "proxies"), [])
    items = entries(proxies_block) if proxies_block else []
    # A flow-style list (`proxies: [{...}, ...]`) is not split by `entries`: refuse it rather
    # than compare zero entries and report no difference.
    if not items and any("[" in line.split("#", 1)[0] for line in proxies_block[:2]):
        raise ValueError("flow-style proxies list: the comparison reads block-style lists only")
    prefix = anchors(text)
    accepted, rejected = [], {}

    def check(name, chosen):
        candidate = folder / f"{name}.yaml"
        candidate.write_text(config_text(prefix, chosen))
        result = run([args.mihomo, "-t", "-d", str(home), "-f", str(candidate)], timeout=60,
                     env={**os.environ, "SAFE_PATHS": str(folder.resolve())})
        output = result.stdout + result.stderr
        if result.returncode == 0 and "test is successful" in output:
            return None
        lines = [l for l in output.splitlines() if "level=error" in l or "fatal" in l.lower()]
        return (lines[-1] if lines else output.strip()[-200:])[:240]

    labelled = [(entry_name(item) or f"#{index + 1}", item) for index, item in enumerate(items)]
    # Most files load as a whole; only then is each entry worth checking on its own.
    if labelled and check("all", items) is None:
        accepted = labelled
    else:
        for index, (label, item) in enumerate(labelled):
            error = check(f"entry-{index}", [item])
            if error is None:
                accepted.append((label, item))
            else:
                rejected[label] = error
    types = {}
    if accepted:
        # A Unix socket path must stay under 104 bytes.
        sockets = Path(tempfile.mkdtemp(prefix="nc-"))
        sock = sockets / "m.sock"
        loaded = folder / "accepted.yaml"
        loaded.write_text(config_text(prefix, [item for _, item in accepted], sock))
        try:
            proxies = mihomo_proxies(args.mihomo, home, loaded, sock, folder / "mihomo.log")
        finally:
            shutil.rmtree(sockets, ignore_errors=True)
        types = {k: str(v.get("type", "")).lower() for k, v in proxies.items() if k not in BUILT_IN and not v.get("all")}
    differences = []
    for label, item in accepted:
        body = "\n".join(l.split(" #")[0] for l in item if not l.lstrip().startswith("#"))
        has_dialer = re.search(r"(?:^|[{,\s])dialer-proxy\s*:", body) is not None
        if label in skipped:
            differences.append(f"skipped:{label}:{skipped[label]}")
        elif has_dialer and label not in chains:
            differences.append(f"chain:{label}")
        elif label in nodes:
            want = TYPES.get(types.get(label, ""), types.get(label, ""))
            # Sluice writes an HTTP proxy over TLS as `https`.
            if want and nodes[label] != want and (want, nodes[label]) != ("http", "https"):
                differences.append(f"type:{label}:{want}/{nodes[label]}")
        elif label not in chains:
            differences.append(f"missing:{label}")
    for label in rejected:
        if label in nodes:
            differences.append(f"lenient:{label}")
    entry = {
        "entries": len(items), "mihomo_accepts": len(accepted), "mihomo_rejects": rejected,
        "sluice_nodes": len(nodes), "sluice_chains": len(chains), "sluice_skipped": skipped,
        "differences": sorted(differences),
    }
    (folder / "result.json").write_text(json.dumps(entry, ensure_ascii=False, indent=1))
    return entry


def provider_proxies(binary, home, links, sock, log):
    """The nodes mihomo takes from a share-link list, read as a file proxy provider."""
    config = Path(links).parent / "provider.yaml"
    config.write_text("\n".join([
        "proxy-providers:",
        f"  links: {{type: file, path: {json.dumps(str(Path(links).resolve()))}}}",
        "mode: global", "allow-lan: false", "dns: {enable: false}", "geodata-mode: false", "geo-auto-update: false",
        f"external-controller-unix: {json.dumps(str(sock))}",
    ]) + "\n")
    if sock.exists():
        sock.unlink()
    env = {**os.environ, "SAFE_PATHS": str(Path(links).resolve().parent)}
    with open(log, "w") as out:
        proc = subprocess.Popen([binary, "-d", str(home), "-f", str(config)], stdout=out, stderr=subprocess.STDOUT, env=env)
    try:
        deadline = time.time() + 60
        while time.time() < deadline:
            if proc.poll() is not None:
                raise RuntimeError("mihomo exited: " + (Path(log).read_text(errors="ignore").strip().splitlines() or ["?"])[-1][:200])
            if sock.exists():
                try:
                    conn = UnixHTTP(str(sock))
                    conn.request("GET", "/providers/proxies/links")
                    body = json.loads(conn.getresponse().read())
                    conn.close()
                    return {p["name"]: str(p.get("type", "")).lower() for p in body["proxies"]}
                except (OSError, ValueError, KeyError):
                    pass
            time.sleep(0.3)
        raise RuntimeError("mihomo did not answer within 60 s")
    finally:
        proc.terminate()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            proc.kill()


def compare_links(path, work, args, name=None, text=None):
    name = name or path.stem
    folder = work / name
    folder.mkdir(parents=True, exist_ok=True)
    home = folder / "home"
    home.mkdir(exist_ok=True)
    links = folder / "links.txt"
    links.write_text(text if text is not None else path.read_text(errors="replace"))
    nodes, chains, skipped = sluice_nodes(args.sluice, links)
    sockets = Path(tempfile.mkdtemp(prefix="nc-"))
    try:
        types = provider_proxies(args.mihomo, home, links, sockets / "m.sock", folder / "mihomo.log")
    finally:
        shutil.rmtree(sockets, ignore_errors=True)
    differences = []
    for label, kind in types.items():
        if label in skipped:
            differences.append(f"skipped:{label}:{skipped[label]}")
        elif label in nodes:
            want = TYPES.get(kind, kind)
            if want and nodes[label] != want and (want, nodes[label]) != ("http", "https"):
                differences.append(f"type:{label}:{want}/{nodes[label]}")
        elif label not in chains:
            differences.append(f"missing:{label}")
    for label in nodes:
        if label not in types:
            differences.append(f"lenient:{label}")
    source = text if text is None or "://" in text else base64.b64decode(text).decode(errors="replace")
    entries_count = sum(1 for line in (source or links.read_text()).splitlines() if "://" in line)
    entry = {
        "entries": entries_count, "mihomo_accepts": len(types), "mihomo_rejects": {},
        "sluice_nodes": len(nodes), "sluice_chains": len(chains), "sluice_skipped": skipped,
        "differences": sorted(differences),
    }
    (folder / "result.json").write_text(json.dumps(entry, ensure_ascii=False, indent=1))
    return entry


def against(report, baseline):
    known = baseline.get("files", {})
    new, fixed, missing = {}, {}, []
    for name, entry in report.items():
        if name not in known:
            missing.append(name)
            new[name] = entry.get("differences", []) or ([entry["error"]] if "error" in entry else [])
            continue
        was = set(known[name].get("differences", []))
        now = set(entry.get("differences", []))
        if "error" in entry:
            now.add("error:" + entry["error"][:80])
        if now - was:
            new[name] = sorted(now - was)
        if was - now:
            fixed[name] = sorted(was - now)
    # A file the baseline knows but this run lacks (its download failed) must not drop out of
    # the comparison unnoticed.
    for name in known:
        if name not in report:
            new[name] = ["not in this run (download or read failed)"]
    return new, fixed, missing


def summary(report, new, fixed, missing):
    out = ["| file | entries | mihomo accepts | Sluice nodes | chains | skipped | differences |", "|---|---|---|---|---|---|---|"]
    for name, e in sorted(report.items()):
        if "error" in e:
            out.append(f"| {name} | – | – | – | – | – | error: {e['error'][:80]} |")
            continue
        out.append(f"| {name} | {e['entries']} | {e['mihomo_accepts']} | {e['sluice_nodes']} | {e['sluice_chains']} | {len(e['sluice_skipped'])} | {len(e['differences'])} |")
    if new:
        out += ["", "**New:**"] + [f"- {n}: {', '.join(d)}" for n, d in sorted(new.items())]
    if fixed:
        out += ["", "**Fixed:**"] + [f"- {n}: {', '.join(d)}" for n, d in sorted(fixed.items())]
    if missing:
        out += ["", "Not in the baseline: " + ", ".join(sorted(missing))]
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("corpus")
    parser.add_argument("work")
    parser.add_argument("--sluice", default="target/debug/sluice")
    parser.add_argument("--mihomo", default="mihomo")
    parser.add_argument("--only")
    parser.add_argument("--baseline")
    parser.add_argument("--write-baseline")
    args = parser.parse_args()
    args.sluice = str(Path(args.sluice).resolve())
    work = Path(args.work).resolve()
    work.mkdir(parents=True, exist_ok=True)
    corpus = sorted(Path(args.corpus).iterdir())
    files = [p for p in corpus if p.suffix in (".yaml", ".yml")] + [FIXTURE]
    files += [p for p in corpus if p.suffix == ".txt"] + [LINKS]
    jobs = [(path.stem, path, None) for path in files]
    # Panels serve the same list base64-encoded; both forms must give the same nodes.
    jobs.append((LINKS.stem + "-base64", LINKS, base64.b64encode(LINKS.read_bytes()).decode() + "\n"))
    report = {}
    for stem, path, text in jobs:
        if args.only and args.only not in stem:
            continue
        try:
            if path.suffix == ".txt":
                entry = compare_links(path, work, args, stem, text)
            else:
                entry = compare_file(path, work, args)
            print(f"{stem}: {entry['entries']} entries, mihomo {entry['mihomo_accepts']}, Sluice {entry['sluice_nodes']}+{entry['sluice_chains']} chains, "
                  f"{len(entry['differences'])} differences")
        except Exception as error:  # one broken file should not hide the others
            entry = {"error": str(error)[:300]}
            print(f"{stem}: error: {error}")
        report[stem] = entry
    (work / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=1))
    new, fixed, missing = ({}, {}, [])
    if args.baseline:
        new, fixed, missing = against(report, json.loads(Path(args.baseline).read_text()))
    else:
        new = {n: e.get("differences") or [e.get("error", "")] for n, e in report.items() if e.get("differences") or "error" in e}
    (work / "summary.md").write_text(summary(report, new, fixed, missing))
    if args.write_baseline:
        Path(args.write_baseline).write_text(json.dumps({
            "comment": "Accepted node differences against mihomo per file; written by node_compat.py --write-baseline.",
            "files": {n: {"differences": e.get("differences", [])} for n, e in sorted(report.items()) if "error" not in e},
        }, ensure_ascii=False, indent=1) + "\n")
    for name, diffs in sorted(new.items()):
        print(f"NEW {name}: {', '.join(diffs)}")
    for name, diffs in sorted(fixed.items()):
        print(f"FIXED {name}: {', '.join(diffs)}")
    return 1 if new else 0


if __name__ == "__main__":
    sys.exit(main())
