#!/usr/bin/env python3
"""Run the performance baseline and compare it with a saved one.

    python3 -I scripts/perf-check.py                 # compare with scripts/perf-baseline.json
    python3 -I scripts/perf-check.py --save          # record this machine's baseline
    python3 -I scripts/perf-check.py --quick         # shorter run (noisier)
    python3 -I scripts/perf-check.py --runs 5        # median of five runs (default 3)

Figures depend on the machine: compare runs made on the same Mac, idle, on power. A metric
worse than the baseline by more than its tolerance fails the check (exit 1).
"""
import json
import pathlib
import statistics
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
BASELINE = ROOT / "scripts" / "perf-baseline.json"
# metric: (higher is better, tolerated loss as a fraction)
METRICS = {
    "load_ms": (False, 0.40),
    "decide_per_sec": (True, 0.30),
    "ss_aes128gcm_mbps": (True, 0.30),
    "ss_chacha20_mbps": (True, 0.30),
    "direct_relay_mbps": (True, 0.35),
    "memory_per_conn_kb": (False, 0.30),
}


def run_once(quick):
    command = ["cargo", "bench", "--quiet", "--bench", "perf", "--"] + (["--quick"] if quick else [])
    out = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, check=True).stdout
    return json.loads(out[out.index("{"):])


def main(argv):
    quick = "--quick" in argv
    runs = int(argv[argv.index("--runs") + 1]) if "--runs" in argv else 3
    results = [run_once(quick) for _ in range(runs)]
    measured = {name: statistics.median(r[name] for r in results) for name in METRICS}
    if "--save" in argv:
        BASELINE.write_text(json.dumps({"quick": quick, "runs": runs, "metrics": measured}, indent=2) + "\n")
        print(f"saved {BASELINE.relative_to(ROOT)}")
        return 0
    if not BASELINE.exists():
        print("no baseline yet: run with --save on this machine first", file=sys.stderr)
        return 2
    baseline = json.loads(BASELINE.read_text())["metrics"]
    failed = False
    for name, (higher_better, tolerance) in METRICS.items():
        old, new = baseline.get(name), measured[name]
        if not old:
            print(f"  {name:22} {new:12.1f}  (no baseline)")
            continue
        change = (new - old) / old
        worse = -change if higher_better else change
        verdict = "WORSE" if worse > tolerance else "ok"
        failed |= verdict == "WORSE"
        print(f"  {name:22} {new:12.1f}  baseline {old:12.1f}  {change:+7.1%}  {verdict}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
