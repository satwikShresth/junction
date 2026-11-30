#!/bin/bash
# Step 1b of docs/junction-perf-plan.md: Postgres on Junction with one shared
# copy of the server's code vs. one copy per backend vs. tuned Linux. Run from
# a machine that can ssh to both nodes.
#
#   shared_matrix.sh OUT.csv
#
#   linux     stock Postgres (fork), tuned: pinned NIC queues, huge pages
#   jdp       Junction, the EXEC_BACKEND build used so far
#   jplain    Junction, the ordinary build of the tree the tool rewrites
#   joff      Junction, rewritten by shtext.py, not shared
#   jshared   Junction, rewritten, one shared copy (SHTEXT=tree, no poison)
# Same 8 physical cores throughout (Junction: 7 kthreads on cores 1-7,
# iokernel on core 0 and its hyperthread). Every block starts a fresh server
# with a fresh copy of the database. Block order is reversed every other
# round, so drift doesn't favour one system.
# Records TPS, latency, and user-mode cycles, instructions and branch
# mispredictions per transaction on the server cores (0-7 on Linux, 1-7 on
# Junction).
# Env: N0, N1, ROUNDS (3), DURATION (20), SYSTEMS, SELECT_CLIENTS ("1 16 64
# 256"), TPCB_CLIENTS ("16 64").
set -e
OUT=${1:?usage: shared_matrix.sh OUT.csv}
N0=${N0:-satwik@amd111.utah.cloudlab.us}
N1=${N1:-satwik@amd114.utah.cloudlab.us}
ROUNDS=${ROUNDS:-3}
DURATION=${DURATION:-20}
SYSTEMS=${SYSTEMS:-linux jdp jplain joff jshared}
SELECT_CLIENTS=${SELECT_CLIENTS:-1 16 64 256}
TPCB_CLIENTS=${TPCB_CLIENTS:-16 64}
D=/local/junction/experiments/postgres
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
n0() { ssh -n -o BatchMode=yes "$N0" "cd $D && $*"; }
n1() { ssh -n -o BatchMode=yes "$N1" "$*"; }
[ -s "$OUT" ] || echo "system,workload,clients,round,tps,lat_ms,misp_per_txn,kcyc_per_txn,kinstr_per_txn" > "$OUT"

# point SYS WORKLOAD CLIENTS ROUND
point() {
  local sys=$1 wl=$2 c=$3 round=$4 h=10.10.1.10 p=5433 cores=1-7 extra=-S
  [ "$sys" = linux ] && h=10.10.1.1 p=5432 cores=0-7
  [ "$wl" = tpcb ] && extra=
  local j=$((c < 16 ? c : 16))
  local pgb="/data/pg/vanilla/bin/pgbench -h $h -p $p -U postgres -M prepared $extra -c $c -j $j"
  n1 "ulimit -n 4096; $pgb -T 8 bench100 > /dev/null 2>&1" || true
  n1 "ulimit -n 4096; $pgb -T $DURATION bench100 2>&1" > "$TMP" &
  local bench=$! st
  sleep 6
  st=$(n0 "sudo perf stat -a -C $cores -e cycles:u,instructions:u,ex_ret_brn_misp:u -x, -o /tmp/shared.stat -- sleep 10; grep -v '^#' /tmp/shared.stat")
  wait $bench || true
  python3 - "$sys" "$wl" "$c" "$round" "$TMP" "$st" <<'PY' | tee -a "$OUT"
import re, sys
sys_, wl, c, r, path, st = sys.argv[1:]
out = open(path).read()
tps = re.search(r"^tps = ([\d.]+)", out, re.M)
if not tps or re.search(r"error|fatal|aborted", out, re.I):
    print(f"{sys_},{wl},{c},{r},,,,,")
    print("FAILED:", out[-300:].replace("\n", " | "), file=sys.stderr)
    sys.exit()
tps = float(tps.group(1))
lat = re.search(r"latency average = ([\d.]+)", out).group(1)
n = {}
for l in st.splitlines():
    f = l.split(",")
    if len(f) > 2:
        n[f[2]] = float(f[0])
t = tps * 10
print(f"{sys_},{wl},{c},{r},{tps:.0f},{lat},{n['ex_ret_brn_misp:u']/t:.0f},"
      f"{n['cycles:u']/t/1e3:.1f},{n['instructions:u']/t/1e3:.1f}")
PY
}

block() {
  local sys=$1 round=$2 c env srv=jdp
  echo "######## round $round $sys $(date)" >&2
  case $sys in
    linux)
      srv=lfork
      n0 "CORES=0-7 ./tune_linux.sh on > /dev/null"
      env="CORES=0-7 HUGE_PAGES=on" ;;
    jdp) env="" ;;
    jplain) env="PG_PREFIX=/data/pg/shtext-plain" ;;
    joff) env="PG_PREFIX=/data/pg/shtext JUNCTION_ENV='SHTEXT=off'" ;;
    jshared) env="PG_PREFIX=/data/pg/shtext JUNCTION_ENV='SHTEXT=tree'" ;;
  esac
  [ $srv = jdp ] && env="CORES=0-7 IOK_SIBLING=16 KTHREADS=7 $env"
  n0 "$env ./server.sh $srv ssd start > /dev/null"
  for c in $SELECT_CLIENTS; do point "$sys" select "$c" "$round"; done
  for c in $TPCB_CLIENTS; do point "$sys" tpcb "$c" "$round"; done
  n0 "$env ./server.sh $srv stop > /dev/null"
  [ $srv = lfork ] && n0 "./tune_linux.sh off > /dev/null"
  n0 "./server.sh nic linux"
}

for round in $(seq "$ROUNDS"); do
  order=$SYSTEMS
  [ $((round % 2)) = 0 ] && order=$(echo "$SYSTEMS" | tr ' ' '\n' | tail -r 2> /dev/null || echo "$SYSTEMS" | tr ' ' '\n' | tac)
  for sys in $order; do block "$sys" "$round"; done
done
echo "SHARED-DONE $(date)" >&2
