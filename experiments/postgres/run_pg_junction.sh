#!/bin/bash
# Runs the EXEC_BACKEND PostgreSQL build under Junction.
#   run_pg_junction.sh start [--strace]   start in the background
#   run_pg_junction.sh stop               fast shutdown (SIGINT to postmaster)
# Postgres listens on Junction's address (host_addr in the Caladan config,
# 192.168.127.7), port 5433; reach it from the host over the dtap0 device.
set -e
J=/local/junction/build/junction
B=/data/pg/execbackend/bin
D=/data/pgdata/execbackend
LOG=/data/pgdata/junction.log
PORT=5433

case "$1" in
  start)
    shift
    if pgrep -f "[j]unction_run.*$B/postgres" > /dev/null; then
      echo "already running; use: $0 stop" >&2
      exit 1
    fi
    grep -q "192.168.127.0/24" $D/pg_hba.conf ||
      echo "host all all 192.168.127.0/24 trust" >> $D/pg_hba.conf
    rm -f $D/postmaster.pid
    sudo -E nohup $J/junction_run $J/caladan_test.config \
      -u "$(id -u)" -g "$(id -g)" "$@" -- \
      $B/postgres -D $D -p $PORT -k /tmp \
      -c listen_addresses='*' \
      -c dynamic_shared_memory_type=sysv \
      -c logging_collector=off \
      > $LOG 2>&1 < /dev/null &
    for _ in $(seq 30); do
      $B/pg_isready -h 192.168.127.7 -p $PORT -q && break
      sleep 1
    done
    $B/pg_isready -h 192.168.127.7 -p $PORT
    ;;
  stop)
    # Junction does not pass SIGINT on to the postmaster, so after a short
    # grace period kill it; Postgres then runs crash recovery on next start.
    sudo pkill -INT -f "[j]unction_run.*$B/postgres" || true
    for _ in $(seq 5); do
      pgrep -f "[j]unction_run.*$B/postgres" > /dev/null || break
      sleep 1
    done
    sudo pkill -KILL -f "[j]unction_run.*$B/postgres" || true
    # junction_run runs as root, so files Postgres created on the host FS are
    # root-owned; give them back so the native build can use the same cluster.
    sudo rm -f $D/postmaster.pid
    sudo chown -R "$(id -u):$(id -g)" $D
    ;;
  *)
    echo "usage: $0 start [junction flags] | stop" >&2
    exit 1
    ;;
esac
