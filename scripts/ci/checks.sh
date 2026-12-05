#!/bin/bash
# The CI check list, written once. GitHub Actions (.github/workflows/ci.yml) and the local VM CI
# (scripts/vm/ci-run.sh) both run this script, so the two cannot drift apart.
#
#   scripts/ci/checks.sh build    the macOS build job: lint scripts, core, app
#   scripts/ci/checks.sh server   the account service and gateway
#   scripts/ci/checks.sh all      both
#
# Every step runs even after an earlier one fails, so one run reports every failure. Each step's
# output goes to $CHECKS_LOG_DIR/<step>.log (default ci-logs/checks) and its result to
# results.tsv there; the exit code is the number of failed steps (capped at 100).
#
# CHECKS_SKIP="name ...": steps to leave out (recorded as skip), e.g. the manual TUN suites.
# SLUICE_CI_OFFLINE=1: no network at all (the local VM CI). Cargo and cargo-deny use what the
# host fetched beforehand; a step that still needs the network fails instead of passing by luck.
set -u
cd "$(dirname "$0")/../.."
root=$PWD
group=${1:-all}
logs=${CHECKS_LOG_DIR:-$root/ci-logs/checks}
mkdir -p "$logs"
: > "$logs/results.tsv"
failed=0
offline=()
if [[ ${SLUICE_CI_OFFLINE:-} == 1 ]]; then
  export CARGO_NET_OFFLINE=true
  offline=(--offline)
fi

step() {
  local name=$1 start status
  shift
  if [[ " ${CHECKS_SKIP:-} " == *" $name "* ]]; then
    printf '%s\tskip\t0s\n' "$name" | tee -a "$logs/results.tsv"
    return
  fi
  start=$(date +%s)
  printf '== %s\n' "$name"
  if (set -o pipefail; "$@") > "$logs/$name.log" 2>&1; then
    status=pass
  else
    status=fail
    failed=$((failed + 1))
    tail -n 30 "$logs/$name.log" | sed 's/^/   | /'
  fi
  printf '%s\t%s\t%ss\n' "$name" "$status" "$(( $(date +%s) - start ))" | tee -a "$logs/results.tsv"
}

build_checks() {
  step deny cargo deny "${offline[@]}" check
  step tun-lifecycle bash scripts/ci/test_tun_lifecycle.sh
  step appcasts python3 scripts/ci/test-appcasts.py
  step server-build-script python3 scripts/ci/test-server-build.py
  step site-release python3 scripts/ci/test-site-release.py
  step license-key-tests python3 -I -m unittest discover -s scripts/ci -p test_license_key.py
  step network-inventory python3 -I scripts/ci/network_inventory.py
  step network-inventory-tests python3 -I -m unittest discover -s scripts/ci -p test_network_inventory.py
  step protocol-interop-tests python3 -I -m unittest discover -s scripts/ci -p test_protocol_interop.py
  step protocol-refs-tests python3 -I -m unittest discover -s scripts/ci -p test_protocol_refs.py
  step network-lab-tests python3 -I -m unittest discover -s scripts/network-lab -p test_lab.py
  step docs-check-tests python3 -I -m unittest discover -s scripts/ci -p test_docs_check.py
  step ui-gate-tests python3 -I -m unittest discover -s scripts/ci -p test_ui_gate.py
  step docs-check python3 -I scripts/ci/docs_check.py
  step icon-buttons python3 -I scripts/ci/icon_buttons.py
  step templates python3 -I scripts/templates.py --check
  step quinn-proto cargo test --manifest-path vendor/quinn-proto/Cargo.toml --locked --lib
  step cargo-test cargo test --locked
  step clippy cargo clippy --locked --all-targets -- -D warnings
  step release-build cargo build --locked --release
  step api-security python3 scripts/ci/api_security.py target/release/sluice
  # Every app test, including the groups that start the real core (127.0.0.1 only).
  step swift-test env SLUICE_CORE="$root/target/release/sluice" bash -c 'cd apps/macos && swift test'
}

server_checks() {
  # The Linux /proc soak sampler only runs on Linux.
  if [[ $(uname -s) == Linux ]]; then
    step soak-sampling bash -c 'rustc --edition=2021 --test tests/soak_sampling.rs -o "${TMPDIR:-/tmp}/soak-sampling-tests" && "${TMPDIR:-/tmp}/soak-sampling-tests"'
  fi
  step server-deny bash -c "cd server && cargo deny ${offline[*]:-} check"
  step server-test bash -c 'cd server && cargo test --locked'
  step server-clippy bash -c 'cd server && cargo clippy --locked --all-targets -- -D warnings'
}

case $group in
  build) build_checks ;;
  server) server_checks ;;
  all) build_checks; server_checks ;;
  *) echo "usage: $0 build|server|all" >&2; exit 2 ;;
esac

echo "== $failed failed; logs in $logs"
exit $(( failed > 100 ? 100 : failed ))
