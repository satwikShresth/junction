#!/bin/bash
# Creates a cluster per build under /data/pgdata and runs a short pgbench
# against each, natively on Linux. Leaves the clusters initialized, stopped.
set -e
port=5432
for name in vanilla execbackend; do
  bin=/data/pg/$name/bin
  data=/data/pgdata/$name
  echo "== $name ($($bin/pg_config --cppflags | grep -o -- '-DEXEC_BACKEND' || echo 'stock fork'))"
  if [ ! -f $data/PG_VERSION ]; then
    $bin/initdb -D $data -U postgres --locale=C -E UTF8 > /data/pgdata/initdb-$name.log
  fi
  $bin/pg_ctl -D $data -o "-p $port -k /tmp" -l /data/pgdata/$name.log -w start > /dev/null
  $bin/createdb -h /tmp -p $port -U postgres bench 2>/dev/null || true
  $bin/pgbench -h /tmp -p $port -U postgres -i -s 10 -q bench > /dev/null 2>&1
  # One short read-write run; -C opens a new connection (new backend) per txn.
  $bin/pgbench -h /tmp -p $port -U postgres -c 16 -j 8 -T 10 bench 2>/dev/null \
    | grep -E "^tps|latency average" | sed 's/^/  persistent conns: /'
  $bin/pgbench -h /tmp -p $port -U postgres -c 16 -j 8 -T 10 -C -S bench 2>/dev/null \
    | grep -E "^tps|average connection time" | sed 's/^/  new conn per txn: /'
  # How backends are started: EXEC_BACKEND children show --forkbackend.
  $bin/psql -h /tmp -p $port -U postgres -Atc "select 1" bench > /dev/null &
  sleep 0.2; ps -o args= -u "$(id -u)" | grep -m1 -E -- '--fork(backend|child)' \
    | sed 's/^/  child cmdline: /' || echo "  child cmdline: (plain fork)"
  wait
  $bin/pg_ctl -D $data -m fast -w stop > /dev/null
  port=$((port + 1))
done
du -sh /data/pgdata/*/ | sed 's/^/  /'
