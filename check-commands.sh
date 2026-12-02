#!/bin/zsh
# Checks the helper's container command, start and restart, against a stand-in for the Docker engine on a
# socket of its own, using a scratch copy of the helper on another port. No real container is touched.
# The sleep command runs a stand-in that only writes down that it was asked: this Mac is not put to sleep. How it
# could fail, each checked below: taken without the key; a Mac set never to sleep (`pmset disablesleep 1`, as
# Amphetamine sets) saying it will sleep, which m1-server did on 2026-12-02. Which of the last two cases runs
# depends on this Mac's own setting. A copy of the helper from before the stand-in refuses to start at its option, so
# no check here reaches the real `pmset sleepnow`.
#
# How the key could fail, each checked below: a command taken with no key on this Mac, with a key file too short
# to be one, with no key sent, with a wrong one, with part of the right one, or with the key in the address
# and not the header; an old key still taken after a new one is saved; the key itself readable in the status.
#
# The fan command runs a stand-in for Cooler's apply-profile, which only writes down what it was given: this
# Mac's fans are not touched. How it could fail, each checked below: taken without the key; a name that is no
# profile, or a curve of the caller's own, reaching Cooler; a name given another profile's curve; Automatic sent
# as a curve; Cooler refusing and the helper saying it switched.
#
# The restart command runs a stand-in that only writes down that it was asked: this Mac is not restarted. How it
# could fail, each checked below: taken without the key; System Events refusing (the permission not given) and
# the helper saying the Mac is restarting.
#
#   ./check-commands.sh                  the copy from ./build.sh
#   ./check-commands.sh /path/to/fleetd  another copy
set -uo pipefail
cd "${0:A:h}"
bin=${1:-build/fleetd}
port=4798
dir=$(mktemp -d)
sock=$dir/docker.sock
log=$dir/asked

# The stand-in engine: two containers, and a line in $log for every POST it is sent.
/usr/bin/python3 -I - $sock $log <<'PY' &
import json, socketserver, sys
LIST = [{"Id": "aa11", "Names": ["/web"], "State": "exited", "Status": "Exited (1) 2 hours ago", "Ports": []},
        {"Id": "bb22", "Names": ["/db_1"], "State": "running", "Status": "Up 3 days", "Ports": [{"PublicPort": 5432}]}]
class H(socketserver.StreamRequestHandler):
    def handle(self):
        method, path, _ = self.rfile.readline().decode().split(" ", 2)
        while self.rfile.readline() not in (b"\r\n", b""): pass
        if method == "POST":
            open(sys.argv[2], "a").write(path + "\n")
            known = path in ("/containers/aa11/start", "/containers/bb22/restart", "/containers/aa11/restart", "/containers/bb22/start")
            self.wfile.write(b"HTTP/1.0 204 No Content\r\n\r\n" if known else b"HTTP/1.0 404 Not Found\r\n\r\n")
        else:
            body = json.dumps(LIST).encode()
            self.wfile.write(b"HTTP/1.0 200 OK\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
socketserver.UnixStreamServer(sys.argv[1], H).serve_forever()
PY
engine=$!
key=$(head -c 32 /dev/urandom | xxd -p -c 64)       # made here, for the scratch helper alone
other=$(head -c 32 /dev/urandom | xxd -p -c 64)
print '#!/bin/sh\n[ -e "$0.refuses" ] && exit 1\necho asked >> "$0.given"' > $dir/restart; chmod +x $dir/restart
cp $dir/restart $dir/sleep
print '#!/bin/sh\n[ -e "$0.refuses" ] && exit 1\nprintf "%s|%s\\n" "$1" "$(cat)" >> "$0.given"' > $dir/apply; chmod +x $dir/apply
$bin --port $port --docker-socket $sock --key-file $dir/key --apply-profile $dir/apply --sleep-tool $dir/sleep --restart-tool $dir/restart 2>/dev/null &
helper=$!
trap 'kill $helper $engine 2>/dev/null; rm -rf $dir' EXIT
sleep 2

failed=0
check() { if [[ $2 == $3 ]]; then print "ok    $1"; else print "FAIL  $1: expected $3, got $2"; failed=1; fi }
code() { curl -s -m 25 -o /dev/null -w '%{http_code}' "$@"; }
asked() { [[ -e $log ]] && tr '\n' ' ' < $log | sed 's/ $//' || print nothing; }
url=http://127.0.0.1:$port

send() { code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" "$@"; }       # a command as the iPhone sends it
mark() { curl -s -m 8 $url/status | /usr/bin/python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("key"))'; }

check "no key on this Mac: a command carrying one is refused, and the status shows none" "$(send $url/containers/web/start) $(mark) $(asked)" "404 None nothing"
print -n short > $dir/key
check "a key file too short to be a key: the same" "$(code -X POST -H 'X-Fleet: 1' -H 'X-Fleet-Key: short' $url/containers/web/start) $(mark) $(asked)" "404 None nothing"
print -n $key > $dir/key
check "no key sent, a wrong one, part of the right one, the key in the address: refused" "$(code -X POST -H 'X-Fleet: 1' $url/containers/web/start) $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $other" $url/containers/web/start) $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: ${key[1,40]}" $url/containers/web/start) $(code -X POST -H 'X-Fleet: 1' "$url/containers/web/start?key=$key") $(asked)" "404 404 404 404 nothing"
sleep 6     # the status is kept a few seconds
check "the status carries a mark of the key and not the key" "$(mark) $(curl -s -m 8 $url/status | grep -c $key)" "$(print -n $key | shasum -a 256 | cut -c1-8) 0"
(( failed )) && exit 1      # with the key not holding, the rest would only mislead, and the sleep checks could sleep this Mac

check "the helper lists the stand-in's containers" "$(curl -s -m 8 $url/status | /usr/bin/python3 -I -c 'import json,sys; print([(c["name"], c["state"]) for c in json.load(sys.stdin)["containers"]["items"]])')" "[('db_1', 'running'), ('web', 'exited')]"
check "a request without the X-Fleet header is refused" "$(code -X POST -H "X-Fleet-Key: $key" $url/containers/web/start) $(asked)" "404 nothing"
check "a request a web page could send (with Origin) is refused" "$(send -H 'Origin: http://example.com' $url/containers/web/start) $(asked)" "404 nothing"
check "a GET does nothing" "$(code -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" $url/containers/web/start) $(asked)" "404 nothing"
check "only start and restart are commands" "$(send $url/containers/web/stop) $(send $url/containers/web/kill) $(asked)" "404 404 nothing"
check "a name the engine did not list is refused, and never sent to it" "$(send $url/containers/nosuch/start) $(send $url/containers/aa11/start) $(send --path-as-is "$url/containers/web/../db_1/start") $(send "$url/containers/web%2F..%2Fx/start") $(asked)" "502 502 404 502 nothing"
check "start: the engine is asked by the container's id" "$(send $url/containers/web/start) $(asked)" "200 /containers/aa11/start"
check "restart: the same, for a running one" "$(send $url/containers/db_1/restart) $(asked)" "200 /containers/aa11/start /containers/bb22/restart"

# What the stand-in was given, a word each: "automatic", or "curve:" with the idle speed and how many points each curve has.
fans() { [[ -e $dir/apply.given ]] && /usr/bin/python3 -I -c '
import json, sys
said = []
for line in open(sys.argv[1]):
    how, _, edit = line.rstrip("\n").partition("|")
    said.append(how if not edit else "%s:%d:%d:%d" % (how, json.loads(edit)["baselineRPM"], len(json.loads(edit)["curve"]), len(json.loads(edit)["palmCurve"])))
print(" ".join(said))' $dir/apply.given || print nothing; }
check "fans: without the key, refused" "$(code -X POST -H 'X-Fleet: 1' $url/fans/quiet) $(fans)" "404 nothing"
check "fans: a name that is no profile, and a curve of the caller's own, never reach Cooler" "$(send $url/fans/custom) $(send $url/fans/Quiet) $(send $url/fans/quiet/now) $(send $url/fans/) $(send -d '{"baselineRPM":0}' $url/fans/curve) $(send "$url/fans/quiet?baselineRPM=0") $(fans)" "404 404 404 404 404 404 nothing"
check "fans: a profile's name gives Cooler that profile's curve" "$(send $url/fans/quiet) $(send $url/fans/max-cooling) $(fans)" "200 200 curve:1200:5:4 curve:1800:2:2"
check "fans: Automatic is not a curve" "$(send $url/fans/automatic) $(fans)" "200 curve:1200:5:4 curve:1800:2:2 automatic"
touch $dir/apply.refuses
check "fans: Cooler refusing is not reported as done" "$(send $url/fans/cooler) $(fans)" "502 curve:1200:5:4 curve:1800:2:2 automatic"
print -n $other > $dir/key
check "a new key saved: the old one is refused and the new one taken, with no restart" "$(send $url/containers/web/restart) $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $other" $url/containers/web/restart) $(asked)" "404 200 /containers/aa11/start /containers/bb22/restart /containers/aa11/restart"
print -n $key > $dir/key
sleeps() { [[ -e $dir/sleep.given ]] && wc -l < $dir/sleep.given | tr -d ' ' || print 0; }
check "sleep: without the key, without the header, with Origin, as a GET and under another name, refused" "$(code -X POST -H 'X-Fleet: 1' $url/power/sleep) $(code -X POST -H "X-Fleet-Key: $key" $url/power/sleep) $(send -H 'Origin: http://example.com' $url/power/sleep) $(code -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" $url/power/sleep) $(send -H 'Host: example.com' $url/power/sleep) $(send $url/power/off) $(sleeps)" "404 404 404 404 404 404 0"
if pmset -g | grep -q 'SleepDisabled.*1'; then
    check "sleep: this Mac is set never to sleep, so refused and not tried" "$(send $url/power/sleep) $(sleep 2; sleeps)" "502 0"
else
    check "sleep: with the key, asked for once" "$(send $url/power/sleep) $(sleep 2; sleeps)" "200 1"
fi
restarts() { [[ -e $dir/restart.given ]] && wc -l < $dir/restart.given | tr -d ' ' || print 0; }
check "restart: without the key, with a wrong one, as a GET, with Origin: refused, and nothing asked for" "$(code -X POST -H 'X-Fleet: 1' $url/power/restart) $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $other" $url/power/restart) $(code -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" $url/power/restart) $(send -H 'Origin: http://example.com' $url/power/restart) $(restarts)" "404 404 404 404 0"
check "restart: with the key, asked for once" "$(send $url/power/restart) $(restarts)" "200 1"
touch $dir/restart.refuses
check "restart: System Events refusing is not reported as restarting" "$(send $url/power/restart) $(restarts)" "502 1"
check "the status is still answered" "$(code $url/status)" "200"
exit $failed
