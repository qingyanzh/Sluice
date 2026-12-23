#!/bin/bash
# Guest-only: a local origin and clients for walk.conf, so the panel, the rewrites and the scripts
# have JSON, an image, a form, GraphQL, a large body, a slow answer, errors and a refusal to show.
#   walk.sh prepare    write the scripts walk.conf names into run/ (before app.sh start walk.conf)
#   walk.sh start      the origin and one request of each kind every few seconds
#   walk.sh stop
set -u
cd "$(dirname "$0")"
stop() { [ -f run/walk.pids ] && xargs kill < run/walk.pids 2>/dev/null; rm -f run/walk.pids; true; }
case "${1:-}" in
  prepare)
    mkdir -p run
    echo 'console.log("walk " + $request.url); $done({ body: $response.body.replace("raw", "scripted") });' > run/walk.js
    echo 'console.log("cron ran"); $done();' > run/walk-cron.js ;;
  start)
    stop; mkdir -p run
    python3 -I walk-origin.py > run/walk-origin.log 2>&1 < /dev/null &
    echo $! > run/walk.pids; sleep 1
    (while :; do
      c() { curl -s -m 8 -o /dev/null -x http://127.0.0.1:6252 --noproxy '' "$@"; }
      o=http://walk.test:18110
      c $o/json; c $o/text; c $o/image; c $o/old; c $o/mock; c $o/scripted; c $o/large; c $o/slow; c $o/missing; c $o/error
      c -d 'name=walk&city=%E4%B8%8A%E6%B5%B7' $o/form
      c -H 'Content-Type: application/json' -d '{"operationName":"Walk","query":"query Walk($id: ID!) { node(id: $id) { id } }","variables":{"id":"1"}}' $o/graphql
      c -H 'Cookie: session=walk' -H 'Authorization: Bearer walk' $o/json
      c http://blocked.walk.test/; c http://bad.walk.test/
      sleep 4
    done) > /dev/null 2>&1 < /dev/null &
    echo $! >> run/walk.pids ;;
  stop) stop ;;
  *) sed -n 2,7p "$0" >&2; exit 2 ;;
esac
