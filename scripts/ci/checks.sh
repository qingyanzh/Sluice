#!/bin/bash
# The CI check list, written once: GitHub Actions (.github/workflows/gate.yml), the offline rerun
# in a VM (scripts/vm/ci-run.sh) and the pre-commit hook all run this script.
#
#   scripts/ci/checks.sh build    the macOS build job: lint scripts, core, app
#   scripts/ci/checks.sh linux    the core's tests and clippy on Linux, so code outside
#                                 `cfg(target_os = "macos")` keeps building elsewhere
#   scripts/ci/checks.sh app      the core's release build and every app test with it: the part of
#                                 `build` that needs a macOS 26 host (the test bundle's minimum)
#   scripts/ci/checks.sh server   the account service and gateway
#   scripts/ci/checks.sh swift-parts
#                                 builds the app package's products that do not need the app
#                                 target (helper, tunnel, extensions, widget), for runners whose
#                                 Xcode cannot build the app yet; swift-test covers them otherwise
#   scripts/ci/checks.sh all      build and server
#   scripts/ci/checks.sh fast [path ...]
#                                 the pure-script steps that take seconds (fast_steps below), run
#                                 side by side; with paths, only those the paths trigger. The
#                                 pre-commit hook passes the staged paths; the build job runs all.
#
# Every step runs even after an earlier one fails, so one run reports every failure. Each step's
# output goes to $CHECKS_LOG_DIR/<step>.log (default ci-logs/checks) and its result to
# results.tsv there; the exit code is the number of failed steps (capped at 100).
#
# CHECKS_SKIP="name ...": steps to leave out (recorded as skip).
# SLUICE_CI_OFFLINE=1: no network at all (the local VM CI). Cargo and cargo-deny use what the
# host fetched beforehand; a step that still needs the network fails instead of passing by luck.
set -u
cd "$(dirname "$0")/../.."
root=$PWD
group=${1:-all}
shift $(( $# > 0 ? 1 : 0 ))
paths=("$@")
if [[ $group == fast ]]; then
  logs=${CHECKS_LOG_DIR:-$root/ci-logs/fast}
else
  logs=${CHECKS_LOG_DIR:-$root/ci-logs/checks}
fi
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

# Pure scripts, no build, a few seconds at most. Each: name, the repository paths that make it
# worth running before a commit (extended regex; deleted and renamed-away paths count), command.
fast_steps() {
  fast network-inventory '^(src|server/src)/.*\.rs$|^apps/macos/Sources/.*\.swift$|^resources/network-audit\.json$|^scripts/ci/network_inventory\.py$' \
    python3 -I scripts/ci/network_inventory.py
  fast network-inventory-tests '^scripts/ci/(test_)?network_inventory\.py$' \
    python3 -I -m unittest discover -s scripts/ci -p test_network_inventory.py
  fast docs-check-tests '^scripts/ci/(test_)?docs_check\.py$' \
    python3 -I -m unittest discover -s scripts/ci -p test_docs_check.py
  fast pre-commit-tests '^(\.githooks/|scripts/ci/(checks\.sh|test_pre_commit\.py)$)' \
    python3 -I -m unittest discover -s scripts/ci -p test_pre_commit.py
  # Code too: a removed test, file or symbol must not stay described in a document.
  fast docs-check '\.md$|^(src|apps|server|website)/|^scripts/ci/docs_check\.py$' \
    python3 -I scripts/ci/docs_check.py
  fast comments '^(src|server/src|benches|fuzz|apps/macos)/.*\.(rs|swift)$|^scripts/ci/(test_)?comments_check\.py$' \
    python3 -I scripts/ci/comments_check.py
  fast comments-tests '^scripts/ci/(test_)?comments_check\.py$' \
    python3 -I -m unittest discover -s scripts/ci -p test_comments_check.py
  fast icon-buttons '^apps/macos/Sources/SluiceApp/.*\.swift$|^scripts/ci/icon_buttons\.py$' \
    python3 -I scripts/ci/icon_buttons.py
  # A Chinese literal given to L() with no English shows in Chinese in the English interface.
  fast localization-keys '^apps/macos/(Sources/SluiceApp/.*\.swift|Localization/en\.lproj/Localizable\.strings)$|^scripts/ci/(test_)?localization_keys\.py$' \
    python3 -I scripts/ci/localization_keys.py
  fast localization-keys-tests '^scripts/ci/(test_)?localization_keys\.py$' \
    python3 -I -m unittest discover -s scripts/ci -p test_localization_keys.py
  fast license-key-tests '^scripts/(ci/(test_)?license_key\.py|build-(app|dmg)\.sh|site-release\.sh)$' \
    python3 -I -m unittest discover -s scripts/ci -p test_license_key.py
  fast templates '^resources/templates/|^scripts/(templates|check-templates)\.py$' \
    python3 -I scripts/templates.py --check
  fast local-check-tests '^scripts/local-check/' \
    python3 -I -m unittest discover -s scripts/local-check -p test_check.py
}

# In the build job a fast step is an ordinary step. Under `fast` it runs in the background when
# no paths were given or one of them matches its trigger; its report waits in <step>.report.
fast() {
  local name=$1 trigger=$2
  shift 2
  if [[ $group != fast ]]; then
    step "$name" "$@"
  elif [[ ${#paths[@]} == 0 ]] || printf '%s\n' "${paths[@]}" | grep -qE "$trigger"; then
    step "$name" "$@" > "$logs/$name.report" &
  fi
}

run_fast() {
  local report
  fast_steps
  wait
  # Only failures are worth a commit's screen; every result is in results.tsv.
  for report in "$logs"/*.report; do
    [[ -e $report ]] || continue
    grep -q $'\tfail\t' "$report" && cat "$report"
    rm -f "$report"
  done
  failed=$(grep -c $'\tfail\t' "$logs/results.tsv")
  if (( failed )); then echo "== $failed failed; logs in $logs"; fi
  exit $(( failed > 100 ? 100 : failed ))
}

build_checks() {
  step deny cargo deny ${offline[@]+"${offline[@]}"} check
  step tun-lifecycle bash scripts/ci/test_tun_lifecycle.sh
  step appcasts python3 -I -m unittest discover -s scripts/ci -p test_appcasts.py
  step server-build-script python3 -I -m unittest discover -s scripts/ci -p test_server_build.py
  step site-release python3 -I -m unittest discover -s scripts/ci -p test_site_release.py
  step protocol-interop-tests python3 -I -m unittest discover -s scripts/ci -p test_protocol_interop.py
  step protocol-refs-tests python3 -I -m unittest discover -s scripts/ci -p test_protocol_refs.py
  step network-lab-tests python3 -I -m unittest discover -s scripts/network-lab -p test_lab.py
  fast_steps
  step quinn-proto cargo test --manifest-path vendor/quinn-proto/Cargo.toml --locked --lib
  # Sluice's own test alone: upstream's `recv_single_skips_truncated_datagrams` reads before the
  # datagram it just sent has arrived, and fails without the patch too.
  step quinn-udp cargo test --manifest-path vendor/quinn-udp/Cargo.toml --locked --lib recv_single_reports
  step cargo-test cargo test --locked
  step clippy cargo clippy --locked --all-targets -- -D warnings
  step release-build cargo build --locked --release
  step api-security python3 scripts/ci/api_security.py target/release/sluice
  app_tests
}

# Every app test, including the groups that start the real core (127.0.0.1 only).
app_tests() {
  step swift-test env SLUICE_CORE="$root/target/release/sluice" bash -c 'cd apps/macos && swift test'
}

app_checks() {
  step release-build cargo build --locked --release
  app_tests
}

linux_checks() {
  step linux-cargo-test cargo test --locked
  step linux-clippy cargo clippy --locked --all-targets -- -D warnings
  # The fuzz targets are a workspace of their own (with a copy of the core's patches), so nothing
  # else notices when they stop building. Not --locked: its lockfile names the core's version.
  step fuzz-check env RUSTFLAGS="--cfg fuzzing" cargo check --manifest-path fuzz/Cargo.toml
  # Downloads the crates.io releases, so not in the offline groups.
  step vendor-patches python3 -I scripts/vendor_patches.py --latest
}

swift_parts_checks() {
  local product
  for product in SluiceHelper SluiceClaudeExtension SluiceCodexExtension SluiceWidget; do
    step "swift-build-$product" bash -c "cd apps/macos && swift build --product $product"
  done
  # The network extension exists in the package only with SLUICE_BUILD_EXTENSION=1, and links
  # the release core library (target/release/libsluice.a, from `cargo build --release`).
  step swift-build-SluiceTunnel bash -c "test -f target/release/libsluice.a && cd apps/macos && SLUICE_BUILD_EXTENSION=1 swift build --product SluiceTunnel"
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
  app) app_checks ;;
  linux) linux_checks ;;
  swift-parts) swift_parts_checks ;;
  server) server_checks ;;
  all) build_checks; server_checks ;;
  fast) run_fast ;;
  *) echo "usage: $0 build|app|linux|server|swift-parts|all|fast [path ...]" >&2; exit 2 ;;
esac

echo "== $failed failed; logs in $logs"
exit $(( failed > 100 ? 100 : failed ))
