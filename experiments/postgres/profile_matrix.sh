#!/bin/bash
# Runs the RQ2 profiles from node1: for each native system and workload,
# starts the server on node0, drives it with pgbench, and runs profile.sh on
# node0 in the middle of the run.
#
#   profile_matrix.sh SYSTEM...            e.g. profile_matrix.sh lfork lexec
#
# Env: NODE0 (control hostname), CLIENTS (64), SECS (profile length, 10),
#      WORKLOADS ("select tpcb"; churn = select-only with a new connection per
#      transaction).
set -e
[ $# -gt 0 ] || { sed -n 2,10p "$0"; exit 1; }
NODE0=${NODE0:?set NODE0 to node0\'s control hostname}
C=${CLIENTS:-64}
SECS=${SECS:-10}
WORKLOADS=${WORKLOADS:-"select tpcb"}
D=/local/junction/experiments/postgres
B=/data/pg/vanilla/bin

for sys in "$@"; do
  case $sys in
    lfork|lexec) H=10.10.1.1 P=5432 ;;
    jdp) H=10.10.1.10 P=5433 ;;
    jtap) H=192.168.127.7 P=5433 ;;
  esac
  ssh -o BatchMode=yes "$NODE0" "$D/server.sh $sys ssd start"
  for wl in $WORKLOADS; do
    case $wl in
      select) extra=(-S) ;;
      tpcb) extra=() ;;
      churn) extra=(-S -C) ;;
    esac
    echo "== $sys $wl c=$C"
    $B/pgbench -h $H -p $P -U postgres -c "$C" -j 16 -T 10 -M prepared "${extra[@]}" bench100 > /dev/null 2>&1
    $B/pgbench -h $H -p $P -U postgres -c "$C" -j 16 -T $((SECS + 10)) -M prepared "${extra[@]}" bench100 \
      2>&1 | grep -E "^tps" &
    sleep 5
    ssh -o BatchMode=yes "$NODE0" "$D/profile.sh $sys-$wl-c$C $SECS"
    wait
  done
  ssh -o BatchMode=yes "$NODE0" "$D/server.sh $sys stop"
done
