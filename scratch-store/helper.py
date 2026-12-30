#!/usr/bin/env python3
"""Scratch, never committed: a stand-in for Fleet's helper on a made-up Mac called studio, for the App Store pictures.
Serves the studio sample's status with its times brought up to now (as the app's Samples does) and a Mac's picture,
on 127.0.0.1 only.   python3 -I helper.py DIR PORT"""
import datetime, http.server, json, os, sys

DIR, PORT = sys.argv[1], int(sys.argv[2])
SAMPLE = json.load(open(os.path.join(DIR, "sample-studio.json")))
SAMPLE.pop("downloads", None)
PICTURE = open(os.path.join(DIR, "picture.png"), "rb").read()
FMT = "%Y-%m-%dT%H:%M:%SZ"


def moved(value, offset, key=None):
    if isinstance(value, dict):
        return {k: moved(v, offset, k) for k, v in value.items()}
    if isinstance(value, list) and key == "points":
        return [[p[0] + round(offset)] + p[1:] if isinstance(p, list) and p else p for p in value]
    if isinstance(value, list):
        return [moved(v, offset) for v in value]
    if isinstance(value, str) and len(value) == 20:
        try:
            date = datetime.datetime.strptime(value, FMT)
        except ValueError:
            return value
        return (date + datetime.timedelta(seconds=offset)).strftime(FMT)
    return value


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/status":
            then = datetime.datetime.strptime(SAMPLE["time"], FMT)
            now = datetime.datetime.utcnow().replace(microsecond=0)
            body, kind = json.dumps(moved(SAMPLE, (now - then).total_seconds())).encode(), "application/json"
        elif path == "/picture":
            body, kind = PICTURE, "image/png"
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
