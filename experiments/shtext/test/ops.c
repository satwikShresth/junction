#include "app.h"
static long add(long a) { return a + work_mem; }
static long mul(long a) { return a * 3 + *slot_mid; }
static long (*const table[])(long) = {add, mul};  // .data.rel.ro
static long calls_by_op[8];
long run_ops(const unsigned char *prog, int n, long acc) {
  static int depth;  // function-local static
  depth++;
  for (int i = 0; i < n; i++) {
    calls_by_op[prog[i] & 7]++;
    switch (prog[i]) {  // jump table
      case 0: acc = table[0](acc); break;
      case 1: acc = table[1](acc); break;
      case 2: acc ^= max_conn; break;
      case 3: acc += calls_by_op[1]; break;
      case 4: acc -= slots[i & 15]; break;
      case 5: acc = (acc << 1) ^ (acc >> 7); break;
      case 6: acc += list_head.next->next->v++; break;
      case 7: acc += depth; break;
      default: acc = -acc;
    }
  }
  return acc;
}
