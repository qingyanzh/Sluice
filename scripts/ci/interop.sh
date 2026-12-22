#!/bin/bash
# Interop test against real servers on a proxy-free machine: Shadowsocks (ssserver), VMess /
# VLESS / Trojan incl. WebSocket, gRPC, XHTTP (Xray), Hysteria2 and Hysteria v1 (official servers). For each node it checks
# HTTPS, a 10 MB download, UDP DNS (public targets) and full-cone UDP (two local ports on one
# association) through Sluice's SOCKS5 inbound, then the control API (scripts/ci/api_check.py).
# Shadowsocks plugins (obfs-server, v2ray-plugin), ShadowTLS v3 (sing-box), ShadowsocksR (original Python server) and legacy VMess (v2fly's v2ray, alterId > 0) too.
# Needs: ssserver, obfs-server, v2ray-plugin, v2ray, xray, hysteria, hysteria1 (v1, install-hysteria1.sh) on PATH and a built ./target/release/sluice.
set -u
cd "$(dirname "$0")/../.."
source scripts/ci/api_auth.sh
work=$(mktemp -d)
pf_token=""
# The port-hopping case loads its own pf rules: afterwards the system's rules come back and the
# pf reference taken for the test is released (pf stays on only if something else enabled it).
restore_pf() {
    [ -n "$pf_token" ] || return 0
    sudo pfctl -f /etc/pf.conf 2>/dev/null || true
    sudo pfctl -X "$pf_token" 2>/dev/null || true
}
trap 'kill $(jobs -p) 2>/dev/null; wait 2>/dev/null; restore_pf; rm -rf "$work"' EXIT
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY no_proxy

uuid=b831381d-6324-4d53-ad4f-8cda48b30811
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 1 \
    -subj "/CN=test.local" -addext "subjectAltName=DNS:test.local" 2>/dev/null
tls="\"security\":\"tls\",\"tlsSettings\":{\"certificates\":[{\"certificateFile\":\"$work/cert.pem\",\"keyFile\":\"$work/key.pem\"}]}"
keys=$(xray x25519)
reality_priv=$(echo "$keys" | awk -F': ' '/^Private ?[Kk]ey/{print $2}')
reality_pub=$(echo "$keys" | awk -F': ' '/Public ?[Kk]ey/{print $2}')
wrong_pub=$(xray x25519 | awk -F': ' '/Public ?[Kk]ey/{print $2}')
reality="\"security\":\"reality\",\"realitySettings\":{\"dest\":\"www.apple.com:443\",\"serverNames\":[\"www.apple.com\"],\"privateKey\":\"$reality_priv\",\"shortIds\":[\"0123abcd\"]}"
ws='"network":"ws","wsSettings":{"path":"/ray"}'
grpc='"network":"grpc","grpcSettings":{"serviceName":"gun"}'
xhttp='"network":"xhttp","xhttpSettings":{"path":"/xh"}'
# Xray 26.10+ blocks private destinations by default; the full-cone check uses loopback.
cat > "$work/xray.json" <<EOF
{"log":{"loglevel":"warning"},
"inbounds":[
 {"listen":"127.0.0.1","port":19001,"protocol":"vmess","settings":{"clients":[{"id":"$uuid"}]}},
 {"listen":"127.0.0.1","port":19002,"protocol":"vless","settings":{"clients":[{"id":"$uuid"}],"decryption":"none"}},
 {"listen":"127.0.0.1","port":19003,"protocol":"trojan","settings":{"clients":[{"password":"tj"}]},"streamSettings":{$tls}},
 {"listen":"127.0.0.1","port":19004,"protocol":"vmess","settings":{"clients":[{"id":"$uuid"}]},"streamSettings":{$ws,$tls}},
 {"listen":"127.0.0.1","port":19005,"protocol":"vless","settings":{"clients":[{"id":"$uuid"}],"decryption":"none"},"streamSettings":{$ws}},
 {"listen":"127.0.0.1","port":19006,"protocol":"vless","settings":{"clients":[{"id":"$uuid"}],"decryption":"none"},"streamSettings":{$grpc,$tls}},
 {"listen":"127.0.0.1","port":19007,"protocol":"vmess","settings":{"clients":[{"id":"$uuid"}]},"streamSettings":{$grpc}},
 {"listen":"127.0.0.1","port":19008,"protocol":"vless","settings":{"clients":[{"id":"$uuid"}],"decryption":"none"},"streamSettings":{"network":"tcp",$reality}},
 {"listen":"127.0.0.1","port":19009,"protocol":"vless","settings":{"clients":[{"id":"$uuid","flow":"xtls-rprx-vision"}],"decryption":"none"},"streamSettings":{"network":"tcp",$reality}},
 {"listen":"127.0.0.1","port":19010,"protocol":"vless","settings":{"clients":[{"id":"$uuid","flow":"xtls-rprx-vision"}],"decryption":"none"},"streamSettings":{"network":"tcp",$tls}},
 {"listen":"127.0.0.1","port":19011,"protocol":"vless","settings":{"clients":[{"id":"$uuid"}],"decryption":"none"},"streamSettings":{$xhttp,$tls}},
 {"listen":"127.0.0.1","port":19012,"protocol":"vless","settings":{"clients":[{"id":"$uuid"}],"decryption":"none"},"streamSettings":{$xhttp,$reality}},
 {"listen":"127.0.0.1","port":19014,"protocol":"vless","settings":{"clients":[{"id":"$uuid"}],"decryption":"none"},"streamSettings":{"network":"httpupgrade","httpupgradeSettings":{"path":"/up"}}}],
"outbounds":[{"protocol":"freedom","settings":{"finalRules":[{"action":"allow","ip":["127.0.0.0/8"]}]}}]}
EOF
# Xray dropped legacy VMess; v2fly still has it behind V2RAY_VMESS_AEAD_FORCED=false.
cat > "$work/v2ray.json" <<EOF
{"log":{"loglevel":"warning"},
"inbounds":[{"listen":"127.0.0.1","port":19013,"protocol":"vmess","settings":{"clients":[{"id":"$uuid","alterId":4}]}}],
"outbounds":[{"protocol":"freedom"}]}
EOF
cat > "$work/hy.yaml" <<EOF
listen: 127.0.0.1:19443
tls:
  cert: $work/cert.pem
  key: $work/key.pem
auth:
  type: password
  password: hy
EOF
cat > "$work/hy-obfs.yaml" <<EOF
listen: 127.0.0.1:19444
tls:
  cert: $work/cert.pem
  key: $work/key.pem
auth:
  type: password
  password: hy
obfs:
  type: salamander
  salamander:
    password: obfs-secret
EOF
cat > "$work/sluice.conf" <<EOF
[General]
socks5-listen = 127.0.0.1:16153
api-listen = 127.0.0.1:16170
[Proxy]
SS-AES256 = ss, 127.0.0.1, 18388, encrypt-method=aes-256-gcm, password=ss
SS-CHACHA = ss, 127.0.0.1, 18389, encrypt-method=chacha20-ietf-poly1305, password=ss
VMess = vmess, 127.0.0.1, 19001, username=$uuid
VLESS = vless, 127.0.0.1, 19002, uuid=$uuid
Trojan-TLS = trojan, 127.0.0.1, 19003, password=tj, sni=test.local, skip-cert-verify=true
VMess-WS-TLS = vmess, 127.0.0.1, 19004, username=$uuid, tls=true, sni=test.local, skip-cert-verify=true, ws=true, ws-path=/ray
VLESS-WS = vless, 127.0.0.1, 19005, uuid=$uuid, ws=true, ws-path=/ray
Hysteria2 = hysteria2, 127.0.0.1, 19443, password=hy, sni=test.local, skip-cert-verify=true
VLESS-gRPC-TLS = vless, 127.0.0.1, 19006, uuid=$uuid, tls=true, sni=test.local, skip-cert-verify=true, grpc=true, grpc-service-name=gun
VMess-gRPC = vmess, 127.0.0.1, 19007, username=$uuid, grpc=true, grpc-service-name=gun
VLESS-REALITY = vless, 127.0.0.1, 19008, uuid=$uuid, sni=www.apple.com, reality-public-key=$reality_pub, reality-short-id=0123abcd
VLESS-REALITY-Vision = vless, 127.0.0.1, 19009, uuid=$uuid, sni=www.apple.com, reality-public-key=$reality_pub, reality-short-id=0123abcd, flow=xtls-rprx-vision
VLESS-TLS-Vision = vless, 127.0.0.1, 19010, uuid=$uuid, tls=true, sni=test.local, skip-cert-verify=true, flow=xtls-rprx-vision
VLESS-XHTTP-TLS = vless, 127.0.0.1, 19011, uuid=$uuid, tls=true, sni=test.local, skip-cert-verify=true, xhttp=true, xhttp-path=/xh
VLESS-XHTTP-StreamUp = vless, 127.0.0.1, 19011, uuid=$uuid, tls=true, sni=test.local, skip-cert-verify=true, xhttp=true, xhttp-path=/xh, xhttp-mode=stream-up
VLESS-XHTTP-REALITY = vless, 127.0.0.1, 19012, uuid=$uuid, sni=www.apple.com, reality-public-key=$reality_pub, reality-short-id=0123abcd, xhttp=true, xhttp-path=/xh
REALITY-WrongKey = vless, 127.0.0.1, 19008, uuid=$uuid, sni=www.apple.com, reality-public-key=$wrong_pub, reality-short-id=0123abcd
Hy2-Obfs = hysteria2, 127.0.0.1, 19444, password=hy, sni=test.local, skip-cert-verify=true, obfs=salamander, obfs-password=obfs-secret
Hy2-Hopping = hysteria2, 127.0.0.1, 19450, password=hy, sni=test.local, skip-cert-verify=true, obfs=salamander, obfs-password=obfs-secret, port-hopping=19450-19459, port-hopping-interval=1
SS-Obfs-HTTP = ss, 127.0.0.1, 18390, encrypt-method=aes-256-gcm, password=ss, obfs=http, obfs-host=www.bing.com
SS-Obfs-TLS = ss, 127.0.0.1, 18391, encrypt-method=aes-256-gcm, password=ss, obfs=tls, obfs-host=www.bing.com
SS-V2rayPlugin = ss, 127.0.0.1, 18392, encrypt-method=aes-256-gcm, password=ss, plugin=v2ray-plugin, plugin-opts=host=cdn.example;path=/v2
VMess-Legacy = vmess, 127.0.0.1, 19013, username=$uuid, alter-id=4
VLESS-HTTPUpgrade = vless, 127.0.0.1, 19014, uuid=$uuid, http-upgrade=true, ws-path=/up
[Proxy Group]
P = select, DIRECT, SS-AES256, SS-CHACHA, VMess, VLESS, Trojan-TLS, VMess-WS-TLS, VLESS-WS, VLESS-gRPC-TLS, VMess-gRPC, VLESS-REALITY, VLESS-REALITY-Vision, VLESS-TLS-Vision, VLESS-XHTTP-TLS, VLESS-XHTTP-StreamUp, VLESS-XHTTP-REALITY, REALITY-WrongKey, Hysteria2, Hy2-Obfs, Hy2-Hopping, SS-Obfs-HTTP, SS-Obfs-TLS, SS-V2rayPlugin, VMess-Legacy, VLESS-HTTPUpgrade
[Rule]
FINAL,P
EOF

# Hysteria v1: plain and xplus-obfuscated, with the same certificate.
cat > "$work/hy1.json" <<EOF
{"listen":"127.0.0.1:19470","cert":"$work/cert.pem","key":"$work/key.pem","auth":{"mode":"password","config":{"password":"hy1-auth"}},"up_mbps":500,"down_mbps":500}
EOF
cat > "$work/hy1-obfs.json" <<EOF
{"listen":"127.0.0.1:19472","cert":"$work/cert.pem","key":"$work/key.pem","obfs":"hy1-mask","auth":{"mode":"password","config":{"password":"hy1-auth"}},"up_mbps":500,"down_mbps":500}
EOF
python3 - "$work/sluice.conf" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
nodes = ("Hysteria1 = hysteria, 127.0.0.1, 19470, auth=hy1-auth, up=100, down=200, sni=test.local, skip-cert-verify=true\n"
         "Hy1-Obfs = hysteria, 127.0.0.1, 19472, auth=hy1-auth, up=100, down=200, sni=test.local, skip-cert-verify=true, obfs=hy1-mask\n")
text = path.read_text().replace("[Proxy Group]\n", nodes + "[Proxy Group]\n", 1)
lines = text.splitlines()
for i, line in enumerate(lines):
    if line.startswith("P = select,"):
        lines[i] = line + ", Hysteria1, Hy1-Obfs"
path.write_text("\n".join(lines) + "\n")
PY

# AnyTLS uses the same certificate and checks as the other interop servers. Extend
# the generated config here so the existing node list stays independent.
cat > "$work/anytls.json" <<EOF
{"log":{"level":"warn"},
 "inbounds":[{"type":"anytls","listen":"127.0.0.1","listen_port":19460,
   "users":[{"password":"anytls-ci"}],
   "tls":{"enabled":true,"certificate_path":"$work/cert.pem","key_path":"$work/key.pem"}}],
 "outbounds":[{"type":"direct"}]}
EOF
python3 - "$work/sluice.conf" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
text = text.replace("[Proxy Group]\n", "AnyTLS = anytls, 127.0.0.1, 19460, password=anytls-ci, sni=test.local, skip-cert-verify=true, udp=true\n[Proxy Group]\n", 1)
lines = text.splitlines()
for i, line in enumerate(lines):
    if line.startswith("P = select,"):
        lines[i] = line + ", AnyTLS"
path.write_text("\n".join(lines) + "\n")
PY
sing-box run -c "$work/anytls.json" > "$work/anytls.log" 2>&1 &

# ShadowTLS v3 (sing-box, strict mode) in front of a Shadowsocks inbound. The handshake
# server is a real site, so the TLS 1.3 handshake is genuine. TCP only: no UDP checks.
cat > "$work/shadowtls.json" <<EOF
{"log":{"level":"warn"},
 "inbounds":[
  {"type":"shadowtls","listen":"127.0.0.1","listen_port":19470,"version":3,"strict_mode":true,
   "users":[{"password":"stls-ci"}],"handshake":{"server":"www.apple.com","server_port":443},"detour":"ss-in"},
  {"type":"shadowsocks","tag":"ss-in","listen":"127.0.0.1","listen_port":19471,"method":"aes-256-gcm","password":"ss"}],
 "outbounds":[{"type":"direct"}]}
EOF
python3 - "$work/sluice.conf" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
nodes = ("SS-ShadowTLS = ss, 127.0.0.1, 19470, encrypt-method=aes-256-gcm, password=ss, shadow-tls-password=stls-ci, shadow-tls-sni=www.apple.com, shadow-tls-version=3\n"
         "ShadowTLS-WrongPw = ss, 127.0.0.1, 19470, encrypt-method=aes-256-gcm, password=ss, shadow-tls-password=wrong, shadow-tls-sni=www.apple.com\n")
text = path.read_text().replace("[Proxy Group]\n", nodes + "[Proxy Group]\n", 1)
lines = text.splitlines()
for i, line in enumerate(lines):
    if line.startswith("P = select,"):
        lines[i] = line + ", SS-ShadowTLS, ShadowTLS-WrongPw"
path.write_text("\n".join(lines) + "\n")
PY
sing-box run -c "$work/shadowtls.json" > "$work/shadowtls.log" 2>&1 &

# ShadowsocksR: the original Python server (akkariiin/dev, Python 3 and OpenSSL 3 ready),
# pinned. One server per protocol, each with a different obfs and cipher. TCP only.
ssr_commit=b365980a82d7309f4ed368c6bd958ee080cdd37b
git clone -q https://github.com/shadowsocksrr/shadowsocksr.git "$work/ssr-src" && git -C "$work/ssr-src" checkout -q $ssr_commit
export DYLD_LIBRARY_PATH="$(brew --prefix openssl@3)/lib${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
# RC4 (rc4-md5, and auth_chain_a's own cipher) lives in OpenSSL 3's legacy provider.
cat > "$work/openssl-legacy.cnf" <<'CNF'
openssl_conf = openssl_init
[openssl_init]
providers = provider_sect
[provider_sect]
default = default_sect
legacy = legacy_sect
[default_sect]
activate = 1
[legacy_sect]
activate = 1
CNF
ssr_nodes=""
ssr_names=""
while read -r name port method protocol obfs; do
    OPENSSL_CONF="$work/openssl-legacy.cnf" python3 "$work/ssr-src/shadowsocks/server.py" -s 127.0.0.1 -p "$port" -k ssr-ci -m "$method" -O "$protocol" -o "$obfs" \
        > "$work/ssr-$name.log" 2>&1 &
    ssr_nodes+="$name = ssr, 127.0.0.1, $port, encrypt-method=$method, password=ssr-ci, protocol=$protocol, obfs=$obfs, obfs-param=cdn.example\n"
    ssr_names+=", $name"
done <<'NODES'
SSR-Origin 19480 aes-256-cfb origin plain
SSR-AES128MD5 19481 aes-128-ctr auth_aes128_md5 http_simple
SSR-AES128SHA1 19482 rc4-md5 auth_aes128_sha1 http_post
SSR-ChainA 19483 aes-256-cfb auth_chain_a tls1.2_ticket_auth
SSR-ChainB 19484 chacha20-ietf auth_chain_b http_simple
NODES

# Shadowsocks 2022 (shadowsocks-rust, one key each), multi-user identity headers (Xray:
# shadowsocks-rust 1.25 does not apply its user list to UDP) and a legacy stream cipher.
k16=$(openssl rand -base64 16); k32=$(openssl rand -base64 32); c32=$(openssl rand -base64 32)
ik=$(openssl rand -base64 32); uk=$(openssl rand -base64 32)
ssserver -U -s 127.0.0.1:19490 -m 2022-blake3-aes-128-gcm -k "$k16" > "$work/ss22-a128.log" 2>&1 &
ssserver -U -s 127.0.0.1:19491 -m 2022-blake3-aes-256-gcm -k "$k32" > "$work/ss22-a256.log" 2>&1 &
ssserver -U -s 127.0.0.1:19492 -m 2022-blake3-chacha20-poly1305 -k "$c32" > "$work/ss22-c20.log" 2>&1 &
ssserver -U -s 127.0.0.1:19493 -m aes-256-cfb -k ss-ci > "$work/ss-cfb.log" 2>&1 &
cat > "$work/xray-ss22.json" <<EOF
{"log":{"loglevel":"warning"},
 "inbounds":[{"listen":"127.0.0.1","port":19494,"protocol":"shadowsocks","settings":{"method":"2022-blake3-aes-256-gcm","password":"$ik","clients":[{"password":"$uk","email":"ci@sluice"}],"network":"tcp,udp"}}],
 "outbounds":[{"protocol":"freedom"}]}
EOF
xray run -c "$work/xray-ss22.json" > "$work/xray-ss22.log" 2>&1 &
ss_nodes="SS22-A128 = ss, 127.0.0.1, 19490, encrypt-method=2022-blake3-aes-128-gcm, password=$k16\n"
ss_nodes+="SS22-A256 = ss, 127.0.0.1, 19491, encrypt-method=2022-blake3-aes-256-gcm, password=$k32\n"
ss_nodes+="SS22-C20 = ss, 127.0.0.1, 19492, encrypt-method=2022-blake3-chacha20-poly1305, password=$c32\n"
ss_nodes+="SS22-Multi = ss, 127.0.0.1, 19494, encrypt-method=2022-blake3-aes-256-gcm, password=$ik:$uk\n"
ss_nodes+="SS-CFB = ss, 127.0.0.1, 19493, encrypt-method=aes-256-cfb, password=ss-ci\n"
ssr_nodes+="$ss_nodes"
ssr_names+=", SS22-A128, SS22-A256, SS22-C20, SS22-Multi, SS-CFB"
python3 - "$work/sluice.conf" "$ssr_nodes" "$ssr_names" <<'PY'
from pathlib import Path
import sys

path, nodes, names = Path(sys.argv[1]), sys.argv[2].replace("\\n", "\n"), sys.argv[3]
text = path.read_text().replace("[Proxy Group]\n", nodes + "[Proxy Group]\n", 1)
lines = text.splitlines()
for i, line in enumerate(lines):
    if line.startswith("P = select,"):
        lines[i] = line + names
path.write_text("\n".join(lines) + "\n")
PY

# Reference and mihomo deliberately publish different non-default schemes. Each
# Sluice node must receive UpdatePaddingScheme before its second traffic round.
anytls_logs() {
    local file
    for file in anytls anytls-go anytls-mihomo anytls-origin sluice; do
        echo "== $file log"
        tail -100 "$work/$file.log" 2>/dev/null || true
    done
    mkdir -p ci-logs
    cp "$work"/*.log ci-logs/ 2>/dev/null || true
}
cat > "$work/anytls-padding.txt" <<'EOF'
stop=4
0=12-12
1=180-220
2=300-400,c,500-600
3=80-120
EOF
anytls-server -l 127.0.0.1:19461 -p anytls-ci -padding-scheme "$work/anytls-padding.txt" > "$work/anytls-go.log" 2>&1 &
mkdir -p "$work/mihomo"
# Mihomo restricts certificate paths to its home directory (the -d argument).
cp "$work/cert.pem" "$work/key.pem" "$work/mihomo/"
cat > "$work/mihomo.yaml" <<EOF
mode: rule
log-level: debug
listeners:
  - name: anytls-ci
    type: anytls
    listen: 127.0.0.1
    port: 19462
    users:
      ci: anytls-ci
    certificate: cert.pem
    private-key: key.pem
    padding-scheme: |
      stop=5
      0=24-24
      1=200-250
      2=400-500,c,600-700
      3=100-150
      4=80-100
rules:
  - MATCH,DIRECT
EOF
if ! mihomo -t -d "$work/mihomo" -f "$work/mihomo.yaml" > "$work/anytls-mihomo.log" 2>&1; then
    anytls_logs
    exit 1
fi
mihomo -d "$work/mihomo" -f "$work/mihomo.yaml" >> "$work/anytls-mihomo.log" 2>&1 &
python3 -u scripts/ci/anytls_origin.py > "$work/anytls-origin.log" 2>&1 &
python3 - "$work/sluice.conf" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
nodes = []
for server, port in [("SingBox", 19460), ("Go", 19461), ("Mihomo", 19462)]:
    for fingerprint in ["", ", client-fingerprint=chrome"]:
        name = f"AnyTLS-{server}" + ("-Chrome" if fingerprint else "")
        nodes.append((name, f"{name} = anytls, 127.0.0.1, {port}, password=anytls-ci, sni=test.local, skip-cert-verify=true, udp=true{fingerprint}"))
text = path.read_text().replace("[Proxy Group]\n", "\n".join(line for _, line in nodes) + "\n[Proxy Group]\n", 1)
lines = text.splitlines()
for i, line in enumerate(lines):
    if line.startswith("P = select,"):
        lines[i] += ", " + ", ".join(name for name, _ in nodes)
path.write_text("\n".join(lines) + "\n")
PY
if ! python3 - <<'PY'
import socket
import time

for port in (19460, 19461, 19462, 19463):
    for attempt in range(60):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.5):
                break
        except OSError:
            time.sleep(0.25)
    else:
        raise SystemExit(f"AnyTLS interop listener {port} did not start")
PY
then
    anytls_logs
    exit 1
fi

ssserver -s 127.0.0.1:18388 -m aes-256-gcm -k ss -U > "$work/ss1.log" 2>&1 &
ssserver -s 127.0.0.1:18389 -m chacha20-ietf-poly1305 -k ss -U > "$work/ss2.log" 2>&1 &
# Plugin nodes: the plugin server takes TCP, a UDP-only ssserver the same port (as ss-server does).
obfs-server -s 127.0.0.1 -p 18390 --obfs http -r 127.0.0.1:18388 > "$work/obfs-http.log" 2>&1 &
obfs-server -s 127.0.0.1 -p 18391 --obfs tls -r 127.0.0.1:18388 > "$work/obfs-tls.log" 2>&1 &
SS_REMOTE_HOST=127.0.0.1 SS_REMOTE_PORT=18392 SS_LOCAL_HOST=127.0.0.1 SS_LOCAL_PORT=18388 SS_PLUGIN_OPTIONS="server;path=/v2" \
    v2ray-plugin > "$work/v2ray-plugin.log" 2>&1 &
for p in 18390 18391 18392; do ssserver -s 127.0.0.1:$p -m aes-256-gcm -k ss -u > "$work/ss-udp-$p.log" 2>&1 & done
V2RAY_VMESS_AEAD_FORCED=false v2ray run -c "$work/v2ray.json" > "$work/v2ray.log" 2>&1 &
xray run -c "$work/xray.json" > "$work/xray.log" 2>&1 &
hysteria server -c "$work/hy.yaml" > "$work/hy.log" 2>&1 &
hysteria server -c "$work/hy-obfs.yaml" > "$work/hy-obfs.log" 2>&1 &
hysteria1 server -c "$work/hy1.json" > "$work/hy1.log" 2>&1 &
hysteria1 server -c "$work/hy1-obfs.json" > "$work/hy1-obfs.log" 2>&1 &
# Port hopping, as a real server deploys it: pf redirects the whole range to one listener.
pf_out=$(echo "rdr pass on lo0 inet proto udp from any to 127.0.0.1 port 19450:19459 -> 127.0.0.1 port 19444" | sudo pfctl -Ef - 2>&1)
echo "$pf_out" | grep -v ALTQ || true
pf_token=$(echo "$pf_out" | awk -F': ' '/^Token/{print $2; exit}')
cat > "$work/xray-client.json" <<EOF
{"log":{"loglevel":"warning"},
"inbounds":[{"listen":"127.0.0.1","port":10808,"protocol":"socks","settings":{"udp":true}}],
"outbounds":[{"protocol":"vless","settings":{"vnext":[{"address":"127.0.0.1","port":19008,"users":[{"id":"$uuid","encryption":"none"}]}]},
 "streamSettings":{"network":"tcp","security":"reality","realitySettings":{"serverName":"www.apple.com","fingerprint":"chrome","publicKey":"$reality_pub","shortId":"0123abcd"}}}]}
EOF
xray run -c "$work/xray-client.json" > "$work/xray-client.log" 2>&1 &
sleep 2
RUST_LOG=sluice=info,sluice::proxy::vision=debug,sluice::transport=debug,sluice::proxy::udphop=debug ./target/release/sluice run "$work/sluice.conf" > "$work/sluice.log" 2>&1 &
for _ in $(seq 20); do curl -s -o /dev/null http://127.0.0.1:16170/v1/policies && break; sleep 0.5; done

# Xray's own REALITY client and Sluice against the same server: Sluice must do as well
# (if both fail, the target site is at fault, not the client).
api_curl 16170 -s -X POST "http://127.0.0.1:16170/v1/policies/P?select=VLESS-REALITY" > /dev/null
reality_ok() { # socks port -> successes out of 20
    local ok=0
    for _ in $(seq 20); do
        [ "$(curl -s -m 10 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:$1 https://example.com/)" = 200 ] && ok=$((ok + 1))
    done
    echo $ok
}
xray_ok=$(reality_ok 10808)
sluice_ok=$(reality_ok 16153)
control_fail=0
[ "$sluice_ok" -lt "$xray_ok" ] && control_fail=1
echo "REALITY control: xray $xray_ok/20, sluice $sluice_ok/20 $([ $control_fail = 0 ] && echo PASS || echo FAIL)"

# Ten million bytes through the node chosen now: how many came. The first source refuses an address
# that has asked for some 300 MB (every node after that got one byte, 12-22); then the second.
ten_mb() {
    local got
    got=$(curl -s -m 60 -o /dev/null -w '%{http_code} %{size_download}' --socks5-hostname 127.0.0.1:16153 \
        'https://speed.cloudflare.com/__down?bytes=10000000')
    if [ "${got%% *}" != 200 ] && [ "${got%% *}" != 000 ]; then
        echo "speed.cloudflare.com answered ${got%% *}; trying cachefly" >&2
        got=$(curl -s -m 60 -r 0-9999999 -o /dev/null -w '%{http_code} %{size_download}' --socks5-hostname 127.0.0.1:16153 \
            'https://cachefly.cachefly.net/10mb.test')
    fi
    echo "${got##* }"
}

fails=$control_fail
printf '%-20s %-6s %-12s %s / %s\n' NODE HTTPS DOWNLOAD UDP CONE
for node in DIRECT SS-AES256 SS-CHACHA VMess VLESS Trojan-TLS VMess-WS-TLS VLESS-WS VLESS-gRPC-TLS VMess-gRPC VLESS-REALITY VLESS-REALITY-Vision VLESS-TLS-Vision VLESS-XHTTP-TLS VLESS-XHTTP-StreamUp VLESS-XHTTP-REALITY Hysteria2 Hy2-Obfs Hy2-Hopping Hysteria1 Hy1-Obfs SS-Obfs-HTTP SS-Obfs-TLS SS-V2rayPlugin VMess-Legacy VLESS-HTTPUpgrade; do
    log_start=$(wc -l < "$work/sluice.log")
    # A rejected selection would leave the previous node in charge and test that one instead.
    selected=$(api_curl 16170 -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:16170/v1/policies/P?select=$node")
    https=$(curl -s -m 15 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:16153 https://example.com/)
    size=$(ten_mb)
    udp=$(python3 -I scripts/ci/udp_dns_check.py 16153 8.8.8.8,1.1.1.1 2>&1 | tail -1)
    cone=$(python3 -I scripts/ci/udp_fullcone_check.py 16153 2>&1 | tail -1)
    # v2fly's Mux has no XUDP, so its UDP sessions are not full-cone: nothing Sluice can fix.
    [ "$node" = VMess-Legacy ] && cone="full-cone ok (n/a: v2fly server, $cone)"
    ok=yes
    [ "$selected" = 200 ] || { ok=no; echo "selecting $node failed (HTTP $selected)"; }
    [ "$https" = 200 ] || ok=no
    [ "$size" = 10000000 ] || ok=no
    [[ "$udp" == "replies 23/23"* ]] || ok=no
    [[ "$cone" == "full-cone ok"* ]] || ok=no
    if [ "$node" = Hy2-Hopping ]; then
        # The connection must live through real hops (interval 1s): keep it busy for ~5s.
        for _ in $(seq 5); do
            sleep 1
            [ "$(curl -s -m 10 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:16153 https://example.com/)" = 200 ] || ok=no
        done
        hops=$(tail -n +$((log_start + 1)) "$work/sluice.log" | grep -c "hysteria2 port hop")
        conns=$(tail -n +$((log_start + 1)) "$work/sluice.log" | grep -c "hysteria2 connected")
        [ "$hops" -ge 2 ] && [ "$conns" = 1 ] || ok=no
        echo "Hy2-Hopping: $hops hops on $conns QUIC connection(s)"
    fi
    [ $ok = yes ] || fails=$((fails + 1))
    printf '%-20s %-6s %-12s %s / %s %s\n' "$node" "$https" "$size" "$udp" "$cone" "$([ $ok = yes ] && echo PASS || echo FAIL)"
done

# Exercise AnyTLS separately with the same HTTPS, 10 MB and UDP checks above.
for node in AnyTLS; do
    api_curl 16170 -s -X POST "http://127.0.0.1:16170/v1/policies/P?select=$node" > /dev/null
    https=$(curl -s -m 15 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:16153 https://example.com/)
    size=$(ten_mb)
    udp=$(python3 -I scripts/ci/udp_dns_check.py 16153 8.8.8.8,1.1.1.1 2>&1 | tail -1)
    cone=$(python3 -I scripts/ci/udp_fullcone_check.py 16153 2>&1 | tail -1)
    ok=yes
    [ "$https" = 200 ] || ok=no
    [ "$size" = 10000000 ] || ok=no
    [[ "$udp" == "replies 23/23"* ]] || ok=no
    [[ "$cone" == "full-cone ok"* ]] || ok=no
    [ $ok = yes ] || fails=$((fails + 1))
    printf '%-20s %-6s %-12s %s / %s %s\n' "$node" "$https" "$size" "$udp" "$cone" "$([ $ok = yes ] && echo PASS || echo FAIL)"
done

# Every implementation/profile runs twice. The local origin's reusable eight-party
# barrier fails the requests unless all eight proxy streams are live together.
for node in AnyTLS-SingBox AnyTLS-SingBox-Chrome AnyTLS-Go AnyTLS-Go-Chrome AnyTLS-Mihomo AnyTLS-Mihomo-Chrome; do
    api_curl 16170 -fsS -X POST "http://127.0.0.1:16170/v1/policies/P?select=$node" > /dev/null || { anytls_logs; exit 1; }
    updates_before=$(grep -c 'AnyTLS padding scheme updated:' "$work/sluice.log" || true)
    for round in 1 2; do
        ok=yes
        fetch=$(curl -fsS -m 15 --noproxy '' --socks5-hostname 127.0.0.1:16153 http://127.0.0.1:19463/fetch) || ok=no
        [ "$fetch" = 'AnyTLS interop ok' ] || ok=no
        size=$(curl -fsS -m 60 -o /dev/null -w '%{size_download}' --noproxy '' \
            --socks5-hostname 127.0.0.1:16153 http://127.0.0.1:19463/download) || ok=no
        [ "$size" = 10000000 ] || ok=no
        pids=()
        for stream in $(seq 8); do
            curl -fsS -m 45 --noproxy '' --socks5-hostname 127.0.0.1:16153 \
                http://127.0.0.1:19463/parallel > "$work/anytls-parallel-$stream.txt" 2>> "$work/anytls-origin.log" &
            pids+=("$!")
        done
        for pid in "${pids[@]}"; do wait "$pid" || ok=no; done
        for stream in $(seq 8); do
            [ "$(cat "$work/anytls-parallel-$stream.txt")" = 'eight concurrent streams ok' ] || ok=no
        done
        # Exercise UoT v2 UDP against both public DNS destinations.
        udp=$(python3 -I scripts/ci/udp_dns_check.py 16153 8.8.8.8,1.1.1.1 2>&1 | tail -1)
        [[ "$udp" == 'replies 23/23'* ]] || ok=no
        if [[ "$node" == AnyTLS-Go* || "$node" == AnyTLS-Mihomo* ]]; then
            updates_after=$(grep -c 'AnyTLS padding scheme updated:' "$work/sluice.log" || true)
            if [ "$updates_after" -le "$updates_before" ]; then
                echo "$node: no UpdatePaddingScheme received before round $round"
                ok=no
            fi
        fi
        printf '%-26s round=%s download=%s concurrent=8 %s %s\n' "$node" "$round" "$size" "$udp" "$([ "$ok" = yes ] && echo PASS || echo FAIL)"
        if [ "$ok" != yes ]; then
            fails=$((fails + 1))
            anytls_logs
        fi
    done
done

# SSR, Shadowsocks 2022 and the legacy stream cipher: HTTPS, 10 MB and UDP DNS.
for node in SSR-Origin SSR-AES128MD5 SSR-AES128SHA1 SSR-ChainA SSR-ChainB SS22-A128 SS22-A256 SS22-C20 SS22-Multi SS-CFB; do
    api_curl 16170 -s -X POST "http://127.0.0.1:16170/v1/policies/P?select=$node" > /dev/null
    https=$(curl -s -m 15 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:16153 https://example.com/)
    size=$(ten_mb)
    udp=$(python3 -I scripts/ci/udp_dns_check.py 16153 8.8.8.8,1.1.1.1 2>&1 | tail -1)
    ok=yes; [ "$https" = 200 ] && [ "$size" = 10000000 ] && [[ "$udp" == "replies 23/23"* ]] || ok=no
    if [ $ok != yes ]; then fails=$((fails + 1)); tail -20 "$work/ssr-$node.log" 2>/dev/null; fi
    printf '%-20s %-6s %-12s %s %s\n' "$node" "$https" "$size" "$udp" "$([ $ok = yes ] && echo PASS || echo FAIL)"
done

# ShadowTLS: HTTPS and 10 MB through the real handshake; a wrong password must be refused
# because the server can't tag the handshake records with it.
api_curl 16170 -s -X POST "http://127.0.0.1:16170/v1/policies/P?select=SS-ShadowTLS" > /dev/null
https=$(curl -s -m 15 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:16153 https://example.com/)
size=$(ten_mb)
ok=yes; [ "$https" = 200 ] && [ "$size" = 10000000 ] || ok=no
[ $ok = yes ] || fails=$((fails + 1))
printf '%-20s %-6s %-12s %s\n' SS-ShadowTLS "$https" "$size" "$([ $ok = yes ] && echo PASS || echo FAIL)"
api_curl 16170 -s -X POST "http://127.0.0.1:16170/v1/policies/P?select=ShadowTLS-WrongPw" > /dev/null
log_lines=$(wc -l < "$work/sluice.log")
wrong=$(curl -s -m 15 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:16153 https://example.com/)
if [ "$wrong" = 000 ] && tail -n +$((log_lines + 1)) "$work/sluice.log" | grep -q "did not prove the password"; then
    echo "ShadowTLS-WrongPw  refused PASS"
else
    echo "ShadowTLS-WrongPw  HTTP $wrong, expected refusal FAIL"; fails=$((fails + 1)); tail -20 "$work/shadowtls.log"
fi

# A wrong REALITY key must not connect: the client has to refuse the real site's certificate.
api_curl 16170 -s -X POST "http://127.0.0.1:16170/v1/policies/P?select=REALITY-WrongKey" > /dev/null
log_lines=$(wc -l < "$work/sluice.log")
wrong=$(curl -s -m 15 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:16153 https://example.com/)
if [ "$wrong" = 000 ] && tail -n +$((log_lines + 1)) "$work/sluice.log" | grep -q "REALITY verification failed"; then
    echo "REALITY-WrongKey  refused (REALITY verification failed) PASS"
else
    echo "REALITY-WrongKey  HTTP $wrong, expected refusal FAIL"; fails=$((fails + 1))
fi

# Vision must have spliced the inner TLS 1.3 both ways, not just padded it.
for dir in uplink downlink; do
    if grep -q "vision: $dir switched to direct copy" "$work/sluice.log"; then
        echo "Vision $dir direct copy seen PASS"
    else
        echo "Vision $dir direct copy never happened FAIL"; fails=$((fails + 1))
    fi
done

# Control API endpoints the app uses, checked while traffic flows.
python3 -I scripts/ci/api_check.py 127.0.0.1:16170 16153 "$work" || fails=$((fails + 1))

if [ $fails != 0 ]; then
    echo; echo "== sluice log (warnings)"; grep -E "WARN|ERROR" "$work/sluice.log" | tail -30
    echo; echo "== xray log"; tail -30 "$work/xray.log"
    for l in v2ray obfs-http obfs-tls v2ray-plugin; do echo; echo "== $l log"; tail -15 "$work/$l.log"; done
fi
mkdir -p ci-logs && cp "$work"/*.log ci-logs/ 2>/dev/null
echo; [ $fails = 0 ] && echo "All interop checks passed." || echo "$fails node(s) failed."
exit $fails
