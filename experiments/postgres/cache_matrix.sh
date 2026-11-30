#!/bin/bash
# Step 0 of docs/junction-perf-plan.md: do Postgres backends lose cache
# locality under Junction? Run from a machine that can ssh to both nodes.
#
#   cache_matrix.sh
#
# A. Same 8 cores, 64 clients, select and TPC-B: L-exec (same Postgres binary
#    and the same SysV shared memory without huge pages as Junction; pinned
#    NIC interrupts) vs. J-dp with 7 runtime cores. Records TPS, cache
#    counters on the server cores (cache_stat.sh) and, for Junction, the
#    Caladan scheduler counters (steals, remote wakes, migrations).
# B. L3 test, select, 16 clients, 2 server cores: cores 2,3 share one L3;
#    cores 3,4 are in different L3s. Junction (2 kthreads) and Linux on both.
#    If Junction loses much more than Linux when its cores don't share an
#    L3, uThread migration is costing it cache locality.
#
# Results: TPS and Caladan counters in node1:/data/results/cache/, cache
# counters in node0:/data/profiles/cache/. Analyse with cache_analyze.py.
# Env: N0, N1 (ssh targets), SECS (measurement window, 10).
set -e
N0=${N0:-satwik@amd111.utah.cloudlab.us}
N1=${N1:-satwik@amd114.utah.cloudlab.us}
SECS=${SECS:-10}
D=/local/junction/experiments/postgres
R=/data/results/cache
n0() { ssh -o BatchMode=yes "$N0" "cd $D && $*"; }
n1() { ssh -o BatchMode=yes "$N1" "$*"; }

# point NAME SYS WORKLOAD CLIENTS STAT_CORES
point() {
  local name=$1 sys=$2 wl=$3 c=$4 cores=$5
  local h=10.10.1.1 p=5432 extra=-S
  [ "$sys" = jdp ] && h=10.10.1.10 p=5433
  [ "$wl" = tpcb ] && extra=
  echo "== $name"
  n1 "mkdir -p $R; /data/pg/vanilla/bin/pgbench -h $h -p $p -U postgres -M prepared $extra -c $c -j $((c < 16 ? c : 16)) -T 10 bench100 > /dev/null 2>&1"
  n1 "/data/pg/vanilla/bin/pgbench -h $h -p $p -U postgres -M prepared $extra -c $c -j $((c < 16 ? c : 16)) -T $((SECS + 20)) bench100 2>&1 | grep '^tps' > $R/$name.tps" &
  local bench=$!
  sleep 8
  if [ "$sys" = jdp ]; then
    n1 "python3 $D/caladan_stats.py $h $SECS $R/$name.caladan > /dev/null" &
  fi
  n0 "CORES=$cores ./cache_stat.sh $name $SECS > /dev/null"
  wait
  n1 "cat $R/$name.tps"
}

# start SYS ENV...   (ENV goes to server.sh)
start() { local sys=$1; shift; n0 "$* ./server.sh $sys ssd start > /dev/null"; }
stop() { n0 "./server.sh $1 stop > /dev/null"; }

# A. full 8 cores
n0 "CORES=0-7 ./tune_linux.sh on > /dev/null"
start lexec CORES=0-7
point lexec-select-c64 lexec select 64 0-7
point lexec-tpcb-c64 lexec tpcb 64 0-7
stop lexec
n0 "./tune_linux.sh off > /dev/null; ./server.sh nic linux"
start jdp CORES=0-7 IOK_SIBLING=16 KTHREADS=7
point jdp-select-c64 jdp select 64 1-7
point jdp-tpcb-c64 jdp tpcb 64 1-7
stop jdp

# B. L3 test
for pair in 2,3 3,4; do
  tag=${pair/,/}
  n0 "CORES=$pair ./tune_linux.sh on > /dev/null"
  start lexec CORES=$pair
  point lexec-l3-$tag lexec select 16 $pair
  stop lexec
  n0 "./tune_linux.sh off > /dev/null; ./server.sh nic linux"
  start jdp CORES=0,$pair IOK_SIBLING=16 KTHREADS=2
  point jdp-l3-$tag jdp select 16 $pair
  stop jdp
  n0 "./server.sh nic linux"
done
echo "CACHE-DONE $(date)"
