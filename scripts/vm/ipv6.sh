#!/bin/bash
# T-87 (docs/test-matrix.md): enhanced mode's IPv6 follows the network, both ways, in place.
# Runs INSIDE the test VM (scripts/vm/run-t86.sh --test ipv6 copies it there), as the guest's
# admin account with passwordless sudo. It changes the guest's IPv6 configuration, routes and DNS;
# never run it on a Mac in daily use. Writes logs/ipv6-output.txt and logs/done.
#
# The network shapes come from a manual IPv6 configuration on the guest's Ethernet service, whose
# router the system records while the address is taken away and put back with ifconfig:
# - router, no address beyond link-local: what a router advertising a default route but no
#   prefix gives (where WeChat's images stopped loading). Apps must get "no route to host" at once;
# - router and an address: IPv6 the tunnel captures, after it has held for ipv6net::SETTLE;
# - no IPv6 at all.
set -u
cd "$(dirname "$0")"
here=$PWD
mkdir -p logs
rm -f logs/done
exec > logs/ipv6-output.txt 2>&1

. ./guest-common.sh

service=$(networksetup -listallnetworkservices | sed -n 2p)
address=fd00:64::10 router=fd00:64::1
restore_ipv6() { sudo networksetup -setv6automatic "$service" > /dev/null 2>&1; }
watch_pid=""
trap 'test -z "$watch_pid" || kill "$watch_pid" 2>/dev/null; cleanup; restore_ipv6; echo "$fails" > logs/done' EXIT
( sleep 600; echo "!! watchdog: the IPv6 test took over 10 minutes"; cleanup; restore_ipv6 ) & watchdog=$!

router_recorded() { scutil <<< "show State:/Network/Global/IPv6" | grep -q "Router : $router"; }
# The system records the manual router a moment after the address is up: taking the address
# away before that leaves no IPv6 state at all, another shape than the one this sets up.
router_only() {
  sudo networksetup -setv6manual "$service" "$address" 64 "$router"
  for _ in $(seq 30); do router_recorded && break; sleep 0.5; done
  sudo ifconfig en0 inet6 "$address" delete 2>/dev/null; sleep 1
}
add_address() { sudo ifconfig en0 inet6 "$address" prefixlen 64 alias; }
drop_address() { sudo ifconfig en0 inet6 "$address" delete; }
ipv6_state() { api /v1/status | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["capabilities"].get("ipv6", {}).get("state", "-"))' 2>/dev/null; }
tunnel() { ifconfig | awk '/^utun/ { name = $1 } /inet 100\.100\.0\.1 / { sub(":", "", name); print name; exit }'; }
held_routes() { netstat -rn -f inet6 | awk -v t="$(tunnel)" '($1 == "::/1" || $1 == "8000::/1") && $3 ~ /B/ && $NF == t' | wc -l | tr -d ' '; }
captured_routes() { netstat -rn -f inet6 | awk -v t="$(tunnel)" '($1 == "::/1" || $1 == "8000::/1") && $3 !~ /B/ && $NF == t' | wc -l | tr -d ' '; }
any_tunnel_routes() { netstat -rn -f inet6 | awk '($1 == "::/1" || $1 == "8000::/1")' | wc -l | tr -d ' '; }
tunnel_has() { ifconfig "$(tunnel)" 2>/dev/null | grep -q "inet6 $1[ %]"; }
our_scoped_default() { netstat -rn -f inet6 | awk -v r="$router" '$1 == "default" && $2 == r && $3 ~ /I/ && $NF == "en0"' | wc -l | tr -d ' '; }
# Addresses beyond link-local and loopback on any interface: what tells apps the Mac has IPv6.
claimed_ipv6() { ifconfig | awk '/inet6/ && $2 !~ /^fe80/ && $2 != "::1" { print $2 }' | tr '\n' ' '; }
# errno and milliseconds of a TCP connect and a UDP send to one of WeChat's IPv6 image servers.
probe() {
  python3 -I - <<'PY'
import errno, socket, time
target = ("2409:8c20:6ed1:133:20::", 443)
out = []
for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
    s = socket.socket(socket.AF_INET6, kind); s.settimeout(3)
    started = time.monotonic()
    try:
        if kind == socket.SOCK_STREAM: s.connect(target)
        else: s.sendto(b"x" * 32, target)
        code = "sent" if kind == socket.SOCK_DGRAM else "connected"
    except OSError as e:
        code = errno.errorcode.get(e.errno, str(e.errno)) if e.errno else "timeout"
    out.append("%s:%s:%d" % ("tcp" if kind == socket.SOCK_STREAM else "udp", code, (time.monotonic() - started) * 1000))
print(" ".join(out))
PY
}
unreachable_at_once() { local p; p=$(probe); echo "probe: $p"; [[ $p == tcp:EHOSTUNREACH:* && $p == *udp:EHOSTUNREACH:* ]] && python3 -I -c 'import sys; sys.exit(any(int(x.split(":")[2]) > 200 for x in sys.argv[1].split()))' "$p"; }
wait_state() { local want=$1 limit=$2 started=$SECONDS; while (( SECONDS - started < limit )); do [ "$(ipv6_state)" = "$want" ] && { echo "$((SECONDS - started))"; return 0; }; sleep 1; done; echo "$((SECONDS - started))"; return 1; }

section "install the helper"
cleanup
restore_ipv6
upstream=$(ipconfig getoption en0 domain_name_server 2>/dev/null)
upstream=${upstream:-192.168.64.1}
write_profile() {
  cat > "$1" <<CONF
[General]
loglevel = info
enhanced-mode = true
api-listen = 127.0.0.1:$port
fake-ip-range = 100.100.0.0/16
dns-server = $upstream
$2

[Rule]
FINAL,DIRECT
CONF
  chmod 644 "$1"
}
write_profile ipv6.conf ""
write_profile ipv6-off.conf "ipv6 = false"
export SLUICE_CHECK_FAKE_RANGE=100.100.0.0/16 SLUICE_CHECK_ENCRYPTED_DNS=0 SLUICE_CHECK_IP=skip
install_helper

section "a router but no address (a router advertising a default route without a prefix)"
router_only
scutil <<< "show State:/Network/Global/IPv6"; ifconfig en0 | grep inet6
check "the system records the router" "router_recorded"
check "en0 has no address beyond link-local" "! ifconfig en0 | grep -q 'inet6 $address'"
mark=$(log_mark)
check "enhanced mode starts" "start '$here/ipv6.conf'"
echo "tunnel $(tunnel)"; netstat -rn -f inet6 | grep -E '^(::/1|8000::/1|default)'
check "IPv6 is held back, not captured" "[ \"\$(ipv6_state)\" = held ]" "state $(ipv6_state)"
check "both halves are blackholes on the tunnel" "[ \"\$(held_routes)\" = 2 ] && [ \"\$(captured_routes)\" = 0 ]"
check "the tunnel holds only fe80::1" "tunnel_has fe80::1 && ! tunnel_has fdfe:dcba:9876::1"
check "no interface claims IPv6" "[ -z \"\$(claimed_ipv6)\" ]" "$(claimed_ipv6)"
check "IPv6 TCP and UDP get 'no route to host' at once" "unreachable_at_once"

section "the running coordinator repairs a removed IPv6 barrier"
sudo route -n delete -inet6 -net ::/1 -interface "$(tunnel)"
repaired=0
for _ in $(seq 10); do
  if [ "$(held_routes)" = 2 ]; then repaired=1; break; fi
  sleep 1
done
check "a removed blocking half is recreated without a network change" "[ '$repaired' = 1 ]"
check "restored blocking still refuses TCP and UDP immediately" "unreachable_at_once"
route_check_healthy() {
  api /v1/status | python3 -I -c 'import json,sys; c=json.load(sys.stdin)["self_checks"]["tunnel-routes"]; assert c["checked"] >= 5 and c["state"] == "passed" and not c["failed"] and not c["unknown"]'
}
check "route self-check is structured and no failure is hidden" route_check_healthy

# Observe the real routing table throughout BOTH transition directions. A generic internet
# connectivity test cannot detect a brief default-route escape. This needs no reachable peer.
rm -f logs/stop-ipv6-watch
python3 -I -u - <<'PYWATCH' > logs/ipv6-route-watch.json &
import json, pathlib, subprocess, time
checks = 0
bad = []
while not pathlib.Path("logs/stop-ipv6-watch").exists():
    for ip in ["2606:4700:4700::1111", "9000::1"]:
        p = subprocess.run(["/sbin/route", "-n", "get", "-inet6", ip], capture_output=True, text=True)
        checks += 1
        interface = next((s.split(":", 1)[1].strip() for s in p.stdout.splitlines() if s.strip().startswith("interface:")), "")
        if p.returncode or not interface.startswith("utun"):
            if len(bad) < 20: bad.append({"ip": ip, "interface": interface, "error": p.stderr})
    time.sleep(0.02)
print(json.dumps({"checks": checks, "bad": bad}))
PYWATCH
watch_pid=$!

section "an address arrives: captured once it has held"
add_address
took=$(wait_state captured 30); ok=$?
check "captured within 30 s" "[ $ok = 0 ]" "state $(ipv6_state) after ${took}s"
check "not before the settle time (10 s)" "[ ${took:-0} -ge 8 ]" "after ${took}s"
netstat -rn -f inet6 | grep -E '^(::/1|8000::/1|default)'
check "both halves route into the tunnel" "[ \"\$(captured_routes)\" = 2 ] && [ \"\$(held_routes)\" = 0 ]"
check "the tunnel holds fdfe:dcba:9876::1 and keeps its link-local address" "tunnel_has fdfe:dcba:9876::1 && tunnel_has fe80::1"
check "Sluice's own IPv6 has a default route scoped to en0" "[ \"\$(our_scoped_default)\" = 1 ]"

section "the address goes: held again at once"
drop_address
took=$(wait_state held 6); ok=$?
check "held within 6 s" "[ $ok = 0 ]" "state $(ipv6_state) after ${took}s"
netstat -rn -f inet6 | grep -E '^(::/1|8000::/1|default)'
check "both halves are blackholes again" "[ \"\$(held_routes)\" = 2 ] && [ \"\$(captured_routes)\" = 0 ]"
check "the tunnel gave up fdfe:dcba:9876::1" "tunnel_has fe80::1 && ! tunnel_has fdfe:dcba:9876::1"
check "the scoped IPv6 default route is gone" "[ \"\$(our_scoped_default)\" = 0 ]"
check "no interface claims IPv6" "[ -z \"\$(claimed_ipv6)\" ]" "$(claimed_ipv6)"
check "IPv6 TCP and UDP get 'no route to host' at once" "unreachable_at_once"

section "an address that comes and goes within the settle time changes nothing"
flap=$(log_mark)
add_address; sleep 4; drop_address; sleep 12
check "still held" "[ \"\$(ipv6_state)\" = held ] && [ \"\$(held_routes)\" = 2 ]"
check "no capture was logged" "! log_since $flap | grep -q 'IPv6 held -> captured'"

section "no IPv6 at all"
sudo networksetup -setv6off "$service"; sleep 4
check "still held" "[ \"\$(ipv6_state)\" = held ] && [ \"\$(held_routes)\" = 2 ]"
check "IPv6 TCP and UDP get 'no route to host' at once" "unreachable_at_once"
check "netops refused nothing" "! log_since $mark | grep -q 'sluice netops: refused'" "$(log_since "$mark" | grep 'sluice netops: refused' | head -3)"
log_since "$mark" | grep -E 'IPv6 |held back|captured' || true

touch logs/stop-ipv6-watch
wait "$watch_pid"; watch_pid=""
cat logs/ipv6-route-watch.json
check "both IPv6 halves stayed on the tunnel throughout every transition" "python3 -I -c 'import json; d=json.load(open(\"logs/ipv6-route-watch.json\")); assert d[\"checks\"] > 100 and not d[\"bad\"]'"
check "no temporary IPv6 barrier remains after successful transitions" "! netstat -rn -f inet6 | grep -E '^(::/2|4000::/2|8000::/2|c000::/2)[[:space:]]' | grep -q utun"

section "stop"
stop
check "no IPv6 route of Sluice's stays" "[ \"\$(any_tunnel_routes)\" = 0 ] && [ \"\$(our_scoped_default)\" = 0 ]"
./tun-check.sh after || fails=$((fails + 1))

section "a profile with ipv6 = false on a network that has IPv6"
sudo networksetup -setv6manual "$service" "$address" 64 "$router"; sleep 3
ifconfig en0 | grep inet6
check "enhanced mode starts" "start '$here/ipv6-off.conf'"
check "IPv6 is held back, not routed in to be refused" "[ \"\$(ipv6_state)\" = held ] && [ \"\$(held_routes)\" = 2 ]" "state $(ipv6_state)"
check "IPv6 TCP and UDP get 'no route to host' at once" "unreachable_at_once"
stop
./tun-check.sh after || fails=$((fails + 1))

kill "$watchdog" 2>/dev/null
echo; echo "-- core log (IPv6 lines)"; grep -E 'IPv6|ipv6' /Library/Logs/Sluice/core.log | tail -30
echo; [ $fails = 0 ] && echo "All IPv6 checks passed." || echo "$fails IPv6 check(s) failed."
