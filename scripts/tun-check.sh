#!/bin/bash
# Checks enhanced (TUN) mode end to end. Usage:
#   scripts/tun-check.sh          while `sudo sluice run examples/tun-test.conf` is running
#   scripts/tun-check.sh after    once Sluice has been stopped, to confirm cleanup
# Needs no root itself.
#
# For a network that differs from the defaults (the test VM in scripts/vm/t86.sh):
#   SLUICE_CHECK_FAKE_RANGE    the profile's fake-ip-range (198.18.0.0/15); the TUN holds its .1,
#                              the system DNS points at its .2
#   SLUICE_CHECK_ENCRYPTED_DNS 0 skips the DoH/DoT/DoQ upstream checks (the network does not
#                              reach 1.1.1.1 and 8.8.8.8 directly)
#   SLUICE_CHECK_IP            the address for "HTTPS by IP" (1.1.1.1), or skip
#   SLUICE_CHECK_PING          an address to ping through the TUN (not checked when unset)
#   SLUICE_CHECK_NTP           0 skips NTP

unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY no_proxy
fails=0
fake_range=${SLUICE_CHECK_FAKE_RANGE:-198.18.0.0/15}
# The TUN's address and the DNS it answers on: the range's first two hosts.
read -r tun_ip dns_ip < <(python3 -I -c 'import ipaddress, sys; n = ipaddress.ip_network(sys.argv[1]); print(n[1], n[2])' "$fake_range")
in_fake() { python3 -I -c 'import ipaddress, sys
try: sys.exit(ipaddress.ip_address(sys.argv[1]) not in ipaddress.ip_network(sys.argv[2]))
except ValueError: sys.exit(1)' "$1" "$fake_range"; }
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1${3:+ ($3)}"; fi; }

if [ "$1" = "after" ]; then
    check "Sluice has exited" "! pgrep -x sluice >/dev/null"
    check "TUN address removed" "! ifconfig | grep -q 'inet $tun_ip '"
    check "scoped default route added by Sluice removed" "! netstat -rn -f inet | awk '\$1==\"default\" && \$3 ~ /I/' | grep -q ."
    check "IPv6 split routes removed" "! netstat -rn -f inet6 | grep -E '^(::/1|8000::/1) ' | grep -q utun"
    check "split default routes removed" "! netstat -rn -f inet | grep -E '^(0/1|128.0/1) ' | grep -q utun"
    check "system DNS no longer $dns_ip" "! scutil --dns | grep -q 'nameserver\[[0-9]*\] : $dns_ip\$'"
    check "DNS backup file cleaned up" "[ ! -e /var/tmp/sluice-dns-backup ]"
    check "the tunnel's DNS key is gone" "! scutil <<< 'show State:/Network/Service/dev.sluice.Sluice.tunnel/DNS' | grep -q ServerAddresses"
    check "internet still works" "[ \"\$(curl -s -m 10 -o /dev/null -w '%{http_code}' https://example.com/)\" = 200 ]"
    echo; [ $fails = 0 ] && echo "All cleanup checks passed." || echo "$fails check(s) failed."
    exit $fails
fi

check "Sluice is running" "pgrep -x sluice >/dev/null" "start it first with sudo"
utun=$(ifconfig | awk -v a="$tun_ip" '/^utun/ {iface=$1} $1 == "inet" && $2 == a {print iface}' | tr -d ':' | head -1)
check "utun device with $tun_ip" "[ -n '$utun' ]" "is Sluice running with enhanced-mode = true?"
check "routes 0/1 and 128/1 via $utun" "[ \$(netstat -rn -f inet | grep -E '^(0/1|128.0/1) ' | grep -c '$utun') = 2 ]"
check "system DNS points at $dns_ip" "scutil --dns | grep -q 'nameserver\[[0-9]*\] : $dns_ip\$'"
# The DNS sits on the tunnel's own service; physical services keep theirs, so a lookup bound
# to the physical interface (how macOS checks for a captive portal) uses the network's DNS.
physical=$(route -n get -ifscope "$(netstat -rn -f inet | awk '$1 == "default" && $NF !~ /^utun/ { print $NF; exit }')" default 2>/dev/null | awk '/interface:/{print $2}')
scoped=$(scutil --dns | awk -v i="($physical)" '/scoped queries/{s=1} s && /nameserver\[0\]/{n=$3} s && /if_index/ && index($0, i){print n; exit}')
check "the tunnel's DNS is on its own service" "scutil <<< 'show State:/Network/Service/dev.sluice.Sluice.tunnel/DNS' | grep -q '$dns_ip'"
check "$physical keeps its own resolver" "[ -n '$scoped' ] && [ '$scoped' != '$dns_ip' ]" "scoped resolver '$scoped'"

ip=$(dig +short +time=3 +tries=1 example.com A | head -1)
check "fake-IP answer for example.com" "in_fake '$ip'" "got '$ip'"
aaaa=$(dig +short +time=3 +tries=1 example.com AAAA | head -1)
# `route get` exits 0 even without a route; a real IPv6 default has a gateway line.
if route -n get -inet6 default 2>/dev/null | grep -q "gateway:"; then
    check "IPv6 routes ::/1 and 8000::/1 via $utun" "[ \$(netstat -rn -f inet6 | grep -E '^(::/1|8000::/1) ' | grep -c '$utun') = 2 ]"
    code6=$(curl -6 -s -m 10 -o /dev/null -w '%{http_code}' https://ipv6.google.com/)
    check "HTTPS over IPv6 through the TUN" "[ '$code6' != 000 ]" "HTTP $code6"
else
    # No IPv6 here: Sluice holds it back with blackhole routes on its tunnel, so apps get "no
    # route to host" at once, as on this network without Sluice, and fall back to IPv4.
    check "IPv6 held back: ::/1 and 8000::/1 blackholed on $utun" "[ \$(netstat -rn -f inet6 | grep -E '^(::/1|8000::/1) ' | grep '$utun' | awk '{print \$3}' | grep -c B) = 2 ]"
    held=$(python3 -c 'import socket
s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM); s.settimeout(5)
try:
    s.connect(("2606:4700:4700::1111", 443)); print("connected")
except OSError as e:
    print(e.errno)' 2>&1)
    check "IPv6 connect fails at once with no route to host (65)" "[ '$held' = 65 ]" "got '$held'"
fi
check "AAAA answered empty (IPv4 only)" "[ -z '$aaaa' ]" "got '$aaaa'"
mx=$(dig +short +time=3 +tries=1 gmail.com MX | head -1)
check "other record types forwarded upstream (MX)" "[ -n '$mx' ]"

code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' https://example.com/)
check "HTTPS by domain through the TUN" "[ '$code' = 200 ]" "HTTP $code"
code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' https://example.org/)
org_ip=$(dig +short +time=3 +tries=1 example.org A | head -1)
check "REJECT rule blocks example.org (resolved to fake IP $org_ip)" "in_fake '$org_ip' && [ '$code' = 000 ]" "HTTP $code"
# Any HTTP status proves the TCP+TLS path works; override the IP if it's blocked on your network.
ip_target=${SLUICE_CHECK_IP:-1.1.1.1}
if [ "$ip_target" = skip ]; then
    echo "SKIP  HTTPS by IP address (SLUICE_CHECK_IP=skip)"
else
    code=$(curl -s -m 10 -k -o /dev/null -w '%{http_code}' "https://$ip_target/")
    check "HTTPS by IP address ($ip_target) through the TUN" "[ '$code' != 000 ]" "HTTP $code"
fi
size=$(curl -s -m 60 -o /dev/null -w '%{size_download}' 'https://speed.cloudflare.com/__down?bytes=10000000')
check "10 MB download through the TUN" "[ '$size' = 10000000 ]" "got $size bytes"

# STUN binding request: UDP that cloud networks rarely block (unlike NTP on some).
stun=$(python3 -I -c '
import os, socket, struct
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(5)
tid = os.urandom(12)
s.sendto(struct.pack("!HHI", 1, 0, 0x2112A442) + tid, ("stun.l.google.com", 19302))
d, _ = s.recvfrom(1024); print("ok" if d[8:20] == tid else "")
' 2>/dev/null)
check "UDP (STUN to stun.l.google.com) through the TUN" "[ '$stun' = ok ]"

ntp=$(python3 -I -c '
import socket, struct
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(5)
s.sendto(b"\x1b" + 47 * b"\0", ("time.apple.com", 123))
d, _ = s.recvfrom(1024); print(struct.unpack("!I", d[40:44])[0] - 2208988800)
' 2>/dev/null)
if [ "${SLUICE_CHECK_NTP:-1}" = 1 ]; then
    check "UDP (NTP to time.apple.com) through the TUN" "[ -n '$ntp' ]"
else
    echo "SKIP  NTP (SLUICE_CHECK_NTP=0: this network blocks NTP even without Sluice)"
fi

if [ -n "${SLUICE_CHECK_PING:-}" ]; then
    check "ICMP Echo to $SLUICE_CHECK_PING through the TUN" "ping -c 3 -t 8 '$SLUICE_CHECK_PING' > /dev/null"
fi

# DNS extensions (examples/tun-test.conf sets these up).
static=$(dig +short +time=3 +tries=1 sluice-static.test A | head -1)
check "[Host] static entry wins over fake IP" "[ '$static' = 10.9.8.7 ]" "got '$static'"
real() { [[ -n "$1" && "$1" =~ ^[0-9.]+$ ]] && ! in_fake "$1"; }
# example.net also fills the DNS cache the API checks below read.
doh=$(dig +short +time=8 +tries=1 example.net A | grep -E '^[0-9.]+$' | head -1)
if [ "${SLUICE_CHECK_ENCRYPTED_DNS:-1}" = 1 ]; then
    check "DoH (https://1.1.1.1/dns-query) answers [Host] server: entry" "real '$doh'" "got '$doh'"
    dot=$(dig +short +time=8 +tries=1 iana.org A | grep -E '^[0-9.]+$' | head -1)
    check "DoT (tls://8.8.8.8) answers [Host] server: entry" "real '$dot'" "got '$dot'"
    doq=$(dig +short +time=8 +tries=1 wikipedia.org A | grep -E '^[0-9.]+$' | head -1)
    if real "$doq"; then pass "DoQ (quic://dns.adguard-dns.com) answers [Host] server: entry"
    else echo "INFO  DoQ (optional) gave '$doq'"; fi
else
    check "[Host] server: entry answers example.net" "real '$doh'" "got '$doh'"
    echo "SKIP  DoH, DoT and DoQ upstreams (SLUICE_CHECK_ENCRYPTED_DNS=0)"
fi
txt=$(dig +short +time=8 +tries=1 example.com TXT | head -1)
check "non-A query answered upstream" "[ -n '$txt' ]"
source "$(dirname "$0")/ci/api_auth.sh"
cache=$(api_curl 6170 -s -m 3 http://127.0.0.1:6170/v1/dns)
check "API lists the cached example.net answer" "echo '$cache' | grep -q '\"name\":\"example.net\"'" "$cache"
flushed=$(api_curl 6170 -s -m 3 -X POST http://127.0.0.1:6170/v1/dns/flush)
check "API flushes the DNS cache" "echo '$flushed' | grep -qE '\"flushed\":[1-9]'" "$flushed"

route=$(api_curl 6170 -s -m 3 'http://127.0.0.1:6170/v1/route?target=example.org')
check "API sees the REJECT rule" "echo '$route' | grep -q '\"outbound\":\"REJECT\"'" "$route"

echo; [ $fails = 0 ] && echo "All TUN checks passed." || echo "$fails check(s) failed. Please send this output and Sluice's log."
exit $fails
