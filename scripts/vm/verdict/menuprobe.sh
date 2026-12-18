#!/bin/bash
# Guest-only: opens the status menu of the menu bar helper (bundle from MENUBAR=1 verdict.sh,
# app from MENUBAR=1 app.sh start) while recording the screen, for a frame-by-frame look at
# its opening (user 12-17: text moved after the menu appeared). Also clicks a submenu's
# 测试延迟 when asked. Results in shots/menu-<name>.mov and the helper's log.
#   menuprobe.sh open <name>                 open, hold 2 s, close
#   menuprobe.sh test <name> <row title>     open, hover the row, click 测试延迟 in its submenu
set -u
cd "$(dirname "$0")"; here=$PWD
A() { sudo -n launchctl asuser 501 sudo -n -u admin "$@"; }
item() {
  A osascript -e 'tell application "System Events" to tell process "SluiceMenuBar" to get {position, size} of menu bar item 1 of menu bar 1' \
    | tr -d ' ' | tr ',' ' '
}
read -r x y w h <<<"$(item)"
[ -n "${h:-}" ] || { echo "no status item of SluiceMenuBar" >&2; exit 1; }
cx=$((x + w / 2)); cy=$((y + h / 2))
name=${2:?name}
mkdir -p shots
A ./mouse move 900 600 2>/dev/null || true
A screencapture -x -v -V 4 -k "$here/shots/menu-$name.mov" &
rec=$!
sleep 0.8
A ./mouse click "$cx" "$cy"
case "$1" in
  open) sleep 2 ;;
  test)
    row=${3:?row title}
    sleep 0.6
    pos=$(A osascript -e "tell application \"System Events\" to tell process \"SluiceMenuBar\" to get position of menu item \"$row\" of menu 1 of menu bar item 1 of menu bar 1" | tr -d ' ' | tr ',' ' ')
    read -r rx ry <<<"$pos"
    A ./mouse move $((rx + 40)) $((ry + 10)); sleep 0.6
    sub=$(A osascript -e "tell application \"System Events\" to tell process \"SluiceMenuBar\" to get position of menu item 1 of menu 1 of menu item \"$row\" of menu 1 of menu bar item 1 of menu bar 1" | tr -d ' ' | tr ',' ' ')
    read -r sx sy <<<"$sub"
    A ./mouse move $((sx + 40)) $((sy + 10)); sleep 0.2
    A ./mouse click $((sx + 40)) $((sy + 10)); sleep 1.5 ;;
esac
A osascript -e 'tell application "System Events" to key code 53' >/dev/null
wait $rec
echo "shots/menu-$name.mov  item at $cx,$cy"
