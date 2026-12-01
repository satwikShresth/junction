// Startup runtime for programs rewritten by shtext.py. It is compiled
// normally (not rewritten) and provides main(); the program's own main is
// compiled as app_main (-Dmain=app_main).
//
//   SHTEXT unset/off  run the code in this process's own image
//   SHTEXT=self       run a fresh copy of the image's read-only segments
//   SHTEXT=tree       (Junction) the first process publishes a copy and
//                     passes its address down in SHTEXT_BASE; its
//                     descendants run the same copy. It must outlive them.
//   SHTEXT_FULLCHECK=1 (with tree) compare all of the published code with this
//                     process's own copy, not just the page with the build ID
//   SHTEXT_POISON=1   overwrite this process's own copy of the rewritten code
//                     with int3, so anything that strays out of the shared
//                     copy crashes (with SHTEXT off it must crash at once)
//
// A real implementation would have Junction's ELF loader map the shared copy.
#define _GNU_SOURCE
#include <elf.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

struct shfix {
  int32_t kind;  // 1: address of TLS data, 2: shared code/rodata, 3: external
  int32_t loc;   // where to store it, relative to the thread pointer
  union {
    int32_t tpoff;
    uintptr_t addr;
  };
};
_Static_assert(sizeof(struct shfix) == 16, "must match shtext.py");

extern const struct shfix __start_shfix[], __stop_shfix[];
extern char __start_shtext_code[], __stop_shtext_code[];
extern const char __ehdr_start[] __attribute__((visibility("hidden")));
extern int app_main(int argc, char **argv, char **envp);

// Where this process's code runs: __ehdr_start, or the shared copy.
static const char *code_base = __ehdr_start;
static size_t ro_len;

// Called by modules' constructors (shtext.py module). Maps an address in this
// image's read-only segments to the copy in use; leaves others alone (e.g.
// when a module has its own hidden function with a server function's name).
void *shtext_translate(void *p) {
  uintptr_t off = (uintptr_t)p - (uintptr_t)__ehdr_start;
  return off < ro_len ? (void *)(code_base + off) : p;
}

static void die(const char *msg) {
  fprintf(stderr, "shtext: %s\n", msg);
  _exit(120);
}

// Length of the read-only segments, which come first in the image.
static size_t ro_length(void) {
  const Elf64_Ehdr *eh = (const Elf64_Ehdr *)__ehdr_start;
  const Elf64_Phdr *ph = (const Elf64_Phdr *)(__ehdr_start + eh->e_phoff);
  size_t end = 0;
  for (int i = 0; i < eh->e_phnum; i++) {
    if (ph[i].p_type != PT_LOAD) continue;
    if (ph[i].p_flags & PF_W) break;
    end = ph[i].p_vaddr + ph[i].p_memsz;
  }
  return end;
}

// Copies the read-only segments one by one (there are unmapped or padding
// gaps between them), keeping their offsets.
static char *publish(size_t len) {
  const Elf64_Ehdr *eh = (const Elf64_Ehdr *)__ehdr_start;
  const Elf64_Phdr *ph = (const Elf64_Phdr *)(__ehdr_start + eh->e_phoff);
  size_t maplen = (len + 4095) & ~4095UL;
  char *p = mmap(NULL, maplen, PROT_READ | PROT_WRITE,
                 MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (p == MAP_FAILED) die("mmap failed");
  for (int i = 0; i < eh->e_phnum; i++) {
    if (ph[i].p_type != PT_LOAD) continue;
    if (ph[i].p_flags & PF_W) break;
    memcpy(p + ph[i].p_vaddr, __ehdr_start + ph[i].p_vaddr, ph[i].p_memsz);
  }
  if (mprotect(p, maplen, PROT_READ | PROT_EXEC)) die("mprotect failed");
  return p;
}

static void poison(void) {
  uintptr_t start = (uintptr_t)__start_shtext_code & ~4095UL;
  uintptr_t end = ((uintptr_t)__stop_shtext_code + 4095) & ~4095UL;
  if (mprotect((void *)start, end - start, PROT_READ | PROT_WRITE | PROT_EXEC))
    die("mprotect for poison failed");
  memset(__start_shtext_code, 0xcc, __stop_shtext_code - __start_shtext_code);
  if (mprotect((void *)start, end - start, PROT_READ | PROT_EXEC))
    die("mprotect after poison failed");
}

int main(int argc, char **argv, char **envp) {
  const char *mode = getenv("SHTEXT");
  const char *inherited = getenv("SHTEXT_BASE");
  const char *base = __ehdr_start;

  if (mode && !strcmp(mode, "tree") && inherited) {
    base = (const char *)strtoull(inherited, NULL, 16);
    // Only run the published copy if it is this program's code. The first
    // page holds the ELF headers and the build ID (link with --build-id),
    // which differs between builds. Comparing all the code instead would
    // fault in this process's whole private copy on every start.
    if (memcmp(base, __ehdr_start, 4096)) die("published code doesn't match this binary");
    if (getenv("SHTEXT_FULLCHECK") &&
        memcmp(base + (__start_shtext_code - __ehdr_start), __start_shtext_code,
               __stop_shtext_code - __start_shtext_code))
      die("published code doesn't match this binary (full check)");
  } else if (mode && (!strcmp(mode, "self") || !strcmp(mode, "tree"))) {
    base = publish(ro_length());
    if (!strcmp(mode, "tree")) {
      char buf[32];
      snprintf(buf, sizeof(buf), "%lx", (unsigned long)base);
      setenv("SHTEXT_BASE", buf, 1);
    }
  } else if (mode && strcmp(mode, "off")) {
    die("SHTEXT must be off, self or tree");
  }
  code_base = base;
  ro_len = ro_length();

  char *tp;
  __asm__("movq %%fs:0, %0" : "=r"(tp));
  for (const struct shfix *f = __start_shfix; f < __stop_shfix; f++) {
    uintptr_t v;
    switch (f->kind) {
      case 1: v = (uintptr_t)(tp + f->tpoff); break;
      case 2: v = f->addr - (uintptr_t)__ehdr_start + (uintptr_t)base; break;
      case 3: v = f->addr; break;
      default: die("bad fixup"); return 1;
    }
    memcpy(tp + f->loc, &v, sizeof(v));
  }

  uintptr_t entry = (uintptr_t)app_main - (uintptr_t)__ehdr_start + (uintptr_t)base;
  if (getenv("SHTEXT_POISON")) poison();
  return ((int (*)(int, char **, char **))entry)(argc, argv, envp);
}
