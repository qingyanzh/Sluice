#!/bin/bash
# Guest-only checks of the core's network path (docs/design-notes.md "网络结论的归属", stage 1):
# the rows of its state table the test VM can show. The guest reaches no public address (its
# NAT through this Mac is blocked), so the network stays unproven here: idle it must never read
# "internet down", a broken node is evidence only, and a fake portal must read "web login
# needed" until the login is done. Rows that need the internet (outage and recovery, a broken
# node beside a working network) are left to the network lab.
set -u
[ "${SLUICE_VM_GUEST:-}" = 1 ] || { echo 'Use run-t86.sh --test netpath' >&2; exit 2; }
cd "$(dirname "$0")"
here=$PWD
mkdir -p logs
rm -f logs/done
exec > logs/netpath-output.txt 2>&1
. ./guest-common.sh
portal=${PORTAL_IP:-192.168.64.250}
service=$(networksetup -listallnetworkservices | sed -n 2p)
original_dns=$(networksetup -getdnsservers "$service")
restore_dns() {
  if [[ "$original_dns" == *"aren't any"* ]]; then sudo networksetup -setdnsservers "$service" Empty
  else local servers=(); while IFS= read -r v; do servers+=("$v"); done <<< "$original_dns"; sudo networksetup -setdnsservers "$service" "${servers[@]}"; fi
}
finish() {
  sudo pkill -INT -f 'run .*netpath.conf' 2>/dev/null; sleep 6
  sudo pkill -f fakeportal 2>/dev/null
  restore_dns
  sudo ifconfig en0 -alias "$portal" 2>/dev/null
  echo "$fails" > logs/done
}
trap finish EXIT
( sleep 900; sudo pkill -INT -f 'run .*netpath.conf'; restore_dns ) &

# Everything goes to a node no one answers for (TEST-NET-1): its failures are the exit's.
cat > netpath.conf <<CONF
[General]
loglevel = info
enhanced-mode = true
api-listen = 127.0.0.1:$port
dns-server = system
[Proxy]
Dead = socks5, 192.0.2.1, 1080
[Rule]
FINAL,Dead
CONF

path() { api /v1/status | jq -c '.path'; }
# Waits up to $2 seconds for the jq test $1 on `path` to hold.
until_path() {
  for _ in $(seq "$2"); do path | jq -e "$1" > /dev/null && return 0; sleep 1; done
  echo "never: $1; path: $(path)"; diagnose; return 1
}
# Once: what the API did when it gave no path, and where the core's threads were.
diagnosed=0
diagnose() {
  [ $diagnosed = 0 ] || return 0
  diagnosed=1
  curl -s -m 20 -o logs/status-raw.json -w 'status %{http_code} in %{time_total}s\n' -H "Authorization: Bearer $(token)" "http://127.0.0.1:$port/v1/status" > logs/status-timing.txt 2>&1
  info "status: $(cat logs/status-timing.txt)"
  pid=$(pgrep -x sluice | tail -1)
  [ -n "$pid" ] && sudo sample "$pid" 3 -file "$here/logs/core-sample.txt" > /dev/null 2>&1
}
layer_is() { until_path ".layers[] | select(.layer == \"$1\") | $2" "${3:-1}"; }
verdict_is() { until_path ".verdict == $1" "${2:-1}"; }

section "core starts on a network without internet"
sudo "./sluice" run "$here/netpath.conf" > logs/core.log 2>&1 &
check "API ready" ready
check "path present with four layers" "until_path '.layers | length == 4' 5"
check "link ok from the dynamic store" "layer_is link '.state == \"ok\" and .source == \"dynamic_store\"' 10"
names_listed() { path | jq -r '.layers[] | .layer, .state, .source' | sort -u | while read -r n; do grep -qx "$n" network-path.txt || { echo "unlisted $n"; return 1; }; done; }
check "layer, state and source names are the contract's" names_listed
first_generation=$(path | jq '.generation')
info "path at start: $(path)"

section "idle and unproven: never 'internet down'"
never_failed() {
  for _ in $(seq 70); do path | jq -e '.layers[] | select(.layer == "internet") | .state == "failed"' > /dev/null && return 1; sleep 1; done
}
check "internet never failed in 70 s (probe addresses unreachable)" never_failed "$(path)"
check "internet unknown" "layer_is internet '.state == \"unknown\"'"
check "verdict is 'confirming', not a failure" "until_path '.verdict.state == \"unknown\"' 1"
check "background work settles after SETTLE" "api /v1/status | jq -e '.connectivity.ready == true and .connectivity.settled == true' > /dev/null"

section "a broken node while the network is unproven is evidence only"
# Wait for these three only: a bare `wait` would also wait for the core and the watchdog.
curls=()
for _ in 1 2 3; do curl -s -m 25 -o /dev/null http://203.0.113.5/ & curls+=($!); done
wait "${curls[@]}"
check "exit layer failed at the node with a K4 code" "layer_is exit '.state == \"failed\" and (.code | startswith(\"connection.\")) and .stage == \"node\" and .node == \"Dead\"' 20"
info "path with the dead node: $(path)"
check "verdict still 'confirming' the network, not the exit" "until_path '.verdict.state == \"unknown\" and .verdict.layer != \"exit\"' 1"
check "a node's failures do not fail the internet" "layer_is internet '.state == \"unknown\"'"

section "a portal network: web login needed"
sudo ifconfig en0 alias "$portal" netmask 255.255.255.255
sudo ./fakeportal "$portal" > logs/portal.log 2>&1 &
sleep 1
sudo networksetup -setdnsservers "$service" "$portal"
check "another resolver is a new generation" "until_path '.generation > $first_generation' 15"
check "captive layer failed by the plain-HTTP check, with a portal code" "layer_is captive '.state == \"failed\" and (.code | test(\"^network.captive_(redirect|rewrite)$\"))' 30"
info "path with the portal: $(path)"
check "verdict: web login needed" "verdict_is '{\"layer\":\"captive\",\"state\":\"failed\"}'"
check "background work waits for the login" "api /v1/status | jq -e '.connectivity.ready == false' > /dev/null"
check "the check asked the portal for Apple's page" "grep -q 'hotspot-detect' logs/portal.log"

section "login done, then asked to check again"
curl -s -m 5 -o /dev/null "http://$portal/login"
recheck() { curl -s -m 5 -X POST -H "Authorization: Bearer $(token)" "http://127.0.0.1:$port/v1/network/check" | jq -e '.layers | length == 4' > /dev/null; }
check "check again answers with the path" recheck
check "captive layer ok after the login" "layer_is captive '.state == \"ok\"' 20"

section "leaving the portal network"
restore_dns
sudo pkill -f fakeportal 2>/dev/null
check "a login page no longer in the verdict" "until_path '.verdict != {\"layer\":\"captive\",\"state\":\"failed\"}' 20"
info "final path: $(path)"
check "the verdict never blamed the exit while the network was unproven" "! grep -q 'network path failed exit' logs/core.log"
