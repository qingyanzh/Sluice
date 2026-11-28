#!/bin/bash
# Creates the macOS VM for real Helper and enhanced-mode tests (docs/test-matrix.md T-86),
# so they never change this Mac's network. Run once; `run-t86.sh` uses it afterwards.
#
#   scripts/vm/prepare.sh            create $SLUICE_VM (default sluice-test) and its clean copy
#   scripts/vm/prepare.sh --recreate delete both and start over
#
# Downloads Tart (Homebrew, openai/tools) and the macOS image (about 25 GB) the first time. Sizes:
# SLUICE_VM_MEMORY_GB (20), SLUICE_VM_CPUS (10), SLUICE_VM_DISK_GB (80); the image with
# SLUICE_VM_IMAGE. The guest's admin account gets this Mac's key $SLUICE_VM_KEY
# (~/.ssh/sluice-vm, created if missing) through Tart's guest agent, so no password is typed.
set -euo pipefail
cd "$(dirname "$0")/../.."
. scripts/vm/common.sh

if ! command -v tart > /dev/null; then
  echo "== installing Tart"
  # Tart moved from cirruslabs/cli to the openai/tools tap.
  brew install openai/tools/tart
fi

if [[ ${1:-} == --recreate ]]; then
  tart stop "$VM" 2>/dev/null || true
  tart delete "$VM" 2>/dev/null || true
  tart delete "$VM_CLEAN" 2>/dev/null || true
fi

if vm_exists "$VM"; then
  echo "== $VM exists; only refreshing its settings and the clean copy"
else
  echo "== cloning $VM_IMAGE into $VM (the first download takes a while)"
  tart clone "$VM_IMAGE" "$VM"
fi

tart stop "$VM" 2>/dev/null || true
tart set "$VM" --memory $((VM_MEMORY_GB * 1024)) --cpu "$VM_CPUS" --disk-size "$VM_DISK_GB"
echo "== $VM: ${VM_MEMORY_GB} GB memory, $VM_CPUS CPUs, ${VM_DISK_GB} GB disk"

[[ -f $VM_KEY ]] || ssh-keygen -q -t ed25519 -N '' -C sluice-vm -f "$VM_KEY"

vm_start
ip=$(vm_ip)
echo "== $VM is up at $ip"

# The guest agent answers before SSH is configured for the key.
for _ in $(seq 60); do tart exec "$VM" true 2>/dev/null && break; sleep 3; done
tart exec -i "$VM" /bin/sh -c 'mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys &&
  chmod 600 ~/.ssh/authorized_keys && key=$(cat) && (grep -qxF "$key" ~/.ssh/authorized_keys || echo "$key" >> ~/.ssh/authorized_keys)' \
  < "$VM_KEY.pub" || {
    echo "Tart's guest agent did not answer. Add the key yourself, then run this again:" >&2
    echo "  ssh-copy-id -i $VM_KEY.pub $VM_USER@$ip" >&2
    exit 1
  }
vm_wait_ssh

echo "== configuring the guest"
vm_ssh 'bash -s' <<'GUEST'
set -e
sudo -n true || { echo "the guest account needs passwordless sudo" >&2; exit 1; }
# Never sleep in the middle of a test.
sudo pmset -a sleep 0 displaysleep 0 disksleep 0 > /dev/null
# tun-check.sh uses python3 (STUN/NTP checks) and dig.
if ! xcode-select -p > /dev/null 2>&1; then
  echo "warning: no Command Line Tools in the guest; python3 checks in tun-check.sh will fail" >&2
fi
command -v dig > /dev/null || echo "warning: no dig in the guest" >&2
for tool in /Applications/Surge.app /Applications/ClashX.app /Applications/Stash.app; do
  [ -e "$tool" ] && echo "warning: $tool is installed in the guest" >&2
done
sw_vers
echo "memory: $(( $(sysctl -n hw.memsize) / 1073741824 )) GB, CPUs: $(sysctl -n hw.ncpu)"
GUEST

echo "== keeping a clean copy as $VM_CLEAN"
tart stop "$VM"
tart delete "$VM_CLEAN" 2>/dev/null || true
tart clone "$VM" "$VM_CLEAN"
echo "Ready. Run scripts/vm/run-t86.sh (add --fresh to start from $VM_CLEAN)."
