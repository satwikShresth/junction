#!/usr/bin/env python3
"""Caladan runtime scheduler counters over an interval.

    caladan_stats.py HOST SECONDS [OUT]

Reads the runtime's stat server (TCP port 40 on the Junction IP; send one
byte, get back a size_t length and "name:value," text) at the start and end
of the interval and prints the deltas, e.g. threads_stolen, local/remote
runs and wakes, core migrations. Writes them to OUT as name,delta if given.
"""
import socket
import struct
import sys
import time

PORT = 40


def read_stats(host):
    with socket.create_connection((host, PORT), timeout=5) as s:
        s.sendall(b"s")
        hdr = b""
        while len(hdr) < 8:
            chunk = s.recv(8 - len(hdr))
            if not chunk:
                raise RuntimeError("stat server closed the connection")
            hdr += chunk
        (n,) = struct.unpack("<Q", hdr)
        body = b""
        while len(body) < n:
            chunk = s.recv(n - len(body))
            if not chunk:
                break
            body += chunk
    stats = {}
    for item in body.decode(errors="replace").replace("\n", ",").split(","):
        if ":" in item:
            k, v = item.split(":", 1)
            try:
                stats[k.strip()] = int(v)
            except ValueError:
                pass
    return stats


def main():
    host, secs = sys.argv[1], float(sys.argv[2])
    out = sys.argv[3] if len(sys.argv) > 3 else None
    a = read_stats(host)
    time.sleep(secs)
    b = read_stats(host)
    rows = [(k, b[k] - a.get(k, 0)) for k in b]
    for k, d in rows:
        print(f"{k:28s} {d}")
    if out:
        with open(out, "w") as f:
            f.write("name,delta\n")
            for k, d in rows:
                f.write(f"{k},{d}\n")


if __name__ == "__main__":
    main()
