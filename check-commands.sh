#!/bin/zsh
# Checks the helper's container command, start and restart, against a stand-in for the Docker engine on a
# socket of its own, using a scratch copy of the helper on another port. No real container is touched.
# Of the sleep command it checks only what is refused: a request the helper took would put this Mac to sleep.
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
$bin --port $port --docker-socket $sock 2>/dev/null &
helper=$!
trap 'kill $helper $engine 2>/dev/null; rm -rf $dir' EXIT
sleep 2

failed=0
check() { if [[ $2 == $3 ]]; then print "ok    $1"; else print "FAIL  $1: expected $3, got $2"; failed=1; fi }
code() { curl -s -m 25 -o /dev/null -w '%{http_code}' "$@"; }
asked() { [[ -e $log ]] && tr '\n' ' ' < $log | sed 's/ $//' || print nothing; }
url=http://127.0.0.1:$port

check "the helper lists the stand-in's containers" "$(curl -s -m 8 $url/status | /usr/bin/python3 -I -c 'import json,sys; print([(c["name"], c["state"]) for c in json.load(sys.stdin)["containers"]["items"]])')" "[('db_1', 'running'), ('web', 'exited')]"
check "a request without the X-Fleet header is refused" "$(code -X POST $url/containers/web/start) $(asked)" "404 nothing"
check "a request a web page could send (with Origin) is refused" "$(code -X POST -H 'X-Fleet: 1' -H 'Origin: http://example.com' $url/containers/web/start) $(asked)" "404 nothing"
check "a GET does nothing" "$(code -H 'X-Fleet: 1' $url/containers/web/start) $(asked)" "404 nothing"
check "only start and restart are commands" "$(code -X POST -H 'X-Fleet: 1' $url/containers/web/stop) $(code -X POST -H 'X-Fleet: 1' $url/containers/web/kill) $(asked)" "404 404 nothing"
check "a name the engine did not list is refused, and never sent to it" "$(code -X POST -H 'X-Fleet: 1' $url/containers/nosuch/start) $(code -X POST -H 'X-Fleet: 1' $url/containers/aa11/start) $(code -X POST -H 'X-Fleet: 1' --path-as-is "$url/containers/web/../db_1/start") $(code -X POST -H 'X-Fleet: 1' "$url/containers/web%2F..%2Fx/start") $(asked)" "502 502 404 502 nothing"
check "start: the engine is asked by the container's id" "$(code -X POST -H 'X-Fleet: 1' $url/containers/web/start) $(asked)" "200 /containers/aa11/start"
check "restart: the same, for a running one" "$(code -X POST -H 'X-Fleet: 1' $url/containers/db_1/restart) $(asked)" "200 /containers/aa11/start /containers/bb22/restart"
check "sleep: without the header, with Origin, as a GET and under another name, refused" "$(code -X POST $url/power/sleep) $(code -X POST -H 'X-Fleet: 1' -H 'Origin: http://example.com' $url/power/sleep) $(code -H 'X-Fleet: 1' $url/power/sleep) $(code -X POST -H 'X-Fleet: 1' -H 'Host: example.com' $url/power/sleep) $(code -X POST -H 'X-Fleet: 1' $url/power/restart)" "404 404 404 404 404"
check "the status is still answered" "$(code $url/status)" "200"
exit $failed
