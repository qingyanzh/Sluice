#!/usr/bin/env python3
"""Download pinned independent Linux/amd64 protocol references into a test directory."""
import argparse
import platform
import sys
import urllib.parse
import concurrent.futures
import gzip
import hashlib
import io
import json
import pathlib
import tarfile
import urllib.request
import zipfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--output", type=pathlib.Path, required=True)
args = parser.parse_args()
if sys.platform != "linux" or platform.machine() not in ("x86_64", "amd64"):
    parser.error("reference assets require Linux/amd64")
root = args.output.resolve()
root.mkdir(mode=0o700, parents=True, exist_ok=True)
tools = root / "tools"
tools.mkdir(exist_ok=True)
items = [
    (
        "SagerNet/sing-box",
        "v1.14.4",
        "sing-box-1.14.4-linux-amd64.tar.gz",
        ["sing-box"],
    ),
    ("MetaCubeX/mihomo", "v1.19.34", "mihomo-linux-amd64-v1-v1.19.34.gz", ["mihomo"]),
    ("anytls/anytls-go", "v0.0.13", "anytls_0.0.13_linux_amd64.zip", ["anytls-server"]),
    ("XTLS/Xray-core", "v26.11.9", "Xray-linux-64.zip", ["xray"]),
    ("apernet/hysteria", "app/v2.14.0", "hysteria-linux-amd64", ["hysteria"]),
    (
        "shadowsocks/shadowsocks-rust",
        "v1.25.0",
        "shadowsocks-v1.25.0.x86_64-unknown-linux-gnu.tar.xz",
        ["ssserver"],
    ),
    ("v2fly/v2ray-core", "v5.53.0", "v2ray-linux-64.zip", ["v2ray"]),
    (
        "shadowsocks/v2ray-plugin",
        "v1.5.0",
        "v2ray-plugin-linux-amd64-v1.5.0.tar.gz",
        ["v2ray-plugin"],
    ),
    (
        "TrustTunnel/TrustTunnel",
        "v1.1.0",
        "trusttunnel-v1.1.0-linux-x86_64.tar.gz",
        ["trusttunnel_endpoint"],
    ),
]


def get(url):
    with urllib.request.urlopen(
        urllib.request.Request(
            url, headers={"User-Agent": "Sluice-protocol-verification"}
        ),
        timeout=60,
    ) as response:
        return response.read()


def install(item):
    repo, tag, asset_name, binaries = item
    release = json.loads(
        get(
            "https://api.github.com/repos/"
            + repo
            + "/releases/tags/"
            + urllib.parse.quote(tag, safe="")
        )
    )
    asset = next(a for a in release["assets"] if a["name"] == asset_name)
    data = get(asset["browser_download_url"])
    digest = hashlib.sha256(data).hexdigest()
    if asset.get("digest") and asset["digest"] != "sha256:" + digest:
        raise RuntimeError(repo + ": asset checksum mismatch")
    files = {}
    if asset_name.endswith(".zip"):
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            files = {
                pathlib.PurePosixPath(n).name: archive.read(n)
                for n in archive.namelist()
                if not n.endswith("/")
            }
    elif ".tar." in asset_name:
        with tarfile.open(fileobj=io.BytesIO(data)) as archive:
            files = {
                pathlib.PurePosixPath(m.name).name: archive.extractfile(m).read()
                for m in archive.getmembers()
                if m.isfile()
            }
    elif asset_name.endswith(".gz"):
        files[binaries[0]] = gzip.decompress(data)
    else:
        files[binaries[0]] = data
    installed = []
    for binary in binaries:
        match = (
            binary
            if binary in files
            else next(
                (
                    name
                    for name in files
                    if name.startswith(binary)
                    and not name.endswith((".service", ".txt", ".json"))
                ),
                None,
            )
        )
        if match is None:
            raise RuntimeError(
                repo + ": missing " + binary + "; archive has " + ", ".join(files)
            )
        path = tools / binary
        path.write_bytes(files[match])
        path.chmod(0o755)
        installed.append(binary)
    return {
        "repository": repo,
        "tag": tag,
        "asset": asset_name,
        "sha256": digest,
        "binaries": installed,
    }


results = []
with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
    futures = {pool.submit(install, item): item for item in items}
    for future in concurrent.futures.as_completed(futures):
        try:
            result = future.result()
        except Exception as error:
            result = {"repository": futures[future][0], "error": str(error)}
        print(json.dumps(result), flush=True)
        results.append(result)
for version in ["4.1.1", "5.0.1"]:
    try:
        url = (
            "https://dl.nssurge.com/snell/snell-server-v" + version + "-linux-amd64.zip"
        )
        data = get(url)
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            name = next(
                n
                for n in archive.namelist()
                if pathlib.PurePosixPath(n).name == "snell-server"
            )
            path = tools / ("snell-server-" + version)
            path.write_bytes(archive.read(name))
            path.chmod(0o755)
        result = {
            "vendor": "Surge",
            "version": version,
            "sha256": hashlib.sha256(data).hexdigest(),
        }
    except Exception as error:
        result = {"vendor": "Surge", "version": version, "error": str(error)}
    results.append(result)
    print(json.dumps(result), flush=True)
(root / "reference-versions.json").write_text(json.dumps(results, indent=2))

if any("error" in result for result in results):
    raise SystemExit(1)
