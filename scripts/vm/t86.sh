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

helper=$here/SluiceHelper
core=$here/sluice
label=dev.sluice.Sluice.helper
plist=/Library/LaunchDaemons/$label.plist
port=6170
core_gid=1397506885
me=$(id -un)
fails=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1${2:+ ($2)}"; fails=$((fails + 1)); }
info() { echo "INFO  $1"; }
check() { if eval "$2"; then pass "$1"; else fail "$1" "${3:-}"; fi; }
section() { echo; echo "=================== $1"; }

unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
export SLUICE_CHECK_NTP=${SLUICE_CHECK_NTP:-0}

netops_pid() { pgrep -f -- 'sluice run --as-owner' | head -1; }
child_pid() { pgrep -f -- 'sluice run --netops-child' | head -1; }
token() { cat "$HOME/Library/Application Support/Sluice/api-token-$port" 2>/dev/null; }
api() { curl -s -m 5 -H "Authorization: Bearer $(token)" "http://127.0.0.1:$port$1"; }
ready() { for _ in $(seq 60); do api /v1/status | grep -q '"ready":true' && return 0; sleep 0.5; done; return 1; }
gone() { for _ in $(seq "${1:-30}"); do pgrep -x sluice > /dev/null || return 0; sleep 0.5; done; return 1; }
physical() { netstat -rn -f inet | awk '$1 == "default" && $NF !~ /^utun/ { print $NF; exit }'; }
start() { "$helper" client start "$1" && ready; }
stop() { "$helper" client stop; gone 30; }
log_mark() { wc -c < /Library/Logs/Sluice/core.log 2>/dev/null || echo 0; }
log_since() { tail -c +$(($1 + 1)) /Library/Logs/Sluice/core.log 2>/dev/null; }

# Scoped default routes a core that was killed outright could not remove.
drop_scoped() {
  for iface in $(netstat -rn -f inet | awk '$1 == "default" && $3 ~ /I/ { print $NF }'); do
    sudo route -n delete -ifscope "$iface" default > /dev/null 2>&1
  done
}

# Whatever happens, leave the guest's network usable for the next run.
cleanup() {
  "$helper" client killswitch off > /dev/null 2>&1
  "$helper" client stop > /dev/null 2>&1
  sudo pkill -9 -f 'sluice run' 2>/dev/null
  sudo launchctl bootout "system/$label" 2>/dev/null
  sudo rm -f "$plist"
  drop_scoped
}
trap 'cleanup; echo "$fails" > logs/done' EXIT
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
if ! ./record-core-cdhash.sh "$helper" "$core" || ! codesign -f -s - -o runtime "$helper"; then
  fail "embed core cdhashes and sign the helper"
  exit 1
fi
sudo tee "$plist" > /dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>Program</key><string>$helper</string>
  <key>MachServices</key><dict><key>$label</key><true/></dict>
  <key>EnvironmentVariables</key><dict>
    <key>SLUICE_HELPER_CORE</key><string>$core</string>
    <key>SLUICE_HELPER_CLIENT</key><string>$helper</string>
  </dict>
  <key>StandardErrorPath</key><string>$here/logs/helper-daemon.log</string>
</dict></plist>
PLIST
sudo launchctl bootstrap system "$plist" || fail "launchctl bootstrap"
hello=$("$helper" client hello); echo "$hello"
check "helper protocol 9 answers as root" "[[ '$hello' == *'version 9'* && '$hello' == *'uid 0'* ]]"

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
