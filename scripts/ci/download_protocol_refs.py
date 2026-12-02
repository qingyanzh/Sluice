#!/usr/bin/env python3
"""Download pinned independent references for Linux/amd64 or macOS/arm64.

Only private task files are written. Unsupported vendor assets are recorded as
missing, not downloaded for the wrong OS. Each artifact records the verification
actually available: upstream digest, or official HTTPS with local digest only.
"""
import argparse
import concurrent.futures
import gzip
import hashlib
import io
import json
from pathlib import Path, PurePosixPath
import platform
import tarfile
import urllib.parse
import urllib.request
import zipfile

LINUX_ITEMS = [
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

DARWIN_ASSETS = {
    "SagerNet/sing-box": "sing-box-1.14.4-darwin-arm64.tar.gz",
    "MetaCubeX/mihomo": "mihomo-darwin-arm64-v1.19.34.gz",
    "anytls/anytls-go": "anytls_0.0.13_darwin_arm64.zip",
    "XTLS/Xray-core": "Xray-macos-arm64-v8a.zip",
    "apernet/hysteria": "hysteria-darwin-arm64",
    "shadowsocks/shadowsocks-rust": "shadowsocks-v1.25.0.aarch64-apple-darwin.tar.xz",
    "v2fly/v2ray-core": "v2ray-macos-arm64-v8a.zip",
    "shadowsocks/v2ray-plugin": "v2ray-plugin-darwin-arm64-v1.5.0.tar.gz",
    "TrustTunnel/TrustTunnel": "trusttunnel-v1.1.0-macos-universal.tar.gz",
}


def target(system, machine):
    if system == "Linux" and machine in ("x86_64", "amd64"):
        return "linux-amd64"
    if system == "Darwin" and machine in ("arm64", "aarch64"):
        return "darwin-arm64"
    raise ValueError("reference assets support Linux/amd64 and macOS/arm64 only")


def items_for(destination):
    if destination == "linux-amd64":
        return LINUX_ITEMS
    if destination == "darwin-arm64":
        return [(repo, tag, DARWIN_ASSETS[repo], binaries) for repo, tag, _, binaries in LINUX_ITEMS]
    raise ValueError("unsupported reference target")


def get(url):
    for attempt in range(3):
        try:
            request = urllib.request.Request(url, headers={"User-Agent": "Sluice-protocol-verification"})
            with urllib.request.urlopen(request, timeout=60) as response:
                return response.read()
        except Exception:
            if attempt == 2:
                raise


def unpack(asset_name, data, binary):
    files = {}
    def add(name, content):
        name = PurePosixPath(name).name
        if name in files:
            raise ValueError("ambiguous archive member: " + name)
        files[name] = content
    if asset_name.endswith(".zip"):
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            for member in archive.infolist():
                if not member.is_dir():
                    add(member.filename, archive.read(member))
    elif ".tar." in asset_name:
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:*") as archive:
            for member in archive.getmembers():
                if member.isfile():
                    add(member.name, archive.extractfile(member).read())
    elif asset_name.endswith(".gz"):
        add(binary, gzip.decompress(data))
    else:
        add(binary, data)
    return files


def install(item, tools, fetch=get):
    repo, tag, asset_name, binaries = item
    release_url = "https://api.github.com/repos/" + repo + "/releases/tags/" + urllib.parse.quote(tag, safe="")
    release = json.loads(fetch(release_url))
    asset = next(a for a in release["assets"] if a["name"] == asset_name)
    data = fetch(asset["browser_download_url"])
    digest = hashlib.sha256(data).hexdigest()
    expected = asset.get("digest")
    if expected and expected != "sha256:" + digest:
        raise ValueError(repo + ": asset checksum mismatch")
    files = unpack(asset_name, data, binaries[0])
    selected = {}
    for binary in binaries:
        names = [name for name in files if name == binary]
        if not names:
            names = [name for name in files if name.startswith(binary) and not name.endswith((".service", ".txt", ".json"))]
        if len(names) != 1:
            raise ValueError(repo + ": missing or ambiguous executable " + binary)
        selected[binary] = files[names[0]]
    # Validate the complete artifact before publishing any executable.
    for binary, content in selected.items():
        path = tools / binary
        path.write_bytes(content)
        path.chmod(0o700)
    return dict(repository=repo, tag=tag, asset=asset_name, url=asset["browser_download_url"],
                sha256=digest, verification="upstream_digest" if expected else "official_https_local_digest_only", binaries=list(selected))


def snell(version, destination, tools):
    if destination != "linux-amd64":
        return dict(vendor="Surge", version=version, status="MISSING_PLATFORM_ASSET", target=destination)
    name = "snell-server-v" + version + "-linux-amd64.zip"
    url = "https://dl.nssurge.com/snell/" + name
    data = get(url)
    files = unpack(name, data, "snell-server")
    path = tools / ("snell-server-" + version)
    path.write_bytes(files["snell-server"])
    path.chmod(0o700)
    return dict(vendor="Surge", version=version, asset=name, url=url, sha256=hashlib.sha256(data).hexdigest(),
                verification="official_https_local_digest_only")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--only", help="comma-separated repository names; default all")
    args = parser.parse_args()
    destination = target(platform.system(), platform.machine())
    root = args.output.resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    root.chmod(0o700)
    tools = root / "tools"
    tools.mkdir(mode=0o700, exist_ok=True)
    items = items_for(destination)
    if args.only:
        wanted = set(args.only.split(","))
        if wanted - {item[0] for item in items}:
            parser.error("unknown reference repository")
        items = [item for item in items if item[0] in wanted]
    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        futures = {pool.submit(install, item, tools): item for item in items}
        for future in concurrent.futures.as_completed(futures):
            try:
                result = future.result()
            except Exception as error:
                result = dict(repository=futures[future][0], error=str(error))
            print(json.dumps(result), flush=True)
            results.append(result)
    if not args.only:
        for version in ("4.1.1", "5.0.1"):
            try:
                result = snell(version, destination, tools)
            except Exception as error:
                result = dict(vendor="Surge", version=version, error=str(error))
            results.append(result)
            print(json.dumps(result), flush=True)
    (root / "reference-versions.json").write_text(json.dumps(dict(target=destination, artifacts=results), indent=2))
    return 1 if any("error" in row for row in results) else 0


if __name__ == "__main__":
    raise SystemExit(main())
