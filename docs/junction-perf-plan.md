# Making PostgreSQL faster on Junction than on tuned Linux

Written 2026-11-29, after the week 3 measurements (`docs/results.md`). Goal:
beat a *tuned* Linux baseline (8 NIC queues with interrupts pinned to the
server cores, huge pages, and `mitigations=off`), not the default one.

Where it stands (quick 15–20 s runs, select-only, 64 clients; the full
tuned comparison is running): tuned Linux 189k TPS (untuned 169k);
socket busy polling makes Linux *worse* with 64 backends on 8 cores (137k),
so it is off. Junction with the fixed core layout: 225k, **~1.19× tuned
Linux** before `mitigations=off` and before any of the work below.

## What the profiles say

Select-only, 64 clients, 8 server cores (`results/week3/profiles`):

| Per transaction | Linux EXEC_BACKEND | Junction DirectPath |
|---|---|---|
| Instructions | 46k user + 47k kernel | 89k (all user) |
| Cycles | 161k | 122k |
| Postgres + libc code | ~54k cycles | ~104k cycles |
| Junction syscall layer (`DoPoll`, TCP read/write, entry, park/switch) | – | ~4% of app-core samples |

Three conclusions:

1. **The syscall layer is already cheap.** Linux spends ~60% of its cycles
   in the kernel; Junction's replacements (`DoPoll`, `TCPSocket::ReadFrom`,
   `tcp_*`, `junction_fncall_enter`, `thread_park_and_unlock_np`) are a few
   percent. Rewriting syscalls will not give a large win by itself.
2. **Postgres's own code runs 1.5–2× more cycles per transaction under
   Junction.** Same code, same work: `PostgresMain` 2.4k vs. 1.3k cycles,
   `_bt_compare` 2.2k vs. 1.4k, `hash_seq_search` 0.8k vs. 0.3k, and so on
   across the board. That points at the memory system, not at Junction code.
3. **Core layout was costing ~15%.** iokerneld took core 0 (idle control
   thread) and core 1 (dataplane), leaving Postgres 6 of 8 cores. With
   `IOK_SIBLING=16` both iokernel threads share core 0 and the runtime gets
   7: select at 64 clients went from 190k to 225k TPS (1.37× untuned Linux).
   Done in `server.sh`; the tuned comparison is measuring it properly.

### Leading hypothesis for (2): uThreads migrate and lose their caches

- node0's EPYC 7302P has one 16 MB L3 per **two** cores (0-1, 2-3, 4-5,
  6-7, plus their hyperthreads). Server cores 0–7 span four L3 domains.
- Caladan's scheduler (`lib/caladan/runtime/sched.c`, `schedule()`): an
  idle kthread steals from its hyperthread sibling, then from **every other
  kthread in random order** (`steal_work`). Nothing considers L3 domains. A
  woken uThread goes onto the runqueue of the kthread that woke it,
  usually the one that processed its packet, not where it last ran.
- A Postgres backend's private working set (catalog/relation caches,
  memory contexts, plan state, the upper index pages it just read) stays in
  the L2/L3 of the core it ran on. Linux keeps a process on its core
  (wake-affine, cache-hot checks); Caladan doesn't, so with 64 backends on
  7 kthreads a backend often resumes on a core in another L3 domain.

Not yet measured — step 0 below checks it before any code changes.

## Plan

### 0. Measure first (½ day)

- `perf stat` per transaction on jdp vs. lexec at 64 clients: L2 misses,
  L3 misses (`l2_cache_req_stat.*`, `l3_comb_clstr_state.request_miss` or
  `cache-misses`), dTLB misses, plus IPC per binary.
- Caladan runtime counters (`STAT(...)` in `sched.c`: reschedules, steals,
  softirqs local vs. stolen, park/unpark): expose through Junction's
  control server (`GetStatsRequest` is a TODO in `control_request.fbs`) or
  print at exit.
- Quick A/B that needs no new code: Junction with 2 kthreads on one L3 pair
  vs. 2 kthreads on two different pairs, same clients. If the hypothesis
  holds, the same-pair run has far lower Postgres cycles per transaction.

Decision: if L2/L3 misses per transaction are ≥1.5× Linux's and the A/B
shows it, do step 1. If not, profile Postgres functions with `perf
annotate` / `perf mem` on both systems to find what else differs.

### 1. Cache-aware scheduling in the Caladan runtime (1 week; largest expected win)

- **L3-aware stealing**: in `schedule()`, after the hyperthread sibling,
  steal only from kthreads on cores sharing the L3
  (`/sys/.../cache/index3/shared_cpu_list`, read at init next to the
  `sibling_core` map); fall back to other domains only after polling those
  for a while (e.g. `RUNTIME_SCHED_MIN_POLL_US`), so a domain with real
  backlog still gets help.
- **Wake affinity**: remember each uThread's last kthread; on wake-up, queue
  it there if that kthread is running and not overloaded, instead of on the
  waker's queue.
- **Flow/kthread co-location**: with DirectPath flow steering each TCP flow
  is processed by one kthread. Wake the backend on that kthread so its
  packets and its code share caches.
- Make each a runtime config option so it can be A/B'd and upstreamed
  without changing behaviour for other apps.
- Expected: Postgres cycles per transaction move toward Linux's ~54k. That
  would leave Junction's per-transaction cost well under Linux's, a
  potentially larger gain than the 1.16–1.37× so far.

### 2. Low-load latency and the 4-client dip (2 days)

- At 4 clients Junction is 6–14% slower. Try `runtime_spinning_kthreads`
  (1–2), and measure park/unpark cost (`ksched_mwait_on_addr`,
  `thread_park_and_unlock_np`).
- Watch for the cost: spinning kthreads burn cores at idle, which the
  fairness rules must count.

### 3. Syscall paths Postgres uses (3–4 days, a few % each)

Junction implements every syscall Postgres needs except `mremap`. Targets,
in order of measured cost:

| Path | Today | Change |
|---|---|---|
| `poll` (`junction/fs/poll.cc`, `DoPoll`, ~1k cycles/txn) | Fast path when ready; blocking path allocates a `std::vector<Poller>`, attaches/detaches per fd every call | Fixed small inline array for ≤ 4 fds; and test Postgres with `WAIT_USE_EPOLL` (Junction has epoll; poll was a bring-up choice), which keeps registrations between waits |
| Latch wake-ups (`kill` → `Process::Signal`, `junction/kernel/signal.cc`) | Full signal emulation per wake-up | Profile TPC-B for its cost first; if large, a Junction fast path for `SIGURG` to a process whose handler only sets a latch flag (direct uThread wake) |
| `mremap` | Not implemented (glibc falls back to malloc+copy for large `realloc`) | Implement in-place grow/move in `MemoryMap` |
| TCP send/recv (`junction/net`, Caladan `tcp_*`) | A few % | Look at copies on the receive path after steps 0–1 |

### 4. Connection setup (RQ3) (1 week, only if churn without a pooler matters)

- Junction spawns serialise on the shared host `mmap_lock`: page faults and
  mapping (`__handle_mm_fault`, `filemap_map_pages`, `zap_pte_range`,
  `clear_page`, `mmap`/`munmap` ≈ 15% of samples) and lock spinning
  (`rwsem_*`, `osq_lock` ≈ 8%), with cores left idle.
- Options: pre-fault the Postgres image with one large `MAP_POPULATE`
  mapping per uProc instead of demand faults; cache the parsed ELF in
  `junction/kernel/elf.cc`; reuse an exited uProc's address range instead of
  unmapping it (avoids the `munmap` storm at exit).
- pgbouncer already hides this completely, so it is lower priority.

### 5. Validation for every change

- Junction tests (`scripts/test.sh --no-uintr`, 38/38) and Postgres
  `make installcheck` (220/220) on J-dp.
- A/B with `PLAN=tuned` (select and TPC-B at 1/16/64/256 clients, 3 runs),
  same 8 physical cores, against the tuned Linux numbers.

## Order

0 → 1 → 2/3 → 4. Steps 0 and 1 decide most of the outcome: if cache
locality is the cause, fixing it is worth more than all syscall work put
together.
