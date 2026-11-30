# Making PostgreSQL faster on Junction than on tuned Linux

Written 2026-11-29, after the week 3 measurements (`docs/results.md`). Goal:
beat a *tuned* Linux baseline (8 NIC queues with interrupts pinned to the
server cores, huge pages, and `mitigations=off`), not the default one.

Where it stands (`docs/results.md`, "Against tuned Linux"; select-only, 64
clients, 8 cores): with mitigations on, Junction (fixed core layout) 220k vs.
tuned Linux 188k TPS, 1.17×. With `mitigations=off` Linux rises to 272k and
Junction stays at 224k: **0.82×**. TPC-B ties on 8 cores; with hyperthreads
Junction still wins TPC-B (1.15×) and loses select (0.84–0.96×). Socket busy
polling makes Linux worse with 64 backends on 8 cores, so it is off.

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
   across the board. Step 0 (below) traced this to branch mispredictions,
   not data caches.
3. **Core layout was costing ~15%.** iokerneld took core 0 (idle control
   thread) and core 1 (dataplane), leaving Postgres 6 of 8 cores. With
   `IOK_SIBLING=16` both iokernel threads share core 0 and the runtime gets
   7: select at 64 clients went from 190k to 225k TPS (1.37× untuned Linux).
   Done in `server.sh`; the tuned comparison is measuring it properly.

### Step 0 result: it is branch prediction, not data caches

Measured with `mitigations=off`, same Postgres binary (EXEC_BACKEND) and
SysV shared memory on both sides, select-only (data in
`experiments/postgres/results/step0/`, scripts `cache_matrix.sh`,
`cache_stat.sh`, `caladan_stats.py`, `cache_analyze.py`).

**The data-cache hypothesis is wrong.** Per transaction on the server cores
at 64 clients, Junction has *fewer* L2 misses (3.8k vs. 8.4k), DRAM fills
(25 vs. 31) and dTLB misses (375 vs. 604) than Linux. Caladan's counters show
no work stealing and no "remote" runs, and the kthreads spend 99.5% of their
cycles running uThreads (0.5% in the scheduler). The L3 test (2 cores
sharing an L3 vs. 2 cores in different L3s) costs Junction 14% and Linux
5%: some locality effect, but small.

**What differs is the front end.** User-mode counters, per transaction:

| | Linux | Junction | |
|---|---|---|---|
| Instructions | 44.3k | 47.5k | 1.07× |
| Cycles | 59.7k | 100.5k | 1.68× |
| Branch mispredictions | 130 (1.5%) | 935 (10.4%) | **7.2×** |
| Instruction fetches | 11.9k | 33.0k | 2.8× (wrong-path refetch) |
| L1i misses | 558 | 998 | 1.8× |
| iTLB misses (L2 hit) | 173 | 329 | 1.9× |

At ~20–30 cycles each, the extra ~800 mispredictions plus the wrong-path
fetches account for most of the 41k-cycle gap. Every Postgres function is
uniformly slower; there is no hot spot.

**Why.** On Linux every backend runs Postgres at the *same* virtual
addresses (EXEC_BACKEND turns off ASLR so shared memory attaches at the same
address, and fork inherits the layout), so all backends share the branch
predictor's and iTLB's training. In Junction's single address space each
uProc gets its own 64 GB region and its own copy of the code mappings:
concurrent backends' `postgres` text is at `0x4f9df1da8000`,
`0x4f8df1da8000`, `0x4f7df1da8000`, … (exactly 2^36 apart, low 36 bits
identical, so Zen 2's predictor evidently uses the upper bits too). Each
copy has to be trained separately.

It only hurts when a core runs many different backends:

| Clients | Linux mispredictions/txn | Junction mispredictions/txn |
|---|---|---|
| 1 | 149 | 96 |
| 7 (7 Junction kthreads) | 143 | 709 |
| 64 | 126 | 940 |

With one backend Junction predicts better than Linux. The rise comes from
the number of distinct backends each core runs, not from migration (see
step 1 results below: at 64 clients no uThread changes core; each core runs
~9 backends, each with its own copy of the code to train).

## Plan

### 0. Measure first — done (see "Step 0 result" above)

### 1. Results so far (2026-11-30): affinity alone can't fix it

**Backends don't migrate at 64 clients.** Caladan's `remote_runs` (a uThread
running on a different core than last time) is 0 at 64 clients; each core
simply has to run ~9 backends.

**Mispredictions grow with the number of backend copies on a core.** One
Junction kthread on one core, Linux on one core, select-only:

| Backends on the core | Linux misp/txn | Junction misp/txn | Junction kcyc/txn |
|---|---|---|---|
| 1 | 156 | 77 | 50 |
| 2 | 134 | 355 | 65 |
| 3 | 122 | 559 | 75 |
| 4 | 107 | 744 | 84 |
| 8 | 137 | 942 | 95 |
| 16 | 95 | 977 | 97 |

Flat on Linux (one shared copy of the code); rising and saturating near 8
copies on Junction. Even two copies on a core cost 30% more cycles.

**No address placement makes copies share predictor state.**
`experiments/postgres/btb_alias.c` copies one branchy function to two
addresses 2^k apart and calls them alternately (node1, same CPU):

| Conditional branches | One copy | Two copies, k = 20 … 45 |
|---|---|---|
| ~1k | 0.02% mispredicted | 1.2–4.5% |
| ~4k | 5.8% | 20.6–25.8% |
| ~8k | 22.2% | 27.9–29.7% |

Zen 2 tells the copies apart at every spacing up to bit 45, so spacing
Junction's uProc regions differently can't help.

### 1a. Fewer backend copies per core — measured, not enough

`pool_matrix.sh` (data: `experiments/postgres/results/pool/pool.csv`):
64 pgbench clients through `pgbouncer_pool.sh` (one pgbouncer process per
server core, transaction pooling) on node1, select-only, `mitigations=off`,
median of 2 runs:

| Server backends | Linux TPS | Linux misp/txn | Junction TPS | Junction misp/txn |
|---|---|---|---|---|
| direct (64) | 263k | 110 | 225k | 944 |
| 8 / 7 | 73k | 200 | 69k | 826 |
| 16 / 14 | 114k | 198 | 119k | 906 |
| 32 / 28 | 148k | 164 | 160k | 946 |
| 64 / 56 | 175k | 157 | 193k | 946 |

- The pooler costs both systems more than it saves: even with as many
  backends as clients, Linux drops from 263k to 175k and Junction from
  225k to 193k. Small pools leave the cores waiting on the network (each
  backend does ~10k transactions/s, ~100 µs per round trip through
  pgbouncer).
- Junction's mispredictions don't fall with fewer backends: ~825/txn even
  with 7 backends for 7 kthreads, because each kthread still runs several of
  them over time. With perfect affinity, keeping the cores busy still needs
  ~4 backends per core (~744/txn on the one-core curve, against ~940 now):
  a modest gain, not the gap.
- Pooled TPC-B below 64 backends stalled at ~0 TPS in every run: a setup
  problem (likely pgbouncer prepared statements with pgbench's
  multi-statement transactions), not a result. Not diagnosed; excluded.

Conclusion: pooling and affinity can't remove the predictor penalty, because
a busy core needs several backends. Junction beats Linux by up to 10% at
28–56 pooled backends, but in a configuration slower than direct for both.
**The structural fix (1b) is what would let Junction beat tuned Linux on
read-heavy work.** Backend/kthread affinity is still worth a small gain and
is a prerequisite for anything that relies on one backend per core.

### 1b. Make backends share code (research)

The other factor, now known to need truly identical code addresses:

- **Share one code mapping across uProcs of the same binary**, with
  per-process data reached through a per-uProc base (TLS). Code reaches its
  data PC-relatively, so Postgres's globals would have to become thread-local
  first, as in the PostgreSQL multithreading work. At that point backends
  could also simply be threads in one uProc.
- **Per-uProc page tables** (e.g. Junction's KVM guest-mode work,
  `docs/kvm-fork-plan.md`) so every uProc maps its code at the same address.
  Needs cheap address-space switches (PCID/ASIDs); this Zen 2 has no PCID.
- **2 MB pages for code** cut the extra iTLB misses (1.9×) but not the
  mispredictions.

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

1b → 2/3 → 4. The branch predictor gap (~40k cycles per transaction) is
worth more than all the syscall work put together, and 1a showed pooling and
affinity can't close it; 1b (backends sharing one copy of the code) can.
