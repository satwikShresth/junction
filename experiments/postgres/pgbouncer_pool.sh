#!/bin/bash
# Several pgbouncer processes on node1 sharing one listen port (so_reuseport),
# in transaction-pooling mode, in front of the server under test. One
# pgbouncer process is single-threaded and caps throughput well below the
# server; N processes with a pool of P each give N*P server backends in total
# (step 1a of docs/junction-perf-plan.md: fewer backends per server core).
#
#   pgbouncer_pool.sh start HOST PORT INSTANCES POOL
#   pgbouncer_pool.sh stop
#
# Clients connect to 127.0.0.1:$LISTEN (default 6440); the kernel spreads
# new connections over the instances. Env: LISTEN, CPUS (cpu list to pin the
# pgbouncer processes to; default: no pinning).
set -e
DIR=/tmp/pgbouncer-pool
LISTEN=${LISTEN:-6440}

stop() {
  for f in "$DIR"/*.pid; do
    [ -f "$f" ] && kill "$(cat "$f")" 2> /dev/null || true
  done
  for _ in $(seq 40); do
    pgrep -f "pgbouncer $DIR/" > /dev/null || break
    sleep 0.25
  done
  rm -rf "$DIR"
}

case "$1" in
  start)
    HOST=$2 PORT=$3 N=$4 POOL=$5
    [ -n "$POOL" ] || { sed -n 2,13p "$0"; exit 1; }
    stop
    mkdir -p "$DIR"
    echo '"postgres" ""' > "$DIR/userlist.txt"
    for i in $(seq "$N"); do
      cat > "$DIR/pgb$i.ini" <<INI
[databases]
* = host=$HOST port=$PORT
[pgbouncer]
listen_addr = 127.0.0.1
listen_port = $LISTEN
so_reuseport = 1
unix_socket_dir =
auth_type = trust
auth_file = $DIR/userlist.txt
pool_mode = transaction
default_pool_size = $POOL
min_pool_size = $POOL
max_client_conn = 2000
max_prepared_statements = 200
pidfile = $DIR/pgb$i.pid
logfile = $DIR/pgb$i.log
INI
      if [ -n "$CPUS" ]; then
        taskset -c "$CPUS" pgbouncer -d "$DIR/pgb$i.ini"
      else
        pgbouncer -d "$DIR/pgb$i.ini"
      fi
    done
    for _ in $(seq 40); do
      [ "$(ls "$DIR"/*.pid 2> /dev/null | wc -l)" -ge "$N" ] && exit 0
      sleep 0.25
    done
    echo "not all pgbouncers started: $(tail -2 "$DIR"/*.log)" >&2
    exit 1
    ;;
  stop) stop ;;
  *) sed -n 2,13p "$0"; exit 1 ;;
esac
