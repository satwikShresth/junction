#!/usr/bin/env python3
"""Copies the assembly for everything in the postgres link to one directory
with unique names, and prints the link's remaining arguments (libraries and
flags) as JSON.

    collect.py SRC/src/backend/postgres.link.json OUTDIR
"""
import json
import os
import shutil
import subprocess
import sys

link = json.load(open(sys.argv[1]))
out = sys.argv[2]
os.makedirs(out, exist_ok=True)
top = os.path.realpath(os.path.join(link["cwd"], "../.."))
args, rest, missing, n = link["args"], [], [], 0


def take(obj):
    global n
    s = obj + ".shtext.s"
    if not os.path.exists(s):
        missing.append(obj)
        return
    name = os.path.relpath(os.path.realpath(obj), top)[:-2].replace("/", "__")
    shutil.copy(s, os.path.join(out, name + ".s"))
    n += 1


skip = False
for a in args:
    if skip:
        skip = False
    elif a == "-o":
        skip = True
    elif a.endswith(".o"):
        take(os.path.join(link["cwd"], a))
    elif a.endswith(".a"):
        lib = os.path.join(link["cwd"], a)
        for m in subprocess.check_output(["ar", "t", lib], text=True).split():
            take(os.path.join(os.path.dirname(lib), m))
    else:
        rest.append(a)
if missing:
    print("no assembly for:", *missing[:20], sep="\n  ", file=sys.stderr)
    sys.exit(1)
print(json.dumps({"files": n, "rest": rest}))
