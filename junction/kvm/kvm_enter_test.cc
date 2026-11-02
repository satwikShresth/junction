// kvm_enter_test.cc - moves an ordinary glibc program into guest mode
// mid-function and checks that it keeps working: stdio, errno, TLS, heap,
// new mappings, vector code, the vDSO clock and the TSC.
//
// build: make -C junction/kvm      run: ./kvm_enter_test

#include <errno.h>
#include <fcntl.h>
#include <sys/ipc.h>
#include <sys/mman.h>
#include <sys/shm.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#include <x86intrin.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "junction/kvm/kvm.h"

namespace kvm = junction::kvm;

static int failures;
#define CHECK(cond, ...)                                     \
  do {                                                       \
    bool ok_ = (cond);                                       \
    printf("  %-4s ", ok_ ? "ok" : "FAIL");                  \
    printf(__VA_ARGS__);                                     \
    printf("\n");                                            \
    if (!ok_) failures++;                                    \
  } while (0)

static thread_local int tls_counter = 41;

static uint64_t NowNs() {
  timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1000000000ull + ts.tv_nsec;
}

static double SyscallNs(int n) {
  uint64_t t0 = NowNs();
  for (int i = 0; i < n; i++) syscall(SYS_getppid);
  return double(NowNs() - t0) / n;
}

int main() {
  setvbuf(stdout, nullptr, _IOLBF, 0);
  printf("host mode: InGuest=%d\n", kvm::InGuest());
  double host_ns = SyscallNs(200000);
  uint64_t fs_host = _readfsbase_u64();

  int ret = kvm::Init();
  if (ret) {
    printf("kvm::Init failed: %s\n", strerror(-ret));
    return 1;
  }
  uint64_t tsc_before = __rdtsc();
  uint64_t ns_before = NowNs();
  ret = kvm::EnterGuest();
  // ---- everything below runs in guest ring 0 ----
  uint64_t tsc_after = __rdtsc();
  if (ret) {
    printf("kvm::EnterGuest failed: %s\n", strerror(-ret));
    return 1;
  }
  printf("guest mode:\n");
  CHECK(kvm::InGuest(), "running in ring 0 (CS.RPL == 0)");
  CHECK(tsc_after > tsc_before && tsc_after - tsc_before < 3'000'000'000ull,
        "TSC matches host (delta %lu cycles)", tsc_after - tsc_before);
  uint64_t ns_after = NowNs();
  CHECK(ns_after >= ns_before && ns_after - ns_before < 1'000'000'000ull,
        "vDSO clock_gettime continues (delta %lu ns)", ns_after - ns_before);
  CHECK(_readfsbase_u64() == fs_host, "FS base (TLS) unchanged");
  tls_counter++;
  CHECK(tls_counter == 42, "thread_local works");

  errno = 0;
  int fd = open("/nonexistent/kvm-test", O_RDONLY);
  CHECK(fd == -1 && errno == ENOENT, "failed open sets errno=ENOENT");

  fd = open("/proc/self/maps", O_RDONLY);
  char buf[64] = {};
  ssize_t n = fd >= 0 ? read(fd, buf, sizeof(buf) - 1) : -1;
  if (fd >= 0) close(fd);
  CHECK(n > 0, "open+read+close /proc/self/maps (%zd bytes)", n);

  size_t big = 256ull << 20;
  auto *p = static_cast<uint8_t *>(malloc(big));
  CHECK(p != nullptr, "malloc 256 MiB (new mmap)");
  memset(p, 0x5a, big);
  auto *q = static_cast<uint8_t *>(malloc(big));
  memcpy(q, p, big);  // glibc picks its AVX2 memcpy
  CHECK(memcmp(p, q, big) == 0 && q[big - 1] == 0x5a,
        "memset/memcpy/memcmp over 256 MiB");
  free(p);
  free(q);

  // shmat maps memory without going through mmap, so the monitor has not
  // mapped it yet: the first touch takes a guest #PF and maps the chunk.
  kvm::Stats s0 = kvm::GetStats();
  int shmid = shmget(IPC_PRIVATE, 1 << 20, IPC_CREAT | 0600);
  auto *shm = static_cast<volatile uint64_t *>(
      shmat(shmid, reinterpret_cast<void *>(0x600000000000ull), 0));
  bool shm_ok = shm != reinterpret_cast<void *>(-1);
  if (shm_ok) {
    shm[0] = 0x1234;
    shm_ok = shm[0] == 0x1234;
    shmdt(const_cast<uint64_t *>(shm));
  }
  shmctl(shmid, IPC_RMID, nullptr);
  kvm::Stats s1 = kvm::GetStats();
  CHECK(shm_ok && s1.chunk_faults == s0.chunk_faults + 1,
        "first touch of an unmapped chunk faults in (%lu new chunk fault)",
        s1.chunk_faults - s0.chunk_faults);

  errno = 0;
  pid_t pid = fork();
  CHECK(pid == -1 && errno == ENOSYS, "fork() still ENOSYS (milestone M3)");

  double guest_ns = SyscallNs(200000);
  kvm::Stats st = kvm::GetStats();
  printf("syscall cost: host %.0f ns, guest %.0f ns (%.1fx)\n", host_ns,
         guest_ns, guest_ns / host_ns);
  printf("stats: exits=%lu syscalls=%lu chunk_faults=%lu chunks=%lu\n",
         st.exits, st.syscalls, st.chunk_faults, st.chunks);
  printf("%s\n", failures ? "SOME CHECKS FAILED" : "ALL CHECKS PASSED");
  return failures ? 1 : 0;
}
