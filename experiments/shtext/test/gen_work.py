#!/usr/bin/env python3
"""Generates work.c: N conditional branches that update ordinary globals."""
import sys

n = int(sys.argv[1]) if len(sys.argv) > 1 else 1024
print('#include "app.h"\nlong gstate[64];\nvoid work_body(unsigned long x) {')
for i in range(n):
    print(f"  if (x & (1UL << {(i * 7) % 64})) {{ gstate[{(i * 5) % 64}] += {i + 1}; "
          f'__asm__ volatile(""); }} else {{ __asm__ volatile("" ::: "memory"); }}')
print("}")
