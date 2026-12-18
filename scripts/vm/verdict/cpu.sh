#!/bin/bash
# Guest-only: the app's CPU while each main-window page sits still (and with the panel open), with
# the app started by app.sh start …: a page that keeps laying itself out shows here.
# cpu.sh [seconds per page]
cd "$(dirname "$0")"
A() { sudo -n launchctl asuser 501 sudo -n -u admin "$@"; }
pid=$(pgrep -x SluiceApp | tail -1); secs=${1:-8}
cpu() { local a b; a=$(ps -o cputime= -p $pid | awk -F'[:.]' '{print ($1*60+$2)*100+$3}'); sleep $secs; b=$(ps -o cputime= -p $pid | awk -F'[:.]' '{print ($1*60+$2)*100+$3}'); echo $(( (b-a) / secs ))%; }
i=0
for p in $(A osascript sidebar-rows.applescript "$pid"); do
  A ./mouse click "${p%,*}" "${p#*,}"; A ./mouse move 1780 1100; sleep 3
  echo "page $i $(cpu)"; i=$((i+1))
done
A osascript -e 'tell application "System Events" to keystroke "r" using {option down, command down}'; sleep 4
echo "panel $(cpu)"
