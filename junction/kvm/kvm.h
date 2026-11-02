// kvm.h - run the calling thread in KVM guest mode, at the same addresses.
//
// After EnterGuest() returns, the thread keeps executing the same code with
// the same stack, heap and TLS, but on a vCPU in guest ring 0. Guest-virtual
// addresses equal host-virtual addresses; guest-physical memory is a set of
// 1 GiB memslots that alias the process's own address space. Every `syscall`
// instruction the guest executes exits to a small monitor loop on a private
// host stack, which runs the real syscall and resumes the guest.
//
// This is milestone M0/M1 of docs/kvm-fork-plan.md. It does not depend on the
// rest of Junction so it can be tested on its own.

#pragma once

#include <cstdint>

namespace junction::kvm {

struct Stats {
  uint64_t exits;         // every return from KVM_RUN
  uint64_t syscalls;      // forwarded syscalls
  uint64_t chunk_faults;  // #PF exits that mapped a new 1 GiB chunk
  uint64_t chunks;        // chunks mapped in total
};

// Creates the VM and the shared guest page table. Call once per process,
// before any EnterGuest(). Returns 0 or -errno.
int Init();

// Moves the calling thread onto a new vCPU. Returns 0, now running in guest
// mode, or -errno and the thread is still in host mode. The thread never
// returns to host mode; exit() and exit_group() end it as usual.
int EnterGuest();

// True when the calling code runs in guest ring 0.
inline bool InGuest() {
  uint16_t cs;
  asm volatile("mov %%cs, %0" : "=r"(cs));
  return (cs & 3) == 0;
}

// Counters for the calling thread's vCPU (zero in host mode).
Stats GetStats();

}  // namespace junction::kvm
