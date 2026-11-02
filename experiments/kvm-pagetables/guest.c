// guest.c - a tiny ring-0 "kernel" that implements copy-on-write fork with
// page tables it owns. Runs inside the KVM VM created by host.c.
//
// Address layout (virtual == physical below 0x80000, the shared kernel half):
//   0x00000-0x7ffff  identity-mapped kernel half (code, tables, frames)
//   0x100000         private page 1 ("heap")   -> COW after fork
//   0x101000         shared page   (MAP_SHARED) -> stays shared after fork
//   0x102000         private page 2            -> COW after fork, never written

#include <stdint.h>

#define PTE_P (1ull << 0)
#define PTE_RW (1ull << 1)
#define PTE_COW (1ull << 9)      // software bit: copy-on-write
#define PTE_SHARED (1ull << 10)  // software bit: MAP_SHARED, never COW
#define PTE_ADDR 0x000ffffffffff000ull

#define KERNEL_HALF_END 0x80000ull
#define ALLOC_START 0x40000ull
#define NFRAMES (KERNEL_HALF_END >> 12)

#define VA_PRIV1 0x100000ull
#define VA_SHARED 0x101000ull
#define VA_PRIV2 0x102000ull

// ---- reporting: each message is an `out` to port 0x100 + id ----
enum {
  R_CHILD_READ_PRIV1 = 1,
  R_CHILD_FRAME_BEFORE,
  R_CHILD_FRAME_AFTER,
  R_CHILD_READ_AFTER,
  R_CHILD_READ_PRIV2,
  R_CHILD_FRAME_PRIV2,
  R_PARENT_READ_PRIV1,
  R_PARENT_FRAME_PRIV1,
  R_PARENT_READ_SHARED,
  R_PARENT_FRAME_PRIV2,
  R_FAULTS,
  R_COPIES,
  R_RECLAIMS,
  R_BAD_FAULT = 0xff,
};

static inline void report(uint16_t id, uint64_t v) {
  uint32_t val = (uint32_t)v;
  uint16_t port = 0x100 + id;
  __asm__ volatile("outl %0, %1" ::"a"(val), "Nd"(port));
}

// ---- control registers ----
static inline uint64_t read_cr3(void) {
  uint64_t v;
  __asm__ volatile("mov %%cr3, %0" : "=r"(v));
  return v;
}
static inline void write_cr3(uint64_t v) {
  __asm__ volatile("mov %0, %%cr3" ::"r"(v) : "memory");
}
static inline uint64_t read_cr2(void) {
  uint64_t v;
  __asm__ volatile("mov %%cr2, %0" : "=r"(v));
  return v;
}
static inline void invlpg(uint64_t va) {
  __asm__ volatile("invlpg (%0)" ::"r"(va) : "memory");
}

// ---- physical frames: bump allocator + refcounts ----
static uint64_t next_frame = ALLOC_START;
static uint32_t refcnt[NFRAMES];
static uint64_t faults, copies, reclaims;

static void *phys(uint64_t pa) { return (void *)pa; }  // kernel half is identity-mapped

static void zero_page(uint64_t pa) {
  volatile uint64_t *p = phys(pa);
  for (int i = 0; i < 512; i++) p[i] = 0;
}
static void copy_page(uint64_t dst, uint64_t src) {
  volatile uint64_t *d = phys(dst), *s = phys(src);
  for (int i = 0; i < 512; i++) d[i] = s[i];
}
static uint64_t alloc_frame(void) {
  uint64_t pa = next_frame;
  next_frame += 0x1000;
  zero_page(pa);
  refcnt[pa >> 12] = 1;
  return pa;
}

// ---- page table walk (4 levels, 4 KiB pages) ----
static uint64_t *walk(uint64_t cr3, uint64_t va) {
  uint64_t *table = phys(cr3 & PTE_ADDR);
  for (int shift = 39; shift > 12; shift -= 9) {
    uint64_t e = table[(va >> shift) & 511];
    if (!(e & PTE_P)) return 0;
    table = phys(e & PTE_ADDR);
  }
  return &table[(va >> 12) & 511];
}
static uint64_t frame_of(uint64_t cr3, uint64_t va) {
  uint64_t *pte = walk(cr3, va);
  return pte ? (*pte & PTE_ADDR) : 0;
}

// ---- fork: clone the address space, private pages become COW in both ----
// Handles the single PML4/PDPT/PD/PT chain this demo uses; a real kernel
// recurses over all present entries.
static uint64_t fork_address_space(uint64_t parent_cr3) {
  uint64_t pml4 = alloc_frame(), pdpt = alloc_frame(), pd = alloc_frame(),
           pt = alloc_frame();
  ((uint64_t *)phys(pml4))[0] = pdpt | PTE_P | PTE_RW;
  ((uint64_t *)phys(pdpt))[0] = pd | PTE_P | PTE_RW;
  ((uint64_t *)phys(pd))[0] = pt | PTE_P | PTE_RW;

  uint64_t *parent_pt = walk(parent_cr3, 0);  // PTE for va 0 == start of the PT
  uint64_t *child_pt = phys(pt);
  for (int i = 0; i < 512; i++) {
    uint64_t e = parent_pt[i];
    if (!(e & PTE_P)) continue;
    uint64_t va = (uint64_t)i << 12;
    if (va >= KERNEL_HALF_END && (e & PTE_RW) && !(e & PTE_SHARED)) {
      e = (e & ~PTE_RW) | PTE_COW;  // read-only + COW in BOTH tables
      parent_pt[i] = e;
      refcnt[(e & PTE_ADDR) >> 12]++;
    }
    child_pt[i] = e;  // kernel half and shared pages: same frame, as-is
  }
  write_cr3(parent_cr3);  // flush the parent's now read-only entries
  return pml4;
}

// ---- page fault handler (called from the IDT stub in entry.S) ----
void page_fault(uint64_t err) {
  uint64_t va = read_cr2();
  uint64_t *pte = walk(read_cr3(), va);
  faults++;
  if (!pte || !(*pte & PTE_P) || !(err & 2) || !(*pte & PTE_COW)) {
    report(R_BAD_FAULT, va);  // a real kernel would deliver SIGSEGV
    for (;;) __asm__ volatile("hlt");
  }
  uint64_t old = *pte & PTE_ADDR;
  if (refcnt[old >> 12] == 1) {
    // Last user of this frame: no copy needed, just make it writable again.
    *pte = (*pte | PTE_RW) & ~PTE_COW;
    reclaims++;
  } else {
    uint64_t fresh = alloc_frame();
    copy_page(fresh, old);
    refcnt[old >> 12]--;
    *pte = fresh | PTE_P | PTE_RW;
    copies++;
  }
  invlpg(va);
}

// ---- IDT ----
struct idt_gate {
  uint16_t off_lo, sel;
  uint8_t ist, attr;
  uint16_t off_mid;
  uint32_t off_hi, zero;
} __attribute__((packed));

static struct idt_gate idt[256] __attribute__((aligned(16)));
extern void pf_stub(void);

static void init_idt(void) {
  uint64_t h = (uint64_t)pf_stub;
  idt[14] = (struct idt_gate){.off_lo = h & 0xffff, .sel = 0x08, .attr = 0x8e,
                              .off_mid = (h >> 16) & 0xffff, .off_hi = h >> 32};
  struct {
    uint16_t limit;
    uint64_t base;
  } __attribute__((packed)) idtr = {sizeof(idt) - 1, (uint64_t)idt};
  __asm__ volatile("lidt %0" ::"m"(idtr));
}

// ---- the demo ----
#define W(va) (*(volatile uint64_t *)(va))

void kmain(void) {
  init_idt();
  refcnt[0x30] = refcnt[0x31] = refcnt[0x32] = 1;  // frames the host mapped

  uint64_t parent = read_cr3();
  W(VA_PRIV1) = 0xaaaa;
  W(VA_PRIV2) = 0xcccc;
  W(VA_SHARED) = 0x5a5a;

  uint64_t child = fork_address_space(parent);

  // ---- child ----
  write_cr3(child);
  report(R_CHILD_READ_PRIV1, W(VA_PRIV1));                // inherited value
  report(R_CHILD_FRAME_BEFORE, frame_of(child, VA_PRIV1));  // still parent's frame
  W(VA_PRIV1) = 0xbbbb;                                   // -> #PF -> copy
  report(R_CHILD_FRAME_AFTER, frame_of(child, VA_PRIV1));
  report(R_CHILD_READ_AFTER, W(VA_PRIV1));
  report(R_CHILD_READ_PRIV2, W(VA_PRIV2));                // read only: no copy
  report(R_CHILD_FRAME_PRIV2, frame_of(child, VA_PRIV2));
  W(VA_SHARED) = 0x1234;                                  // shared: no fault

  // ---- parent ----
  write_cr3(parent);
  report(R_PARENT_READ_PRIV1, W(VA_PRIV1));
  W(VA_PRIV1) = 0xaaab;                                   // -> #PF -> reclaim
  report(R_PARENT_FRAME_PRIV1, frame_of(parent, VA_PRIV1));
  report(R_PARENT_READ_SHARED, W(VA_SHARED));
  report(R_PARENT_FRAME_PRIV2, frame_of(parent, VA_PRIV2));

  report(R_FAULTS, faults);
  report(R_COPIES, copies);
  report(R_RECLAIMS, reclaims);
}
