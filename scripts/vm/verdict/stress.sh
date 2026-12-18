#!/bin/bash
# Guest-only: switch pages, hide/show the sidebar and resize the window in a loop under traffic,
# with the app started by app.sh start …; prints whether the app is still alive. The crash on
# 3.0.1 threw from a table updating its columns while its scroll view's insets changed.
# stress.sh [rounds]
cd "$(dirname "$0")"
A() { sudo -n launchctl asuser 501 sudo -n -u admin "$@"; }
pid=$(pgrep -x SluiceApp | tail -1); rows=($(A osascript sidebar-rows.applescript "$pid"))
win() { A osascript -e "tell application \"System Events\" to tell (first process whose unix id is $pid) to set size of window 1 to {$1, $2}" >/dev/null 2>&1; }
for r in $(seq 1 ${1:-20}); do
  for i in 0 6 12 3 0 9; do
    p=${rows[$i]}; A ./mouse click "${p%,*}" "${p#*,}"; sleep 0.15
    A osascript -e 'tell application "System Events" to keystroke "s" using {control down, command down}'; sleep 0.1
    A osascript -e 'tell application "System Events" to keystroke "s" using {control down, command down}'; sleep 0.1
    [ $((i % 2)) = 0 ] && win 1000 700 || win 1500 900
    kill -0 $pid 2>/dev/null || { echo "died round $r"; exit 1; }
  done
done
echo alive
