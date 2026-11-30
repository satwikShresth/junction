#!/usr/bin/env python3
"""RQ2: where a native server's CPU goes, and what speedup that predicts for
Junction.

    analyze_rq2.py PROFILE_DIR [matrix.csv]

PROFILE_DIR holds profile.sh output (NAME.stat, NAME.syscalls.csv) for names
like lexec-select-c64. For each profile it prints the share of busy CPU in
user code, in each syscall group, and in interrupt handling, then the
predicted speedup if Junction removes everything except file I/O:

    speedup = busy / (busy - removed)

This is an upper bound for a CPU-bound server (the client count is chosen so
the 8 server cores are saturated); it ignores Junction's own costs (its TCP
stack, the iokernel core). With a matrix CSV, it also prints the measured
jdp / lexec throughput ratio at the same client count, scale 100.

With a matrix CSV it then prints a per-transaction breakdown from the perf
stat counters: cycles and instructions per transaction (user and kernel)
and IPC, and for each workload profiled on both jdp and lexec splits the
measured throughput ratio into two factors:

    jdp/lexec = (lexec cycles/txn / jdp cycles/txn)          efficiency
                x (jdp cycles used / lexec cycles used)       cycle budget

"Cycles used" is the total cycle count on the 8 server cores during the
profile (it differs between systems: clock boost, cores left idle). This is
an identity, not a prediction: the product matches the measured ratio when
the profile run's TPS matches the matrix median, so it is also a check.
"""
import csv
import os
import statistics
import sys
from collections import defaultdict

GROUPS = {
    "network": {"sendto", "recvfrom", "sendmsg", "recvmsg", "accept",
                "accept4", "shutdown", "setsockopt", "getsockopt",
                "getsockname", "getpeername", "socket", "connect"},
    "poll/latch": {"epoll_wait", "epoll_pwait", "epoll_ctl", "poll", "ppoll",
                   "select", "pselect6", "kill", "tgkill", "rt_sigreturn",
                   "rt_sigprocmask", "futex", "semop", "semtimedop",
                   "nanosleep", "clock_nanosleep"},
    "file I/O": {"pread64", "pwrite64", "read", "write", "readv", "writev",
                 "preadv", "pwritev", "fdatasync", "fsync", "openat",
                 "close", "lseek", "fstat", "newfstatat", "ftruncate",
                 "fallocate", "sync_file_range", "fadvise64", "unlink",
                 "unlinkat", "rename", "renameat2", "getdents64"},
    "process": {"clone", "clone3", "vfork", "execve", "exit_group", "wait4",
                "mmap", "munmap", "mprotect", "brk", "madvise", "shmat",
                "shmdt", "shmget", "shmctl"},
}
REMOVED = {"network", "poll/latch", "process", "other syscalls", "interrupts"}


def group_of(syscall):
    for g, names in GROUPS.items():
        if syscall in names:
            return g
    return "other syscalls"


def load_stat(path):
    vals = {}
    with open(path) as f:
        for line in f:
            parts = line.strip().split(",")
            if len(parts) > 2 and parts[0].replace(".", "").isdigit():
                vals[parts[2]] = float(parts[0])
    return vals


def load_syscalls(path):
    groups = defaultdict(float)
    idle = 0.0
    with open(path) as f:
        for r in csv.DictReader(f):
            sym, pct = r["symbol"], float(r["children_pct"])
            if sym.startswith("__x64_sys_"):
                groups[group_of(sym[len("__x64_sys_"):])] += pct
            elif sym == "asm_common_interrupt":
                groups["interrupts"] += pct
            elif sym == "do_idle":
                idle = pct
    return groups, idle


def median_tps(rows, sys_, wl, clients):
    t = [float(r["tps"]) for r in rows
         if r["system"] == sys_ and r["workload"] == wl
         and r["scale"] == "100" and r["storage"] == "ssd"
         and r["sync"] == "on" and int(r["clients"]) == clients
         and float(r["tps"] or 0) > 0]
    return statistics.median(t) if t else None


def measured_ratio(rows, wl, clients):
    a, b = median_tps(rows, "jdp", wl, clients), median_tps(rows, "lexec", wl, clients)
    return a / b if a and b else None


def per_txn_table(pdir, names, rows):
    """Per-transaction cycles/instructions from NAME.stat and matrix TPS."""
    print()
    print("| profile | TPS | user kcyc/txn | kernel kcyc/txn | total kcyc/txn "
          "| user kinsn/txn | kernel kinsn/txn | user IPC | kernel IPC "
          "| Gcyc used |")
    print("|" + "---|" * 10)
    per = {}
    for n in names:
        parts = n.split("-")
        if len(parts) < 3:
            continue
        sys_, wl, clients = parts[0], parts[1], int(parts[2].lstrip("c"))
        tps = median_tps(rows, sys_, wl, clients)
        st = load_stat(f"{pdir}/{n}.stat")
        if not tps or "cycles:u" not in st:
            continue
        secs = 10.0  # profile.sh default; perf stat ran for SECS
        txns = tps * secs
        cu, ck = st.get("cycles:u", 0), st.get("cycles:k", 0)
        iu, ik = st.get("instructions:u", 0), st.get("instructions:k", 0)
        per[(sys_, wl, clients)] = ((cu + ck) / txns, cu + ck)
        print(f"| {n} | {tps:,.0f} | {cu/txns/1e3:.0f} | {ck/txns/1e3:.0f} | "
              f"{(cu+ck)/txns/1e3:.0f} | {iu/txns/1e3:.0f} | {ik/txns/1e3:.0f} | "
              f"{iu/cu if cu else 0:.2f} | {ik/ck if ck else 0:.2f} | "
              f"{(cu+ck)/1e9:.0f} |")
    print()
    print("| workload | efficiency (lexec/jdp cycles per txn) "
          "| cycle budget (jdp/lexec cycles used) | product "
          "| measured jdp/lexec (matrix) |")
    print("|---|---|---|---|---|")
    for (sys_, wl, c), (jc, jb) in sorted(per.items()):
        if sys_ != "jdp" or ("lexec", wl, c) not in per:
            continue
        lc, lb = per[("lexec", wl, c)]
        meas = measured_ratio(rows, wl, c)
        print(f"| {wl} c={c} | {lc/jc:.2f} | {jb/lb:.2f} | "
              f"{lc/jc*jb/lb:.2f}x | {meas:.2f}x |" if meas else
              f"| {wl} c={c} | {lc/jc:.2f} | {jb/lb:.2f} | "
              f"{lc/jc*jb/lb:.2f}x | - |")


def main():
    pdir = sys.argv[1]
    rows = []
    if len(sys.argv) > 2:
        with open(sys.argv[2]) as f:
            rows = list(csv.DictReader(f))
    names = sorted(n[:-len(".syscalls.csv")] for n in os.listdir(pdir)
                   if n.endswith(".syscalls.csv"))
    cols = ["user", "network", "poll/latch", "file I/O", "process",
            "other syscalls", "interrupts"]
    print("| profile | busy % | " + " | ".join(f"{c} %" for c in cols) +
          " | predicted speedup | measured jdp/lexec |")
    print("|" + "---|" * (len(cols) + 4))
    for n in names:
        stat = load_stat(f"{pdir}/{n}.stat")
        groups, idle = load_syscalls(f"{pdir}/{n}.syscalls.csv")
        busy = 100.0 - idle
        kernel_share = stat.get("cycles:k", 0) / max(1.0, stat.get(
            "cycles:k", 0) + stat.get("cycles:u", 0))
        user = busy * (1 - kernel_share)
        removed = sum(v for g, v in groups.items() if g in REMOVED)
        pred = busy / (busy - removed) if busy > removed else float("inf")
        meas = None
        parts = n.split("-")
        if rows and len(parts) >= 3 and parts[0] == "lexec":
            meas = measured_ratio(rows, parts[1], int(parts[2].lstrip("c")))
        cells = [n, f"{busy:.0f}", f"{user:.0f}"]
        cells += [f"{groups.get(c, 0):.1f}" for c in cols[1:]]
        cells += [f"{pred:.2f}x", f"{meas:.2f}x" if meas else "-"]
        print("| " + " | ".join(cells) + " |")
    if rows:
        per_txn_table(pdir, names, rows)


if __name__ == "__main__":
    main()
