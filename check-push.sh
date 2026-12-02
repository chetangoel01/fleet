#!/bin/zsh
# Checks the helper's alerts: it watches the Macs an iPhone names and sends that iPhone a notification, through
# Apple's push service, when one stops answering and when it answers again. Here the watched Macs, the push service
# and Tailscale's tool are stand-ins on this Mac, and the push key is made here for the scratch helper alone: no
# real Mac is asked, nothing reaches Apple and no real key is read.
#
# How it could fail, each checked below:
#   - a registration taken without the key, with a wrong one, as a GET or with Origin;
#   - a registration taken on a Mac with no push key, where it could never send;
#   - a registration naming a host that is not a plain name or address, so the helper asks somewhere else, or
#     a token or team that is not one;
#   - the device token or the push key readable in the status;
#   - one missed answer alerting (case "blip");
#   - the alert repeating every round while the Mac stays down, or an "answering again" with no alert before it;
#   - no "answering again" after a recovery;
#   - the notification malformed: the wrong device, topic or words, or a signature Apple would refuse;
#   - a send that failed counted as sent, so the alert is lost (case "push service down");
#   - a send Apple refuses for good tried again every round;
#   - this Mac's own Tailscale stopped, so every Mac looks down, and it alerts for all of them;
#   - the helper restarted in the middle of an outage, as every upgrade does, alerting twice or never saying
#     the Mac is back;
#   - a watched Mac that hangs holding up the status;
#   - a Mac taken off the list still watched.
# That Apple takes the notification and the iPhone shows it, only the real ones can show.
#
#   ./check-push.sh                  the copy from ./build.sh
#   ./check-push.sh /path/to/fleetd  another copy
set -uo pipefail
cd "${0:A:h}"
bin=${1:-build/fleetd}
port=4797 macs=4787 apple=4788
dir=$(mktemp -d)
mkdir $dir/push
touch $dir/asked
key=$(head -c 32 /dev/urandom | xxd -p -c 64)       # the commands' key, made here for the scratch helper alone
other=$(head -c 32 /dev/urandom | xxd -p -c 64)
print -n $key > $dir/key
token=$(head -c 32 /dev/urandom | xxd -p -c 64)     # a device token no iPhone has
# The push key: a P-256 key in the file Apple's would come in, named for a key ID.
openssl ecparam -name prime256v1 -genkey -noout 2>/dev/null | openssl pkcs8 -topk8 -nocrypt -out $dir/AuthKey_CHECK12345.p8 2>/dev/null
openssl ec -in $dir/AuthKey_CHECK12345.p8 -pubout -out $dir/public.pem 2>/dev/null

# Tailscale's tool: Running, or Stopped while ./tailscale.stopped is there.
print '#!/bin/sh\n[ -e "$0.stopped" ] && s=Stopped || s=Running\nprintf '"'"'{"BackendState": "%s", "Peer": {}}\\n'"'"' $s' > $dir/tailscale
chmod +x $dir/tailscale

# The watched Macs, told apart by the name they are asked under: "127.0.0.1" and "localhost". One answers 503
# while ./<name>.down is there and nothing for 30 seconds while ./<name>.hangs is.
# The push service: every request is written down, verified, as a line in ./sent; it answers 503 while ./apple.down
# is there and 410 while ./apple.refuses is.
/usr/bin/python3 -I - $dir $macs $apple <<'PY' &
import base64, json, os, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
d = sys.argv[1]
def b64(s): return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
class Mac(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        name = self.headers.get("Host", "").split(":")[0]
        open(f"{d}/asked", "a").write(name + "\n")
        if os.path.exists(f"{d}/{name}.hangs"): time.sleep(30)
        code = 503 if os.path.exists(f"{d}/{name}.down") or self.path != "/status" else 200
        self.send_response(code); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"{}")
class Apple(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        jwt = self.headers.get("authorization", "")[len("bearer "):]
        head, claims, signature = jwt.split(".")
        raw = b64(signature)
        def integer(b):
            b = b.lstrip(b"\0") or b"\0"
            b = (b"\0" if b[0] & 0x80 else b"") + b
            return b"\x02" + bytes([len(b)]) + b
        der = integer(raw[:32]) + integer(raw[32:])
        open(f"{d}/sig.der", "wb").write(b"\x30" + bytes([len(der)]) + der)
        open(f"{d}/signed", "w").write(head + "." + claims)
        signed = len(raw) == 64 and subprocess.run(["openssl", "dgst", "-sha256", "-verify", f"{d}/public.pem", "-signature", f"{d}/sig.der", f"{d}/signed"],
                                                   capture_output=True).returncode == 0
        down, refuses = os.path.exists(f"{d}/apple.down"), os.path.exists(f"{d}/apple.refuses")
        alert = body.get("aps", {}).get("alert", {})
        claims = json.loads(b64(claims))
        line = [self.path, self.headers.get("apns-topic"), self.headers.get("apns-push-type"), json.loads(b64(head)), claims.get("iss"),
                abs(claims.get("iat", 0) - time.time()) < 3600, "signed" if signed else "unsigned", alert.get("title"), alert.get("body"),
                "down" if down else "refused" if refuses else "taken"]
        open(f"{d}/sent", "a").write(json.dumps(line) + "\n")
        code, reply = (503, b"{}") if down else (410, b'{"reason": "Unregistered"}') if refuses else (200, b"")
        self.send_response(code); self.send_header("Content-Length", str(len(reply))); self.end_headers(); self.wfile.write(reply)
threading.Thread(target=ThreadingHTTPServer(("127.0.0.1", int(sys.argv[2])), Mac).serve_forever, daemon=True).start()
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[3])), Apple).serve_forever()
PY
standins=$!
helper=0
start() {
    $bin --port $port --key-file $dir/key --tailscale $dir/tailscale --reconnect-window 0 --push-folder $dir/push \
        --push-host http://127.0.0.1:$apple --watch-port $macs --watch-every 1 2>>$dir/log &
    helper=$!
    until curl -s -m 2 -o /dev/null $url/status; do sleep 0.2; done
}
trap 'kill $helper $standins 2>/dev/null; rm -rf $dir' EXIT
url=http://127.0.0.1:$port
failed=0
check() { if [[ $2 == $3 ]]; then print "ok    $1"; else print "FAIL  $1: expected $3, got $2"; failed=1; fi }
code() { curl -s -m 8 -o /dev/null -w '%{http_code}' "$@"; }
send() { code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" "$@"; }
push() { curl -s -m 8 $url/status | /usr/bin/python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("push"), sort_keys=True))'; }
sent() { [[ -s $dir/sent ]] && /usr/bin/python3 -I -c 'import json,sys; print(" | ".join("%s: %s, %s" % (l[7], l[8], l[9]) for l in map(json.loads, open(sys.argv[1]))))' $dir/sent || print nothing; }
rounds() { local before=$(wc -l < $dir/asked); until (( $(wc -l < $dir/asked) >= before + $1 * 2 )); do sleep 0.2; done; }   # two Macs a round
mark=$(print -n $token | shasum -a 256 | cut -c1-8)
both="watch=mini@127.0.0.1&watch=m1-server@localhost"
register="$url/push/register?token=$token&topic=com.example.fleet&team=TEAM123456"

start
check "no push key on this Mac: the status says nothing of alerts, and a registration is refused" "$(push) $(send "$register&$both")" "null 404"
cp $dir/AuthKey_CHECK12345.p8 $dir/push/
sleep 6     # the status is kept a few seconds
check "with a push key: the status says alerts can be sent, to no iPhone yet" "$(push)" '{"watching": []}'
check "register: without the key, with a wrong one, as a GET, with Origin: refused, and nothing kept" "$(code -X POST -H 'X-Fleet: 1' "$register&$both") $(code -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $other" "$register&$both") $(code -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" "$register&$both") $(send -H 'Origin: http://example.com' "$register&$both") $(push)" '404 404 404 404 {"watching": []}'
check "register: a token that is not one, no team, a host with a path, a host with a port, a host that is an address with a user: refused, and nothing kept" "$(send "$url/push/register?token=zz$token&topic=com.example.fleet&team=TEAM123456&$both") $(send "$url/push/register?token=$token&topic=com.example.fleet&$both") $(send "$register&watch=mini@example.com/x") $(send "$register&watch=mini@example.com:80") $(send "$register&watch=mini@a@example.com%2F") $(push)" '404 404 404 404 404 {"watching": []}'
check "register: with the key, kept, and the status shows a mark of the token and the Macs watched" "$(send "$register&$both") $(push)" "200 {\"device\": \"$mark\", \"watching\": [\"m1-server@localhost\", \"mini@127.0.0.1\"]}"
check "the status holds neither the token nor the push key" "$(curl -s -m 8 $url/status | grep -c -e $token -e "$(sed -n 2p $dir/AuthKey_CHECK12345.p8)")" "0"
rounds 4
check "both Macs answering: nothing sent" "$(sent)" "nothing"
touch $dir/127.0.0.1.down; rounds 2; rm $dir/127.0.0.1.down; rounds 6
check "blip: two missed answers send nothing" "$(sent)" "nothing"
touch $dir/127.0.0.1.down; rounds 12
check "down: one notification, however long it stays down" "$(sent)" "mini: Not answering, taken"
check "the notification: to that device, for that app, an alert, signed with the push key under its ID and team, dated now" "$(sed -n 1p $dir/sent | /usr/bin/python3 -I -c 'import json,sys; l=json.load(sys.stdin); print(l[0], l[1], l[2], l[3]["alg"], l[3]["kid"], l[4], l[5], l[6])')" "/3/device/$token com.example.fleet alert ES256 CHECK12345 TEAM123456 True signed"
kill $helper; wait $helper 2>/dev/null; start; rounds 8
check "the helper restarted while it is down: no second notification" "$(sent)" "mini: Not answering, taken"
rm $dir/127.0.0.1.down; rounds 4
check "answering again: one notification saying so" "$(sent)" "mini: Not answering, taken | mini: Answering again, taken"
rm $dir/sent
touch $dir/apple.down $dir/localhost.down; rounds 8
check "push service down: tried, not taken" "$(sent | grep -c -v taken) $(sent | grep -c 'm1-server: Not answering, down')" "1 1"
rm $dir/apple.down $dir/sent; rounds 3
check "push service back: the alert is sent, once" "$(sent)" "m1-server: Not answering, taken"
rm $dir/sent; touch $dir/apple.refuses; rm $dir/localhost.down; rounds 6
check "a notification Apple refuses for good is not tried again" "$(sent)" "m1-server: Answering again, refused"
rm $dir/apple.refuses $dir/sent
touch $dir/tailscale.stopped; sleep 2; before=$(wc -l < $dir/asked); touch $dir/127.0.0.1.down $dir/localhost.down; sleep 8
check "this Mac's Tailscale stopped: no Mac is asked, and nothing is sent" "$(( $(wc -l < $dir/asked) - before )) $(sent)" "0 nothing"
rm $dir/tailscale.stopped $dir/127.0.0.1.down $dir/localhost.down; rounds 2
touch $dir/127.0.0.1.hangs; sleep 3
check "a watched Mac that hangs: the status is still answered" "$(code -m 2 $url/status)" "200"
rm $dir/127.0.0.1.hangs
check "register again with one Mac: the other is no longer watched" "$(send "$register&watch=mini@127.0.0.1") $(push)" "200 {\"device\": \"$mark\", \"watching\": [\"mini@127.0.0.1\"]}"
sleep 12; before=$(grep -c localhost $dir/asked); rounds 3
check "and no longer asked" "$(( $(grep -c localhost $dir/asked) - before ))" "0"
exit $failed
