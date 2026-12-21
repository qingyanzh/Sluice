#!/bin/bash
# Guest-only reproduction of “the login window of a captive network never appears”. A fake portal on an alias address of en0 answers
# DNS for every name and serves a login page; the service's DNS points at it, as a portal
# network's DHCP would. macOS checks for a portal with a connection bound to en0, so its
# lookup uses en0's scoped resolver: `scopedprobe` does the same. Each core in CORES runs
# enhanced mode in turn; the probe must still reach the portal while it runs.
set -u
[ "${SLUICE_VM_GUEST:-}" = 1 ] || { echo 'Use run-t86.sh --test captive' >&2; exit 2; }
cd "$(dirname "$0")"
here=$PWD
mkdir -p logs
rm -f logs/done
exec > logs/captive-output.txt 2>&1
. ./guest-common.sh
portal=${PORTAL_IP:-192.168.64.250}
service=$(networksetup -listallnetworkservices | sed -n 2p)
original_dns=$(networksetup -getdnsservers "$service")
restore_dns() {
  if [[ "$original_dns" == *"aren't any"* ]]; then sudo networksetup -setdnsservers "$service" Empty
  else local servers=(); while IFS= read -r v; do servers+=("$v"); done <<< "$original_dns"; sudo networksetup -setdnsservers "$service" "${servers[@]}"; fi
}
finish() {
  sudo pkill -INT -f 'run .*captive.conf' 2>/dev/null; sleep 6
  sudo pkill -f fakeportal 2>/dev/null
  restore_dns
  sudo ifconfig en0 -alias "$portal" 2>/dev/null
  echo "$fails" > logs/done
}
trap finish EXIT
( sleep 900; sudo pkill -INT -f 'run .*captive.conf'; restore_dns ) & 

cat > captive.conf <<CONF
[General]
loglevel = info
enhanced-mode = true
api-listen = 127.0.0.1:$port
dns-server = system
[Rule]
FINAL,DIRECT
CONF

probe() { ./scopedprobe en0 2>&1 | tail -1; }
# macOS runs its own portal check on Wi-Fi only; the guest has Ethernet, so `scopedprobe`
# stands in for it (same interface binding, same scoped resolver).

section "the portal network without Sluice"
sudo ifconfig en0 alias "$portal" netmask 255.255.255.255
sudo ./fakeportal "$portal" > logs/portal.log 2>&1 &
sleep 1
sudo networksetup -setdnsservers "$service" "$portal"
sleep 2
result=$(probe); info "probe: $result"
check "without Sluice the en0-bound probe reaches the portal" "[[ '$result' == *portal* ]]" "$result"
scutil --dns > logs/dns-without.txt

# `candidate`, not `core`: guest-common.sh's $core is the helper's core path.
for candidate in ${CORES:-sluice}; do
  section "enhanced mode with $candidate"
  sudo networksetup -setdnsservers "$service" "$portal"
  sleep 2
  check "$candidate: before it starts the probe reaches the portal" "[[ '$(probe)' == *portal* ]]"
  sudo "./$candidate" run "$here/captive.conf" > "logs/$candidate-core.log" 2>&1 &
  check "$candidate API ready" ready
  sleep 4
  scutil --dns > "logs/dns-$candidate.txt"
  info "en0 scoped resolver: $(awk '/scoped/{s=1} s && /nameserver/{print $3; exit}' "logs/dns-$candidate.txt")"
  result=$(probe); info "probe: $result"
  check "$candidate: the en0-bound probe still reaches the portal" "[[ '$result' == *portal* ]]" "$result"
  unscoped=$(curl -s -m 10 http://captive.apple.com/hotspot-detect.html | head -c 120)
  info "unscoped fetch: $unscoped"
  check "$candidate: ordinary lookups still go through Sluice" "grep -q 'captive.apple.com' 'logs/$candidate-core.log'"
  sudo pkill -INT -f 'run .*captive.conf'
  for _ in $(seq 40); do pgrep -f 'run .*captive.conf' > /dev/null || break; sleep 0.5; done
  check "$candidate stopped" "! pgrep -f 'run .*captive.conf' > /dev/null"
done

# Todo 7 (docs/development.md): with the kill switch on, does the portal still reach people?
# No core runs here, so the kill switch passes only loopback and local networks, as it does for
# everything but the core while one runs. A portal on a local address (the gateway's, as here)
# passes; a network that catches requests to a public address (the system's own check goes to
# captive.apple.com, 17.253.144.10) is refused at once by pf on en0, so the check fails and the
# login window would not come.
section "kill switch on: the system's portal check"
install_helper
"$helper" client killswitch on; sleep 3
sudo pfctl -a com.apple/250.SluiceGuard -s rules 2>/dev/null > logs/killswitch-rules.txt
result=$(probe); info "probe with the kill switch: $result"
check "a portal on a local address is reached through the kill switch" "[[ '$result' == *portal* ]]" "$result"
# Whether the request leaves en0 at all: pf on macOS drops a refused outbound connection rather
# than answering it, so curl times out either way (the guest has no internet); a capture says.
left_en0() {
  sudo tcpdump -n -i en0 -c 1 "tcp[tcpflags] & tcp-syn != 0 and dst host 17.253.144.10" > /tmp/syn.txt 2>/dev/null & local dump=$!
  sleep 1; curl -s -m 4 --interface en0 -o /dev/null http://17.253.144.10/hotspot-detect.html
  sleep 1; sudo kill "$dump" 2>/dev/null; wait "$dump" 2>/dev/null
  grep -q "17.253.144.10" /tmp/syn.txt
}
if left_en0; then sent=yes; else sent=no; fi
info "en0-bound request to a public address left en0 with the kill switch: $sent"
check "a request to a public address on en0 is stopped by the kill switch (reproduced)" "[ $sent = no ]"
"$helper" client killswitch off; sleep 2
if left_en0; then sent=yes; else sent=no; fi
info "the same request without the kill switch left en0: $sent"
check "without the kill switch it leaves en0" "[ $sent = yes ]"

# The fix: while a core runs and its web-login check
# sees a login page, the kill switch lets through the system's check by its own account
# (_captiveagent), the login page's addresses (here the public 203.0.113.10 the redirect names)
# on 80/443, and nothing else: no other address, no other port, no other account.
section "kill switch on, a core running: only the web login passes"
public_portal=203.0.113.10
sudo pkill -f fakeportal; sleep 1
sudo ./fakeportal "$portal" "http://$public_portal/login" > logs/portal-redirect.log 2>&1 &
sleep 1
"$helper" client killswitch on; sleep 2
"$helper" client start "$here/captive.conf" > logs/helper-start.txt 2>&1
check "the helper started a core" "grep -q 'core pid' logs/helper-start.txt" "$(cat logs/helper-start.txt)"
check "core API ready" ready
pass_rules() { sudo pfctl -a com.apple/250.SluiceGuard/captive -s rules 2>/dev/null; }
for _ in $(seq 40); do pass_rules | grep -q "$public_portal" && break; sleep 1; done
pass_rules > logs/captive-pass.txt; info "pass: $(tr '\n' ' ' < logs/captive-pass.txt)"
check "the core's verdict opened the pass with the login page's public address" "grep -q '$public_portal' logs/captive-pass.txt"
sudo pfctl -a com.apple/250.SluiceGuard -s rules > logs/killswitch-rules-core.txt 2>/dev/null
check "the kill switch mounts the pass before its block" "grep -n 'anchor \"captive\"' logs/killswitch-rules-core.txt | grep -q ." "$(cat logs/killswitch-rules-core.txt)"
# Whether a SYN from `who` (me, root or a system account) to dst:port leaves en0.
leaves() {
  local who=$1 dst=$2 port=$3
  sudo tcpdump -n -i en0 -c 1 "tcp[tcpflags] & tcp-syn != 0 and dst host $dst and dst port $port" > /tmp/syn.txt 2>/dev/null & local dump=$!
  sleep 1
  case $who in
    me) curl -s -m 3 --interface en0 -o /dev/null "http://$dst:$port/" ;;
    *) sudo -u "$who" /usr/bin/curl -s -m 3 --interface en0 -o /dev/null "http://$dst:$port/" ;;
  esac
  sleep 1; sudo kill "$dump" 2>/dev/null; wait "$dump" 2>/dev/null
  grep -q "$dst" /tmp/syn.txt
}
expect() { # expect yes|no who dst port what
  if leaves "$2" "$3" "$4"; then got=yes; else got=no; fi
  check "$5 ($2 -> $3:$4 leaves en0: $got)" "[ $got = $1 ]"
}
expect yes _captiveagent 17.253.144.10 80 "the system's check gets out"
expect yes _captiveagent 17.253.144.10 443 "the system's check over HTTPS gets out"
expect yes me "$public_portal" 80 "the login window reaches the login page"
expect yes me "$public_portal" 443 "the login page over HTTPS"
expect no me 198.51.100.7 443 "any other public address stays shut (a guarded service's, say)"
expect no me 17.253.144.10 80 "Apple's check address is the system account's only"
expect no me "$public_portal" 22 "the login page on another port stays shut"
expect no root 198.51.100.7 80 "root stays shut"
expect no _captiveagent 198.51.100.7 22 "the system account only on 80 and 443"
expect no _mdnsresponder 198.51.100.7 80 "mDNSResponder only to the network's DNS, on 53"
# Logged in: the core's check sees Apple's page, the pass goes.
curl -s -m 5 --interface en0 -o /dev/null "http://$portal/login"
for _ in $(seq 30); do curl -s -m 5 -X POST -H "Authorization: Bearer $(token)" "http://127.0.0.1:$port/v1/network/check" > /dev/null; pass_rules | grep -q . || break; sleep 2; done
check "logged in: the pass is cleared" "! pass_rules | grep -q ."
expect yes _captiveagent 17.253.144.10 80 "after the login the system's check still gets out, so macOS sees the login done"
expect no me "$public_portal" 80 "after the login the login page's pass is gone"
# A core that stops while a login page is up takes its pass with it.
sudo pkill -f fakeportal; sleep 1
sudo ./fakeportal "$portal" "http://$public_portal/login" > logs/portal-redirect2.log 2>&1 &
sleep 1
for _ in $(seq 30); do curl -s -m 5 -X POST -H "Authorization: Bearer $(token)" "http://127.0.0.1:$port/v1/network/check" > /dev/null; pass_rules | grep -q "$public_portal" && break; sleep 2; done
check "a login page again: the pass is back" "pass_rules | grep -q '$public_portal'"
"$helper" client stop > /dev/null 2>&1; sleep 3
check "the core stopped: the pass is cleared" "! pass_rules | grep -q ."
expect no me "$public_portal" 80 "no core, no pass"
"$helper" client killswitch off; sleep 1
sudo launchctl bootout "system/$label" 2>/dev/null

