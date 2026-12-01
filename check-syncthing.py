#!/usr/bin/env python3
"""Checks how build/fleetd reads Syncthing, against a stand-in for it in a scratch home folder.
The real Syncthing is not touched. Writes what the helper said to build/check-syncthing.json.

    ./build.sh && python3 check-syncthing.py
"""
import http.server, json, os, ssl, subprocess, sys, tempfile, threading, time

KEY = "stand-in-key"
PATH_IN_ERROR = "/Users/someone/private"
keys_seen = []


class StandIn(http.server.BaseHTTPRequestHandler):
    hang = False

    def do_GET(self):
        keys_seen.append(self.headers.get("X-API-Key"))
        if self.hang:
            time.sleep(5)
        if self.headers.get("X-API-Key") != KEY:
            return self.send_error(403)
        if self.path.endswith("/connections"):
            reply = {"connections": {"PEER-ID-1": {"connected": True}, "PEER-ID-2": {"connected": False}}}
        elif "folder=bad%20one" in self.path:
            reply = {"state": "error", "error": PATH_IN_ERROR, "errors": 2, "needTotalItems": 3, "needBytes": 5000000}
        else:
            reply = {"state": "idle", "errors": 0, "needTotalItems": 0, "needBytes": 0}
        body = json.dumps(reply).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


class Quiet(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, *_):     # a refused certificate ends the handshake, which is the point
        pass


def certificate(folder, name):
    subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=syncthing",
                    "-keyout", f"{folder}/{name}-key.pem", "-out", f"{folder}/{name}-cert.pem"], check=True, capture_output=True)


def read(tls=False, serve="https", key=KEY, listening=True, installed=True, hang=False):
    """What the helper says with Syncthing set up this way, and the keys the stand-in was sent."""
    keys_seen.clear()
    with tempfile.TemporaryDirectory() as home:
        folder = home + "/Library/Application Support/Syncthing"
        os.makedirs(folder)
        certificate(folder, "https")
        certificate(folder, "other")
        server = Quiet(("127.0.0.1", 0), type("Handler", (StandIn,), {"hang": hang}))
        port = server.server_address[1]
        if tls:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(f"{folder}/{serve}-cert.pem", f"{folder}/{serve}-key.pem")
            server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
        if listening:
            threading.Thread(target=server.serve_forever, daemon=True).start()
        else:
            server.server_close()
        if installed:
            with open(folder + "/config.xml", "w") as file:
                file.write(f"""<configuration>
  <folder id="good" label="Good" path="{PATH_IN_ERROR}"><paused>false</paused></folder>
  <folder id="bad one" label="" path="{PATH_IN_ERROR}"><paused>false</paused></folder>
  <folder id="off" label="Off" path="{PATH_IN_ERROR}"><paused>true</paused></folder>
  <device id="THIS-ID" name="this"/><device id="PEER-ID-1" name="one"/><device id="PEER-ID-2" name="two"/>
  <gui tls="{str(tls).lower()}"><address>127.0.0.1:{port}</address><apikey>{key}</apikey></gui>
  <defaults><folder id="" label=""/></defaults>
</configuration>""")
        text = subprocess.run(["build/fleetd", "--once"], env={**os.environ, "CFFIXED_USER_HOME": home},
                              capture_output=True, text=True, check=True).stdout
        if listening:
            server.shutdown()
            server.server_close()
    return json.loads(text)["syncthing"], list(keys_seen)


good = {"state": "ok",
        "folders": [{"name": "Good", "state": "idle", "need_items": 0, "need_bytes": 0, "errors": 0},
                    {"name": "bad one", "state": "error", "need_items": 3, "need_bytes": 5000000, "errors": 2},
                    {"name": "Off", "state": "paused"}],
        "devices": [{"name": "one", "connected": True}, {"name": "two", "connected": False}]}
cases = [
    ("http", dict(), lambda r, k: r == good),
    ("https with Syncthing's own certificate", dict(tls=True), lambda r, k: r == good),
    ("https with another certificate: refused before the key is sent", dict(tls=True, serve="other"),
     lambda r, k: r["state"] == "unknown" and k == []),
    ("a key it does not take", dict(key="wrong"), lambda r, k: r == {"state": "unknown", "error": "answered HTTP 403"}),
    ("not running", dict(listening=False), lambda r, k: r == {"state": "unknown", "error": "not running"}),
    ("never answers", dict(hang=True), lambda r, k: r == {"state": "unknown", "error": "no answer within 3 s"}),
    ("not installed", dict(installed=False), lambda r, k: r == {"state": "none"}),
]

os.chdir(os.path.dirname(os.path.abspath(__file__)))
results, failed = [], 0
for name, setup, passes in cases:
    reading, keys = read(**setup)
    text = json.dumps(reading)
    ok = passes(reading, keys) and not any(private in text for private in (KEY, PATH_IN_ERROR, "PEER-ID", "THIS-ID"))
    failed += not ok
    results.append({"case": name, "passed": ok, "reading": reading, "requests": len(keys)})
    print("ok  " if ok else "FAIL", name, "" if ok else text)
with open("build/check-syncthing.json", "w") as file:
    json.dump(results, file, indent=1)
print(f"{len(cases) - failed} of {len(cases)} passed; build/check-syncthing.json has each reading")
sys.exit(failed > 0)
