#!/bin/bash
# Guest-only: hides and shows the sidebar, then clicks every row of the main window's sidebar in turn, <rounds> times, with the app
# started by PERF=1 app.sh start …, then prints the page switch times and main-thread stalls the
# app logged (PerformanceProbe.swift): per page the median and worst of `shown`.
#   perf.sh [rounds] [pause seconds]
set -u
cd "$(dirname "$0")"
A() { sudo -n launchctl asuser 501 sudo -n -u admin "$@"; }
rounds=${1:-3}; pause=${2:-1.2}
pid=$(pgrep -x SluiceApp | tail -1)
rows=$(A osascript sidebar-rows.applescript "$pid")
[ -n "$rows" ] || { echo "no sidebar rows found" >&2; exit 1; }
: > perf.mark; start=$(wc -l < app.log)
# The sidebar hidden and shown (⌃⌘S): its first return once held the app for five seconds.
for _ in 1 2; do A osascript -e 'tell application "System Events" to keystroke "s" using {control down, command down}'; sleep "$pause"; done
for _ in $(seq "$rounds"); do
  while IFS=, read -r x y; do [ -n "$y" ] || continue; A ./mouse click "${x%.*}" "${y%.*}"; sleep "$pause"; done <<<"$rows"
done
tail -n +$((start + 1)) app.log | grep '^perf' > perf.txt
python3 - <<'PY'
import re, statistics, collections
shown = collections.defaultdict(list); stalls = []; sizes = set()
for line in open('perf.txt'):
    m = re.match(r'perf switch (\S+) built=(\d+) shown=(\d+)(?: window=(\S+))?', line)
    if m and m[4]: sizes.add(m[4])
    if m: shown[m[1]].append(int(m[3]))
    m = re.match(r'perf stall=(\d+)', line)
    if m: stalls.append(int(m[1]))
for pane, v in sorted(shown.items(), key=lambda kv: -statistics.median(kv[1])):
    print(f"{pane:14} median {statistics.median(v):5.0f} ms  worst {max(v):5.0f} ms  n={len(v)}")
print("window sizes seen:", sorted(sizes))
print("stalls >50 ms:", len(stalls), "worst", max(stalls) if stalls else 0, "ms")
# The window never changes size with the page, and nothing holds it for two seconds.
bad = [f"the window changed size: {sorted(sizes)}"] if len(sizes) > 1 or "0x0" in sizes else []
if stalls and max(stalls) >= 2000: bad.append(f"held for {max(stalls)} ms")
if bad: raise SystemExit("FAILED: " + "; ".join(bad))
PY
