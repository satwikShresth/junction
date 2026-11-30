# Results: PostgreSQL on Junction (research plan, weeks 2–3)

Testbed, systems and workloads are in `research-plan.md`. Raw data, one CSV
row per 30 s run: `experiments/postgres/results/week2/matrix.csv` (the
matrix) and `results/week3/{rq3,jtap}.csv`; perf profile summaries in
`results/week{2,3}/profiles/` (week 3's add per-binary `.dso` and per-core
`.cpu` splits and the churn profiles; they supersede week 2's). Regenerate
the tables with

    cd experiments/postgres
    python3 summarize.py results/week2/matrix.csv
    python3 summarize.py results/week3/rq3.csv
    python3 summarize.py results/week3/jtap.csv
    python3 analyze_rq2.py results/week3/profiles results/week2/matrix.csv

## Setup used for every number here

- Server: node0 (c6525-100g, 2026-11-29). All systems get the same 8
  physical cores: Linux runs under `taskset 0-7`; Junction's iokerneld and
  its runtime share cores 0–7 (`ias noht 0-7`, 7 runtime kthreads, so one of
  the 8 cores is the iokernel's).
- Client: pgbench 16.15 on node1 over the 100G experiment link, `-M
  prepared`, `-j min(clients,16)`, 10 s warmup per group, 3 runs × 30 s per
  point. Tables show the median of the 3 runs; "±" is half the spread
  between the fastest and slowest run as a share of the median. Latency
  percentiles come from `pgbench -l --sampling-rate 0.05`.
- Server config: `shared_buffers=8GB`, `max_connections=300`,
  `max_wal_size=32GB`, `checkpoint_timeout=30min`, SysV shared memory.
  Every start restores the same pristine cluster (scales 100 and 1000) and
  runs `sync` first.
- J-dp: iokerneld DirectPath (`enable_directpath fs`) on the ConnectX-5
  (`41:00.0`); Postgres reachable at 10.10.1.10.

Measurement problems found and fixed before these runs (each one changed
results):

| Problem | Effect | Fix |
|---|---|---|
| `fsync`/`fdatasync` were no-ops on Junction's linuxfs | J-dp TPC-B looked 14.8k TPS at 8 clients (not durable) | Pass both through to the host (`LinuxFile::Sync`/`DataSync`) |
| Host `RLIMIT_NOFILE` soft limit 1024; Junction tells apps 1M | Junction Postgres crashed (EMFILE) at 64+ clients | `junction_run` raises the soft limit to the hard limit |
| Dirty page cache from restoring the 17 GB cluster | TPC-B collapsed to ~60 TPS on Linux and Junction (fdatasync waited on writeback) | `sync` after restore |
| Caladan's `setup_machine.sh` sets `kernel.shm_rmid_forced=1`; systemd-logind `RemoveIPC` | Native Postgres DSM segments vanished | Reset the sysctl in `server.sh`; `loginctl enable-linger` |
| Client ran out of ephemeral ports during connection churn | Churn runs after the first one failed to connect | node1: `ip_local_port_range=1024 65535`, `tcp_tw_reuse=1`; churn for L-fork/L-exec re-run |

## RQ1: throughput and latency


### churn, scale 100, ssd, synchronous_commit=on

| clients | Linux stock TPS | Linux EXEC_BACKEND TPS | Junction DirectPath TPS | Linux stock p99 ms | Linux EXEC_BACKEND p99 ms | Junction DirectPath p99 ms | Linux stock conn ms | Linux EXEC_BACKEND conn ms | Junction DirectPath conn ms |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 304 (±0%) | 225 (±0%) | 267 (±0%) | 1.10 | 1.11 | 0.72 | 2.27 | 3.41 | 3.13 |
| 16 | 1,860 (±0%) | 1,374 (±0%) | 697 (±0%) | 5.66 | 4.23 | 4.00 | 6.07 | 9.81 | 21.16 |
| 64 | 1,803 (±0%) | 1,329 (±0%) | 712 (±0%) | 36.37 | 42.84 | 73.80 | 7.14 | 10.92 | 21.75 |

### select, scale 100, ssd, synchronous_commit=on

| clients | Linux stock TPS | Linux EXEC_BACKEND TPS | Junction DirectPath TPS | Linux stock p99 ms | Linux EXEC_BACKEND p99 ms | Junction DirectPath p99 ms |
|---|---|---|---|---|---|---|
| 1 | 17,265 (±4%) | 17,232 (±2%) | 21,353 (±2%) | 0.07 | 0.07 | 0.06 |
| 4 | 66,101 (±2%) | 64,645 (±2%) | 61,018 (±2%) | 0.08 | 0.08 | 0.10 |
| 16 | 169,057 (±1%) | 168,256 (±3%) | 186,030 (±1%) | 0.18 | 0.19 | 0.14 |
| 64 | 168,904 (±0%) | 163,457 (±2%) | 189,833 (±1%) | 0.64 | 0.64 | 0.61 |
| 128 | 161,408 (±1%) | 158,725 (±0%) | 185,950 (±0%) | 1.27 | 1.26 | 1.39 |
| 256 | 153,998 (±1%) | 149,493 (±1%) | 179,142 (±0%) | 2.60 | 2.65 | 2.34 |

### select, scale 1000, ssd, synchronous_commit=on

| clients | Linux stock TPS | Linux EXEC_BACKEND TPS | Junction DirectPath TPS | Linux stock p99 ms | Linux EXEC_BACKEND p99 ms | Junction DirectPath p99 ms |
|---|---|---|---|---|---|---|
| 1 | 15,134 (±2%) | 15,303 (±1%) | 19,625 (±0%) | 0.08 | 0.08 | 0.06 |
| 4 | 57,272 (±4%) | 58,329 (±2%) | 62,874 (±6%) | 0.09 | 0.08 | 0.10 |
| 16 | 140,981 (±2%) | 139,738 (±1%) | 166,318 (±2%) | 0.23 | 0.23 | 0.17 |
| 64 | 144,209 (±1%) | 141,539 (±1%) | 168,602 (±1%) | 0.73 | 0.74 | 0.98 |
| 128 | 137,250 (±1%) | 134,720 (±1%) | 163,988 (±0%) | 1.52 | 1.53 | 1.51 |
| 256 | 127,248 (±0%) | 126,254 (±0%) | 155,952 (±0%) | 3.35 | 3.35 | 3.86 |

### tpcb, scale 100, ssd, synchronous_commit=off

| clients | Linux stock TPS | Linux EXEC_BACKEND TPS | Junction DirectPath TPS | Linux stock p99 ms | Linux EXEC_BACKEND p99 ms | Junction DirectPath p99 ms |
|---|---|---|---|---|---|---|
| 1 | 2,447 (±4%) | 2,452 (±3%) | 3,021 (±0%) | 0.45 | 0.46 | 0.37 |
| 4 | 9,361 (±3%) | 9,476 (±2%) | 8,638 (±2%) | 0.52 | 0.50 | 0.57 |
| 16 | 22,950 (±3%) | 23,170 (±1%) | 26,887 (±1%) | 1.26 | 1.30 | 0.87 |
| 64 | 24,555 (±1%) | 24,156 (±0%) | 27,632 (±0%) | 4.91 | 5.03 | 5.64 |
| 128 | 22,106 (±1%) | 21,635 (±2%) | 24,979 (±0%) | 13.99 | 14.59 | 17.46 |
| 256 | 18,027 (±2%) | 17,479 (±1%) | 20,927 (±0%) | 53.90 | 56.05 | 52.34 |

### tpcb, scale 100, ssd, synchronous_commit=on

| clients | Linux stock TPS | Linux EXEC_BACKEND TPS | Junction DirectPath TPS | Linux stock p99 ms | Linux EXEC_BACKEND p99 ms | Junction DirectPath p99 ms |
|---|---|---|---|---|---|---|
| 1 | 2,052 (±1%) | 2,102 (±2%) | 2,363 (±1%) | 0.55 | 0.53 | 0.47 |
| 4 | 7,438 (±1%) | 7,650 (±3%) | 6,585 (±1%) | 0.65 | 0.64 | 0.73 |
| 16 | 17,613 (±2%) | 18,695 (±1%) | 21,564 (±2%) | 1.51 | 1.42 | 1.12 |
| 64 | 21,429 (±1%) | 20,913 (±0%) | 22,735 (±1%) | 6.11 | 6.29 | 6.39 |
| 128 | 19,420 (±1%) | 18,849 (±1%) | 20,747 (±1%) | 18.89 | 19.57 | 18.43 |
| 256 | 15,892 (±0%) | 15,561 (±0%) | 17,490 (±0%) | 69.69 | 71.85 | 64.87 |

### tpcb, scale 100, tmpfs, synchronous_commit=on

| clients | Linux stock TPS | Linux EXEC_BACKEND TPS | Junction DirectPath TPS | Linux stock p99 ms | Linux EXEC_BACKEND p99 ms | Junction DirectPath p99 ms |
|---|---|---|---|---|---|---|
| 1 | 2,472 (±3%) | 2,510 (±3%) | 2,967 (±1%) | 0.46 | 0.45 | 0.38 |
| 4 | 9,254 (±1%) | 9,348 (±0%) | 8,557 (±2%) | 0.51 | 0.51 | 0.57 |
| 16 | 23,804 (±1%) | 23,259 (±2%) | 26,838 (±1%) | 1.14 | 1.24 | 0.86 |
| 64 | 24,306 (±0%) | 24,085 (±0%) | 27,352 (±0%) | 4.86 | 4.84 | 5.33 |
| 128 | 21,945 (±1%) | 21,509 (±1%) | 24,704 (±0%) | 13.91 | 14.39 | 15.58 |
| 256 | 18,004 (±1%) | 17,577 (±1%) | 20,730 (±0%) | 48.27 | 51.51 | 50.20 |

### What the matrix shows

- **Read-only (select), saturated (16+ clients): J-dp is 10–24% faster**
  than L-exec, the same Postgres build on Linux (190k vs. 163k TPS at 64
  clients, scale 100; 169k vs. 142k at scale 1000). p99 is about the same.
- **Read-write (TPC-B), saturated: J-dp is 9–20% faster** (22.7k vs. 20.9k
  TPS at 64 clients with synchronous commit, 27.6k vs. 24.2k without).
  The gain is smaller than for select because more of the time is in
  Postgres itself (WAL insert, locks) and in host file I/O, which Junction
  does not remove.
- **One client: J-dp has the lowest latency** (12–28% more TPS; select p99
  0.06 vs. 0.07 ms, TPC-B p99 0.47 vs. 0.53 ms).
- **Four clients: J-dp is 6–14% slower** on select at scale 100 and on
  every TPC-B variant (it is 8% faster on select at scale 1000). Not
  explained yet; the likely cause is the cost of parking and waking runtime kthreads
  at low load (no spinning kthreads are configured). To check in week 3 with
  `runtime_spinning_kthreads`.
- **Storage doesn't change the picture.** TPC-B on tmpfs ≈ TPC-B on SSD
  with `synchronous_commit=off` for all three systems, so the SSD's flush
  latency (~60 µs) is not the bottleneck at these loads.
- **EXEC_BACKEND costs ~nothing in steady state** (L-exec within 0–3% of
  L-fork, except churn), so J-dp's gains are Junction's, not the build's.
- **Connection churn is J-dp's weak point**: new connections top out at
  ~700/s (21 ms each) against 1,860/s for L-fork and 1,370/s for L-exec.
  EXEC_BACKEND itself costs L-exec 26% (each backend re-execs and reloads
  its state); Junction's `posix_spawn` path costs much more. This is RQ3.

### J-tap: Junction without DirectPath

Select-only, scale 100, same 8 cores, Junction's TAP device (packets go
through node0's Linux bridge/forwarding into the iokernel). Data:
`experiments/postgres/results/week3/jtap.csv`.


| clients | Junction TAP TPS | Junction TAP p99 ms |
|---|---|---|
| 1 | 17,610 (±0%) | 0.07 |
| 4 | 45,775 (±5%) | 0.13 |
| 16 | 82,658 (±2%) | 0.32 |
| 64 | 97,047 (±1%) | 1.18 |
| 128 | 100,186 (±1%) | 2.25 |
| 256 | 101,513 (±0%) | 5.03 |

J-tap peaks at ~101k TPS, **about 0.55× J-dp and 0.6× L-exec**; only at one
client is it level with Linux (17.6k vs. 17.2k). The TAP path copies every
packet through the host kernel twice (node0's forwarding and the tap
device), so it keeps the kernel costs Junction is meant to remove and adds
the iokernel's. Kernel bypass needs the NIC (DirectPath); Junction's
syscall-as-function-call alone does not make up for a slow packet path.

## RQ2: where the CPU goes, and why the speedup is 1.1×, not 2.5×

Profiles at 64 clients (select, TPC-B) and 16 clients (churn), 8 server
cores, 10 s in the middle of a run (`profile.sh`: `perf stat` user/kernel
cycles and instructions; `perf record -g` inclusive time per syscall, and
self time per binary and per core). Raw summaries:
`experiments/postgres/results/week3/profiles/`.

### Step 1: the "remove the kernel" model (planned method) overestimates 2×

On Linux, Postgres spends **~60% of its cycles in the kernel**: ~21% in
network syscalls (`sendto`/`recvfrom`), ~20% in poll and latch wake-ups
(`epoll_wait`, `kill` for latches), 12–14% in interrupts, 2–5% in
memory/process calls; file I/O is ~2% of TPC-B. If Junction removed all of
that, select would be **2.5×** faster and TPC-B **2.3×**. Measured: **1.16×**
and **1.09×**. Under J-dp the host kernel is indeed nearly idle (≤2.5% file
I/O and ~1% interrupts), so the kernel work did leave — but it came back as
user-space work.

### Step 2: per-transaction accounting explains the measured ratio

From the `perf stat` counters and the matrix TPS (the last table is an
identity — efficiency × budget = throughput ratio — so its value is the
split, and the match is a check that the profile runs agree with the
matrix):

| profile | busy % | user % | network % | poll/latch % | file I/O % | process % | other syscalls % | interrupts % | predicted speedup | measured jdp/lexec |
|---|---|---|---|---|---|---|---|---|---|---|
| jdp-churn-c16 | 93 | 38 | 0.0 | 0.1 | 3.6 | 17.2 | 0.2 | 0.1 | 1.23x | - |
| jdp-select-c64 | 99 | 99 | 0.0 | 0.0 | 0.0 | 0.1 | 0.0 | 0.0 | 1.00x | - |
| jdp-tpcb-c64 | 95 | 87 | 0.0 | 0.0 | 2.4 | 0.2 | 1.2 | 1.3 | 1.03x | - |
| lexec-churn-c16 | 98 | 19 | 1.3 | 0.9 | 5.8 | 24.6 | 1.3 | 1.0 | 1.42x | 0.51x |
| lexec-select-c64 | 100 | 38 | 22.2 | 19.7 | 0.0 | 4.9 | 0.0 | 12.4 | 2.46x | 1.16x |
| lexec-tpcb-c64 | 98 | 38 | 20.4 | 20.1 | 2.1 | 2.0 | 0.0 | 12.8 | 2.28x | 1.09x |

| profile | TPS | user kcyc/txn | kernel kcyc/txn | total kcyc/txn | user kinsn/txn | kernel kinsn/txn | user IPC | kernel IPC | Gcyc used |
|---|---|---|---|---|---|---|---|---|---|
| jdp-churn-c16 | 697 | 9182 | 13645 | 22827 | 15927 | 7394 | 1.73 | 0.54 | 159 |
| jdp-select-c64 | 189,833 | 121 | 1 | 122 | 89 | 0 | 0.74 | 0.38 | 231 |
| jdp-tpcb-c64 | 22,735 | 825 | 74 | 900 | 661 | 29 | 0.80 | 0.40 | 205 |
| lexec-churn-c16 | 1,374 | 3609 | 14559 | 18169 | 4310 | 9070 | 1.19 | 0.62 | 250 |
| lexec-select-c64 | 163,457 | 62 | 99 | 161 | 46 | 47 | 0.74 | 0.47 | 263 |
| lexec-tpcb-c64 | 20,913 | 439 | 685 | 1125 | 292 | 319 | 0.66 | 0.47 | 235 |

| workload | efficiency (lexec/jdp cycles per txn) | cycle budget (jdp/lexec cycles used) | product | measured jdp/lexec (matrix) |
|---|---|---|---|---|
| churn c=16 | 0.80 | 0.64 | 0.51x | 0.51x |
| select c=64 | 1.32 | 0.88 | 1.16x | 1.16x |
| tpcb c=64 | 1.25 | 0.87 | 1.09x | 1.09x |

What this says:

- **Instructions per transaction are about the same.** Select: Linux runs
  46k user + 47k kernel = 93k instructions per transaction; Junction runs
  89k, all in user space (Postgres + Junction's syscall layer + Caladan's
  TCP stack + the iokernel and runtime polling). Junction does not skip the
  kernel's work; it re-implements it at similar instruction cost. (TPC-B:
  611k on Linux, 690k on Junction.)
- **Junction runs that work at user-mode IPC.** Linux's kernel portion runs
  at IPC 0.47; Junction's whole transaction runs at 0.74–0.80 (no mode
  switches, no kernel entry/exit mitigations — the SRSO return thunks
  alone are 4.3–4.5% of Linux's cycles and 0.1% of Junction's — and less
  cache/TLB disruption). That makes
  Junction 1.25–1.32× cheaper per transaction in cycles.
- **Junction gets ~12% fewer cycles to spend.** In the same 10 s on the same
  8 cores, Linux used 235–263 G cycles and J-dp 205–231 G: Linux's busy
  cores boost higher (3.3 GHz vs. ~3.0), and one of Junction's 8 cores is
  the iokernel, which polls the NIC at 100% regardless of load (about a
  third of all perf samples under J-dp are iokerneld; the samples
  over-represent that core, but it is busy all the time).
- **Net: 1.32 × 0.88 = 1.16× (select) and 1.25 × 0.87 = 1.09× (TPC-B).**
  To go further Junction needs either fewer instructions in its own
  network/syscall path or the iokernel core back (e.g., running the
  dataplane on a hyperthread, or fewer cores' worth of polling at low load).

## RQ3: connection cost

`pgbench -S -C` (a new connection for every transaction), directly and
through pgbouncer 1.22 on node1 (transaction pooling, 32 server
connections, so client connections no longer start server backends).
Data: `experiments/postgres/results/week3/rq3.csv`.


### churn, scale 100, ssd, synchronous_commit=on

| clients | Linux stock TPS | Linux EXEC_BACKEND TPS | Junction DirectPath TPS | Linux stock p99 ms | Linux EXEC_BACKEND p99 ms | Junction DirectPath p99 ms | Linux stock conn ms | Linux EXEC_BACKEND conn ms | Junction DirectPath conn ms |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 304 (±0%) | 226 (±0%) | 268 (±0%) | 1.11 | 1.10 | 0.72 | 2.25 | 3.40 | 3.12 |
| 16 | 1,865 (±0%) | 1,376 (±0%) | 693 (±0%) | 6.01 | 4.23 | 3.93 | 6.06 | 9.80 | 21.24 |
| 64 | 1,806 (±0%) | 1,334 (±0%) | 708 (±0%) | 37.12 | 42.55 | 73.37 | 7.12 | 10.88 | 21.87 |

### churnpool, scale 100, ssd, synchronous_commit=on

| clients | Linux stock TPS | Linux EXEC_BACKEND TPS | Junction DirectPath TPS | Linux stock p99 ms | Linux EXEC_BACKEND p99 ms | Junction DirectPath p99 ms | Linux stock conn ms | Linux EXEC_BACKEND conn ms | Junction DirectPath conn ms |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 3,224 (±1%) | 3,266 (±1%) | 3,534 (±1%) | 0.24 | 0.23 | 0.20 | 0.12 | 0.12 | 0.12 |
| 16 | 7,659 (±2%) | 7,647 (±0%) | 7,692 (±1%) | 2.26 | 2.24 | 2.20 | 0.41 | 0.41 | 0.44 |
| 64 | 7,821 (±0%) | 7,925 (±2%) | 8,076 (±1%) | 8.12 | 7.98 | 7.88 | 0.50 | 0.50 | 0.48 |

- **Direct, Junction is the slowest at accepting connections:** 693/s at
  16 clients against 1,865/s (L-fork) and 1,376/s (L-exec); 21 ms to set up
  a connection under load against 6 and 10 ms. At one client it is close
  (3.1 ms vs. 2.3 and 3.4 ms): one spawn on an idle Junction is about as fast
  as Linux's fork+exec.
- **EXEC_BACKEND costs Linux 26%** (1,376 vs. 1,865/s): every backend
  re-execs Postgres and rebuilds its state instead of inheriting it through
  fork. Junction pays this too, plus its own costs.
- **Why Junction's spawn doesn't scale** (profile `jdp-churn-c16`): per
  connection J-dp uses 22.8 M cycles against L-exec's 18.2 M, but more
  importantly it uses only 64% of the cycles Linux does — about 5 of 8
  cores; idle kthreads show up parked in `ksched_mwait_on_addr`. The host
  kernel time is page faults and mapping (`__handle_mm_fault`,
  `filemap_map_pages`, `zap_pte_range`, `clear_page`, `mmap`/`munmap`
  ≈ 15% of samples) and spinning on the address-space lock
  (`rwsem_spin_on_owner`, `rwsem_optimistic_spin`, `osq_lock` ≈ 8%). All
  uProcs live in one host process, so every new backend's loading,
  faulting and teardown serialises on that one process's `mmap_lock`; on
  Linux each backend has its own address space and lock. Fixes to try:
  pre-faulting or sharing the read-only Postgres image across uProcs (it is
  the same binary every time), or batching `munmap` at exit.
- **With pgbouncer the difference disappears:** all three systems serve
  7.6–8.1k new client connections/s at 16–64 clients, Junction slightly
  ahead (3,534 vs. 3,224–3,266/s at one client; 8,076 vs. 7,821–7,925/s at
  64). That ceiling is the same for all three, so it is on node1
  (single-threaded pgbouncer plus a client TCP handshake per transaction),
  not on the server. **A connection pooler fully hides Junction's process
  creation cost**, which is how Postgres is usually deployed anyway.

## Against tuned Linux (2026-11-29, late)

The matrix above compares Junction with Linux in its default configuration.
This section tunes both and turns off the kernel's CPU vulnerability
mitigations. Data: `experiments/postgres/results/tuned/` (3 runs × 30 s per
point, median shown).

**Linux (stock Postgres, `lfork`)**, tuned with `tune_linux.sh on`:
- 8 NIC queues, each queue's interrupt pinned to one of the server cores.
  With the defaults, the NIC spread its interrupts over all 32 CPUs, so part
  of Linux's packet processing ran outside its 8 cores.
- Postgres `huge_pages=on` (mmap shared memory).
- No socket busy polling. It made Linux slower with 64 backends on 8 cores
  (select at 64 clients: 137k TPS with 50 µs, 189k without).

**Junction**: iokerneld's two threads share physical core 0
(`IOK_SIBLING=16`: control thread on CPU 0, polling dataplane on its
hyperthread, CPU 16), leaving 7 runtime kthreads on cores 1–7. Before
this, the dataplane took a whole core and Junction ran Postgres on 6 of its
8 cores.

**"8 + HT"** gives each system the 8 cores' hyperthreads too (Linux CPUs
0–7,16–23 and 16 NIC queues; Junction 14 kthreads on 1–7,17–23).

**Mitigations**: "off" is node0 rebooted with `mitigations=off`
(`/etc/default/grub`; the original is `/etc/default/grub.bak-mitigations`).
With them on, the kernel runs retpolines, STIBP and SRSO "Safe RET" thunks
on every kernel entry and return.

#### Select-only, scale 100

| clients | cores | mitigations | tuned Linux TPS | Junction TPS | Junction ÷ Linux | Linux p99 ms | Junction p99 ms |
|---|---|---|---|---|---|---|---|
| 1 | 8 | on | 18,556 | 20,773 | **1.12×** | 0.07 | 0.06 |
| 1 | 8 | off | 22,090 | 23,680 | **1.07×** | 0.06 | 0.05 |
| 1 | 8 + HT | on | 19,206 | 21,620 | **1.13×** | 0.07 | 0.06 |
| 1 | 8 + HT | off | 22,137 | 23,322 | **1.05×** | 0.05 | 0.05 |
| 16 | 8 | on | 158,369 | 206,925 | **1.31×** | 0.22 | 0.12 |
| 16 | 8 | off | 197,816 | 204,267 | **1.03×** | 0.16 | 0.12 |
| 16 | 8 + HT | on | 164,937 | 202,024 | **1.22×** | 0.18 | 0.13 |
| 16 | 8 + HT | off | 221,210 | 205,479 | **0.93×** | 0.14 | 0.12 |
| 64 | 8 | on | 188,478 | 219,934 | **1.17×** | 0.61 | 0.44 |
| 64 | 8 | off | 272,042 | 224,361 | **0.82×** | 0.42 | 0.45 |
| 64 | 8 + HT | on | 244,712 | 351,002 | **1.43×** | 0.56 | 0.34 |
| 64 | 8 + HT | off | 372,091 | 357,788 | **0.96×** | 0.37 | 0.32 |
| 256 | 8 | on | 191,346 | 212,850 | **1.11×** | 2.40 | 1.58 |
| 256 | 8 | off | 260,708 | 215,408 | **0.83×** | 1.66 | 1.50 |
| 256 | 8 + HT | on | 244,414 | 354,462 | **1.45×** | 1.96 | 1.32 |
| 256 | 8 + HT | off | 415,681 | 350,991 | **0.84×** | 1.16 | 1.34 |

#### TPC-B, scale 100, synchronous_commit=on

| clients | cores | mitigations | tuned Linux TPS | Junction TPS | Junction ÷ Linux | Linux p99 ms | Junction p99 ms |
|---|---|---|---|---|---|---|---|
| 1 | 8 | on | 2,206 | 2,447 | **1.11×** | 0.51 | 0.46 |
| 1 | 8 | off | 2,547 | 2,704 | **1.06×** | 0.44 | 0.42 |
| 1 | 8 + HT | on | 2,185 | 2,443 | **1.12×** | 0.50 | 0.45 |
| 1 | 8 + HT | off | 2,549 | 2,671 | **1.05×** | 0.44 | 0.42 |
| 16 | 8 | on | 17,302 | 23,131 | **1.34×** | 1.60 | 1.01 |
| 16 | 8 | off | 20,975 | 24,015 | **1.14×** | 1.33 | 0.98 |
| 16 | 8 + HT | on | 19,231 | 22,771 | **1.18×** | 1.34 | 1.00 |
| 16 | 8 + HT | off | 24,605 | 23,839 | **0.97×** | 1.04 | 0.96 |
| 64 | 8 | on | 21,669 | 26,745 | **1.23×** | 6.04 | 5.04 |
| 64 | 8 | off | 27,923 | 27,637 | **0.99×** | 4.64 | 4.80 |
| 64 | 8 + HT | on | 27,990 | 42,110 | **1.50×** | 4.76 | 2.75 |
| 64 | 8 + HT | off | 37,690 | 43,451 | **1.15×** | 3.68 | 2.71 |
| 256 | 8 | on | 17,351 | 20,791 | **1.20×** | 65.89 | 56.17 |
| 256 | 8 | off | 21,916 | 21,396 | **0.98×** | 51.85 | 49.80 |
| 256 | 8 + HT | on | 24,378 | 34,555 | **1.42×** | 53.07 | 39.13 |
| 256 | 8 + HT | off | 33,303 | 35,459 | **1.06×** | 42.43 | 37.10 |

What this shows:

- **With the mitigations on, Junction beats tuned Linux everywhere**:
  1.11–1.34× on 8 cores and up to 1.45× (select) and 1.50× (TPC-B) with
  hyperthreads, with lower p99 at every load.
- **Turning the mitigations off makes Linux up to 45% faster and leaves
  Junction almost unchanged** (select at 64 clients: Linux 188k → 272k,
  Junction 220k → 224k). Junction barely enters the kernel, so it barely
  pays for the mitigations. Most of its lead over tuned Linux was that cost.
- **With the mitigations off**:
  - Select-only, saturated: **Linux wins**, by 17–18% on 8 cores and 4–16%
    with hyperthreads.
  - TPC-B: a tie on 8 cores; Junction still wins with hyperthreads
    (1.15× at 64 clients, 1.06× at 256).
  - Light load (1 client): Junction keeps a 5–7% lead with equal or lower
    p99.
- **Junction scales well with hyperthreads (220k → 358k) but not with load
  on 7 cores**: it reaches ~205k at 16 clients and only ~225k at 64, while
  Linux keeps climbing. Its per-transaction cost does not fall with more
  concurrency the way Linux's does. Explaining this is step 1 of
  `docs/junction-perf-plan.md` (cache locality of migrating uThreads).

Which baseline is "right" depends on the deployment: most production Linux
servers run with mitigations on, but a database host that runs no untrusted
code can turn them off. Both are reported.
