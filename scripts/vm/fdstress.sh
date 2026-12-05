#!/bin/bash
# Guest-only: looks for code in the core that closes a descriptor it does not own (2026-12-05:
# EBADF on the netops socket channel, then every egress socket failed until a restart; see
# docs/dev-log.md). Runs a split core (netops + the user's core) in enhanced mode with its
# channel descriptors guarded (SLUICE_GUARD_CHANNEL_FDS: macOS kills a process that closes or
# replaces one, and the crash report names the call), then keeps many connections going through
# the tunnel while the network comes and goes. Never run on a daily-use host.
set -u
[ "${SLUICE_VM_GUEST:-}" = 1 ] || { echo 'Use run-t86.sh --test fdstress' >&2; exit 2; }
cd "$(dirname "$0")"
here=$PWD
mkdir -p logs
rm -f logs/done
exec > logs/fdstress-output.txt 2>&1
. ./guest-common.sh
duration=${SLUICE_FDSTRESS_SECONDS:-600}
workers=${SLUICE_FDSTRESS_WORKERS:-48}
service=$(networksetup -listallnetworkservices | sed -n 2p)
original_dns=$(networksetup -getdnsservers "$service")
restore_dns() {
  if [[ "$original_dns" == *"aren't any"* ]]; then sudo networksetup -setdnsservers "$service" Empty
  else
    local servers=(); while IFS= read -r value; do servers+=("$value"); done <<< "$original_dns"
    sudo networksetup -setdnsservers "$service" "${servers[@]}"
  fi
}
load_pids=()
finish() {
  for pid in ${load_pids[@]+"${load_pids[@]}"}; do kill "$pid" 2>/dev/null; done
  sudo pkill -f 'sluice run' 2>/dev/null; gone 30 || sudo pkill -9 -f 'sluice run' 2>/dev/null
  sudo ifconfig en0 up; restore_dns; drop_scoped
  echo "$fails" > logs/done
}
trap finish EXIT
# Detached rescue: the guest's network comes back even if this script dies while en0 is down.
( sleep $((duration + 240)); sudo ifconfig en0 up; restore_dns; sudo pkill -9 -f 'sluice run' ) & watchdog=$!

cleanup
reports=/Library/Logs/DiagnosticReports
before_reports=$(ls "$reports" 2>/dev/null | sort)
upstream=$(ipconfig getoption en0 domain_name_server 2>/dev/null)
# minimal: FINAL,DIRECT only. full (default): the features of the profile the incident ran
# with: encrypted DNS by rule with DoT bootstrap, sniffing, IPv6, an egress guard matched by
# app (a process lookup for each connection) whose exit check never succeeds, and a url-test
# group of nodes that cannot be resolved or reached, so health checks keep taking sockets.
profile=${SLUICE_FDSTRESS_PROFILE:-full}
cat > fdstress.conf <<CONF
[General]
loglevel = info
enhanced-mode = true
api-listen = 127.0.0.1:$port
http-listen = 127.0.0.1:6252
dns-server = ${upstream:-192.168.64.1}
CONF
if [ "$profile" = full ]; then
  cat >> fdstress.conf <<'CONF'
ipv6 = true
sniff-tls = 443
sniff-http = 80,8080,8443
fake-ip-range = 198.18.0.1/16
dns-bootstrap-server = tls://223.5.5.5:853, tls://120.53.53.53:853
dns-bootstrap-system-fallback = true
encrypted-dns-follow-outbound-mode = true
allow-lan = true

[Proxy]
CONF
  members=""
  for i in $(seq 24); do
    if (( i % 2 )); then echo "N$i = ss, n$i.fdstress.invalid, 8388, encrypt-method=aes-128-gcm, password=x" >> fdstress.conf
    else echo "N$i = trojan, 192.0.2.$i, 443, password=x, sni=n$i.example.com" >> fdstress.conf; fi
    members="$members, N$i"
  done
  cat >> fdstress.conf <<CONF

[Proxy Group]
自动 = url-test$members, url=http://www.gstatic.com/generate_204, interval=30, tolerance=50
出口 = select, 自动
境内 = select, DIRECT, 出口

[DNS Rule]
{"match": "DOMAIN-SUFFIX,cn", "servers": ["https://dns.alidns.com/dns-query"], "outbound": "境内"}
{"match": "FINAL", "servers": ["https://1.1.1.1/dns-query", "https://dns.alidns.com/dns-query"], "outbound": "境内"}

[Egress Guard]
block-webrtc-leak = true
block-ipv6-bypass = true
guarded = apps="exe:python3", domains="www.bing.com", mode=route, nodes="出口", expect-ip="198.51.100.9/32"

[Rule]
AND,((PROCESS-NAME,curl),(DOMAIN-SUFFIX,github.com)),DIRECT
DOMAIN-SUFFIX,wikipedia.org,出口
DOMAIN-SUFFIX,cloudflare.com,出口
DOMAIN-SUFFIX,local,DIRECT
IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
FINAL,DIRECT
CONF
else
  printf '\n[Rule]\nFINAL,DIRECT\n' >> fdstress.conf
fi
info "profile: $profile"

section "split core with guarded channel descriptors"
sudo env SLUICE_GUARD_CHANNEL_FDS=1 "$core" run --as-owner "$here/fdstress.conf" > logs/core.log 2>&1 &
check "the core answers" ready
child=$(child_pid)
check "the core runs split from netops" "[ -n '$child' ]"
check "its channel descriptors are guarded" "[ \"\$(grep -c 'guard on descriptor .*: set' logs/core.log)\" = 3 ]"
# Right after start the egress self-test may still be waiting for the network: give it time.
https_ok() { for _ in $(seq 12); do [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' https://example.com/)" = 200 ] && return 0; sleep 5; done; return 1; }
# Only the minimal profile resolves through the VM's own DNS; the full one's DoH may not answer.
if [ "$profile" = minimal ]; then check "the tunnel carries HTTPS" https_ok; else info "HTTPS through the tunnel: $(https_ok && echo yes || echo no)"; fi
info "health checks so far: $(grep -c 'health check' logs/core.log)"

section "connections while the network comes and goes ($duration s, $workers workers)"
urls=(https://example.com/ https://www.apple.com/ http://captive.apple.com/ https://www.cloudflare.com/ https://github.com/ https://www.wikipedia.org/ https://1.1.1.1/ https://www.bing.com/)
for w in $(seq "$workers"); do
  ( i=$w; while :; do curl -s -m 6 -o /dev/null "${urls[$((i % ${#urls[@]}))]}"; i=$((i + 1)); done ) &
  load_pids+=($!)
done
if [ "$profile" = full ]; then
  # The guarded app: its connections wait on an exit check that never succeeds.
  python3 -I -c '
import socket, time
while True:
    try: socket.create_connection(("www.bing.com", 443), timeout=5).close()
    except OSError: pass
    time.sleep(0.2)
' & load_pids+=($!)
fi
end=$((SECONDS + duration)); round=0
while (( SECONDS < end )); do
  round=$((round + 1))
  case $((round % 3)) in
    0) sudo ifconfig en0 down; sleep 3; sudo ifconfig en0 up ;;
    1) sudo networksetup -setdnsservers "$service" 192.0.2.53; sleep 3; restore_dns ;;
    2) sudo ifconfig en0 down; sleep 0.5; sudo ifconfig en0 up; sleep 1; sudo ifconfig en0 down; sleep 2; sudo ifconfig en0 up ;;
  esac
  sleep 12
  if ! kill -0 "$child" 2>/dev/null; then info "the core ended in round $round"; break; fi
done
for pid in "${load_pids[@]}"; do kill "$pid" 2>/dev/null; done 2>/dev/null
wait "${load_pids[@]}" 2>/dev/null
load_pids=()
sleep 20

section "what the core met"
count() { grep -c -- "$1" logs/core.log; }
info "rounds: $round; connections logged: $(grep -cE 'INFO \] (TCP|HTTPS?|QUIC|UDP) ' logs/core.log)"
for pattern in 'Bad file descriptor' 'egress socket for' 'read the reply to' 'lost its framing' 'netops answered' 'needs a restart' 'netops ended'; do
  info "$pattern: $(count "$pattern")"
done
grep -E 'Bad file descriptor|egress socket for|lost its framing' logs/core.log | head -40
new_reports=$(comm -13 <(echo "$before_reports") <(ls "$reports" 2>/dev/null | sort) | grep -i sluice)
for report in $new_reports; do sudo cp "$reports/$report" logs/ && sudo chown "$me" "logs/$report"; info "crash report: $report"; done
check "no descriptor of the core was closed by code that did not own it" "[ -z '$new_reports' ] && [ \"\$(count 'Bad file descriptor')\" = 0 ]"
check "the core survived" "kill -0 '$child' 2>/dev/null"
kill "$watchdog" 2>/dev/null
[ "$fails" = 0 ] && echo 'No stray close found.' || echo "$fails check(s) failed: see logs."
exit "$fails"
