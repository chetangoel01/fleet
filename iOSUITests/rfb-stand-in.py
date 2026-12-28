#!/usr/bin/env python3
"""A stand-in for a Mac's screen, for the iPhone's Screen Sharing test: a plain RFB 3.8 server with no password, on
127.0.0.1 only, that draws a test picture with a bar that moves every second and logs what the client sends.

    python3 -I rfb-stand-in.py PORT LOG

Only what a viewer needs: the handshake, a 1024 x 640 picture in raw pixels (in the format the viewer asks for, 32 or
16 bits), updates when asked, and the keys and pointer it sends, written to LOG one line each.
"""

import socket
import struct
import sys
import threading
import time

WIDTH, HEIGHT = 1024, 640


def picture(t):
    """Red, green and blue for each pixel: a blue-grey gradient, a grid, and a bar whose place follows the clock."""
    rows = []
    bar = int(t) % 10
    for y in range(HEIGHT):
        row = []
        for x in range(WIDTH):
            r, g, b = 30 + x * 60 // WIDTH, 40 + y * 80 // HEIGHT, 90 + (x + y) * 100 // (WIDTH + HEIGHT)
            if x % 160 == 0 or y % 160 == 0:
                r, g, b = 200, 200, 210
            if 100 <= y < 160 and 100 + bar * 100 <= x < 180 + bar * 100:
                r, g, b = 250, 160, 40
            row.append((r, g, b))
        rows.append(row)
    return rows


class Format:
    def __init__(self, data=None):
        # The server's own: 32 bits, true colour, little-endian, red in the third byte.
        values = struct.unpack(">BBBBHHHBBB3x", data) if data else (32, 24, 0, 1, 255, 255, 255, 16, 8, 0)
        (self.bpp, self.depth, self.big, self.true, self.rmax, self.gmax, self.bmax,
         self.rshift, self.gshift, self.bshift) = values

    def pack(self):
        return struct.pack(">BBBBHHHBBB3x", self.bpp, self.depth, self.big, self.true, self.rmax, self.gmax,
                           self.bmax, self.rshift, self.gshift, self.bshift)

    def encode(self, rows, x0, y0, w, h):
        size = self.bpp // 8
        order = ">" if self.big else "<"
        code = {1: "B", 2: "H", 4: "I"}[size]
        out = bytearray()
        for y in range(y0, y0 + h):
            for x in range(x0, x0 + w):
                r, g, b = rows[y][x]
                value = ((r * self.rmax // 255) << self.rshift) | ((g * self.gmax // 255) << self.gshift) \
                    | ((b * self.bmax // 255) << self.bshift)
                out += struct.pack(order + code, value)
        return bytes(out)


def read(sock, n):
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            raise ConnectionError("closed")
        data += chunk
    return data


def serve(sock, log):
    def note(line):
        with open(log, "a") as f:
            f.write(line + "\n")

    sock.sendall(b"RFB 003.008\n")
    note("client " + read(sock, 12).decode().strip())
    sock.sendall(bytes([1, 1]))                        # one security type: none
    note("security %d" % read(sock, 1)[0])
    sock.sendall(struct.pack(">I", 0))                 # security result: OK
    read(sock, 1)                                      # ClientInit
    fmt = Format()
    name = b"Fleet test screen"
    sock.sendall(struct.pack(">HH", WIDTH, HEIGHT) + fmt.pack() + struct.pack(">I", len(name)) + name)
    note("connected")
    rows, drawn, sent_whole = picture(time.time()), int(time.time()), False
    while True:
        kind = read(sock, 1)[0]
        if kind == 0:                                  # SetPixelFormat
            read(sock, 3)
            fmt = Format(read(sock, 16))
            note("format %d bits" % fmt.bpp)
        elif kind == 2:                                # SetEncodings
            read(sock, 1)
            (count,) = struct.unpack(">H", read(sock, 2))
            read(sock, 4 * count)
        elif kind == 3:                                # FramebufferUpdateRequest
            incremental, x, y, w, h = struct.unpack(">BHHHH", read(sock, 9))
            if not incremental or not sent_whole:
                rect = (0, 0, WIDTH, HEIGHT)
                sent_whole = True
                note("update whole")
            else:
                # The bar's strip, once a second: a picture that changes, so the viewer is seen to follow it.
                while int(time.time()) == drawn:
                    time.sleep(0.05)
                drawn = int(time.time())
                rows = picture(drawn)
                rect = (0, 100, WIDTH, 60)
            x, y, w, h = rect
            sock.sendall(struct.pack(">BxH", 0, 1) + struct.pack(">HHHHi", x, y, w, h, 0) + fmt.encode(rows, x, y, w, h))
        elif kind == 4:                                # KeyEvent
            down, key = struct.unpack(">B2xI", read(sock, 7))
            note("key %s 0x%x" % ("down" if down else "up", key))
        elif kind == 5:                                # PointerEvent
            mask, x, y = struct.unpack(">BHH", read(sock, 5))
            note("pointer %d %d %d" % (mask, x, y))
        elif kind == 6:                                # ClientCutText
            read(sock, 3)
            (length,) = struct.unpack(">i", read(sock, 4))
            read(sock, abs(length))
        else:
            note("unknown message %d" % kind)
            return


def main():
    port, log = int(sys.argv[1]), sys.argv[2]
    address = sys.argv[3] if len(sys.argv) > 3 else "127.0.0.1"
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind((address, port))
    server.listen(4)
    while True:
        client, _ = server.accept()

        def run(client=client):
            try:
                serve(client, log)
            except (ConnectionError, OSError):
                pass
            finally:
                client.close()

        threading.Thread(target=run, daemon=True).start()


if __name__ == "__main__":
    main()
