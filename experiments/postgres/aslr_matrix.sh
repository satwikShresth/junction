#!/bin/bash
# Causal test for step 1b of docs/junction-perf-plan.md: do distinct code
# addresses per backend, on their own, cause Junction's extra branch
# mispredictions? Run from a machine that can ssh to both nodes.
#
#   aslr_matrix.sh OUT.csv
#
# Same EXEC_BACKEND binary on Linux, select-only:
#   same      ASLR off (pg_ctl's default): all backends share code addresses
#   distinct  ASLR kept on (keep_aslr.so): each backend has its own
# Points: one server core with 1-16 clients, and 8 cores with 64 clients.
# "code_bases" is the number of distinct postgres text addresses among the
# running client backends; it must be 1 for "same" and = clients for
# "distinct", or the point is not a valid test.
# With ASLR on, a backend can fail to attach shared memory at the
# postmaster's address; such runs are retried and counted in "retries".
# Env: N0, N1, RUNS (2), DURATION (20).
set -e
OUT=${1:?usage: aslr_matrix.sh OUT.csv}
N0=${N0:-satwik@amd111.utah.cloudlab.us}
N1=${N1:-satwik@amd114.utah.cloudlab.us}
RUNS=${RUNS:-2}
DURATION=${DURATION:-20}
D=/local/junction/experiments/postgres
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
n0() { ssh -o BatchMode=yes "$N0" "cd $D && $*"; }
n1() { ssh -o BatchMode=yes "$N1" "$*"; }
PGB="/data/pg/vanilla/bin/pgbench -h 10.10.1.1 -p 5432 -U postgres -M prepared -S"
[ -s "$OUT" ] || echo "variant,cores,clients,run,code_bases,retries,tps,misp_per_txn,kcyc_per_txn,kinstr_per_txn" > "$OUT"

# point VARIANT CORES CLIENTS
point() {
  local v=$1 cores=$2 c=$3 j=$(($3 < 16 ? $3 : 16)) r try
  n1 "$PGB -c $c -j $j -T 8 bench100 > /dev/null 2>&1" || true
  for r in $(seq "$RUNS"); do
    for try in 0 1 2 3 4 5; do
      n1 "$PGB -c $c -j $j -T $DURATION bench100 2>&1" > "$TMP" &
      local bench=$! st bases tps
      sleep 5
      st=$(n0 "sudo perf stat -a -C $cores -e cycles:u,instructions:u,ex_ret_brn_misp:u -x, -o /tmp/aslr.stat -- sleep 10; grep -v '^#' /tmp/aslr.stat")
      bases=$(n0 "for p in \$(pgrep -f '^postgres: postgres bench100'); do sudo grep -m1 'bin/postgres' /proc/\$p/maps | cut -d- -f1; done | sort -u | wc -l")
      wait $bench || true
      tps=$(sed -n 's/^tps = \([0-9.]*\).*/\1/p' "$TMP")
      # A failed connection makes pgbench report errors; don't use that run.
      if [ -n "$tps" ] && ! grep -qiE 'error|fatal|aborted' "$TMP"; then break; fi
      echo "retry $v cores=$cores c=$c: $(grep -iE 'error|fatal|aborted' "$TMP" | head -1)" >&2
      tps=
      sleep 2
    done
    [ -n "$tps" ] || { echo "$v,$cores,$c,$r,,$try,,,," >> "$OUT"; continue; }
    python3 - "$v" "$cores" "$c" "$r" "$bases" "$try" "$tps" "$st" <<'PY' | tee -a "$OUT"
import sys
v, cores, c, r, bases, tries, tps, st = sys.argv[1:]
n = {}
for line in st.splitlines():
    f = line.split(",")
    if len(f) > 2:
        n[f[2]] = float(f[0])
t = float(tps) * 10
get = lambda k: next(x for e, x in n.items() if k in e)
print(f"{v},{cores.replace(',', '+')},{c},{r},{bases},{tries},{float(tps):.0f},"
      f"{get('misp')/t:.0f},{get('cycles')/t/1e3:.1f},{get('instructions')/t/1e3:.1f}")
PY
  done
}

stop() { n0 "./server.sh lexec stop > /dev/null; ./tune_linux.sh off > /dev/null" || true; }

n0 "gcc -O2 -shared -fPIC -o /tmp/keep_aslr.so keep_aslr.c"
for cores in 2 0-7; do
  clients="1 2 4 8 16"
  [ "$cores" = 0-7 ] && clients=64
  for v in same distinct; do
    pre=
    [ "$v" = distinct ] && pre="LD_PRELOAD=/tmp/keep_aslr.so"
    echo "######## $v cores=$cores $(date)" >&2
    n0 "CORES=$cores ./tune_linux.sh on > /dev/null"
    # Only pg_ctl and its children need the shim.
    n0 "CORES=$cores PG_PRELOAD='${pre#LD_PRELOAD=}' ./server.sh lexec ssd start" >&2
    for c in $clients; do point "$v" "$cores" "$c"; done
    stop
  done
done
echo "ASLR-DONE $(date)" >&2
