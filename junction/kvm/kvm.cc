// kvm.cc - VM, memslots, the shared guest page table, vCPU setup and the
// monitor loop that services guest exits. See kvm.h for the model.
//
// Guest-physical layout (all of it aliases this process's memory):
//   [0, 4 MiB)        meta region: page-table pages, GDTs, TSSs, the IDT
//   [3 GiB, 4 GiB)    never used (x86 legacy holes: APIC, IOAPIC, VMX TSS)
//   [4 GiB, ...)      one 1 GiB memslot per 1 GiB chunk of host virtual
//                     address space the process touches
// The guest page table maps each chunk with a single 1 GiB page:
//   GVA chunk_base  ->  GPA chunk_gpa  ->  HVA chunk_base
// so guest-virtual == host-virtual everywhere.

#include "junction/kvm/kvm.h"

#include <asm/prctl.h>
#include <fcntl.h>
#include <linux/kvm.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <csignal>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>
#include <mutex>
#include <utility>

namespace junction::kvm {

// Shared with entry.S.
extern "C" {
void kvm_syscall_stub();
extern char kvm_exception_stubs[];  // 32 stubs, 16 bytes apart
int kvm_enter(void *vcpu);          // returns 0 in guest mode
[[noreturn]] void kvm_host_loop(void *vcpu);
}

namespace {

constexpr uint64_t kPageSize = 4096;
constexpr uint64_t kChunkSize = 1ull << 30;
constexpr uint64_t kUserTop = 1ull << 47;  // end of the lower canonical half
// Linux TASK_SIZE_MAX: a memslot may not reach past it.
constexpr uint64_t kHostTaskSizeMax = kUserTop - kPageSize;
constexpr uint64_t kNumChunks = kUserTop / kChunkSize;

constexpr uint64_t kMetaGpa = 0;
constexpr uint64_t kMetaSize = 4ull << 20;
constexpr uint64_t kFirstChunkGpa = 4ull << 30;
constexpr uint64_t kVmxTssGpa = 0xfffbd000;  // inside the unused hole

// I/O ports the guest stubs write to; must match entry.S.
constexpr uint16_t kPortSyscall = 0xe0;
constexpr uint16_t kPortException = 0xe1;

constexpr uint16_t kCodeSel = 0x08;
constexpr uint16_t kDataSel = 0x10;
constexpr uint16_t kTssSel = 0x18;

constexpr uint64_t kPteP = 1ull << 0;
constexpr uint64_t kPteRW = 1ull << 1;
constexpr uint64_t kPtePS = 1ull << 7;

constexpr uint64_t kCr0PE = 1ull << 0, kCr0MP = 1ull << 1, kCr0ET = 1ull << 4,
                   kCr0NE = 1ull << 5, kCr0WP = 1ull << 16,
                   kCr0PG = 1ull << 31;
constexpr uint64_t kCr4PAE = 1ull << 5, kCr4OSFXSR = 1ull << 9,
                   kCr4OSXMMEXCPT = 1ull << 10, kCr4FSGSBASE = 1ull << 16,
                   kCr4OSXSAVE = 1ull << 18;
constexpr uint64_t kEferSCE = 1ull << 0, kEferLME = 1ull << 8,
                   kEferLMA = 1ull << 10, kEferNXE = 1ull << 11;

constexpr uint32_t kMsrStar = 0xc0000081, kMsrLstar = 0xc0000082,
                   kMsrCstar = 0xc0000083, kMsrSfmask = 0xc0000084,
                   kMsrKernelGsBase = 0xc0000102, kMsrTscAux = 0xc0000103;

constexpr size_t kHostStackSize = 64 * 1024;
constexpr size_t kIstStackSize = 16 * 1024;

// The monitor runs on the same host thread as the guest, sharing its TLS,
// so it issues raw syscalls and never touches errno.
inline long RawSyscall(long nr, long a0 = 0, long a1 = 0, long a2 = 0,
                       long a3 = 0, long a4 = 0, long a5 = 0) {
  register long r10 asm("r10") = a3;
  register long r8 asm("r8") = a4;
  register long r9 asm("r9") = a5;
  long ret = nr;
  asm volatile("syscall"
               : "+a"(ret)
               : "D"(a0), "S"(a1), "d"(a2), "r"(r10), "r"(r8), "r"(r9)
               : "rcx", "r11", "memory");
  return ret;
}

inline long Ioctl(int fd, unsigned long req, const void *arg) {
  return RawSyscall(SYS_ioctl, fd, req, reinterpret_cast<long>(arg));
}

[[noreturn]] void Fatal(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
[[noreturn]] void Fatal(const char *fmt, ...) {
  char buf[512];
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(buf, sizeof(buf), fmt, ap);
  va_end(ap);
  RawSyscall(SYS_write, 2, reinterpret_cast<long>("kvm: "), 5);
  RawSyscall(SYS_write, 2, reinterpret_cast<long>(buf), n);
  RawSyscall(SYS_exit_group, 128 + SIGSEGV);
  __builtin_unreachable();
}

struct Vm {
  int kvm_fd = -1;
  int vm_fd = -1;
  int run_size = 0;
  int max_slots = 0;
  int next_slot = 0;
  int next_vcpu_id = 0;
  uint64_t next_gpa = kFirstChunkGpa;

  uint8_t *meta = nullptr;  // host address of the meta region
  uint64_t meta_used = 0;
  uint64_t *pml4 = nullptr;
  uint64_t pml4_gpa = 0;
  uint64_t *pdpt[512] = {};
  uint64_t *idt = nullptr;

  uint8_t chunk_mapped[kNumChunks] = {};
  uint64_t chunks = 0;
  kvm_cpuid2 *cpuid = nullptr;
  bool sync_regs = false;
  std::mutex lock;
};

Vm *g_vm;

// Offsets of the first fields are used by kvm_enter in entry.S.
struct Vcpu {
  uint64_t rbx, rbp, r12, r13, r14, r15, rsp, rflags, rip;  // 0..64
  uint64_t host_stack_top;                                    // 72
  int fd = -1;
  kvm_run *run = nullptr;
  uint64_t *gdt = nullptr;
  uint8_t *tss = nullptr;
  Stats stats = {};
};
static_assert(__builtin_offsetof(Vcpu, host_stack_top) == 72);

thread_local Vcpu *t_vcpu;

// --- meta region and page tables --------------------------------------------

void *AllocMetaPageLocked(uint64_t *gpa) {
  if (g_vm->meta_used + kPageSize > kMetaSize) Fatal("meta region full\n");
  uint8_t *p = g_vm->meta + g_vm->meta_used;
  if (gpa) *gpa = kMetaGpa + g_vm->meta_used;
  g_vm->meta_used += kPageSize;
  memset(p, 0, kPageSize);
  return p;
}

long SetMemslotLocked(uint64_t gpa, uint64_t hva, uint64_t size) {
  if (g_vm->next_slot >= g_vm->max_slots) return -ENOSPC;
  kvm_userspace_memory_region r = {};
  r.slot = g_vm->next_slot++;
  r.guest_phys_addr = gpa;
  r.memory_size = size;
  r.userspace_addr = hva;
  return Ioctl(g_vm->vm_fd, KVM_SET_USER_MEMORY_REGION, &r);
}

// Makes [base, base + 1 GiB) visible to the guest at the same address.
long MapChunkLocked(uint64_t base) {
  uint64_t idx = base / kChunkSize;
  if (base >= kUserTop) return -EFAULT;
  if (g_vm->chunk_mapped[idx]) return 0;

  uint64_t gpa = g_vm->next_gpa;
  uint64_t size = std::min(kChunkSize, kHostTaskSizeMax - base);
  long ret = SetMemslotLocked(gpa, base, size);
  if (ret) return ret;
  g_vm->next_gpa += kChunkSize;

  uint64_t l4 = (base >> 39) & 511, l3 = (base >> 30) & 511;
  if (!g_vm->pdpt[l4]) {
    uint64_t pdpt_gpa;
    g_vm->pdpt[l4] = static_cast<uint64_t *>(AllocMetaPageLocked(&pdpt_gpa));
    g_vm->pml4[l4] = pdpt_gpa | kPteP | kPteRW;
  }
  // Non-present -> present needs no TLB flush.
  g_vm->pdpt[l4][l3] = gpa | kPteP | kPteRW | kPtePS;
  g_vm->chunk_mapped[idx] = 1;
  g_vm->chunks++;
  return 0;
}

long MapRange(uint64_t start, uint64_t len) {
  if (!len) return 0;
  std::lock_guard g(g_vm->lock);
  uint64_t end = std::min(start + len, kUserTop);
  for (uint64_t c = start & ~(kChunkSize - 1); c < end; c += kChunkSize) {
    long ret = MapChunkLocked(c);
    if (ret) return ret;
  }
  return 0;
}

bool ChunkMapped(uint64_t va) {
  std::lock_guard g(g_vm->lock);
  return va < kUserTop && g_vm->chunk_mapped[va / kChunkSize];
}

// Maps every chunk that currently holds a host mapping.
long MapCurrentProcess() {
  FILE *f = fopen("/proc/self/maps", "r");
  if (!f) return -errno;
  char line[512];
  long ret = 0;
  while (!ret && fgets(line, sizeof(line), f)) {
    unsigned long start, end;
    if (sscanf(line, "%lx-%lx", &start, &end) != 2) continue;
    if (start >= kUserTop) continue;  // [vsyscall]
    ret = MapRange(start, end - start);
  }
  fclose(f);
  return ret;
}

// --- descriptor tables ------------------------------------------------------

void SetIdtGate(uint64_t *idt, int vec, uint64_t addr) {
  uint64_t lo = (addr & 0xffff) | (uint64_t{kCodeSel} << 16) |
                (uint64_t{1} << 32) |  // IST1: never push onto the app stack
                (uint64_t{0x8e} << 40) |  // present, DPL 0, interrupt gate
                ((addr >> 16) & 0xffff) << 48;
  idt[vec * 2] = lo;
  idt[vec * 2 + 1] = addr >> 32;
}

void BuildGdtAndTss(Vcpu *v, uint64_t ist_top) {
  uint64_t *gdt = v->gdt;
  gdt[0] = 0;
  gdt[1] = 0x00af9a000000ffffull;  // 64-bit code, ring 0
  gdt[2] = 0x00cf92000000ffffull;  // data, ring 0
  uint64_t base = reinterpret_cast<uint64_t>(v->tss);
  uint64_t limit = 0x67;
  gdt[3] = (limit & 0xffff) | ((base & 0xffffff) << 16) |
           (uint64_t{0x89} << 40) |  // present, 64-bit TSS (available)
           (((base >> 24) & 0xff) << 56);
  gdt[4] = base >> 32;

  memcpy(v->tss + 0x24, &ist_top, sizeof(ist_top));  // IST1
  uint16_t iomap = 0x68;                              // no I/O bitmap
  memcpy(v->tss + 0x66, &iomap, sizeof(iomap));
}

kvm_segment CodeSeg() {
  kvm_segment s = {};
  s.limit = 0xffffffff;
  s.selector = kCodeSel;
  s.type = 11;
  s.present = 1;
  s.s = 1;
  s.l = 1;
  s.g = 1;
  return s;
}

kvm_segment DataSeg(uint64_t base = 0, uint16_t sel = kDataSel) {
  kvm_segment s = {};
  s.base = base;
  s.limit = 0xffffffff;
  s.selector = sel;
  s.type = 3;
  s.present = 1;
  s.s = 1;
  s.db = 1;
  s.g = 1;
  return s;
}

// --- vCPU state that must match the host thread ------------------------------

uint64_t HostThreadBase(int code) {
  uint64_t base = 0;
  RawSyscall(SYS_arch_prctl, code, reinterpret_cast<long>(&base));
  return base;
}

uint64_t Xgetbv0() {
  uint32_t lo, hi;
  asm volatile("xgetbv" : "=a"(lo), "=d"(hi) : "c"(0));
  return (uint64_t{hi} << 32) | lo;
}

long SetMsrs(int fd, std::initializer_list<std::pair<uint32_t, uint64_t>> l) {
  struct {
    kvm_msrs hdr;
    kvm_msr_entry e[8];
  } m = {};
  for (auto &[idx, val] : l) {
    m.e[m.hdr.nmsrs].index = idx;
    m.e[m.hdr.nmsrs].data = val;
    m.hdr.nmsrs++;
  }
  long ret = Ioctl(fd, KVM_SET_MSRS, &m);
  return ret == static_cast<long>(m.hdr.nmsrs) ? 0 : (ret < 0 ? ret : -EINVAL);
}

// Caladan, the vDSO and iokerneld all read the host TSC directly, so the
// guest must see the same value. KVM starts a new vCPU's TSC near zero.
long ZeroTscOffset(int fd) {
  uint64_t zero = 0;
  kvm_device_attr attr = {};
  attr.group = KVM_VCPU_TSC_CTRL;
  attr.attr = KVM_VCPU_TSC_OFFSET;
  attr.addr = reinterpret_cast<uint64_t>(&zero);
  return Ioctl(fd, KVM_SET_DEVICE_ATTR, &attr);
}

long SetupVcpu(Vcpu *v) {
  long ret = Ioctl(v->fd, KVM_SET_CPUID2, g_vm->cpuid);
  if (ret) return ret;

  kvm_sregs s;
  if ((ret = Ioctl(v->fd, KVM_GET_SREGS, &s))) return ret;
  s.cs = CodeSeg();
  s.ds = s.es = s.ss = DataSeg();
  s.fs = DataSeg(HostThreadBase(ARCH_GET_FS), 0);
  s.gs = DataSeg(HostThreadBase(ARCH_GET_GS), 0);
  s.tr = {};
  s.tr.base = reinterpret_cast<uint64_t>(v->tss);
  s.tr.limit = 0x67;
  s.tr.selector = kTssSel;
  s.tr.type = 11;  // busy 64-bit TSS
  s.tr.present = 1;
  s.ldt = {};
  s.ldt.unusable = 1;
  s.gdt.base = reinterpret_cast<uint64_t>(v->gdt);
  s.gdt.limit = 5 * 8 - 1;
  s.idt.base = reinterpret_cast<uint64_t>(g_vm->idt);
  s.idt.limit = 256 * 16 - 1;
  // WP: without it ring-0 writes ignore read-only PTEs (no COW later).
  s.cr0 = kCr0PE | kCr0MP | kCr0ET | kCr0NE | kCr0WP | kCr0PG;
  s.cr3 = g_vm->pml4_gpa;
  s.cr4 = kCr4PAE | kCr4OSFXSR | kCr4OSXMMEXCPT | kCr4FSGSBASE | kCr4OSXSAVE;
  s.efer = kEferSCE | kEferLME | kEferLMA | kEferNXE;
  memset(s.interrupt_bitmap, 0, sizeof(s.interrupt_bitmap));
  if ((ret = Ioctl(v->fd, KVM_SET_SREGS, &s))) return ret;

  unsigned int cpu = 0;
  RawSyscall(SYS_getcpu, reinterpret_cast<long>(&cpu), 0, 0);
  uint64_t lstar = reinterpret_cast<uint64_t>(&kvm_syscall_stub);
  ret = SetMsrs(v->fd, {{kMsrStar, uint64_t{kCodeSel} << 32},
                        {kMsrLstar, lstar},
                        {kMsrCstar, lstar},
                        {kMsrSfmask, 0},
                        {kMsrKernelGsBase, 0},
                        {kMsrTscAux, cpu}});
  if (ret) return ret;

  kvm_xcrs xcrs = {};
  xcrs.nr_xcrs = 1;
  xcrs.xcrs[0].xcr = 0;
  xcrs.xcrs[0].value = Xgetbv0();
  if ((ret = Ioctl(v->fd, KVM_SET_XCRS, &xcrs))) return ret;

  // x87 control word and MXCSR are callee-saved, so they carry over.
  kvm_fpu fpu;
  if ((ret = Ioctl(v->fd, KVM_GET_FPU, &fpu))) return ret;
  uint16_t fcw;
  uint32_t mxcsr;
  asm volatile("fnstcw %0" : "=m"(fcw));
  asm volatile("stmxcsr %0" : "=m"(mxcsr));
  fpu.fcw = fcw;
  fpu.mxcsr = mxcsr;
  if ((ret = Ioctl(v->fd, KVM_SET_FPU, &fpu))) return ret;

  return ZeroTscOffset(v->fd);
}

// --- exit handling (runs on the monitor stack) ------------------------------

// With KVM_CAP_SYNC_REGS the registers travel in the shared kvm_run page,
// which saves a GET_REGS and a SET_REGS ioctl on every exit.
void GetRegs(Vcpu *v, kvm_regs *r) {
  if (g_vm->sync_regs) {
    *r = v->run->s.regs.regs;
    return;
  }
  if (Ioctl(v->fd, KVM_GET_REGS, r)) Fatal("KVM_GET_REGS failed\n");
}

void SetRegs(Vcpu *v, const kvm_regs *r) {
  if (g_vm->sync_regs) {
    v->run->s.regs.regs = *r;
    v->run->kvm_dirty_regs |= KVM_SYNC_X86_REGS;
    return;
  }
  if (Ioctl(v->fd, KVM_SET_REGS, r)) Fatal("KVM_SET_REGS failed\n");
}

void GetSregs(Vcpu *v, kvm_sregs *s) {
  if (Ioctl(v->fd, KVM_GET_SREGS, s)) Fatal("KVM_GET_SREGS failed\n");
}

// arch_prctl must change the guest's FS/GS, not the monitor thread's.
long GuestArchPrctl(Vcpu *v, long code, uint64_t arg) {
  kvm_sregs s;
  GetSregs(v, &s);
  switch (code) {
    case ARCH_SET_FS:
      s.fs.base = arg;
      break;
    case ARCH_SET_GS:
      s.gs.base = arg;
      break;
    case ARCH_GET_FS:
      *reinterpret_cast<uint64_t *>(arg) = s.fs.base;
      return 0;
    case ARCH_GET_GS:
      *reinterpret_cast<uint64_t *>(arg) = s.gs.base;
      return 0;
    default:
      return RawSyscall(SYS_arch_prctl, code, arg);
  }
  return Ioctl(v->fd, KVM_SET_SREGS, &s);
}

void HandleSyscall(Vcpu *v) {
  kvm_regs r;
  GetRegs(v, &r);
  v->stats.syscalls++;
  long nr = r.rax, ret;
  switch (nr) {
    case SYS_arch_prctl:
      ret = GuestArchPrctl(v, r.rdi, r.rsi);
      break;
    // A new thread or process would start in host mode on the monitor's
    // state. Real fork is milestone M3; threads in guest mode come later.
    case SYS_clone:
    case SYS_clone3:
    case SYS_fork:
    case SYS_vfork:
      ret = -ENOSYS;
      break;
    case SYS_rt_sigreturn:
      Fatal("rt_sigreturn from guest mode is not supported\n");
    default:
      ret = RawSyscall(nr, r.rdi, r.rsi, r.rdx, r.r10, r.r8, r.r9);
      break;
  }
  // Map new memory eagerly; it saves a #PF exit per new chunk.
  if ((nr == SYS_mmap || nr == SYS_mremap) && ret > 0 && ret < long(kUserTop))
    MapRange(ret, nr == SYS_mmap ? r.rsi : r.rdx);

  // Same register contract as the Linux syscall instruction.
  r.rax = ret;
  r.rip = r.rcx;
  r.rflags = r.r11 | 2;
  SetRegs(v, &r);
}

void HandleException(Vcpu *v) {
  kvm_regs r;
  GetRegs(v, &r);
  // Frame built by the CPU on the IST stack plus the stub's two pushes.
  auto *frame = reinterpret_cast<uint64_t *>(r.rsp);
  uint64_t vec = frame[0], err = frame[1], rip = frame[2], rflags = frame[4],
           rsp = frame[5];
  uint64_t cr2 = 0;
  if (vec == 14) {
    kvm_sregs s;
    GetSregs(v, &s);
    cr2 = s.cr2;
    if (cr2 < kUserTop && !ChunkMapped(cr2) && MapRange(cr2, 1) == 0) {
      v->stats.chunk_faults++;
      r.rip = rip;  // retry the faulting instruction
      r.rsp = rsp;
      r.rflags = rflags;
      SetRegs(v, &r);
      return;
    }
  }
  // Milestone M2 turns these into signals.
  Fatal("guest exception %lu err=%#lx rip=%#lx rsp=%#lx cr2=%#lx\n", vec, err,
        rip, rsp, cr2);
}

}  // namespace

extern "C" [[noreturn]] void kvm_host_loop(void *arg) {
  auto *v = static_cast<Vcpu *>(arg);
  kvm_regs r = {};
  r.rbx = v->rbx;
  r.rbp = v->rbp;
  r.r12 = v->r12;
  r.r13 = v->r13;
  r.r14 = v->r14;
  r.r15 = v->r15;
  r.rsp = v->rsp;
  r.rflags = v->rflags | 2;
  r.rip = v->rip;
  SetRegs(v, &r);

  for (;;) {
    if (g_vm->sync_regs) v->run->kvm_valid_regs = KVM_SYNC_X86_REGS;
    long ret = Ioctl(v->fd, KVM_RUN, nullptr);
    v->stats.exits++;
    if (ret == -EINTR || ret == -EAGAIN) continue;
    if (ret == -EFAULT) {
      kvm_regs fr;
      GetRegs(v, &fr);
      unsigned long long gpa = 0;
#ifdef KVM_EXIT_MEMORY_FAULT
      if (v->run->exit_reason == KVM_EXIT_MEMORY_FAULT)
        gpa = v->run->memory_fault.gpa;
#endif
      // The guest touched a hole inside a mapped chunk, or wrote to a
      // read-only host page. Natively this would be SIGSEGV.
      Fatal("guest memory fault rip=%#llx gpa=%#llx\n", fr.rip, gpa);
    }
    if (ret) Fatal("KVM_RUN failed: %ld\n", ret);

    kvm_run *run = v->run;
    switch (run->exit_reason) {
      case KVM_EXIT_IO:
        if (run->io.port == kPortSyscall)
          HandleSyscall(v);
        else if (run->io.port == kPortException)
          HandleException(v);
        else
          Fatal("unexpected I/O port %#x\n", run->io.port);
        break;
      case KVM_EXIT_INTR:
        break;
      case KVM_EXIT_SHUTDOWN: {
        kvm_regs sr;
        GetRegs(v, &sr);
        Fatal("guest triple fault rip=%#llx rsp=%#llx\n", sr.rip, sr.rsp);
      }
      default: {
        kvm_regs dr;
        GetRegs(v, &dr);
        Fatal("unexpected exit %u rip=%#llx\n", run->exit_reason, dr.rip);
      }
    }
  }
}

int Init() {
  if (g_vm) return -EBUSY;
  auto *vm = new Vm();
  vm->kvm_fd = open("/dev/kvm", O_RDWR | O_CLOEXEC);
  if (vm->kvm_fd < 0) return -errno;
  if (ioctl(vm->kvm_fd, KVM_GET_API_VERSION, 0) != KVM_API_VERSION)
    return -EINVAL;
  vm->vm_fd = ioctl(vm->kvm_fd, KVM_CREATE_VM, 0);
  if (vm->vm_fd < 0) return -errno;
  vm->max_slots = ioctl(vm->vm_fd, KVM_CHECK_EXTENSION, KVM_CAP_NR_MEMSLOTS);
  if (vm->max_slots <= 0) vm->max_slots = 32;
  vm->run_size = ioctl(vm->kvm_fd, KVM_GET_VCPU_MMAP_SIZE, 0);
  if (vm->run_size <= 0) return -EINVAL;
  ioctl(vm->vm_fd, KVM_SET_TSS_ADDR, kVmxTssGpa);  // Intel only; harmless
  int sync = ioctl(vm->vm_fd, KVM_CHECK_EXTENSION, KVM_CAP_SYNC_REGS);
  vm->sync_regs = sync > 0 && (sync & KVM_SYNC_X86_REGS);

  // 256 entries is more than any current CPU reports.
  size_t sz = sizeof(kvm_cpuid2) + 256 * sizeof(kvm_cpuid_entry2);
  vm->cpuid = static_cast<kvm_cpuid2 *>(calloc(1, sz));
  vm->cpuid->nent = 256;
  if (ioctl(vm->kvm_fd, KVM_GET_SUPPORTED_CPUID, vm->cpuid)) return -errno;

  void *meta = mmap(nullptr, kMetaSize, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);
  if (meta == MAP_FAILED) return -errno;
  vm->meta = static_cast<uint8_t *>(meta);
  g_vm = vm;

  std::lock_guard g(vm->lock);
  long ret = SetMemslotLocked(kMetaGpa, reinterpret_cast<uint64_t>(meta),
                              kMetaSize);
  if (ret) return ret;
  vm->pml4 = static_cast<uint64_t *>(AllocMetaPageLocked(&vm->pml4_gpa));
  vm->idt = static_cast<uint64_t *>(AllocMetaPageLocked(nullptr));
  for (int vec = 0; vec < 32; vec++)
    SetIdtGate(vm->idt, vec,
               reinterpret_cast<uint64_t>(kvm_exception_stubs) + 16 * vec);
  return 0;
}

int EnterGuest() {
  if (!g_vm) return -EINVAL;
  if (t_vcpu) return -EBUSY;
  auto *v = new Vcpu();

  {
    std::lock_guard g(g_vm->lock);
    v->fd = ioctl(g_vm->vm_fd, KVM_CREATE_VCPU, g_vm->next_vcpu_id++);
    if (v->fd < 0) return -errno;
    v->gdt = static_cast<uint64_t *>(AllocMetaPageLocked(nullptr));
    v->tss = static_cast<uint8_t *>(AllocMetaPageLocked(nullptr));
  }
  void *run = mmap(nullptr, g_vm->run_size, PROT_READ | PROT_WRITE, MAP_SHARED,
                   v->fd, 0);
  if (run == MAP_FAILED) return -errno;
  v->run = static_cast<kvm_run *>(run);

  void *host_stack = mmap(nullptr, kHostStackSize, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);
  void *ist = mmap(nullptr, kIstStackSize, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);
  if (host_stack == MAP_FAILED || ist == MAP_FAILED) return -ENOMEM;
  v->host_stack_top = reinterpret_cast<uint64_t>(host_stack) + kHostStackSize;
  BuildGdtAndTss(v, reinterpret_cast<uint64_t>(ist) + kIstStackSize);

  long ret = SetupVcpu(v);
  if (ret) return ret;
  // Everything the guest will touch, including what we just allocated.
  if ((ret = MapCurrentProcess())) return ret;

  t_vcpu = v;
  return kvm_enter(v);  // the host half never returns here
}

Stats GetStats() {
  if (!t_vcpu) return {};
  Stats s = t_vcpu->stats;
  s.chunks = g_vm->chunks;
  return s;
}

}  // namespace junction::kvm
