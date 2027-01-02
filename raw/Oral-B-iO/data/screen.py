#!/usr/bin/env python3
"""Save the screen of the display as PNG, needs only Python.

  python3 data/screen.py <hostname>               # saves screen.png
  python3 data/screen.py <hostname> other.png
  python3 data/screen.py <hostname> --berry 'lv.scr_act().invalidate()'

It reads the LVGL stream of the device (port 8881, the screen mirror in the web interface).
With --berry the code runs on the device first, the picture shows the screen after it.
"""
import argparse
import array
import socket
import struct
import sys
import time
import urllib.parse
import urllib.request
import zlib

PORT = 8881
QUIET = 0.7         # seconds without data: the screen is complete
TIMEOUT = 8


def berry(host, code):
    url = f"http://{host}/cm?cmnd=" + urllib.parse.quote("Br " + code)
    return urllib.request.urlopen(url, timeout=TIMEOUT).read().decode().strip()


class Screen:
    def __init__(self, host):
        self.sock = socket.create_connection((host, PORT), timeout=TIMEOUT)
        self.sock.sendall(b"GET / HTTP/1.1\r\nHost: " + host.encode() + b"\r\n\r\n")
        self.data = bytearray()
        while b"\r\n\r\n" not in self.data:
            self.receive()
        head, self.data = self.data.split(b"\r\n\r\n", 1)
        size = [x for x in head.decode().split("\r\n") if x.startswith("Screen-Size")]
        if not size:
            raise ValueError("no Screen-Size in the answer")
        self.width, self.height = map(int, size[0].split(":")[1].split("x"))
        self.lines = [array.array("H", [0] * self.width) for _ in range(self.height)]
        self.areas = 0

    def receive(self):
        part = self.sock.recv(65536)
        if not part:
            raise EOFError("connection closed by the device")
        self.data.extend(part)

    def take(self, n):
        while len(self.data) < n:
            self.receive()
        part = bytes(self.data[:n])
        del self.data[:n]
        return part

    def area(self):
        """One changed area: header and run length encoded RGB565 pixels."""
        _, x, y, w, h = struct.unpack("<5H", self.take(10))
        if x + w > self.width or y + h > self.height:
            raise ValueError(f"bad area {x},{y} {w}x{h}")
        px = array.array("H")
        while len(px) < w * h:
            n, = struct.unpack("<H", self.take(2))
            if n & 0x8000:      # one color repeated
                px.extend(struct.unpack("<H", self.take(2)) * ((n & 0x7FFF) + 2))
            else:
                px.extend(struct.unpack(f"<{n + 1}H", self.take((n + 1) * 2)))
        for row in range(h):
            self.lines[y + row][x:x + w] = px[row * w:(row + 1) * w]
        self.areas += 1

    def update(self):
        """Read until the device has nothing more to draw."""
        end = time.time() + TIMEOUT
        while time.time() < end:
            if not self.data:
                self.sock.settimeout(QUIET)
                try:
                    self.receive()
                except socket.timeout:
                    return
            self.sock.settimeout(TIMEOUT)
            self.area()

    def save(self, name):
        raw = b"".join(b"\0" + b"".join(
            bytes(((p >> 11) * 255 // 31, (p >> 5 & 63) * 255 // 63, (p & 31) * 255 // 31))
            for p in line) for line in self.lines)

        def chunk(kind, data):
            return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
        with open(name, "wb") as f:
            f.write(b"\x89PNG\r\n\x1a\n"
                    + chunk(b"IHDR", struct.pack(">2I5B", self.width, self.height, 8, 2, 0, 0, 0))
                    + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def connect(host):
    """The device can refuse a new connection shortly after the last one."""
    for _ in range(4):
        try:
            return Screen(host)
        except (ConnectionError, EOFError):
            time.sleep(2)
    return Screen(host)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("hostname")
    p.add_argument("file", nargs="?", default="screen.png")
    p.add_argument("--berry", help="Berry code to run on the device before")
    args = p.parse_args()
    screen = connect(args.hostname)
    screen.update()
    if args.berry:
        print(berry(args.hostname, args.berry))
        screen.update()
    if not screen.areas:
        sys.exit("The device sent no picture")
    screen.save(args.file)
    print(f"{args.file}: {screen.width}x{screen.height}")


if __name__ == "__main__":
    main()
