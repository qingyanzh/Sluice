#!/bin/bash
# Runs every fuzz target in fuzz/ for a while, seeded from the repository's own samples.
#   scripts/fuzz.sh [seconds per target, default 300] [extra seed dir, e.g. the node-compat corpus]
# Needs the nightly toolchain and cargo-fuzz (`rustup toolchain install nightly`,
# `cargo install cargo-fuzz`). Targets run side by side; a crash leaves its input in
# fuzz/artifacts/<target>/ and the script exits non-zero.
set -u
cd "$(dirname "$0")/.."
SECONDS_EACH=${1:-300}
EXTRA=${2:-}
# ASan is off: QuickJS's C code is built by Apple clang, whose ASan runtime does not match
# Rust's. Panics, overflows (debug assertions) and hangs are still caught. boringtun also
# builds a cdylib, which may leave libFuzzer's symbols for the program to provide.
export RUSTFLAGS="-Clink-arg=-undefined -Clink-arg=dynamic_lookup"
cargo +nightly fuzz build -s none --debug-assertions || exit 1
seed() { mkdir -p "fuzz/corpus/$1"; shift; for f in "$@"; do [ -f "$f" ] && cp "$f" "fuzz/corpus/${TARGET}/" ; done; }
TARGET=subscription; seed subscription scripts/ci/node-compat-fixture.yaml resources/templates/*.yaml tests/fixtures/local-check/*
TARGET=yaml_nodes; seed yaml_nodes scripts/ci/node-compat-fixture.yaml resources/templates/*.yaml tests/fixtures/local-check/*.yaml
TARGET=config; seed config examples/*.conf
TARGET=module; seed module
TARGET=share_link; seed share_link
TARGET=rule_sets; seed rule_sets
if [ -n "$EXTRA" ] && [ -d "$EXTRA" ]; then
  cp "$EXTRA"/* fuzz/corpus/subscription/ 2>/dev/null
  cp "$EXTRA"/* fuzz/corpus/yaml_nodes/ 2>/dev/null
fi
status=0
pids=()
for target in subscription share_link yaml_nodes config module rule_sets; do
  cargo +nightly fuzz run -s none --debug-assertions "$target" "fuzz/corpus/$target" -- \
    -max_total_time="$SECONDS_EACH" -max_len=65536 -timeout=10 -rss_limit_mb=4096 \
    > "fuzz/run-$target.log" 2>&1 &
  pids+=($!)
done
for i in "${!pids[@]}"; do
  if ! wait "${pids[$i]}"; then status=1; fi
done
for target in subscription share_link yaml_nodes config module rule_sets; do
  printf '%-13s ' "$target"; grep -E '^Done [0-9]+ runs|^#[0-9]+.*DONE' "fuzz/run-$target.log" | tail -1
  if [ -d "fuzz/artifacts/$target" ] && [ -n "$(ls "fuzz/artifacts/$target" 2>/dev/null)" ]; then echo "  crash inputs: fuzz/artifacts/$target/"; fi
done
exit $status
