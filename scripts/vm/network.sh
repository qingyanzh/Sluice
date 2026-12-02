#!/bin/bash
# Guest-only network transition checks; never run on a daily-use host.
set -u
[ "${SLUICE_VM_GUEST:-}" = 1 ] || { echo 'Use run-t86.sh --test network' >&2; exit 2; }
cd "$(dirname "$0")"
here=$PWD
mkdir -p logs
rm -f logs/done
exec > logs/network-output.txt 2>&1
. ./guest-common.sh
service=$(networksetup -listallnetworkservices | sed -n 2p)
original_dns=$(networksetup -getdnsservers "$service")
core_pid=""
restore_dns() {
  if [[ "$original_dns" == *"aren't any"* ]]; then sudo networksetup -setdnsservers "$service" Empty
  else
    # Each server is a separate argument; these are addresses reported by networksetup.
    local servers=(); while IFS= read -r value; do servers+=("$value"); done <<< "$original_dns"
    sudo networksetup -setdnsservers "$service" "${servers[@]}"
  fi
}
stop_core() { if [ -n "$core_pid" ]; then kill "$core_pid" 2>/dev/null; wait "$core_pid" 2>/dev/null; core_pid=""; fi; }
finish() { stop_core; sudo ifconfig en0 up; restore_dns; echo "$fails" > logs/done; }
trap finish EXIT
# Detached rescue restores the guest even if the driver dies while en0 is down.
( sleep 180; sudo ifconfig en0 up; restore_dns; test -z "$core_pid" || kill "$core_pid" 2>/dev/null ) & watchdog=$!
reading() { api /v1/status | python3 -I -c 'import json,sys; s=json.load(sys.stdin); print(s["connectivity"][sys.argv[1]])' "$1" 2>/dev/null; }
wait_state() { for _ in $(seq 20); do [ "$(reading state)" = "$1" ] && return 0; sleep 1; done; return 1; }
wait_epoch() { for _ in $(seq 15); do local now; now=$(reading generation); [[ "$now" =~ ^[0-9]+$ ]] && [ "$now" -gt "$1" ] && return 0; sleep 1; done; return 1; }
for variant in minimal guarded; do
  section "$variant: the real core observes DNS, disconnect and recovery"
  cat > network.conf <<CONF
[General]
api-listen = 127.0.0.1:$port
loglevel = info
[Rule]
FINAL,DIRECT
CONF
  if [ "$variant" = guarded ]; then
    cat >> network.conf <<'CONF'
[Proxy]
Unavailable=http,127.0.0.1,9
[Egress Guard]
fixture=domains=fixture.invalid,mode=route,policy=Unavailable,expect-ip=198.51.100.9,udp=quic
CONF
  fi
  ./sluice run "$here/network.conf" > "logs/$variant-core.log" 2>&1 & core_pid=$!
  check "$variant API ready" ready
  sleep 3
  check "$variant primary service is structured" "api /v1/status | python3 -I -c 'import json,sys; assert isinstance(json.load(sys.stdin)[\"primary_service\"],bool)'"
  before=$(reading generation)
  sudo networksetup -setdnsservers "$service" 192.0.2.53
  check "$variant DNS changes advance the core generation" "wait_epoch '${before:-0}'"
  restore_dns
  sleep 3
  before=$(reading generation)
  sudo ifconfig en0 down
  check "$variant real disconnect is observed" 'wait_state offline'
  sudo ifconfig en0 up
  check "$variant reconnect advances the core generation" "wait_epoch '${before:-0}'"
  # Store convergence is checked rather than assuming that ifconfig completed DHCP.
  recovered=0
  for _ in $(seq 25); do state=$(reading state); if [ "$state" = connected ] || [ "$state" = online ]; then recovered=1; break; fi; sleep 1; done
  check "$variant physical connectivity returns" "[ '$recovered' = 1 ]"
  check "$variant core survives transitions" "kill -0 '$core_pid'"
  stop_core
  check "$variant test core stops" '! pgrep -x sluice > /dev/null'
done
kill "$watchdog" 2>/dev/null
[ "$fails" = 0 ] && echo 'All network transition checks passed.' || echo "$fails network check(s) failed."
exit "$fails"
