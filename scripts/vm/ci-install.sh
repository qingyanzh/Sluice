#!/bin/bash
# Installs or removes the launchd agent that runs the local VM CI (scripts/vm/ci-watch.sh every
# 5 minutes, as this user). It only starts and stops Tart VMs; it changes nothing in this Mac's
# network, proxy settings or Sluice installation.
#
#   scripts/vm/ci-install.sh              install (or update) and start; SLUICE_CI_* variables
#                                         set now are kept (e.g. SLUICE_CI_WAIT_FOR=none)
#   scripts/vm/ci-install.sh --uninstall  stop and remove
#   scripts/vm/ci-install.sh --status     show whether it is loaded, and the last results
set -euo pipefail
cd "$(dirname "$0")/../.."
repo=$PWD
source scripts/vm/ci-common.sh
label=dev.sluice.ci
plist=$HOME/Library/LaunchAgents/$label.plist
domain=gui/$(id -u)

case ${1:-} in
  --uninstall)
    launchctl bootout "$domain/$label" 2>/dev/null || true
    rm -f "$plist"
    echo "removed $label"
    exit 0
    ;;
  --status)
    launchctl print "$domain/$label" 2>/dev/null | grep -E '^\s+(state|last exit code|run interval)' || echo "$label is not loaded"
    tail -n 5 "$CI_HOME/history.tsv" 2>/dev/null || true
    exit 0
    ;;
  "") ;;
  *) echo "usage: $0 [--uninstall|--status]" >&2; exit 2 ;;
esac

ci_vm_exists "$CI_VM" || { echo "no CI image $CI_VM: run scripts/vm/ci-prepare.sh first" >&2; exit 1; }
mkdir -p "$CI_HOME" "$(dirname "$plist")"
# SLUICE_CI_* settings given at install time (scripts/vm/ci-common.sh) stay with the agent.
overrides=$( (env | grep '^SLUICE_CI_' || true) | sed -E 's#^([^=]*)=(.*)$#<key>\1</key><string>\2</string>#' | tr -d '\n')
path="$(dirname "$(command -v tart)"):$(dirname "$(command -v cargo)"):/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$repo/scripts/vm/ci-watch.sh</string></array>
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>Nice</key><integer>5</integer>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>$path</string>$overrides</dict>
  <key>StandardOutPath</key><string>$CI_HOME/watch.log</string>
  <key>StandardErrorPath</key><string>$CI_HOME/watch.log</string>
</dict>
</plist>
PLIST
launchctl bootout "$domain/$label" 2>/dev/null || true
launchctl bootstrap "$domain" "$plist"
echo "installed $label: checks main every 5 minutes; results in ci-logs/local-ci/, log in $CI_HOME/watch.log"
