#!/bin/zsh
# Checks the helper's container command, start and restart, against a stand-in for the Docker engine on a
# socket of its own, using a scratch copy of the helper on another port. No real container is touched.
# Of the sleep command it checks only what is refused: a request the helper took would put this Mac to sleep.
#
# How the key could fail, each checked below: a command taken with no key on this Mac, with a key file too short
# to be one, with no key sent, with a wrong one, with part of the right one, or with the key in the address
# and not the header; an old key still taken after a new one is saved; the key itself readable in the status.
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
$bin --port $port --docker-socket $sock --key-file $dir/key 2>/dev/null &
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
print -n $other > $dir/key
check "a new key saved: the old one is refused and the new one taken, with no restart" "$(send $url/containers/web/restart) $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $other" $url/containers/web/restart) $(asked)" "404 200 /containers/aa11/start /containers/bb22/restart /containers/aa11/restart"
print -n $key > $dir/key
check "sleep: without the key, without the header, with Origin, as a GET and under another name, refused" "$(code -X POST -H 'X-Fleet: 1' $url/power/sleep) $(code -X POST -H "X-Fleet-Key: $key" $url/power/sleep) $(send -H 'Origin: http://example.com' $url/power/sleep) $(code -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" $url/power/sleep) $(send -H 'Host: example.com' $url/power/sleep) $(send $url/power/restart)" "404 404 404 404 404 404"
check "the status is still answered" "$(code $url/status)" "200"
exit $failed
