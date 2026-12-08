#!/bin/bash
# Guest-only (run INSIDE the test VM): puts the VM's network into one state of the network
# verdict, for checking the pages in a real window (docs/acceptance.md 1.1.2).
#
#   state.sh normal    the internet answers (see below), no portal, the group on DIRECT
#   state.sh exit      as normal, the group on the dead node, traffic through it
#   state.sh internet  the internet does not answer, direct traffic to two destinations
#   state.sh captive   a login page answers the network's DNS and HTTP (fakeportal)
#   state.sh offline   en0 down for $2 seconds (default 90), then up again; ssh drops meanwhile
#   state.sh confirm   en0 up, the internet not proven and nothing using it: the core keeps confirming
#   state.sh restore   everything back as the VM was (no pf rules, no aliases, the network's DNS)
#
# The VM has no real internet (its NAT through the host is blocked: 1.1 of acceptance.md), so
# "the internet answers" is made here: 1.1.1.1, one of the core's own probe addresses
# (`netstate::PROBES`), is put on en0, so the core's first hop to it is refused, which proves
# the first hop (a refusal reaches, rule 3). pf drops everything else leaving en0 beyond the
# VM's own subnet, so a broken internet looks the same whatever the host does.
set -u
cd "$(dirname "$0")"
port=${SLUICE_API_PORT:-6170}
group=${SLUICE_GROUP:-Proxy}
portal=192.168.64.250
service=$(networksetup -listallnetworkservices | sed -n 2p)
token() { cat "$HOME/Library/Application Support/Sluice/api-token-$port" 2>/dev/null; }
api() { curl -s -m 10 -X "${2:-GET}" -H "Authorization: Bearer $(token)" "http://127.0.0.1:$port$1"; }
proxy="http://127.0.0.1:${SLUICE_HTTP_PORT:-6252}"

pf_block() {
  echo "block drop out quick on en0 inet from any to ! 192.168.64.0/24" | sudo -n pfctl -q -a com.apple/verdict -f - 2>/dev/null
  sudo -n pfctl -q -E > /dev/null 2>&1 || true
}
pf_clear() { sudo -n pfctl -q -a com.apple/verdict -F all 2>/dev/null || true; }
internet_on() { ifconfig en0 | grep -q 'inet 1.1.1.1 ' || sudo -n ifconfig en0 alias 1.1.1.1 netmask 255.255.255.255; }
internet_off() { sudo -n ifconfig en0 -alias 1.1.1.1 2>/dev/null || true; }
portal_on() {
  ifconfig en0 | grep -q "inet $portal " || sudo -n ifconfig en0 alias "$portal" netmask 255.255.255.255
  pgrep -f fakeportal > /dev/null || { sudo -n ./fakeportal "$portal" > portal.log 2>&1 & sleep 1; }
  sudo -n networksetup -setdnsservers "$service" "$portal"
}
portal_off() {
  sudo -n pkill -f fakeportal 2>/dev/null
  # Only when the portal set it: a DNS change is a new network to the core (a new generation).
  networksetup -getdnsservers "$service" | grep -qx "$portal" && sudo -n networksetup -setdnsservers "$service" Empty
  sudo -n ifconfig en0 -alias "$portal" 2>/dev/null || true
}
select_node() { api "/v1/policies/$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$group")?select=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$1")" POST > /dev/null; }
recheck() { api /v1/network/check POST > /dev/null; }
verdict() { api /v1/status | python3 -c '
import json, sys
p = json.load(sys.stdin).get("path") or {}
layers = ["%s=%s%s" % (l["layer"], l["state"], ":" + l["code"] if l.get("code") else "") for l in p.get("layers", [])]
print(json.dumps(p.get("verdict")), " ".join(layers))'; }

case "${1:-}" in
  normal)
    sudo -n ifconfig en0 up; portal_off; pf_block; internet_on; select_node DIRECT; sleep 1; recheck ;;
  exit)
    sudo -n ifconfig en0 up; portal_off; pf_block; internet_on; select_node "${SLUICE_DEAD_NODE:-HK 01}"
    # Two failures of the node's own stage make the exit fail (`netstate` exit layer).
    for host in example.com example.org example.net; do curl -s -m 12 -o /dev/null -x "$proxy" "http://$host/"; done
    recheck ;;
  internet)
    sudo -n ifconfig en0 up; portal_off; internet_off; pf_block; select_node DIRECT
    # First hops to two destinations time out: the core suspects the internet and its probe confirms.
    for target in 93.184.215.14 203.0.113.20 198.51.100.30; do curl -s -m 8 -o /dev/null -x "$proxy" "http://$target/" & done; wait
    sleep 4; recheck ;;
  captive)
    sudo -n ifconfig en0 up; internet_off; pf_block; portal_on; select_node DIRECT; sleep 1; recheck ;;
  login)
    curl -s -m 5 -o /dev/null "http://$portal/login"; portal_off; internet_on; sleep 1; recheck ;;
  offline)
    sudo -n ifconfig en0 down; sleep "${2:-90}"; sudo -n ifconfig en0 up ;;
  confirm)
    sudo -n ifconfig en0 up; portal_off; internet_off; pf_block; select_node DIRECT ;;
  restore)
    sudo -n ifconfig en0 up; portal_off; internet_off; pf_clear ;;
  verdict) verdict ;;
  *) sed -n 2,13p "$0" >&2; exit 2 ;;
esac
