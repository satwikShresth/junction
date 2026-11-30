#include <errno.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "app.h"
static int compares;
static jmp_buf jb;
static int cmp(const void *a, const void *b) {  // libc calls back into shared code
  compares++;
  return *(const int *)a - *(const int *)b;
}
static void on_signal(int sig) { got_signal += sig; }
static void fail(int v) { longjmp(jb, v); }
unsigned long libc_test(int id) {
  unsigned long h = 5381 + id;
  int n = 50, *v = malloc(n * sizeof(int));
  for (int i = 0; i < n; i++) v[i] = (i * 37 + id * 11) % 101;
  qsort(v, n, sizeof(int), cmp);
  for (int i = 0; i < n; i++) h = h * 33 + v[i];
  free(v);
  if (!compares) h = 0;
  char buf[128];
  int len = snprintf(buf, sizeof(buf), "%s:%d:%.3f", level_names[id & 3], id, id / 7.0);
  for (int i = 0; i < len; i++) h = h * 33 + buf[i];
  errno = 0;
  if (strtol("99999999999999999999", NULL, 10) && errno == ERANGE) h = h * 33 + 1;
  h = h * 33 + length_hook(level_names[2]) + abs_hook(-id);
  len_fn f = strlen;  // address of an external function, from code
  h = h * 33 + (f == length_hook);
  got_signal = 0;
  signal(SIGUSR1, on_signal);
  raise(SIGUSR1);
  h = h * 33 + (got_signal == SIGUSR1);
  int r = setjmp(jb);
  if (r == 0) fail(42);
  h = h * 33 + r;
  fflush(stdout);
  fputs("", stderr);
  return h;
}
