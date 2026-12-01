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

#### 1b prototype results (2026-11-30): the cause is confirmed, sharing code fixes it

**Causal test on Linux** (`aslr_matrix.sh`, `keep_aslr.c`; data:
`results/prototype1b/aslr.csv`). Same EXEC_BACKEND binary, select-only,
`mitigations=off`, tuned NIC. The only change: an `LD_PRELOAD` shim keeps ASLR
on, so each backend gets its own addresses (checked in `/proc/PID/maps` for
every run). Mean of 2 runs; the Junction column is the one-core table above,
and at 64 clients the step 0 profile (7 runtime cores).

| Cores, clients | Same: TPS | Distinct: TPS | Same: misp/txn | Distinct: misp/txn | Junction: misp/txn |
|---|---|---|---|---|---|
| 1, 1 | 19.7k | 19.7k | 160 | 152 | 77 |
| 1, 2 | 29.3k | 23.7k | 143 | 443 | 355 |
| 1, 4 | 30.0k | 19.9k | 138 | 865 | 744 |
| 1, 8 | 29.2k | 19.0k | 141 | 986 | 942 |
| 1, 16 | 31.5k | 18.9k | 127 | 1008 | 977 |
| 8, 64 | 222k | 144k | 134 | 975 | 935 |

Instructions per transaction are unchanged (~44.5k). At 64 clients cycles per
transaction go from 60k to 107k (Junction: 100k). Distinct addresses alone
reproduce Junction's penalty. ASLR moves data, stack and library addresses
as well as code, so this test alone doesn't single out code; the next one and
`btb_alias` do.

**Shared code in Junction** (`shared_code.c`, `shared_code_run.sh`; data:
`results/prototype1b/shared_code.csv`). N uProcs on one kthread alternate
(`sched_yield` after every call) in a generated branchy function, using either
the copy in their own image or one copy shared by all. Its state is
thread-local, reached through `%fs`, so it stays per-uProc; each uProc checks
its final state against its own seed, and all checks passed. No Junction
change was needed. Mean of 2 runs, per call:

| Branches | uProcs | Private: misp | Shared: misp | Private: kcycles | Shared: kcycles |
|---|---|---|---|---|---|
| 1024 | 1 | 1 | 0 | 5.2 | 5.2 |
| 1024 | 2 | 40 | 5 | 6.6 | 5.4 |
| 1024 | 4 | 200 | 6 | 11.8 | 5.9 |
| 1024 | 8 | 401 | 8 | 18.5 | 5.5 |
| 1024 | 16 | 464 | 7 | 20.3 | 5.6 |
| 4096 | 1 | 420 | 284 | 34.1 | 28.3 |
| 4096 | 2 | 1423 | 227 | 67.9 | 27.5 |
| 4096 | 4 | 1752 | 152 | 76.2 | 26.0 |
| 4096 | 8 | 1892 | 94 | 79.9 | 24.4 |
| 4096 | 16 | 1967 | 64 | 82.0 | 23.8 |

Private copies degrade as uProcs are added; a shared copy doesn't.
(With one uProc and 4k branches the two modes already differ, 34k vs 28k
cycles. The cause wasn't checked; code placement is one possibility.
Compare the trend with uProc count, not that one point.)

**What this does not show.** The function is synthetic: no library calls, no
pointers to globals, one thread per uProc. It shows the mechanism, not a
Postgres speedup. As an untested upper bound, Junction's 100k cycles per
select falling to Linux's ~54–60k would be up to ~1.7–1.9× if nothing else
became the limit; iokerneld or the NIC path could be.

**What Postgres needs** (~1,900 writable symbols, ~450 KB of data):
1. Globals in thread-local storage, through a build-time tool: accesses become
   `%fs:sym@tpoff`, and `lea sym(%rip)` becomes a load of the thread pointer
   plus an offset. It must leave read-only data alone.
2. A per-process fix-up for initialised pointers to those globals (e.g. the
   GUC tables): a TLS image can't hold such addresses at link time.
3. A plan for the GOT. Shared code reaches it PC-relatively, but its entries
   point to each uProc's own libc. libc also keeps private copies (and their
   mispredictions) unless its globals are handled too.
4. Junction's ELF loader mapping one shared copy of text and read-only data
   per binary, reference-counted so one uProc's exit doesn't unmap it.

#### 1b build tool (2026-11-30): pointers and libc calls work in a small program

`experiments/shtext/` has the tool (`shtext.py`), its startup runtime
(`shtext_rt.c`) and a 6-file test program. The tool rewrites GCC's assembly
output, so the C source doesn't change:

- **Globals:** writable data, and constants that contain pointers, move to
  thread-local storage (`%fs:sym@tpoff`).
- **Pointers in initialised data** (item 2 above): zeroed in the TLS image and
  listed in section `shfix`; the runtime fills them in when a process starts.
  App function pointers point into the shared copy.
- **libc** (item 3): shared code uses no GOT or PLT. Each external function or
  variable has a TLS slot holding its address in this process. libc itself
  isn't shared, so each uProc still runs its own copy.
- **Sharing:** a stand-in for the Junction loader (item 4, not started). The
  first process copies its read-only segments and passes the address to its
  descendants in the environment. It must outlive them.

The test covers pointers to globals, array elements, struct fields, and app
and libc functions; a jump table; function-pointer equality; `qsort` and
signal callbacks; `stdout`/`stderr`, `errno`, `malloc` and `setjmp`.

**Checks.** On Linux (`verify_linux.sh`), output matches plain GCC's at
`-O0` to `-O3`, running in place, from a copy, and from a copy with the
process's own rewritten code overwritten with `int3` ("poison"). Both controls
fail as they should: poisoning the code in use traps, and the relocation
checker rejects plain GCC objects. On Junction (`run_junction.sh`), all 60
runs match the plain Linux output. Every shared run has exactly one code
address across all uProcs, and runs with poison on.

**Measurements** (`results/prototype1b/shtext.csv`): one kthread, `-O2`, uProcs
alternating with `sched_yield`, mean of 2 runs, per call. *Plain* is ordinary
GCC; *private* is the rewritten build without sharing; *shared* is the
rewritten build with one copy.

| Branches | uProcs | misp: plain | private | shared | kcycles: plain | private | shared |
|---|---|---|---|---|---|---|---|
| 1024 | 1 | 1 | 0 | 0 | 5.2 | 5.2 | 5.2 |
| 1024 | 2 | 40 | 33 | 6 | 8.6 | 7.9 | 5.4 |
| 1024 | 4 | 229 | 230 | 6 | 12.7 | 12.6 | 5.4 |
| 1024 | 8 | 422 | 431 | 7 | 18.8 | 18.9 | 5.4 |
| 1024 | 16 | 469 | 475 | 6 | 20.5 | 20.6 | 5.4 |
| 4096 | 1 | 425 | 445 | 883 | 34.8 | 35.7 | 43.0 |
| 4096 | 2 | 1442 | 1455 | 724 | 68.0 | 68.6 | 39.2 |
| 4096 | 4 | 1835 | 1816 | 503 | 79.6 | 79.3 | 34.1 |
| 4096 | 8 | 1954 | 1933 | 361 | 84.0 | 83.5 | 30.5 |
| 4096 | 16 | 1990 | 1988 | 279 | 86.0 | 86.4 | 28.5 |

- **Sharing works on rewritten code.** At 8 uProcs, cycles fall 3.5× (1k
  branches) and 2.8× (4k) against plain.
- **One case is worse:** with 4k branches and one uProc, shared takes 43k
  cycles against 35k for plain, with twice the mispredictions. In the earlier
  hand-written test, shared was *faster* at that point. The cause isn't known;
  code placement is one possibility. With 2 or more uProcs sharing wins at
  every point.
- **Rewriting cost:** plain and private execute nearly the same number of
  instructions, and their cycles differ by under 1% with 1k branches and one
  uProc. Elsewhere they differ by up to ~8% in either direction. The hot
  function mostly updates globals directly, the cheapest case. Code that takes
  addresses of globals or calls libc often will cost more; not measured.

**Limits.**
- Globals become per-thread and only the main thread's are fixed up, so this
  suits single-threaded processes only.
- C only: no constructors (`.init_array`) and no `-g`; anything the rewriter
  doesn't recognise is an error. It needs every source file at once.
- Loadable modules weren't handled at this point (Postgres extensions such as
  `plpgsql` use the server's globals by name); see the next section.
- TLS size: all of Postgres's writable data and pointer-containing constants
  (~450 KB) become static TLS, allocated and fixed up at every backend start.
  The effect on connection setup isn't measured.
- The checker only looks at relocations in shared code and read-only data.

#### 1b on Postgres, unshared (2026-11-30): regression tests pass on Linux

The whole Postgres 16.15 server (EXEC_BACKEND, with the local
`postmaster.c` patch) now builds with the tool. It runs on Linux only; it has
**not** run on Junction or with code shared between backends.

**Build** (`experiments/shtext/pg/`). `shtext-cc` wraps GCC during a normal
build and saves each server file's assembly. `link.sh` rewrites every file in
the real `postgres` link together, checks the objects and links. `modules.sh`
rebuilds the loadable modules. Tree: `/data/src/postgres-shtext`; installs:
`/data/pg/shtext-plain` (ordinary) and `/data/pg/shtext` (rewritten).

- 813 server files, none rejected: 11,017 pointer fixups, 313 slots (280
  external). The checker finds no problems in ~219,000 relocations. The
  static TLS block is 0x6e9e0 bytes (~453 KB).
- The tool needed two additions: constants defined as offsets into others
  (`.set .LC30,.LC29+4`), and renaming `main` without touching strings. It
  also now handles conditional tail calls to external functions.

**Modules.** The server's 705 exported globals are now thread-local. Ordinary
modules would get a wrong address for them with no error from the dynamic
linker: `checkmod` finds 178 such references in the 75 unmodified modules.
`shtext.py module` instead gives each object its own pointer to each global,
set by a constructor. After rebuilding, `checkmod` finds no problems: 35 of 78
modules use server globals, through 187 references.

**Tests** (`pg/regress.sh`, Linux, no Postgres crashes logged):

| Suite | Plain | Rewritten | Rewritten, `SHTEXT=self` |
|---|---|---|---|
| Core (`installcheck`) | 220/220 | 220/220 | 220/220 |
| PL + contrib | 123/123 (see below) | 123/123 | not run |

- In the full plain PL + contrib run, `dblink` failed (122/123). It loads
  `regress.so` from the source tree, which had been rebuilt for the rewritten
  server. With an ordinary `regress.so`, `dblink` passes when run alone on
  plain; the full suite wasn't repeated.
- `SHTEXT=self` runs each process from its own separate copy of the code.
- **With poison on, `initdb` crashed** (fixed in the next section), in `pg_bindtextdomain`, which modules
  call from `_PG_init`. This fits a known gap: modules call server functions
  through their PLT, so they reach the server's *private* copy, not the shared
  one. Results are still right without poison, but that code isn't shared.
  Function addresses can also differ between server and modules, so comparing
  them could go wrong; no test caught this.

**Cost of rewriting** (`pg/overhead.sh`, `results/prototype1b/pg_overhead.csv`).
Linux, one server core, pgbench over a Unix socket, `mitigations=off`, mean of
3 runs, no sharing. Event counts are per transaction. *select* is 4 clients,
scale 10; *connect* opens a new connection for each transaction:

| Workload | Metric | Plain | Rewritten | Change |
|---|---|---|---|---|
| select | TPS | 45,818 | 43,826 | -4.3% |
| select | user instructions (k) | 44.3 | 45.2 | +2.0% |
| select | user cycles (k) | 43.7 | 46.2 | +5.7% |
| select | mispredictions | 53 | 53 | -0.6% |
| select | kernel cycles (k) | 28.1 | 28.8 | +2.6% |
| connect | TPS | 406 | 381 | -6.2% |
| connect | user instructions (k) | 4,296 | 4,499 | +4.7% |
| connect | user cycles (k) | 3,186 | 3,327 | +4.4% |
| connect | mispredictions | 23,896 | 24,863 | +4.0% |
| connect | kernel cycles (k) | 4,828 | 5,214 | +8.0% |

The comparison includes the flags the tool needs (e.g.
`-mno-direct-extern-access`), which the plain build doesn't use. So this is
the cost of the whole approach, not of the rewriting alone. The connection
cost should come from setting up the larger TLS block and the 11,017 fixups,
but that split isn't measured.

**What it means for 1b.** On Linux the select cost (~6% more user cycles) is
small next to the 78% extra cycles that separate addresses cause at 64
clients (`aslr.csv`). Whether sharing recovers that on Junction still has to be measured.

#### 1b module calls (2026-11-30): all tests pass with private code poisoned

This closes the module gap above (the poison crash in `pg_bindtextdomain`).
Still Linux only, with one separate code copy per process, not shared.

- **Modules.** `shtext.py module` now sends calls, function addresses and
  pointers in initialised data that refer to the server's code or constants
  through per-object pointers. A constructor sets them using
  `shtext_translate()` (`shtext_rt.c`), which moves an address into the copy in
  use only if it lies in the server's own read-only segments. A module's
  hidden function that shares a server function's name is left alone.
- **libpq.** With that fixed, `dblink` and `postgres_fdw` still crashed under
  poison, in `pg_char_to_encoding`. libpq and the server both export that name
  (also `pg_encoding_to_char`, `pg_utf_mblen`, `lo_read` and `lo_write`), and
  the dynamic linker sends libpq's own calls to the server's version. Stock
  Postgres has the same clash. Clients also load libpq, so it can't use module
  mode; the rewritten install has its own libpq, linked with `-Bsymbolic`, and
  its modules load that one. The plain install's libpq is unchanged.

| Check | Before | After |
|---|---|---|
| `checkmod`: module references to the server's private copy | 2,110 (75 installed modules) | 0 (78, with test modules) |
| `checklib`: libraries binding to server symbols (5 libraries, including libc) | 6, all in libpq | 0 |

| Suite | Normal | `SHTEXT=self SHTEXT_POISON=1` |
|---|---|---|
| Core | 220/220 | 220/220 |
| PL + contrib | 123/123 | 123/123 |

No `int3` traps were logged in these runs. As a control, poisoning the code in
use (`SHTEXT=off SHTEXT_POISON=1`) still traps at once. The small-program
checks pass at all four optimisation levels.

**What poison doesn't cover.** It overwrites only the rewritten code, not
read-only data, so a stray read of private constants would go unnoticed. It
only catches code the tests run; `checkmod` and `checklib` cover the rest
statically, but only for the libraries `ldd` lists, not ones loaded later by
other means. The rewrite overhead above was measured before this change and
not again; module calls now go through a pointer instead of the PLT.

#### 1b on Junction (2026-11-30): shared code beats tuned Linux

**Correctness.** With one copy of the server's code shared by all backends
(`SHTEXT=tree`) and poison on, core passes 220/220 on Junction
(`pg/regress_junction.sh`, TAP network; not run unshared). PL + contrib passes
123/123 both unshared and shared with poison, combining two runs: in the first,
`dblink` and `postgres_fdw` failed in both modes because Junction doesn't
inherit `PGUSER`, and `eval_plan_qual` (which runs after `postgres_fdw`
passes) didn't run. After passing `PGUSER`, only those two directories were
rerun; all three tests passed in both modes. No server crashes were logged.
In smoke tests, the process's memory map had no large anonymous code mapping
unshared and exactly one when shared.

**Benchmark** (`shared_matrix.sh`, `results/prototype1b/shared.csv`). Scale
100, `mitigations=off`, the same 8 physical cores, 3 rounds of 20 s per point
with the block order reversed in round 2, and a fresh server and database copy
per block. Linux uses `tune_linux.sh` and huge pages, on cores 0–7. Junction
uses 7 kthreads on cores 1–7; iokerneld uses core 0 and its hyperthread.
*Before* is the EXEC_BACKEND build used so far, *plain* an ordinary build of
the tree the tool rewrites, *unshared* and *shared* the rewritten build.
Poison is off. All 90 runs succeeded. TPS, medians:

| Workload | Clients | Tuned Linux | Before | Plain | Unshared | Shared | Shared ÷ Linux | Worst shared ÷ best Linux | Shared ÷ unshared |
|---|---|---|---|---|---|---|---|---|---|
| select | 1 | 22,255 | 23,152 | 23,024 | 22,838 | 22,578 | **1.01×** | 1.00× | 0.99× |
| select | 16 | 203,138 | 208,220 | 206,545 | 207,758 | 271,513 | **1.34×** | 1.28× | 1.31× |
| select | 64 | 270,232 | 228,829 | 225,115 | 222,548 | 416,976 | **1.54×** | 1.47× | 1.87× |
| select | 256 | 264,204 | 217,220 | 217,161 | 212,789 | 411,904 | **1.56×** | 1.48× | 1.94× |
| tpcb | 16 | 18,559 | 20,865 | 20,880 | 20,618 | 24,563 | **1.32×** | 1.31× | 1.19× |
| tpcb | 64 | 27,527 | 27,780 | 27,563 | 26,992 | 42,027 | **1.53×** | 1.52× | 1.56× |

User-mode events per transaction on the server cores, medians:

| Workload | Clients | misp: Linux | unshared | shared | kcycles: Linux | unshared | shared |
|---|---|---|---|---|---|---|---|
| select | 1 | 90 | 70 | 74 | 40.5 | 51.1 | 51.6 |
| select | 16 | 122 | 784 | 161 | 55.1 | 109.9 | 76.0 |
| select | 64 | 98 | 958 | 164 | 53.4 | 103.2 | 55.1 |
| select | 256 | 92 | 1,010 | 170 | 54.8 | 107.8 | 55.7 |
| tpcb | 16 | 2,209 | 6,324 | 2,285 | 428.7 | 866.0 | 645.1 |
| tpcb | 64 | 2,090 | 6,710 | 1,992 | 446.6 | 739.9 | 460.7 |

- **Shared Junction beats tuned Linux at every point with 16 or more clients**
  (1.32–1.56×), well outside the variation between rounds, and matches it at
  one client. Without sharing, Junction loses saturated select
  (0.82–0.85×).
- **The gain comes with sharing.** Unshared is within about 2% of plain, so
  neither the rewriting nor its flags explain it. Sharing cuts mispredictions
  by about 6× for saturated select, to 164–170 per transaction (Linux 92–98),
  and cycles to Linux's level. It isn't seen at one client, where there is only
  one copy of the code to learn.
- **The gain matches the earlier 1.7–1.9× upper bound** (1.87–1.94× over
  unshared for saturated select), although libc, libm and zlib aren't shared.
- **TPC-B at 16 clients:** Linux's median, 18.6k TPS, is 12% below its earlier
  tuned result (21.0k), cause unknown. The EXEC_BACKEND build is 13% below its
  earlier result too (24.0k → 20.9k), so this isn't specific to Linux; see the
  next section.

**Limits.** One CPU type, one scale, no hyperthreads for Postgres,
mitigations off, one day. Only average latency was recorded, not p99.
Connection setup with shared code isn't measured. Shared mode uses the
`SHTEXT=tree` stand-in, not Junction's loader.

#### 1b with hyperthreads and p99 (2026-11-30)

`latency_matrix.sh`, `results/prototype1b/latency.csv`. Same scale (100),
`mitigations=off` and 3 × 20 s rounds as above, with block order reversed in
round 2. All 108 runs succeeded. *8* is 8 physical cores as above. *8 + HT*
adds their hyperthreads: Linux on CPUs 0–7,16–23 with 16 NIC queues; Junction
with 14 kthreads on 1–7,17–23 and iokerneld on CPUs 0 and 16. *Before* is the
EXEC_BACKEND build used before sharing. Values are medians; p99 in ms, from
pgbench's 5% transaction log. *Client busy* is the CPU use of the whole client
machine during shared Junction's runs:

| Cores | Workload | Clients | Tuned Linux TPS | Before TPS | Shared TPS | Shared ÷ Linux | Worst shared ÷ best Linux | Linux p99 | Before p99 | Shared p99 | Client busy |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 8 | select | 1 | 21,808 | 23,023 | 22,439 | **1.03×** | 1.00× | 0.06 | 0.06 | 0.06 | 2% |
| 8 | select | 16 | 198,408 | 209,424 | 259,119 | **1.31×** | 1.28× | 0.16 | 0.12 | 0.10 | 22% |
| 8 | select | 64 | 268,775 | 225,580 | 429,877 | **1.60×** | 1.52× | 0.42 | 0.46 | 0.28 | 47% |
| 8 | select | 256 | 259,019 | 215,618 | 414,045 | **1.60×** | 1.56× | 1.68 | 1.50 | 0.87 | 50% |
| 8 | tpcb | 16 | 18,680 | 20,606 | 25,701 | **1.38×** | 1.22× | 1.34 | 1.13 | 0.89 | 14% |
| 8 | tpcb | 64 | 27,628 | 27,757 | 41,680 | **1.51×** | 1.50× | 4.65 | 4.61 | 3.10 | 29% |
| 8 + HT | select | 1 | 22,224 | 22,318 | 22,070 | **0.99×** | 0.98× | 0.06 | 0.06 | 0.06 | 1% |
| 8 + HT | select | 16 | 228,103 | 206,152 | 256,313 | **1.12×** | 1.06× | 0.13 | 0.12 | 0.11 | 23% |
| 8 + HT | select | 64 | 380,476 | 359,941 | 537,565 | **1.41×** | 1.40× | 0.36 | 0.33 | 0.23 | 60% |
| 8 + HT | select | 256 | 413,822 | 354,927 | 601,657 | **1.45×** | 1.43× | 1.14 | 1.36 | 0.77 | 65% |
| 8 + HT | tpcb | 16 | 22,443 | 21,068 | 25,288 | **1.13×** | 1.06× | 1.06 | 1.08 | 0.90 | 14% |
| 8 + HT | tpcb | 64 | 38,018 | 43,819 | 58,068 | **1.53×** | 1.48× | 3.61 | 2.70 | 1.96 | 43% |

- **With 16 or more clients, shared Junction has higher TPS and lower p99 than
  tuned Linux at every point.** TPS is 1.31–1.60× on 8 cores and 1.12–1.53×
  with hyperthreads, and its slowest round beats Linux's fastest at each of
  these points. At one client, TPS is within 3% of Linux's and p99 is no
  better (0.06 ms for both).
- **Hyperthreads narrow the lead except on TPC-B at 64 clients.** For select,
  it goes from 1.60× to 1.41× at 64 clients and from 1.60× to 1.45× at 256. At
  16 clients it is smallest: 1.12× for select and 1.13× for TPC-B. TPC-B at
  64 is 1.51× without hyperthreads and 1.53× with them.
- **p99.9 on TPC-B is about 40 ms for every system**, so shared code doesn't
  help there. The cause wasn't checked; WAL flushes to the SSD are one
  possibility.
- **The client may affect the fastest points.** This script uses up to 32
  pgbench threads (16 before), so p99 at 64 and 256 clients can't be compared
  with earlier results. In a smoke test (one run each, shared, hyperthreads,
  select, 256 clients), TPS was the same with 16 and 32 threads (600k and
  602k), but p99 fell from 1.12 to 0.76 ms. At 602k TPS the client machine is
  65% busy, so a client limit on latency isn't ruled out.
- **One outlier:** Linux select at 16 clients on 8 cores fell to 168.5k TPS in
  round 2 (198k and 199k in the others). The median isn't affected.
- **TPC-B at 16 clients, corrected.** The previous section compared shared
  Junction with Linux's earlier tuned result. That was unfair: on 8 cores,
  both systems are slower than in that run (Linux 21.0k → 18.7k, the
  EXEC_BACKEND build 24.0k → 20.6k), and with hyperthreads too (24.6k → 22.4k
  and 23.8k → 21.1k). The cause isn't known. Compare systems only within the
  same run.

**Limits.** One CPU type, one scale, mitigations off, one day, and the
`SHTEXT=tree` stand-in. Connection setup with shared code isn't measured.

#### 1b connection cost (2026-12-01): sharing doesn't slow new connections

**Prototype flaw fixed first.** With `SHTEXT=tree`, every new process compared
all of the published code (~5 MB) with its own copy, which touches its whole
private copy. A loader that maps the code wouldn't do this. `shtext_rt.c` now
compares only the first page, which holds the ELF headers and build ID (the
server is linked with `--build-id`); `SHTEXT_FULLCHECK=1` restores the old
check. The earlier benchmarks keep connections open, so it only ran when
connections were set up. After relinking, the static checks pass, and core
passes 220/220 on Junction with shared code and poison; PL + contrib wasn't
rerun.

**Benchmark** (`churn_matrix.sh`, `results/prototype1b/churn.csv`): select-only
with a new connection per transaction (`pgbench -S -C`), scale 100,
`mitigations=off`, 8 physical cores (layout as above), 3 × 20 s rounds with
the order reversed in round 2, medians. *churn* connects directly, so each
connection starts a backend. *churnpool* goes through 8 pgbouncer processes
with 4 server connections each. *Plain*, *unshared* and *shared* are as above;
*full check* is shared with the old check. All 90 runs succeeded, with no
failed transactions. TPS:

| Workload | Clients | Tuned Linux | Before | Plain | Unshared | Shared | Full check | Shared ÷ Linux | Shared ÷ plain | Shared ÷ unshared |
|---|---|---|---|---|---|---|---|---|---|---|
| churn | 1 | 560 | 416 | 425 | 401 | 431 | 303 | 0.77× | 1.01× | 1.07× |
| churn | 16 | 3,128 | 1,104 | 1,027 | 986 | 1,160 | 978 | 0.37× | 1.13× | 1.18× |
| churn | 64 | 3,130 | 1,112 | 1,008 | 959 | 1,169 | 960 | 0.37× | 1.16× | 1.22× |
| churnpool | 16 | 25,303 | 25,365 | 25,618 | 25,920 | 25,838 | 26,727 | 1.02× | 1.01× | 1.00× |
| churnpool | 64 | 32,466 | 32,441 | 32,396 | 32,470 | 32,484 | 32,498 | 1.00× | 1.00× | 1.00× |

Direct connections: average connection time reported by pgbench (ms), and
millions of cycles per transaction on the server cores:

| Clients | conn: Linux | plain | shared | user: Linux | plain | shared | kernel: Linux | plain | shared |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 1.3 | 1.9 | 1.9 | 1.9 | 3.6 | 3.7 | 4.7 | 4.0 | 3.7 |
| 16 | 3.7 | 14.6 | 13.1 | 2.1 | 4.4 | 4.3 | 6.0 | 9.5 | 8.0 |
| 64 | 8.7 | 31.4 | 27.1 | 2.1 | 4.6 | 4.5 | 6.1 | 9.5 | 8.3 |

- **Sharing doesn't slow new connections.** Shared is 1.01–1.16× plain and
  1.07–1.22× unshared. Against *before* (the EXEC_BACKEND build used for
  earlier results) it is 1.04–1.05×.
- **Rewriting alone costs 4–6%** (unshared vs plain); sharing more than makes
  up for it. Shared uses fewer kernel cycles than unshared (13–19% fewer),
  which fits fewer page faults on private code; this wasn't checked directly.
- **Junction is much slower than Linux at direct connections**, with or
  without sharing: shared is 0.77× Linux at 1 client and 0.37× at 16 and 64.
  Linux forks; the Junction builds start each backend by loading the binary
  again (EXEC_BACKEND). That gap was there before 1b (RQ3), and sharing
  doesn't close it. Adding the rewritten build's 11,017 fixups at startup
  also costs something; it isn't measured separately.
- **pgbouncer hides the difference, but this run can't rank the servers.**
  Every system gets nearly the same TPS (25.3–26.7k at 16 clients,
  32.4–32.5k at 64), so pgbouncer or the client is probably the limit. Server
  CPU use does differ: total cycles per transaction at 64 clients are 109k
  shared, 170k plain and 239k Linux.
- **The old full check was expensive** for direct connections: it lowered
  TPS by 30% at 1 client, 16% at 16 and 18% at 64. With pgbouncer it made no
  clear difference.
- **Not explained:** *plain* is 7–9% slower than *before* at 16 and 64 clients
  (2% faster at 1). They differ in build (*before* has `--enable-debug`).
  Where possible, compare shared with plain, which is built from the same
  tree.

**Limits.** As above, plus: only select, only scale 100, and the server log
check for crashes covers only the last block, since each block replaces the
log.

**Still to do:**
1. Shared Junction vs. tuned Linux with mitigations on (needs a reboot).
2. Faster connection setup, if direct connections matter. Sharing doesn't
   close the gap to `fork`; see step 4 for options, and consider sharing
   `.data.rel.ro` constants that only point to code or read-only data.
3. Shared mapping in Junction's ELF loader, reference-counted, replacing the
   stand-in. Or leave this as future work and write up the prototype.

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
