#!/usr/bin/env python3
"""Prints p50,p99,p99.9 latency (ms) from pgbench -l per-transaction logs.

Each log line is: client_id transaction_no time_us script_no epoch epoch_us
(with -l and no --aggregate-interval). Prints ",," if there are no samples.
"""
import sys

lat = []
for path in sys.argv[1:]:
    try:
        with open(path) as f:
            for line in f:
                parts = line.split()
                if len(parts) >= 3 and parts[2].isdigit():
                    lat.append(int(parts[2]))
    except OSError:
        pass

if not lat:
    print(",,")
    sys.exit(0)

lat.sort()


def pct(p):
    return lat[min(len(lat) - 1, int(p * len(lat)))] / 1000.0


print("%.3f,%.3f,%.3f" % (pct(0.50), pct(0.99), pct(0.999)))
