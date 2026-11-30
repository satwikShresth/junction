#include <string.h>
#include "app.h"
static int ncalls;
static int positive(int v) { ncalls++; return v > 0; }
int boolean(int v) { ncalls += 2; return v == 0 || v == 1; }
struct setting settings[] = {
    {"work_mem", &work_mem, positive, 64},
    {"max_connections", &max_conn, positive, 10},
    {"verbose", &verbose, boolean, 1},
    {"slot", &slots[3], NULL, 7},
};
int nsettings = sizeof(settings) / sizeof(settings[0]);
void settings_boot(int seed) {
  for (struct setting *s = settings; s < settings + nsettings; s++)
    *s->var = s->check == boolean ? seed & 1 : s->boot + seed;
}
int setting_set(const char *name, int v) {
  for (int i = 0; i < nsettings; i++) {
    if (strcmp(settings[i].name, name)) continue;
    if (settings[i].check && !settings[i].check(v)) return -ncalls;
    *settings[i].var = v;
    return ncalls;
  }
  return -1000;
}
// A function's address must be the same from code and from data.
int same_function(check_fn f) { return f == boolean && settings[2].check == f; }
