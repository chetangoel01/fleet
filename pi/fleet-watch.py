#!/usr/bin/env python3
"""Fleet's watcher, run on the always-on Raspberry Pi.

Every minute it asks each Mac the iPhone named for its status. A Mac that misses five rounds in a row gets one
"Not answering" notification on the iPhone, and one "Answering again" when it is back. The iPhone gives the Pi its
notification token and the Macs to watch with POST /push/register, and GET /status shows what the Pi holds.
GET /status also carries the Pi's own health: its temperature, power (under-voltage and throttling, now and since
start-up), load, memory, SD card space and uptime. With --drive-for, it also carries the latest reading of the Time Machine drive plugged into the Pi, taken from
the samples tm-disk-monitor writes, for the iPhone to show on that Mac's page.

The Pi takes these requests on its Tailscale address only, so nothing outside the tailnet reaches it.
Needs Python 3, the cryptography package and curl built with HTTP/2 (Raspberry Pi OS has all three).
"""
import argparse, base64, glob, hashlib, json, os, re, subprocess, sys, tempfile, threading, time
import urllib.parse, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

p = argparse.ArgumentParser()
p.add_argument("--listen", default="")                       # address to take requests on; default: this Pi's Tailscale address
p.add_argument("--port", type=int, default=4791)
p.add_argument("--key-folder", default=os.path.expanduser("~/.config/fleet"))
p.add_argument("--state-folder", default=os.path.expanduser("~/.local/state/fleet-watch"))
p.add_argument("--push-host", default="https://api.sandbox.push.apple.com")  # the app is signed for development
p.add_argument("--mac-port", type=int, default=4791)
p.add_argument("--every", type=float, default=60)
p.add_argument("--misses", type=int, default=5)
p.add_argument("--tailscale", default="tailscale")
p.add_argument("--drive-for", default="")                    # the Mac whose Time Machine drive is plugged into the Pi
p.add_argument("--drive-samples", default="/var/log/tm-disk/samples.csv")
p.add_argument("--vcgencmd", default="vcgencmd")              # the firmware's tool, for under-voltage and throttling
args = p.parse_args()
os.makedirs(args.state_folder, exist_ok=True)
REGISTRATION = os.path.join(args.state_folder, "push.json")
ALERTED = os.path.join(args.state_folder, "alerted")
lock = threading.Lock()


def log(*parts):
    print(*parts, file=sys.stderr, flush=True)


def push_key():
    names = sorted(glob.glob(os.path.join(args.key_folder, "AuthKey_*.p8")))
    if not names:
        return None
    try:
        with open(names[0], "rb") as f:
            return os.path.basename(names[0])[8:-3], f.read()
    except OSError:
        return None


def mark(token):
    return hashlib.sha256(token.encode()).hexdigest()[:8]


def registration():
    try:
        with open(REGISTRATION) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def save(path, text):
    fd, temporary = tempfile.mkstemp(dir=args.state_folder)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.replace(temporary, path)


def tailscale():
    """Tailscale's own status, or None when it cannot be read."""
    try:
        out = subprocess.run([args.tailscale, "status", "--json"], capture_output=True, timeout=10).stdout
        return json.loads(out)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


def address(host, status):
    """The Pi runs without Tailscale's DNS, so a Mac's short name is looked up in Tailscale's own peer list."""
    for peer in (status or {}).get("Peer", {}).values():
        names = {peer.get("HostName", "").lower(), peer.get("DNSName", "").rstrip(".").lower()}
        names |= {n.split(".")[0] for n in names if n}
        if host.lower() in names and peer.get("TailscaleIPs"):
            return peer["TailscaleIPs"][0]
    return host


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


signed = {"with": None, "made": 0, "text": None}


def jwt(key, team):
    if signed["with"] != key[0] + team or time.time() - signed["made"] > 40 * 60:
        private = serialization.load_pem_private_key(key[1], password=None)
        head = b64(json.dumps({"alg": "ES256", "kid": key[0]}).encode())
        claims = b64(json.dumps({"iss": team, "iat": int(time.time())}).encode())
        r, s = decode_dss_signature(private.sign(f"{head}.{claims}".encode(), ec.ECDSA(hashes.SHA256())))
        signed.update({"with": key[0] + team, "made": time.time(),
                       "text": f"{head}.{claims}.{b64(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))}"})
    return signed["text"]


def notify(registered, key, title, body):
    """'taken', 'refused' (Apple will never take it, so don't retry) or 'failed' (try again next round)."""
    try:
        token = jwt(key, registered["team"])
    except (ValueError, TypeError) as error:
        log("fleet-watch: the push key is unreadable:", error)
        return "refused"
    payload = json.dumps({"aps": {"alert": {"title": title, "body": body}, "sound": "default"}})
    # The signed token goes to curl in a header file, never on its command line where any process could read it.
    with tempfile.NamedTemporaryFile("w", dir=args.state_folder, delete=True) as headers:
        headers.write(f"authorization: bearer {token}\napns-topic: {registered['topic']}\napns-push-type: alert\n"
                      f"apns-expiration: {int(time.time()) + 24 * 60 * 60}\ncontent-type: application/json\n")
        headers.flush()
        try:
            done = subprocess.run(["curl", "-s", "--http2", "-m", "10", "-o", "-", "-w", "\n%{http_code}", "-H", "@" + headers.name,
                                   "--data-binary", "@-", f"{args.push_host}/3/device/{registered['token']}"],
                                  input=payload.encode(), capture_output=True, timeout=15)
        except subprocess.TimeoutExpired:
            return "failed"
    reply, _, code = done.stdout.decode(errors="replace").rpartition("\n")
    if code == "200":
        return "taken"
    log(f"fleet-watch: Apple answered {code or 'nothing'} to a notification: {reply[:200]}")
    if code == "403":
        signed["with"] = None
    return "refused" if code in ("400", "403", "410") else "failed"


missed = {}
try:
    alerted = set(open(ALERTED).read().split())
except OSError:
    alerted = set()


def answers(url):
    try:
        with urllib.request.urlopen(url, timeout=8) as reply:
            reply.read()
            return reply.status == 200
    except Exception:
        return False


def round_():
    global alerted
    key, registered = push_key(), registration()
    if not key or not registered or not registered["watch"]:
        return
    status = tailscale()
    if not status or status.get("BackendState") != "Running":
        return  # the Pi itself is off the tailnet; every Mac would look down
    for gone in set(missed) - set(registered["watch"]):
        del missed[gone]
    before = set(alerted)
    alerted &= set(registered["watch"])
    for entry in registered["watch"]:
        name, _, host = entry.partition("@")
        if answers(f"http://{address(host, status)}:{args.mac_port}/status"):
            missed[entry] = 0
            if entry in alerted and notify(registered, key, name, "Answering again") != "failed":
                alerted.discard(entry)
        else:
            missed[entry] = missed.get(entry, 0) + 1
            if missed[entry] >= args.misses and entry not in alerted and notify(registered, key, name, "Not answering") != "failed":
                alerted.add(entry)
    if alerted != before:
        save(ALERTED, "\n".join(sorted(alerted)))


ONE = {"token": r"[0-9a-f]{64,200}", "topic": r"[A-Za-z0-9.-]{1,155}", "team": r"[A-Z0-9]{10}"}
WATCH = re.compile(r"[^@\x00-\x1f\x7f]{1,64}@[A-Za-z0-9][A-Za-z0-9.-]{0,252}")


def drive():
    """The Time Machine drive's latest sample: when it was taken, whether the drive is mounted, its space, SMART
    health, temperature and media errors. Readings the sample left blank are left out."""
    result = {"for": args.drive_for}
    try:
        with open(args.drive_samples) as f:
            rows = f.read().splitlines()
        row = dict(zip(rows[0].split(","), rows[-1].split(","))) if len(rows) > 1 else {}
        result["at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.mktime(time.strptime(row["time"], "%Y-%m-%d %H:%M:%S"))))
    except (OSError, KeyError, ValueError):
        return result
    result["mounted"] = row.get("mounted") == "yes"
    if row.get("used_gb") and row.get("free_gb"):
        result["free_gb"] = float(row["free_gb"])
        result["total_gb"] = float(row["used_gb"]) + float(row["free_gb"])
    if row.get("smart"):
        result["health"] = row["smart"]
    for key in ("temp_c", "media_errors"):
        if row.get(key, "").isdigit():
            result[key] = int(row[key])
    return result


def pi():
    """This Pi's health. A reading that cannot be taken is left out."""
    result = {"cores": os.cpu_count(), "load": round(os.getloadavg()[0], 2)}
    try:
        result["model"] = open("/proc/device-tree/model").read().strip("\0 \n")
    except OSError:
        pass
    try:
        result["temp_c"] = round(int(open("/sys/class/thermal/thermal_zone0/temp").read()) / 1000, 1)
    except (OSError, ValueError):
        pass
    try:
        out = subprocess.run([args.vcgencmd, "get_throttled"], capture_output=True, text=True, timeout=5).stdout
        bits = int(out.strip().split("=")[1], 16)
        # The firmware's bits: 0 under-voltage now, 2 throttled now, 16 under-voltage and 18 throttled since start-up.
        result.update(under_voltage_now=bool(bits & 1), throttled_now=bool(bits & 4),
                      under_voltage_since_start=bool(bits & 1 << 16), throttled_since_start=bool(bits & 1 << 18))
    except (OSError, IndexError, ValueError, subprocess.SubprocessError):
        pass
    try:
        info = dict(line.split(":", 1) for line in open("/proc/meminfo"))
        total, available = (int(info[k].split()[0]) for k in ("MemTotal", "MemAvailable"))
        result["memory_used_pct"] = round(100 * (total - available) / total, 1)
    except (OSError, KeyError, ValueError):
        pass
    disk = os.statvfs("/")
    result["sd_free_gb"] = round(disk.f_bavail * disk.f_frsize / 1e9, 1)
    result["sd_total_gb"] = round(disk.f_blocks * disk.f_frsize / 1e9, 1)
    try:
        result["uptime_s"] = int(float(open("/proc/uptime").read().split()[0]))
    except (OSError, ValueError):
        pass
    return result


class Handler(BaseHTTPRequestHandler):
    def reply(self, code, body=b""):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path != "/status":
            return self.reply(404)
        result = {"watcher": "fleet-watch", "pi": pi()}
        if push_key():
            registered = registration() or {}
            result["push"] = {"watching": registered.get("watch", [])}
            if registered.get("token"):
                result["push"]["device"] = mark(registered["token"])
        if args.drive_for:
            result["drive"] = drive()
        self.reply(200, json.dumps(result).encode())

    def do_POST(self):
        parts = urllib.parse.urlsplit(self.path)
        if parts.path != "/push/register" or not push_key():
            return self.reply(404)
        query = urllib.parse.parse_qs(parts.query)
        values = {n: query.get(n, []) for n in ONE}
        watch = query.get("watch", [])
        if any(len(v) != 1 or not re.fullmatch(ONE[n], v[0]) for n, v in values.items()) \
                or len(watch) > 16 or not all(WATCH.fullmatch(w) for w in watch):
            return self.reply(400)
        with lock:
            save(REGISTRATION, json.dumps({**{n: v[0] for n, v in values.items()}, "watch": sorted(watch)}))
        self.reply(200)

    def log_message(self, *_):
        pass


def watching():
    while True:
        started = time.monotonic()
        try:
            with lock:
                round_()
        except Exception as error:  # one bad round must not end the watcher
            log("fleet-watch: a round failed:", repr(error))
        time.sleep(max(1, args.every - (time.monotonic() - started)))


listen = args.listen
while not listen:
    ips = (tailscale() or {}).get("Self", {}).get("TailscaleIPs") or []
    listen = next((ip for ip in ips if "." in ip), "")
    if not listen:
        time.sleep(5)  # Tailscale is still starting
threading.Thread(target=watching, daemon=True).start()
ThreadingHTTPServer((listen, args.port), Handler).serve_forever()
