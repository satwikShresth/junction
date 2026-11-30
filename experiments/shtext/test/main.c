// Multi-file test for shtext.py (see build.sh). The parent spawns NPROCS
// copies of itself; each mixes its id into every kind of global the program
// has, yielding to the others throughout, and prints a digest. The digest
// depends only on the id, so it must match the plain GCC build's.
//
//   prog NPROCS CALLS
#define _GNU_SOURCE
#include <sched.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include "app.h"

extern char **environ;
extern int boolean(int);

static unsigned long digest(int id, long calls) {
  static const unsigned long in[2] = {0x5555555555555555UL, 0x3333333333333333UL};
  static const unsigned char prog[] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 1, 0, 6, 3};
  unsigned long h = libc_test(id);
  settings_boot(id + 1);
  sched_yield();
  long acc = id;
  for (int i = 0; i < 20; i++) {
    acc = run_ops(prog, sizeof(prog), acc);
    sched_yield();
  }
  h = h * 33 + acc;
  h = h * 33 + setting_set("work_mem", 1000 + id);
  sched_yield();
  h = h * 33 + setting_set("verbose", 5);
  h = h * 33 + work_mem + max_conn * 3 + verbose * 5 + slots[3] * 7 + *slot_mid;
  list_head.next->v += id;
  sched_yield();
  h = h * 33 + *list_head.field + *list_head.next->field + *list_head.next->next->field;
  h = h * 33 + same_function(boolean);
  for (int s = 0; s < 64; s++) gstate[s] = id * 1000L + s;
  for (long i = 0; i < calls; i++) {
    work_body(in[i & 1]);
    sched_yield();
  }
  for (int s = 0; s < 64; s++) h = h * 33 + gstate[s];
  return h;
}

int main(int argc, char **argv) {
  if (argc == 4 && !strcmp(argv[1], "child")) {
    int id = atoi(argv[2]);
    unsigned long h = digest(id, atol(argv[3]));
    printf("digest %d %016lx\n", id, h);
    fprintf(stderr, "where %d code=%p data=%p\n", id, (void *)work_body, (void *)gstate);
    return 0;
  }
  int n = argc == 3 ? atoi(argv[1]) : 0;
  if (n < 1 || n > 64) {
    fprintf(stderr, "usage: %s NPROCS CALLS\n", argv[0]);
    return 2;
  }
  pid_t pid[64];
  struct timespec t0, t1;
  clock_gettime(CLOCK_MONOTONIC, &t0);
  for (int i = 0; i < n; i++) {
    char id[16];
    snprintf(id, sizeof(id), "%d", i);
    char *av[] = {argv[0], "child", id, argv[2], NULL};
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
  fprintf(stderr, "RESULT procs=%d bad=%d ns_per_call=%.0f\n", n, bad,
          ((t1.tv_sec - t0.tv_sec) * 1e9 + (t1.tv_nsec - t0.tv_nsec)) /
              ((double)n * atol(argv[2])));
  return bad != 0;
}
