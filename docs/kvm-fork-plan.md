# Real `fork()` in Junction via KVM-owned page tables — small-scale plan

Goal: run a single-threaded C program that calls `fork()` inside Junction and
have it behave exactly like Linux (copy-on-write, `waitpid`, exit status), by
running Junction's kThreads in KVM guest mode where Junction owns the page
tables. Then run Python's `os.fork()`. Stock PostgreSQL is **not** the target of
this plan; it needs the multi-kThread work listed under "after this plan".

Proof of concept already done: `experiments/kvm-pagetables/` (a ring-0 guest
on node0 that does COW fork with its own page tables).

## Status (2026-10-28)

**M0 done, M1 core done as a standalone library:** `junction/kvm/` (`kvm.h`,
`kvm.cc`, `entry.S`). Written from scratch, with
[loongson-dune](https://github.com/Martins3/loongson-dune) used only as a design
reference (it has no license). It is built when `-DJUNCTION_KVM=ON` and is not
linked into `junction_run` yet. `ctest -R kvm` passes on node0 in the
Release/LTO build.

`kvm_enter_test` moves a plain glibc program into guest ring 0 mid-function,
then checks the following, all passing on node0 (EPYC 7302P, kernel 6.8):
ring 0, TSC equal to the host's, vDSO `clock_gettime`, FS base and
`thread_local`, `errno`, file I/O, a 256 MiB malloc/memset/AVX memcpy, a chunk
mapped lazily on its first-touch #PF (via `shmat`), and `fork()` still
returning `ENOSYS`.

How it differs from the design below, and why:
- **Exit stubs use `out` to a port, not `vmmcall`.** KVM handles `vmmcall`/`vmcall`
  itself as a KVM hypercall and never returns to userspace. `out %eax, $imm8`
  clobbers no register, so the stubs save nothing. The monitor reads the guest
  registers, emulates `sysret`/`iret` by setting rip/rsp/rflags, and resumes.
- **Mirror table = 1 GiB pages, one memslot per touched 1 GiB chunk.** Chunks
  come from `/proc/self/maps` at entry, eagerly after `mmap`/`mremap`, and
  lazily on a guest #PF. No `ksys_mmap` hooks are needed. The private region
  will need 4 KiB tables for COW (M3).
- **Exceptions run on IST1**, so the app's stack and red zone are never touched.
- **Registers travel through `KVM_CAP_SYNC_REGS`.** That cuts the forwarded
  syscall from 7.5 µs to about 5.4 µs. A native `getppid` costs 227 ns. The
  rest is the VM exit plus this host's Retbleed/SRSO mitigations on each
  `KVM_RUN`. App syscalls never pay this, because Junction already handles them
  as function calls. Only `ksys_*` and Caladan host calls do.
- **node0 has no PCID** (Zen 2), so every CR3 switch in M3 is a full TLB flush.

Still to do for M1 (wiring it into Junction):
- Call `kvm::Init()` in `junction_run` and `kvm::EnterGuest()` on the kThread
  after Caladan's runtime init, with `runtime_kthreads 1`.
- Host signals that arrive during `KVM_RUN` run their handler on the monitor
  stack, in host mode. Caladan's SIGUSR1/2 preemption must be masked on that
  thread or turned into guest injection.
- Check that every monitor syscall passes Junction's seccomp filters. `ioctl`
  is already allowed.
- A guest access to a hole inside a mapped chunk is fatal today (`-EFAULT`
  from `KVM_RUN`). M2 turns that into `SIGSEGV`.
- Threads that `clone` from guest mode return `ENOSYS`.

## Ground truth from the code

| Fact | Where | Consequence |
|---|---|---|
| All Junction host calls go through ~15 `ksys_*` wrappers | `junction/kernel/ksys.h`, `ksys.S` | Finite list to forward from guest to host; easy to audit for pointer args |
| Caladan's host calls: `ioctl` (ksched park/start), `mmap`, `madvise`, `mprotect`, `writev`/`pwritev2`, `exit_group`, `rt_sigreturn` | `junction/syscall/seccomp.cc` `caladan_filter` | Same forwarding path; `ioctl` blocks in host mode (fine) |
| Each uProc reserves one contiguous region `[mm_start_, mm_end_)` and maps into it | `MemoryMap::Create`, `junction/kernel/mm.cc:127` | The per-process **private half**: one KVM memslot, the unit fork marks COW |
| kThreads are pthreads created at startup | `lib/caladan/runtime/init.c:203` | Each kThread's host thread owns one vCPU |
| Preemption without UIPI uses host `SIGUSR1`/`SIGUSR2` | `lib/caladan/runtime/preempt.c:210` | Host signals interrupt `KVM_RUN`; out of scope for the MVP |
| CPU: 43-bit physical, 48-bit virtual (node0, EPYC 7302P); KVM allows 32,764 memslots | measured on node0 | **Guest-virtual = host-virtual** is the invariant; guest-physical is a compressed layout, not identity |
| `clone` accepts only vfork and thread flags | `junction/kernel/proc.cc:123` | Real fork is a new case in `DoClone` |

## Core design

```
guest virtual  == host virtual   (every pointer in Junction and the app stays valid)
guest physical =  compact layout chosen by Junction (memslot per region)
```

- **Mirror table.** One guest page table that maps every host mapping of the
  process at the same virtual address. Built at entry from `/proc/self/maps`,
  kept current by hooking the `ksys_mmap/munmap/mprotect/mremap` wrappers.
- **Per-process tables.** A process's table = mirror table, except its own
  `[mm_start_, mm_end_)` region, which it owns privately. All Junction kernel,
  Caladan runtime, shared and other-uProc memory stays mapped identically, so
  CR3 can switch at any point (no isolation between uProcs; paper §4.1).
- **Frames for COW copies** come from a dedicated pool memslot (host
  `MAP_NORESERVE`, populated on demand by KVM's nested paging).
- **Host calls from the guest.** Guest `LSTAR` points at a stub that issues
  `vmmcall`. The kThread's host thread runs the real syscall with the guest's
  registers and resumes. This is gVisor's "bluepill" pattern. Junction's
  syscall-as-function-call fast path for uProcs is unchanged: it never enters
  the host kernel.

### The one subtle invariant: host calls never touch forked private memory
After fork, the child's private region exists only in guest frames. The host
thread that executes a forwarded syscall sees the host mapping, which is the
**parent's** data. So every forwarded `ksys_*` with a pointer argument
(`pread64`, `preadv2`, `pwritev2`, `writev`, `openat`, `readlinkat`,
`newfstatat`, `getdents64`) bounces through a per-vCPU buffer in shared
Junction memory when the pointer falls inside a forked region. The list is
finite because of `ksys.h`.

## Milestones

### M0: KVM library in the tree
- Move the PoC into `junction/kvm/` (`vm.{h,cc}`, `pagetable.{h,cc}`,
  `guest_entry.S`): VM/vCPU creation, memslot API with a GPA allocator,
  page-table builder, GDT/IDT, hypercall dispatch.
- Build flag `JUNCTION_KVM` (off by default). CMake target plus a gtest that
  runs the existing COW demo through the library.
- **Done when:** `ctest -R kvm` passes on node0.

### M1: run unmodified Junction in guest mode (one kThread)
- `kvm::EnterGuest()` on a kThread: copy current host registers (`rsp`, `rip`,
  `rflags`, FS/GS base) into the vCPU and `KVM_RUN`; the guest continues the
  same code at the same addresses.
- vCPU state must match the host process:
  - `CR4.FSGSBASE`: Junction switches TLS with `WRFSBASE`; Caladan's per-thread data lives in GS.
  - `CR4.OSFXSR|OSXMMEXCPT|OSXSAVE`, `XCR0` = host's (`KVM_SET_XCRS`): Junction uses vector registers and `XSAVEC`.
  - `CR0.WP`: the PoC's lesson; otherwise COW never faults.
  - CPUID from `KVM_GET_SUPPORTED_CPUID`.
  - **TSC offset 0:** Caladan, the vDSO and iokerneld all assume the host TSC. By default KVM starts the guest TSC near 0.
- Mirror table built at entry; `ksys_mmap/munmap/mprotect/mremap` hooks update
  PTEs and memslots.
- Forward host syscalls via the `vmmcall` stub, including Caladan's ksched
  `ioctl` (blocking in host mode parks the kThread exactly as today).
- Config for the MVP: `runtime_kthreads 1`, TUN/TAP networking, preemption
  signals masked on the kThread (`runtime_quantum_us 0`).
- **Done when:** `junction_run` runs `/bin/echo` and the Python HTTP server
  with the kThread in guest mode. `perf kvm stat` shows VM exits are only
  forwarded syscalls and `yield_core`.

### M2: Junction-owned faults
- Guest IDT. `#PF` with the COW bit → copy or reclaim (PoC logic). Other faults
  are translated into Junction's existing kernel-signal path
  (`DeliverKernelSigToUser`, `junction/kernel/signal.cc`) by building the
  trapframe from the guest interrupt frame.
- Ordinary demand paging stays with the host: guest PTEs point at
  guest-physical pages backed by `MAP_NORESERVE` memslots, and KVM faults them
  in. So M2 adds no new host involvement.
- **Done when:** a NULL dereference in a uProc produces the same `SIGSEGV`
  behavior as today.

### M3: per-process address spaces and `fork()`
- `AddressSpace` owned by `MemoryMap` (PML4 + PCID). New uProcs (exec) get a
  table derived from the mirror.
- **CR3 switch** on uThread switch-in when the process differs. Add a
  per-uthread `cr3` field in Caladan's switch path; it's one compare in the
  common case.
- `DoClone` new case: no `CLONE_VM`, no `CLONE_VFORK` → `CreateProcessFork`:
  - new PID; parent/child links for `waitpid`/`SIGCHLD`;
  - `MemoryMap` copied (VMAs), new `AddressSpace` = clone of the parent's,
    private region PTEs → read-only + COW in both, frame refcounts++;
  - `FileTable` duplicated (shared open files, separate fd table);
  - signal handlers and mask copied, pending signals cleared, credentials copied;
  - only the calling thread is cloned (trap frame as in today's `DoClone`, `rax = 0`).
- **Futex keys:** private-region addresses keyed by (address space, VA),
  everything else by VA as today (`junction/kernel/futex.cc`).
- Bounce buffers for pointer-taking forwarded syscalls (invariant above).
- **Done when:** this test passes under Junction:
  `fork(); child: global = 2; exit(42); parent: waitpid → status 42, global == 1`.
  Also 10 sequential children, and fork-then-exec of `/bin/true`.

### M4: lifecycle
- Child exit: drop frame refcounts and free the table.
- `exec` in a forked process: new table, old one released.
- Parent exit with live children: reparent to init (PID 1), as today.
- **Done when:** a fork/exit loop of 1,000 children shows flat frame-pool usage, and
  Python `os.fork()` and `multiprocessing` (fork start method) work.

### M5: measure and write up
- Fork latency vs Linux, VM exits per second, `yield_core` exit cost, and TLB
  effects (`perf stat dTLB-load-misses`) for the Python HTTP server in guest vs
  host mode.
- Document limitations and the next steps below.

## Out of scope here (next plan)
- Multiple kThreads per instance: TLB shootdowns across vCPUs on COW and
  `munmap`, and CR3 consistency when work stealing moves uThreads.
- Host signal delivery into guest mode (preemption, `tgkill` fallback); posted
  interrupts as the guest-native replacement.
- DirectPath NIC: memslots for MMIO doorbell pages and DMA buffers.
- seccomp: the host thread still runs under Junction's filter; `KVM_RUN` and
  the memslot ioctls need to be allowed (the Caladan filter already allows `ioctl`).
- Stock PostgreSQL (needs multi-kThread, shared anonymous memory across fork,
  real `signalfd`).

## Risks
1. **Entering and leaving guest mode transparently is the hardest part (M1).**
   gVisor's KVM platform is the reference design. Budget the most time here.
2. **TSC and timekeeping mismatch** silently breaks Caladan timers. Assert at
   startup that guest `rdtsc` matches host `rdtsc` within a small delta.
3. **VM exits on `yield_core`:** 99% of host calls in the paper's Table 6. If M5
   shows this dominates, batch them or use `HLT` with in-kernel KVM halt polling.
4. **Pointer-taking host calls into forked memory** corrupt data silently if
   any are missed. Add a debug-mode assertion in the forwarding path that
   rejects any pointer inside a forked region that wasn't bounced.
