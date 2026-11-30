#!/bin/bash
# Runs the pgbench matrix (docs/research-plan.md) on node1 against a server
# that server.sh already started, and appends one CSV row per run.
#
#   bench.sh SYSTEM STORAGE HOST PORT OUT.csv
#
# The workload set is PLAN (default: the STORAGE name):
#   ssd     select-only (scale 100, 1000), TPC-B (synchronous_commit on and
#           off), connection churn
#   tmpfs   TPC-B only (the storage variant only matters for writes)
#   rq3     connection churn, direct and through pgbouncer on this node
#           (transaction pooling, so new client connections don't start new
#           server backends)
#   select  select-only, scale 100
#   tuned   select-only and TPC-B, scale 100 (tuned-baseline comparison)
#
# Env: RUNS (3), DURATION (30 s), WARMUP (10 s), CLIENTS ("1 4 16 64 128 256"),
#      CHURN_CLIENTS ("1 16 64"), SAMPLING (0.05, share of txns logged for
#      percentiles), ONLY (regex over "workload/scale/sync" to run a subset).
set -e

SYS=$1 STORAGE=$2 HOST=$3 PORT=$4 OUT=$5
[ -n "$OUT" ] || { sed -n 2,18p "$0"; exit 1; }
B=/data/pg/vanilla/bin
RUNS=${RUNS:-3}
DURATION=${DURATION:-30}
WARMUP=${WARMUP:-10}
CLIENTS=${CLIENTS:-"1 4 16 64 128 256"}
CHURN_CLIENTS=${CHURN_CLIENTS:-"1 16 64"}
SAMPLING=${SAMPLING:-0.05}
PLAN=${PLAN:-$STORAGE}
POOL_SIZE=${POOL_SIZE:-32}
# Not 6432: the distro's pgbouncer service listens there.
PGB_PORT=${PGB_PORT:-6439}
ONLY=${ONLY:-.}
HERE=$(dirname "$(readlink -f "$0")")
TMP=$(mktemp -d)
cleanup() {
  [ -f "$TMP/pgbouncer.pid" ] && kill "$(cat "$TMP/pgbouncer.pid")" 2> /dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT

# pgbouncer on this node, pooling to the server under test.
start_pgbouncer() {
  [ -f "$TMP/pgbouncer.pid" ] && return
  cat > "$TMP/pgbouncer.ini" <<INI
[databases]
* = host=$HOST port=$PORT
[pgbouncer]
listen_addr = 127.0.0.1
listen_port = $PGB_PORT
unix_socket_dir =
auth_type = trust
auth_file = $TMP/userlist.txt
pool_mode = transaction
default_pool_size = $POOL_SIZE
max_client_conn = 2000
max_prepared_statements = 200
pidfile = $TMP/pgbouncer.pid
logfile = $TMP/pgbouncer.log
INI
  echo '"postgres" ""' > "$TMP/userlist.txt"
  pgbouncer -d "$TMP/pgbouncer.ini"
  for _ in $(seq 20); do [ -f "$TMP/pgbouncer.pid" ] && return; sleep 0.25; done
  echo "pgbouncer did not start: $(tail -3 "$TMP/pgbouncer.log")" >&2
  exit 1
}

[ -s "$OUT" ] || echo "system,storage,workload,scale,clients,sync,run,tps,lat_avg_ms,p50_ms,p99_ms,p999_ms,conn_ms,failed,start" > "$OUT"

# run WORKLOAD SCALE SYNC CLIENTS RUN DURATION -> prints the pgbench output
pgb() {
  local wl=$1 scale=$2 sync=$3 c=$4 dur=$5; shift 5
  local j=$(( c < 16 ? c : 16 ))
  local h=$HOST p=$PORT
  if [ "$wl" = churnpool ]; then start_pgbouncer; h=127.0.0.1 p=$PGB_PORT; fi
  local args=(-h "$h" -p "$p" -U postgres -c "$c" -j "$j" -T "$dur" -M prepared)
  case $wl in
    select) args+=(-S) ;;
    tpcb) ;;
    churn|churnpool) args+=(-S -C) ;;
  esac
  # pgbouncer rejects startup options; churn is read-only, so skip it there.
  local opts="-c synchronous_commit=$sync"
  [ "$wl" = churnpool ] && opts=
  PGOPTIONS="$opts" $B/pgbench "${args[@]}" "$@" bench"$scale" 2>&1
}

group() {
  local wl=$1 scale=$2 sync=$3 clients=$4
  [[ "$wl/$scale/$sync" =~ $ONLY ]] || return 0
  echo "== $SYS $STORAGE $wl scale=$scale sync=$sync"
  pgb "$wl" "$scale" "$sync" 16 "$WARMUP" > /dev/null || true
  for c in $clients; do
    for r in $(seq "$RUNS"); do
      rm -f "$TMP"/log*
      local start; start=$(date +%s)
      local out
      out=$(cd "$TMP" && pgb "$wl" "$scale" "$sync" "$c" "$DURATION" \
              -l --sampling-rate "$SAMPLING" --log-prefix "$TMP/log") || true
      local tps lat conn failed pct
      tps=$(sed -n 's/^tps = \([0-9.]*\).*/\1/p' <<< "$out")
      lat=$(sed -n 's/^latency average = \([0-9.]*\) ms/\1/p' <<< "$out")
      conn=$(sed -n 's/^.*connection time = \([0-9.]*\) ms/\1/p' <<< "$out")
      failed=$(sed -n 's/^number of failed transactions: \([0-9]*\).*/\1/p' <<< "$out")
      pct=$(python3 -I "$HERE/latency_pct.py" "$TMP"/log*)
      if [ -z "$tps" ]; then
        echo "   c=$c run=$r FAILED: $(tail -2 <<< "$out" | tr '\n' ' ')"
        failed=-1
      fi
      echo "$SYS,$STORAGE,$wl,$scale,$c,$sync,$r,${tps:-0},${lat:-},$pct,${conn:-},${failed:-0},$start" >> "$OUT"
      printf "   c=%-4s run=%s tps=%-12s p99=%s ms\n" "$c" "$r" "${tps:-FAIL}" "$(cut -d, -f2 <<< "$pct")"
    done
  done
}

case $PLAN in
  ssd)
    group select 100 on "$CLIENTS"
    group select 1000 on "$CLIENTS"
    group tpcb 100 on "$CLIENTS"
    group tpcb 100 off "$CLIENTS"
    group churn 100 on "$CHURN_CLIENTS"
    ;;
  tmpfs)
    group tpcb 100 on "$CLIENTS"
    ;;
  rq3)
    group churn 100 on "$CHURN_CLIENTS"
    group churnpool 100 on "$CHURN_CLIENTS"
    ;;
  select)
    group select 100 on "$CLIENTS"
    ;;
  tuned)
    group select 100 on "$CLIENTS"
    group tpcb 100 on "$CLIENTS"
    ;;
  *) echo "unknown plan $PLAN" >&2; exit 1 ;;
esac
