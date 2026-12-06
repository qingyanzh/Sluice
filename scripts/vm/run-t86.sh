#!/bin/bash
# Runs T-86 (docs/acceptance.md) in the test VM from scripts/vm/prepare.sh: builds the core and
# the helper here, copies them into the guest with the test files, runs scripts/vm/t86.sh
# there and brings its logs back to ci-logs/vm-t86/. This Mac's network is never changed.
#
#   scripts/vm/run-t86.sh           reuse the VM as it is
#   scripts/vm/run-t86.sh --fresh   start from the clean copy (no state from earlier runs)
#   scripts/vm/run-t86.sh --no-build  use the binaries already in target/ and apps/macos/.build
#   scripts/vm/run-t86.sh --test privacy run only offline privacy checks (including packet capture)
#   scripts/vm/run-t86.sh --test logvault check the helper's protected log store
#   scripts/vm/run-t86.sh --test fdstress look for a stray close of the core's netops channels under load
#   scripts/vm/run-t86.sh --test captive  reproduce a captive portal; SLUICE_VM_EXTRA_CORES="name=path …"
#                                         adds earlier cores to compare (e.g. sluice-2.1.8=/path/to/sluice)
#   scripts/vm/run-t86.sh --test netpath the core's network path without internet: idle, a dead node, a fake portal
#   scripts/vm/run-t86.sh --test ipv6 run T-87 (scripts/vm/ipv6.sh, IPv6 following the network) instead
#
# Exit status: the number of failed checks.
set -euo pipefail
cd "$(dirname "$0")/../.."
. scripts/vm/common.sh

fresh=0 build=1 test=t86
while [ $# -gt 0 ]; do
  case $1 in
    --fresh) fresh=1 ;;
    --no-build) build=0 ;;
    --test) test=${2:-}; shift ;;
    *) echo "usage: $0 [--fresh] [--no-build] [--test t86|ipv6|privacy|network|logvault|captive|fdstress|netpath]" >&2; exit 2 ;;
  esac
  shift
done
case $test in t86|ipv6|privacy|network|logvault|captive|fdstress|netpath) ;; *) echo "unknown test $test" >&2; exit 2 ;; esac

command -v tart > /dev/null || { echo "Tart is missing: run scripts/vm/prepare.sh first" >&2; exit 2; }
vm_exists "$VM" || { echo "no VM $VM: run scripts/vm/prepare.sh first" >&2; exit 2; }

if [[ $build == 1 ]]; then
  echo "== building the core and the helper"
  cargo build --release
  (cd apps/macos && swift build -c release --product SluiceHelper)
fi
helper=apps/macos/.build/release/SluiceHelper
core=target/release/sluice
[[ -x $helper && -x $core ]] || { echo "missing $core or $helper" >&2; exit 2; }

if [[ $fresh == 1 ]]; then
  vm_exists "$VM_CLEAN" || { echo "no clean copy $VM_CLEAN: run scripts/vm/prepare.sh" >&2; exit 2; }
  echo "== starting from $VM_CLEAN"
  tart stop "$VM" 2>/dev/null || true
  tart delete "$VM"
  tart clone "$VM_CLEAN" "$VM"
fi

vm_start
echo "== $VM at $(vm_ip)"
vm_wait_ssh

source_test=$test
test_args=""
if [[ $test == privacy ]]; then source_test=t86; test_args=--privacy-only; fi
remote=sluice-$test
vm_ssh "rm -rf ~/$remote && mkdir -p ~/$remote/logs ~/$remote/ci"
vm_scp "$core" "$helper" scripts/tun-check.sh scripts/record-core-cdhash.sh scripts/vm/guest-common.sh "scripts/vm/$source_test.sh" "$remote/"
vm_scp examples/tun-test.conf "$remote/tun-test.conf"
# tun-check.sh reads the API token through ci/api_auth.sh beside it.
vm_scp scripts/ci/api_auth.sh "$remote/ci/"
cores=sluice
if [[ $test == captive || $test == netpath ]]; then
  tools=$(mktemp -d)
  for tool in fakeportal scopedprobe; do swiftc -O -o "$tools/$tool" "scripts/vm/captive/$tool.swift"; done
  vm_scp "$tools/fakeportal" "$tools/scopedprobe" "$remote/"
  vm_scp resources/network-path.txt "$remote/"
  for extra in ${SLUICE_VM_EXTRA_CORES:-}; do
    vm_scp "${extra#*=}" "$remote/${extra%%=*}"; cores="${extra%%=*} $cores"
  done
fi
# The guest pings this Mac's LAN address through its tunnel: the host answers it itself, while
# a proxy running here need not pass ICMP to the internet.
host_iface=$(netstat -rn -f inet | awk '$1 == "default" && $NF !~ /^(utun|bridge|lo)/ { print $NF; exit }')
host_ip=$(ipconfig getifaddr "$host_iface" 2>/dev/null || true)
vm_ssh "echo '$host_ip' > ~/$remote/host-ip"

echo "== running $test in the guest (about 3 minutes)"
# Detached in the guest: the test changes the guest's routes and DNS while it runs, and an SSH
# session that drops must not stop it half way.
vm_ssh "cd ~/$remote && nohup env SLUICE_VM_GUEST=1 CORES='$cores' bash $source_test.sh $test_args > /dev/null 2>&1 < /dev/null &"
deadline=$((SECONDS + 1200))
until vm_ssh "test -e ~/$remote/logs/done" 2>/dev/null; do
  if (( SECONDS > deadline )); then echo "$test did not finish within 20 minutes" >&2; break; fi
  sleep 5
done

out=ci-logs/vm-$test
rm -rf "$out"; mkdir -p "$out"
ip=$(vm_ip)
# shellcheck disable=SC2046
scp -q -r $(vm_ssh_options) "$VM_USER@$ip:$remote/logs/." "$out/" || true
# shellcheck disable=SC2046
scp -q $(vm_ssh_options) "$VM_USER@$ip:/Library/Logs/Sluice/core.log" "$out/core.log" 2>/dev/null || true
cat "$out/$source_test-output.txt" 2>/dev/null || echo "no output came back" >&2
failed=$(cat "$out/done" 2>/dev/null || echo 1)
echo "== logs in $out"
exit "$failed"
