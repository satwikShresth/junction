#!/bin/bash
# Step 1a of docs/junction-perf-plan.md: throughput vs. number of server
# backends behind transaction pooling, Junction vs. tuned Linux. Run from a
# machine that can ssh to both nodes.
#
#   pool_matrix.sh OUT.csv
#
# 64 pgbench clients connect to pgbouncer_pool.sh on node1 (one pgbouncer
# process per server core, each with POOL server connections), select-only
# and TPC-B. For each point it also counts user-mode branch mispredictions
# per transaction on the server cores. Junction: 7 runtime kthreads (cores
# 1-7, iokernel on core 0 + its hyperthread). Linux: stock Postgres on cores
# 0-7, tuned (tune_linux.sh, huge pages). "direct" = no pooler.
# Env: N0, N1, RUNS (2), DURATION (20).
set -e
OUT=${1:?usage: pool_matrix.sh OUT.csv}
N0=${N0:-satwik@amd111.utah.cloudlab.us}
N1=${N1:-satwik@amd114.utah.cloudlab.us}
RUNS=${RUNS:-2}
DURATION=${DURATION:-20}
D=/local/junction/experiments/postgres
B=/data/pg/vanilla/bin
n0() { ssh -o BatchMode=yes "$N0" "cd $D && $*"; }
n1() { ssh -o BatchMode=yes "$N1" "$*"; }
[ -s "$OUT" ] || echo "system,backends,workload,run,tps,lat_ms,misp_per_txn,kcyc_per_txn" > "$OUT"

# point SYS BACKENDS_LABEL HOST PORT STAT_CORES WORKLOAD
point() {
  local sys=$1 label=$2 h=$3 p=$4 cores=$5 wl=$6 extra=-S
  [ "$wl" = tpcb ] && extra=
  n1 "$B/pgbench -h $h -p $p -U postgres -M prepared $extra -c 64 -j 16 -T 8 bench100 > /dev/null 2>&1" || true
  for r in $(seq "$RUNS"); do
    n1 "$B/pgbench -h $h -p $p -U postgres -M prepared $extra -c 64 -j 16 -T $DURATION bench100 2>&1" > /tmp/pool.out &
    local bench=$!
    sleep 5
    local st
    st=$(n0 "sudo perf stat -a -C $cores -e cycles:u,ex_ret_brn_misp:u -x, -o /tmp/pool.stat -- sleep 10 && grep -v '^#' /tmp/pool.stat")
    wait $bench || true
    local tps lat cyc misp
    tps=$(sed -n 's/^tps = \([0-9.]*\).*/\1/p' /tmp/pool.out)
    lat=$(sed -n 's/^latency average = \([0-9.]*\) ms/\1/p' /tmp/pool.out)
    cyc=$(awk -F, '/cycles/{print $1}' <<< "$st")
    misp=$(awk -F, '/misp/{print $1}' <<< "$st")
    if [ -n "$tps" ]; then
      local m k
      m=$(python3 -c "print(round($misp/($tps*10)))")
      k=$(python3 -c "print(round($cyc/($tps*10)/1000, 1))")
      echo "$sys,$label,$wl,$r,$tps,$lat,$m,$k" >> "$OUT"
      printf "%-6s backends=%-7s %-6s run=%s tps=%-10s misp/txn=%-5s kcyc/txn=%s\n" "$sys" "$label" "$wl" "$r" "$tps" "$m" "$k"
    else
      echo "$sys,$label,$wl,$r,0,,," >> "$OUT"
      echo "$sys backends=$label $wl run=$r FAILED: $(tail -2 /tmp/pool.out | tr '\n' ' ')"
    fi
  done
}

# sweep SYS SERVER_HOST SERVER_PORT INSTANCES STAT_CORES POOL...
sweep() {
  local sys=$1 h=$2 p=$3 n=$4 cores=$5; shift 5
  for wl in select tpcb; do
    point "$sys" direct "$h" "$p" "$cores" "$wl"
  done
  for pool in "$@"; do
    n1 "$D/pgbouncer_pool.sh start $h $p $n $pool"
    for wl in select tpcb; do
      point "$sys" $((n * pool)) 127.0.0.1 6440 "$cores" "$wl"
    done
    n1 "$D/pgbouncer_pool.sh stop"
  done
}

echo "######## linux $(date)"
n0 "CORES=0-7 ./tune_linux.sh on > /dev/null"
n0 "CORES=0-7 HUGE_PAGES=on ./server.sh lfork ssd start > /dev/null"
sweep linux 10.10.1.1 5432 8 0-7 1 2 4 8
n0 "./server.sh lfork stop > /dev/null; ./tune_linux.sh off > /dev/null; ./server.sh nic linux > /dev/null"

echo "######## junction $(date)"
n0 "CORES=0-7 IOK_SIBLING=16 KTHREADS=7 ./server.sh jdp ssd start > /dev/null"
sweep jdp 10.10.1.10 5433 7 1-7 1 2 4 8
n0 "./server.sh jdp stop > /dev/null; ./server.sh nic linux > /dev/null"
echo "POOL-DONE $(date)"
