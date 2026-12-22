#!/bin/bash
# Shared by the offline CI runs in a VM, started by hand (scripts/vm/ci-*.sh). Process and limits: docs/acceptance.md 1.1.1.
#
# The CI VM never uses the network. The host fetches dependencies, the guest takes its network
# down before any check runs, so the result does not depend on this Mac's proxy or Wi-Fi.

CI_BASE=${SLUICE_CI_BASE:-sluice-test-clean}   # the plain macOS guest scripts/vm/prepare.sh made
CI_VM=${SLUICE_CI_VM:-sluice-ci}               # CI image: base + Xcode + Rust (ci-prepare.sh)
CI_RUN_VM=${SLUICE_CI_RUN_VM:-sluice-ci-run}   # disposable copy for one run
CI_MEMORY_GB=${SLUICE_CI_MEMORY_GB:-8}
CI_CPUS=${SLUICE_CI_CPUS:-6}
CI_HOME=${SLUICE_CI_HOME:-$HOME/Library/Caches/dev.sluice.ci}
CI_TIMEOUT_MIN=${SLUICE_CI_TIMEOUT_MIN:-120}
# Other VMs a CI run must not start beside (scripts/vm/common.sh), space-separated; "none" waits
# for none. Both test VMs: macOS allows two macOS guests at a time, and the CI VM would be a third.
CI_WAIT_FOR=${SLUICE_CI_WAIT_FOR:-sluice-test sluice-test-2}
[[ $CI_WAIT_FOR == none ]] && CI_WAIT_FOR=
SHARED="/Volumes/My Shared Files"

ci_vm_running() { tart list --format json 2>/dev/null | python3 -I -c '
import json, sys
print("yes" if any(v.get("Name") == sys.argv[1] and v.get("State") == "running" for v in json.load(sys.stdin)) else "")
' "$1" | grep -q yes; }

ci_vm_exists() { tart list --quiet 2>/dev/null | grep -qx "$1"; }

# Starts a VM without a window and waits for its guest agent (tart exec works without network).
ci_vm_start() {
  local vm=$1 log=$2
  shift 2
  nohup tart run --no-graphics --no-audio --no-clipboard "$@" "$vm" > "$log" 2>&1 &
  disown
  for _ in $(seq 100); do
    tart exec "$vm" true 2>/dev/null && return 0
    sleep 3
  done
  echo "the VM $vm does not answer through the guest agent" >&2
  return 1
}

ci_vm_stop() {
  tart stop --timeout 30 "$1" > /dev/null 2>&1 || true
}
