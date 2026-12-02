#!/bin/bash
# T-86 (docs/test-matrix.md): a Helper-started core that runs as the profile's owner. Runs
# INSIDE the test VM (scripts/vm/run-t86.sh copies it there with its files), as the guest's
# admin account with passwordless sudo. It changes the guest's routes, DNS and pf; never run
# it on a Mac in daily use.
#
# Files beside it: sluice, SluiceHelper, tun-check.sh, ci/api_auth.sh, record-core-cdhash.sh and
# host-ip (this Mac's LAN address, from run-t86.sh). Writes logs/t86-output.txt and logs/done
# (the number of failed checks).
#
# The guest's NAT traffic goes through the host's routing table, and the host may run a proxy in
# enhanced mode: it answers DNS with its own fake IPs (198.18.x) and need not pass connections to
# 1.1.1.1 or 8.8.8.8. So the profile here asks the guest's DHCP DNS (the host), keeps its fake
# IPs out of 198.18/15, skips the encrypted-DNS and by-IP checks, and pings the host's LAN
# address, which the host answers itself. Every tunnel check runs first in one root process (no
# split) and then split: only what fails split alone counts as a failure of the split.
set -u
cd "$(dirname "$0")"
here=$PWD
mkdir -p logs
rm -f logs/done
exec > logs/t86-output.txt 2>&1

. ./guest-common.sh

capture_pid=""
stop_capture() {
  [ -z "$capture_pid" ] && return
  # nohup/background shells can inherit SIGINT ignored; address tcpdump itself with TERM.
  local child
  child=$(pgrep -P "$capture_pid" -x tcpdump || true)
  sudo kill -TERM "${child:-$capture_pid}" 2>/dev/null
  wait "$capture_pid" 2>/dev/null || true
  capture_pid=""
}
trap 'test ! -f logs/pf-root-before.txt || sudo pfctl -f logs/pf-root-before.txt >/dev/null 2>&1; stop_capture; cleanup; echo "$fails" > logs/done' EXIT
# A test that hangs must not leave the guest's DNS pointing at a stopped core.
( sleep 900; echo "!! watchdog: T-86 took over 15 minutes"; cleanup ) & watchdog=$!

section "install the helper"
cleanup
fake_range=100.100.0.0/16
upstream=$(ipconfig getoption en0 domain_name_server 2>/dev/null)
upstream=${upstream:-192.168.64.1}
cat > t86.conf <<CONF
[General]
loglevel = info
enhanced-mode = true
api-listen = 127.0.0.1:$port
fake-ip-range = $fake_range
dns-server = $upstream

[Egress Guard]
# Connectivity checks deliberately use direct STUN; privacy is checked separately below.
block-webrtc-leak = false

[Host]
sluice-static.test = 10.9.8.7
example.net = server:$upstream

[Rule]
DOMAIN,example.org,REJECT
FINAL,DIRECT
CONF
chmod 644 t86.conf
export SLUICE_CHECK_FAKE_RANGE=$fake_range SLUICE_CHECK_ENCRYPTED_DNS=0 SLUICE_CHECK_IP=skip
host_ip=$(cat host-ip 2>/dev/null)
[ -n "$host_ip" ] && export SLUICE_CHECK_PING=$host_ip
echo "profile: fake IPs $fake_range, upstream DNS $upstream; ping target ${host_ip:-none}"
install_helper
# Tunnel checks that fail in one root process too say nothing about the split.
fails_of() { sed -n 's/^FAIL  //p' "$1" | sed 's/ ([^)]*)$//' | sort -u; }
compare() {
  local name
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if fails_of logs/tun-root.txt | grep -qxF "$name"; then
      info "fails without the split too: $name"
    else
      fail "fails only split: $name"
    fi
  done < <(fails_of logs/tun-split.txt)
}

test_privacy() {
section "address discovery protection, including cached UDP flows"
sed -i '' 's/block-webrtc-leak = false/block-webrtc-leak = true/' t86.conf
check "address discovery protection reloads without named guards" "curl -s -m 5 -X POST -H \"Authorization: Bearer $(token)\" http://127.0.0.1:$port/v1/reload | grep -q '\"reloaded\":true'"
iface=$(physical)
sudo tcpdump -U -n -i "$iface" 'udp and dst host 203.0.113.10 and dst port 43210' -w logs/privacy-udp.pcap > logs/privacy-capture.txt 2>&1 &
capture_pid=$!
sleep 1
python3 -I - <<'PYPROBE'
import socket, time
stun = bytes.fromhex("000100002112a442") + bytes(12)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.sendto(b"ordinary-first-packet", ("203.0.113.10", 43210))
time.sleep(0.5)
s.sendto(stun, ("203.0.113.10", 43210))
s.sendto(stun, ("203.0.113.10", 3478))
try: socket.create_connection(("203.0.113.10", 3478), timeout=2).close()
except OSError: pass
s.close()
time.sleep(1)
PYPROBE
stop_capture
frames=$(sudo tcpdump -nnr logs/privacy-udp.pcap 2>/dev/null | wc -l | tr -d ' ')
check "a cached direct UDP flow sends its ordinary packet but never the later STUN" "[ '$frames' = 1 ]" "captured $frames UDP packets"
check "both native TCP and UDP standard-port discovery are rejected" "api /v1/connections | python3 -I -c 'import json,sys; rows=[c for c in json.load(sys.stdin) if c.get(\"target\") == \"203.0.113.10:3478\" and c.get(\"rule\") == \"WEBRTC\" and c.get(\"outbound\") == \"REJECT\"]; assert {\"TCP\", \"UDP\"} <= {c.get(\"network\") for c in rows}'"
sed -i '' 's/block-webrtc-leak = true/block-webrtc-leak = false/' t86.conf
check "disabling discovery protection reloads without restarting the core" "curl -s -m 5 -X POST -H \"Authorization: Bearer $(token)\" http://127.0.0.1:$port/v1/reload | grep -q '\"reloaded\":true'"

}

test_protocol_privacy() {
section "ECH and QUIC fail closed without a usable proxy"
cp t86.conf t86-before-protocols.conf
cat >> t86.conf <<'PROTOCOLCONF'

[Proxy]
NoUDP = http, 127.0.0.1, 9
[Egress Guard]
ech = true
protocol-fixture = domains=ech-privacy.invalid, mode=route, policy=NoUDP, expect-ip=198.51.100.9, udp=quic
PROTOCOLCONF
check "ECH and QUIC settings reload together" "curl -s -m 5 -X POST -H \"Authorization: Bearer $(token)\" http://127.0.0.1:$port/v1/reload | grep -q '\"reloaded\":true'"
check "the core distinguishes ECH policy, QUIC permission and unsupported UDP" "api /v1/guard | python3 -I -c 'import json,sys; s=json.load(sys.stdin); g=next(g for g in s[\"guards\"] if g[\"name\"]==\"protocol-fixture\"); assert s[\"privacy\"][\"ech\"]==\"proxy_https\" and g[\"udp_mode\"]==\"quic\" and g[\"nodes\"][0][\"udp_capability\"]==\"unsupported\"'"
iface=$(physical)
sudo tcpdump -U -n -i "$iface" '(udp or tcp) and dst port 53' -w logs/privacy-ech.pcap > logs/privacy-ech-capture.txt 2>&1 &
capture_pid=$!
sleep 1
python3 -I - <<'PYDNS'
import socket, struct, time
name=b"\x0bech-privacy\x07invalid\x00"
def ask(kind):
    wire=struct.pack("!HHHHHH",13000+kind,0x100,1,0,0,0)+name+struct.pack("!HH",kind,1)
    with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as client:
        client.settimeout(15)
        client.sendto(wire,("100.100.0.2",53))
        reply=client.recv(4096)
    assert reply[:2]==wire[:2] and reply[3]&15==0
    return reply
address=ask(1)
assert struct.unpack_from("!H",address,6)[0]==1
fake=socket.inet_ntoa(address[-4:])
assert fake.startswith("100.100.")
assert struct.unpack_from("!H",ask(65),6)[0]==0
with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as client:
    client.sendto(bytes.fromhex("c0000000010000"),(fake,443))
time.sleep(1)
PYDNS
check "guarded A stays fake and unavailable ECH falls back to no records" "[ '$?' = 0 ]"
stop_capture
check "guarded HTTPS lookup never escapes as physical DNS" "python3 -I -c 'from pathlib import Path; assert b\"\\x0bech-privacy\\x07invalid\\x00\" not in Path(\"logs/privacy-ech.pcap\").read_bytes()'"
check "QUIC through an HTTP-only node is rejected in the tunnel" "api /v1/connections | python3 -I -c 'import json,sys; assert any(c.get(\"target\")==\"ech-privacy.invalid:443\" and c.get(\"outbound\")==\"REJECT\" for c in json.load(sys.stdin))'"
check "unscoped global candidates contain the configured node" "api /v1/global | python3 -I -c 'import json,sys; assert \"NoUDP\" in json.load(sys.stdin)[\"options\"]'"
printf '\n[Node Scope]\n' >> t86.conf
check "an explicit empty node scope reloads" "curl -s -m 5 -X POST -H \"Authorization: Bearer $(token)\" http://127.0.0.1:$port/v1/reload | grep -q '\"reloaded\":true'"
check "global mode no longer offers out-of-scope nodes" "api /v1/global | python3 -I -c 'import json,sys; s=json.load(sys.stdin); assert s[\"options\"]==[\"DIRECT\"] and s[\"selected\"]==\"DIRECT\"'"
check "the API refuses selecting an out-of-scope global node" "curl -s -m 5 -o /dev/null -w '%{http_code}' -X POST -H \"Authorization: Bearer $(token)\" 'http://127.0.0.1:$port/v1/global?select=NoUDP' | grep -qx 400"
mv t86-before-protocols.conf t86.conf
check "protocol fixture removal reloads cleanly" "curl -s -m 5 -X POST -H \"Authorization: Bearer $(token)\" http://127.0.0.1:$port/v1/reload | grep -q '\"reloaded\":true'"
}

test_dns_reconciliation() {
section "the DNS coordinator restores its already-owned service"
local service
service=$(networksetup -listallnetworkservices | sed -n 2p)
sudo networksetup -setdnsservers "$service" 192.0.2.53
local restored=0
for _ in $(seq 80); do
  if networksetup -getdnsservers "$service" | grep -q '^100.100.0.2$'; then restored=1; break; fi
  sleep .5
done
check "replaced fake DNS is restored without app intervention" "[ '$restored' = 1 ]"
check_dns_evidence() {
 api /v1/status | python3 -I -c 'import json,sys; s=json.load(sys.stdin)["self_checks"]["system-dns"]; assert s["state"] == "passed" and s["checked"] > 0'
}
check "DNS self-check confirms actual restoration" check_dns_evidence
}

kill_switch_is() { [ "$("$helper" client killswitch status)" = "$1" ]; }
test_killswitch_reconciliation() {
section "the kill-switch coordinator confirms actual pf enforcement"
check "test kill switch engages" "'$helper' client killswitch on fixture"
check "status confirms loaded and enabled rules" "kill_switch_is on"
sudo pfctl -a com.apple/250.SluiceGuard -F rules > /dev/null 2>&1
restored=0
for _ in $(seq 12); do
  if sudo pfctl -a com.apple/250.SluiceGuard -sr 2>/dev/null | grep -q 'block return out quick'; then restored=1; break; fi
  sleep .5
done
check "cleared anchor is restored without a new app command" "[ '$restored' = 1 ]"
sudo pfctl -d > /dev/null 2>&1
restored=0
for _ in $(seq 12); do
  if sudo pfctl -s info 2>/dev/null | grep -q 'Status: Enabled'; then restored=1; break; fi
  sleep .5
done
check "externally disabled pf is enabled again" "[ '$restored' = 1 ]"
# Preserve root filtering byte-for-byte before temporarily removing its anchor call.
sudo pfctl -sr 2>/dev/null > logs/pf-root-before.txt
sudo pfctl -f - > /dev/null 2>&1 <<'PFROOT'
pass out quick all
PFROOT
sleep 3
check "missing parent mount is never reported as enforced" "kill_switch_is off"
sudo pfctl -f logs/pf-root-before.txt > /dev/null 2>&1
restored=0
for _ in $(seq 12); do
  if kill_switch_is on; then restored=1; break; fi
  sleep .5
done
check "restoring the parent mount restores confirmed enforcement" "[ '$restored' = 1 ]"
# Skip is a pf option, absent from -sr. Do not call loaded rules enforced on a
# skipped data interface; the helper must not undo another owner's global option.
{ printf 'set skip on %s\n' "$(physical)"; cat logs/pf-root-before.txt; } | sudo pfctl -f - > /dev/null 2>&1
sleep 3
check "a skipped data interface is never reported as enforced" "kill_switch_is off"
check "the coordinator preserves another owner's interface skip" "sudo pfctl -v -s Interfaces 2>/dev/null | grep -qxF '$(physical) (skip)'"
sudo pfctl -f logs/pf-root-before.txt > /dev/null 2>&1
restored=0
for _ in $(seq 12); do
  if kill_switch_is on; then restored=1; break; fi
  sleep .5
done
check "removing interface skip restores confirmed enforcement" "[ '$restored' = 1 ]"
check "explicit release succeeds" "'$helper' client killswitch off"
sleep 3
check "released intent is not re-engaged by the coordinator" "kill_switch_is off"
}

if [ "${1:-}" = --privacy-only ]; then
  check "enhanced mode starts for privacy checks" "start '$here/t86.conf'"
  test_privacy
  test_protocol_privacy
  test_dns_reconciliation
  test_killswitch_reconciliation
  kill "$watchdog" 2>/dev/null
  echo "$fails privacy check(s) failed."
  exit "$fails"
fi

section "baseline: the same profile in one root process"
sudo "$core" run "$here/t86.conf" > logs/root-run.log 2>&1 &
for _ in $(seq 60); do curl -s -m 2 "http://127.0.0.1:$port/v1/status" | grep -q '"ready":true' && break; sleep 0.5; done
ps -o pid,user,command -p "$(pgrep -x sluice | head -1)"
./tun-check.sh > logs/tun-root.txt 2>&1; cat logs/tun-root.txt
sudo pkill -INT -x sluice
check "the root process stops" "gone 30"
./tun-check.sh after || fails=$((fails + 1))

section "a profile the user owns: two processes"
mark=$(log_mark)
check "enhanced mode starts" "start '$here/t86.conf'"
netops=$(netops_pid); child=$(child_pid)
echo "netops $netops, core $child"; ps -o pid,ppid,user,gid,rgid,command -p "${netops:-1},${child:-1}"
check "netops runs as root" "[ -n '$netops' ] && [ \"\$(ps -o user= -p $netops | tr -d ' ')\" = root ]"
check "the core runs as $me" "[ -n '$child' ] && [ \"\$(ps -o user= -p $child | tr -d ' ')\" = '$me' ]"
check "the core's effective group is $core_gid" "[ \"\$(ps -o gid= -p ${child:-1} | tr -d ' ')\" = $core_gid ]"
check "the core is netops's child" "[ \"\$(ps -o ppid= -p ${child:-1} | tr -d ' ')\" = '${netops:-x}' ]"
status=$(api /v1/status); echo "$status" | head -c 600; echo
check "/v1/status reports netops's pid" "python3 -I -c 'import json,sys; sys.exit(json.loads(sys.argv[1])[\"pid\"] != int(sys.argv[2]))' \"\$status\" \"\${netops:-0}\""
check "capability privileges is user" "python3 -I -c 'import json,sys; sys.exit(json.loads(sys.argv[1])[\"capabilities\"][\"privileges\"][\"state\"] != \"user\")' \"\$status\""
check "the API token belongs to $me" "[ \"\$(stat -f %Su \"\$HOME/Library/Application Support/Sluice/api-token-$port\")\" = '$me' ]"
check "the DNS journal belongs to root" "[ \"\$(stat -f %Su /var/tmp/sluice-dns-backup 2>/dev/null)\" = root ]"

section "enhanced mode through netops"
./tun-check.sh > logs/tun-split.txt 2>&1; cat logs/tun-split.txt
compare

test_privacy

section "only root sees these"
sudo curl -s -m 10 -o /dev/null https://www.iana.org/
sleep 1
check "a root process's connection is identified" "api /v1/connections | python3 -I -c '
import json, sys
sys.exit(not any(\"iana.org\" in str(c.get(\"target\")) and str(c.get(\"process_path\") or \"\").endswith(\"/curl\") for c in json.load(sys.stdin)))'"
ts_target=${host_ip:-1.1.1.1}
ts=$(sudo python3 -I -c '
import os, socket, struct, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP); s.settimeout(4)
body = struct.pack("!HHIII", os.getpid() & 0xffff, 1, int(time.time() % 86400 * 1000), 0, 0)
def checksum(b):
    total = sum(struct.unpack("!%dH" % (len(b) // 2), b)); total = (total >> 16) + (total & 0xffff); return ~(total + (total >> 16)) & 0xffff
packet = struct.pack("!BBH", 13, 0, 0) + body
packet = struct.pack("!BBH", 13, 0, checksum(packet)) + body
s.sendto(packet, (sys.argv[1], 0))
try:
    while True:
        data, _ = s.recvfrom(1024)
        if data[(data[0] & 15) * 4] == 14: print("reply"); break
except socket.timeout: print("none")
' "$ts_target" 2>&1)
# macOS answers Timestamp only with net.inet.icmp.timestamp=1 (off by default).
if [ "$ts" = reply ]; then pass "ICMP Timestamp query answered"; else info "ICMP Timestamp query to $ts_target: $ts (many hosts do not answer Timestamp)"; fi
check "netops refused nothing the core needed" "! log_since $mark | grep -q 'sluice netops: refused'" "$(log_since "$mark" | grep 'sluice netops: refused' | head -3)"

section "kill switch: the core's group passes, nothing else does (root and system accounts included)"
iface=$(physical)
direct_ip=$(dig +short +time=3 +tries=1 example.com A @"$upstream" | grep -E '^[0-9.]+$' | head -1)
code=$(curl -s -m 6 --interface "$iface" --resolve "example.com:443:$direct_ip" -o /dev/null -w '%{http_code}' https://example.com/)
check "before the kill switch, $me reaches example.com bound to $iface" "[ '$code' = 200 ]" "HTTP $code, address '$direct_ip'"
"$helper" client killswitch on
sleep 3
rules=$(sudo pfctl -a com.apple/250.SluiceGuard -s rules 2>/dev/null); echo "$rules"
check "pf passes the core's group" "grep -q '$core_gid' <<< \"\$rules\""
check "pf passes the core's utun" "grep -q 'on utun' <<< \"\$rules\""
check "HTTPS through the tunnel still works" "[ \"\$(curl -s -m 10 -o /dev/null -w '%{http_code}' https://example.com/)\" = 200 ]"
iface=$(physical)
# The host's own answer for example.com, reached past the tunnel: without the kill switch this
# works (checked before it went on), with it only the core may leave by $iface.
code=$(curl -s -m 6 --interface "$iface" --resolve "example.com:443:$direct_ip" -o /dev/null -w '%{http_code}' https://example.com/)
check "a process of $me bound to $iface is refused" "[ '$code' = 000 ]" "HTTP $code"
code=$(sudo curl -s -m 6 --interface "$iface" --resolve "example.com:443:$direct_ip" -o /dev/null -w '%{http_code}' https://example.com/)
check "a root process bound to $iface is refused" "[ '$code' = 000 ]" "HTTP $code"
code=$(sudo -u nobody curl -s -m 6 --interface "$iface" --resolve "example.com:443:$direct_ip" -o /dev/null -w '%{http_code}' https://example.com/)
check "a system account bound to $iface is refused" "[ '$code' = 000 ]" "HTTP $code"
"$helper" client killswitch off

section "normal stop"
stop
./tun-check.sh after || fails=$((fails + 1))

section "the core is killed: netops puts back DNS and routes"
start "$here/t86.conf" || fail "enhanced mode starts again"
mark=$(log_mark)
child=$(child_pid)
sudo kill -9 "${child:-1}"
check "netops exits after the core" "gone 30"
sleep 1
log_since "$mark" | grep 'sluice netops' || true
check "netops restored DNS" "log_since $mark | grep -q 'sluice netops: the core ended without restoring DNS'"
check "netops removed the routes the core left" "log_since $mark | grep -q 'sluice netops: removing [0-9]* routes'"
./tun-check.sh after || fails=$((fails + 1))

section "netops is killed: the core ends with it"
start "$here/t86.conf" || fail "enhanced mode starts again"
netops=$(netops_pid); child=$(child_pid)
sudo kill -9 "${netops:-1}"
check "the core exits within 5 s of netops" "(for _ in \$(seq 10); do kill -0 ${child:-1} 2>/dev/null || exit 0; sleep 0.5; done; exit 1)"
sleep 2
check "the helper restored DNS" "! scutil --dns | grep -q 'nameserver\[[0-9]*\] : 100.100.0.2\$'"
check "no split routes stay" "! netstat -rn -f inet | grep -E '^(0/1|128.0/1) ' | grep -q utun"
leftover=$(netstat -rn -f inet | awk '$1 == "default" && $3 ~ /I/')
[ -n "$leftover" ] && info "a scoped default route stays after SIGKILL of netops (nothing is left to remove it): $leftover"
drop_scoped
check "the internet works again" "[ \"\$(curl -s -m 10 -o /dev/null -w '%{http_code}' https://example.com/)\" = 200 ]"

section "a root-owned profile runs as root"
sudo mkdir -p "/Library/Application Support/SluiceT86"
sudo cp t86.conf "/Library/Application Support/SluiceT86/root.conf"
sudo chown root:wheel "/Library/Application Support/SluiceT86/root.conf"
check "enhanced mode starts" "'$helper' client start '/Library/Application Support/SluiceT86/root.conf' && (for _ in \$(seq 60); do curl -s -m 2 http://127.0.0.1:$port/v1/status | grep -q '\"ready\":true' && exit 0; sleep 0.5; done; exit 1)"
check "one process, no netops child" "[ \$(pgrep -x sluice | wc -l | tr -d ' ') = 1 ] && [ -z \"\$(child_pid)\" ]"
check "it runs as root" "[ \"\$(ps -o user= -p \$(pgrep -x sluice | head -1) | tr -d ' ')\" = root ]"
stop
./tun-check.sh after || fails=$((fails + 1))
sudo rm -rf "/Library/Application Support/SluiceT86"

kill "$watchdog" 2>/dev/null
echo; echo "-- core log (last 30 lines)"; tail -30 /Library/Logs/Sluice/core.log
echo; [ $fails = 0 ] && echo "All T-86 checks passed." || echo "$fails T-86 check(s) failed."
