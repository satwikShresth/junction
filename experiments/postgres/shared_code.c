// Step 1b prototype (docs/junction-perf-plan.md): can uProcs run one shared
// copy of the code, each with its own data, and does that remove the extra
// branch mispredictions?
//
//   shared_code private|shared NPROCS CALLS
//
// The parent copies shr_body() to one address, then spawns NPROCS copies of
// this program. Each calls the function CALLS times, yielding after every
// call so that uProcs on one kthread alternate:
//   private  each uProc calls the copy in its own executable image
//   shared   all uProcs call the parent's copy (one address space, so it is
//            mapped for them too)
// shr_body's data is thread-local: the code reaches it through %fs, which
// Junction switches per thread, so it stays per-uProc in both modes. Each
// child starts from a different seed and checks its final state exactly;
// any sharing of data between uProcs makes it fail.
//
// Only works in Junction: on Linux the children don't see the parent's copy.
// Build (local-exec TLS, so no PC-relative references to state):
//   gcc -O1 -fno-if-conversion -fno-if-conversion2 -ftls-model=local-exec
//       -o shared_code shared_code.c shared_body.c
#define _GNU_SOURCE
#include <sched.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>

extern char **environ;
extern void shr_body(unsigned long x);
extern char __start_shrsec[], __stop_shrsec[];
__thread long state[64];

typedef void (*fn_t)(unsigned long);
static const unsigned long kIn[2] = {0x5555555555555555UL, 0x3333333333333333UL};

static int child(int id, fn_t fn, long calls) {
  long delta[2][64];
  // What one call adds for each input, from this uProc's own copy.
  for (int k = 0; k < 2; k++) {
    memset(state, 0, sizeof(state));
    shr_body(kIn[k]);
    memcpy(delta[k], state, sizeof(state));
  }
  for (int s = 0; s < 64; s++) state[s] = 1000003L * (id + 1) + s;
  for (long i = 0; i < calls; i++) {
    fn(kIn[i & 1]);
    sched_yield();
  }
  long odd = calls / 2, even = calls - odd;
  for (int s = 0; s < 64; s++) {
    long want = 1000003L * (id + 1) + s + even * delta[0][s] + odd * delta[1][s];
    if (state[s] != want) {
      fprintf(stderr, "child %d: state[%d]=%ld, want %ld\n", id, s, state[s], want);
      return 1;
    }
  }
  printf("child %d ok: fn=%p state=%p\n", id, (void *)fn, (void *)state);
  return 0;
}

int main(int argc, char **argv) {
  if (argc == 5 && !strcmp(argv[1], "child")) {
    uintptr_t addr = strtoull(argv[3], NULL, 16);
    return child(atoi(argv[2]), addr ? (fn_t)addr : shr_body, atol(argv[4]));
  }
  if (argc != 4) {
    fprintf(stderr, "usage: %s private|shared NPROCS CALLS\n", argv[0]);
    return 2;
  }
  int shared = !strcmp(argv[1], "shared"), n = atoi(argv[2]);
  size_t len = (size_t)(__stop_shrsec - __start_shrsec);
  char addr[32] = "0";
  if (shared) {
    void *p = mmap(NULL, len, PROT_READ | PROT_WRITE | PROT_EXEC,
                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) {
      perror("mmap");
      return 1;
    }
    memcpy(p, __start_shrsec, len);
    snprintf(addr, sizeof(addr), "%lx", (unsigned long)p);
  }
  pid_t pid[64];
  if (n < 1 || n > 64) return 2;
  struct timespec t0, t1;
  clock_gettime(CLOCK_MONOTONIC, &t0);
  for (int i = 0; i < n; i++) {
    char id[16];
    snprintf(id, sizeof(id), "%d", i);
    char *av[] = {argv[0], "child", id, addr, argv[3], NULL};
    int err = posix_spawn(&pid[i], argv[0], NULL, NULL, av, environ);
    if (err) {
      fprintf(stderr, "posix_spawn: %s\n", strerror(err));
      return 1;
    }
  }
  int bad = 0;
  for (int i = 0; i < n; i++) {
    int st = 0;
    if (waitpid(pid[i], &st, 0) != pid[i] || !WIFEXITED(st) || WEXITSTATUS(st)) bad++;
  }
  clock_gettime(CLOCK_MONOTONIC, &t1);
  double secs = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9;
  printf("RESULT mode=%s procs=%d len=%zu bad=%d ns_per_call=%.0f\n", argv[1], n,
         len, bad, secs * 1e9 / ((double)n * atol(argv[3])));
  return bad != 0;
}
