#!/usr/bin/env python3
"""Summarizes bench.sh CSV output: median (min-max) TPS and median p99 per
configuration, one table per workload, systems side by side.

    summarize.py results.csv [more.csv ...] > summary.md
"""
import csv
import statistics
import sys
from collections import defaultdict

SYSTEMS = ["lfork", "lexec", "jdp", "jtap"]  # others: in order of appearance
NAMES = {"lfork": "Linux stock", "lexec": "Linux EXEC_BACKEND",
         "jdp": "Junction DirectPath", "jtap": "Junction TAP"}

rows = []
for path in sys.argv[1:]:
    with open(path) as f:
        rows += [r for r in csv.DictReader(f)]

# (workload, scale, storage, sync) -> clients -> system -> [rows]
data = defaultdict(lambda: defaultdict(lambda: defaultdict(list)))
for r in rows:
    if r["failed"] == "-1" or float(r["tps"] or 0) == 0:
        continue
    key = (r["workload"], r["scale"], r["storage"], r["sync"])
    data[key][int(r["clients"])][r["system"]].append(r)


def fmt_tps(rs):
    t = sorted(float(r["tps"]) for r in rs)
    med = statistics.median(t)
    spread = (t[-1] - t[0]) / med * 100 if med else 0
    return f"{med:,.0f} (±{spread / 2:.0f}%)"


def fmt_p99(rs):
    v = [float(r["p99_ms"]) for r in rs if r["p99_ms"]]
    return f"{statistics.median(v):.2f}" if v else "-"


def fmt_conn(rs):
    v = [float(r["conn_ms"]) for r in rs if r["conn_ms"]]
    return f"{statistics.median(v):.2f}" if v else "-"


for key in sorted(data):
    wl, scale, storage, sync = key
    seen = {s for c in data[key] for s in data[key][c]}
    present = [s for s in SYSTEMS if s in seen] + \
        sorted(seen - set(SYSTEMS))
    print(f"\n### {wl}, scale {scale}, {storage}, synchronous_commit={sync}\n")
    hdr = ["clients"] + [f"{NAMES.get(s, s)} TPS" for s in present] + \
          [f"{NAMES.get(s, s)} p99 ms" for s in present]
    if wl in ("churn", "churnpool"):
        hdr += [f"{NAMES.get(s, s)} conn ms" for s in present]
    print("| " + " | ".join(hdr) + " |")
    print("|" + "---|" * len(hdr))
    for c in sorted(data[key]):
        by = data[key][c]
        cells = [str(c)]
        cells += [fmt_tps(by[s]) if by[s] else "-" for s in present]
        cells += [fmt_p99(by[s]) if by[s] else "-" for s in present]
        if wl in ("churn", "churnpool"):
            cells += [fmt_conn(by[s]) if by[s] else "-" for s in present]
        print("| " + " | ".join(cells) + " |")
