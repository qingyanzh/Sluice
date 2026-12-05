#!/bin/bash
# Started every 5 minutes by launchd (scripts/vm/ci-install.sh). When `main` points at a commit
# that has no result yet, runs scripts/vm/ci-run.sh for it; otherwise exits at once.
#
# Waits (does nothing this round) while another test VM runs, so the two do not compete for
# memory. An environment error is retried up to three times; a pass, failure or timeout is final.
set -uo pipefail
# It waits hours for ci-run.sh; run from a private copy so an edit meanwhile cannot break it.
if [[ -z ${SLUICE_CI_WATCH_COPY:-} ]]; then
  cd "$(dirname "$0")/../.."
  copy=$(mktemp "${TMPDIR:-/tmp}/sluice-ci-watch.XXXXXX")
  cp scripts/vm/ci-watch.sh "$copy"
  SLUICE_CI_WATCH_COPY=$copy SLUICE_CI_REPO=$PWD exec /bin/bash "$copy" "$@"
fi
trap 'rm -f "$SLUICE_CI_WATCH_COPY"' EXIT
cd "$SLUICE_CI_REPO"
source scripts/vm/ci-common.sh
mkdir -p "$CI_HOME"
log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

sha=$(git rev-parse --verify --quiet "main^{commit}") || exit 0
state=$CI_HOME/state
done_sha=$(sed -n 1p "$state" 2>/dev/null)
attempts=$(sed -n 2p "$state" 2>/dev/null)
[[ $done_sha == "$sha" && ${attempts:-0} == final ]] && exit 0
[[ $done_sha == "$sha" ]] || attempts=0

for vm in $CI_WAIT_FOR; do
  if ci_vm_running "$vm"; then
    [[ -f $CI_HOME/waiting ]] || log "main is ${sha:0:9}; waiting while $vm runs"
    touch "$CI_HOME/waiting"
    exit 0
  fi
done
rm -f "$CI_HOME/waiting"

log "testing main ${sha:0:9}"
bash scripts/vm/ci-run.sh "$sha"
code=$?
case $code in
  4) exit 0 ;;  # another run holds the lock
  2)
    attempts=$(( ${attempts:-0} + 1 ))
    if (( attempts >= 3 )); then
      log "environment error three times for ${sha:0:9}; giving up on this commit"
      printf '%s\nfinal\n' "$sha" > "$state"
    else
      printf '%s\n%s\n' "$sha" "$attempts" > "$state"
    fi
    ;;
  *) printf '%s\nfinal\n' "$sha" > "$state" ;;
esac
log "finished ${sha:0:9} with exit $code"
# Keep the log short.
[[ $(wc -l < "$CI_HOME/watch.log" 2>/dev/null || echo 0) -gt 5000 ]] && tail -n 2000 "$CI_HOME/watch.log" > "$CI_HOME/watch.log.tmp" && mv "$CI_HOME/watch.log.tmp" "$CI_HOME/watch.log"
exit 0
