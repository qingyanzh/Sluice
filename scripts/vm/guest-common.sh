#!/bin/bash
# Shared by the guest-side VM tests (t86.sh, ipv6.sh): runs INSIDE the test VM, sourced from the
# test's directory, which holds sluice, SluiceHelper, tun-check.sh, ci/api_auth.sh and
# record-core-cdhash.sh. Defines the checks, the API helpers and the helper's installation.

here=${here:-$PWD}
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

# Embeds the core's cdhashes in the helper, signs it and starts it as a launch daemon.
install_helper() {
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
  # A helper an earlier run left loaded would answer instead, with its own core path.
  sudo launchctl bootout "system/$label" 2>/dev/null && sleep 1
  sudo launchctl bootstrap system "$plist" || fail "launchctl bootstrap"
  hello=$("$helper" client hello); echo "$hello"
  check "helper protocol 10 answers as root" "[[ '$hello' == *'version 10'* && '$hello' == *'uid 0'* ]]"
}
