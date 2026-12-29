#!/usr/bin/env python3
"""A phone on the home network, for checking a helper's pairing in CI and by hand, as Fleet on an iPhone does it
(iOS/Nearby.swift's Pairing). Standard library only.

  phone.py pair HOST:PORT NAME     pairs, trying again while nobody is there to answer (up to 2 minutes), and prints
                                   JSON: the state it ended in, the certificate's fingerprint, the six digits, the key
                                   it made and that key's mark
  phone.py ask HOST:PORT PATH KEY  asks with that key (GET for /status, POST for anything else) and prints the code
                                   and the answer, pinned to nothing
"""
import base64
import hashlib
import http.client
import json
import secrets
import ssl
import sys
import time


def ask(address, path, headers=None, method="POST"):
    host, port = address.rsplit(":", 1)
    context = ssl.create_default_context()
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE  # the helper's certificate is its own: it is pinned by what is seen here
    connection = http.client.HTTPSConnection(host, int(port), context=context, timeout=30)
    sent = {"X-Fleet": "1"} if method == "POST" else {}
    sent.update(headers or {})
    connection.request(method, path, headers=sent)
    seen = hashlib.sha256(connection.sock.getpeercert(binary_form=True)).hexdigest()
    response = connection.getresponse()
    data = response.read()
    connection.close()
    try:
        body = json.loads(data or b"{}")
    except ValueError:
        body = {"unreadable": data.decode(errors="replace")}
    return response.status, body, seen


def digits(fingerprint, key, phone_nonce, helper_nonce):
    data = b"fleet pairing 1" + bytes.fromhex(fingerprint) + hashlib.sha256(key.encode()).digest() + phone_nonce + helper_nonce
    number = int.from_bytes(hashlib.sha256(data).digest()[:4], "big") % 1_000_000
    text = "%06d" % number
    return text[:3] + " " + text[3:]


def pair(address, name):
    key = base64.urlsafe_b64encode(secrets.token_bytes(32)).decode().rstrip("=")
    nonce = secrets.token_bytes(16)
    commit = hashlib.sha256(nonce + key.encode()).hexdigest()
    deadline = time.time() + 120
    while True:
        code, begun, seen = ask(address, "/pair/begin", {"X-Fleet-Name": name, "X-Fleet-Commit": commit})
        if code not in (423, 429) or time.time() > deadline:
            break
        # Nobody there yet (the phone shows what to run), or a pairing began a moment ago: it tries again.
        time.sleep(1 if code == 423 else 2)
    if code != 200:
        return {"state": "refused", "code": code, "answer": begun}
    if begun["fingerprint"] != seen:
        return {"state": "wrong certificate", "named": begun["fingerprint"], "seen": seen}
    session = begun["session"]
    code, _, again = ask(address, "/pair/finish", {"X-Fleet-Session": session, "X-Fleet-Key": key, "X-Fleet-Nonce": nonce.hex()})
    if code != 200 or again != seen:
        return {"state": "not finished", "code": code}
    shown = digits(seen, key, nonce, bytes.fromhex(begun["nonce"]))
    state = "asking"
    for _ in range(150):
        _, said, _ = ask(address, "/pair/state", {"X-Fleet-Session": session})
        state = said.get("state", "gone")
        if state != "asking":
            break
        time.sleep(1)
    return {"state": state, "fingerprint": seen, "digits": shown, "key": key, "mark": hashlib.sha256(key.encode()).hexdigest()[:8]}


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "pair":
        print(json.dumps(pair(sys.argv[2], sys.argv[3])))
    elif len(sys.argv) == 5 and sys.argv[1] == "ask":
        method = "GET" if sys.argv[3] == "/status" else "POST"
        code, body, seen = ask(sys.argv[2], sys.argv[3], {"X-Fleet-Key": sys.argv[4]}, method)
        print(json.dumps({"code": code, "answer": body, "fingerprint": seen}))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
