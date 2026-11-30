# Running PostgreSQL on Junction — compatibility roadmap

Status as of 2026-10-28, tested on CloudLab `c6525-25g` (node0, AMD EPYC 7302P,
Ubuntu 24.04, kernel 6.8), Junction `306b7d1`, PostgreSQL 16.15 (Ubuntu package),
TUN/TAP networking.

Native baseline: `pgbench -c 4 -T 5` → ~4,600 tps.

## Update 2026-11-29 (later): DirectPath and the full matrix (weeks 2–3)

J-dp (iokerneld DirectPath, flow steering, on the ConnectX-5) serves pgbench
from node1. With 8 cores per system and median of 3 × 30 s runs, J-dp is
10–24% faster than the same EXEC_BACKEND build on Linux for select-only and
9–20% faster for TPC-B once 16+ clients saturate the server. Connection
setup is ~3× slower (21 ms). Full tables and the RQ2 breakdown:
`docs/results.md`.

Junction changes made for these measurements:

| Change | Why |
|---|---|
| `fsync`/`fdatasync` on linuxfs files call the host (`LinuxFile::Sync`, new `File::DataSync`; allowed in the writeable-fs seccomp filter) | They were no-ops: TPC-B commits weren't durable and looked 1.4× faster than Linux |
| `junction_run` raises the RLIMIT_NOFILE soft limit to the hard limit | All uProcs' host fds share one host process; Postgres hit EMFILE at 64 clients |
| Signal deaths are kept distinct from exit codes (`kExitBySignal`): `waitpid` gives `WIFSIGNALED`/`WTERMSIG`, `waitid` gives `CLD_KILLED`, `exit()` codes are masked to 8 bits | Postgres saw a crashed child as "exited with code 139" |
| Host SIGINT/SIGTERM to `junction_run` are recorded by a handler installed with Junction's own restorer and forwarded to the init process by a uThread | Stopping Junction Postgres killed it mid-write (crash recovery on the next start). A plain glibc handler can't be used: its `rt_sigreturn` is trapped by seccomp on a kthread with no uThread and aborts |

## Update 2026-11-29: two-node setup (research plan, week 1)

Nodes: `c6525-100g` × 2 (EPYC 7302P, ConnectX-5), node0 = amd111 (server),
node1 = amd114 (client). Branch `postgres-exec-backend` at `aaa717e`,
PostgreSQL 16.15 + `pg-exec-backend-posix-spawn.patch`, `PGDATA` on the spare
SATA SSD mounted at `/data`. Junction in TAP mode.

**Network path:** node1 → `10.10.1.1` (IP forwarding on node0) → `dtap0` →
Junction at `192.168.127.7`. On node1: `ip route replace 192.168.127.0/24 via
10.10.1.1`; in `pg_hba.conf`: `host all all 10.10.1.0/24 trust`.

pgbench 16.15 on node1, 8 clients, 8 threads, 10 s, scale 10, all over the
experiment link. Indicative only (single runs, no core pinning, TAP mode):

| Workload | Native stock (fork) | Native EXEC_BACKEND | Junction EXEC_BACKEND (TAP) |
|---|---|---|---|
| Select-only, prepared (TPS) | 114.7k | 128.7k | 67.6k |
| TPC-B, prepared (TPS; fsync to SATA SSD) | 12.6k | 13.3k | 9.5k |
| New connection per txn (`-S -C`) TPS | 2,087 | 1,047 | 699 |
| — average connection time | 3.2 ms | 6.7 ms | 10.3 ms |

EXEC_BACKEND roughly doubles connection setup on Linux, and Junction adds
another ~3.7 ms per connection (RQ3 in `docs/research-plan.md`).

**Regression suite** (`make installcheck`, parallel schedule, 220 tests):
native EXEC_BACKEND passes all 220. On Junction 216 pass, 4 fail:

| Test | Cause | Confirmed by |
|---|---|---|
| `numeric`, `money` | **Apps run with FTZ+DAZ set.** MXCSR is `0x9fc0` under Junction vs `0x1f80` natively, so subnormals flush to zero (`1e-308/1e10` gives 0) and Postgres reports underflow errors. Likely from building Junction with `-ffast-math` (crtfastmath sets FTZ/DAZ) and uThreads inheriting MXCSR. Affects every app, not just Postgres. | probe `fp.c` on node0 |
| `misc_functions` | **`readdir` never returns `.` or `..`** (`pg_ls_dir(..., include_dot => true)`) | same probe |
| `database` | `sync_file_range` ENOSYS → "could not flush dirty data" warning | `Unsupported system call 277` in the Junction log |

**Fixed the same day: 220/220 on Junction.**

| Bug | Fix |
|---|---|
| FTZ+DAZ in every app | `-mno-daz-ftz` on the Release flags (`CMakeLists.txt`), so linking with `-ffast-math` no longer pulls in `crtfastmath.o`; Junction's own code still gets fast-math codegen. `execve` also resets MXCSR to `0x1f80` and the x87 control word to `0x37f` (`ResetFPControl()` in `junction/base/arch.h`, called from `DoExecve`), as Linux does. |
| No `.`/`..` from `readdir` | `DoDirent` (`junction/fs/file.cc`) emits `.` and `..` (parent's inode; root's parent is itself) before the filesystem's own entries, for every filesystem. |
| `sync_file_range` ENOSYS | Implemented as a validated hint (`EINVAL` on bad flags or negative range, `EBADF`, `ESPIPE` on sockets); it gives no durability on Linux either. |

Checked with a probe that compares native and Junction (FP environment of the
first process and after an exec that follows an app setting FTZ, `readdir`,
`sync_file_range`): identical output. Junction's own suite (`scripts/test.sh
--no-uintr`): 38/38 pass. pgbench numbers unchanged (67.2k / 9.4k / 700 TPS).

Remaining limitation: Caladan doesn't save MXCSR on uThread switches, so an
app that changes its rounding mode or FTZ at run time still leaks that setting
to other threads on the same kThread. Not hit by PostgreSQL.

The Junction log also shows one `Unsupported system call 25:mremap` during the
suite that no test reported as a failure. Every child start logs
`could not find a "postgres" to execute`; children still run (not yet
investigated).

Other week-1 fixes:
- `run_pg_junction.sh stop` now chowns `PGDATA` back to the user, because
  `junction_run` runs as root and left root-owned files that broke the native build.
- `cloudlab/profile.py`: Rust installed system-wide in `/opt/rust` (startup
  runs as `geniuser`, which broke the build), system-wide git `safe.directory`,
  spare SSD formatted at `/data`, PostgreSQL build deps, `build.sh -w`,
  defaults to this fork and branch and `c6525-100g`.

## Update 2026-11-02: EXEC_BACKEND Postgres runs on Junction

Tested on CloudLab `c6620` (Xeon Gold 5512U, 56 cores, NVMe), TAP networking,
PostgreSQL 16.15 built from source with `-DEXEC_BACKEND -DWAIT_USE_POLL`.
Postgres starts, all background processes run as Junction processes, and
pgbench completes with no failed transactions. Scripts and the Postgres patch
are in `experiments/postgres/`.

Changes that got it there:

| Blocker | Fix | Where |
|---|---|---|
| `shmget` ENOSYS | SysV shm (`shmget/shmat/shmdt/shmctl`): segments live in their own global address range, so every process attaches at the same address | `junction/kernel/shm.cc`, `mm.h` |
| `fork()` ENOSYS in `internal_forkexec` | Postgres patch: `posix_spawn()` instead of `fork()+execv()` | `experiments/postgres/pg-exec-backend-posix-spawn.patch` |
| Pipe read returned EINTR on SIGCHLD (Postgres's `postgres -V` self-check failed) | Blocking pipe/eventfd waits return `ERESTARTSYS`, so `SA_RESTART` is honored as on Linux | `junction/fs/pipe.h`, `eventfd.cc` |
| `setsockopt(TCP_NODELAY)` EINVAL (Postgres drops every connection) | TCP sockets accept `TCP_NODELAY`, keepalive and buffer options (no-ops in Caladan) | `junction/net/tcp_socket.h` |
| `getrusage` ENOSYS | Implemented from Junction's runtime counters | `junction/kernel/time.cc` |
| Files owned by uid 0 | `stat` reports the `-u/-g` credentials | `junction/fs/fs.h` |

First numbers (8 clients, 10 s, scale 10). **Not a fair comparison yet**:
Junction runs in TAP mode (no directpath), and pgbench shares the machine.

| Workload | Native stock (TCP loopback) | Native EXEC_BACKEND | Junction EXEC_BACKEND (TAP) |
|---|---|---|---|
| Select-only TPS | 281.9k | — | 142.8k |
| TPC-B TPS | 34.4k | — | 18.8k |
| New connection per txn: connect time | 1.2 ms | 3.0 ms | 3.0 ms |

Known gaps:
- `sync_file_range` is ENOSYS: Postgres warns "could not flush dirty data" at
  checkpoints (a write-back hint only; `fsync` still provides durability).
- SIGINT to `junction_run` does not reach the postmaster, so there is no clean
  shutdown; the run script kills it and Postgres does crash recovery next start.
- Next: real NIC (directpath) and a separate client node before benchmarking.

## What happens today

Running `postgres -D <datadir>` under `junction_run`, each blocker in order:

| # | Symptom | Cause | Status |
|---|---------|-------|--------|
| 1 | `"root" execution of the PostgreSQL server is not permitted` | Junction reports uid 0 unless told otherwise | **Worked around**: pass `-u <uid> -g <gid>` to `junction_run` |
| 2 | `invalid value for parameter "lc_messages": "en_US.UTF-8"` | Junction's bundled glibc (`install/lib`) doesn't see the host locale archive | **Worked around**: `initdb --locale=C` |
| 3 | `data directory ... has wrong ownership` | `InodeToStats` zeroes `st_uid`/`st_gid` (`junction/fs/fs.h`), so every file is root-owned | **Patched** (uncommitted): report configured uid/gid |
| 4 | `could not open file "global/pg_control": Operation not permitted` | Host FS is read-only unless built with `WRITEABLE_LINUX_FS` (`linuxfs.cc:21`) | **Worked around**: `scripts/build.sh -w` |
| 5 | `Unsupported system call 29:shmget` → FATAL | No SysV shared memory in Junction | **Open** — Phase 1 |
| 6 | (next, from source) postmaster `fork()` → `ENOSYS` | `DoClone` accepts only vfork and thread flags (`junction/kernel/proc.cc:123`); confirmed with a probe | **Open** — Phase 2, by design |

Other problems found in the source that PostgreSQL will hit after #5 and #6:

- **`signalfd` is a stub.** It never becomes readable (`junction/fs/file.cc:773`). PostgreSQL 14+ on Linux waits on latches with epoll plus signalfd, so cross-process wakeups (SIGURG) would be lost and backends would stall.
- **A signal-killed process looks like a normal exit.** Junction kills by calling `exit_group(128 + signo)` (`junction/kernel/signal.cc:100`), so `waitpid` never reports `WIFSIGNALED`. A probe child killed with SIGTERM showed up as exit code 143. The postmaster's crash handling depends on this.
- **Shared anonymous mappings become private.** `mmap(MAP_SHARED|MAP_ANONYMOUS)` is silently made private (`junction/kernel/mm.cc:781`).
- **Missing syscalls:** `sync_file_range`, `getrusage`, `posix_fadvise` (`fadvise64` exists), and `shmget`/`shmat`/`shmdt`/`shmctl`.

These already exist in Junction: `vfork`/`posix_spawn` with exec, `kill`/`tgkill`, global
futex table that ignores `FUTEX_PRIVATE` (POSIX semaphores in shared memory
should work), epoll, poll, AF_UNIX sockets, `setsid`, `fsync`/`fdatasync`, `flock`.

## Strategy

Real `fork()` doesn't fit Junction's design. Every process in a container shares one host address space, so a copy-on-write copy of the parent at the same virtual addresses isn't possible. The README's advice to use `posix_spawn` instead of `fork` (the fish shell) points the same way.

PostgreSQL already has a fork-free mode, **`EXEC_BACKEND`**, which it uses on Windows.
The postmaster starts each child by exec'ing `postgres --fork<type>`,
passes its state through a file, and the child reattaches shared memory
with `shmat()` at a fixed address. That fits Junction well:

- vfork+exec already works.
- Every process is in the same host address space, so "attach at the same address" means the child's memory map records a mapping that already exists. No host remap is needed.

So the plan is to **build PostgreSQL with `EXEC_BACKEND`, swap its one `fork()` for
vfork+exec, and add SysV shared memory to Junction.**

## What the paper says, and how it shapes the plan

From Fried et al., *Making Kernel Bypass Practical for the Cloud with Junction*, NSDI '24:

- **fork is out by design (§6.1).** "Junction is a single address space OS, so it cannot fork to create new uProcs." Junction takes over `vfork()` + `execve()` and loads the new program at an empty spot in the same address space. This confirms the `EXEC_BACKEND` route. A consequence: **at most one uProc per instance may be non-PIE**, so the PostgreSQL build must be PIE. It is by default with Ubuntu's GCC; check with `file postgres`.
- **uProcs in an instance aren't isolated from each other (§6.1, §4.1).** Trusting processes ("sidecars") share an instance "potentially without memory isolation." The postmaster and its backends are one trust domain, so one instance per PostgreSQL cluster is the intended model. It also means SysV shm can be implemented as plain shared pointers, with no page-table tricks.
- **Storage conflicts with the security model (§4.2).** The paper's threat model gives an instance *read-only* access to a chroot jail, and only `open`, `close`, `pread64` and `mmap` reach the host filesystem. That is meant for loading binaries through the shared page cache, not for a database writing a WAL. `WRITEABLE_LINUX_FS` (blocker #4) widens the seccomp filter (`junction/syscall/seccomp.cc:106`), so it sits outside the paper's isolation guarantees. **This is a real design decision, not just a build flag** (see Phase 0.5).
- **Syscalls go through Junction's own glibc (§6.2).** Junction swaps glibc at load time and turns syscalls into function calls. That explains blocker #2: the locale archive lookup belongs to Junction's glibc, not the host's. It's also why `posix_spawn`, `system()` and semaphores work: glibc's `sem_*` reach Junction's `futex`, which is keyed by address across the instance.
- **The gains come from networking and kernel time (§8, Table 4, Fig. 7).** The paper's wins (1.6–7×) are for network-bound apps that spend 44–86% of their time in the kernel. They come from kernel-bypass NIC queues and syscalls-as-function-calls. In Fig. 7, the TAP-driver baseline is the slowest configuration by far. Expect PostgreSQL's upside to depend on how much of its time is network and syscalls versus disk I/O and lock waits. Measure that natively before tuning (Phase 3.0).
- **UIPI is Intel Sapphire Rapids only (§9, App. A).** On our AMD nodes Junction falls back to `tgkill`/`rt_sigreturn` for signals. The paper found UIPI matters mostly for fine-grained timeslicing, not for typical apps, so this isn't a blocker for PostgreSQL.

## Phase 0 — Environment (done)

- [x] CloudLab profile, Junction build, iokerneld TUN/TAP mode (`dtap0` = 192.168.127.1, container = 192.168.127.7)
- [x] `-u/-g` flags, `--locale=C`, `build.sh -w`
- [x] `st_uid`/`st_gid` patch in `junction/fs/fs.h`
- [ ] Fold the fixes into the CloudLab profile (Rust installed as the wrong user; `-w` build)
- [ ] **0.5 — Choose a storage model.** This decides what "PostgreSQL on Junction" means:
  - **Writable host FS** (`build.sh -w`). Durable, and simplest for development. It weakens the paper's isolation (the host filesystem becomes writable through seccomp). Fine for research and benchmarking on CloudLab.
  - **Junction memfs for `PGDATA`.** Keeps the read-only jail model, but nothing survives a restart (WAL and fsync are a no-op). Good for throughput experiments in the paper's style. It needs a way to seed the data directory, because `initdb` would have to run inside the instance.
  - **Later: storage through the network** (for example a remote block or file service over Junction's TCP stack). This matches the paper's direction (§4.2 considered 9P) and is the only option that keeps durability *and* the threat model. It's out of scope for bring-up.

## Phase 1 — Junction kernel work

1. **SysV shared memory** (`shmget`, `shmat`, `shmdt`, `shmctl`). This blocks everything else.
   - Keep a container-wide segment table keyed by `key_t`, with an id, size, mode, owner and attach count.
   - `shmat(id, NULL)` maps fresh memory the first time.
   - `shmat(id, addr)` for an existing segment records the existing mapping in the caller's `MemoryMap` and returns `addr`, without allocating new host memory.
   - `shmdt` decrements the attach count. Process exit/exec must detach without unmapping host memory that others still use.
   - `shmctl`: `IPC_STAT` with an accurate **`shm_nattch`** (PostgreSQL uses it as the "is another postmaster alive" interlock), `IPC_RMID` freed on last detach, and `IPC_SET` (can be a no-op).
   - Add a gtest next to `junction/kernel` tests: two processes via `posix_spawn` attaching the same segment.
2. **Correct `waitpid` status for signal deaths.** Record the signal number and return `__W_EXITCODE(0, sig)` instead of exiting with `128 + sig`. Check that `WIFSIGNALED`/`WTERMSIG` work.
3. **Add `sync_file_range` as a no-op** returning 0, or forward it to the host. **Add `getrusage`**, filled from the thread's CPU time so a zeroed struct isn't the only option. **Add `posix_fadvise` as a no-op.**
4. **Real `signalfd`** (can wait if the Phase 2 workaround is used): a file that becomes readable when one of its masked signals is pending for the process, and delivers `signalfd_siginfo`.
5. **Locale lookup**: point Junction's glibc at `/usr/lib/locale/locale-archive` (symlink into `install/lib/locale`, or set the path at glibc configure time). Untested; the glibc versions may not match.

## Phase 2 — PostgreSQL build

Build PostgreSQL 16 from source. Distro binaries can't be used because `EXEC_BACKEND` is a compile-time option.

```bash
./configure --prefix=/local/pg16 CPPFLAGS="-DEXEC_BACKEND -DWAIT_USE_POLL" --without-icu
```

- Keep it PIE (the default). Junction places every exec'd uProc at a different address, and only one non-PIE program can exist per instance (paper §6.1).

- `EXEC_BACKEND`: postmaster children are started by exec, not fork.
- `WAIT_USE_POLL`: latches use poll plus a self-pipe instead of epoll plus signalfd, which avoids the signalfd stub. Drop this flag once Phase 1.4 lands.
- **Patch `internal_forkexec()`** in `src/backend/postmaster/postmaster.c`. On Unix it still calls `fork_process()` and then `execv()`. Replace that with `vfork()` + `execv()`, or `posix_spawn()`, and move the child-side setup in `fork_process()` (OOM-score reset, `fflush`) to before the spawn or drop it. This should be about 20 lines.
- Check for other direct `fork()` callers. `system()` and `popen()` in glibc already use `posix_spawn`. `logging_collector` (syslogger) should stay off at first.

Runtime config (`postgresql.conf`):

```
shared_memory_type = sysv          # EXEC_BACKEND reattaches through shmat
dynamic_shared_memory_type = sysv  # posix DSM needs MAP_SHARED of /dev/shm files
huge_pages = off
logging_collector = off
listen_addresses = '*'
checkpoint_flush_after = 0         # avoid sync_file_range until Phase 1.3
bgwriter_flush_after = 0
backend_flush_after = 0
max_parallel_workers_per_gather = 0  # keep DSM out of the picture at first
```

## Phase 3 — Bring-up and validation

0. Profile native PostgreSQL first: run `perf stat -e 'syscalls:sys_enter_*'` and `perf top` during pgbench to get the kernel-time share (the paper's Table 4 metric) and see which syscalls dominate. This sets a realistic ceiling for what Junction can improve.
1. Run `postgres --single` under Junction. It needs no postmaster children and no shared-memory reattach, so it tests the filesystem, locale and syscall layer alone.
2. Run the postmaster, then connect locally with `psql -h 192.168.127.7`.
3. `make installcheck` (PostgreSQL's regression suite) against the Junction-hosted server. Compare failures with a native `EXEC_BACKEND` build on the same node so Junction bugs can be told apart from `EXEC_BACKEND` quirks.
4. Kill a backend with `SIGKILL` and confirm the postmaster restarts crash recovery. This validates Phase 1.2.
5. Load from node1: route `192.168.127.0/24` through node0 (`ip route add 192.168.127.0/24 via 10.10.1.1` on node1, plus IP forwarding on node0), then run `pgbench` from node1.

## Phase 4 — Performance and polish

- Move from TUN/TAP to ConnectX `vfio` mode on the experiment NIC (DirectPath is disabled under TUN/TAP, so benchmark numbers mean nothing until then).
- Measure exec-per-connection cost. `EXEC_BACKEND` pays for an exec on each new connection, so put pgbouncer in front of it or use `-C`-free pgbench runs.
- Real `signalfd`, then rebuild without `WAIT_USE_POLL` to use epoll.
- Consider shared `MAP_SHARED` anonymous memory across vfork children (needed for `shared_memory_type=mmap` and for other multi-process servers).
- Upstream the generic fixes (SysV shm, wait status, syscall stubs, stat uid) to JunctionOS.

## Reproducing what was run

node0 holds `/local/pgj_try.sh`. It runs initdb natively and then starts postgres under Junction:

```bash
JOPTS="--strace" T=40 /local/pgj_try.sh   # log: /local/pgj_run.log
```
