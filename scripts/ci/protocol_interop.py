#!/usr/bin/env python3
"""Independent-server protocol checks, with loopback-only listeners and origins.

No TUN, firewall, system proxy, system DNS, package install, or production service
changes. Reference executables must already exist in --tools. Results distinguish
missing references from failures; neither counts as a verified protocol.
"""
import argparse
import base64
import concurrent.futures
import errno
import hashlib
import http.client
import http.server
import ipaddress
import json
import os
import pwd
import random
import re
from pathlib import Path
import signal
import selectors
import socket
import ssl
import sys
import struct
import subprocess
import threading
import time
import urllib.parse
import urllib.request

UUID = "b831381d-6324-4d53-ad4f-8cda48b30811"
PAYLOAD = bytes(range(256)) * 4096
NEGATIVE_CONTROLS = {
    "trojan-wrong-password": "trojan-tls",
    "trojan-untrusted-certificate": "trojan-tls",
    "vless-reality-wrong-shortid": "vless-reality",
    "ss-shadowtls-wrong-password": "ss-shadowtls-v3",
    "anytls-wrong-password": "anytls-singbox",
    "mieru-mihomo-wrong-password": "mieru-mihomo",
    "ssh-wrong-host-key": "ssh-openssh",
    "masque-mtls-missing-identity": "masque-h3-mtls",
    "hysteria1-auth-wrong": "hysteria1",
    "hysteria1-singbox-auth-wrong": "hysteria1-singbox",
    "hysteria1-obfs-auth-wrong": "hysteria1-obfs",
    "juicity-wrong-password": "juicity",
    "ss-singmux-wrong-password-singbox": "ss-singmux-padding-singbox",
    "vmess-singmux-wrong-uuid-singbox": "vmess-singmux-h2mux-singbox",
}


# macOS gives an IPv6 wildcard UDP socket bound to port 0 (the outbound socket of the Go
# reference servers: xray, mihomo, sing-box) an ephemeral port that an IPv4 UDP socket already
# holds, on 127.0.0.1 or 0.0.0.0; datagrams to 127.0.0.1:<port> then reach the IPv4 socket and
# the reference never sees its reply. Every UDP socket this fixture owns therefore takes a port
# below the ephemeral ranges (macOS 49152+, Linux 32768+ by default). TCP is not affected.
FIXTURE_PORTS = range(20000, 32768)
_listener_ports = set()
_listener_ports_lock = threading.Lock()


def bind_fixture(sock, host="127.0.0.1"):
    """Bind `sock` to a free non-ephemeral port and return that port."""
    for _ in range(256):
        candidate = random.choice(FIXTURE_PORTS)
        with _listener_ports_lock:
            if candidate in _listener_ports:
                continue
        try:
            sock.bind((host, candidate))
        except OSError as error:
            if error.errno == errno.EADDRINUSE:
                continue
            raise
        return candidate
    raise OSError(errno.EADDRINUSE, "no free fixture port below the ephemeral range")


def port(udp=False):
    """A port for a reference listener. References often open TCP and UDP on the same number,
    so both must be free; a number is never handed out twice in one run."""
    for _ in range(256):
        with socket.socket(type=socket.SOCK_DGRAM) as datagram, socket.socket() as stream:
            candidate = bind_fixture(datagram)
            try:
                stream.bind(("127.0.0.1", candidate))
            except OSError as error:
                if error.errno == errno.EADDRINUSE:
                    continue
                raise
        with _listener_ports_lock:
            if candidate in _listener_ports:
                continue
            _listener_ports.add(candidate)
        return candidate
    raise OSError(errno.EADDRINUSE, "no free fixture listener port")


def udp_port_holders(number, run=subprocess.run):
    """Every socket whose local side is UDP <number>, read with lsof; [] when none."""
    try:
        output = run(["lsof", "-nP", f"-iUDP:{number}"], capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.SubprocessError) as error:
        return [dict(error=f"{type(error).__name__}: {error}")]
    holders = []
    for line in output.splitlines()[1:]:
        fields = line.split()
        if len(fields) < 9:
            continue
        name = fields[-1]
        if name.split("->")[0].rsplit(":", 1)[-1] == str(number):
            holders.append(dict(command=fields[0], pid=fields[1], family=fields[4], name=name))
    return holders


def read_exact(sock, size):
    data = b""
    while len(data) < size:
        part = sock.recv(size - len(data))
        if not part:
            raise EOFError("proxy closed before completing the response")
        data += part
    return data


def read_address(sock):
    kind = read_exact(sock, 1)[0]
    if kind == 1:
        host = socket.inet_ntop(socket.AF_INET, read_exact(sock, 4))
    elif kind == 4:
        host = socket.inet_ntop(socket.AF_INET6, read_exact(sock, 16))
    elif kind == 3:
        host = read_exact(sock, read_exact(sock, 1)[0]).decode()
    else:
        raise ValueError("invalid SOCKS address type")
    return host, struct.unpack("!H", read_exact(sock, 2))[0]


def socks_connect(proxy, destination, command=1):
    sock = socket.create_connection(("127.0.0.1", proxy), timeout=8)
    sock.sendall(b"\x05\x01\x00")
    if read_exact(sock, 2) != b"\x05\x00":
        sock.close()
        raise ValueError("SOCKS greeting rejected")
    host, target_port = destination
    try:
        ip = ipaddress.ip_address(host)
        address = bytes([1 if ip.version == 4 else 4]) + ip.packed
    except ValueError:
        encoded = host.encode("idna")
        if len(encoded) > 255:
            raise ValueError("SOCKS host too long")
        address = bytes([3, len(encoded)]) + encoded
    sock.sendall(bytes([5, command, 0]) + address + struct.pack("!H", target_port))
    reply = read_exact(sock, 3)
    if reply != b"\x05\x00\x00":
        sock.close()
        raise ValueError("SOCKS command rejected: " + reply.hex())
    relay = read_address(sock)
    return sock, relay


class Origin(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    barrier = threading.Barrier(4)

    def log_message(self, *args):
        pass

    def respond(self, body):
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def do_GET(self):
        if self.path == "/parallel":
            try:
                self.barrier.wait(timeout=10)
            except threading.BrokenBarrierError:
                self.send_error(503)
                return
        self.respond(PAYLOAD if self.path == "/data" else b"protocol interop ok")

    def do_POST(self):
        data = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.respond(hashlib.sha256(data).hexdigest().encode())


class TLSOrigin(http.server.ThreadingHTTPServer):
    """A stalled TLS peer must not block accepting every subsequent test case."""

    def __init__(self, address, handler, context, evidence=None, trace_context=None):
        self.context = context
        self.evidence = evidence
        self.trace_context = trace_context
        super().__init__(address, handler)

    def process_request_thread(self, request, client_address):
        secure = None
        facts = dict(peer=client_address, started=time.monotonic(), context_source="handler-start",
                     **(self.trace_context() if self.trace_context else {}))

        def record(event, **extra):
            if self.evidence:
                self.evidence(dict(facts, event=event, monotonic=time.monotonic(), **extra))

        try:
            record("accepted")
            request.settimeout(8)
            secure = self.context.wrap_socket(request, server_side=True)
            record("tls_ready")
        except OSError as error:
            try:
                record("tls_failed", error=f"{type(error).__name__}: {error}")
            finally:
                (secure if secure is not None else request).close()
            return
        super().process_request_thread(secure, client_address)


class UDPFixtureError(RuntimeError):
    """An origin failure is not evidence that the protocol lost a packet."""


class UDPPortForward:
    """User-space port range redirect; never changes host NAT/firewall state."""

    def __init__(self, destination):
        self.selector = selectors.DefaultSelector()
        self.stop = threading.Event()
        self.sockets = []
        self.paths = {}
        self.dest = destination
        self.front = []
        for _ in range(3):
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            self.front.append(bind_fixture(sock))
            sock.setblocking(False)
            self.sockets.append(sock)
            self.selector.register(sock, selectors.EVENT_READ, None)
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def run(self):
        while not self.stop.is_set():
            for key, _ in self.selector.select(0.1):
                try:
                    data, peer = key.fileobj.recvfrom(65535)
                    if key.data is None:
                        if peer not in self.paths:
                            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                            bind_fixture(sock)
                            sock.connect(self.dest)
                            sock.setblocking(False)
                            self.sockets.append(sock)
                            self.selector.register(sock, selectors.EVENT_READ, peer)
                            self.paths[peer] = [sock, key.fileobj]
                        path = self.paths[peer]
                        path[1] = key.fileobj
                        path[0].send(data)
                    else:
                        self.paths[key.data][1].sendto(data, key.data)
                except OSError:
                    pass

    def close(self):
        self.stop.set()
        self.thread.join(timeout=2)
        for sock in self.sockets:
            sock.close()
        self.selector.close()


def ssr_launcher(source, libcrypto=None, libsodium=None):
    launcher = "import collections,collections.abc,runpy,sys\ncollections.MutableMapping=collections.abc.MutableMapping\n"
    libraries = {}
    if libcrypto is not None:
        # macOS's system libcrypto is an aborting compatibility stub. Select only
        # the explicitly supplied library; leave upstream protocol code intact.
        libraries.update(crypto=str(libcrypto), libcrypto=str(libcrypto))
    if libsodium is not None:
        libraries.update(sodium=str(libsodium), libsodium=str(libsodium))
    if libraries:
        launcher += ("import ctypes.util\n_find_library=ctypes.util.find_library\n"
                     "_libraries=" + repr(libraries) + "\n"
                     "ctypes.util.find_library=lambda name: _libraries[name] if name in _libraries else _find_library(name)\n")
    return launcher + "sys.path.insert(0," + repr(str(source)) + ")\nrunpy.run_path(" + repr(str(source / "shadowsocks/server.py")) + ",run_name='__main__')\n"


class Suite:
    def __init__(self, args):
        self.args = args
        self.root = args.output.resolve()
        if self.root.exists() and any(self.root.iterdir()):
            raise ValueError("protocol output directory must be empty; preserve previous evidence")
        self.root.mkdir(parents=True, exist_ok=True)
        self.root.chmod(0o700)
        self.processes = []
        self.nodes = []
        self.missing = []
        self.logs = []
        self.results = []
        self.forwarders = []
        self.reference_processes = {}
        self.cert = self.root / "cert.pem"
        self.key = self.root / "key.pem"
        self.ca = self.root / "ca.pem"
        ca_key = self.root / "ca-key.pem"
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-keyout",
                str(ca_key),
                "-out",
                str(self.ca),
                "-days",
                "1",
                "-subj",
                "/CN=Protocol Test CA",
                "-addext",
                "basicConstraints=critical,CA:TRUE",
                "-addext",
                "keyUsage=critical,keyCertSign,cRLSign",
                "-addext",
                "subjectKeyIdentifier=hash",
            ],
            check=True,
            capture_output=True,
        )
        csr = self.root / "server.csr"
        subprocess.run(
            [
                "openssl",
                "req",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-keyout",
                str(self.key),
                "-out",
                str(csr),
                "-subj",
                "/CN=test.local",
            ],
            check=True,
            capture_output=True,
        )
        extension = self.file(
            "server.ext",
            "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid,issuer\nsubjectAltName=DNS:test.local,IP:127.0.0.1\n",
        )
        subprocess.run(
            [
                "openssl",
                "x509",
                "-req",
                "-in",
                str(csr),
                "-CA",
                str(self.ca),
                "-CAkey",
                str(ca_key),
                "-CAcreateserial",
                "-out",
                str(self.cert),
                "-days",
                "1",
                "-extfile",
                str(extension),
            ],
            check=True,
            capture_output=True,
        )
        self.origins = []
        self.tls_evidence_lock = threading.Lock()
        for secure in (False, True):
            if secure:
                context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                context.minimum_version = ssl.TLSVersion.TLSv1_3
                context.set_alpn_protocols(["h2", "http/1.1"])
                context.load_cert_chain(self.cert, self.key)
                origin = TLSOrigin(("127.0.0.1", 0), Origin, context,
                                   evidence=self.record_tls_evidence, trace_context=self.tls_trace_context)
            else:
                origin = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Origin)
            threading.Thread(target=origin.serve_forever, daemon=True).start()
            self.origins.append(origin)
        self.socks_port, self.api_port = port(), port()
        self.env = os.environ.copy()
        for key in [
            "http_proxy",
            "https_proxy",
            "all_proxy",
            "HTTP_PROXY",
            "HTTPS_PROXY",
            "ALL_PROXY",
            "SLUICE_DOWNLOAD_PROXY",
        ]:
            self.env.pop(key, None)
        self.env.update(
            SLUICE_LOG_DIR=str(self.root / "core-logs"),
            SLUICE_API_TOKEN_DIR=str(self.root / "tokens"),
            SLUICE_CACHE_DIR=str(self.root / "cache"),
        )
        self.http = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def file(self, name, content):
        path = self.root / name
        path.write_text(content if isinstance(content, str) else json.dumps(content))
        path.chmod(0o600)
        return path

    def binary(self, name):
        path = self.args.tools.resolve() / name
        if path.is_file():
            return str(path)
        self.missing.append(name)
        return None

    def spawn(self, name, command, extra_env=None):
        path = self.root / (name + ".log")
        log = path.open("wb")
        env = dict(self.env, **(extra_env or {}))
        process = subprocess.Popen(
            command,
            cwd=self.root,
            stdout=log,
            stderr=log,
            env=env,
            start_new_session=True,
        )
        self.processes.append(process)
        self.reference_processes[name] = process
        self.logs.append(log)
        return process

    def node(
        self,
        name,
        definition,
        udp=True,
        negative=False,
        origin=None,
        udp_origin=None,
        udp_sizes=(32, 1024, 4096),
        process=None,
        udp_parallel=1,
    ):
        self.nodes.append(
            dict(
                name=name,
                definition=definition,
                udp=udp,
                negative=negative,
                origin=origin,
                udp_origin=udp_origin,
                udp_sizes=udp_sizes,
                process=process,
                udp_parallel=udp_parallel,
            )
        )

    def setup_xray(self):
        binary = self.binary("xray")
        if not binary:
            return
        key_output = subprocess.check_output([binary, "x25519"], text=True)
        private = next(
            line.split(":", 1)[1].strip()
            for line in key_output.splitlines()
            if line.startswith("PrivateKey")
        )
        public = next(
            line.split(":", 1)[1].strip()
            for line in key_output.splitlines()
            if "PublicKey" in line or line.startswith("Password")
        )
        tls = {
            "security": "tls",
            "tlsSettings": {
                "certificates": [
                    {"certificateFile": str(self.cert), "keyFile": str(self.key)}
                ]
            },
        }
        reality = {
            "security": "reality",
            "realitySettings": {
                "dest": "127.0.0.1:" + str(self.origins[1].server_port),
                "serverNames": ["test.local"],
                "privateKey": private,
                "shortIds": ["0123abcd"],
            },
        }
        inbounds = []
        for protocol in ("vmess", "vless", "trojan"):
            for transport in (
                "tcp",
                "tls",
                "ws",
                "ws-tls",
                "grpc",
                "grpc-tls",
                "httpupgrade",
                "httpupgrade-tls",
                "xhttp-tls",
            ):
                if protocol == "trojan" and transport in (
                    "tcp",
                    "ws",
                    "grpc",
                    "httpupgrade",
                ):
                    continue
                server_port = port()
                secure = transport == "tls" or transport.endswith("-tls")
                network = transport.split("-")[0] if transport != "tls" else "tcp"
                stream = {"network": network}
                if secure:
                    stream.update(tls)
                if network in ("ws", "httpupgrade", "xhttp"):
                    stream[network + "Settings"] = {"path": "/proxy"}
                elif network == "grpc":
                    stream["grpcSettings"] = {"serviceName": "proxy"}
                credentials = (
                    {"password": "test-secret"}
                    if protocol == "trojan"
                    else {"id": UUID}
                )
                settings = {"clients": [credentials]}
                if protocol == "vless":
                    settings["decryption"] = "none"
                inbounds.append(
                    {
                        "listen": "127.0.0.1",
                        "port": server_port,
                        "protocol": protocol,
                        "settings": settings,
                        "streamSettings": stream,
                    }
                )
                options = (
                    "password=test-secret" if protocol == "trojan" else "uuid=" + UUID
                )
                if secure:
                    options += ", tls=true, sni=test.local, skip-cert-verify=true"
                if network == "ws":
                    options += ", ws=true, ws-path=/proxy"
                elif network == "grpc":
                    options += ", grpc=true, grpc-service-name=proxy"
                elif network == "httpupgrade":
                    options += ", http-upgrade=true, ws-path=/proxy"
                elif network == "xhttp":
                    options += ", xhttp=true, xhttp-path=/proxy"
                name = protocol + "-" + transport
                self.node(name, f"{protocol}, 127.0.0.1, {server_port}, {options}")
                if protocol == "vmess" and transport == "tcp":
                    self.node(
                        "vmess-chacha",
                        f"{protocol}, 127.0.0.1, {server_port}, {options}, encrypt-method=chacha20-poly1305",
                    )
                if protocol == "trojan" and transport == "tls":
                    self.node(
                        "trojan-wrong-password",
                        f"{protocol}, 127.0.0.1, {server_port}, password=wrong, sni=test.local, skip-cert-verify=true",
                        negative=True,
                    )
                    self.node(
                        "trojan-untrusted-certificate",
                        f"{protocol}, 127.0.0.1, {server_port}, password=test-secret, sni=test.local",
                        negative=True,
                    )
        # VMess over TCP with Xray's HTTP header camouflage (mihomo `network: http`).
        server_port = port()
        inbounds.append(
            {
                "listen": "127.0.0.1",
                "port": server_port,
                "protocol": "vmess",
                "settings": {"clients": [{"id": UUID}]},
                "streamSettings": {
                    "network": "tcp",
                    "tcpSettings": {
                        "header": {
                            "type": "http",
                            "request": {
                                "path": ["/camouflage"],
                                "headers": {"Host": ["test.local"]},
                            },
                        }
                    },
                },
            }
        )
        self.node(
            "vmess-http-header",
            f"vmess, 127.0.0.1, {server_port}, uuid={UUID}, http-header=true, ws-path=/camouflage, ws-headers=Host:test.local",
        )
        for secure in (False, True):
            server_port = port()
            settings = {
                "clients": [{"id": UUID, "flow": "xtls-rprx-vision"}],
                "decryption": "none",
            }
            stream = dict(tls if secure else reality, network="tcp")
            inbounds.append(
                {
                    "listen": "127.0.0.1",
                    "port": server_port,
                    "protocol": "vless",
                    "settings": settings,
                    "streamSettings": stream,
                }
            )
            options = (
                "tls=true, sni=test.local, skip-cert-verify=true"
                if secure
                else "sni=test.local, reality-public-key="
                + public
                + ", reality-short-id=0123abcd"
            )
            self.node(
                "vless-vision-" + ("tls" if secure else "reality"),
                f"vless, 127.0.0.1, {server_port}, uuid={UUID}, flow=xtls-rprx-vision, {options}",
            )
        # REALITY without Vision, and a negative authentication key.
        server_port = port()
        inbounds.append(
            {
                "listen": "127.0.0.1",
                "port": server_port,
                "protocol": "vless",
                "settings": {"clients": [{"id": UUID}], "decryption": "none"},
                "streamSettings": dict(reality, network="tcp"),
            }
        )
        definition = f"vless, 127.0.0.1, {server_port}, uuid={UUID}, sni=test.local, reality-public-key={public}, reality-short-id=0123abcd"
        self.node("vless-reality", definition)
        self.node(
            "vless-reality-wrong-shortid",
            definition.replace("short-id=0123abcd", "short-id=ffffffff"),
            negative=True,
        )
        for kind in ("socks", "http"):
            server_port = port()
            settings = (
                {
                    "auth": "password",
                    "accounts": [{"user": "user", "pass": "pass"}],
                    "udp": True,
                }
                if kind == "socks"
                else {"accounts": [{"user": "user", "pass": "pass"}]}
            )
            inbounds.append(
                {
                    "listen": "127.0.0.1",
                    "port": server_port,
                    "protocol": kind,
                    "settings": settings,
                }
            )
            self.node(
                "upstream-" + kind,
                f"{'socks5' if kind == 'socks' else 'http'}, 127.0.0.1, {server_port}, username=user, password=pass",
                udp=kind == "socks",
            )
        server_port = port()
        inbounds.append(
            {
                "listen": "127.0.0.1",
                "port": server_port,
                "protocol": "socks",
                "settings": {
                    "auth": "password",
                    "accounts": [{"user": "user", "pass": "pass"}],
                    "udp": True,
                },
                "streamSettings": tls,
            }
        )
        self.node(
            "upstream-socks5-tls",
            f"socks5, 127.0.0.1, {server_port}, username=user, password=pass, tls=true, sni=test.local, skip-cert-verify=true",
        )
        for method, size in (
            ("2022-blake3-aes-128-gcm", 16),
            ("2022-blake3-aes-256-gcm", 32),
        ):
            identity, user = [
                base64.b64encode(os.urandom(size)).decode() for _ in range(2)
            ]
            server_port = port()
            inbounds.append(
                {
                    "listen": "127.0.0.1",
                    "port": server_port,
                    "protocol": "shadowsocks",
                    "settings": {
                        "method": method,
                        "password": identity,
                        "clients": [{"password": user, "email": "test@sluice"}],
                        "network": "tcp,udp",
                    },
                }
            )
            self.node(
                "ss-multiuser-" + str(size * 8),
                f"ss, 127.0.0.1, {server_port}, encrypt-method={method}, password={identity}:{user}",
            )
        path = self.file(
            "xray.json",
            {
                "log": {"loglevel": "warning"},
                "inbounds": inbounds,
                "outbounds": [
                    {
                        "protocol": "freedom",
                        "settings": {
                            "finalRules": [{"action": "allow", "ip": ["127.0.0.0/8"]}]
                        },
                    }
                ],
            },
        )
        self.spawn("xray", [binary, "run", "-c", str(path)])

    def setup_shadowsocks(self):
        binary = self.binary("ssserver")
        if not binary:
            return
        methods = [
            "aes-128-gcm",
            "aes-256-gcm",
            "chacha20-ietf-poly1305",
            "2022-blake3-aes-128-gcm",
            "2022-blake3-aes-256-gcm",
            "2022-blake3-chacha20-poly1305",
            "aes-128-cfb",
            "aes-192-cfb",
            "aes-256-cfb",
            "aes-128-ctr",
            "aes-192-ctr",
            "aes-256-ctr",
            "chacha20-ietf",
            "rc4-md5",
        ]
        for method in methods:
            server_port = port()
            password = (
                base64.b64encode(
                    os.urandom(16 if method == "2022-blake3-aes-128-gcm" else 32)
                ).decode()
                if method.startswith("2022-")
                else "test-secret"
            )
            name = "ss-" + method
            self.spawn(
                name,
                [
                    binary,
                    "-s",
                    f"127.0.0.1:{server_port}",
                    "-m",
                    method,
                    "-k",
                    password,
                    "-U",
                ],
            )
            self.node(
                name,
                f"ss, 127.0.0.1, {server_port}, encrypt-method={method}, password={password}",
            )

    def setup_plugins(self):
        binary = self.binary("sing-box")
        if binary:
            server_port, inner = port(), port()
            config = {
                "log": {"level": "warn"},
                "inbounds": [
                    {
                        "type": "shadowtls",
                        "listen": "127.0.0.1",
                        "listen_port": server_port,
                        "version": 3,
                        "strict_mode": True,
                        "users": [{"password": "stls-secret"}],
                        "handshake": {
                            "server": "127.0.0.1",
                            "server_port": self.origins[1].server_port,
                        },
                        "detour": "ss-in",
                    },
                    {
                        "type": "shadowsocks",
                        "tag": "ss-in",
                        "listen": "127.0.0.1",
                        "listen_port": inner,
                        "method": "aes-256-gcm",
                        "password": "test-secret",
                    },
                ],
                "outbounds": [{"type": "direct"}],
            }
            path = self.file("shadowtls.json", config)
            self.spawn("shadowtls", [binary, "run", "-c", str(path)])
            definition = f"ss, 127.0.0.1, {server_port}, encrypt-method=aes-256-gcm, password=test-secret, shadow-tls-password=stls-secret, shadow-tls-sni=test.local"
            self.node("ss-shadowtls-v3", definition, udp=False)
            self.node(
                "ss-shadowtls-wrong-password",
                definition.replace("stls-secret", "wrong"),
                udp=False,
                negative=True,
            )
        binary = self.binary("v2ray-plugin")
        ssserver = self.binary("ssserver")
        if binary and ssserver:
            inner, server_port = port(), port()
            self.spawn(
                "ss-plugin-inner",
                [
                    ssserver,
                    "-s",
                    f"127.0.0.1:{inner}",
                    "-m",
                    "aes-256-gcm",
                    "-k",
                    "test-secret",
                ],
            )
            self.spawn(
                "v2ray-plugin",
                [binary],
                {
                    "SS_LOCAL_HOST": "127.0.0.1",
                    "SS_LOCAL_PORT": str(inner),
                    "SS_REMOTE_HOST": "127.0.0.1",
                    "SS_REMOTE_PORT": str(server_port),
                    "SS_PLUGIN_OPTIONS": "server;host=test.local;path=/v2",
                },
            )
            self.node(
                "ss-v2ray-plugin",
                f"ss, 127.0.0.1, {server_port}, encrypt-method=aes-256-gcm, password=test-secret, plugin=v2ray-plugin, plugin-opts=host=test.local;path=/v2",
                udp=False,
            )

    def setup_quic_and_anytls(self):
        binary = self.binary("sing-box")
        if binary:
            anytls, tuic, hy, vmess = port(), port(True), port(True), port()
            hy1 = port(True)
            cert = {
                "enabled": True,
                "certificate_path": str(self.cert),
                "key_path": str(self.key),
            }
            path = self.file(
                "singbox.json",
                {
                    "log": {"level": "warn"},
                    "inbounds": [
                        {
                            "type": "anytls",
                            "listen": "127.0.0.1",
                            "listen_port": anytls,
                            "users": [{"password": "test-secret"}],
                            "tls": cert,
                        },
                        {
                            "type": "hysteria",
                            "listen": "127.0.0.1",
                            "listen_port": hy1,
                            "users": [{"auth_str": "test-secret"}],
                            "up_mbps": 500,
                            "down_mbps": 500,
                            "tls": cert,
                        },
                        {
                            "type": "hysteria2",
                            "listen": "127.0.0.1",
                            "listen_port": hy,
                            "users": [{"password": "test-secret"}],
                            "tls": cert,
                        },
                        {
                            "type": "vmess",
                            "listen": "127.0.0.1",
                            "listen_port": vmess,
                            "users": [{"uuid": UUID}],
                        },
                        {
                            "type": "tuic",
                            "listen": "127.0.0.1",
                            "listen_port": tuic,
                            "users": [{"uuid": UUID, "password": "test-secret"}],
                            "tls": dict(cert, alpn=["h3"]),
                        },
                    ],
                    "outbounds": [{"type": "direct"}],
                },
            )
            self.spawn("singbox", [binary, "run", "-c", str(path)])
            definition = f"hysteria, 127.0.0.1, {hy1}, auth=test-secret, up=100, down=200, sni=test.local, skip-cert-verify=true"
            self.node("hysteria1-singbox", definition, process="singbox")
            self.node("hysteria1-singbox-auth-wrong", definition.replace("auth=test-secret", "auth=wrong"), negative=True, process="singbox")
            self.node(
                "hysteria2-singbox-large-udp",
                f"hysteria2, 127.0.0.1, {hy}, password=test-secret, sni=test.local, skip-cert-verify=true",
            )
            for method in ("aes-128-gcm", "chacha20-poly1305", "none", "zero"):
                self.node(
                    "vmess-singbox-" + method,
                    f"vmess, 127.0.0.1, {vmess}, username={UUID}, encrypt-method={method}",
                )
            self.node(
                "anytls-singbox",
                f"anytls, 127.0.0.1, {anytls}, password=test-secret, sni=test.local, skip-cert-verify=true",
            )
            self.node(
                "anytls-singbox-chrome",
                f"anytls, 127.0.0.1, {anytls}, password=test-secret, sni=test.local, skip-cert-verify=true, client-fingerprint=chrome",
            )
            self.node(
                "anytls-wrong-password",
                f"anytls, 127.0.0.1, {anytls}, password=wrong, sni=test.local, skip-cert-verify=true",
                negative=True,
            )
            for mode in ("native", "quic"):
                for congestion in ("cubic", "new_reno", "bbr"):
                    self.node(
                        "tuic-" + mode + "-" + congestion,
                        f"tuic, 127.0.0.1, {tuic}, uuid={UUID}, password=test-secret, sni=test.local, skip-cert-verify=true, udp-relay-mode={mode}, congestion-controller={congestion}",
                    )
        binary = self.binary("anytls-server")
        if binary:
            server_port = port()
            scheme = self.file(
                "padding.txt", "stop=3\n0=12-12\n1=100-200\n2=300-400,c,500-600"
            )
            self.spawn(
                "anytls-go",
                [
                    binary,
                    "-l",
                    f"127.0.0.1:{server_port}",
                    "-p",
                    "test-secret",
                    "-padding-scheme",
                    str(scheme),
                ],
            )
            definition = f"anytls, 127.0.0.1, {server_port}, password=test-secret, sni=test.local, skip-cert-verify=true"
            self.node("anytls-go", definition)
            encoded = base64.b64encode(
                b"stop=3\n0=18-18\n1=100-200\n2=300-400,c,500-600"
            ).decode()
            self.node(
                "anytls-custom-initial-padding",
                definition + ", padding-scheme=base64:" + encoded,
            )
        binary = self.binary("hysteria")
        if binary:
            for obfs in (False, True):
                server_port = port(True)
                config = {
                    "listen": f"127.0.0.1:{server_port}",
                    "tls": {"cert": str(self.cert), "key": str(self.key)},
                    "auth": {"type": "password", "password": "test-secret"},
                }
                if obfs:
                    config["obfs"] = {
                        "type": "salamander",
                        "salamander": {"password": "obfs-secret"},
                    }
                name = "hysteria2" + ("-salamander" if obfs else "")
                path = self.file(name + ".json", config)
                self.spawn(name, [binary, "server", "-c", str(path)])
                options = ", obfs=salamander, obfs-password=obfs-secret" if obfs else ""
                # Hysteria's official v2.14.0 endpoint uses a 4096-byte serialized
                # reply buffer (including headers), so 4096-byte payloads are
                # silently dropped upstream. Still exercise real fragmentation.
                self.node(
                    name,
                    f"hysteria2, 127.0.0.1, {server_port}, password=test-secret, sni=test.local, skip-cert-verify=true{options}",
                    udp_sizes=(32, 1024, 3072),
                )
                if obfs:
                    forward = UDPPortForward(("127.0.0.1", server_port))
                    self.forwarders.append(forward)
                    ports = ";".join(map(str, forward.front))
                    self.node(
                        "hysteria2-port-hopping",
                        f"hysteria2, 127.0.0.1, {forward.front[0]}, password=test-secret, sni=test.local, skip-cert-verify=true{options}, port-hopping={ports}, port-hopping-interval=1",
                        udp_sizes=(32, 1024, 3072),
                    )
                    self.nodes[-1]["round_delay"] = 1.1

    def setup_singbox_mux(self):
        binary = self.binary("sing-box")
        if not binary:
            return
        plain, padded, vmess = port(), port(), port()
        inbounds = []
        for name, server_port, padding in (("ss-mux", plain, False), ("ss-mux-padding", padded, True)):
            inbounds.append(dict(type="shadowsocks", tag=name, listen="127.0.0.1",
                                 listen_port=server_port, method="aes-256-gcm", password="test-secret",
                                 multiplex=dict(enabled=True, padding=padding)))
        inbounds.append(dict(type="vmess", tag="vmess-mux", listen="127.0.0.1", listen_port=vmess,
                             users=[dict(uuid=UUID)], multiplex=dict(enabled=True)))
        path = self.file("singbox-mux.json", dict(log=dict(level="warn"), inbounds=inbounds,
                                                 outbounds=[dict(type="direct")]))
        process = "singbox-mux"
        ss = f"ss, 127.0.0.1, {plain}, encrypt-method=aes-256-gcm, password=test-secret"
        for protocol in ("h2mux", "smux"):
            self.node(f"ss-singmux-{protocol}-singbox", ss + f", smux=true, smux-protocol={protocol}", process=process)
        self.node("ss-singmux-only-tcp-singbox", ss + ", smux=true, smux-only-tcp=true", process=process)
        ss_padding = f"ss, 127.0.0.1, {padded}, encrypt-method=aes-256-gcm, password=test-secret, smux=true, smux-padding=true"
        self.node("ss-singmux-padding-singbox", ss_padding, process=process)
        self.node("ss-singmux-wrong-password-singbox", ss_padding.replace("password=test-secret", "password=wrong"),
                  negative=True, process=process)
        vm = f"vmess, 127.0.0.1, {vmess}, uuid={UUID}, smux=true"
        for protocol in ("h2mux", "smux"):
            self.node(f"vmess-singmux-{protocol}-singbox", vm + f", smux-protocol={protocol}", process=process)
        self.node("vmess-singmux-wrong-uuid-singbox", vm.replace(UUID, "0f9f7b8e-2c1d-4b7a-9e43-6b8d5a1c2e77"),
                  negative=True, process=process)
        # Validate the actual config used, preserving the rejection as failed cases.
        check = subprocess.run([binary, "check", "-c", str(path)], capture_output=True, timeout=15)
        self.file("singbox-mux-check.log", (check.stdout + check.stderr).decode(errors="replace"))
        if check.returncode:
            for node in self.nodes:
                if node.get("process") == process:
                    node["reference_error"] = "sing-box rejected config; inspect singbox-mux-check.log"
            return
        self.spawn(process, [binary, "run", "-c", str(path)])

    def setup_hysteria_v1(self):
        binary = self.binary("hysteria1")
        if not binary:
            return
        for obfs in (False, True):
            name = "hysteria1" + ("-obfs" if obfs else "")
            server_port = port(True)
            config = dict(listen=f"127.0.0.1:{server_port}", cert=str(self.cert), key=str(self.key),
                          auth=dict(mode="password", config=dict(password="test-secret")), up_mbps=500, down_mbps=500)
            if obfs:
                config["obfs"] = "obfs-secret"
            path = self.file(name + ".json", config)
            self.spawn(name, [binary, "server", "-c", str(path)])
            definition = (f"hysteria, 127.0.0.1, {server_port}, auth=test-secret, up=100, down=200, "
                          "sni=test.local, skip-cert-verify=true" + (", obfs=obfs-secret" if obfs else ""))
            self.node(name, definition, process=name, udp_sizes=(32, 1024, 4096, 32), udp_parallel=4)
            self.node(name + "-auth-wrong", definition.replace("auth=test-secret", "auth=wrong"), negative=True, process=name)

    def setup_juicity(self):
        binary = self.binary("juicity-server")
        if not binary:
            return
        server_port = port(True)
        config = dict(listen=f"127.0.0.1:{server_port}", users={UUID: "test-secret"}, certificate=str(self.cert),
                      private_key=str(self.key), congestion_control="bbr", disable_outbound_udp443=False, log_level="info")
        path = self.file("juicity-server.json", config)
        self.spawn("juicity", [binary, "run", "-c", str(path)])
        definition = (f"juicity, 127.0.0.1, {server_port}, uuid={UUID}, password=test-secret, "
                      "sni=test.local, skip-cert-verify=true")
        self.node("juicity", definition, process="juicity")
        self.node("juicity-cubic", definition + ", congestion-controller=cubic", process="juicity")
        self.node("juicity-wrong-password", definition.replace("password=test-secret", "password=wrong"), negative=True, process="juicity")

    def reference_problem(self, node):
        if node.get("reference_error"):
            return node["reference_error"]
        name = node.get("process")
        if name:
            process = self.reference_processes.get(name)
            if process is None:
                return "reference process was not started: " + name
            if process.poll() is not None:
                return f"reference {name} exited with status {process.returncode}"
        return None

    def setup_mihomo(self):
        binary = self.binary("mihomo")
        if not binary:
            return
        listeners = []
        for version in (1, 2, 3):
            server_port = port()
            listeners.append(
                {
                    "name": "snell" + str(version),
                    "type": "snell",
                    "listen": "127.0.0.1",
                    "port": server_port,
                    "version": version,
                    "psk": "test-secret",
                }
            )
            self.node(
                "snell-v" + str(version) + "-mihomo",
                f"snell, 127.0.0.1, {server_port}, psk=test-secret, version={version}",
                udp=version >= 3,
            )
        for mode in ("http", "tls"):
            server_port = port()
            listeners.append(
                {
                    "name": "ss-obfs-" + mode,
                    "type": "shadowsocks",
                    "listen": "127.0.0.1",
                    "port": server_port,
                    "cipher": "aes-256-gcm",
                    "password": "test-secret",
                    "udp": True,
                    "simple-obfs": {"enable": True, "mode": mode},
                }
            )
            self.node(
                "ss-obfs-" + mode,
                f"ss, 127.0.0.1, {server_port}, encrypt-method=aes-256-gcm, password=test-secret, obfs={mode}, obfs-host=test.local",
            )
            for version in (1, 2, 3):
                server_port = port()
                name = f"snell-v{version}-obfs-{mode}"
                listeners.append(
                    {
                        "name": name,
                        "type": "snell",
                        "listen": "127.0.0.1",
                        "port": server_port,
                        "version": version,
                        "psk": "test-secret",
                        "udp": True,
                        "obfs-opts": {"mode": mode, "host": "test.local"},
                    }
                )
                self.node(
                    name,
                    f"snell, 127.0.0.1, {server_port}, psk=test-secret, version={version}, obfs={mode}, obfs-host=test.local",
                    udp=version >= 3,
                )
        server_port = port()
        listeners.append(
            {
                "name": "anytls",
                "type": "anytls",
                "listen": "127.0.0.1",
                "port": server_port,
                "users": {"test": "test-secret"},
                "certificate": str(self.cert),
                "private-key": str(self.key),
                "padding-scheme": "stop=3\n0=24-24\n1=100-200\n2=300-400,c,500-600",
            }
        )
        self.node(
            "anytls-mihomo",
            f"anytls, 127.0.0.1, {server_port}, password=test-secret, sni=test.local, skip-cert-verify=true",
        )
        # sing-mux sessions: mihomo's sing-based listeners accept them without extra settings.
        server_port = port()
        listeners.append(
            {
                "name": "ss-mux",
                "type": "shadowsocks",
                "listen": "127.0.0.1",
                "port": server_port,
                "cipher": "aes-256-gcm",
                "password": "test-secret",
                "udp": True,
            }
        )
        for protocol in ("h2mux", "smux"):
            self.node(
                "ss-singmux-" + protocol + "-mihomo",
                f"ss, 127.0.0.1, {server_port}, encrypt-method=aes-256-gcm, password=test-secret, smux=true, smux-protocol={protocol}",
            )
        self.node(
            "ss-singmux-padding-mihomo",
            f"ss, 127.0.0.1, {server_port}, encrypt-method=aes-256-gcm, password=test-secret, smux=true, smux-padding=true",
        )
        server_port = port()
        listeners.append(
            {
                "name": "vmess-mux",
                "type": "vmess",
                "listen": "127.0.0.1",
                "port": server_port,
                "users": [{"username": "test", "uuid": UUID, "alterId": 0}],
            }
        )
        self.node(
            "vmess-singmux-mihomo",
            f"vmess, 127.0.0.1, {server_port}, uuid={UUID}, smux=true",
        )
        # mieru over TCP against mihomo's own server.
        server_port = port()
        listeners.append(
            {
                "name": "mieru",
                "type": "mieru",
                "listen": "127.0.0.1",
                "port": server_port,
                "transport": "TCP",
                "users": {"test": "test-secret"},
            }
        )
        self.node(
            "mieru-mihomo",
            f"mieru, 127.0.0.1, {server_port}, username=test, password=test-secret",
        )
        self.node(
            "mieru-mihomo-wrong-password",
            f"mieru, 127.0.0.1, {server_port}, username=test, password=wrong",
            negative=True,
        )
        path = self.file(
            "mihomo.json",
            {
                "mode": "rule",
                "log-level": "warning",
                "listeners": listeners,
                "rules": ["MATCH,DIRECT"],
            },
        )
        # Mihomo's loopback detector rejects a UDP dial whose client TCP source port equals the
        # number of any live mihomo UDP socket, protocol aside; on loopback that is chance.
        self.spawn("mihomo", [binary, "-d", str(self.root), "-f", str(path)],
                   extra_env={"DISABLE_LOOPBACK_DETECTOR": "1"})

    def setup_v2ray(self):
        binary = self.binary("v2ray")
        if not binary:
            return
        inbounds = []
        for legacy in (False, True):
            server_port = port()
            inbounds.append(
                {
                    "listen": "127.0.0.1",
                    "port": server_port,
                    "protocol": "vmess",
                    "settings": {
                        "clients": [{"id": UUID, "alterId": 4 if legacy else 0}]
                    },
                }
            )
            for method in ("aes-128-gcm", "chacha20-poly1305", "none", "zero"):
                name = "vmess-v2fly-" + ("legacy-" if legacy else "aead-") + method
                self.node(
                    name,
                    f"vmess, 127.0.0.1, {server_port}, username={UUID}, encrypt-method={method}, alter-id={4 if legacy else 0}",
                    udp_sizes=(32, 1024, 2048),
                )
        path = self.file(
            "v2ray.json",
            {
                "log": {"loglevel": "warning"},
                "inbounds": inbounds,
                "outbounds": [{"protocol": "freedom"}],
            },
        )
        self.spawn(
            "v2ray",
            [binary, "run", "-c", str(path)],
            {"V2RAY_VMESS_AEAD_FORCED": "false"},
        )

    def setup_ssh(self):
        binary = Path("/usr/sbin/sshd")
        if not binary.is_file():
            self.missing.append("OpenSSH sshd")
            return
        host = self.root / "ssh-host"
        user = self.root / "ssh-user"
        username = pwd.getpwuid(os.geteuid()).pw_name
        for path in (host, user):
            subprocess.run(
                ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(path)],
                check=True,
                capture_output=True,
            )
        fingerprint = subprocess.check_output(
            ["ssh-keygen", "-l", "-f", str(host) + ".pub"], text=True
        ).split()[1]
        server_port = port()
        path = self.file(
            "sshd.conf",
            f"Port {server_port}\nListenAddress 127.0.0.1\nHostKey {host}\nPidFile {self.root/'sshd.pid'}\nAuthorizedKeysFile {user}.pub\nStrictModes no\nUsePAM no\nPermitRootLogin prohibit-password\nPasswordAuthentication no\nAllowTcpForwarding yes\nPermitOpen 127.0.0.1:*\n",
        )
        self.spawn("sshd", [str(binary), "-D", "-e", "-f", str(path)])
        self.node(
            "ssh-openssh",
            f"ssh, 127.0.0.1, {server_port}, username={username}, private-key={user}, host-key={fingerprint}",
            udp=False,
        )
        self.node(
            "ssh-wrong-host-key",
            f"ssh, 127.0.0.1, {server_port}, username={username}, private-key={user}, host-key=SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            udp=False,
            negative=True,
        )

    def setup_ssr(self):
        if self.args.ssr_source is None:
            self.missing.append("original ShadowsocksR server")
            return
        source = self.args.ssr_source.resolve()
        launcher = self.file(
            "ssr-launcher.py",
            ssr_launcher(source, self.args.ssr_libcrypto, self.args.ssr_libsodium),
        )
        openssl = self.file(
            "openssl-legacy.cnf",
            "openssl_conf = openssl_init\n[openssl_init]\nproviders = provider_sect\n[provider_sect]\ndefault = default_sect\nlegacy = legacy_sect\n[default_sect]\nactivate = 1\n[legacy_sect]\nactivate = 1\n",
        )
        for protocol in (
            "origin",
            "auth_aes128_md5",
            "auth_aes128_sha1",
            "auth_chain_a",
            "auth_chain_b",
        ):
            for obfs in ("plain", "http_simple", "http_post", "tls1.2_ticket_auth"):
                server_port = port()
                name = "ssr-" + protocol + "-" + obfs
                self.spawn(
                    name,
                    [
                        sys.executable,
                        str(launcher),
                        "-s",
                        "127.0.0.1",
                        "-p",
                        str(server_port),
                        "-k",
                        "test-secret",
                        "-m",
                        "aes-256-cfb",
                        "-O",
                        protocol,
                        "-o",
                        obfs,
                        "--forbidden-ip",
                        "192.0.2.0/24",
                    ],
                    {"OPENSSL_CONF": str(openssl)},
                )
                self.node(
                    name,
                    f"ssr, 127.0.0.1, {server_port}, encrypt-method=aes-256-cfb, password=test-secret, protocol={protocol}, obfs={obfs}, obfs-param=test.local",
                )

        server_port = port()
        self.spawn(
            "ss-chacha20-original",
            [
                sys.executable,
                str(launcher),
                "-s",
                "127.0.0.1",
                "-p",
                str(server_port),
                "-k",
                "test-secret",
                "-m",
                "chacha20",
                "-O",
                "origin",
                "-o",
                "plain",
                "--forbidden-ip",
                "192.0.2.0/24",
            ],
            {"OPENSSL_CONF": str(openssl)},
        )
        self.node(
            "ss-chacha20-original",
            f"ss, 127.0.0.1, {server_port}, encrypt-method=chacha20, password=test-secret",
        )

    def setup_userspace_peers(self):
        binary = self.binary("protocol-peer")
        xray = self.binary("xray")
        if not binary or not xray:
            return

        def keys():
            raw = subprocess.check_output([xray, "x25519"], text=True)
            private = next(
                line.split(":", 1)[1].strip()
                for line in raw.splitlines()
                if line.startswith("PrivateKey")
            )
            public = next(
                line.split(":", 1)[1].strip()
                for line in raw.splitlines()
                if "PublicKey" in line or line.startswith("Password")
            )
            return base64.urlsafe_b64decode(private + "="), base64.urlsafe_b64decode(
                public + "="
            )

        # Distinct nodes must not share a WireGuard peer identity: retained
        # keepalives from one node would roam the server away from another route.
        for name, address in (("wireguard-go", "10.53.0.1"), ("wireguard-go-ipv6", "fd53::1")):
            server_private, server_public = keys()
            client_private, client_public = keys()
            server_port = port(True)
            self.spawn(name, [binary, "-mode", "wireguard", "-listen", str(server_port),
                              "-private-key", server_private.hex(), "-peer-key", client_public.hex(),
                              "-cert", str(self.cert), "-key", str(self.key)])
            definition = f"wireguard, 127.0.0.1, {server_port}, private-key={base64.b64encode(client_private).decode()}, public-key={base64.b64encode(server_public).decode()}, local-address=10.53.0.2/32|fd53::2/128"
            self.node(name, definition, origin=(address, 8443), udp_origin=(address, 9053), process=name)
        server_port = port(True)
        self.spawn(
            "connect-ip-go",
            [
                binary,
                "-mode",
                "masque",
                "-listen",
                f"127.0.0.1:{server_port}",
                "-cert",
                str(self.cert),
                "-key",
                str(self.key),
            ],
        )
        self.node(
            "masque-h3-connect-ip-go",
            f"masque, 127.0.0.1, {server_port}, sni=test.local, skip-cert-verify=true, http-version=h3, path=/vpn, local-address=auto, mtu=1420",
            origin=("10.54.0.1", 8443),
            udp_origin=("10.54.0.1", 9053),
        )

        for mode in ("h2", "h2-clear"):
            server_port = port()
            self.spawn(
                "peer-" + mode,
                [
                    binary,
                    "-mode",
                    mode,
                    "-listen",
                    f"127.0.0.1:{server_port}",
                    "-cert",
                    str(self.cert),
                    "-key",
                    str(self.key),
                ],
                {"GODEBUG": "http2xconnect=1"},
            )
            self.node(
                "upstream-http2-" + mode,
                f"http2, 127.0.0.1, {server_port}, tls={'false' if mode=='h2-clear' else 'true'}, sni=test.local, skip-cert-verify=true",
                udp=False,
            )
            if mode == "h2":
                self.node(
                    "masque-h2-gvisor",
                    f"masque, 127.0.0.1, {server_port}, sni=test.local, skip-cert-verify=true, http-version=h2, path=/vpn, local-address=auto",
                    origin=("10.54.0.1", 8443),
                    udp_origin=("10.54.0.1", 9053),
                )
        for original in list(self.nodes):
            if original["name"] in ("masque-h3-connect-ip-go", "masque-h2-gvisor"):
                self.node(
                    original["name"] + "-ipv6",
                    original["definition"],
                    origin=("fd54::1", 8443),
                    udp_origin=("fd54::1", 9053),
                )
        client_key = self.root / "client-key.pem"
        client_cert = self.root / "client-cert.pem"
        csr = self.root / "client.csr"
        subprocess.run(
            [
                "openssl",
                "req",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-keyout",
                str(client_key),
                "-out",
                str(csr),
                "-subj",
                "/CN=interop-client",
            ],
            check=True,
            capture_output=True,
        )
        ext = self.file(
            "client.ext", "extendedKeyUsage=clientAuth\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid,issuer\n"
        )
        subprocess.run(
            [
                "openssl",
                "x509",
                "-req",
                "-in",
                str(csr),
                "-CA",
                str(self.ca),
                "-CAkey",
                str(self.root / "ca-key.pem"),
                "-CAcreateserial",
                "-out",
                str(client_cert),
                "-days",
                "1",
                "-extfile",
                str(ext),
            ],
            check=True,
            capture_output=True,
        )
        server_port = port(True)
        self.spawn(
            "masque-mtls",
            [
                binary,
                "-mode",
                "masque",
                "-listen",
                f"127.0.0.1:{server_port}",
                "-cert",
                str(self.cert),
                "-key",
                str(self.key),
                "-client-ca",
                str(self.ca),
            ],
        )
        definition = f"masque, 127.0.0.1, {server_port}, sni=test.local, http-version=h3, path=/vpn, local-address=auto, ca-cert={self.ca}"
        self.node(
            "masque-h3-mtls",
            definition + f", client-cert={client_cert}, client-key={client_key}",
            origin=("10.54.0.1", 8443),
            udp_origin=("10.54.0.1", 9053),
        )
        self.node(
            "masque-mtls-missing-identity",
            definition,
            negative=True,
            origin=("10.54.0.1", 8443),
        )

    def setup_snell(self):
        for version in ("4.1.1", "5.0.1"):
            binary = self.binary("snell-server-" + version)
            if not binary:
                continue
            server_port = port()
            path = self.file(
                "snell-" + version + ".conf",
                f"[snell-server]\nlisten = 127.0.0.1:{server_port}\npsk = test-secret\nipv6 = false\n",
            )
            self.spawn("snell-" + version, [binary, "-c", str(path)])
            major = int(version.split(".")[0])
            self.node(
                "snell-v" + str(major),
                f"snell, 127.0.0.1, {server_port}, psk=test-secret, version={major}",
                udp=major >= 3,
            )
            if major == 5 and (peer := self.binary("protocol-peer")):
                h3_port = port(True)
                self.spawn(
                    "h3-origin",
                    [
                        peer,
                        "-mode",
                        "h3-origin",
                        "-listen",
                        f"127.0.0.1:{h3_port}",
                        "-cert",
                        str(self.cert),
                        "-key",
                        str(self.key),
                    ],
                )
                self.node(
                    "snell-v5-native-quic",
                    f"snell, 127.0.0.1, {server_port}, psk=test-secret, version=5",
                )
                self.nodes[-1]["h3_origin"] = h3_port
            if major >= 4:
                self.node(
                    "snell-v" + str(major) + "-reuse",
                    f"snell, 127.0.0.1, {server_port}, psk=test-secret, version={major}, reuse=true",
                    udp=major >= 3,
                )

    def setup_trusttunnel(self):
        binary = self.binary("trusttunnel_endpoint")
        if not binary:
            return
        server_port = port()
        credentials = self.file(
            "trust-credentials.toml",
            '[[client]]\nusername = "user"\npassword = "pass"\n',
        )
        settings = self.file(
            "trust-vpn.toml",
            f'listen_address = "127.0.0.1:{server_port}"\nipv6_available = false\nallow_private_network_connections = true\ncredentials_file = "{credentials}"\n[listen_protocols.http1]\n[listen_protocols.http2]\n[listen_protocols.quic]\n[forward_protocol]\ndirect = {{}}\n',
        )
        hosts = self.file(
            "trust-hosts.toml",
            f'[[main_hosts]]\nhostname = "test.local"\ncert_chain_path = "{self.cert}"\nprivate_key_path = "{self.key}"\n',
        )
        self.spawn("trusttunnel", [binary, str(settings), str(hosts), "--jobs", "1"])
        for version in ("h2", "h3"):
            self.node(
                "trusttunnel-" + version,
                f"trust-tunnel, 127.0.0.1, {server_port}, username=user, password=pass, sni=test.local, skip-cert-verify=true, http-version={version}",
            )
        for kind in ("https", "http2"):
            self.node(
                "upstream-" + kind,
                f"{kind}, 127.0.0.1, {server_port}, username=user, password=pass, sni=test.local, skip-cert-verify=true",
                udp=False,
            )

    def setup_relays(self):
        existing = {node["name"]: node for node in self.nodes}
        for entry, exit in (
            ("upstream-socks", "vmess-ws-tls"),
            ("ss-2022-blake3-aes-256-gcm", "tuic-native-cubic"),
            ("upstream-socks", "hysteria2-port-hopping"),
            ("upstream-socks", "wireguard-go"),
            ("upstream-socks", "masque-h3-connect-ip-go"),
        ):
            if entry not in existing or exit not in existing:
                continue
            target = existing[exit]
            self.node(
                "relay-" + entry + "-" + exit,
                None,
                udp=target["udp"],
                origin=target.get("origin"),
                udp_origin=target.get("udp_origin"),
                udp_sizes=target["udp_sizes"],
            )
            self.nodes[-1]["relay_hops"] = [entry, exit]
            if target.get("round_delay"):
                self.nodes[-1]["round_delay"] = target["round_delay"]

    def wait_references(self, timeout=90):
        # Startup can take seconds under a bounded CPU budget, especially SSR.
        deadline = time.monotonic() + timeout
        for node in self.nodes:
            if problem := self.reference_problem(node):
                node["reference_error"] = problem
                continue
            if node.get("relay_hops"):
                continue
            kind, host, server_port, *_ = map(str.strip, node["definition"].split(","))
            if kind in ("wireguard", "masque", "hysteria", "juicity", "hysteria2", "tuic"):
                continue
            while True:
                try:
                    with socket.create_connection(
                        (host, int(server_port)), timeout=0.3
                    ):
                        break
                except OSError:
                    problem = self.reference_problem(node)
                    if problem or time.monotonic() >= deadline:
                        node["reference_error"] = problem or "reference listener did not start"
                        break
                    time.sleep(0.1)

    def start_core(self):
        definitions = "\n".join(
            n["name"] + " = " + n["definition"]
            for n in self.nodes
            if n["definition"] is not None
        )
        relays = "\n".join(
            n["name"] + " = relay, " + ", ".join(n["relay_hops"])
            for n in self.nodes
            if n.get("relay_hops")
        )
        names = ", ".join(n["name"] for n in self.nodes)
        config = self.file(
            "sluice.conf",
            f"[General]\nsocks5-listen = 127.0.0.1:{self.socks_port}\napi-listen = 127.0.0.1:{self.api_port}\n[Proxy]\n{definitions}\n[Proxy Group]\n{relays}\nTest = select, DIRECT, {names}, url=http://127.0.0.1:{self.origins[0].server_port}/health\n[Rule]\nFINAL,Test\n",
        )
        self.core = self.spawn(
            "sluice",
            [str(self.args.core.resolve()), "run", str(config)],
            {"RUST_LOG": self.args.core_log},
        )
        for _ in range(100):
            if self.core.poll() is not None:
                raise RuntimeError("core failed to start; inspect sluice.log")
            try:
                # The one endpoint that answers without the token (every other needs it).
                with self.http.open(
                    f"http://127.0.0.1:{self.api_port}/v1/status", timeout=0.3
                ):
                    return
            except OSError:
                time.sleep(0.1)
        raise TimeoutError("control API did not start")

    def tls_trace_context(self):
        return dict(case=getattr(self, "current_node", {}).get("name"), phase=getattr(self, "current_phase", None))

    def record_tls_evidence(self, row):
        with self.tls_evidence_lock, (self.root / "tls-origin-evidence.jsonl").open("a") as log:
            log.write(json.dumps(row) + "\n")

    def select(self, name):
        token = (
            (self.root / "tokens" / f"api-token-{self.api_port}").read_text().strip()
        )
        url = (
            f"http://127.0.0.1:{self.api_port}/v1/policies/Test?select="
            + urllib.parse.quote(name, safe="")
        )
        request = urllib.request.Request(
            url, method="POST", headers={"Authorization": "Bearer " + token}
        )
        with self.http.open(request, timeout=3) as response:
            if response.status != 200:
                raise RuntimeError("node selection failed")

    def request(self, path, upload=None):
        self.current_phase = ("upload:" if upload is not None else "download:") + path
        host, target_port = self.current_node.get("origin") or (
            "127.0.0.1",
            self.origins[1].server_port,
        )
        wire, _ = socks_connect(self.socks_port, (host, target_port))
        context = ssl.create_default_context(cafile=str(self.ca))
        context.minimum_version = ssl.TLSVersion.TLSv1_3
        conn = http.client.HTTPConnection(host, target_port, timeout=12)
        conn.sock = context.wrap_socket(wire, server_hostname="test.local")
        try:
            conn.request("POST" if upload is not None else "GET", path, body=upload)
            response = conn.getresponse()
            data = response.read()
            if response.status != 200:
                raise ValueError("origin returned HTTP " + str(response.status))
            return data
        finally:
            conn.close()

    def udp(self):
        nonce = os.urandom(16)
        case = self.current_node["name"]
        case_round = getattr(self, "current_case_round", None)
        failure = concurrent.futures.Future()

        def evidence(event, **facts):
            row = dict(event=event, case=case, case_round=case_round, nonce=nonce.hex(),
                       monotonic=time.monotonic(), **facts)
            try:
                with (self.root / "udp-evidence.jsonl").open("a") as log:
                    log.write(json.dumps(row) + "\n")
            except Exception as error:
                raise UDPFixtureError(f"UDP evidence write failed: {type(error).__name__}: {error}") from error

        origin = thread = control = sock = None
        echo_peers = []
        thread_started = False
        stop = threading.Event()

        def echo():
            try:
                while not stop.is_set():
                    try:
                        data, peer = origin.recvfrom(65535)
                    except socket.timeout:
                        continue
                    evidence("echo_received", peer=peer, origin=origin.getsockname(),
                             size=len(data), prefix=data[:16].hex())
                    sent = origin.sendto(data, peer)
                    if sent != len(data):
                        raise OSError(f"short UDP echo send: {sent} of {len(data)} bytes")
                    evidence("echo_sent", peer=peer, origin=origin.getsockname(), size=sent)
                    echo_peers.append(peer)
            except Exception as error:
                failure.set_result(error)
                try:
                    evidence("echo_failed", error=f"{type(error).__name__}: {error}",
                             errno=getattr(error, "errno", None))
                except Exception:
                    # Preserve the original failure even when the evidence sink itself failed.
                    pass

        try:
            try:
                origin = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                bind_fixture(origin)
                origin.settimeout(1)
                thread = threading.Thread(target=echo, daemon=True)
                thread.start()
                thread_started = True
            except Exception as error:
                raise UDPFixtureError(f"UDP echo fixture setup failed: {type(error).__name__}: {error}") from error
            destination = self.current_node.get("udp_origin") or (
                "127.0.0.1",
                origin.getsockname()[1],
            )
            target_ip = ipaddress.ip_address(destination[0])
            header = (
                b"\0\0\0"
                + bytes([1 if target_ip.version == 4 else 4])
                + target_ip.packed
                + struct.pack("!H", destination[1])
            )
            control, relay = socks_connect(self.socks_port, ("0.0.0.0", 0), command=3)
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            bind_fixture(sock)
            sock.settimeout(5)
            for size in self.current_node["udp_sizes"]:
                payload = (nonce + PAYLOAD)[:size]
                sock.sendto(header + payload, relay)
                evidence("send", relay=relay, client=sock.getsockname(), origin=origin.getsockname(), size=size)
                try:
                    reply, reply_peer = sock.recvfrom(65535)
                except socket.timeout as error:
                    # The reference sends its reply to the port its outbound socket holds; when
                    # another socket shares that port (see FIXTURE_PORTS), the reply never
                    # reaches the reference, and the loss says nothing about the protocol.
                    reply_port = echo_peers[-1][1] if echo_peers else None
                    holders = udp_port_holders(reply_port) if reply_port is not None else []
                    evidence("timeout", relay=relay, client=sock.getsockname(), origin=origin.getsockname(), size=size,
                             reply_port=reply_port, reply_port_holders=holders)
                    sockets = [row for row in holders if "error" not in row]
                    if len(sockets) > 1:
                        raise UDPFixtureError(
                            f"UDP {size}-byte reply lost: the reference's reply port {reply_port} is shared by "
                            + ", ".join(f"{row['command']} {row['family']} {row['name']}" for row in sockets)
                        ) from error
                    raise TimeoutError(
                        f"UDP {size}-byte packet did not return"
                    ) from error
                evidence("reply", peer=reply_peer, relay=relay, client=sock.getsockname(), size=len(reply), prefix=reply[:26].hex())
                if reply != header + payload:
                    raise ValueError(
                        f"UDP {size}-byte packet changed: wanted {len(header + payload)} bytes, received {len(reply)}; expected header {header.hex()}, actual prefix {reply[:20].hex()}; relay={relay}, client={sock.getsockname()}, origin={origin.getsockname()}, reply_peer={reply_peer}"
                    )
        finally:
            if control is not None:
                control.close()
            if sock is not None:
                sock.close()
            stop.set()
            if thread_started:
                thread.join(timeout=2)
            if origin is not None:
                origin.close()
            if failure.done():
                error = failure.result()
                raise UDPFixtureError(f"UDP echo fixture failed: {type(error).__name__}: {error}") from error
            if thread_started and thread.is_alive():
                raise UDPFixtureError("UDP echo fixture failed: worker did not stop")

    def run_udp_associations(self, count):
        if count == 1:
            return self.udp()
        errors = []
        with concurrent.futures.ThreadPoolExecutor(max_workers=count) as pool:
            futures = [pool.submit(self.udp) for _ in range(count)]
            for index, future in enumerate(futures):
                try:
                    future.result()
                except Exception as error:
                    errors.append((index + 1, error))
        if errors:
            detail = "; ".join(f"association {index}: {type(error).__name__}: {error}" for index, error in errors)
            fixture_error = next((error for _, error in errors if isinstance(error, UDPFixtureError)), None)
            if fixture_error is not None:
                raise UDPFixtureError("UDP association fixture failure; " + detail) from fixture_error
            if len(errors) == 1:
                raise errors[0][1]
            raise RuntimeError("UDP associations failed; " + detail)

    def verify_negative_control(self, node):
        name = NEGATIVE_CONTROLS.get(node["name"])
        control = next((candidate for candidate in self.nodes if candidate["name"] == name), None)
        if control is None or self.reference_problem(control):
            raise RuntimeError("negative test has no usable positive control: " + str(name))
        try:
            self.current_node = control
            self.select(control["name"])
            if self.request("/health") != b"protocol interop ok":
                raise ValueError("positive control content mismatch")
        finally:
            self.current_node = node
            self.select(node["name"])

    def cleanup(self):
        # One broken cleanup must not suppress the remaining resources or the evidence.
        def attempt(label, action):
            try:
                action()
            except Exception as error:
                self.results.append(dict(name="cleanup:" + label, result="FAIL", error=str(error)))

        def terminate(process):
            if process.poll() is None:
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass

        def reap(process):
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait(timeout=3)

        for process in reversed(self.processes):
            attempt(f"terminate-{process.pid}", lambda process=process: terminate(process))
        for process in self.processes:
            attempt(f"reap-{process.pid}", lambda process=process: reap(process))
        for index, log in enumerate(self.logs):
            attempt(f"log-{index}", log.close)
        for index, forwarder in enumerate(self.forwarders):
            attempt(f"forwarder-{index}", forwarder.close)
        for index, origin in enumerate(self.origins):
            attempt(f"origin-{index}-shutdown", origin.shutdown)
            attempt(f"origin-{index}-close", origin.server_close)

    def run(self):
        try:
            self.setup_xray()
            self.setup_shadowsocks()
            self.setup_plugins()
            self.setup_quic_and_anytls()
            self.setup_mihomo()
            self.setup_v2ray()
            self.setup_ssh()
            self.setup_ssr()
            self.setup_userspace_peers()
            self.setup_snell()
            self.setup_trusttunnel()
            self.setup_singbox_mux()
            self.setup_hysteria_v1()
            self.setup_juicity()
            self.setup_relays()
            if not any(not self.args.filter or re.search(self.args.filter, node["name"]) for node in self.nodes):
                raise ValueError("no cases match the filter or no references are available")
            self.wait_references()
            self.start_core()
            cases = self.nodes * getattr(self.args, "case_rounds", 1)
            for case_index, node in enumerate(cases):
                if self.args.filter and not re.search(self.args.filter, node["name"]):
                    continue
                self.current_node = node
                self.current_case_round = case_index // len(self.nodes) + 1
                started = time.monotonic()
                row = {
                    "name": node["name"],
                    "tcp": "NOT_RUN",
                    "tcp_parallel": "NOT_RUN",
                    "phase": "reference",
                    "case_round": case_index // len(self.nodes) + 1,
                    "udp": "NOT_SUPPORTED" if not node["udp"] else "NOT_RUN",
                    "udp_sizes": list(node["udp_sizes"]) if node["udp"] and not node["negative"] else [],
                    "udp_parallel": node.get("udp_parallel", 1),
                }
                if problem := self.reference_problem(node):
                    row.update(result="FAIL", error=problem)
                    self.results.append(row)
                    print(json.dumps(row), flush=True)
                    continue
                self.select(node["name"])
                if node.get("h3_origin"):
                    row["phase"] = "http3"
                    try:
                        subprocess.run(
                            [
                                str(self.args.tools / "protocol-peer"),
                                "-mode",
                                "h3-client",
                                "-socks",
                                f"127.0.0.1:{self.socks_port}",
                                "-target",
                                f"127.0.0.1:{node['h3_origin']}",
                                "-cert",
                                str(self.ca),
                            ],
                            check=True,
                            capture_output=True,
                            timeout=40,
                        )
                        row.update(
                            tcp="NOT_APPLICABLE", udp="HTTP3_PASS", result="PASS"
                        )
                    except Exception as error:
                        row.update(result="FAIL", error=str(error))
                    row["seconds"] = round(time.monotonic() - started, 2)
                    self.results.append(row)
                    print(json.dumps(row), flush=True)
                    continue
                try:
                    if node["negative"]:
                        row["phase"] = "negative_control"
                        # An unavailable server or broken fixture is not evidence
                        # that credentials were refused. Verify its valid path now.
                        self.verify_negative_control(node)
                        row["positive_control"] = NEGATIVE_CONTROLS[node["name"]]
                        try:
                            self.request("/health")
                        except (
                            OSError,
                            ValueError,
                            EOFError,
                            http.client.HTTPException,
                        ):
                            if problem := self.reference_problem(node):
                                raise RuntimeError("reference failed during negative check: " + problem)
                            row.update(
                                result="PASS",
                                tcp="REFUSED_AS_EXPECTED",
                                udp="NOT_APPLICABLE",
                            )
                        else:
                            raise ValueError(
                                "invalid credentials or certificate unexpectedly accepted"
                            )
                    else:
                        row["phase"] = "sequential_tcp"
                        for _ in range(2):
                            if node.get("round_delay"):
                                time.sleep(node["round_delay"])
                            if self.request("/data") != PAYLOAD:
                                raise ValueError("download content mismatch")
                            if (
                                self.request("/upload", PAYLOAD)
                                != hashlib.sha256(PAYLOAD).hexdigest().encode()
                            ):
                                raise ValueError("upload content mismatch")
                        row["tcp"] = "PASS"
                        row["phase"] = "parallel_tcp"
                        with concurrent.futures.ThreadPoolExecutor(
                            max_workers=4
                        ) as pool:
                            responses = list(
                                pool.map(lambda _: self.request("/parallel"), range(4))
                            )
                        if responses != [b"protocol interop ok"] * 4:
                            raise ValueError("concurrent stream content mismatch")
                        row["tcp_parallel"] = "PASS"
                        if node["udp"]:
                            row["phase"] = "udp"
                            for association in range(getattr(self.args, "udp_rounds", 1)):
                                self.run_udp_associations(node.get("udp_parallel", 1))
                                if getattr(self.args, "udp_rounds", 1) > 1:
                                    print(json.dumps(dict(name=node["name"], udp_association=association + 1,
                                                          result="UDP_PROBE_PASS")), flush=True)
                            row["udp"] = "PASS"
                        row["result"] = "PASS"
                except Exception as error:
                    row.update(result="FAIL", error=str(error))
                    if isinstance(error, UDPFixtureError):
                        row["failure_kind"] = "fixture"
                    Origin.barrier.reset()
                row["seconds"] = round(time.monotonic() - started, 2)
                self.results.append(row)
                print(json.dumps(row), flush=True)
        except Exception as error:
            self.results.append(dict(name="suite", result="FAIL", error=str(error)))
        finally:
            for missing in sorted(set(self.missing)):
                self.results.append({"name": missing, "result": "MISSING_REFERENCE"})
            try:
                self.cleanup()
            except Exception as error:
                self.results.append(dict(name="cleanup", result="FAIL", error=str(error)))
            finally:
                (self.root / "results.json").write_text(json.dumps(self.results, indent=2))
        return 1 if any(r["result"] == "FAIL" for r in self.results) else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--core", required=True, type=Path)
    parser.add_argument("--tools", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--core-log", default="sluice=info,sluice::vision=debug,sluice::masque=debug",
                        help="Rust log filter for isolated core diagnostics")
    parser.add_argument("--udp-rounds", type=int, default=1,
                        help="Fresh UDP associations per positive case (use --filter for stress checks)")
    parser.add_argument("--case-rounds", type=int, default=1,
                        help="Repeat filtered cases against the same references and core; retain every result")
    parser.add_argument(
        "--filter",
        default="",
        help="Run matching cases; references still stay isolated",
    )
    parser.add_argument(
        "--ssr-source", type=Path, help="Pinned original ShadowsocksR source checkout"
    )
    parser.add_argument(
        "--ssr-libcrypto", type=Path,
        help="Explicit OpenSSL shared library for the original SSR loader (needed on macOS)",
    )
    parser.add_argument(
        "--ssr-libsodium", type=Path,
        help="Explicit libsodium shared library for the original SSR ChaCha20 reference",
    )
    args = parser.parse_args()
    if not 1 <= args.udp_rounds <= 10000:
        parser.error("--udp-rounds must be between 1 and 10000")
    if not 1 <= args.case_rounds <= 1000:
        parser.error("--case-rounds must be between 1 and 1000")
    for name in ("ssr_libcrypto", "ssr_libsodium"):
        path = getattr(args, name)
        if path is not None:
            path = path.resolve(strict=True)
            if not path.is_file():
                parser.error("--" + name.replace("_", "-") + " must be a shared-library file")
            setattr(args, name, path)
    if not ssl.HAS_TLSv1_3:
        parser.error("protocol verification requires a Python runtime with TLS 1.3 support")
    return Suite(args).run()


if __name__ == "__main__":
    raise SystemExit(main())
