#!/usr/bin/env python3
"""Per-transaction cache and scheduler numbers from cache_matrix.sh.

    cache_analyze.py DIR

DIR holds, per point NAME: NAME.stat (cache_stat.sh), NAME.tps (pgbench
"tps = ..." line) and, for Junction, NAME.caladan (caladan_stats.py). Copy
node0:/data/profiles/cache/* and node1:/data/results/cache/* into one DIR.
Counters cover the cache_stat.sh window (10 s); TPS is the whole run's.
"""
import csv
import glob
import os
import re
import sys

SECS = 10.0
EVENTS = [
    ("cycles", "kcyc", 1e3),
    ("instructions", "kinsn", 1e3),
    ("l2_cache_req_stat.ic_dc_miss_in_l2", "L2 miss", 1),
    ("ls_refills_from_sys.ls_mabresp_lcl_l2", "fill L2", 1),
    ("ls_refills_from_sys.ls_mabresp_lcl_cache", "fill same-CCX", 1),
    ("ls_refills_from_sys.ls_mabresp_rmt_cache", "fill other-CCX", 1),
    ("ls_refills_from_sys.ls_mabresp_lcl_dram", "fill DRAM", 1),
    ("ls_l1_d_tlb_miss.all", "dTLB miss", 1),
]
SCHED = ["threads_stolen", "remote_runs", "local_runs", "remote_wakes",
         "local_wakes", "core_migrations", "parks"]


def load_stat(path):
    vals = {}
    for line in open(path):
        parts = line.strip().split(",")
        if len(parts) > 2 and parts[0].replace(".", "").isdigit():
            vals[parts[2]] = float(parts[0])
    return vals


def main():
    d = sys.argv[1]
    names = sorted(os.path.basename(p)[:-5] for p in glob.glob(f"{d}/*.stat"))
    print("| point | TPS | " + " | ".join(f"{lbl}/txn" for _, lbl, _ in EVENTS)
          + " | IPC |")
    print("|" + "---|" * (len(EVENTS) + 3))
    sched_rows = []
    for n in names:
        tps_file = f"{d}/{n}.tps"
        if not os.path.exists(tps_file):
            continue
        m = re.search(r"tps = ([0-9.]+)", open(tps_file).read())
        if not m:
            continue
        tps = float(m.group(1))
        txns = tps * SECS
        st = load_stat(f"{d}/{n}.stat")
        cells = [n, f"{tps:,.0f}"]
        for ev, _, scale in EVENTS:
            v = st.get(ev)
            cells.append(f"{v / txns / scale:,.1f}" if v is not None else "-")
        ipc = st.get("instructions", 0) / st["cycles"] if st.get("cycles") else 0
        cells.append(f"{ipc:.2f}")
        print("| " + " | ".join(cells) + " |")
        cal = f"{d}/{n}.caladan"
        if os.path.exists(cal):
            c = {r["name"]: int(r["delta"]) for r in csv.DictReader(open(cal))}
            sched_rows.append((n, txns, c))
    if sched_rows:
        print()
        print("| point | " + " | ".join(f"{s}/txn" for s in SCHED)
              + " | remote share of runs | remote share of wakes |")
        print("|" + "---|" * (len(SCHED) + 3))
        for n, txns, c in sched_rows:
            cells = [n] + [f"{c.get(s, 0) / txns:.3f}" for s in SCHED]
            runs = c.get("local_runs", 0) + c.get("remote_runs", 0)
            wakes = c.get("local_wakes", 0) + c.get("remote_wakes", 0)
            cells.append(f"{c.get('remote_runs', 0) / runs:.0%}" if runs else "-")
            cells.append(f"{c.get('remote_wakes', 0) / wakes:.0%}" if wakes else "-")
            print("| " + " | ".join(cells) + " |")


if __name__ == "__main__":
    main()
