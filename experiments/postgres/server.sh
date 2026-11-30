#!/bin/bash
# Starts and stops the PostgreSQL server for one system of the research plan
# (docs/research-plan.md) on node0. Every system gets the same 8 physical cores.
#
#   server.sh init                         build the pristine scale-100/1000 cluster
#   server.sh SYSTEM STORAGE start         restore a fresh copy and start
#   server.sh SYSTEM stop
#   server.sh nic {linux|dp|tap}           give the experiment NIC to Linux or
#                                          to iokerneld (DirectPath), or run
#                                          iokerneld in TAP mode (Linux keeps it)
#
# SYSTEM:  lfork  Linux, stock PostgreSQL (fork)        10.10.1.1:5432
#          lexec  Linux, EXEC_BACKEND + posix_spawn      10.10.1.1:5432
#          jdp    Junction, EXEC_BACKEND, DirectPath     10.10.1.10:5433
#          jtap   Junction, EXEC_BACKEND, TUN/TAP        192.168.127.7:5433
#                 (node1 needs: ip route replace 192.168.127.0/24 via 10.10.1.1)
# STORAGE: ssd    PGDATA on the SATA SSD (/data)
#          tmpfs  PGDATA in memory (/mnt/pgtmpfs)
#
# Env: CORES (Linux cpu list, default 0-7), KTHREADS (Junction, default 7),
#      SHARED_BUFFERS (default 8GB), PG_PRELOAD (library to LD_PRELOAD into
#      Linux Postgres; aslr_matrix.sh), PG_PREFIX (Postgres install to use
#      instead of the system's default one; stop needs it too), JUNCTION_ENV
#      (space-separated NAME=value settings for Postgres under Junction).
set -e
set -f  # pgopts contains listen_addresses=*

J=/local/junction
JB=$J/build/junction
CAL=$J/lib/caladan
NIC_PCI=0000:41:00.0
NIC_IF=enp65s0f0np0
PRISTINE=/data/pgdata/pristine
CORES=${CORES:-0-7}
# iokerneld puts its (mostly idle) control thread on the first core in its
# list. With "noht", its always-polling dataplane takes the next whole core,
# leaving 6 of 8 cores to the runtime. IOK_SIBLING=<hyperthread sibling of the
# first core> (16 for core 0 on node0) puts the dataplane there instead: both
# iokernel threads share one physical core and the runtime gets 7.
IOK_SIBLING=${IOK_SIBLING:-}
# Postgres huge_pages (on for tuned Linux; Junction's SysV shm has no huge
# page support, so leave it off there).
HUGE_PAGES=${HUGE_PAGES:-off}
# Postgres only uses huge pages for mmap shared memory, not SysV.
if [ "$HUGE_PAGES" = off ]; then SHM_TYPE=sysv; else SHM_TYPE=mmap; fi
iok_cores() {
  if [ -n "$IOK_SIBLING" ]; then echo "$CORES,$IOK_SIBLING"; else echo "noht $CORES"; fi
}
KTHREADS=${KTHREADS:-7}
SHARED_BUFFERS=${SHARED_BUFFERS:-8GB}
LOGDIR=/data/logs
mkdir -p $LOGDIR

pgopts() {
  echo "-c shared_buffers=$SHARED_BUFFERS -c max_connections=300" \
    "-c shared_memory_type=$SHM_TYPE -c dynamic_shared_memory_type=sysv" \
    "-c huge_pages=$HUGE_PAGES -c logging_collector=off" \
    "-c max_parallel_workers_per_gather=0" \
    "-c max_wal_size=32GB -c checkpoint_timeout=30min" \
    "-c listen_addresses=* -k /tmp"
}

bindir() {
  if [ -n "$PG_PREFIX" ]; then echo "$PG_PREFIX/bin"; return; fi
  [ "$1" = lfork ] && echo /data/pg/vanilla/bin || echo /data/pg/execbackend/bin
}
datadir() { [ "$2" = tmpfs ] && echo /mnt/pgtmpfs/run || echo /data/pgdata/run; }

iok_running() { pgrep -x iokerneld > /dev/null; }

nic() {
  case "$1" in
    linux)
      sudo pkill -x iokerneld || true
      for _ in $(seq 20); do iok_running || break; sleep 0.5; done
      linux_shm
      ;;
    tap)
      if pgrep -f "[i]okerneld.*net_tap0" > /dev/null; then return; fi
      sudo pkill -x iokerneld || true
      sleep 1
      sudo $CAL/scripts/setup_machine.sh nouintr > /dev/null 2>&1 || true
      sudo nohup $CAL/iokerneld ias $(iok_cores) no_hw_qdel -- \
        --allow 00:00.0 --vdev=net_tap0 > $LOGDIR/iokerneld-tap.log 2>&1 < /dev/null &
      for _ in $(seq 60); do ip link show dtap0 > /dev/null 2>&1 && break; sleep 0.5; done
      sudo ip addr replace 192.168.127.1/24 dev dtap0
      sudo ip link set dtap0 up
      # Route node1's traffic for 192.168.127.0/24 into the TAP device.
      sudo sysctl -q -w net.ipv4.ip_forward=1
      ;;
    dp)
      if pgrep -f "[i]okerneld.*nicpci" > /dev/null; then return; fi
      sudo pkill -x iokerneld || true
      sleep 1
      sudo $CAL/scripts/setup_machine.sh nouintr > /dev/null 2>&1 || true
      # The core list bounds iokerneld (dataplane) and the runtime together.
      sudo nohup $CAL/iokerneld ias $(iok_cores) nicpci $NIC_PCI -- \
        --allow $NIC_PCI > $LOGDIR/iokerneld-dp.log 2>&1 < /dev/null &
      for _ in $(seq 60); do
        grep -q "running dataplane" $LOGDIR/iokerneld-dp.log 2>/dev/null && return
        sleep 0.5
      done
      echo "iokerneld did not start; see $LOGDIR/iokerneld-dp.log" >&2
      exit 1
      ;;
    *) echo "usage: $0 nic {linux|dp|tap}" >&2; exit 1 ;;
  esac
}

# Caladan's setup_machine.sh sets kernel.shm_rmid_forced=1 (for iokerneld),
# which deletes SysV segments once nothing is attached and breaks native
# PostgreSQL's SysV DSM. Undo it whenever Linux runs the server.
linux_shm() { sudo sysctl -q -w kernel.shm_rmid_forced=0; }

init() {
  B=/data/pg/vanilla/bin
  linux_shm
  rm -rf $PRISTINE
  $B/initdb -D $PRISTINE -U postgres --locale=C -E UTF8 > $LOGDIR/initdb.log
  echo "host all all 10.10.1.0/24 trust" >> $PRISTINE/pg_hba.conf
  $B/pg_ctl -D $PRISTINE -o "-p 5499 $(pgopts)" -l $LOGDIR/init.log -w start
  for s in 100 1000; do
    $B/createdb -h /tmp -p 5499 -U postgres bench$s
    # Server-side data generation (G) is much faster than client-side.
    $B/pgbench -h /tmp -p 5499 -U postgres -i -I dtGvp -s $s bench$s \
      > $LOGDIR/pgbench-init-$s.log 2>&1
  done
  $B/pg_ctl -D $PRISTINE -m fast -w stop
  du -sh $PRISTINE
}

restore() {
  D=$1
  if [[ $D == /mnt/pgtmpfs/* ]] && ! mountpoint -q /mnt/pgtmpfs; then
    sudo mkdir -p /mnt/pgtmpfs
    sudo mount -t tmpfs -o size=48g tmpfs /mnt/pgtmpfs
    sudo chown "$(id -u):$(id -g)" /mnt/pgtmpfs
  fi
  sudo rm -rf "$D"
  cp -a $PRISTINE "$D"
  # The copy leaves ~17 GB of dirty pages; if writeback runs during a
  # benchmark, every WAL fdatasync queues behind it (TPC-B drops to ~60 TPS
  # on Linux and Junction alike). Flush before starting the server.
  sync
}

start() {
  SYS=$1 STORAGE=$2
  B=$(bindir $SYS)
  D=$(datadir $SYS $STORAGE)
  restore "$D"
  case $SYS in
    lfork|lexec)
      nic linux
      if ! env ${PG_PRELOAD:+LD_PRELOAD=$PG_PRELOAD} taskset -c "$CORES" $B/pg_ctl -D "$D" -o "-p 5432 $(pgopts)" \
          -l $LOGDIR/server-$SYS-$STORAGE.log -w start > /dev/null; then
        echo "postgres did not start: $(tail -2 $LOGDIR/server-$SYS-$STORAGE.log)" >&2
        exit 1
      fi
      ;;
    jdp|jtap)
      if [ $SYS = jdp ]; then
        nic dp
        NET="host_addr 10.10.1.10
host_netmask 255.255.255.0
host_gateway 10.10.1.1
enable_directpath fs"
      else
        nic tap
        NET="host_addr 192.168.127.7
host_netmask 255.255.255.0
host_gateway 192.168.127.1"
      fi
      cat > $LOGDIR/junction-$SYS.config <<EOF
$NET
runtime_kthreads $KTHREADS
runtime_spinning_kthreads 0
runtime_guaranteed_kthreads 0
runtime_priority lc
runtime_quantum_us 0
EOF
      # Remove the old log first, or the wait below can match its "ready" line
      # before the background job truncates it.
      rm -f $LOGDIR/server-$SYS-$STORAGE.log
      JENV=
      for v in $JUNCTION_ENV; do JENV="$JENV -E $v"; done
      # shellcheck disable=SC2046,SC2086
      sudo -E nohup $JB/junction_run $LOGDIR/junction-$SYS.config \
        -u "$(id -u)" -g "$(id -g)" $JENV -- $B/postgres -D "$D" -p 5433 $(pgopts) \
        > $LOGDIR/server-$SYS-$STORAGE.log 2>&1 < /dev/null &
      for _ in $(seq 240); do
        grep -q "ready to accept connections" $LOGDIR/server-$SYS-$STORAGE.log 2>/dev/null && break
        sleep 0.5
      done
      grep -q "ready to accept connections" $LOGDIR/server-$SYS-$STORAGE.log || {
        echo "junction postgres did not start" >&2; exit 1; }
      ;;
    *) echo "unknown system $SYS" >&2; exit 1 ;;
  esac
  echo "$SYS/$STORAGE up ($D)"
}

stop() {
  SYS=$1
  case $SYS in
    lfork|lexec)
      for D in /data/pgdata/run /mnt/pgtmpfs/run; do
        [ -f $D/postmaster.pid ] && $(bindir $SYS)/pg_ctl -D $D -m fast -w stop > /dev/null || true
      done
      ;;
    jdp|jtap)
      # junction_run forwards SIGINT to the postmaster (fast shutdown); give
      # it time to finish, then kill whatever is left.
      sudo pkill -INT -f "[j]unction_run.*junction-$SYS.config" || true
      for _ in $(seq 60); do
        pgrep -f "[j]unction_run.*junction-$SYS.config" > /dev/null || break
        sleep 0.5
      done
      if pgrep -f "[j]unction_run.*junction-$SYS.config" > /dev/null; then
        echo "clean shutdown timed out; killing" >&2
        sudo pkill -KILL -f "[j]unction_run.*junction-$SYS.config" || true
      fi
      for D in /data/pgdata/run /mnt/pgtmpfs/run; do
        if [ -d $D ]; then sudo chown -R "$(id -u):$(id -g)" $D; fi
      done
      ;;
  esac
}

case "$1" in
  init) init ;;
  nic) nic "$2" ;;
  lfork|lexec|jdp|jtap)
    case "$2" in
      stop) stop "$1" ;;
      ssd|tmpfs) [ "$3" = start ] && start "$1" "$2" || { echo "usage: $0 SYSTEM STORAGE start" >&2; exit 1; } ;;
      *) echo "usage: $0 SYSTEM {ssd|tmpfs} start | SYSTEM stop" >&2; exit 1 ;;
    esac
    ;;
  *) sed -n 2,20p "$0"; exit 1 ;;
esac
