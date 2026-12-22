#!/bin/bash
# Runs scripts/ci/checks.sh for one commit in a disposable copy of the CI image, with the guest's
# network down. Results: ci-logs/local-ci/<time>-<commit>/ (summary.txt, checks/results.tsv,
# step logs); ci-logs/local-ci/latest links to the newest.
#
#   scripts/vm/ci-run.sh [<commit>]   default: main
#
# Exit code: 0 passed, 1 checks failed, 2 environment error (host fetch, VM, isolation; not a
# verdict on the code), 3 timed out, 4 another run holds the lock.
set -uo pipefail
# bash reads a script while it runs it: run from a private copy, so editing these files (or
# switching branches) during a run cannot break it.
if [[ -z ${SLUICE_CI_SNAPSHOT:-} ]]; then
  cd "$(dirname "$0")/../.."
  snapshot=$(mktemp -d "${TMPDIR:-/tmp}/sluice-ci.XXXXXX")
  cp scripts/vm/ci-run.sh scripts/vm/ci-common.sh scripts/ci/checks.sh "$snapshot/"
  SLUICE_CI_SNAPSHOT=$snapshot SLUICE_CI_REPO=$PWD exec /bin/bash "$snapshot/ci-run.sh" "$@"
fi
repo=$SLUICE_CI_REPO
cd "$repo"
source "$SLUICE_CI_SNAPSHOT/ci-common.sh"
trap 'rm -rf "$SLUICE_CI_SNAPSHOT"' EXIT

ref=${1:-main}
sha=$(git rev-parse --verify --quiet "$ref^{commit}") || { echo "no commit $ref" >&2; exit 2; }
mkdir -p "$CI_HOME/runs"

# One run at a time; a lock left by a dead process is taken over.
lock=$CI_HOME/lock
if ! mkdir "$lock" 2>/dev/null; then
  if kill -0 "$(cat "$lock/pid" 2>/dev/null)" 2>/dev/null; then
    echo "another CI run is in progress (pid $(cat "$lock/pid"))" >&2
    exit 4
  fi
  rm -rf "$lock"
  mkdir "$lock"
fi
echo $$ > "$lock/pid"

run=$CI_HOME/runs/$sha
# One folder per run (time, then commit), so a rerun never replaces an earlier result.
results=$repo/ci-logs/local-ci/$(date '+%Y%m%d-%H%M%S')-${sha:0:9}
started=$(date +%s)
status=environment
cleanup() {
  ci_vm_stop "$CI_RUN_VM"
  tart delete "$CI_RUN_VM" > /dev/null 2>&1 || true
  rm -rf "$run/src" "$run/src.tar" "$run/cargo.tar"
  rm -rf "$lock" "$SLUICE_CI_SNAPSHOT"
}
trap cleanup EXIT
trap 'exit 2' INT TERM

rm -rf "$run"
mkdir -p "$run/out"
log=$run/out/run.log
say() { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*" | tee -a "$log"; }

finish() {
  local code=$1 failed
  failed=$(awk -F'\t' '$2 == "fail" {print $1}' "$run/out/checks/results.tsv" 2>/dev/null | paste -sd, -)
  {
    echo "commit:   $sha ($(git log -1 --format=%s "$sha"))"
    echo "status:   $status"
    echo "failed:   ${failed:-none}"
    echo "duration: $(( ($(date +%s) - started) / 60 )) min"
    echo "network:  $(cat "$run/out/network.txt" 2>/dev/null || echo unknown)"
    echo "finished: $(date '+%Y-%m-%d %H:%M:%S')"
  } > "$run/out/summary.txt"
  mkdir -p "$(dirname "$results")"
  cp -R "$run/out" "$results"
  # Keep the 30 newest result folders.
  ls -1t "$(dirname "$results")" | grep -v '^latest$' | tail -n +31 | while read -r old; do rm -rf "$(dirname "$results")/$old"; done
  ln -sfn "$(basename "$results")" "$(dirname "$results")/latest"
  printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$sha" "$status" "${failed:-}" >> "$CI_HOME/history.tsv"
  osascript -e "display notification \"${failed:-$status}\" with title \"Sluice CI: $status\" subtitle \"${sha:0:9}\"" \
    > /dev/null 2>&1 || true
  cat "$run/out/summary.txt"
  echo "logs: $results"
  exit "$code"
}

# --- Host: everything that needs the network happens here, before the guest goes offline.
say "commit $sha"
cargo_home=$CI_HOME/cargo
(
  set -e
  git clone --quiet --no-checkout "$repo" "$run/src"
  git -C "$run/src" checkout --quiet --detach "$sha"
  cd "$run/src"
  CARGO_HOME=$cargo_home cargo fetch --locked
  CARGO_HOME=$cargo_home cargo fetch --locked --manifest-path vendor/quinn-proto/Cargo.toml
  CARGO_HOME=$cargo_home cargo fetch --locked --manifest-path vendor/quinn-udp/Cargo.toml
  CARGO_HOME=$cargo_home cargo fetch --locked --manifest-path server/Cargo.toml
  CARGO_HOME=$cargo_home cargo deny fetch db
  swift package resolve --package-path apps/macos
  cd "$run"
  # Directory shares do not carry symlinks intact, so the tree travels as archives.
  tar -cf src.tar src
  tar -C "$cargo_home" -cf cargo.tar .
  # Commits made before scripts/ci/checks.sh existed run the runner's copy.
  cp "$SLUICE_CI_SNAPSHOT/checks.sh" "$run/checks.sh"
) >> "$run/out/prepare.log" 2>&1
prepared=$?
cd "$repo"
if (( prepared != 0 )); then
  say "host preparation failed (fetching dependencies needs this Mac's network); see prepare.log"
  finish 2
fi
rm -rf "$run/src"

# --- Guest.
ci_vm_stop "$CI_RUN_VM"
tart delete "$CI_RUN_VM" > /dev/null 2>&1 || true
if ! tart clone "$CI_VM" "$CI_RUN_VM" >> "$log" 2>&1; then
  say "no CI image $CI_VM: run scripts/vm/ci-prepare.sh"
  finish 2
fi
tart set "$CI_RUN_VM" --memory $((CI_MEMORY_GB * 1024)) --cpu "$CI_CPUS"
say "starting $CI_RUN_VM (${CI_MEMORY_GB} GB, $CI_CPUS CPUs)"
if ! ci_vm_start "$CI_RUN_VM" "$run/out/vm.log" --dir="run:$run"; then
  say "the VM did not start"
  finish 2
fi

guest() {
  tart exec -i "$CI_RUN_VM" /bin/bash -s <<GUEST
set -u
export PATH=\$HOME/rust/bin:/usr/bin:/bin:/usr/sbin:/sbin
out="$SHARED/run/out"
# Offline first: every check below runs without a network, whatever this Mac's proxy does.
for i in \$(ifconfig -l); do case \$i in en*|bridge*) sudo ifconfig "\$i" down ;; esac; done
# The system's own utun interfaces keep link-local IPv6 default routes that lead nowhere; only a
# default route through another interface, or any connection that gets out, counts as online.
if netstat -rn | awk '\$1 == "default" && \$NF !~ /^(utun|lo)/ {found=1} END {exit !found}' \
  || curl -s -m 5 -o /dev/null https://1.1.1.1 \
  || curl -6 -s -m 5 -o /dev/null 'https://[2606:4700:4700::1111]' \
  || curl -s -m 5 -o /dev/null https://example.com; then
  echo "online" > "\$out/network.txt"
  echo "the guest still reaches the network; refusing to run" >&2
  exit 200
fi
echo "offline (guest interfaces down; no default route outside utun; IPv4, IPv6 and DNS unreachable)" > "\$out/network.txt"
cd ~ && tar -xf "$SHARED/run/src.tar" || exit 201
mkdir -p ~/.cargo-ci && tar -C ~/.cargo-ci -xf "$SHARED/run/cargo.tar" || exit 201
cd ~/src
# SwiftPM records the host path it resolved at; point it at the guest's copy.
state=apps/macos/.build/workspace-state.json
[[ -f \$state ]] && sed -i '' "s#$run/src#\$HOME/src#g" "\$state"
checks=scripts/ci/checks.sh
[[ -f \$checks ]] || { cp "$SHARED/run/checks.sh" "\$checks"; echo "this commit has no checks.sh; using the runner's copy" >> "\$out/network.txt"; }
CARGO_HOME=\$HOME/.cargo-ci SLUICE_CI_OFFLINE=1 CHECKS_LOG_DIR="\$out/checks" \
  bash "\$checks" all > "\$out/checks.log" 2>&1
GUEST
}

say "running checks (limit $CI_TIMEOUT_MIN min)"
guest >> "$log" 2>&1 &
guest_pid=$!
deadline=$(( $(date +%s) + CI_TIMEOUT_MIN * 60 ))
while kill -0 "$guest_pid" 2>/dev/null; do
  if (( $(date +%s) > deadline )); then
    say "timed out"
    ci_vm_stop "$CI_RUN_VM"
    kill "$guest_pid" 2>/dev/null
    status=timeout
    finish 3
  fi
  sleep 10
done
wait "$guest_pid"
code=$?
case $code in
  0) status=passed; say "all checks passed"; finish 0 ;;
  200) say "the guest was not isolated from the network"; finish 2 ;;
  201) say "unpacking the sources in the guest failed"; finish 2 ;;
  *)
    if [[ -s $run/out/checks/results.tsv ]]; then
      status=failed
      say "checks failed: $code"
      finish 1
    fi
    say "the guest stopped before the checks ran (exit $code)"
    finish 2
    ;;
esac
