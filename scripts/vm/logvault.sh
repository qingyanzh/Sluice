#!/bin/bash
# Guest-only check of the protected log store (docs/design-notes.md “受保护的日志库”): runs the
# helper as root and confirms that its logs survive `rm -rf` and `sudo rm -rf`, that only the
# helper removes archives, and that retention keeps 72 hours and drops what is past 7 days.
set -u
[ "${SLUICE_VM_GUEST:-}" = 1 ] || { echo 'Use run-t86.sh --test logvault' >&2; exit 2; }
cd "$(dirname "$0")"
here=$PWD
mkdir -p logs
rm -f logs/done
exec > logs/logvault-output.txt 2>&1
. ./guest-common.sh
store=/Library/Logs/Sluice
trap 'cleanup; echo "$fails" > logs/done' EXIT
flags() { ls -ldO "$1" 2>/dev/null | awk '{print $5}'; }
stamp() { date -u -v-"$1" +%Y%m%dT%H%M%SZ; }

section "a store left by an older helper, with archives of several ages"
cleanup
sudo chflags -R noschg,nosappnd,nosunlnk "$store" 2>/dev/null; sudo rm -rf "$store"
sudo mkdir -p "$store"
old=core-$(stamp 8d).log.gz; recent=core-$(stamp 48H).log.gz; other=events-$(stamp 9d).log.gz
for name in "$old" "$recent" "$other"; do echo x | gzip | sudo tee "$store/$name" > /dev/null; done
echo "the old layout's previous file" | sudo tee "$store/core.previous.log" > /dev/null
install_helper

section "the app's streams reach the store through appendLog"
printf 'event line\n' > event.txt; printf 'core line from the app\n' > core.txt
check "events append" "'$helper' client log events event.txt | grep -q 'appended 11'"
check "core append" "'$helper' client log core core.txt | grep -q appended"
check "an unknown stream is refused" "'$helper' client log secrets core.txt | grep -q 'unknown log stream'"
head -c $((1024 * 1024 + 1)) /dev/zero > big.bin
check "a chunk over 1 MB is refused" "'$helper' client log core big.bin | grep -q 'too large'"
check "events.log holds the line" "grep -q 'event line' '$store/events.log'"

section "retention: past 7 days goes, inside 72 hours stays, each stream on its own"
check "the 8-day core archive is gone" "test ! -e '$store/$old'"
check "the 48-hour core archive stays" "test -e '$store/$recent'"
check "the 9-day events archive is gone" "test ! -e '$store/$other'"
check "the old previous file became an archive" "test ! -e '$store/core.previous.log' && ls '$store' | grep -q '^core-.*\\.log\\.gz$'"

section "rotation into protected gzip archives"
before=$(ls "$store" | grep -c '^core-')
head -c $((700 * 1000)) /dev/urandom | base64 > chunk.txt
for _ in $(seq 15); do "$helper" client log core chunk.txt > /dev/null; done
after=$(ls "$store" | grep -c '^core-')
check "10 MB of output cut a new archive" "[ '$after' -gt '$before' ]" "before $before after $after"
newest=$(ls -t "$store" | grep '^core-.*gz$' | head -1)
check "the new archive is valid gzip" "gzip -t '$store/$newest'"
check "current file stays under 10 MB" "[ \$(stat -f %z '$store/core.log') -le 10485760 ]"

section "flags: append-only folder and current files, immutable archives"
for item in "$store" "$store/core.log" "$store/events.log"; do
  check "sappnd on $item" "[[ '$(flags "$item")' == *sappnd* ]]" "$(flags "$item")"
done
for item in "$store/$newest" "$store/$recent"; do
  check "schg on $item" "[[ '$(flags "$item")' == *schg* ]]" "$(flags "$item")"
done

section "nobody else deletes the logs"
rm -rf "$store" 2>/dev/null; rm -f "$store/core.log" 2>/dev/null
check "rm -rf as the user leaves them" "test -s '$store/core.log' && test -e '$store/$newest'"
sudo rm -rf "$store" 2> logs/sudo-rm.txt
check "sudo rm -rf leaves them" "test -s '$store/core.log' && test -e '$store/$newest' && test -e '$store/$recent'"
check "sudo rm -rf reports Operation not permitted" "grep -q 'Operation not permitted' logs/sudo-rm.txt"
sudo mv "$store" /tmp/moved-logs 2>/dev/null
check "the folder cannot be renamed away" "test -d '$store' && test ! -e /tmp/moved-logs"
size=$(stat -f %z "$store/core.log")
sudo sh -c ": > '$store/core.log'" 2>/dev/null
check "root cannot empty the current file" "[ \$(stat -f %z '$store/core.log') -eq '$size' ]"

section "a core started by the helper writes into the store"
mark=$(stat -f %z "$store/core.log")
check "core starts" "start '$here/tun-test.conf'"
sleep 3
check "its run marker and output are in core.log" "tail -c +$((mark + 1)) '$store/core.log' | grep -q 'Sluice Helper started the core'"
stop
ls -lO "$store" > logs/store-listing.txt
