#!/bin/bash
# Guest-only reproduction of “the login window of a captive network never appears”
# (docs/design-notes.md “认证网络与系统 DNS”). A fake portal on an alias address of en0 answers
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

for core in ${CORES:-sluice}; do
  section "enhanced mode with $core"
  sudo networksetup -setdnsservers "$service" "$portal"
  sleep 2
  check "$core: before it starts the probe reaches the portal" "[[ '$(probe)' == *portal* ]]"
  sudo "./$core" run "$here/captive.conf" > "logs/$core-core.log" 2>&1 &
  check "$core API ready" ready
  sleep 4
  scutil --dns > "logs/dns-$core.txt"
  info "en0 scoped resolver: $(awk '/scoped/{s=1} s && /nameserver/{print $3; exit}' "logs/dns-$core.txt")"
  result=$(probe); info "probe: $result"
  check "$core: the en0-bound probe still reaches the portal" "[[ '$result' == *portal* ]]" "$result"
  unscoped=$(curl -s -m 10 http://captive.apple.com/hotspot-detect.html | head -c 120)
  info "unscoped fetch: $unscoped"
  check "$core: ordinary lookups still go through Sluice" "grep -q 'captive.apple.com' 'logs/$core-core.log'"
  sudo pkill -INT -f 'run .*captive.conf'
  for _ in $(seq 40); do pgrep -f 'run .*captive.conf' > /dev/null || break; sleep 0.5; done
  check "$core stopped" "! pgrep -f 'run .*captive.conf' > /dev/null"
done
