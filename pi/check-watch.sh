#!/bin/bash
# Checks fleet-watch.py against stand-ins for the Macs, Apple's push service and Tailscale. Run it where the watcher
# runs (the Pi): it needs python3 with cryptography and curl. Nothing real is contacted and no real key is used.
#
# What can go wrong, and the case that shows it doesn't:
#  - a Mac that answers gets a notification anyway                      -> "an answering Mac: nothing sent"
#  - a short outage is reported                                          -> "four missed rounds: nothing sent"
#  - a real outage is missed, or reported twice                          -> "five missed rounds: one Not answering", "still down: no repeat"
#  - the return is missed                                                -> "back: one Answering again"
#  - a restart during an outage repeats or forgets the alert             -> "restarted while down: no repeat, then Answering again"
#  - the Pi's own Tailscale going down looks like every Mac going down   -> "Pi off the tailnet: nothing asked, nothing sent"
#  - the token Apple gets is not a valid ES256 signature                 -> "Apple's stand-in accepts the signature"
#  - the signed token shows up on a command line                         -> "the token is never in curl's arguments"
#  - short names don't resolve, since the Pi runs without Tailscale DNS  -> every case: Macs are named by short name only
#  - bad registrations are stored                                        -> "a bad registration is refused"
#  - Macs dropped from the registration are still asked                  -> "register again with one Mac: the other is not asked"
#  - no push key: the Pi claims it can send                              -> "no key: no push in status, register refused"
#  - no backup drive samples yet: the status makes up a reading          -> "drive: no samples, named with no reading"
#  - a reading loses its time, so an old one looks current               -> "drive: the last sample, with its time"
#  - an unmounted drive or a blank SMART read breaks the status          -> "drive: unmounted, blanks left out"
#  - the firmware's power bits are read wrong                            -> "pi: under-voltage now, throttled since start-up"
#  - no firmware tool makes up a power reading or breaks the status      -> "pi: no firmware tool, power left out"
#  - the firmware's other two flags are read wrong                       -> "pi: clock capped and soft limit now"
#  - what the Pi is, its load, memory and Tailscale address go missing   -> "pi: what it is and runs"
#  - a stopped service looks running, or a missing unit shows up         -> "pi: services, a missing unit left out"
#  - a service's start or a timer's last run is misread                  -> same case: smbd since; "pi: a timer's last run, given as a date"
#  - power dips in the kernel's log are miscounted or misdated           -> "pi: power dips in the log, the last one, where it starts"
#  - an unconnected Mac's last connection is lost                        -> "drive: unmounted, blanks left out" (the last connected sample)
#  - slowdowns and low power are not timed, or the day's peak is lost    -> "pi: a day's slowdown, low power and peak"
#  - the CPU's busy share is never taken                                 -> "pi: CPU busy share after a round"
#  - wear, the Mac's connection, the last day or the share's cap wrong   -> "drive: wear, connection, the last day, the cap"
#  - a day-old sample counts in the last day                             -> same case: the older, hotter sample is left out
#  - Time Machine's record of finished backups is misread                -> "backups: count, first and last"
set -u
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$work"' EXIT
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

# Stand-ins: Macs on 127.0.0.2 and 127.0.0.3 answer while "$work/up-<ip>" exists; Apple logs each notification.
cat > "$work/stand.py" <<'EOF'
import base64, json, os, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature
work = sys.argv[1]
public = serialization.load_pem_public_key(open(work + "/public.pem", "rb").read())
class Mac(BaseHTTPRequestHandler):
    def do_GET(self):
        ip = self.server.server_address[0]
        open(work + "/asked", "a").write(ip + "\n")
        if os.path.exists(work + "/up-" + ip):
            self.send_response(200); self.end_headers(); self.wfile.write(b"{}")
        else:
            self.send_response(503); self.end_headers()
    def log_message(self, *a): pass
class Apple(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        head, claims, sig = self.headers["authorization"].split(" ")[1].split(".")
        pad = lambda s: base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
        raw = pad(sig)
        try:
            public.verify(encode_dss_signature(int.from_bytes(raw[:32], "big"), int.from_bytes(raw[32:], "big")), f"{head}.{claims}".encode(), ec.ECDSA(hashes.SHA256()))
            valid = json.loads(pad(head))["kid"] == "TESTKEY123" and json.loads(pad(claims))["iss"] == "ABCDE12345"
        except Exception:
            valid = False
        alert = body["aps"]["alert"]
        open(work + "/sent", "a").write(f"{alert['title']}|{alert['body']}|{'valid' if valid else 'invalid'}|{self.headers['apns-topic']}\n")
        self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
for ip in ("127.0.0.2", "127.0.0.3"):
    threading.Thread(target=ThreadingHTTPServer((ip, 4787), Mac).serve_forever, daemon=True).start()
ThreadingHTTPServer(("127.0.0.1", 4788), Apple).serve_forever()
EOF
python3 "$work/stand.py" "$work" &

# Tailscale stand-in: running unless "$work/ts-down" exists; knows the two Macs by short name only.
cat > "$work/tailscale" <<EOF
#!/bin/bash
state=Running; [ -e "$work/ts-down" ] && state=Stopped
echo '{"BackendState":"'\$state'","Self":{"TailscaleIPs":["127.0.0.1"]},"Peer":{"a":{"HostName":"macone","DNSName":"macone.example.ts.net.","TailscaleIPs":["127.0.0.2"]},"b":{"HostName":"mactwo","DNSName":"mactwo.example.ts.net.","TailscaleIPs":["127.0.0.3"]}}}'
EOF
chmod +x "$work/tailscale"

# Records every curl the watcher runs, so the arguments can be searched for the token.
mkdir "$work/bin"
# systemd stand-in: smbd runs, broken has failed, any other unit is not there.
cat > "$work/bin/systemctl" <<'EOF2'
#!/bin/bash
case "$2" in
    smbd) printf 'LoadState=loaded\nActiveState=active\nSubState=running\nActiveEnterTimestamp=@1765000000\n' ;;
    # As systemd 252 answered on the Pi (2026-12-09): the last run, an hour ago, as a date in the local zone despite
    # --timestamp=unix, and its monotonic twin as a span, not a number.
    ticker.timer) printf 'LoadState=loaded\nActiveState=active\nSubState=waiting\nActiveEnterTimestamp=@1765000000\nLastTriggerUSec=%s\nLastTriggerUSecMonotonic=1month 4d 4h 34min 12.345678s\n' "$(date -d '-1 hour' '+%a %Y-%m-%d %H:%M:%S %Z')" ;;
    broken) printf 'LoadState=loaded\nActiveState=failed\nSubState=failed\nActiveEnterTimestamp=\n' ;;
    *) printf 'LoadState=not-found\nActiveState=inactive\nSubState=dead\n' ;;
esac
EOF2
chmod +x "$work/bin/systemctl"
# The journal of this start-up, kept in memory and short of its oldest lines, as on the Pi: the kernel's part (-k)
# starts at its first power dip, of two; the whole journal starts earlier, with another unit's line.
cat > "$work/journalctl" <<'EOF2'
#!/bin/bash
if [ "$1" = -k ]; then
    printf '%s\n' "1765150000.250000 pi kernel: hwmon hwmon1: Undervoltage detected!" \
        "1765150004.000000 pi kernel: hwmon hwmon1: Voltage normalised" "1765200300.500000 pi kernel: hwmon hwmon1: Undervoltage detected!" \
        "-- Boot 0123 --"
else
    printf '%s\n' "1765080000.000000 pi systemd-journald[200]: Runtime Journal is using 8.0M" "1765150000.250000 pi kernel: hwmon hwmon1: Undervoltage detected!"
fi
EOF2
chmod +x "$work/journalctl"
# Samba's settings with the share's cap, and Time Machine's record of two finished backups, readable without sudo.
printf '[TimeMachine]\n   path = /srv/timemachine/backups\n   fruit:time machine max size = 440G\n' > "$work/smb.conf"
mkdir -p "$work/backups/macone.sparsebundle"
python3 - "$work/backups/macone.sparsebundle/com.apple.TimeMachine.SnapshotHistory.plist" <<'EOF2'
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
rounds() { : > "$work/asked"; local want=$(( $1 * 2 )); for _ in $(seq 200); do [ "$(wc -l < "$work/asked")" -ge "$want" ] && return; sleep 0.05; done; }
sent() { grep -c "$1" "$work/sent" 2>/dev/null || true; }
token=$(printf 'ab%.0s' $(seq 32))
touch "$work/sent" "$work/asked" "$work/up-127.0.0.2" "$work/up-127.0.0.3"
sleep 0.5

mv "$work/keys" "$work/keys-away"; mkdir "$work/keys"
start
check "no key: no push in status, register refused" \
    '! curl -s http://127.0.0.1:4789/status | grep -q push && [ "$(curl -s -o /dev/null -w %{http_code} -X POST "http://127.0.0.1:4789/push/register?token=$token&topic=t.x&team=ABCDE12345")" = 404 ]'
kill $watcher; wait $watcher 2>/dev/null; rmdir "$work/keys"; mv "$work/keys-away" "$work/keys"

start
# has <part> <json> [key...]: the status's part holds every value in the JSON and none of the keys after it.
has() { curl -s http://127.0.0.1:4789/status | python3 -c '
import json, sys
part = json.load(sys.stdin)[sys.argv[1]]; want = json.loads(sys.argv[2])
print("yes" if all(part.get(k) == v for k, v in want.items()) and not any(k in part for k in sys.argv[3:]) else json.dumps(part, sort_keys=True))' "$@"; }
check "drive: no samples, named with no reading" '[ "$(has drive "{\"for\": \"macone\"}" at mounted free_gb temp_c)" = yes ]'
printf '%s\n' "time,mounted,used_gb,free_gb,write_mb,read_mb,write_mbs,read_mbs,smart,temp_c,media_errors,error_log,pct_used,unsafe_shutdowns,undervolt_now,usb_errors,smb_clients" \
    "2026-12-07 14:00:00,yes,180,290,51200,1,60,0,PASSED,90,0,2426,26,75,no,0,1" \
    "2026-12-08 14:40:45,yes,185,285,2048,1,6.8,0,PASSED,71,0,2426,26,75,no,0,1" "2026-12-08 14:42:46,yes,186,284,1024,1,40.5,0,PASSED,70,0,2426,26,75,no,0,1" > "$work/samples.csv"
want=$(python3 -c 'import time; print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.mktime(time.strptime("2026-12-08 14:42:46", "%Y-%m-%d %H:%M:%S")))))')
check "drive: the last sample, with its time" \
    '[ "$(has drive "{\"at\": \"$want\", \"for\": \"macone\", \"free_gb\": 284.0, \"used_gb\": 186.0, \"health\": \"PASSED\", \"media_errors\": 0, \"mounted\": true, \"temp_c\": 70, \"total_gb\": 470.0}")" = yes ]'
check "drive: wear, connection, the last day, the cap" \
    '[ "$(has drive "{\"wear_pct\": 26, \"mac_connected\": true, \"write_mbs\": 40.5, \"hottest_c_day\": 71, \"written_gb_day\": 3.0, \"cap_gb\": 440.0, \"usb_errors\": 0}")" = yes ]'
check "backups: count, first and last" \
    '[ "$(has drive "{\"backups\": {\"count\": 2, \"first\": \"2026-12-08T19:38:31Z\", \"last\": \"2026-12-08T20:21:19Z\"}}")" = yes ]'
echo "2026-12-08 14:44:46,no,,,0,0,,,,,,,,,no,0,0" >> "$work/samples.csv"
check "drive: unmounted, blanks left out" \
    '[ "$(has drive "{\"at\": \"${want%42:46Z}44:46Z\", \"mounted\": false, \"mac_connected\": false, \"mac_disconnected\": \"${want%42:46Z}44:46Z\"}" free_gb used_gb health temp_c wear_pct write_mbs)" = yes ]'
pi() { curl -s http://127.0.0.1:4789/status | python3 -c 'import json,sys; p=json.load(sys.stdin)["pi"]; print(" ".join(f"{k}={p[k]}" for k in sorted(p) if k.endswith(("_now", "_start"))), all(k in p for k in ("cores", "load", "memory_used_pct", "sd_free_gb", "sd_total_gb", "uptime_s")))'; }
printf '#!/bin/bash\necho throttled=0x40001\n' > "$work/vcgencmd"; chmod +x "$work/vcgencmd"
sleep 2.5       # rounds with power too low, not slowed down
check "pi: under-voltage now, throttled since start-up" \
    '[ "$(pi)" = "freq_capped_now=False freq_capped_since_start=False soft_temp_limit_now=False soft_temp_limit_since_start=False throttled_now=False throttled_since_start=True under_voltage_now=True under_voltage_since_start=False True" ]'
printf '#!/bin/bash\necho throttled=0x8000a\n' > "$work/vcgencmd"
sleep 2.5       # rounds slowed down, power good
check "pi: clock capped and soft limit now" \
    '[ "$(pi)" = "freq_capped_now=True freq_capped_since_start=False soft_temp_limit_now=True soft_temp_limit_since_start=True throttled_now=False throttled_since_start=False under_voltage_now=False under_voltage_since_start=False True" ]'
check "pi: a day's slowdown, low power and peak" \
    'curl -s http://127.0.0.1:4789/status | python3 -c "import calendar,json,sys,time; p=json.load(sys.stdin)[\"pi\"]; sys.exit(not (2 <= p[\"under_voltage_s_day\"] < p[\"watched_s\"] and 2 <= p[\"slowed_s_day\"] < p[\"watched_s\"] and (\"temp_c\" not in p or p[\"temp_max_c_day\"] >= p[\"temp_c\"] - 5) and 0 <= time.time() - calendar.timegm(time.strptime(p[\"watched_from\"], \"%Y-%m-%dT%H:%M:%SZ\")) <= p[\"watched_s\"] + 5))"'
check "pi: power dips in the log, the last one, where it starts" \
    '[ "$(has pi "{\"under_voltage_events\": 2, \"under_voltage_last\": \"2025-12-08T13:25:00Z\", \"under_voltage_counted_from\": \"2025-12-07T04:00:00Z\"}")" = yes ]'
rm "$work/vcgencmd"
check "pi: no firmware tool, power left out" '[ "$(pi)" = " True" ]'
check "pi: what it is and runs" \
    'curl -s http://127.0.0.1:4789/status | python3 -c "import json,sys; p=json.load(sys.stdin)[\"pi\"]; sys.exit(not (all(p.get(k) for k in (\"os\", \"kernel\", \"arch\", \"hostname\", \"memory_total_gb\")) and len(p[\"loads\"]) == 3 and p[\"tailscale_ip\"] == \"127.0.0.1\" and p[\"tailscale_running\"] is True))"'
check "pi: services, a missing unit left out" \
    'curl -s http://127.0.0.1:4789/status | python3 -c "
import json, sys
s = json.load(sys.stdin)[\"pi\"][\"services\"]
want = [{\"unit\": \"smbd\", \"active\": True, \"state\": \"running\", \"since\": \"2025-12-06T05:46:40Z\"}, {\"unit\": \"broken\", \"active\": False, \"state\": \"failed\"}]
sys.exit(not (s[:2] == want and s[2][\"unit\"] == \"ticker.timer\" and s[2][\"since\"] == \"2025-12-06T05:46:40Z\"))"'
check "pi: a timer's last run, given as a date" \
    'curl -s http://127.0.0.1:4789/status | python3 -c "
import calendar, json, sys, time
t = json.load(sys.stdin)[\"pi\"][\"services\"][2]
sys.exit(not abs(calendar.timegm(time.strptime(t[\"last\"], \"%Y-%m-%dT%H:%M:%SZ\")) - (time.time() - 3600)) < 60)"'
sleep 2.5
check "pi: CPU busy share after a round" 'curl -s http://127.0.0.1:4789/status | python3 -c "import json,sys; c=json.load(sys.stdin)[\"pi\"].get(\"cpu_pct\"); sys.exit(not (c is not None and 0 <= c <= 100))"'
check "a bad registration is refused" \
    '[ "$(curl -s -o /dev/null -w %{http_code} -X POST "http://127.0.0.1:4789/push/register?token=XYZ&topic=t.x&team=ABCDE12345&watch=One@macone")" = 400 ]'
curl -s -X POST "http://127.0.0.1:4789/push/register?token=$token&topic=com.example.app&team=ABCDE12345&watch=One@macone&watch=Two@mactwo" >/dev/null
check "status shows the device and the Macs watched" \
    'curl -s http://127.0.0.1:4789/status | grep -q "\"watching\": \[\"One@macone\", \"Two@mactwo\"\]" && curl -s http://127.0.0.1:4789/status | grep -q "\"device\": \"$(printf %s "$token" | sha256sum | cut -c1-8)\""'

rounds 3
check "an answering Mac: nothing sent" '[ "$(wc -l < "$work/sent")" -eq 0 ]'

rm "$work/up-127.0.0.2"
rounds 4
check "four missed rounds: nothing sent" '[ "$(sent "One|Not answering")" -eq 0 ]'
rounds 2
check "five missed rounds: one Not answering" '[ "$(sent "One|Not answering")" -eq 1 ]'
check "Apple's stand-in accepts the signature, with the app's topic" '[ "$(sent "|valid|com.example.app")" -eq 1 ] && [ "$(sent invalid)" -eq 0 ]'
rounds 4
check "still down: no repeat" '[ "$(sent "One|Not answering")" -eq 1 ]'

kill $watcher; wait $watcher 2>/dev/null
start
rounds 6
check "restarted while down: no repeat" '[ "$(sent "One|Not answering")" -eq 1 ]'
touch "$work/up-127.0.0.2"
rounds 2
check "back: one Answering again" '[ "$(sent "One|Answering again")" -eq 1 ]'
check "the other Mac was never reported" '[ "$(sent "Two|")" -eq 0 ]'

touch "$work/ts-down"; rm "$work/up-127.0.0.2" "$work/up-127.0.0.3"
: > "$work/asked"; sleep 8
check "Pi off the tailnet: nothing asked, nothing sent" '[ ! -s "$work/asked" ] && [ "$(sent "Not answering")" -eq 1 ]'
rm "$work/ts-down"; touch "$work/up-127.0.0.2" "$work/up-127.0.0.3"

curl -s -X POST "http://127.0.0.1:4789/push/register?token=$token&topic=com.example.app&team=ABCDE12345&watch=One@macone" >/dev/null
rounds 1; rounds 3
check "register again with one Mac: the other is not asked" '! grep -q 127.0.0.3 "$work/asked"'

check "the token is never in curl's arguments" '[ -s "$work/curl-args" ] && ! grep -q bearer "$work/curl-args" && ! grep -q "eyJ" "$work/curl-args"'
check "no errors logged" '! grep -q "round failed" "$work/log"'

[ $failures -eq 0 ] && echo "all passed" || { echo "$failures failed"; cat "$work/log"; exit 1; }
