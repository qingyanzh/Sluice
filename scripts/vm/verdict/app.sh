#!/bin/bash
# Guest-only: starts the core on a profile and the test bundle attached to it (CI attach mode:
# the app does not own the core and takes nothing over: no system proxy, no enhanced mode, no
# Helper), window at 590,40 1180x820, with the real desktop guard card floating at the top left
# (`-SluiceE2ECards 1`). An ordinary launch cannot start the core outside an installed
# Sluice.app (it asks the Helper), so attach mode is the way here. docs/acceptance.md 1.1.2.
#   app.sh start <profile.conf> [zh|en] [light|dark] [pane]
#   app.sh shot <name>          whole screen to shots/<name>.png
#   app.sh stop
set -u
cd "$(dirname "$0")"; here=$PWD
A() { sudo -n launchctl asuser 501 sudo -n -u admin "$@"; }
P() { pgrep -x SluiceApp | tail -1; }
SE() { echo "tell application \"System Events\" to tell (first process whose unix id is $(P))"; }
domain=dev.sluice.Sluice.vmcheck
# MENUBAR=1: a bundle built with MENUBAR=1 verdict.sh (id dev.sluice.Sluice, menu bar helper).
helper_env=()
if [[ ${MENUBAR:-} == 1 ]]; then domain=dev.sluice.Sluice; helper_env=(SLUICE_E2E_MENUBAR_HELPER=1); fi
# PERF=1: page switch times and main-thread stalls in app.log (PerformanceProbe.swift; perf.sh).
if [[ ${PERF:-} == 1 ]]; then helper_env+=(SLUICE_PERF=1); fi
stop() { sudo -n pkill -x SluiceApp; sudo -n pkill -x SluiceMenuBar; sudo -n pkill -f "sluice run"; sleep 1; }
case "${1:-}" in
  start)
    conf=${2:?profile}; lang=${3:-zh}; look=${4:-light}; pane=${5:-guard}
    stop
    mkdir -p run shots; cp "$conf" run/; conf=$here/run/$(basename "$conf")
    nohup ./sluice run "$conf" > core.log 2>&1 < /dev/null &
    for _ in $(seq 40); do curl -s -m 1 -o /dev/null "http://127.0.0.1:6170/v1/status" && break; sleep 0.5; done
    # The card's switch, place and level, and the appearance, are read from the bundle's own
    # domain (UserDefaults.standard), not the attached run's throwaway one.
    A defaults write $domain desktopCard.guard.enabled -bool true
    A defaults write $domain desktopCard.guard.floating -bool true
    A defaults write $domain appearance -string "$look"
    case $lang in en) languages='(en)' ;; *) languages='("zh-Hans")' ;; esac
    rm -f /tmp/sluice-ready.json
    A env ${helper_env[@]+"${helper_env[@]}"} GITHUB_ACTIONS=true SLUICE_E2E=1 SLUICE_CORE="$here/sluice" "$here/SluiceCheck.app/Contents/MacOS/SluiceApp" \
      -SluiceE2EAPI 127.0.0.1:6170 -SluiceE2EConfig "$conf" -SluiceE2EPane "$pane" -SluiceE2EReady /tmp/sluice-ready.json \
      -SluiceE2ECards 1 -AppleLanguages "$languages" -appearance "$look" > app.log 2>&1 < /dev/null &
    for _ in $(seq 45); do [ -f /tmp/sluice-ready.json ] && break; sleep 1; done
    sleep 2
    main='(first window whose subrole is "AXStandardWindow")'
    A osascript -e "$(SE) to set frontmost to true" -e "$(SE) to set position of $main to {590, 40}" -e "$(SE) to set size of $main to {1180, 820}" > /dev/null
    ;;
  shot) A screencapture -x "$here/shots/$2.png" ;;
  stop) stop ;;
  *) sed -n 2,10p "$0" >&2; exit 2 ;;
esac
