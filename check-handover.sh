#!/bin/zsh
# Checks that an upgraded helper hands over to its new copy when launchd would not start it again by itself, as
# while a logout or restart is pending (an app refused to quit): mini on 2026-12-03 had no helper for 96 minutes.
# A scratch copy of the helper runs under a temporary launchd job with no KeepAlive, on another port, so only the
# helper's own demand start can bring the new copy up. The installed helper and its job are not touched. A held
# logout itself cannot be made here without a real restart, so that case is for a real Mac.
#
# How it could fail, each checked below: the old copy never leaving; the new copy never started; the new copy
# started by something other than a demand start; a launchctl left running afterwards.
#
#   ./check-handover.sh                  the copy from ./build.sh
#   ./check-handover.sh /path/to/Fleet.app
set -uo pipefail
cd "${0:A:h}"
app=${1:-build/Fleet.app}
job=com.chetangoel.fleetd-handover-check
domain=gui/$(id -u)
dir=$(mktemp -d)
log=~/Library/Logs/fleetd.log
logged=$(wc -c < $log 2>/dev/null || echo 0)
failures=0
check() { if eval "$2"; then print "ok    $1"; else print "FAIL  $1"; failures=$((failures + 1)); fi }
pid() { launchctl print $domain/$job 2>/dev/null | awk '/^\tpid =/{print $3}' }
cleanup() {
    launchctl bootout $domain/$job 2>/dev/null
    [ -f $log ] && truncate -s $logged $log  # the copy writes to the installed helper's log; leave it as it was
    rm -rf $dir
}
trap cleanup EXIT

cp -R $app $dir/Fleet.app
cat > $dir/job.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Label</key><string>$job</string>
<key>ProgramArguments</key><array><string>$dir/Fleet.app/Contents/Helpers/fleetd</string><string>--port</string><string>4799</string></array>
<key>RunAtLoad</key><true/></dict></plist>
EOF
launchctl bootstrap $domain $dir/job.plist
for _ in {1..20}; do curl -s -m 1 -o /dev/null http://127.0.0.1:4799/status && break; sleep 0.5; done
first=$(pid)
start=$(date '+%Y-%m-%d %H:%M:%S')

# An upgrade: a new file where the helper was started from, with no download flag.
cp $dir/Fleet.app/Contents/Helpers/fleetd $dir/new && mv -f $dir/new $dir/Fleet.app/Contents/Helpers/fleetd
for _ in {1..45}; do sleep 1; now=$(pid); [ -n "$now" ] && [ "$now" != "$first" ] && break; done

launched=$(/usr/bin/log show --style compact --start "$start" --predicate 'process == "launchd"' 2>/dev/null | grep "$job" | grep "launching:")
check "the old copy left (it was pid $first)" '! kill -0 $first 2>/dev/null'
check "a new copy answers" '[ -n "$(pid)" ] && [ "$(pid)" != "$first" ] && curl -s -m 3 -o /dev/null http://127.0.0.1:4799/status'
check "launchd started it on demand" 'print -r -- "$launched" | grep -q "non-ipc demand"'
check "no launchctl left running" '! pgrep -f "launchctl kickstart $domain/$job" >/dev/null'

[ $failures -eq 0 ] && print "all passed" || { print "$failures failed"; exit 1 }
