#!/bin/bash
# Guest-only: one round over the network verdict's states in a real window (scripts/vm/README.md
# section 4). Run detached (`nohup ./tour.sh <name> zh light &`): the offline step takes en0 down,
# and ssh with it. Each state gets the whole screen with the guard page and the desktop card
# (<state>.png), the notification list opened from the toolbar (<state>-list.png) and the
# activity page (<state>-activity.png, by a click on the sidebar), in
# shots/<name>/; the core's verdict at each shot goes to shots/<name>/verdicts.txt.
set -u
cd "$(dirname "$0")"; here=$PWD
name=${1:?name}; lang=${2:-zh}; look=${3:-light}
out=shots/$name; rm -rf "$out"; mkdir -p "$out"; rm -f "$out.done"
exec > "$out/tour.log" 2>&1
A() { sudo -n launchctl asuser 501 sudo -n -u admin "$@"; }
P() { pgrep -x SluiceApp | tail -1; }
SE() { echo "tell application \"System Events\" to tell (first process whose unix id is $(P))"; }
main='(first window whose subrole is "AXStandardWindow")'
bell() { A osascript -e "$(SE) to click (first button of toolbar 1 of $main whose description is \"$1\")" > /dev/null 2>&1; }
front() { A osascript -e "$(SE) to set frontmost to true" > /dev/null; sleep 0.5; }
# Waits up to $2 seconds for the verdict line to match $1.
until_verdict() { for _ in $(seq "$2"); do ./state.sh verdict | grep -q "$1" && return 0; sleep 1; done; echo "never: $1 ($(./state.sh verdict))"; }
shoot() {
  front; echo "$1: $(./state.sh verdict)" >> "$out/verdicts.txt"
  A screencapture -x "$here/$out/$1.png"
  bell "$notifications"; sleep 1.5; A screencapture -x "$here/$out/$1-list.png"
  A osascript -e 'tell application "System Events" to key code 53' > /dev/null; sleep 0.8
  pane activity; A screencapture -x "$here/$out/$1-activity.png"; pane guard
}
# Switches the page by a real click on the sidebar row (window at 590,40, app.sh): the attach
# mode's own pane request only listens once the first page reported ready, which the guard
# page does not.
pane() { case $1 in activity) A ~/ui-review/click $((590 + 73)) $((40 + 130)) ;; *) A ~/ui-review/click $((590 + 91)) $((40 + 306)) ;; esac; sleep 2.5; }
guarded() { curl -s -m 8 -o /dev/null -x http://127.0.0.1:6252 https://chatgpt.com/ & }
case $lang in en) notifications=Notifications ;; *) notifications=通知 ;; esac
grace=14   # the notice waits 10 s (NetworkNoticeGrace) before it goes out

./state.sh restore
./app.sh start verdict.conf "$lang" "$look" guard
./state.sh normal; until_verdict '^{"layer": null, "state": "ok"}' 30; sleep 3
shoot 01-normal
./state.sh exit; until_verdict '"exit", "state": "failed"' 40; sleep 3
shoot 02-exit
./state.sh normal; until_verdict '^{"layer": null, "state": "ok"}' 40
./state.sh internet; until_verdict '"internet", "state": "failed"' 40; guarded; sleep $grace
shoot 03-internet
./state.sh normal; until_verdict '^{"layer": null, "state": "ok"}' 40; sleep 3
shoot 04-internet-back
./state.sh captive; until_verdict '"captive", "state": "failed"' 40; guarded; sleep $grace
shoot 05-captive
./state.sh login; until_verdict '^{"layer": null, "state": "ok"}' 40; sleep 3
shoot 06-captive-back
./state.sh confirm
( ./state.sh offline 45 ) &
sleep 3; until_verdict '"link", "state": "failed"' 20; guarded; sleep $grace
shoot 07-offline
wait
until_verdict '"state": "unknown"' 30; sleep 2
shoot 08-confirming
./state.sh normal; until_verdict '^{"layer": null, "state": "ok"}' 60; sleep 3
shoot 09-back
./app.sh stop
./state.sh restore
touch "$out.done"
