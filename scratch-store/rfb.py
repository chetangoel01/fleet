#!/usr/bin/env python3
"""Scratch, never committed: a stand-in for a Mac's screen for the App Store pictures, after iOSUITests/rfb-stand-in.py:
RFB 3.8, no password, 127.0.0.1 only, showing a still picture (raw RGB in DIR/desk.rgb, W x H).
    python3 -I rfb.py DIR PORT W H"""
import socket, struct, sys, threading, time

DIR, PORT, W, H = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
RGB = open(DIR + "/desk.rgb", "rb").read()
assert len(RGB) == W * H * 3
LOG = DIR + "/screen.log"
cache = {}


def note(line):
    with open(LOG, "a") as f:
        f.write(line + "\n")


class Format:
    def __init__(self, data=None):
        values = struct.unpack(">BBBBHHHBBB3x", data) if data else (32, 24, 0, 1, 255, 255, 255, 16, 8, 0)
        (self.bpp, self.depth, self.big, self.true, self.rmax, self.gmax, self.bmax,
         self.rshift, self.gshift, self.bshift) = values

    def pack(self):
        return struct.pack(">BBBBHHHBBB3x", self.bpp, self.depth, self.big, self.true, self.rmax, self.gmax,
                           self.bmax, self.rshift, self.gshift, self.bshift)

    def key(self):
        return (self.bpp, self.big, self.rmax, self.gmax, self.bmax, self.rshift, self.gshift, self.bshift)

    def whole(self):
        if self.key() in cache:
            return cache[self.key()]
        if self.bpp == 32 and (self.rmax, self.gmax, self.bmax) == (255, 255, 255) and \
                all(s % 8 == 0 for s in (self.rshift, self.gshift, self.bshift)):
            out = bytearray(W * H * 4)
            for channel, shift in ((0, self.rshift), (1, self.gshift), (2, self.bshift)):
                at = 3 - shift // 8 if self.big else shift // 8
                out[at::4] = RGB[channel::3]
            data = bytes(out)
        else:
            size = self.bpp // 8
            code = (">" if self.big else "<") + {1: "B", 2: "H", 4: "I"}[size]
            out = bytearray()
            for i in range(0, len(RGB), 3):
                r, g, b = RGB[i], RGB[i + 1], RGB[i + 2]
                out += struct.pack(code, ((r * self.rmax // 255) << self.rshift) | ((g * self.gmax // 255) << self.gshift)
                                   | ((b * self.bmax // 255) << self.bshift))
            data = bytes(out)
        cache[self.key()] = data
        return data

    def pixel(self, x, y):
        size = self.bpp // 8
        whole = self.whole()
        at = (y * W + x) * size
        return whole[at:at + size]


def read(sock, n):
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            raise ConnectionError("closed")
        data += chunk
    return data


def serve(sock):
    sock.sendall(b"RFB 003.008\n")
    note("client " + read(sock, 12).decode().strip())
    sock.sendall(bytes([1, 1]))
    note("security %d" % read(sock, 1)[0])
    sock.sendall(struct.pack(">I", 0))
    read(sock, 1)
    fmt = Format()
    name = b"studio"
    sock.sendall(struct.pack(">HH", W, H) + fmt.pack() + struct.pack(">I", len(name)) + name)
    note("connected")
    sent_whole = False
    while True:
        kind = read(sock, 1)[0]
        if kind == 0:
            read(sock, 3)
            fmt = Format(read(sock, 16))
            note("format %d bits" % fmt.bpp)
        elif kind == 2:
            read(sock, 1)
            (count,) = struct.unpack(">H", read(sock, 2))
            read(sock, 4 * count)
        elif kind == 3:
            incremental, x, y, w, h = struct.unpack(">BHHHH", read(sock, 9))
            if not incremental or not sent_whole:
                sent_whole = True
                note("update whole")
                sock.sendall(struct.pack(">BxH", 0, 1) + struct.pack(">HHHHi", 0, 0, W, H, 0) + fmt.whole())
            else:
                time.sleep(1)       # nothing changes: one pixel, the same, once a second
                sock.sendall(struct.pack(">BxH", 0, 1) + struct.pack(">HHHHi", 0, 0, 1, 1, 0) + fmt.pixel(0, 0))
        elif kind == 4:
            down, key = struct.unpack(">B2xI", read(sock, 7))
            note("key %s 0x%x" % ("down" if down else "up", key))
        elif kind == 5:
            mask, x, y = struct.unpack(">BHH", read(sock, 5))
            note("pointer %d %d %d" % (mask, x, y))
        elif kind == 6:
            read(sock, 3)
            (length,) = struct.unpack(">i", read(sock, 4))
            read(sock, abs(length))
        else:
            note("unknown message %d" % kind)
            return


server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", PORT))
server.listen(4)
while True:
    client, _ = server.accept()

    def run(client=client):
        try:
            serve(client)
        except (ConnectionError, OSError):
            pass
        finally:
            client.close()

    threading.Thread(target=run, daemon=True).start()
