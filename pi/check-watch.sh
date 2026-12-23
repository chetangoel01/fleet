#!/bin/bash
# Checks fleet-watch.py against stand-ins for the Macs, Apple's push service and Tailscale. Run it where the watcher
# runs (the Pi): it needs python3 with cryptography and curl. Nothing real is contacted and no real key is used.
# Run it as the watcher's user, not root: one case makes the state folder read-only, which root would write anyway.
#
# What can go wrong, and the case that shows it doesn't:
#  - a Mac that answers gets a notification anyway                      -> "an answering Mac: nothing sent"
#  - a short outage is reported                                          -> "four missed rounds: nothing sent"
#  - a real outage is missed, or reported twice                          -> "five missed rounds: one Not answering", "still down: no repeat"
#  - the return is missed                                                -> "back: one Answering again"
#  - a restart during an outage repeats or forgets the alert, a name
#    with a space is split, or a damaged byte stops the watcher          -> "restarted while down, with a damaged line: no repeat"
#  - the Pi's own Tailscale going down looks like every Mac going down   -> "Pi off the tailnet: nothing asked, nothing sent"
#  - the Pi out of touch with Tailscale's servers, or with Apple, ends
#    in a false pair of alerts once it is back                           -> "Pi out of touch with Tailscale: …", "no answer from Apple: …"
#  - an expired token drops the alert                                    -> "an expired token: a new one, and the notification sent at once"
#  - a notification Apple fails is dropped, or the failure goes unseen   -> "Apple fails a notification: …", "… clears once one goes out"
#  - the token Apple gets is not a valid ES256 signature                 -> "Apple's stand-in accepts the signature"
#  - the signed token shows up on a command line, or in a file on the
#    SD card, where a full or read-only card stops every alert           -> "the token is never in curl's arguments", "… on a pipe", "a read-only state folder: …"
#  - short names don't resolve, since the Pi runs without Tailscale DNS  -> every case: Macs are named by short name only
#  - bad registrations are stored                                        -> "a bad registration is refused"
#  - a web page or a device without the key can sign up                  -> "a sign-up without X-Fleet …", "… with an Origin …", "with the key on the Pi: …"
#  - Macs dropped from the registration are still asked, or the one
#    left is not                                                         -> "register again with one Mac: only it is asked"
#  - a host off the tailnet is asked, or a redirect followed             -> "a host off the tailnet: …", "a redirect is not followed"
#  - an empty watch list keeps old alerts                                -> "no Macs left: the alerted list emptied"
#  - no push key: the Pi claims it can send                              -> "no key: no push in status, register refused"
#  - a stuck or failing round goes unseen                                -> "the last round is recent", "a failing round shows, and clears"
#  - the journal never answering holds the rounds up                     -> "a journal that never answers holds a round up 10 s at most"
#  - no backup drive samples yet: the status makes up a reading          -> "drive: no samples, named with no reading"
#  - a reading loses its time, so an old one looks current               -> "drive: the last sample, with its time"
#  - an unmounted drive or a blank SMART read breaks the status          -> "drive: unmounted, blanks left out"
#  - one odd reading breaks the whole status                             -> "drive: odd numbers left out, the answer still JSON", "a cut-off backup record: …"
#  - a long samples file is read whole, or its end misread               -> "drive: a long samples file, read from its end"
#  - the firmware's power bits are read wrong                            -> "pi: under-voltage now, throttled since start-up"
#  - no firmware tool makes up a power reading or breaks the status      -> "pi: no firmware tool, power left out"
#  - the firmware's other two flags are read wrong                       -> "pi: clock capped and soft limit now"
#  - what the Pi is, its load, memory and Tailscale address go missing   -> "pi: what it is and runs"
#  - a stopped service looks running, a missing unit shows up, or a
#    failed one shows when it last started                               -> "pi: services, a missing unit left out, a failed one since it failed"
#  - a service's start or a timer's last run is misread                  -> same case: smbd since; "pi: a timer's last run, given as a date"
#  - power dips in the kernel's log are miscounted or misdated           -> "pi: power dips in the log, the last one, where it starts"
#  - an unconnected Mac's last connection is lost                        -> "drive: unmounted, blanks left out" (the last connected sample)
#  - slowdowns and low power are not timed, or the day's peak is lost    -> "pi: a day's slowdown, low power and peak"
#  - the CPU's busy share is never taken                                 -> "pi: CPU busy share after a round"
#  - wear, the Mac's connection, the last day or the share's cap wrong   -> "drive: wear, connection, the last day, the cap" (Samba's 440G is 472.4 GB)
#  - a day-old sample counts in the last day                             -> same case: the older, hotter sample is left out
#  - Time Machine's record of finished backups is misread                -> "backups: count, first and last"
set -u
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'chmod -R u+w "$work" 2>/dev/null; kill $(jobs -p) 2>/dev/null; rm -rf "$work"' EXIT
mkdir -p "$work/keys" "$work/state"
failures=0
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; failures=$((failures + 1)); fi; }

python3 - "$work" <<'EOF'
import sys
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives import serialization
k = ec.generate_private_key(ec.SECP256R1())
open(sys.argv[1] + "/keys/AuthKey_TESTKEY123.p8", "wb").write(k.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
open(sys.argv[1] + "/public.pem", "wb").write(k.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo))
EOF

# Stand-ins: Macs on 127.0.0.2 to .5 answer while "$work/up-<ip>" exists, redirect to .5 while "$work/redirect-<ip>"
# does, and note each answer in "$work/asked" as "<ip> <code>". Apple notes each notification it takes in "$work/sent";
# while "$work/apple-gone" exists it closes the connection without an answer, while "$work/apple-500" exists it fails
# with a 500, and once "$work/apple-expired" exists it refuses that token as expired, then and every time it comes back.
cat > "$work/stand.py" <<'EOF'
import base64, json, os, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature
work = sys.argv[1]
public = serialization.load_pem_public_key(open(work + "/public.pem", "rb").read())
expired = set()
class Mac(BaseHTTPRequestHandler):
    def do_GET(self):
        ip = self.server.server_address[0]
        code = 302 if os.path.exists(f"{work}/redirect-{ip}") else 200 if os.path.exists(f"{work}/up-{ip}") else 503
        with open(work + "/asked", "a") as f:
            f.write(f"{ip} {code}\n")
        self.send_response(code)
        if code == 302:
            self.send_header("Location", "http://127.0.0.5:4787/status")
        self.end_headers()
        if code == 200:
            self.wfile.write(b"{}")
    def log_message(self, *a): pass
class Apple(BaseHTTPRequestHandler):
    def answer(self, code, reason):
        body = json.dumps({"reason": reason}).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        if os.path.exists(work + "/apple-gone"):
            return
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        token = self.headers["authorization"].split(" ")[1]
        head, claims, sig = token.split(".")
        pad = lambda s: base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
        raw = pad(sig)
        try:
            public.verify(encode_dss_signature(int.from_bytes(raw[:32], "big"), int.from_bytes(raw[32:], "big")), f"{head}.{claims}".encode(), ec.ECDSA(hashes.SHA256()))
            valid = json.loads(pad(head))["kid"] == "TESTKEY123" and json.loads(pad(claims))["iss"] == "ABCDE12345"
        except Exception:
            valid = False
        alert = body["aps"]["alert"]
        line = f"{alert['title']}|{alert['body']}|{'valid' if valid else 'invalid'}|{self.headers['apns-topic']}"
        if os.path.exists(work + "/apple-expired"):
            os.remove(work + "/apple-expired")
            expired.add(token)
        for refused, code, reason in ((token in expired, 403, "ExpiredProviderToken"), (os.path.exists(work + "/apple-500"), 500, "InternalServerError")):
            if refused:
                open(work + "/refused", "a").write(f"{line}|{reason}\n")
                return self.answer(code, reason)
        open(work + "/sent", "a").write(line + "\n")
        self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
for ip in ("127.0.0.2", "127.0.0.3", "127.0.0.4", "127.0.0.5"):
    threading.Thread(target=ThreadingHTTPServer((ip, 4787), Mac).serve_forever, daemon=True).start()
ThreadingHTTPServer(("127.0.0.1", 4788), Apple).serve_forever()
EOF
python3 "$work/stand.py" "$work" &

# Tailscale stand-in: running unless "$work/ts-down" exists, out of touch with its servers while "$work/pi-offline"
# does, and answering with a peer list that is not one while "$work/ts-garbage" does; it knows the two Macs by short
# name only. 127.0.0.4 and .5 are not on its tailnet.
cat > "$work/tailscale" <<EOF
#!/bin/bash
state=Running; [ -e "$work/ts-down" ] && state=Stopped
online=true; [ -e "$work/pi-offline" ] && online=false
peers='{"a":{"HostName":"macone","DNSName":"macone.example.ts.net.","TailscaleIPs":["127.0.0.2"]},"b":{"HostName":"mactwo","DNSName":"mactwo.example.ts.net.","TailscaleIPs":["127.0.0.3"]}}'
[ -e "$work/ts-garbage" ] && peers='[]'
printf '{"BackendState":"%s","Self":{"Online":%s,"TailscaleIPs":["127.0.0.1"]},"Peer":%s}\n' "\$state" "\$online" "\$peers"
EOF
chmod +x "$work/tailscale"

# Records every curl the watcher runs, so the arguments can be searched for the token.
mkdir "$work/bin"
# systemd stand-in: smbd runs, broken has failed (after an older start), any other unit is not there.
cat > "$work/bin/systemctl" <<'EOF2'
#!/bin/bash
case "$2" in
    smbd) printf 'LoadState=loaded\nActiveState=active\nSubState=running\nActiveEnterTimestamp=@1765000000\n' ;;
    # As systemd 252 answered on the Pi (2026-12-09): the last run, an hour ago, as a date in the local zone despite
    # --timestamp=unix, and its monotonic twin as a span, not a number.
    ticker.timer) printf 'LoadState=loaded\nActiveState=active\nSubState=waiting\nActiveEnterTimestamp=@1765000000\nLastTriggerUSec=%s\nLastTriggerUSecMonotonic=1month 4d 4h 34min 12.345678s\n' "$(date -d '-1 hour' '+%a %Y-%m-%d %H:%M:%S %Z')" ;;
    broken) printf 'LoadState=loaded\nActiveState=failed\nSubState=failed\nActiveEnterTimestamp=@1764000000\nInactiveEnterTimestamp=@1765100000\n' ;;
    *) printf 'LoadState=not-found\nActiveState=inactive\nSubState=dead\n' ;;
esac
EOF2
chmod +x "$work/bin/systemctl"
# The journal of this start-up, kept in memory and short of its oldest lines, as on the Pi: the kernel's part (-k)
# starts at its first power dip, of two; the whole journal starts earlier, with another unit's line. While
# "$work/journal-hangs" exists, the whole journal prints nothing and does not end.
cat > "$work/journalctl" <<EOF2
#!/bin/bash
if [ "\$1" = -k ]; then
    printf '%s\n' "1765150000.250000 pi kernel: hwmon hwmon1: Undervoltage detected!" \\
        "1765150004.000000 pi kernel: hwmon hwmon1: Voltage normalised" "1765200300.500000 pi kernel: hwmon hwmon1: Undervoltage detected!" \\
        "-- Boot 0123 --"
elif [ -e "$work/journal-hangs" ]; then
    exec sleep 30
else
    printf '%s\n' "1765080000.000000 pi systemd-journald[200]: Runtime Journal is using 8.0M" "1765150000.250000 pi kernel: hwmon hwmon1: Undervoltage detected!"
fi
EOF2
chmod +x "$work/journalctl"
# Samba's settings with the share's cap, and Time Machine's record of two finished backups, readable without sudo.
printf '[TimeMachine]\n   path = /srv/timemachine/backups\n   fruit:time machine max size = 440G\n' > "$work/smb.conf"
mkdir -p "$work/backups/macone.sparsebundle"
record="$work/backups/macone.sparsebundle/com.apple.TimeMachine.SnapshotHistory.plist"
python3 - "$record" <<'EOF2'
import datetime, plistlib, sys
done = [(datetime.datetime(2026, 12, 8, 19, 38, 31), "2026-12-08-143831.backup"), (datetime.datetime(2026, 12, 8, 20, 21, 19), "2026-12-08-152119.backup")]
plistlib.dump({"Snapshots": [{"com.apple.backupd.SnapshotCompletionDate": d, "com.apple.backupd.SnapshotName": n} for d, n in done]}, open(sys.argv[1], "wb"))
EOF2
cat > "$work/bin/curl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$work/curl-args"
exec /usr/bin/curl "\$@"
EOF
chmod +x "$work/bin/curl"

start() {
    PATH="$work/bin:$PATH" python3 "$here/fleet-watch.py" --listen 127.0.0.1 --port 4789 --key-folder "$work/keys" --state-folder "$work/state" \
        --push-host http://127.0.0.1:4788 --mac-port 4787 --every 1 --misses 5 --tailscale "$work/tailscale" \
        --drive-samples "$work/samples.csv" --drive-for macone --vcgencmd "$work/vcgencmd" --share-config "$work/smb.conf" \
        --backups "$work/backups" --services smbd,nowhere,broken,ticker.timer --journalctl "$work/journalctl" 2>>"$work/log" &
    watcher=$!
    for _ in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:4789/status && return; sleep 0.1; done
}
# The rounds are counted by the Macs' answers. settle: waits for the round under way to end (no answer for 0.4 s; a
# round takes milliseconds, and they come a second apart). up/down <ip>: starts the count afresh, then switches that
# Mac. asks <ip> <code> <n>: waits until the Mac has given that answer n times since, then for its round to end; it
# fails, loudly, if they don't come.
settle() { local n; while :; do n=$(wc -l < "$work/asked"); sleep 0.4; [ "$(wc -l < "$work/asked")" = "$n" ] && return; done; }
up() { settle; : > "$work/asked"; touch "$work/up-$1"; }
down() { settle; : > "$work/asked"; rm -f "$work/up-$1"; }
asks() {
    local seen=0
    for _ in $(seq $(( $3 * 40 + ${4:-100} ))); do
        seen=$(grep -c "^$1 $2\$" "$work/asked")
        [ "$seen" -ge "$3" ] && { settle; return 0; }
        sleep 0.05
    done
    echo "FAIL  waited for $3 answers $2 from $1, saw $seen"; failures=$((failures + 1)); return 1
}
sent() { grep -c "$1" "$work/sent" 2>/dev/null || true; }
status() { curl -s http://127.0.0.1:4789/status; }
# py <python>: true when the expression holds for the status, as s.
py() { status | python3 -c "import calendar, json, sys, time; s = json.load(sys.stdin); sys.exit(not ($1))"; }
token=$(printf 'ab%.0s' $(seq 32))
url="http://127.0.0.1:4789/push/register?token=$token&topic=com.example.app&team=ABCDE12345"
# sign <curl options…> <query>: a sign-up's answer code.
sign() { local query=${*: -1}; curl -s -o /dev/null -w %{http_code} -X POST "${@:1:$#-1}" "$url$query"; }
touch "$work/sent" "$work/refused" "$work/asked" "$work/up-127.0.0.2" "$work/up-127.0.0.3" "$work/up-127.0.0.4" "$work/up-127.0.0.5"
sleep 0.5

mv "$work/keys" "$work/keys-away"; mkdir "$work/keys"
start
check "no key: no push in status, register refused" \
    '! status | grep -q push && [ "$(sign -H "X-Fleet: 1" "&watch=One@macone")" = 404 ]'
kill $watcher; wait $watcher 2>/dev/null; rmdir "$work/keys"; mv "$work/keys-away" "$work/keys"

start
# has <part> <json> [key...]: the status's part holds every value in the JSON and none of the keys after it.
has() { status | python3 -c '
import json, sys
part = json.load(sys.stdin)[sys.argv[1]]; want = json.loads(sys.argv[2])
print("yes" if all(part.get(k) == v for k, v in want.items()) and not any(k in part for k in sys.argv[3:]) else json.dumps(part, sort_keys=True))' "$@"; }
check "drive: no samples, named with no reading" '[ "$(has drive "{\"for\": \"macone\"}" at mounted free_gb temp_c)" = yes ]'
printf '%s\n' "time,mounted,used_gb,free_gb,write_mb,read_mb,write_mbs,read_mbs,smart,temp_c,media_errors,error_log,pct_used,unsafe_shutdowns,undervolt_now,usb_errors,smb_clients" \
    "2026-12-07 14:00:00,yes,180,290,51200,1,60,0,PASSED,90,0,2426,26,75,no,0,1" \
    "2026-12-08 14:40:45,yes,185,285,2048,1,6.8,0,PASSED,71,0,2426,26,75,no,0,1" "2026-12-08 14:42:46,yes,186,284,1024,1,40.5,0,PASSED,70,0,2426,26,75,no,0,1" > "$work/samples.csv"
local_utc() { python3 -c 'import sys, time; print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.mktime(time.strptime(sys.argv[1], "%Y-%m-%d %H:%M:%S")))))' "$1"; }
want=$(local_utc "2026-12-08 14:42:46")
check "drive: the last sample, with its time" \
    '[ "$(has drive "{\"at\": \"$want\", \"for\": \"macone\", \"free_gb\": 284.0, \"used_gb\": 186.0, \"health\": \"PASSED\", \"media_errors\": 0, \"mounted\": true, \"temp_c\": 70, \"total_gb\": 470.0}")" = yes ]'
check "drive: wear, connection, the last day, the cap" \
    '[ "$(has drive "{\"wear_pct\": 26, \"mac_connected\": true, \"write_mbs\": 40.5, \"hottest_c_day\": 71, \"written_gb_day\": 3.0, \"cap_gb\": 472.4, \"usb_errors\": 0}")" = yes ]'
check "backups: count, first and last" \
    '[ "$(has drive "{\"backups\": {\"count\": 2, \"first\": \"2026-12-08T19:38:31Z\", \"last\": \"2026-12-08T20:21:19Z\"}}")" = yes ]'
echo "2026-12-08 14:44:46,no,,,0,0,,,,,,,,,no,0,0" >> "$work/samples.csv"
check "drive: unmounted, blanks left out" \
    '[ "$(has drive "{\"at\": \"${want%42:46Z}44:46Z\", \"mounted\": false, \"mac_connected\": false, \"mac_disconnected\": \"${want%42:46Z}44:46Z\"}" free_gb used_gb health temp_c wear_pct write_mbs)" = yes ]'
echo "2026-12-08 14:46:46,yes,nan,nan,0,0,inf,0,PASSED,70,0,2426,26,75,no,0,1" >> "$work/samples.csv"
check "drive: odd numbers left out, the answer still JSON" \
    'status | python3 -c "import json, sys; json.loads(sys.stdin.read(), parse_constant=lambda c: sys.exit(1))" && [ "$(has drive "{\"at\": \"${want%42:46Z}46:46Z\"}" free_gb used_gb total_gb write_mbs)" = yes ]'
echo "2026-12-08 14:48:46,yes,185,abc,0,0,1.5,0,PASSED,70,0,2426,26,75,no,0,1" >> "$work/samples.csv"
check "drive: a word for a number, the answer still there" '[ "$(has drive "{\"at\": \"${want%42:46Z}48:46Z\", \"write_mbs\": 1.5}" free_gb used_gb)" = yes ]'
pi() { status | python3 -c 'import json,sys; p=json.load(sys.stdin)["pi"]; print(" ".join(f"{k}={p[k]}" for k in sorted(p) if k.endswith(("_now", "_start"))), all(k in p for k in ("cores", "load", "memory_used_pct", "sd_free_gb", "sd_total_gb", "uptime_s")))'; }
printf '#!/bin/bash\necho throttled=0x40001\n' > "$work/vcgencmd"; chmod +x "$work/vcgencmd"
sleep 2.5       # rounds with power too low, not slowed down
check "pi: under-voltage now, throttled since start-up" \
    '[ "$(pi)" = "freq_capped_now=False freq_capped_since_start=False soft_temp_limit_now=False soft_temp_limit_since_start=False throttled_now=False throttled_since_start=True under_voltage_now=True under_voltage_since_start=False True" ]'
printf '#!/bin/bash\necho throttled=0x8000a\n' > "$work/vcgencmd"
sleep 2.5       # rounds slowed down, power good
check "pi: clock capped and soft limit now" \
    '[ "$(pi)" = "freq_capped_now=True freq_capped_since_start=False soft_temp_limit_now=True soft_temp_limit_since_start=True throttled_now=False throttled_since_start=False under_voltage_now=False under_voltage_since_start=False True" ]'
check "pi: a day's slowdown, low power and peak" \
    'py "2 <= s[\"pi\"][\"under_voltage_s_day\"] < s[\"pi\"][\"watched_s\"] and 2 <= s[\"pi\"][\"slowed_s_day\"] < s[\"pi\"][\"watched_s\"] and (\"temp_c\" not in s[\"pi\"] or s[\"pi\"][\"temp_max_c_day\"] >= s[\"pi\"][\"temp_c\"] - 5) and 0 <= time.time() - calendar.timegm(time.strptime(s[\"pi\"][\"watched_from\"], \"%Y-%m-%dT%H:%M:%SZ\")) <= s[\"pi\"][\"watched_s\"] + 5"'
check "pi: power dips in the log, the last one, where it starts" \
    '[ "$(has pi "{\"under_voltage_events\": 2, \"under_voltage_last\": \"2025-12-08T13:25:00Z\", \"under_voltage_counted_from\": \"2025-12-07T04:00:00Z\"}")" = yes ]'
rm "$work/vcgencmd"
check "pi: no firmware tool, power left out" '[ "$(pi)" = " True" ]'
check "pi: what it is and runs" \
    'py "all(s[\"pi\"].get(k) for k in (\"os\", \"kernel\", \"arch\", \"hostname\", \"memory_total_gb\")) and len(s[\"pi\"][\"loads\"]) == 3 and s[\"pi\"][\"tailscale_ip\"] == \"127.0.0.1\" and s[\"pi\"][\"tailscale_running\"] is True"'
check "pi: services, a missing unit left out, a failed one since it failed" \
    'py "s[\"pi\"][\"services\"][:2] == [{\"unit\": \"smbd\", \"active\": True, \"state\": \"running\", \"since\": \"2025-12-06T05:46:40Z\"}, {\"unit\": \"broken\", \"active\": False, \"state\": \"failed\", \"since\": \"2025-12-07T09:33:20Z\"}] and s[\"pi\"][\"services\"][2][\"unit\"] == \"ticker.timer\" and s[\"pi\"][\"services\"][2][\"since\"] == \"2025-12-06T05:46:40Z\""'
check "pi: a timer's last run, given as a date" \
    'py "abs(calendar.timegm(time.strptime(s[\"pi\"][\"services\"][2][\"last\"], \"%Y-%m-%dT%H:%M:%SZ\")) - (time.time() - 3600)) < 60"'
sleep 1.5
check "pi: CPU busy share after a round" 'py "0 <= s[\"pi\"].get(\"cpu_pct\", -1) <= 100"'

check "a bad registration is refused" \
    '[ "$(sign -H "X-Fleet: 1" "&token=XYZ&watch=One@macone")" = 400 ] && [ "$(sign -H "X-Fleet: 1" "&watch=One@mac%20one")" = 400 ] && [ ! -e "$work/state/push.json" ]'
check "a sign-up without X-Fleet is refused" '[ "$(sign "&watch=One@macone")" = 404 ] && [ ! -e "$work/state/push.json" ]'
check "a sign-up with an Origin is refused" '[ "$(sign -H "X-Fleet: 1" -H "Origin: https://example.com" "&watch=One@macone")" = 404 ] && [ ! -e "$work/state/push.json" ]'
check "a sign-up with X-Fleet is taken, a Mac named twice kept once" \
    '[ "$(sign -H "X-Fleet: 1" "&watch=Mac%20One@macone&watch=Two@mactwo&watch=Two@mactwo")" = 200 ]'
check "status shows the device and the Macs watched" \
    '[ "$(has push "{\"watching\": [\"Mac One@macone\", \"Two@mactwo\"], \"device\": \"$(printf %s "$token" | sha256sum | cut -c1-8)\", \"keyed\": false}")" = yes ]'
asks 127.0.0.2 200 3
check "the last round is recent" \
    'py "time.time() - calendar.timegm(time.strptime(s[\"push\"][\"last_round\"], \"%Y-%m-%dT%H:%M:%SZ\")) < 5 and not ({\"round_error\", \"failing_since\", \"failure\", \"not_on_tailnet\"} & set(s[\"push\"]))"'
check "an answering Mac: nothing sent" '[ "$(wc -l < "$work/sent")" -eq 0 ]'

down 127.0.0.2
asks 127.0.0.2 503 4
check "four missed rounds: nothing sent" '[ "$(sent "Mac One|Not answering")" -eq 0 ]'
asks 127.0.0.2 503 5
check "five missed rounds: one Not answering" '[ "$(sent "Mac One|Not answering")" -eq 1 ]'
check "Apple's stand-in accepts the signature, with the app's topic" '[ "$(sent "|valid|com.example.app")" -eq 1 ] && [ "$(sent invalid)" -eq 0 ]'
asks 127.0.0.2 503 9
check "still down: no repeat" '[ "$(sent "Mac One|Not answering")" -eq 1 ]'

# A restart, with a damaged byte in the list of Macs reported and Time Machine's record cut off part-way.
kill $watcher; wait $watcher 2>/dev/null
printf 'Mac\xff\xfeTwo@mactwo\n' >> "$work/state/alerted"
head -c 200 "$record" > "$work/cut" && mv "$work/cut" "$record"
start
: > "$work/asked"
asks 127.0.0.2 503 6
check "restarted while down, with a damaged line: no repeat" '[ "$(sent "Mac One|Not answering")" -eq 1 ] && kill -0 $watcher'
check "a cut-off backup record: the status still answers, without backups" 'py "\"pi\" in s and \"backups\" not in s[\"drive\"]"'
up 127.0.0.2
asks 127.0.0.2 200 1
check "back: one Answering again" '[ "$(sent "Mac One|Answering again")" -eq 1 ]'
check "the other Mac was never reported" '[ "$(sent "Two|")" -eq 0 ]'
check "the damaged line is gone from the list" '[ ! -s "$work/state/alerted" ]'

touch "$work/ts-down"; settle; rm "$work/up-127.0.0.2" "$work/up-127.0.0.3"; : > "$work/asked"; sleep 6
check "Pi off the tailnet: nothing asked, nothing sent" '[ ! -s "$work/asked" ] && [ "$(sent "Not answering")" -eq 1 ]'
rm "$work/ts-down"; touch "$work/up-127.0.0.3"

# One misses four rounds, then the Pi loses touch with Tailscale's servers for a while: once it is back, the misses
# start over, and only five new ones count.
asks 127.0.0.2 503 4
touch "$work/pi-offline"; settle; : > "$work/asked"; sleep 2.5; offline=$(wc -l < "$work/asked"); rm "$work/pi-offline"
asks 127.0.0.2 503 1
check "Pi out of touch with Tailscale: nothing asked, and the misses start over" '[ "$offline" -eq 0 ] && [ "$(sent "Mac One|Not answering")" -eq 1 ]'
asks 127.0.0.2 503 5
check "five new misses: Not answering" '[ "$(sent "Mac One|Not answering")" -eq 2 ]'
up 127.0.0.2
asks 127.0.0.2 200 1

# Apple does not answer at all when a Mac's fifth miss comes: the Pi's own network is in doubt, so the misses start over.
touch "$work/apple-gone"
down 127.0.0.2
asks 127.0.0.2 503 5
check "no answer from Apple: nothing sent, and the failure shown" \
    '[ "$(sent "Mac One|Not answering")" -eq 2 ] && py "s[\"push\"].get(\"failure\") == \"no answer from Apple\" and s[\"push\"].get(\"failing_since\")"'
rm "$work/apple-gone"
asks 127.0.0.2 503 6
check "no answer from Apple: the misses start over" '[ "$(sent "Mac One|Not answering")" -eq 2 ]'
asks 127.0.0.2 503 10
check "a notification that goes out clears the failure" \
    '[ "$(sent "Mac One|Not answering")" -eq 3 ] && py "not ({\"failing_since\", \"failure\"} & set(s[\"push\"]))"'
up 127.0.0.2
asks 127.0.0.2 200 1

# Apple fails Two's notification, then finds the token expired: neither drops it.
touch "$work/apple-500"
down 127.0.0.3
asks 127.0.0.3 503 5
check "Apple fails a notification: not dropped, and the failure shown" \
    '[ "$(sent "Two|Not answering")" -eq 0 ] && py "s[\"push\"].get(\"failure\") == \"Apple answered 500 InternalServerError\" and s[\"push\"].get(\"failing_since\")"'
rm "$work/apple-500"; touch "$work/apple-expired"
asks 127.0.0.3 503 6
check "an expired token: a new one, and the notification sent at once" \
    '[ "$(grep -c "Two|Not answering|valid|com.example.app|ExpiredProviderToken" "$work/refused")" -eq 1 ] && [ "$(sent "Two|Not answering|valid")" -eq 1 ]'
check "… which clears the failure" 'py "not ({\"failing_since\", \"failure\"} & set(s[\"push\"]))"'
up 127.0.0.3
asks 127.0.0.3 200 1

# With Fleet's key on the Pi, a sign-up must prove it holds it.
key=$(printf 'c0ffee%.0s' $(seq 11))
printf '%s\n' "$key" > "$work/keys/key"
# proof <query>: what the iPhone sends with that sign-up, worked out here apart from the watcher.
proof() { python3 -c 'import hashlib, hmac, sys; print(hmac.new(sys.argv[1].encode(), b"fleet-watch sign-up\n" + sys.argv[2].encode(), hashlib.sha256).hexdigest())' "$key" "${url#*\?}$1"; }
right=$(proof "&watch=Mac%20One@macone&watch=Two@mactwo")
wrong=$(printf %s "$right" | tr 0-9a-f 1-9a-f0)
check "with the key on the Pi: no proof, a wrong one or another sign-up's refused, the right one taken" \
    'py "s[\"push\"][\"keyed\"] is True" && [ "$(sign -H "X-Fleet: 1" "&watch=One@macone")" = 404 ] && [ "$(sign -H "X-Fleet: 1" -H "X-Fleet-Proof: $wrong" "&watch=Mac%20One@macone&watch=Two@mactwo")" = 404 ] && [ "$(sign -H "X-Fleet: 1" -H "X-Fleet-Proof: $right" "&watch=Far@127.0.0.4")" = 404 ] && [ "$(has push "{\"watching\": [\"Mac One@macone\", \"Two@mactwo\"]}")" = yes ] && [ "$(sign -H "X-Fleet: 1" -H "X-Fleet-Proof: $right" "&watch=Mac%20One@macone&watch=Two@mactwo")" = 200 ]'
rm "$work/keys/key"

sign -H "X-Fleet: 1" "&watch=Mac%20One@macone" >/dev/null
settle; : > "$work/asked"
asks 127.0.0.2 200 3
check "register again with one Mac: only it is asked" '! grep -q 127.0.0.3 "$work/asked"'

# A host that is not on the tailnet is never asked, and counts as not answering; a redirect is never followed.
touch "$work/redirect-127.0.0.2"
sign -H "X-Fleet: 1" "&watch=Mac%20One@macone&watch=Far@127.0.0.4" >/dev/null
settle; : > "$work/asked"
asks 127.0.0.2 302 5
check "a redirect is not followed" '! grep -q "^127.0.0.5" "$work/asked"'
check "a host off the tailnet: not asked, logged once, shown, and reported" \
    '! grep -q "^127.0.0.4" "$work/asked" && [ "$(grep -c "Far@127.0.0.4 is not on the tailnet" "$work/log")" -eq 1 ] && [ "$(has push "{\"not_on_tailnet\": [\"Far@127.0.0.4\"]}")" = yes ] && [ "$(sent "Far|Not answering")" -eq 1 ]'
rm "$work/redirect-127.0.0.2"
check "… and the redirecting Mac reported as not answering" '[ "$(sent "Mac One|Not answering")" -eq 4 ]'

sign -H "X-Fleet: 1" "" >/dev/null
sleep 2.5
check "no Macs left: the alerted list emptied" '[ ! -s "$work/state/alerted" ] && py "s[\"push\"][\"watching\"] == [] and \"not_on_tailnet\" not in s[\"push\"]"'

check "the token is never in curl's arguments" '[ -s "$work/curl-args" ] && ! grep -q bearer "$work/curl-args" && ! grep -q "eyJ" "$work/curl-args"'
check "the token goes to curl on a pipe, never in a file on the card" \
    'grep -q "@/dev/fd/" "$work/curl-args" && ! grep -q "$work/state" "$work/curl-args" && [ "$(ls "$work/state")" = "$(printf "alerted\npush.json")" ]'
check "no errors logged" '! grep -q "round failed\|could not be" "$work/log"'

# From here on, failures made on purpose.
sign -H "X-Fleet: 1" "&watch=Mac%20One@macone" >/dev/null
touch "$work/ts-garbage"; sleep 2.5
check "a failing round shows in the status" 'py "\"AttributeError\" in s[\"push\"].get(\"round_error\", \"\")"'
rm "$work/ts-garbage"; sleep 2.5
check "… and clears with the next round that works" 'py "\"round_error\" not in s[\"push\"]"'

if [ "$(id -u)" != 0 ]; then
    chmod a-w "$work/state"
    down 127.0.0.2
    asks 127.0.0.2 503 5
    check "a read-only state folder: the alert still goes out, and the round's failure shows" \
        '[ "$(sent "Mac One|Not answering")" -eq 5 ] && py "\"round_error\" in s[\"push\"]"'
    chmod u+w "$work/state"; sleep 2.5
    check "… then the list is written once it can be" 'grep -q "Mac One@macone" "$work/state/alerted" && py "\"round_error\" not in s[\"push\"]"'
else
    echo "skip  a read-only state folder: the alert still goes out (root writes to it anyway)"
fi

# A journal that never answers, from the start: the first round waits for it at most 10 seconds, and the dips are
# then counted from the kernel's own first line.
kill $watcher; wait $watcher 2>/dev/null
touch "$work/journal-hangs" "$work/up-127.0.0.2"
started=$(date +%s)
start
: > "$work/asked"
asks 127.0.0.2 '[0-9]*' 1 300
check "a journal that never answers holds a round up 10 s at most" '[ $(( $(date +%s) - started )) -le 14 ]'
check "… and the dips are counted from the kernel's first line" \
    '[ "$(has pi "{\"under_voltage_events\": 2, \"under_voltage_counted_from\": \"2025-12-07T23:26:40Z\"}")" = yes ]'

# A samples file of four months, about 2 MB: its last sample and last day are read from its end.
python3 - "$work/samples.csv" <<'EOF2'
import sys, time
rows = ["time,mounted,used_gb,free_gb,write_mb,read_mb,write_mbs,read_mbs,smart,temp_c,media_errors,error_log,pct_used,unsafe_shutdowns,undervolt_now,usb_errors,smb_clients"]
at = time.mktime(time.strptime("2026-09-01 00:00:00", "%Y-%m-%d %H:%M:%S"))
for i in range(30000):
    rows.append(time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(at + i * 300)) + ",yes,100,300,10,1,5.0,0,PASSED,40,0,2426,26,75,no,0,1")
rows.append(time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(at + 30000 * 300)) + ",yes,123,321,10,1,7.5,0,PASSED,44,0,2426,27,76,no,0,1")
open(sys.argv[1], "w").write("\n".join(rows) + "\n")
EOF2
last=$(tail -n 1 "$work/samples.csv" | cut -d, -f1)
check "drive: a long samples file, read from its end" \
    '[ "$(stat -c %s "$work/samples.csv")" -gt 2000000 ] && [ "$(has drive "{\"at\": \"$(local_utc "$last")\", \"used_gb\": 123.0, \"free_gb\": 321.0, \"temp_c\": 44, \"wear_pct\": 27, \"hottest_c_day\": 44, \"write_mbs\": 7.5}")" = yes ]'

[ $failures -eq 0 ] && echo "all passed" || { echo "$failures failed"; cat "$work/log"; exit 1; }
