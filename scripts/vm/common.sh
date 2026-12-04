#!/bin/bash
# Shared by scripts/vm/*.sh on the host: which VM, how to reach it.
#
# The VM is a Tart macOS guest with its own network stack (routes, DNS, pf, utun), so enhanced
# mode, the kill switch and crash recovery run there without touching this Mac's network.

VM=${SLUICE_VM:-sluice-test}
# The untouched copy `prepare.sh` leaves behind; `run-t86.sh --fresh` starts from it.
VM_CLEAN=${SLUICE_VM_CLEAN:-$VM-clean}
VM_IMAGE=${SLUICE_VM_IMAGE:-ghcr.io/cirruslabs/macos-golden-gate-base:latest}
VM_MEMORY_GB=${SLUICE_VM_MEMORY_GB:-20}
VM_CPUS=${SLUICE_VM_CPUS:-10}
VM_DISK_GB=${SLUICE_VM_DISK_GB:-80}
VM_KEY=${SLUICE_VM_KEY:-$HOME/.ssh/sluice-vm}
# The account Cirrus Labs images log in with.
VM_USER=${SLUICE_VM_USER:-admin}
VM_LOG_DIR=${SLUICE_VM_LOG_DIR:-$HOME/Library/Logs/Sluice/vm}

vm_exists() { tart list --quiet 2>/dev/null | grep -qx "$1"; }

vm_running() { tart list --format json 2>/dev/null | python3 -I -c '
import json, sys
name = sys.argv[1]
print("yes" if any(v.get("Name") == name and v.get("State") == "running" for v in json.load(sys.stdin)) else "")
' "$VM" | grep -q yes; }

# Starts the VM without a window (logs in $VM_LOG_DIR) unless it already runs.
vm_start() {
  vm_running && return 0
  mkdir -p "$VM_LOG_DIR"
  nohup tart run --no-graphics "$VM" > "$VM_LOG_DIR/$VM-run.log" 2>&1 &
  disown
}

vm_ip() { tart ip --wait 180 "$VM"; }

# The VM's address changes between runs and its host key with every fresh copy: neither is
# recorded, and only this key logs in.
vm_ssh_options() {
  echo -i "$VM_KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=15
}

vm_ssh() {
  local ip
  ip=$(vm_ip) || return 1
  # shellcheck disable=SC2046
  ssh $(vm_ssh_options) "$VM_USER@$ip" "$@"
}

vm_scp() {
  local ip
  ip=$(vm_ip) || return 1
  # Arguments: local files..., then the remote directory.
  local target=${*: -1}
  # shellcheck disable=SC2046
  scp -q $(vm_ssh_options) "${@:1:$#-1}" "$VM_USER@$ip:$target"
}

vm_wait_ssh() {
  for _ in $(seq 60); do
    vm_ssh true 2>/dev/null && return 0
    sleep 3
  done
  echo "the VM does not answer over SSH" >&2
  return 1
}
