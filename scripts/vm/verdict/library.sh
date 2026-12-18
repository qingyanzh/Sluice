#!/bin/bash
# Guest-only: the library.conf setup — a library subscription served by serve.py — then the app
# on the nodes page. library.sh start [zh|en] | files (what is on disk about 机场 Alpha)
set -u
cd "$(dirname "$0")"
case "${1:-start}" in
  start)
    pkill -f serve.py; (nohup python3 serve.py > /dev/null 2>&1 &)
    mkdir -p run; rm -f run/nodes.library run/*.selections.json
    printf '[Subscription]\n机场 Alpha = policy-path=http://127.0.0.1:8099/alpha.txt\n' > run/nodes.library
    MENUBAR=${MENUBAR:-} ./app.sh start library.conf "${2:-zh}" light nodes ;;
  files)
    echo "== run/"; ls -la run
    echo "== mentions of Alpha / 香港"; grep -rl "Alpha\|香港" run ~/Library/Application\ Support/Sluice 2>/dev/null | head -30 ;;
esac
