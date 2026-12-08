#!/bin/bash
# Guest-only: the nodes page when the subscription cannot be read, then 重试 after its server
# comes up (docs/acceptance.md 1.1.2). shots/<name>/nodes-1-failed.png, nodes-2-retried.png.
set -u
cd "$(dirname "$0")"; here=$PWD
name=${1:?name}; lang=${2:-zh}; look=${3:-light}
out=shots/$name; mkdir -p "$out"
A() { sudo -n launchctl asuser 501 sudo -n -u admin "$@"; }
P() { pgrep -x SluiceApp | tail -1; }
SE() { echo "tell application \"System Events\" to tell (first process whose unix id is $(P))"; }
pkill -f serve.py; rm -f ~/Library/Caches/Sluice/*.txt ~/Library/Caches/Sluice/*.meta.json
./app.sh start nodes.conf "$lang" "$look" nodes
sleep 6
A osascript -e "$(SE) to set frontmost to true" > /dev/null; sleep 1
A screencapture -x "$here/$out/nodes-1-failed.png"
nohup python3 serve.py > /dev/null 2>&1 < /dev/null & sleep 1
# A real click on 重试: the empty view is centred in the content area, so the button sits at a
# fixed place in the 1180x820 window app.sh puts at 590,40 (SwiftUI's empty-view button is not
# reachable through System Events' entire contents).
main='(first window whose subrole is "AXStandardWindow")'
# The window may still be settling from launch: put it where the offsets assume, then click.
A osascript -e "$(SE) to set position of $main to {590, 40}" -e "$(SE) to set size of $main to {1180, 820}" > /dev/null; sleep 1.5
A ~/ui-review/click $((590 + 696)) $((40 + 486))
sleep 6
A screencapture -x "$here/$out/nodes-2-retried.png"
./app.sh stop
