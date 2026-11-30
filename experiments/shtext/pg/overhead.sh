#!/bin/bash
# Cost of the rewrite itself, with no sharing: plain vs. rewritten Postgres on
# Linux, one server core, pgbench over a Unix socket on other cores.
#   pg/overhead.sh PLAIN REWRITTEN OUT.csv      (run on node0)
# select: 4 clients, prepared, scale 10. connect: 1 client, a new connection
# for every transaction (-C). Counts user-mode events on the server core; for
# "connect" also kernel-mode cycles. Order alternates between runs.
# Env: RUNS (3), CORE (2), CLIENT_CORES (8-15), SECS (10).
set -e
PLAIN=${1:?usage: pg/overhead.sh PLAIN REWRITTEN OUT.csv} REWR=${2:?} OUT=${3:?}
RUNS=${RUNS:-3} CORE=${CORE:-2} CC=${CLIENT_CORES:-8-15} SECS=${SECS:-10}
W=/data/shtext-overhead
export PGHOST=$W PGPORT=5441 PGUSER=postgres
rm -rf $W; mkdir -p $W
echo "build,workload,run,tps,kinstr_user,kcyc_user,misp,kcyc_kernel" > "$OUT"
start() { taskset -c "$CORE" "$1/bin/pg_ctl" -D $W/data -l $W/server.log -w start \
  -o "-k $W -c listen_addresses='' -c shared_buffers=1GB" > /dev/null; }
stop() { "$1/bin/pg_ctl" -D $W/data -m fast -w stop > /dev/null; }
"$PLAIN/bin/initdb" -D $W/data -U postgres --locale=C -E UTF8 > /dev/null
start "$PLAIN"
"$PLAIN/bin/pgbench" -i -s 10 -q postgres > /dev/null 2>&1
stop "$PLAIN"
for r in $(seq "$RUNS"); do
  order="plain rewritten"; [ $((r % 2)) = 0 ] && order="rewritten plain"
  for b in $order; do
    P=$PLAIN; [ $b = rewritten ] && P=$REWR
    start "$P"
    "$PLAIN/bin/psql" -qAtc "select sum(abalance) from pgbench_accounts" postgres > /dev/null
    for wl in select connect; do
      args="-c 4 -j 4"; [ $wl = connect ] && args="-c 1 -j 1 -C"
      taskset -c "$CC" "$PLAIN/bin/pgbench" -n -S -M prepared $args -T $((SECS + 4)) postgres > $W/pgb.out 2>&1 &
      pid=$!
      sleep 2
      sudo perf stat -a -C "$CORE" -e cycles:u,instructions:u,ex_ret_brn_misp:u,cycles:k \
        -x, -o $W/stat -- sleep "$SECS"
      wait $pid
      python3 - $b $wl "$r" "$SECS" $W/stat $W/pgb.out <<'PY' | tee -a "$OUT"
import re, sys
b, wl, r, secs, stat, out = sys.argv[1:]
tps = float(re.search(r"^tps = ([\d.]+)", open(out).read(), re.M).group(1))
c = {}
for l in open(stat):
    f = l.strip().split(",")
    if len(f) > 2:
        c[f[2]] = float(f[0])
t = tps * float(secs)
print(f"{b},{wl},{r},{tps:.0f},{c['instructions:u']/t/1e3:.1f},{c['cycles:u']/t/1e3:.1f},"
      f"{c['ex_ret_brn_misp:u']/t:.0f},{c['cycles:k']/t/1e3:.1f}")
PY
    done
    stop "$P"
  done
done
