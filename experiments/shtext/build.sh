#!/bin/bash
# Builds test/ twice, with the same compiler flags: OUT/plain (ordinary GCC)
# and OUT/shtext (rewritten by shtext.py, with shtext_rt.c).
#   build.sh OUT [BRANCHES]
# Env: OPT (-O2).
set -e
OUT=${1:?usage: build.sh OUT [BRANCHES]}
BRANCHES=${2:-1024}
OPT=${OPT:--O2}
cd "$(dirname "$0")"
CFLAGS="$OPT -fPIE -fno-common -ftls-model=local-exec -mno-direct-extern-access"
CFLAGS+=" -fno-if-conversion -fno-if-conversion2 -Wall -Itest"
rm -rf "$OUT"; mkdir -p "$OUT/s" "$OUT/rw"
python3 test/gen_work.py "$BRANCHES" > "$OUT/work.c"
SRCS="test/main.c test/vars.c test/settings.c test/ops.c test/libc_test.c $OUT/work.c"
# shellcheck disable=SC2086
gcc $CFLAGS -pie -o "$OUT/plain" $SRCS
for c in $SRCS; do
  # shellcheck disable=SC2086
  gcc $CFLAGS -Dmain=app_main -S -o "$OUT/s/$(basename "$c" .c).s" "$c"
done
python3 shtext.py rewrite "$OUT/rw" "$OUT"/s/*.s
for s in "$OUT"/rw/*.s; do gcc -c -o "${s%.s}.o" "$s"; done
python3 shtext.py check "$OUT"/rw/*.o
gcc -O2 -fPIE -Wall -c -o "$OUT/shtext_rt.o" shtext_rt.c
gcc -pie -Wl,-z,text -Wl,--build-id -o "$OUT/shtext" "$OUT/shtext_rt.o" "$OUT"/rw/*.o
