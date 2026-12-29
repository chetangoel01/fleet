#!/usr/bin/env python3
"""Fleet's watcher, run on the always-on Raspberry Pi.

Every minute it asks each Mac the iPhone named for its status. A Mac that misses five rounds in a row gets one
"Not answering" notification on the iPhone, and one "Answering again" when it is back. Rounds while the Pi itself is
off the tailnet, or out of touch with Tailscale's servers, ask nothing and forget what was missed before, and so does
a notification that gets no answer at all: the misses start over once the Pi is back, so its own outage sends nothing.
Only Macs on the tailnet are asked, by the address Tailscale gives them (one that is not counts as not answering), and
a redirect is never followed.
The iPhone gives the Pi its notification token and the Macs to watch with POST /push/register, which must carry
X-Fleet and no Origin, as the helper's commands must, so no web page can send one; with Fleet's key in the key folder
(`key`, as on the Macs) it must also carry X-Fleet-Proof, the hex HMAC-SHA256 under that key of "fleet-watch sign-up",
a newline and the query as sent.
GET /status shows what the Pi holds, when the last round ended and whether it failed, and since when notifications
have not gone out, so a watcher that has stopped alerting says so.
GET /status also carries the Pi itself: its model, operating system and kernel, temperature, power (under-voltage
and throttling, now and since start-up), CPU, load, clock, memory, SD card space, uptime, its Tailscale address and
wired link, and whether the services it is there for are running and since when. From its own rounds it adds the
last day's hottest temperature and how long the firmware slowed the Pi down or saw its power too low, and from the
kernel's log how many times power dipped since start-up and when it last did. With --drive-for, it also carries the latest
reading of the Time Machine drive plugged into the Pi, taken from the samples tm-disk-monitor writes, for the iPhone
to show on the Pi's page and that Mac's; with --backups, the backups Time Machine finished on the share as well.

The Pi takes these requests on its Tailscale address only, so nothing outside the tailnet reaches it.
Needs Python 3, the cryptography package and curl built with HTTP/2 (Raspberry Pi OS has all three).
"""
import argparse, base64, calendar, collections, datetime, glob, hashlib, hmac, ipaddress, json, math, os, platform, plistlib, re, select, socket, subprocess, sys, tempfile, threading, time
import urllib.error, urllib.parse, urllib.request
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
p.add_argument("--share-config", default="/etc/samba/smb.conf")     # for the size Time Machine may fill on the share
p.add_argument("--backups", default="")                      # the share's folder of sparse bundles, for the backups finished there
p.add_argument("--backups-user", default="timemachine")      # who owns them: their record is read as that user
p.add_argument("--vcgencmd", default="vcgencmd")              # the firmware's tool, for under-voltage and throttling
p.add_argument("--journalctl", default="journalctl")          # the kernel's log, for each time power dipped
p.add_argument("--services", default="smbd,avahi-daemon,tailscaled,fleet-watch,tm-disk-monitor.timer,pi-power-watch.timer")   # systemd units whose state /status gives
args = p.parse_args()
os.makedirs(args.state_folder, exist_ok=True)
REGISTRATION = os.path.join(args.state_folder, "push.json")
ALERTED = os.path.join(args.state_folder, "alerted")
lock = threading.Lock()     # one sign-up at a time
# How the rounds and the notifications are going, for /status: a watcher that has stopped alerting must say so.
rounds = {"last": None, "error": None}
# Since when notifications have not gone out, from the first that did not after the last that did, and why the latest
# did not. It stays until one goes out, or a sign-up brings a new token: an alert that never arrived is worth knowing
# about after its Mac is back.
pushes = {"failing_since": None, "error": None}


def log(*parts):
    print(*parts, file=sys.stderr, flush=True)


def iso(at):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(at))


def fleet_key():
    """Fleet's key, as the Macs hold it, when it has been put in the key folder; a sign-up must then prove it has it."""
    try:
        with open(os.path.join(args.key_folder, "key")) as f:
            key = f.read().strip()
    except (OSError, ValueError):
        return None
    return key if len(key) >= 32 else None


def proof(key, query):
    """What a sign-up carries to show it was made with the key, good for that sign-up alone, without the key itself
    crossing the network: the hex HMAC-SHA256, under the key, of "fleet-watch sign-up", a newline and the query as
    sent. A host that is not the Pi, but was asked as if it were, can then only pass on the sign-up it was given."""
    return hmac.new(key.encode(), b"fleet-watch sign-up\n" + query.encode(), hashlib.sha256).hexdigest()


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
            found = json.load(f)
    except (OSError, ValueError):
        return None
    return found if isinstance(found, dict) else None


def save(path, text):
    fd, temporary = tempfile.mkstemp(dir=args.state_folder)
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.replace(temporary, path)
    except BaseException:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def tailscale():
    """Tailscale's own status, or None when it cannot be read."""
    try:
        out = subprocess.run([args.tailscale, "status", "--json"], capture_output=True, timeout=10).stdout
        return json.loads(out)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


TAILNET = (ipaddress.ip_network("100.64.0.0/10"), ipaddress.ip_network("fd7a:115c:a1e0::/48"))


def address(host, status):
    """A Mac's address on the tailnet, or None for a host that is not on it, which the Pi does not ask. The Pi runs
    without Tailscale's DNS, so a name is looked up in Tailscale's own peer list; an address must be a tailnet one."""
    for peer in (status or {}).get("Peer", {}).values():
        names = {peer.get("HostName", "").lower(), peer.get("DNSName", "").rstrip(".").lower()}
        names |= {n.split(".")[0] for n in names if n}
        ips = peer.get("TailscaleIPs") or []
        if (host.lower() in names or host in ips) and ips:
            return next((ip for ip in ips if "." in ip), f"[{ips[0]}]")
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        return None
    return (host if ip.version == 4 else f"[{host}]") if any(ip in net for net in TAILNET) else None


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


def failing(why):
    if not pushes["failing_since"]:
        pushes["failing_since"] = iso(time.time())
    pushes["error"] = why[:200]


def notify(registered, key, title, body, renewed=False):
    """'taken'; 'refused' (Apple will never take it, so don't retry); 'failed' (try again next round); or 'offline'
    (no answer at all: the Pi's own network is in doubt, and so is every miss it counted)."""
    try:
        token = jwt(key, registered["team"])
    except (ValueError, TypeError) as error:
        log("fleet-watch: the push key is unreadable:", error)
        failing("the push key is unreadable")
        return "refused"
    payload = json.dumps({"aps": {"alert": {"title": title, "body": body}, "sound": "default"}})
    headers = (f"authorization: bearer {token}\napns-topic: {registered['topic']}\napns-push-type: alert\n"
               f"apns-expiration: {int(time.time()) + 24 * 60 * 60}\ncontent-type: application/json\n")
    # The signed token goes to curl through a pipe, never on its command line, where any process could read it, and
    # never into a file: the state folder is on the SD card, which can fill up or turn read-only, and a notification
    # must still go out then.
    reading, writing = os.pipe()
    try:
        os.write(writing, headers.encode())
        os.close(writing)
        writing = None
        done = subprocess.run(["curl", "-s", "--http2", "-m", "10", "-o", "-", "-w", "\n%{http_code}", "-H", f"@/dev/fd/{reading}",
                               "--data-binary", "@-", f"{args.push_host}/3/device/{registered['token']}"],
                              input=payload.encode(), capture_output=True, timeout=15, pass_fds=(reading,))
    except (OSError, subprocess.SubprocessError) as error:
        failing(f"curl could not be run: {error}")
        return "failed"
    finally:
        os.close(reading)
        if writing is not None:
            os.close(writing)
    reply, _, code = done.stdout.decode(errors="replace").rpartition("\n")
    if code == "200":
        pushes.update(failing_since=None, error=None)
        return "taken"
    if code in ("", "000"):
        log(f"fleet-watch: no answer from Apple to a notification (curl ended with {done.returncode})")
        failing("no answer from Apple")
        return "offline"
    try:
        reason = json.loads(reply).get("reason", "")
    except (ValueError, AttributeError):
        reason = ""
    log(f"fleet-watch: Apple answered {code} to a notification: {reply[:200]}")
    if code == "403":
        signed["with"] = None
        # A token can run out between two notifications; a new one is made and the notification sent again, once.
        if reason == "ExpiredProviderToken" and not renewed:
            return notify(registered, key, title, body, renewed=True)
    failing(f"Apple answered {code} {reason}".strip())
    return "refused" if code in ("400", "410") or (code == "403" and reason != "ExpiredProviderToken") else "failed"


def read_alerted():
    """The Macs already reported as not answering, a line each: a name may hold spaces, and a damaged byte must not
    stop the watcher from starting."""
    try:
        with open(ALERTED, "rb") as f:
            text = f.read().decode("utf-8", errors="replace")
    except OSError:
        return set()
    return {line for line in text.split("\n") if line}


missed = {}
alerted = read_alerted()
on_disk = set(alerted)      # what the file holds: one that could not be written is written again the next round
off_tailnet = set()         # registered Macs the Pi does not ask, since they are not on the tailnet


class Unredirected(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_):
        return None     # a redirect is an answer from the wrong place: not answering


# Straight to the Mac: no proxy and no redirect.
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), Unredirected)


def answers(url):
    try:
        with opener.open(url, timeout=8) as reply:
            reply.read(1 << 20)
            return reply.status == 200
    except urllib.error.HTTPError as refused:
        # A Linux machine's or Windows PC's helper from 0.4.12 gives its status over the tailnet only with Fleet's key,
        # which the watcher does not send: a 401 from it is an answer all the same.
        return refused.code == 401
    except Exception:
        return False


def round_():
    global alerted
    key, registered = push_key(), registration()
    if registered is None and os.path.exists(REGISTRATION):
        # What was missed and reported stays as it is, and the status says why nothing is asked.
        raise RuntimeError("the iPhone's sign-up cannot be read")
    watch = (registered or {}).get("watch") or []
    # Macs no longer signed up for are forgotten, also when none is left.
    for gone in set(missed) - set(watch):
        del missed[gone]
    off_tailnet.intersection_update(watch)
    alerted &= set(watch)
    try:
        if not key or not watch:
            return
        status = tailscale()
        if not status or status.get("BackendState") != "Running" or (status.get("Self") or {}).get("Online") is False:
            # The Pi itself is off the tailnet or out of touch with it: every Mac would look down, and what was missed
            # before proves nothing either, so the misses start over once the Pi is back.
            missed.clear()
            return
        for entry in watch:
            name, _, host = entry.partition("@")
            target = address(host, status)
            # A Mac that is not on the tailnet is not asked, and counts as not answering.
            if target is None:
                if entry not in off_tailnet:
                    log(f"fleet-watch: {entry} is not on the tailnet, so it is not asked")
                    off_tailnet.add(entry)
            else:
                off_tailnet.discard(entry)
            if target is not None and answers(f"http://{target}:{args.mac_port}/status"):
                missed[entry] = 0
                if entry not in alerted:
                    continue
                sent = notify(registered, key, name, "Answering again")
            else:
                missed[entry] = missed.get(entry, 0) + 1
                if missed[entry] < args.misses or entry in alerted:
                    continue
                sent = notify(registered, key, name, "Not answering")
            if sent == "offline":
                # No answer from Apple at all: the Pi's own network is in doubt, and with it every miss counted.
                missed.clear()
                break
            if sent != "failed":        # taken, or refused for good: either way it is not sent again
                if entry in alerted:
                    alerted.discard(entry)
                else:
                    alerted.add(entry)
    finally:
        if alerted != on_disk:
            save(ALERTED, "".join(entry + "\n" for entry in sorted(alerted)))
            on_disk.clear()
            on_disk.update(alerted)


ONE = {"token": r"[0-9a-f]{64,200}", "topic": r"[A-Za-z0-9.-]{1,155}", "team": r"[A-Z0-9]{10}"}
WATCH = re.compile(r"[^@\x00-\x1f\x7f]{1,64}@[A-Za-z0-9][A-Za-z0-9.-]{0,252}")


def number(text):
    """A finite number, or None: "nan" and "inf" parse as floats, and JSON has no way to write them."""
    try:
        value = float(text)
    except (TypeError, ValueError):
        return None
    return value if math.isfinite(value) else None


def share_cap():
    """The size Samba lets Time Machine fill on the share, from its 'fruit:time machine max size', in GB. Samba reads
    the letter in powers of 1,024: 440G is 472.4 GB."""
    try:
        for line in open(args.share_config):
            key, _, value = line.partition("=")
            if key.strip().lower() == "fruit:time machine max size":
                found = re.fullmatch(r"\s*([0-9.]+)\s*([KMGT]?)B?\s*", value.upper())
                if found and number(found[1]) is not None:
                    return round(number(found[1]) * 1024 ** ("", "K", "M", "G", "T").index(found[2]) / 1e9, 1)
    except (OSError, ValueError):
        pass
    return None


kept_samples = {"key": None, "rows": []}
SAMPLES_READ = 1 << 20      # the last MB of samples: about six weeks of them


def sample_lines():
    """The samples file's header and its last lines. It gains a line every 5 minutes for good, so only its end is
    read, and only when it has changed since the last status."""
    found = os.stat(args.drive_samples)
    if kept_samples["key"] == (found.st_size, found.st_mtime_ns):
        return kept_samples["rows"]
    with open(args.drive_samples, "rb") as f:
        header = f.readline()
        start = max(f.tell(), found.st_size - SAMPLES_READ)
        f.seek(start)
        lines = f.read().decode(errors="replace").splitlines()
    if start > len(header):
        lines = lines[1:]       # read from the middle of a line
    rows = [header.decode(errors="replace").strip()] + lines
    kept_samples.update(key=(found.st_size, found.st_mtime_ns), rows=rows)
    return rows


def drive():
    """The Time Machine drive's latest sample: when it was taken, whether the drive is mounted, its space, SMART
    health, temperature, wear, media errors, whether the Mac is connected and how fast it was written; then the
    last day's hottest reading and what was written. Readings the sample left blank, or that are not numbers, are
    left out."""
    result = {"for": args.drive_for}
    try:
        rows = sample_lines()
        names = rows[0].split(",")
        samples = [dict(zip(names, line.split(","))) for line in rows[1:] if line]
        row = samples[-1] if samples else {}
        taken = time.mktime(time.strptime(row["time"], "%Y-%m-%d %H:%M:%S"))
        result["at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(taken))
    except (OSError, KeyError, ValueError, IndexError, OverflowError):
        return result
    result["mounted"] = row.get("mounted") == "yes"
    used, free = number(row.get("used_gb")), number(row.get("free_gb"))
    if used is not None and free is not None:
        result["free_gb"] = free
        result["used_gb"] = used
        result["total_gb"] = used + free
    if row.get("smart"):
        result["health"] = row["smart"]
    for key, name in (("temp_c", "temp_c"), ("media_errors", "media_errors"), ("pct_used", "wear_pct"),
                      ("unsafe_shutdowns", "unsafe_shutdowns"), ("usb_errors", "usb_errors")):
        if row.get(key, "").isdigit():
            result[name] = int(row[key])
    if row.get("smb_clients", "").isdigit():
        result["mac_connected"] = int(row["smb_clients"]) > 0
        # While it is not, the first sample that found it gone after its last connection: the connection ended between
        # that sample and the one before. The last one that saw it connected said 1:40 AM for a backup that finished
        # at 1:44 (2026-12-09).
        clients = [(r["time"], int(r["smb_clients"]) > 0) for r in samples if r.get("time") and r.get("smb_clients", "").isdigit()]
        last = max((i for i, (_, on) in enumerate(clients) if on), default=None)
        if last is not None and last + 1 < len(clients) and not result["mac_connected"]:
            try:
                result["mac_disconnected"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.mktime(time.strptime(clients[last + 1][0], "%Y-%m-%d %H:%M:%S"))))
            except (ValueError, OverflowError):
                pass
    if number(row.get("write_mbs")) is not None:
        result["write_mbs"] = number(row["write_mbs"])
    # The last day, as tm-status sums it: the hottest reading and what was written.
    day = [r for r in samples if r.get("time", "") >= time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(taken - 24 * 3600))]
    temperatures = [int(r["temp_c"]) for r in day if r.get("temp_c", "").isdigit()]
    if temperatures:
        result["hottest_c_day"] = max(temperatures)
    written = [number(r.get("write_mb")) for r in day]
    if any(w is not None for w in written):
        result["written_gb_day"] = round(sum(w for w in written if w is not None) / 1024, 1)
    cap = share_cap()
    if cap:
        result["cap_gb"] = cap
    return result


backed_up = {"read": 0, "value": None}


def backups():
    """Time Machine's own record of the backups it finished on the share: how many, the first and the last. The
    record belongs to the share's user, so it is read through sudo as that user, at most every 10 minutes. Left out
    when it cannot be read."""
    if not args.backups:
        return None
    if time.monotonic() - backed_up["read"] < 600 and backed_up["read"]:
        return backed_up["value"]
    backed_up["read"] = time.monotonic()
    path = os.path.join(args.backups, f"{args.drive_for}.sparsebundle", "com.apple.TimeMachine.SnapshotHistory.plist")
    command = ["cat", path] if os.access(path, os.R_OK) else ["sudo", "-n", "-u", args.backups_user, "cat", path]
    try:
        data = subprocess.run(command, capture_output=True, timeout=10).stdout
        record = plistlib.loads(data)
    except Exception:   # a record cut off mid-write fails in the XML parser, with errors of its own
        backed_up["value"] = None
        return None
    found = []

    def walk(item):
        # Each finished backup is a dictionary holding its name (….backup) and the date it completed.
        if isinstance(item, dict):
            dates = [v for v in item.values() if isinstance(v, datetime.datetime)]
            if dates and any(isinstance(v, str) and v.endswith(".backup") for v in item.values()):
                found.append(max(dates))
            for value in item.values():
                walk(value)
        elif isinstance(item, list):
            for value in item:
                walk(value)

    walk(record)
    stamp = lambda d: (d if d.tzinfo else d.replace(tzinfo=datetime.timezone.utc)).astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    backed_up["value"] = {"count": len(found)} | ({"first": stamp(min(found)), "last": stamp(max(found))} if found else {})
    return backed_up["value"]


def first_line(path):
    with open(path) as f:
        return f.readline().strip("\0 \n")


def system():
    """What the Pi is and runs: its model, operating system, kernel and name."""
    result = {"hostname": socket.gethostname(), "kernel": platform.release(), "arch": platform.machine()}
    try:
        result["model"] = open("/proc/device-tree/model").read().strip("\0 \n")
    except OSError:
        pass
    try:
        info = dict(line.rstrip("\n").split("=", 1) for line in open("/etc/os-release") if "=" in line)
        info = {k: v.strip('"') for k, v in info.items()}
        # Raspberry Pi OS calls itself Debian in os-release; /etc/rpi-issue is its own mark.
        name = "Raspberry Pi OS" if os.path.exists("/etc/rpi-issue") else info.get("NAME", "Linux")
        version = " ".join(v for v in (info.get("VERSION_ID"), info.get("VERSION_CODENAME") and f"({info['VERSION_CODENAME']})") if v)
        result["os"] = f"{name} {version}".strip()
    except OSError:
        pass
    return result


def power():
    """The firmware's own word on power and heat, now and since start-up: bit 0 under-voltage, 1 the clock capped,
    2 throttled, 3 the soft temperature limit; 16 to 19 the same since start-up."""
    try:
        out = subprocess.run([args.vcgencmd, "get_throttled"], capture_output=True, text=True, timeout=5).stdout
        bits = int(out.strip().split("=")[1], 16)
    except (OSError, IndexError, ValueError, subprocess.SubprocessError):
        return {}
    names = {0: "under_voltage", 1: "freq_capped", 2: "throttled", 3: "soft_temp_limit"}
    result = {}
    for bit, name in names.items():
        result[f"{name}_now"] = bool(bits & 1 << bit)
        result[f"{name}_since_start"] = bool(bits & 1 << (bit + 16))
    return result


def network(status):
    """The Pi's place on the tailnet and its wired link."""
    result = {}
    if status:
        result["tailscale_running"] = status.get("BackendState") == "Running"
        ips = (status.get("Self") or {}).get("TailscaleIPs") or []
        ip = next((i for i in ips if "." in i), None)
        if ip:
            result["tailscale_ip"] = ip
    try:
        if first_line("/sys/class/net/eth0/operstate") != "up":
            result["ethernet_mbps"] = 0                         # unplugged
        elif int(first_line("/sys/class/net/eth0/speed")) > 0:
            result["ethernet_mbps"] = int(first_line("/sys/class/net/eth0/speed"))
    except (OSError, ValueError):
        pass
    return result


def services():
    """Whether each service the Pi is there for is running, by its systemd unit. A unit the Pi does not have is
    left out."""
    result = []
    for unit in args.services.split(","):
        unit = unit.strip()
        if not unit:
            continue
        try:
            # Since when it has run and, for a timer, when it last fired. systemd 252 (the Pi's) prints a timer's last run
            # as a date even with --timestamp=unix ("Wed 2026-12-09 02:34:00 EST"), and its monotonic twin as a span
            # ("1month 4d 4h 34min"); the date is read where neither is a number.
            times = ("ActiveEnterTimestamp,ActiveEnterTimestampMonotonic,InactiveEnterTimestamp,InactiveEnterTimestampMonotonic,"
                     "LastTriggerUSec,LastTriggerUSecMonotonic")
            done = subprocess.run(["systemctl", "show", unit, "--timestamp=unix", "-p", "LoadState,ActiveState,SubState," + times],
                                  capture_output=True, text=True, timeout=5)
            if done.returncode != 0:            # a systemd too old for --timestamp
                done = subprocess.run(["systemctl", "show", unit, "-p", "LoadState,ActiveState,SubState," + times], capture_output=True, text=True, timeout=5)
        except (OSError, subprocess.SubprocessError):
            continue
        state = dict(line.split("=", 1) for line in done.stdout.splitlines() if "=" in line)
        if state.get("LoadState") != "loaded":
            continue
        entry = {"unit": unit, "active": state.get("ActiveState") == "active", "state": state.get("SubState", "")}
        # A running unit has run since it last started; a failed or stopped one has been down since it last stopped.
        since = "ActiveEnterTimestamp" if entry["active"] else "InactiveEnterTimestamp"
        for key, name in ((since, "since"), ("LastTriggerUSec", "last")):
            value, monotonic = state.get(key, ""), state.get(key + "Monotonic", "")
            if value[:1] == "@" and value[1:].isdigit() and int(value[1:]) > 0:
                at = int(value[1:])
            elif monotonic.isdigit() and int(monotonic) > 0:
                at = time.time() - (time.monotonic() - int(monotonic) / 1e6)
            elif (at := printed_time(value)) is None:
                continue
            entry[name] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(at))
        result.append(entry)
    return result


def printed_time(text):
    """A time as systemctl prints it ("Wed 2026-12-09 02:34:00 EST"), in this Pi's time zone unless it says UTC; nil
    for anything else, "n/a" included."""
    found = re.search(r"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})(?: (\S+))?", text or "")
    if not found:
        return None
    try:
        parsed = time.strptime(found.group(1), "%Y-%m-%d %H:%M:%S")
    except ValueError:
        return None
    return calendar.timegm(parsed) if found.group(2) in ("UTC", "GMT") else time.mktime(parsed)


health = {"samples": collections.deque(), "lock": threading.Lock()}


def sample_health():
    """A round's temperature and the firmware's flags, kept for a day: the hottest the Pi got, and how long it was
    slowed down or short of power, which the firmware's since-start-up flags cannot say."""
    try:
        temp = int(first_line("/sys/class/thermal/thermal_zone0/temp")) / 1000
    except (OSError, ValueError):
        temp = None
    flags = power()
    slowed = any(flags.get(f"{name}_now") for name in ("throttled", "freq_capped", "soft_temp_limit")) if flags else None
    now = time.time()
    with health["lock"]:
        health["samples"].append((now, temp, slowed, flags.get("under_voltage_now") if flags else None))
        while health["samples"][0][0] < now - 86400:
            health["samples"].popleft()


def last_day():
    """The last day of rounds (less, after a restart, as `watched_s` says): the hottest reading, and the seconds the
    firmware slowed the Pi down and saw its power too low, a round standing for the time until the next."""
    with health["lock"]:
        samples = list(health["samples"])
    if not samples:
        return {}
    result = {"watched_s": int(min(86400, samples[-1][0] - samples[0][0] + args.every)),
              "watched_from": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(samples[0][0]))}
    temperatures = [s[1] for s in samples if s[1] is not None]
    if temperatures:
        result["temp_max_c_day"] = round(max(temperatures), 1)
    if any(s[2] is not None for s in samples):
        result["slowed_s_day"] = int(sum(args.every for s in samples if s[2]))
        result["under_voltage_s_day"] = int(sum(args.every for s in samples if s[3]))
    return result


dips = {"read": 0, "value": None}


def power_dips():
    """How many times the kernel logged that power dipped ("Undervoltage detected!") and when it last did, with the
    time of the journal's first line for this start-up (`under_voltage_counted_from`): a journal kept in memory, as the
    Pi's is, can drop its oldest lines, so the count may not reach back to start-up. That first line is the whole
    journal's, not the kernel's: the kernel's own first kept line was the first dip (2026-12-09). Read at most every
    5 minutes; through sudo when the log is not readable as this user. Left out when it cannot be read."""
    if dips["read"] and time.monotonic() - dips["read"] < 300:
        return dips["value"]
    dips["read"] = time.monotonic()
    command = [args.journalctl, "-k", "-b", "-o", "short-unix", "--no-pager", "-q"]
    value = None    # the last reading stays in the status until this one is done
    for attempt in (command, ["sudo", "-n"] + command):
        try:
            done = subprocess.run(attempt, capture_output=True, text=True, timeout=20)
        except (OSError, subprocess.SubprocessError):
            continue
        if done.returncode != 0 or not done.stdout.strip():    # a log this user may not read comes back empty
            continue
        times, first = [], None
        for line in done.stdout.splitlines():
            stamp = number(line.split(" ", 1)[0])
            if stamp is None:
                continue
            first = stamp if first is None else min(first, stamp)
            if "Undervoltage detected" in line:
                times.append(stamp)
        start = journal_start(attempt[:-len(command)])
        first = min(first, start) if first is not None and start is not None else first if first is not None else start
        value = {"under_voltage_events": len(times)} | ({"under_voltage_counted_from": iso(first)} if first else {})
        if times:
            value["under_voltage_last"] = iso(max(times))
        break
    dips["value"] = value
    return value


def journal_start(prefix, wait=10):
    """The time of the first line the journal keeps for this start-up, from any unit; nil when it cannot be read. Only
    that line is read: journalctl is stopped once it has printed it, or after `wait` seconds without a line, since the
    rounds wait for this and must not stop with it."""
    try:
        with subprocess.Popen(prefix + [args.journalctl, "-b", "-o", "short-unix", "--no-pager", "-q"],
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, text=True) as reading:
            ready, _, _ = select.select([reading.stdout], [], [], wait)
            line = reading.stdout.readline() if ready else ""
            reading.kill()
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    return number(line.split(" ", 1)[0]) if line.strip() else None


cpu = {"last": None, "pct": None}


def sample_cpu():
    """The share of the last minute the CPU was busy, from /proc/stat's counters, taken once a round."""
    try:
        values = [int(v) for v in first_line("/proc/stat").split()[1:]]
    except (OSError, ValueError):
        return
    idle, total = values[3] + (values[4] if len(values) > 4 else 0), sum(values[:8])
    if cpu["last"] and total > cpu["last"][1]:
        cpu["pct"] = round(100 * (1 - (idle - cpu["last"][0]) / (total - cpu["last"][1])), 1)
    cpu["last"] = (idle, total)


def pi(status=None):
    """This Pi's health. A reading that cannot be taken is left out."""
    loads = os.getloadavg()
    result = {"cores": os.cpu_count(), "load": round(loads[0], 2), "loads": [round(l, 2) for l in loads]}
    if cpu["pct"] is not None:
        result["cpu_pct"] = cpu["pct"]
    result.update(system())
    try:
        result["temp_c"] = round(int(first_line("/sys/class/thermal/thermal_zone0/temp")) / 1000, 1)
    except (OSError, ValueError):
        pass
    result.update(power())
    result.update(last_day())
    result.update(dips["value"] or {})          # read by the rounds: the log can take seconds, longer than an app waits
    try:
        result["cpu_mhz"] = round(int(first_line("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq")) / 1000)
        result["cpu_max_mhz"] = round(int(first_line("/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq")) / 1000)
    except (OSError, ValueError):
        pass
    try:
        info = dict(line.split(":", 1) for line in open("/proc/meminfo"))
        kb = {k: int(info[k].split()[0]) for k in ("MemTotal", "MemAvailable", "SwapTotal", "SwapFree")}
        result["memory_used_pct"] = round(100 * (kb["MemTotal"] - kb["MemAvailable"]) / kb["MemTotal"], 1)
        result["memory_total_gb"] = round(kb["MemTotal"] * 1024 / 1e9, 2)
        result["memory_used_gb"] = round((kb["MemTotal"] - kb["MemAvailable"]) * 1024 / 1e9, 2)
        result["swap_total_gb"] = round(kb["SwapTotal"] * 1024 / 1e9, 2)
        result["swap_used_gb"] = round((kb["SwapTotal"] - kb["SwapFree"]) * 1024 / 1e9, 2)
    except (OSError, KeyError, ValueError, ZeroDivisionError):
        pass
    disk = os.statvfs("/")
    result["sd_free_gb"] = round(disk.f_bavail * disk.f_frsize / 1e9, 1)
    result["sd_total_gb"] = round(disk.f_blocks * disk.f_frsize / 1e9, 1)
    try:
        result["uptime_s"] = int(float(first_line("/proc/uptime").split()[0]))
    except (OSError, ValueError):
        pass
    result.update(network(status if status is not None else tailscale()))
    result["services"] = services()
    return result


def part(name, read):
    """One part of the status, or None when it cannot be read."""
    try:
        return read()
    except Exception as error:
        log(f"fleet-watch: the status's {name} could not be read:", repr(error))
        return None


def finite(value):
    """The answer with every number JSON cannot write (NaN, infinity) taken out: json.dumps would write them as bare
    words, and the apps would then read nothing at all."""
    if isinstance(value, float) and not math.isfinite(value):
        return None
    if isinstance(value, dict):
        return {k: finite(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [finite(v) for v in value]
    return value


def alerting():
    """What the Pi holds for the iPhone's notifications, and how they are going: when the last round ended and whether
    it failed, since when notifications have failed and why, the Macs it does not ask because they are not on the
    tailnet, and whether a sign-up must prove it holds Fleet's key."""
    registered = registration() or {}
    result = {"watching": registered.get("watch", []), "keyed": fleet_key() is not None}
    if registered.get("token"):
        result["device"] = mark(registered["token"])
    if rounds["last"]:
        result["last_round"] = rounds["last"]
    if rounds["error"]:
        result["round_error"] = rounds["error"]
    if pushes["failing_since"]:
        result["failing_since"] = pushes["failing_since"]
        result["failure"] = pushes["error"]
    if off_tailnet:
        result["not_on_tailnet"] = sorted(off_tailnet)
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
        # Each part is read on its own, so one that fails is left out instead of taking the whole answer with it: the
        # apps would show the Pi as not answering.
        result = {"watcher": "fleet-watch", "pi": part("pi", pi) or {}}
        if push_key():
            result["push"] = part("push", alerting)
        if args.drive_for:
            result["drive"] = part("drive", drive) or {"for": args.drive_for}
            done = part("backups", backups)
            if done is not None:
                result["drive"]["backups"] = done
        self.reply(200, json.dumps(finite({k: v for k, v in result.items() if v is not None})).encode())

    def do_POST(self):
        parts = urllib.parse.urlsplit(self.path)
        # As the helper's commands: X-Fleet and no Origin, so no web page can send one, every refusal the same 404.
        if parts.path != "/push/register" or not push_key() or self.headers.get("X-Fleet") is None \
                or self.headers.get("Origin") is not None:
            return self.reply(404)
        key = fleet_key()
        if key and not hmac.compare_digest(self.headers.get("X-Fleet-Proof", "").strip().lower().encode(), proof(key, parts.query).encode()):
            return self.reply(404)
        query = urllib.parse.parse_qs(parts.query)
        values = {n: query.get(n, []) for n in ONE}
        watch = query.get("watch", [])
        if any(len(v) != 1 or not re.fullmatch(ONE[n], v[0]) for n, v in values.items()) \
                or len(watch) > 16 or not all(WATCH.fullmatch(w) for w in watch):
            return self.reply(400)
        try:
            with lock:
                before = (registration() or {}).get("token")
                save(REGISTRATION, json.dumps({**{n: v[0] for n, v in values.items()}, "watch": sorted(set(watch))}))
        except OSError as error:
            log("fleet-watch: a sign-up could not be saved:", error)
            return self.reply(500)
        if before != values["token"][0]:
            pushes.update(failing_since=None, error=None)     # a new device: what failed for the last one is past
        self.reply(200)

    def log_message(self, *_):
        pass


def watching():
    while True:
        started = time.monotonic()
        try:
            sample_cpu()
            sample_health()
            power_dips()
        except Exception as error:
            log("fleet-watch: a health sample failed:", repr(error))
        try:
            round_()
            rounds["error"] = None
        except Exception as error:  # one bad round must not end the watcher
            log("fleet-watch: a round failed:", repr(error))
            rounds["error"] = repr(error)[:200]
        rounds["last"] = iso(time.time())
        time.sleep(max(1, args.every - (time.monotonic() - started)))


listen = args.listen
while not listen:
    ips = (tailscale() or {}).get("Self", {}).get("TailscaleIPs") or []
    listen = next((ip for ip in ips if "." in ip), "")
    if not listen:
        time.sleep(5)  # Tailscale is still starting
threading.Thread(target=watching, daemon=True).start()
ThreadingHTTPServer((listen, args.port), Handler).serve_forever()
