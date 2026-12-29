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
# How reading a request could fail, each checked below: the status answered under a Host that is not this Mac's own
# (this Mac's name on another port than 4791, Tailscale forwards to; another name; an address outside 100.64.0.0/10;
# two Host headers; none), or refused under one that is; a line after the blank line that ends the headers taken for
# a header; a request that comes in two pieces not answered; connections that send nothing kept for 20 s, or so many
# of them that a status cannot get in.
#
# The fan command runs a stand-in for Cooler's apply-profile, which only writes down what it was given: this
# Mac's fans are not touched. How it could fail, each checked below: taken without the key; a name that is no
# profile, or a curve of the caller's own, reaching Cooler; a name given another profile's curve; Automatic sent
# as a curve; Cooler refusing and the helper saying it switched; a switch still going after 18 s stopped there, which
# could cut Cooler's script off before its clean-up.
#
# The restart command runs a stand-in that only writes down that it was asked: this Mac is not restarted. How it
# could fail, each checked below: taken without the key; System Events refusing (the permission not given) and
# the helper saying the Mac is restarting.
#
# The lock command runs a stand-in that only writes down that it was asked: this Mac's screen is not locked. How it
# could fail, each checked below: taken without the key; the lock failing and the helper saying the screen is locked.
# That the real lock locks, and that the helper answers behind a locked screen, only a real Mac can show.
#
# The backup command runs a stand-in for `tmutil`: no backup is started. How it could fail, each checked below:
# taken without the key; `tmutil` refusing and the helper saying a backup started; `tmutil` taking the request and
# starting nothing, as it does on a Mac with no backup disk, and the helper saying one started.
#
# A restart an app stops is named in the status. The check sends loginwindow's two notices under a name of its own
# (never Apple's, which every app on this Mac would hear), with Finder as the app that would not quit. How it could
# fail, each checked below: nothing named; the app named by its bundle ID and not its name; the name kept after the
# logout is cancelled. Whether a helper hears loginwindow's real notice only a real stopped restart can show.
#
# The downloads commands run in a stand-in for qBittorrent's container, which only writes down what it was sent.
# How they could fail, each checked below: taken without the key; a cap not on the helper's list, or a limit of the
# caller's own, reaching qBittorrent; a cap sent in the wrong unit; pause or resume reaching a download that is
# finished, or an id qBittorrent did not give; qBittorrent 4, which has no stop or start, left paused or running;
# pause or resume answering before qBittorrent lists the change (it does at its next refresh, which the stand-in
# makes a second later), so that the status the apps ask for next still says what was so before.
#
# The wake command sends its packet to this Mac's own network, on a port of the check's own and for a hardware
# address no machine has, from a list of Macs that is the check's own: Fleet's is not read. How it could fail, each
# checked below: taken without the key; an address from the request, or a name this Mac does not remember,
# reaching the network; a Mac remembered on another network, which the packet cannot reach, offered or tried; the
# packet malformed; the status giving a hardware address away.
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
qbt=$dir/qbittorrent

# The stand-in engine: three containers, and a line in $log for every POST it is sent but the commands run in
# qBittorrent's container. Those it answers as qBittorrent would from inside it, and writes each form posted to
# qBittorrent's interface in $qbt; with $qbt.old there it is qBittorrent 4, which has no stop or start.
/usr/bin/python3 -I - $sock $log $qbt <<'PY' &
import json, os, socketserver, sys, time
LIST = [{"Id": "aa11", "Names": ["/web"], "State": "exited", "Status": "Exited (1) 2 hours ago", "Ports": []},
        {"Id": "bb22", "Names": ["/db_1"], "State": "running", "Status": "Up 3 days", "Ports": [{"PublicPort": 5432}]},
        {"Id": "cc33", "Names": ["/qbittorrent"], "State": "running", "Status": "Up 3 days", "Ports": []}]
# Three unfinished downloads, one paused, and one whose id is none qBittorrent gives, which must reach no command; a
# media selector's probe, which is neither shown nor paused; a 5 MB/s cap.
QBT = {"torrents": [
    {"hash": "a" * 40, "name": "Some.Movie", "progress": 0.43, "dlspeed": 2100000, "eta": 742, "state": "downloading", "category": "radarr", "size": 4000000000},
    {"hash": "b" * 64, "name": "Some.Show", "progress": 0.07, "dlspeed": 0, "eta": 8640000, "state": "stoppedDL", "category": "tv-sonarr"},
    {"hash": "c|d&limit=0", "name": "Odd", "progress": 0.5, "dlspeed": 0, "eta": 8640000, "state": "queuedDL", "category": ""},
    {"hash": "e" * 40, "name": "Probe", "progress": 0.01, "dlspeed": 0, "eta": 8640000, "state": "downloading", "category": "selector-probe"}],
    "transfer": {"dl_info_speed": 2100000, "dl_rate_limit": 4999168}}
# A stop or start shows in the list only a second later, as qBittorrent shows it at its next refresh.
LATER = []
EXECS, EXITS = {}, {}
class H(socketserver.StreamRequestHandler):
    def reply(self, status, body=b""):
        self.wfile.write(b"HTTP/1.0 %s\r\nContent-Length: %d\r\n\r\n" % (status, len(body)) + body)
    def handle(self):
        method, path, _ = self.rfile.readline().decode().split(" ", 2)
        length = 0
        while (line := self.rfile.readline()) not in (b"\r\n", b""):
            if line.lower().startswith(b"content-length:"): length = int(line.split(b":")[1])
        body = self.rfile.read(length)
        part = path.split("/")
        if method == "POST" and path == "/containers/qbittorrent/exec":
            made = "%040x" % (len(EXECS) + 1)
            EXECS[made] = json.loads(body)["Cmd"]
            self.reply(b"201 Created", json.dumps({"Id": made}).encode())
        elif method == "POST" and part[1] == "exec" and part[-1] == "start":
            cmd, out, code = EXECS[part[2]], b"", 0
            if cmd[:2] == ["sh", "-c"] and "/torrents/info" in cmd[2]:
                for when, ids, state in [later for later in LATER if later[0] <= time.time()]:
                    LATER.remove((when, ids, state))
                    for torrent in QBT["torrents"]:
                        if torrent["hash"] in ids: torrent["state"] = state
                # Asked for anything but the unfinished ones, it gives a finished one too, which no command may reach.
                done = [] if "filter=downloading" in cmd[2] else [{"hash": "d" * 40, "name": "Done", "progress": 1, "state": "stoppedUP"}]
                out = json.dumps(dict(QBT, torrents=QBT["torrents"] + done)).encode()
            elif cmd[0] == "wget" and "--post-data" in cmd:
                api = cmd[-1].split("/api/v2/")[1]
                if api in ("torrents/stop", "torrents/start") and os.path.exists(sys.argv[3] + ".old"):
                    code = 1        # wget, given a 404
                else:
                    form = cmd[cmd.index("--post-data") + 1]
                    open(sys.argv[3], "a").write(api + " " + form + "\n")
                    states = {"torrents/stop": "stoppedDL", "torrents/pause": "pausedDL", "torrents/start": "downloading", "torrents/resume": "downloading"}
                    if api in states: LATER.append((time.time() + 1, form.split("=", 1)[1].split("|"), states[api]))
            else:
                code = 127
            EXITS[part[2]] = code
            self.reply(b"200 OK", out)
        elif method == "GET" and part[1] == "exec":
            self.reply(b"200 OK", json.dumps({"ExitCode": EXITS.get(part[2])}).encode())
        elif method == "POST":
            open(sys.argv[2], "a").write(path + "\n")
            known = path in ("/containers/aa11/start", "/containers/bb22/restart", "/containers/aa11/restart", "/containers/bb22/start")
            self.reply(b"204 No Content" if known else b"404 Not Found")
        else:
            self.reply(b"200 OK", json.dumps(LIST).encode())
socketserver.UnixStreamServer(sys.argv[1], H).serve_forever()
PY
engine=$!
key=$(head -c 32 /dev/urandom | xxd -p -c 64)       # made here, for the scratch helper alone
other=$(head -c 32 /dev/urandom | xxd -p -c 64)
print '#!/bin/sh\n[ -e "$0.refuses" ] && exit 1\necho asked >> "$0.given"' > $dir/restart; chmod +x $dir/restart
cp $dir/restart $dir/sleep
cp $dir/restart $dir/lock
# `startbackup` is written down, fails while .refuses is there, and starts a backup unless .idle is; `status` says whether one runs.
cat > $dir/tmutil <<'SH'
#!/bin/sh
case "$1" in
startbackup) [ -e "$0.refuses" ] && exit 1; echo asked >> "$0.given"; [ -e "$0.idle" ] || touch "$0.running" ;;
status) [ -e "$0.running" ] && echo '    Running = 1;' || echo '    Running = 0;' ;;
esac
SH
chmod +x $dir/tmutil
wakeport=40009
sleeper=02:11:22:33:44:55       # locally administered: no network card is made with it
print '#!/bin/sh\n[ -e "$0.refuses" ] && exit 1\n[ -e "$0.slow" ] && { sleep 20; echo done > "$0.finished"; exit 0; }\nprintf "%s|%s\\n" "$1" "$(cat)" >> "$0.given"' > $dir/apply; chmod +x $dir/apply
$bin --port $port --docker-socket $sock --key-file $dir/key --apply-profile $dir/apply --sleep-tool $dir/sleep --restart-tool $dir/restart \
    --lock-tool $dir/lock --backup-tool $dir/tmutil --links-file $dir/links.plist --wake-port $wakeport --logout-notices fleet.check.$$ 2>/dev/null &
helper=$!
# Every packet that reaches this Mac on the wake port, a line each, in hex.
/usr/bin/python3 -I - $wakeport $dir/heard <<'PY' &
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("", int(sys.argv[1])))
while True:
    open(sys.argv[2], "a").write(s.recv(2048).hex() + "\n")
PY
listener=$!
trap 'kill $helper $engine $listener 2>/dev/null; rm -rf $dir' EXIT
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
sleep 6     # the status is kept a few seconds, and the one before said the same of no key at all
check "a key file too short to be a key: the same" "$(code -X POST -H 'X-Fleet: 1' -H 'X-Fleet-Key: short' $url/containers/web/start) $(mark) $(asked)" "404 None nothing"
print -n $key > $dir/key
check "no key sent, a wrong one, part of the right one, the key in the address: refused" "$(code -X POST -H 'X-Fleet: 1' $url/containers/web/start) $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $other" $url/containers/web/start) $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: ${key[1,40]}" $url/containers/web/start) $(code -X POST -H 'X-Fleet: 1' "$url/containers/web/start?key=$key") $(asked)" "404 404 404 404 nothing"
sleep 6     # the status is kept a few seconds
check "the status carries a mark of the key and not the key" "$(mark) $(curl -s -m 8 $url/status | grep -c $key)" "$(print -n $key | shasum -a 256 | cut -c1-8) 0"
(( failed )) && exit 1      # with the key not holding, the rest would only mislead, and the sleep checks could sleep this Mac

check "the helper lists the stand-in's containers" "$(curl -s -m 8 $url/status | /usr/bin/python3 -I -c 'import json,sys; print([(c["name"], c["state"]) for c in json.load(sys.stdin)["containers"]["items"]])')" "[('db_1', 'running'), ('qbittorrent', 'running'), ('web', 'exited')]"
# A request written out in full, sent in one piece, and the code it is answered with (000 for none). Python, since curl
# adds a Host header of its own and may send a body apart from the headers.
raw() { /usr/bin/python3 -I -c '
import os, socket, sys
reply = b""
try:
    s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=25)
    s.sendall(os.fsencode(sys.argv[2]))
    while part := s.recv(65536):
        reply += part
except OSError:
    pass
print(reply.split(b" ")[1].decode() if reply.startswith(b"HTTP/") else "000")' $port "$1"; }
crlf=$'\r\n'
hosts() { for host in "$@"; do raw "GET /status HTTP/1.1${crlf}Host: $host${crlf}${crlf}"; done | tr '\n' ' ' | sed 's/ $//'; }
name=${(L)$(hostname -s)}
check "the status, asked as 127.0.0.1 or localhost on any port, by a Tailscale address on any port, or by this Mac's name on 4791, bare or under .ts.net" \
    "$(hosts 127.0.0.1:$port localhost:$port localhost 100.64.0.1:$port 100.127.255.254 $name:4791 $name.tail-check.ts.net:4791)" "200 200 200 200 200 200 200"
check "the status, asked by this Mac's name on another port or on none, under another domain, by an address outside Tailscale's range or another name: refused" \
    "$(hosts $name:$port $name $name.tail-check.ts.net:$port $name.example.com:4791 100.128.0.1 100.63.255.255 10.0.0.1 example.com:4791 100.64.0.1.example.com)" \
    "404 404 404 404 404 404 404 404 404"
check "the status, with two Host headers, one of them good, or with none: refused" \
    "$(raw "GET /status HTTP/1.1${crlf}Host: example.com${crlf}Host: 127.0.0.1:$port${crlf}${crlf}") $(raw "GET /status HTTP/1.1${crlf}${crlf}")" "404 404"
check "a request that comes in two pieces, half a second apart, is answered" "$(/usr/bin/python3 -I -c '
import socket, sys, time
port = int(sys.argv[1])
s = socket.create_connection(("127.0.0.1", port), timeout=25)
s.sendall(b"GET /status HTTP/1.1\r\nHo")
time.sleep(0.5)
s.sendall(b"st: 127.0.0.1:%d\r\n\r\n" % port)
reply = s.recv(64)
print(reply.split(b" ")[1].decode() if reply.startswith(b"HTTP/") else "000")' $port)" "200"
# 70 connections that send nothing, then a status: at most 64 are kept, so the oldest seven make room for the rest and
# the status at once, and each of the others is dropped 5 s after it came.
check "70 connections that send nothing: a status still gets in, the oldest make room at once, and the rest go after 5 s" "$(/usr/bin/python3 -I -c '
import select, socket, sys, time
port = int(sys.argv[1])
idle = [socket.create_connection(("127.0.0.1", port)) for _ in range(70)]
time.sleep(0.5)
s = socket.create_connection(("127.0.0.1", port), timeout=25)
s.sendall(b"GET /status HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n" % port)
reply = s.recv(64)
def dropped():
    count = 0
    for c in idle:
        if select.select([c], [], [], 0)[0]:
            try:
                count += c.recv(1) == b""
            except OSError:
                count += 1
    return count
time.sleep(0.3)
early = dropped()
time.sleep(6)
late = dropped()
print(reply.split(b" ")[1].decode() if reply.startswith(b"HTTP/") else "000",
      "room-made" if 7 <= early <= 10 else "%d-dropped-at-once" % early, "all-gone" if late == 70 else "%d-gone" % late)' $port)" "200 room-made all-gone"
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
rm $dir/apply.refuses; touch $dir/apply.slow
check "fans: a switch still going after 18 s is answered 502 and left to finish" "$(send $url/fans/quiet) $(sleep 4; cat $dir/apply.finished 2>/dev/null || print stopped)" "502 done"
rm $dir/apply.slow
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
# Restart turned off in the Fleet menu (a file beside the key): refused, nothing asked for, and the status says so.
restartOff() { curl -s -m 8 $url/status | /usr/bin/python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("restart_off"))'; }
touch $dir/no-restart
sleep 6  # requests closer than 5 s apart share one status
check "restart turned off: refused, nothing asked for, and the status says so" "$(send $url/power/restart) $(restarts) $(restartOff)" "404 1 True"
rm $dir/no-restart
sleep 6
check "restart turned on again: the status no longer says off" "$(restartOff)" "None"
check "a header after the blank line that ends the headers is none: refused, and nothing asked for" \
    "$(raw "POST /power/restart HTTP/1.1${crlf}Host: 127.0.0.1:$port${crlf}X-Fleet-Key: $key${crlf}Content-Length: 12${crlf}${crlf}X-Fleet: 1${crlf}") $(restarts)" "404 1"
touch $dir/restart.refuses
check "restart: System Events refusing is not reported as restarting" "$(send $url/power/restart) $(restarts)" "502 1"
locks() { [[ -e $dir/lock.given ]] && wc -l < $dir/lock.given | tr -d ' ' || print 0; }
check "lock: without the key, with a wrong one, as a GET, with Origin: refused, and nothing asked for" "$(code -X POST -H 'X-Fleet: 1' $url/power/lock) $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $other" $url/power/lock) $(code -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" $url/power/lock) $(send -H 'Origin: http://example.com' $url/power/lock) $(locks)" "404 404 404 404 0"
check "lock: with the key, asked for once" "$(send $url/power/lock) $(locks)" "200 1"
touch $dir/lock.refuses
check "lock: a lock that fails is not reported as locked" "$(send $url/power/lock) $(locks)" "502 1"

backups() { [[ -e $dir/tmutil.given ]] && wc -l < $dir/tmutil.given | tr -d ' ' || print 0; }
check "backup: without the key, with a wrong one, as a GET, with Origin: refused, and nothing asked for" "$(code -X POST -H 'X-Fleet: 1' $url/backup/start) $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $other" $url/backup/start) $(code -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" $url/backup/start) $(send -H 'Origin: http://example.com' $url/backup/start) $(backups)" "404 404 404 404 0"
touch $dir/tmutil.idle
check "backup: \`tmutil\` taking the request and starting nothing is not reported as started" "$(send $url/backup/start) $(backups)" "502 1"
rm $dir/tmutil.idle
check "backup: with the key, asked for, and a backup runs" "$(send $url/backup/start) $(backups)" "200 2"
check "backup: asked while one runs, the same" "$(send $url/backup/start) $(backups)" "200 3"
rm $dir/tmutil.running; touch $dir/tmutil.refuses
check "backup: \`tmutil\` refusing is not reported as started" "$(send $url/backup/start) $(backups)" "502 3"

# The downloads commands, against the stand-in's qBittorrent.
posted() { [[ -e $qbt ]] && tr '\n' ' ' < $qbt | sed 's/ $//' || print nothing; }
a40=$(repeat 40 print -n a); b64=$(repeat 64 print -n b)
check "downloads: the status carries each one's state and category, the speed, the cap and whether all are paused" "$(curl -s -m 8 $url/status | /usr/bin/python3 -I -c 'import json,sys; d=json.load(sys.stdin)["downloads"]; print(d["bytes_per_s"], d["cap_bytes_per_s"], d["paused"], [(i["state"], i["category"]) for i in d["items"]])')" "2100000 4999168 False [('queued', ''), ('downloading', 'radarr'), ('paused', 'tv-sonarr')]"
check "downloads: without the key, with a wrong one, as a GET, with Origin: refused, and nothing sent" "$(code -X POST -H 'X-Fleet: 1' $url/downloads/pause) $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $other" $url/downloads/cap/5) $(code -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" $url/downloads/pause) $(send -H 'Origin: http://example.com' $url/downloads/resume) $(posted)" "404 404 404 404 nothing"
check "downloads: a cap not on the list or not written plainly, a limit of the caller's own, other words: refused, and nothing sent" "$(send $url/downloads/cap/3) $(send $url/downloads/cap/05) $(send $url/downloads/cap/-1) $(send $url/downloads/cap/) $(send "$url/downloads/cap/5?limit=0") $(send $url/downloads/cap/5/x) $(send $url/downloads/stop) $(send $url/downloads/delete) $(posted)" "404 404 404 404 404 404 404 404 nothing"
check "downloads: a cap from the list reaches qBittorrent in bytes a second, and 0 lifts it" "$(send $url/downloads/cap/5) $(send $url/downloads/cap/0) $(posted)" "200 200 transfer/setDownloadLimit limit=5000000 transfer/setDownloadLimit limit=0"
rm -f $qbt
check "downloads: pause and resume reach only unfinished downloads, by qBittorrent's ids, and an id that is none is left out" "$(send $url/downloads/pause) $(send $url/downloads/resume) $(posted)" "200 200 torrents/stop hashes=$a40|$b64 torrents/start hashes=$a40|$b64"
# What the apps show next: they ask for the status as soon as the command answers.
ours() { curl -s -m 8 $url/status | /usr/bin/python3 -I -c 'import json,sys; print(",".join(i["state"] for i in json.load(sys.stdin)["downloads"]["items"] if i["name"] in ("Some.Movie", "Some.Show")))'; }
check "downloads: the status asked as pause or resume answers already shows the change, which qBittorrent lists a second later" "$(send $url/downloads/pause) $(ours) $(send $url/downloads/resume) $(ours)" "200 paused,paused 200 downloading,downloading"
rm -f $qbt; touch $qbt.old
check "downloads: qBittorrent 4, which has no stop or start, is sent pause and resume" "$(send $url/downloads/pause) $(send $url/downloads/resume) $(posted)" "200 200 torrents/pause hashes=$a40|$b64 torrents/resume hashes=$a40|$b64"

# Two Macs for the scratch helper to remember: one on this Mac's own network, one on a network this Mac is not on.
subnet=$(curl -s -m 8 $url/status | /usr/bin/python3 -I -c 'import json,sys; print(json.load(sys.stdin)["network"].get("subnet", ""))')
heard() { [[ -s $dir/heard ]] && sort -u $dir/heard | tr '\n' ' ' | sed 's/ $//' || print nothing; }
wakes() { curl -s -m 8 $url/status | /usr/bin/python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("wakes"))'; }
if [[ -n $subnet ]]; then
    check "wake: with no list of Macs, none is offered and none woken" "$(wakes) $(send $url/wake/sleeper) $(heard)" "None 404 nothing"
    /usr/bin/python3 -I -c 'import plistlib, sys
plistlib.dump({"links": {"sleeper": {"mac": sys.argv[2], "subnet": sys.argv[3]}, "far": {"mac": "02:aa:bb:cc:dd:ee", "subnet": "10.250.250.0/24"}}}, open(sys.argv[1], "wb"))' $dir/links.plist $sleeper $subnet
    sleep 6     # the status is kept a few seconds
    check "wake: the status offers the Mac on this network by name, and gives no hardware address" "$(wakes) $(curl -s -m 8 $url/status | grep -c -e $sleeper -e 02:aa:bb:cc:dd:ee)" "['sleeper'] 0"
    check "wake: without the key, with a wrong one, as a GET, with Origin: refused, and nothing sent" "$(code -X POST -H 'X-Fleet: 1' $url/wake/sleeper) $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $other" $url/wake/sleeper) $(code -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" $url/wake/sleeper) $(send -H 'Origin: http://example.com' $url/wake/sleeper) $(sleep 1; heard)" "404 404 404 404 nothing"
    check "wake: an address from the request, a name not remembered, a Mac on another network: refused, and nothing sent" "$(send $url/wake/$sleeper) $(send $url/wake/02:aa:bb:cc:dd:ee) $(send $url/wake/nobody) $(send $url/wake/far) $(send $url/wake/) $(send $url/wake/sleeper/now) $(sleep 1; heard)" "404 404 404 404 404 404 nothing"
    check "wake: with the key, the packet for that Mac goes out: six FF, then its address sixteen times" "$(send $url/wake/sleeper) $(sleep 1; heard)" "200 ffffffffffff$(repeat 16 print -n ${sleeper//:/})"
else
    print "skip  wake: this Mac is on no network"
fi
notice() { /usr/bin/swift - fleet.check.$$.$1 <<'SWIFT'
import Foundation
DistributedNotificationCenter.default().postNotificationName(Notification.Name(CommandLine.arguments[1]), object: "com.apple.finder", userInfo: nil, deliverImmediately: true)
SWIFT
}
stopped() { curl -s -m 8 $url/status | /usr/bin/python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("restart_stopped_by"))'; }
check "restart stopped: nothing named before any notice" "$(stopped)" "None"
notice logoutInterrupted; sleep 1
check "restart stopped: the app that would not quit is named, by its name" "$(stopped)" "Finder"
notice logoutCancelled; sleep 1
check "restart stopped: the name goes once the logout is cancelled" "$(stopped)" "None"
check "the status is still answered" "$(code $url/status)" "200"
exit $failed
