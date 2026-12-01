#!/bin/bash
# Step 1b of docs/junction-perf-plan.md: what does starting a backend cost
# with shared code? Every select transaction opens a new connection
# (pgbench -S -C), directly ("churn") and through pgbouncer on node1
# ("churnpool": 8 processes, 4 server connections each, transaction pooling,
# so client connections don't start backends). Run from a machine that can
# ssh to both nodes.
#
#   churn_matrix.sh OUT.csv
#
#   linux     stock Postgres (fork), tuned
#   jdp       Junction, the EXEC_BACKEND build used before shared code
#   jplain    Junction, ordinary build of the tree the tool rewrites
#   joff      Junction, rewritten by shtext.py, not shared
#   jshared   Junction, rewritten, one shared copy (SHTEXT=tree)
#   jfull     as jshared, but each backend compares all of the shared code
#             with its own copy (SHTEXT_FULLCHECK=1, the old check)
# 8 physical cores, same layout as shared_matrix.sh. Every block starts a
# fresh server and database copy; block order is reversed every other round.
# Records connection time as reported by pgbench, and user- and kernel-mode
# cycles per transaction on the server cores (Linux 0-7, Junction 1-7).
# Env: N0, N1, ROUNDS (3), DURATION (20), SYSTEMS, CHURN_CLIENTS ("1 16 64"),
#      POOL_CLIENTS ("16 64").
set -e
OUT=${1:?usage: churn_matrix.sh OUT.csv}
N0=${N0:-satwik@amd111.utah.cloudlab.us}
N1=${N1:-satwik@amd114.utah.cloudlab.us}
ROUNDS=${ROUNDS:-3}
DURATION=${DURATION:-20}
SYSTEMS=${SYSTEMS:-linux jdp jplain joff jshared jfull}
CHURN_CLIENTS=${CHURN_CLIENTS:-1 16 64}
POOL_CLIENTS=${POOL_CLIENTS:-16 64}
D=/local/junction/experiments/postgres
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
n0() { ssh -n -o BatchMode=yes "$N0" "cd $D && $*"; }
n1() { ssh -n -o BatchMode=yes "$N1" "$*"; }
[ -s "$OUT" ] || echo "system,workload,clients,round,tps,lat_ms,conn_ms,kcyc_user,kcyc_kernel,failed" > "$OUT"

# point SYS WORKLOAD CLIENTS ROUND HOST PORT
point() {
  local sys=$1 wl=$2 c=$3 round=$4 h=$5 p=$6 cores=1-7
  [ "$sys" = linux ] && cores=0-7
  local j=$((c < 32 ? c : 32))
  local pgb="/data/pg/vanilla/bin/pgbench -h $h -p $p -U postgres -M prepared -S -C -c $c -j $j"
  n1 "ulimit -n 4096; $pgb -T 5 bench100 > /dev/null 2>&1" || true
  n1 "ulimit -n 4096; $pgb -T $DURATION bench100 2>&1" > "$TMP" &
  local bench=$! st
  sleep 6
  st=$(n0 "sudo perf stat -a -C $cores -e cycles:u,cycles:k -x, -o /tmp/churn.stat -- sleep 10; grep -v '^#' /tmp/churn.stat")
  wait $bench || true
  python3 - "$sys" "$wl" "$c" "$round" "$TMP" "$st" <<'PY' | tee -a "$OUT"
import re, sys
sys_, wl, c, r, path, st = sys.argv[1:]
out = open(path).read()
f = lambda pat: (re.search(pat, out, re.M) or [None, ""])[1]
tps = f(r"^tps = ([\d.]+)")
if not tps or re.search(r"fatal|aborted", out, re.I):
    print(f"{sys_},{wl},{c},{r},,,,,,")
    print("FAILED:", out[-300:].replace("\n", " | "), file=sys.stderr)
    sys.exit()
n = {}
for l in st.splitlines():
    x = l.split(",")
    if len(x) > 2:
        n[x[2]] = float(x[0])
t = float(tps) * 10
print(f"{sys_},{wl},{c},{r},{float(tps):.0f},{f(r'latency average = ([0-9.]+)')},"
      f"{f(r'average connection time = ([0-9.]+)')},{n['cycles:u']/t/1e3:.0f},"
      f"{n['cycles:k']/t/1e3:.0f},{f(r'failed transactions: (\d+)')}")
PY
}

block() {
  local sys=$1 round=$2 c env srv=jdp h=10.10.1.10 p=5433
  echo "######## round $round $sys $(date)" >&2
  case $sys in
    linux)
      srv=lfork h=10.10.1.1 p=5432
      n0 "CORES=0-7 ./tune_linux.sh on > /dev/null"
      env="CORES=0-7 HUGE_PAGES=on" ;;
    jdp) env="" ;;
    jplain) env="PG_PREFIX=/data/pg/shtext-plain" ;;
    joff) env="PG_PREFIX=/data/pg/shtext JUNCTION_ENV='SHTEXT=off'" ;;
    jshared) env="PG_PREFIX=/data/pg/shtext JUNCTION_ENV='SHTEXT=tree'" ;;
    jfull) env="PG_PREFIX=/data/pg/shtext JUNCTION_ENV='SHTEXT=tree SHTEXT_FULLCHECK=1'" ;;
    *) echo "unknown system $sys" >&2; exit 1 ;;
  esac
  if [ $srv = jdp ]; then env="CORES=0-7 IOK_SIBLING=16 KTHREADS=7 $env"; fi
  n0 "$env ./server.sh $srv ssd start > /dev/null"
  for c in $CHURN_CLIENTS; do point "$sys" churn "$c" "$round" $h $p; done
  n1 "$D/pgbouncer_pool.sh start $h $p 8 4"
  for c in $POOL_CLIENTS; do point "$sys" churnpool "$c" "$round" 127.0.0.1 6440; done
  n1 "$D/pgbouncer_pool.sh stop"
  n0 "$env ./server.sh $srv stop > /dev/null"
  if [ $srv = lfork ]; then n0 "./tune_linux.sh off > /dev/null"; fi
  n0 "./server.sh nic linux"
}

read -ra systems <<< "$SYSTEMS"
for round in $(seq "$ROUNDS"); do
  for ((i = 0; i < ${#systems[@]}; i++)); do
    k=$i
    if [ $((round % 2)) = 0 ]; then k=$((${#systems[@]} - 1 - i)); fi
    block "${systems[$k]}" "$round"
  done
done
echo "CHURN-DONE $(date)" >&2
