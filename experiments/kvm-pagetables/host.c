// host.c - minimal proof that a process can own its own page tables via KVM
// and implement copy-on-write fork inside them.
//
// The host only builds the *parent's* page table (table A) and starts a vCPU
// in 64-bit ring 0. Everything fork-related -- cloning the table, marking
// private pages copy-on-write, handling page faults, copying frames -- is done
// by the guest kernel in guest.c, without any help from the host kernel.
//
// build: make        run: ./host guest.bin

#include <fcntl.h>
#include <linux/kvm.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#define MEM_SIZE 0x200000  // 2 MiB of guest-physical memory
#define GDT_GPA 0x500
#define CODE_GPA 0x1000
#define STACK_TOP 0xf000

// Parent page table (guest-physical); the guest allocates the child's itself.
#define PML4_A 0x10000
#define PDPT_A 0x11000
#define PD_A 0x12000
#define PT_A 0x13000

// Data frames
#define FRAME_PRIV1 0x30000
#define FRAME_PRIV2 0x31000
#define FRAME_SHARED 0x32000

#define VA_PRIV1 0x100000
#define VA_SHARED 0x101000
#define VA_PRIV2 0x102000
#define KERNEL_HALF_END 0x80000

#define PTE_P 0x1
#define PTE_RW 0x2
#define PTE_SHARED (1ull << 10)  // software bit, must match guest.c

static void die(const char *msg) {
  perror(msg);
  exit(1);
}

static uint64_t *pg(uint8_t *mem, uint64_t gpa) {
  return (uint64_t *)(mem + gpa);
}

static void build_parent_table(uint8_t *mem) {
  pg(mem, PML4_A)[0] = PDPT_A | PTE_P | PTE_RW;
  pg(mem, PDPT_A)[0] = PD_A | PTE_P | PTE_RW;
  pg(mem, PD_A)[0] = PT_A | PTE_P | PTE_RW;
  uint64_t *pte = pg(mem, PT_A);
  // Kernel half: identity-map code, tables, frames and the frame allocator.
  for (uint64_t va = 0; va < KERNEL_HALF_END; va += 0x1000)
    pte[va >> 12] = va | PTE_P | PTE_RW;
  pte[VA_PRIV1 >> 12] = FRAME_PRIV1 | PTE_P | PTE_RW;
  pte[VA_PRIV2 >> 12] = FRAME_PRIV2 | PTE_P | PTE_RW;
  pte[VA_SHARED >> 12] = FRAME_SHARED | PTE_P | PTE_RW | PTE_SHARED;
}

static void setup_long_mode(int vcpu, uint8_t *mem) {
  // Interrupt delivery reloads CS/SS from the GDT, so the guest needs a real one.
  uint64_t *gdt = pg(mem, GDT_GPA);
  gdt[0] = 0;
  gdt[1] = 0x00af9a000000ffffull;  // 64-bit code, ring 0
  gdt[2] = 0x00cf92000000ffffull;  // data, ring 0

  struct kvm_sregs sregs;
  if (ioctl(vcpu, KVM_GET_SREGS, &sregs) < 0) die("KVM_GET_SREGS");

  struct kvm_segment code = {
      .base = 0, .limit = 0xffffffff, .selector = 1 << 3, .present = 1,
      .type = 11, .dpl = 0, .db = 0, .s = 1, .l = 1, .g = 1};
  struct kvm_segment data = code;
  data.type = 3;
  data.l = 0;
  data.db = 1;
  data.selector = 2 << 3;

  sregs.cs = code;
  sregs.ds = sregs.es = sregs.fs = sregs.gs = sregs.ss = data;
  sregs.gdt.base = GDT_GPA;
  sregs.gdt.limit = 3 * 8 - 1;
  sregs.cr3 = PML4_A;
  sregs.cr4 = 1 << 5;                                          // PAE
  // PE ET NE PG, plus WP: without it ring-0 writes ignore read-only PTEs and
  // copy-on-write never faults.
  sregs.cr0 = (1u << 0) | (1u << 4) | (1u << 5) | (1u << 16) | (1u << 31);
  sregs.efer = (1 << 8) | (1 << 10);                           // LME | LMA
  if (ioctl(vcpu, KVM_SET_SREGS, &sregs) < 0) die("KVM_SET_SREGS");

  struct kvm_regs regs = {.rip = CODE_GPA, .rsp = STACK_TOP, .rflags = 2};
  if (ioctl(vcpu, KVM_SET_REGS, &regs) < 0) die("KVM_SET_REGS");
}

static const char *label(int id) {
  switch (id) {
    case 1: return "child  reads private @0x100000";
    case 2: return "child  frame for 0x100000 (before write)";
    case 3: return "child  frame for 0x100000 (after write)";
    case 4: return "child  reads private @0x100000 (after write)";
    case 5: return "child  reads private2 @0x102000";
    case 6: return "child  frame for 0x102000 (read only)";
    case 7: return "parent reads private @0x100000";
    case 8: return "parent frame for 0x100000 (after write)";
    case 9: return "parent reads shared @0x101000";
    case 10: return "parent frame for 0x102000";
    case 11: return "page faults taken";
    case 12: return "frames copied";
    case 13: return "frames reclaimed without copy";
    case 0xff: return "UNEXPECTED FAULT at";
    default: return "?";
  }
}

int main(int argc, char **argv) {
  if (argc != 2) {
    fprintf(stderr, "usage: %s guest.bin\n", argv[0]);
    return 1;
  }

  int kvm = open("/dev/kvm", O_RDWR | O_CLOEXEC);
  if (kvm < 0) die("open /dev/kvm");
  int vm = ioctl(kvm, KVM_CREATE_VM, 0);
  if (vm < 0) die("KVM_CREATE_VM");

  // Guest-physical memory is just a chunk of this process's own memory.
  uint8_t *mem = mmap(NULL, MEM_SIZE, PROT_READ | PROT_WRITE,
                      MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
  if (mem == MAP_FAILED) die("mmap");
  struct kvm_userspace_memory_region region = {
      .slot = 0, .guest_phys_addr = 0, .memory_size = MEM_SIZE,
      .userspace_addr = (uint64_t)mem};
  if (ioctl(vm, KVM_SET_USER_MEMORY_REGION, &region) < 0)
    die("KVM_SET_USER_MEMORY_REGION");

  FILE *f = fopen(argv[1], "rb");
  if (!f) die("open guest.bin");
  size_t n = fread(mem + CODE_GPA, 1, STACK_TOP - CODE_GPA, f);
  fclose(f);

  build_parent_table(mem);

  int vcpu = ioctl(vm, KVM_CREATE_VCPU, 0);
  if (vcpu < 0) die("KVM_CREATE_VCPU");
  int run_size = ioctl(kvm, KVM_GET_VCPU_MMAP_SIZE, 0);
  struct kvm_run *run =
      mmap(NULL, run_size, PROT_READ | PROT_WRITE, MAP_SHARED, vcpu, 0);
  if (run == MAP_FAILED) die("mmap kvm_run");
  setup_long_mode(vcpu, mem);

  printf("loaded %zu bytes of guest kernel; parent on table A\n", n);
  for (;;) {
    if (ioctl(vcpu, KVM_RUN, 0) < 0) die("KVM_RUN");
    switch (run->exit_reason) {
      case KVM_EXIT_IO: {
        uint32_t v = *(uint32_t *)((uint8_t *)run + run->io.data_offset);
        printf("  %-46s = 0x%x\n", label(run->io.port - 0x100), v);
        break;
      }
      case KVM_EXIT_HLT:
        printf("guest halted\n");
        printf("host view of original frames: private1=0x%lx private2=0x%lx "
               "shared=0x%lx\n",
               *pg(mem, FRAME_PRIV1), *pg(mem, FRAME_PRIV2),
               *pg(mem, FRAME_SHARED));
        return 0;
      case KVM_EXIT_SHUTDOWN:
        fprintf(stderr, "guest triple-faulted (KVM_EXIT_SHUTDOWN)\n");
        return 1;
      default:
        fprintf(stderr, "unexpected exit %d\n", run->exit_reason);
        return 1;
    }
  }
}
