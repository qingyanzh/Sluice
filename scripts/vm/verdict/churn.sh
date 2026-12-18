#!/bin/bash
# Guest-only: traffic through the core from processes that come and go (renamed curl copies,
# each at its own rate, starting and stopping), so the status menu's 进程与客户端 rows change
# between the copy sent ahead and the opening (menuprobe.sh). churn.sh start|stop
cd "$(dirname "$0")"
case "${1:-}" in
  start)
    mkdir -p run/www; [ -f run/www/big.bin ] || mkfile 400m run/www/big.bin
    (cd run/www && nohup python3 -m http.server 8098 --bind 127.0.0.1 > /dev/null 2>&1 &)
    for n in Mail Notes Safari Music; do cp /usr/bin/curl "run/$n"; done
    nohup bash -c '
      while true; do
        for n in Mail Notes Safari Music; do
          if (( RANDOM % 2 )); then
            pgrep -xq "$n" || (./run/$n -s -o /dev/null -x http://127.0.0.1:6252 --limit-rate $(( (RANDOM % 40 + 5) * 10 ))k http://127.0.0.1:8098/big.bin &)
          else pkill -x "$n"; fi
        done
        sleep 1.3
      done' > /dev/null 2>&1 &
    echo $! > run/churn.pid ;;
  stop) kill "$(cat run/churn.pid)" 2>/dev/null; pkill -x Mail; pkill -x Notes; pkill -x Safari; pkill -x Music; pkill -f "http.server 8098" ;;
esac
