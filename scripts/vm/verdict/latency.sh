#!/bin/bash
# Guest-only: the latency readings in real windows (docs/acceptance.md 1.1.2). Starts the local
# nodes (latency.py), the core and the app on latency.conf, gives the core's history a few tests
# whoever asked (some failing, so availability is not 100%), and leaves the app on <pane>.
#   latency.sh start [zh|en] [light|dark] [pane]    then: app.sh shot <name>
#   latency.sh tests                                 a round of tests through the API
#   latency.sh history                               the core's record of every test
set -u
cd "$(dirname "$0")"; here=$PWD
api=http://127.0.0.1:6170
# The control API wants the core's token (as state.sh reads it).
auth() { echo "Authorization: Bearer $(cat "$HOME/Library/Application Support/Sluice/api-token-6170" 2>/dev/null)"; }
test_node() { curl -s -m 15 -H "$(auth)" -X POST "$api/v1/nodes/$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$1")/test?source=$2" > /dev/null; }
tests() {
  for node in "香港 01" "日本 01" "美国 01" "新加坡 01" "拒绝 01"; do test_node "$node" background; done
}
case "${1:-}" in
  start)
    lang=${2:-zh}; look=${3:-light}; pane=${4:-nodes}
    pkill -f latency.py; nohup python3 latency.py > fixture.log 2>&1 < /dev/null &
    sleep 1
    ./app.sh start latency.conf "$lang" "$look" "$pane"
    # History: two rounds, a failing stretch for 日本 01 (its proxy down), then a manual round.
    tests; tests
    pkill -f latency.py; test_node "日本 01" background; test_node "日本 01" background
    nohup python3 latency.py > fixture.log 2>&1 < /dev/null & sleep 1
    tests
    for node in "香港 01" "日本 01"; do test_node "$node" manual; done
    curl -s -m 30 -H "$(auth)" -X POST "$api/v1/policies/%E8%87%AA%E5%8A%A8/test?source=manual" > /dev/null
    ;;
  tests) tests ;;
  history) curl -s -H "$(auth)" "$api/v1/nodes/history" ;;
  *) sed -n 2,7p "$0" >&2; exit 2 ;;
esac
