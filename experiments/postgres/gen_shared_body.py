#!/usr/bin/env python3
"""Generates shared_body.c for shared_code.c: one function with N conditional
branches that also updates thread-local state, and has no calls, jump tables
or PC-relative data, so one copy of its machine code can run in any uProc.

    gen_shared_body.py [N] > shared_body.c
"""
import sys

n = int(sys.argv[1]) if len(sys.argv) > 1 else 1024
print("extern __thread long state[64];")
print('__attribute__((section("shrsec"), noinline)) void shr_body(unsigned long x) {')
for i in range(n):
    bit, slot = (i * 7) % 64, (i * 5) % 64
    print(f"  if (x & (1UL << {bit})) {{ state[{slot}] += {i + 1}; __asm__ volatile(\"\"); }}"
          f" else {{ state[{slot}] ^= 0; __asm__ volatile(\"\" ::: \"memory\"); }}")
print("}")
