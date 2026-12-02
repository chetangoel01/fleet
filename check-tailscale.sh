#!/bin/zsh
# Checks that the helper starts a stopped Tailscale after a start-up, against a stand-in for Tailscale's tool that
# only writes down what it was asked: this Mac's Tailscale is not touched. A copy of the helper from before the
# stand-in refuses to start at its option.
#
# How it could fail, each checked below:
#   - it acts long after the Mac started, so a helper restarted by an upgrade turns on a Tailscale that was
#     turned off on purpose (case "late", which needs this Mac to have been up a quarter hour);
#   - it gives up when Tailscale's tool cannot be read yet, as just after sign-in (case "unready");
#   - it takes one refusal as the end (case "refused");
#   - it runs `up` on a Tailscale that is signed out, which would wait on a sign-in (case "signed-out");
#   - it goes on running `up` once Tailscale is running (case "stopped", counted again at the end);
#   - the status waits on it (case "stopped", whose `up` takes four seconds);
#   - it leaves no trace of having done it (case "stopped": `started_by_fleet` in the status).
#
#   ./check-tailscale.sh                  the copy from ./build.sh
#   ./check-tailscale.sh /path/to/fleetd  another copy
set -uo pipefail
cd "${0:A:h}"
bin=${1:-build/fleetd}
dir=$(mktemp -d)
helpers=()
trap 'kill $helpers 2>/dev/null; rm -rf $dir' EXIT

# The stand-in: `status --json` gives the state in ./state, or fails while ./unready is there; `up` is written
# down in ./ups, fails while ./refuses is there (and takes that away), and otherwise leaves the state Running.
standin() {
    mkdir $dir/$1
    print -n $2 > $dir/$1/state
    cat > $dir/$1/tailscale <<'SH'
#!/bin/sh
d=$(dirname "$0")
case "$1" in
status) [ -e "$d/unready" ] && exit 1; printf '{"BackendState": "%s", "Peer": {}}\n' "$(cat "$d/state")" ;;
up) echo asked >> "$d/ups"; sleep 4; [ -e "$d/refuses" ] && { rm "$d/refuses"; exit 1; }; printf Running > "$d/state" ;;
esac
SH
    chmod +x $dir/$1/tailscale
}
start() { $bin --port $2 --tailscale $dir/$1/tailscale ${@:3} 2>/dev/null & helpers+=($!); }
ups() { [[ -e $dir/$1/ups ]] && wc -l < $dir/$1/ups | tr -d ' ' || print 0; }
state() { cat $dir/$1/state; }
failed=0
check() { if [[ $2 == $3 ]]; then print "ok    $1"; else print "FAIL  $1: expected $3, got $2"; failed=1; fi }

standin stopped Stopped;        start stopped 4801 --reconnect-window 99999999
standin late Stopped;           start late 4802
standin signed-out NeedsLogin;  start signed-out 4803 --reconnect-window 99999999
standin unready Stopped;        touch $dir/unready/unready;  start unready 4804 --reconnect-window 99999999
standin refused Stopped;        touch $dir/refused/refuses;  start refused 4805 --reconnect-window 99999999

sleep 2
check "the status is answered while \`up\` runs" "$(curl -s -m 2 -o /dev/null -w '%{http_code}' http://127.0.0.1:4801/status) $(state stopped)" "200 Stopped"
sleep 8
rm $dir/unready/unready
check "stopped after a start-up: \`up\` is run once, and the status says the helper did it" "$(ups stopped) $(state stopped) $(curl -s -m 8 http://127.0.0.1:4801/status | /usr/bin/python3 -I -c 'import json,sys; print("started_by_fleet" in json.load(sys.stdin)["tailnet"])')" "1 Running True"
sleep 45
check "running: \`up\` is not run again" "$(ups stopped)" "1"
if (( $(sysctl -n kern.boottime | sed 's/.* sec = \([0-9]*\).*/\1/') < $(date +%s) - 900 )); then
    check "late: a helper started long after the Mac leaves a stopped Tailscale alone" "$(ups late) $(state late)" "0 Stopped"
else
    print "skip  late: this Mac started up less than a quarter hour ago"
fi
check "signed out: left alone" "$(ups signed-out) $(state signed-out)" "0 NeedsLogin"
check "unready: Tailscale's tool unreadable at first, then stopped, is started" "$(ups unready) $(state unready)" "1 Running"
check "refused: one refusal is not the end" "$(ups refused) $(state refused)" "2 Running"
exit $failed
