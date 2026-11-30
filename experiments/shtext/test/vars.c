#include <stdlib.h>
#include <string.h>
#include "app.h"
int work_mem = 4096, max_conn = 100, verbose;
int slots[16] = {1, 2, 3, 4, 5, 6, 7, 8};
int *slot_mid = &slots[5];
static struct node tail = {30, NULL, &tail.v};
static struct node middle = {20, &tail, &work_mem};
struct node list_head = {10, &middle, &middle.v};
const char *const level_names[4] = {"debug", "info", "warning", "error"};
len_fn length_hook = strlen;
int (*abs_hook)(int) = abs;
volatile int got_signal;
