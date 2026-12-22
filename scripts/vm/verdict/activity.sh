#!/bin/bash
# Guest-only: traffic for the activity page through the core `app.sh start activity.conf …`
# runs: clients of several names download from a local server at fixed rates, by the exits of
# activity.conf. Everything stays on 127.0.0.1.
#   activity.sh start [bad]   start the traffic; `bad` adds a target that keeps failing at its node
#   activity.sh stop
set -u
cd "$(dirname "$0")"; here=$PWD
stop() { [ -f run/activity.pids ] && xargs kill < run/activity.pids 2>/dev/null; rm -f run/activity.pids; pkill -f "$here/run/clients/" 2>/dev/null; true; }
case "${1:-}" in
  start)
    stop; mkdir -p run/clients
    python3 -I - > run/activity-server.log 2>&1 <<'PY' &
import http.server, socketserver, threading
class Endless(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers()
        try:
            while True: self.wfile.write(b"\0" * 65536)
        except OSError: pass
    def log_message(self, *_): pass
class Server(socketserver.ThreadingMixIn, http.server.HTTPServer): daemon_threads = True
for port in range(18101, 18105): threading.Thread(target=Server(("127.0.0.1", port), Endless).serve_forever).start()
PY
    echo $! > run/activity.pids; sleep 1
    client() { # name, port, rate
      cp /usr/bin/curl "run/clients/$1" 2>/dev/null
      codesign --force -s - "run/clients/$1" 2>/dev/null
      "run/clients/$1" -s -o /dev/null --limit-rate "$3" -x http://127.0.0.1:6252 --noproxy '' "http://127.0.0.1:$2/" &
      echo $! >> run/activity.pids
    }
    client Browser 18101 2310k; client Slack 18101 420k; client Mail 18101 210k
    client ChatGPT 18102 860k; client Claude 18102 310k; client Browser 18102 200k
    client YouTube 18103 820k; client WeChat 18104 150k; client Music 18104 80k
    if [ "${2:-}" = bad ]; then
      (while :; do curl -s -m 3 -o /dev/null -x http://127.0.0.1:6252 --noproxy '' http://api.example.com:18105/; sleep 4; done) &
      echo $! >> run/activity.pids
    fi ;;
  stop) stop ;;
  *) sed -n 2,8p "$0" >&2; exit 2 ;;
esac
