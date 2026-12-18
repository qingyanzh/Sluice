#!/bin/bash
# Guest-only: a screenshot of every page of the main window (each sidebar row in turn), named
# <prefix>-NN.png in shots/, with the app started by app.sh start …; the window is set to
# <width> x 820 first. pages.sh <prefix> [width]
set -u
cd "$(dirname "$0")"
A() { sudo -n launchctl asuser 501 sudo -n -u admin "$@"; }
prefix=${1:?prefix}; width=${2:-1180}
pid=$(pgrep -x SluiceApp | tail -1)
A osascript -e "tell application \"System Events\" to tell (first process whose unix id is $pid) to set size of (first window whose subrole is \"AXStandardWindow\") to {$width, 820}" >/dev/null
sleep 1
i=0
for p in $(A osascript sidebar-rows.applescript "$pid"); do
  A ./mouse click "${p%,*}" "${p#*,}"; A ./mouse move 1780 1100; sleep 2.2
  A screencapture -x "shots/$prefix-$(printf %02d $i).png"; i=$((i + 1))
done
echo "$i pages"
