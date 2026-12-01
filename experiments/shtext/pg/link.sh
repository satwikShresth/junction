#!/bin/bash
# Rewrites, checks and links the Postgres server.
#   pg/link.sh SRC WORK      SRC: tree built with pg/shtext-cc; output WORK/postgres
set -e
SRC=${1:?usage: pg/link.sh SRC WORK} WORK=${2:?}
cd "$(dirname "$0")/.."
H=$PWD
rm -rf "$WORK/s" "$WORK/rw"
mkdir -p "$WORK"
python3 pg/collect.py "$SRC/src/backend/postgres.link.json" "$WORK/s" > "$WORK/link.json"
python3 shtext.py rewrite "$WORK/rw" "$WORK"/s/*.s
find "$WORK/rw" -name '*.s' -print0 | xargs -0 -P "$(nproc)" -I{} sh -c 'as -o "${1%.s}.o" "$1"' _ {}
python3 shtext.py check "$WORK"/rw/*.o
gcc -O2 -fPIE -Wall -c -o "$WORK/shtext_rt.o" "$H/shtext_rt.c"
mapfile -t rest < <(python3 -c 'import json,sys; print("\n".join(a for a in json.load(open(sys.argv[1]))["rest"] if not a.startswith("-L")))' "$WORK/link.json")
gcc -pie -Wl,-z,text -Wl,--build-id -o "$WORK/postgres" "$WORK/shtext_rt.o" "$WORK"/rw/*.o "${rest[@]}"
readelf -lW "$WORK/postgres" | grep -E "LOAD|TLS|Type"
