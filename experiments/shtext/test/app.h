#pragma once
#include <stddef.h>
typedef int (*check_fn)(int);
typedef size_t (*len_fn)(const char *);
struct setting {           // like Postgres's GUC tables
  const char *name;
  int *var;                // pointer to a global in another file
  check_fn check;          // pointer to an app function
  int boot;
};
struct node { int v; struct node *next; int *field; };

extern int work_mem, max_conn, verbose;
extern int slots[16];
extern int *slot_mid;                  // = &slots[5]
extern struct node list_head;
extern const char *const level_names[4];
extern len_fn length_hook;             // = strlen (external)
extern int (*abs_hook)(int);           // = abs (external)
extern struct setting settings[];
extern int nsettings;
extern long gstate[64];
extern volatile int got_signal;

void settings_boot(int seed);
int setting_set(const char *name, int v);
long run_ops(const unsigned char *prog, int n, long acc);
int same_function(check_fn f);
void work_body(unsigned long x);
unsigned long libc_test(int id);
