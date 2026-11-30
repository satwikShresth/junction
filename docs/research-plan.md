# Research plan: a multi-process database on a kernel-bypass library OS

Written 2026-11-29. Builds on `docs/postgres-roadmap.md` (PostgreSQL in
EXEC_BACKEND mode already runs on Junction) and `docs/kvm-fork-plan.md`.

## Testbed (CloudLab experiment `junction-pg`, Utah)

| | node0 — server | node1 — client |
|---|---|---|
| SSH | `satwik@amd111.utah.cloudlab.us` | `satwik@amd114.utah.cloudlab.us` |
| Type | c6525-100g | c6525-100g |
| CPU | EPYC 7302P, 16 cores / 32 threads, 1 NUMA node | same |
| RAM | 125 GB | same |
| NIC | ConnectX-5 (mlx5); experiment link `enp65s0f0np0` = PCI `41:00.0` | same |
| Experiment IP | 10.10.1.1 | 10.10.1.2 |
| Disk | 2 × 480 GB SATA SSD, **no NVMe** | same |
| Virtualization | SVM, NPT, AVIC; no PCID; no UIPI (AMD) | same |

State as of today: the profile's setup ran, but **the Junction build failed on
both nodes** (Rust was installed for `geniuser`, not `satwik`), and the nodes
cloned upstream `main`, not this branch with the SysV shm and PostgreSQL work.

## Research question

Junction's paper reports 1.6–7× gains for network-bound, single-process
servers. Its design gives up `fork()` and isolation between processes in
one instance. **Does that design still pay off for a real multi-process
database, and where exactly do the gains go?**

Three sub-questions, each answered by a measurement:

- **RQ1. Throughput and tail latency.** How do PostgreSQL's throughput and
  p99 latency on Junction (DirectPath NIC) compare to Linux, for read-only
  (network- and syscall-bound) and write (WAL-bound) workloads?
- **RQ2. Where the time goes.** What share of PostgreSQL's time on Linux is
  kernel time, by syscall class (network, poll/latch, file I/O, IPC)? How
  much of each does Junction remove? Does a simple Amdahl model built from
  native profiles predict the measured speedup?
- **RQ3. The cost of being fork-free.** EXEC_BACKEND (exec instead of fork
  per connection) is the price of Junction's single address space. How much
  does it cost per connection on Linux and on Junction, and does a pooler
  (pgbouncer) hide it?

Stretch (only if RQ1–RQ3 are done early): **RQ4.** Can a KVM guest-mode
Junction give real copy-on-write `fork()`, and what does it cost per fork
and per forwarded host call? (`junction/kvm`, `docs/kvm-fork-plan.md` M1–M3.)

Expected contribution: the first evaluation of a multi-process, stateful
server on Junction; a breakdown of which kernel costs a libOS removes for a
database; and the set of kernel features (SysV shm, restartable waits,
socket options, wait status) a libOS needs to run one.

## Systems compared

| ID | Server on node0 | Why |
|---|---|---|
| L-fork | Linux, stock PostgreSQL 16 (fork) | The real baseline |
| L-exec | Linux, PostgreSQL 16 EXEC_BACKEND + posix_spawn patch | Separates the EXEC_BACKEND cost from Junction (RQ3) |
| J-tap | Junction, EXEC_BACKEND, TUN/TAP | Already measured; shows what DirectPath buys |
| J-dp | Junction, EXEC_BACKEND, DirectPath on the ConnectX-5 | The main configuration |

The same PostgreSQL binary for L-exec, J-tap and J-dp. pgbench always runs
on node1 over the 100 GbE link.

**Fairness rule:** give every system the same number of cores. Junction
also needs a dedicated iokernel core; count it against Junction (for
example Linux pinned to 8 cores with `taskset`, Junction with 7 kthreads +
1 iokernel core). Report one extra run with Junction at 8 kthreads + 1 so
readers can see both views.

## Workloads and parameters

| Workload | pgbench options | Stresses |
|---|---|---|
| Select-only | `-S -M prepared` | Network, syscalls, latches |
| TPC-B | default script, `-M prepared` | WAL, locks, fsync |
| Connection churn | `-S -C` | exec/fork per connection (RQ3) |
| Churn through a pooler | `-S -C` against pgbouncer on node0 | Whether pooling hides RQ3 |

- Clients: 1, 4, 16, 64, 128, 256 (`-j` = min(clients, 16)).
- Scale: 100 (fits in `shared_buffers = 8GB`) and 1000 (does not fit; tests the file path).
- Storage: the disks are SATA SSDs, so TPC-B would only measure fsync.
  Run writes three ways: `PGDATA` on tmpfs; SSD with `synchronous_commit = off`;
  SSD with `synchronous_commit = on` (shows the fsync ceiling).
- Each point: 60 s, 3 runs after a 30 s warmup; report median and min/max.
  Latency from `pgbench -l --aggregate-interval` (p50, p99, p99.9).
- Fixed config for every system: the `postgresql.conf` in
  `postgres-roadmap.md` Phase 2, plus `shared_buffers = 8GB`, `max_connections = 300`.

## Methodology for RQ2

1. On L-fork and L-exec, run `perf stat -a` (user vs. kernel cycles) and
   `perf trace -s` or `bpftrace` syscall counts during select-only and
   TPC-B. Group syscalls into network / poll and latch / file I/O / IPC /
   other, with time per group.
2. Predict a Junction speedup: remove the network and poll time (handled in
   user space), keep file I/O time (still goes to the host). Speedup ≈
   1 / (1 − removed fraction).
3. On Junction, count syscalls per transaction with Junction's syscall
   tracing / runtime counters, and `perf` the host to see what still
   reaches Linux (file I/O through `ksys_*`).
4. Compare predicted vs. measured speedup for each workload. Explain any gap
   (for example, iokernel core, Caladan TCP stack costs, lock contention).

## Timeline

Week numbers assume we start the week of 2026-11-30. Shift if the course
deadline is different.

### Week 1 — Testbed and correctness
- [x] Fix the build on both nodes: install Rust for `satwik`, `git config
      --global --add safe.directory /local/junction`, sync this branch
      (`postgres-exec-backend`) to `/local/junction`, `scripts/build.sh -w`.
- [x] Fix the CloudLab profile so a new experiment builds on its own
      (Rust for the right user, this branch, `-w`). Commit `cloudlab/`.
      Profile edited; still to push to the `cloudlab-profile` repo, and the
      branch must be on GitHub for its defaults to work.
- [x] Build L-fork and EXEC_BACKEND PostgreSQL (`experiments/postgres/build_pg.sh`).
- [x] Bring up J-tap on node0 again and reproduce the old numbers locally.
- [x] Route node1 → Junction (`ip route add 192.168.127.0/24 via 10.10.1.1`
      on node1, IP forwarding on node0) and run pgbench from node1.
- [x] Correctness: `make installcheck` against J-tap vs. L-exec; record the diff.
      L-exec 220/220, J-tap 216/220 (FTZ/DAZ MXCSR, `readdir` without
      `.`/`..`, `sync_file_range`). Details in `postgres-roadmap.md`.
- [x] Fix the MXCSR and `readdir` bugs in Junction, add `sync_file_range`,
      rerun the suite to 220/220. Done; Junction's own tests 38/38.

### Week 2 — DirectPath and baselines
- [x] Reserve hugepages, run iokerneld in DirectPath mode on `41:00.0`
      (mlx5), and get J-dp serving pgbench from node1. Worked with flow
      steering (`enable_directpath fs`); no mlx5 trouble.
- [x] Write one driver script (`experiments/postgres/bench.sh`) that runs
      the whole matrix for one system and writes CSV (system, workload,
      clients, scale, storage, run, tps, p50, p99, p99.9). Plus `server.sh`
      (start/stop any system on node0), `run_matrix.sh` (drives both nodes),
      `profile.sh`/`profile_matrix.sh` (RQ2), `summarize.py`,
      `analyze_rq2.py`.
- [x] Run the full matrix on L-fork and L-exec. Collect the RQ2 profiles.
      Also ran it on J-dp (planned for week 3). Results and the five
      measurement bugs fixed on the way (no-op `fsync` on Junction,
      RLIMIT_NOFILE, page-cache writeback, `shm_rmid_forced`, client port
      exhaustion): `docs/results.md`.

### Week 3 — Junction measurements and analysis
- [x] Run the matrix on J-dp (done in week 2). Select-only on J-tap
      (~0.6× L-exec).
- [x] RQ2 counts on Junction, predicted vs. measured table. The planned
      "remove kernel time" model predicts 2.3–2.5× against 1.09–1.16×
      measured; per-transaction cycle/instruction accounting explains the
      gap (same instructions, user-mode IPC, fewer cycles available).
- [x] RQ3: connection setup time and churn TPS for all four systems, with and
      without pgbouncer. L-fork, L-exec, J-dp (J-tap skipped: its packet
      path is the bottleneck). Junction spawn serialises on the shared host
      `mmap_lock`; pgbouncer hides it completely.
- [x] Fix any Junction bug that blocks a measurement (likely candidates:
      `sync_file_range`, clean shutdown on SIGINT, `WIFSIGNALED` wait status).
      All three done: `sync_file_range` (week 1); `waitpid` reports signal
      deaths (`experiments/postgres/wait_test.c` matches Linux); host
      SIGINT/SIGTERM to `junction_run` reach the init process, so
      `server.sh stop` is a Postgres fast shutdown (0.7 s) instead of a kill.

### Week 4 — Write-up
- [ ] Plots: TPS vs. clients (per workload), p99 vs. load, kernel-time
      breakdown stacked bars, predicted vs. measured speedup, connection cost.
- [ ] Report (~8 pages): motivation, Junction background, what it took to run
      PostgreSQL (kernel features table), evaluation (RQ1–RQ3), limitations,
      related work.
- [ ] Clean up the branch; turn the generic fixes into upstreamable commits.

### Stretch — RQ4 (KVM fork)
Only after week 3 is done. Wire `kvm::EnterGuest()` into `junction_run`
with one kthread (M1), then COW fork for a single-threaded C test (M3).
Measure fork latency vs. Linux and the cost of each forwarded host call.

## Risks and fallbacks

| Risk | Fallback |
|---|---|
| DirectPath on mlx5 does not come up | Report J-tap vs. Linux and make RQ2 a projection; still a valid result |
| Junction bug under high client counts | Cap the client sweep where it is stable; report the bug |
| Results noisy | Pin cores, disable turbo/C-states (`cpupower`), 3+ runs, report spread |
| Nodes expire | Extend the reservation early; keep everything in scripts so a new experiment rebuilds in under an hour |
| fsync dominates writes | That is why tmpfs and `synchronous_commit = off` are in the matrix |

## Threats to validity

- EXEC_BACKEND is not how PostgreSQL runs on Linux in production; L-exec
  separates that cost but L-fork is the honest baseline.
- `WRITEABLE_LINUX_FS` widens Junction's seccomp filter, so J-dp has
  weaker isolation than the paper's threat model. State this.
- One server and one client machine, no NVMe: the absolute numbers are
  specific to this hardware; the breakdown (RQ2) should carry over.
- No UIPI on AMD: Junction falls back to signals for preemption. The paper
  says this matters little for typical apps, but say it.

## Deliverables

1. Scripts that rebuild the testbed and run every experiment (`cloudlab/`, `experiments/postgres/`).
2. CSV results and plotting scripts.
3. The report, with the kernel-features table and the RQ1–RQ3 evaluation.
4. Junction patches: SysV shm, restartable waits, socket options, getrusage, stat owner, plus anything found in weeks 1–3.
