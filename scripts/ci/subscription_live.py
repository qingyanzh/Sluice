#!/usr/bin/env python3
"""Opt-in live subscription verification. URLs are read from a private JSON file.

No credentials, subscription URLs or node names are printed in the result. All
listeners, caches, tokens and logs live under --output; no system networking is
changed. Each source is freshly downloaded and each imported node is selected
explicitly, preventing a working fallback node from hiding a broken node.
"""
import argparse
import concurrent.futures
import http.client
import ipaddress
import json
import os
from pathlib import Path
import re
import signal
import socket
import ssl
import struct
import subprocess
import time
import urllib.parse
import urllib.request

from protocol_interop import port, socks_connect


def safe(text):
    text = re.sub(
        r"[a-zA-Z][a-zA-Z0-9+.-]*://[^\s\"<>]+", "<address redacted>", str(text)
    )
    return re.sub(
        r"(?i)(password|token|authorization|uuid)\s*[=:]\s*[^\s,;]+",
        r"\1=<redacted>",
        text,
    )


def command(core, args, env):
    result = subprocess.run(
        [str(core)] + args, capture_output=True, text=True, env=env, timeout=60
    )
    if result.returncode:
        raise RuntimeError(safe(result.stderr)[-2000:])
    return result.stdout


def request(proxy, url):
    parsed = urllib.parse.urlsplit(url)
    destination = (
        parsed.hostname,
        parsed.port or (443 if parsed.scheme == "https" else 80),
    )
    wire, _ = socks_connect(proxy, destination)
    wire.settimeout(25)
    connection = http.client.HTTPConnection(*destination, timeout=25)
    connection.sock = (
        ssl.create_default_context().wrap_socket(wire, server_hostname=destination[0])
        if parsed.scheme == "https"
        else wire
    )
    try:
        path = parsed.path or "/"
        if parsed.query:
            path += "?" + parsed.query
        connection.request(
            "GET",
            path,
            headers={
                "User-Agent": "Sluice-protocol-verification",
                "Connection": "close",
            },
        )
        response = connection.getresponse()
        data = response.read(2 * 1024 * 1024)
        return response.status, data
    finally:
        connection.close()


def udp_dns(proxy, dns_server="1.1.1.1", timeout=10, rounds=2):
    control, relay = socks_connect(proxy, ("0.0.0.0", 0), command=3)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(timeout)
    transaction = os.urandom(2)
    query = (
        transaction
        + b"\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01"
    )
    header = b"\x00\x00\x00\x01" + socket.inet_aton(dns_server) + struct.pack("!H", 53)
    try:
        for _ in range(rounds):
            sock.sendto(header + query, relay)
            response, _ = sock.recvfrom(65535)
            if (
                response[:10] != header
                or response[10:12] != transaction
                or not response[12] & 0x80
            ):
                raise ValueError("invalid UDP DNS reply or reply source")
            if struct.unpack("!H", response[16:18])[0] == 0:
                raise ValueError("UDP DNS reply contained no answer")
    finally:
        sock.close()
        control.close()


def verify_source(core, source, index, root, rounds):
    directory = root / ("source-" + str(index))
    directory.mkdir(mode=0o700)
    env = os.environ.copy()
    for name in [
        "http_proxy",
        "https_proxy",
        "all_proxy",
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "SLUICE_DOWNLOAD_PROXY",
    ]:
        env.pop(name, None)
    env.update(
        SLUICE_CACHE_DIR=str(directory / "cache"),
        SLUICE_API_TOKEN_DIR=str(directory / "tokens"),
        SLUICE_LOG_DIR=str(directory / "logs"),
    )
    socks, api = port(), port()
    # The subscription as a profile uses it: its nodes behind one selectable group.
    quoted = source.replace('"', "%22")
    config = directory / "imported.conf"
    config.write_text(
        f"[General]\nsocks5-listen = 127.0.0.1:{socks}\napi-listen = 127.0.0.1:{api}\nenhanced-mode = false\nipv6 = false\n"
        f'[Subscription]\nVerifiedSource = policy-path="{quoted}", update-interval=86400\n'
        "[Proxy Group]\nDefault = select, use=VerifiedSource\n[Rule]\nFINAL,Default\n"
    )
    config.chmod(0o600)
    command(core, ["check", str(config)], env)
    catalog = json.loads(command(core, ["catalog", str(config)], env))
    if catalog.get("warnings"):
        raise RuntimeError("subscription catalog contains warnings")
    nodes = catalog["nodes"]
    if not nodes:
        raise ValueError("subscription imported no nodes")
    log = (directory / "run.log").open("wb")
    process = subprocess.Popen(
        [str(core), "run", str(config)],
        env=env,
        stdout=log,
        stderr=log,
        start_new_session=True,
    )
    http = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    rows = []
    try:
        for _ in range(150):
            if process.poll() is not None:
                raise RuntimeError("core exited during startup")
            try:
                with http.open(f"http://127.0.0.1:{api}/v1/policies", timeout=0.5):
                    break
            except OSError:
                time.sleep(0.1)
        else:
            raise TimeoutError("control API did not become ready")
        for number, node in enumerate(nodes, 1):
            row = {
                "source": index,
                "node": number,
                "protocol": node["kind"],
                "result": "FAIL",
            }
            started = time.monotonic()
            try:
                token = (directory / "tokens" / f"api-token-{api}").read_text().strip()
                endpoint = (
                    f"http://127.0.0.1:{api}/v1/policies/"
                    + urllib.parse.quote("Default", safe="")  # the group the config above defines
                    + "?select="
                    + urllib.parse.quote(node["id"], safe="")
                )
                with http.open(
                    urllib.request.Request(
                        endpoint,
                        method="POST",
                        headers={"Authorization": "Bearer " + token},
                    ),
                    timeout=5,
                ):
                    pass
                probe = json.loads(
                    command(
                        core,
                        ["probe", str(config), node["id"], "https://example.com/"],
                        env,
                    )
                )
                if not probe["ok"]:
                    raise RuntimeError(safe(probe["error"]))
                row["probe_ms"] = probe["latency_ms"]
                for _ in range(rounds):
                    status, body = request(socks, "https://example.com/")
                    if status != 200 or b"Example Domain" not in body:
                        raise ValueError("HTTPS response content mismatch")
                status, body = request(
                    socks, "https://speed.cloudflare.com/__down?bytes=1048576"
                )
                if status != 200 or len(body) != 1048576:
                    raise ValueError("1 MiB download did not complete")
                with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
                    replies = list(
                        pool.map(
                            lambda _: request(socks, "https://example.com/"), range(4)
                        )
                    )
                if any(
                    status != 200 or b"Example Domain" not in body
                    for status, body in replies
                ):
                    raise ValueError("concurrent HTTPS request failed")
                row.update(
                    tcp="PASS",
                    https_rounds=rounds,
                    download_bytes=1048576,
                    concurrent=4,
                )
                if node.get("udp", True):
                    row["udp_dns"] = "FAIL"
                    udp_dns(socks)
                row.update(
                    result="PASS",
                    https_rounds=rounds,
                    download_bytes=1048576,
                    concurrent=4,
                    udp_dns="PASS" if node.get("udp", True) else "DISABLED_BY_SOURCE",
                )
            except Exception as error:
                row["error"] = (
                    safe(error)
                    .replace(node["id"], "<node>")
                    .replace(node["name"], "<node>")
                )
            row["seconds"] = round(time.monotonic() - started, 2)
            rows.append(row)
            print(json.dumps(row), flush=True)
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=3)
        log.close()
    return rows


def verify_reference(binary, directory, index):
    """Use the unconverted outbound to distinguish provider limits from regressions."""
    documents = []
    for path in (directory / "cache").glob("*.txt"):
        try:
            document = json.loads(path.read_text())
            if "outbounds" in document:
                documents.append(document)
        except (ValueError, OSError):
            pass
    if not documents:
        return []
    rows = []
    nodes = [node for node in documents[0]["outbounds"] if "server" in node]
    for number, original in enumerate(nodes, 1):
        proxy = port()
        node = dict(original, tag="VerifiedNode")
        custom_padding = node.pop("padding_scheme", None) is not None
        config = directory / ("reference-" + str(number) + ".json")
        config.write_text(
            json.dumps(
                {
                    "log": {"level": "error"},
                    "inbounds": [
                        {"type": "socks", "listen": "127.0.0.1", "listen_port": proxy}
                    ],
                    "outbounds": [node],
                    "route": {"final": "VerifiedNode"},
                }
            )
        )
        config.chmod(0o600)
        with (directory / ("reference-" + str(number) + ".log")).open("wb") as log:
            process = subprocess.Popen(
                [str(binary), "run", "-c", str(config)],
                stdout=log,
                stderr=log,
                start_new_session=True,
            )
            row = {
                "source": index,
                "node": number,
                "reference": "sing-box",
                "tcp": "NOT_RUN",
                "udp_dns": "NOT_RUN",
                "custom_padding_omitted": custom_padding,
            }
            try:
                for _ in range(100):
                    if process.poll() is not None:
                        raise RuntimeError("reference exited during startup")
                    try:
                        with socket.create_connection(
                            ("127.0.0.1", proxy), timeout=0.3
                        ):
                            break
                    except OSError:
                        time.sleep(0.1)
                status, body = request(proxy, "https://example.com/")
                if status != 200 or b"Example Domain" not in body:
                    raise ValueError("reference HTTPS mismatch")
                row["tcp"] = "PASS"
                row["udp_dns"] = "FAIL"
                udp_dns(proxy)
                row["udp_dns"] = "PASS"
            except Exception as error:
                row["error"] = safe(error)
            finally:
                if process.poll() is None:
                    os.killpg(process.pid, signal.SIGTERM)
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        os.killpg(process.pid, signal.SIGKILL)
                        process.wait()
            rows.append(row)
            print(json.dumps(row), flush=True)
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--reference",
        type=Path,
        help="Compare unconverted JSON outbounds with sing-box",
    )
    parser.add_argument("--core", type=Path, required=True)
    parser.add_argument(
        "--sources",
        type=Path,
        required=True,
        help="Private JSON array of subscription URLs",
    )
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--rounds", type=int, default=5)
    args = parser.parse_args()
    args.output = args.output.resolve()
    args.output.mkdir(mode=0o700, parents=True, exist_ok=True)
    results = []
    for index, source in enumerate(json.loads(args.sources.read_text()), 1):
        try:
            results.extend(
                verify_source(
                    args.core.resolve(), source, index, args.output, args.rounds
                )
            )
        except Exception as error:
            row = {"source": index, "result": "FAIL", "error": safe(error)}
            results.append(row)
            print(json.dumps(row), flush=True)
    (args.output / "results.json").write_text(json.dumps(results, indent=2))
    if args.reference:
        references = []
        for index in range(1, len(json.loads(args.sources.read_text())) + 1):
            references.extend(
                verify_reference(
                    args.reference, args.output / ("source-" + str(index)), index
                )
            )
        (args.output / "reference-results.json").write_text(
            json.dumps(references, indent=2)
        )
    return 0 if results and all(row["result"] == "PASS" for row in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
