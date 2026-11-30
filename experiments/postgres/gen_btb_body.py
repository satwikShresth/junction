#!/usr/bin/env python3
"""Generates btb_body.c for btb_alias.c: one function with N conditional
branches (default 4096), each testing a different bit of its argument, and
no calls, data references or jump tables, so its machine code can be copied
to any address and still run.

    gen_btb_body.py [N] > btb_body.c
"""
import sys

n = int(sys.argv[1]) if len(sys.argv) > 1 else 4096
print('__attribute__((section("btbsec"), noinline)) long btb_body(unsigned long x) {')
print("  long acc = 0;")
for i in range(n):
    bit = (i * 7) % 64
    # The empty asm keeps each test a real branch (no cmov / setcc).
    print(f"  if (x & (1UL << {bit})) {{ acc += {i}; __asm__ volatile(\"\"); }}"
          f" else {{ acc ^= {i}; __asm__ volatile(\"\"); }}")
print("  return acc;")
print("}")
