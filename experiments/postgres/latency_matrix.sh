#!/bin/bash
# Step 1b of docs/junction-perf-plan.md: shared-code Junction vs. tuned Linux,
# with and without hyperthreads, recording tail latency. Run from a machine
# that can ssh to both nodes.
#
#   latency_matrix.sh OUT.csv
#
#   linux     stock Postgres (fork), tuned: pinned NIC queues, huge pages
#   jdp       Junction, the EXEC_BACKEND build used before shared code
#   jshared   Junction, rewritten by shtext.py, one shared copy (SHTEXT=tree)
# Configurations:
#   8c  8 physical cores. Linux: CPUs 0-7. Junction: 7 kthreads on 1-7;
#       iokernel on CPU 0 and its hyperthread 16.
#   ht  the same cores plus their hyperthreads. Linux: 0-7,16-23 (16 NIC
#       queues). Junction: 14 kthreads on 1-7,17-23; same iokernel CPUs.
# Every block starts a fresh server and database copy; block order is
# reversed every other round.
# p50/p99/p99.9 come from pgbench's per-transaction log, sampled at SAMPLING,
# as in bench.sh. client_busy_pct is the CPU use of the whole client machine
# in the perf window: if it is high, the client may be limiting the result.
# Env: N0, N1, ROUNDS (3), DURATION (20), CONFIGS ("8c ht"), SYSTEMS,
#      SELECT_CLIENTS ("1 16 64 256"), TPCB_CLIENTS ("16 64"), THREADS (32,
#      max pgbench threads), SAMPLING (0.05).
set -e
OUT=${1:?usage: latency_matrix.sh OUT.csv}
N0=${N0:-satwik@amd111.utah.cloudlab.us}
N1=${N1:-satwik@amd114.utah.cloudlab.us}
ROUNDS=${ROUNDS:-3}
DURATION=${DURATION:-20}
CONFIGS=${CONFIGS:-8c ht}
SYSTEMS=${SYSTEMS:-linux jdp jshared}
SELECT_CLIENTS=${SELECT_CLIENTS:-1 16 64 256}
TPCB_CLIENTS=${TPCB_CLIENTS:-16 64}
THREADS=${THREADS:-32}
SAMPLING=${SAMPLING:-0.05}
D=/local/junction/experiments/postgres
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
n0() { ssh -n -o BatchMode=yes "$N0" "cd $D && $*"; }
n1() { ssh -n -o BatchMode=yes "$N1" "$*"; }
[ -s "$OUT" ] || echo "config,system,workload,clients,threads,round,tps,lat_ms,p50_ms,p99_ms,p999_ms,misp_per_txn,kcyc_per_txn,client_busy_pct" > "$OUT"

# point CONFIG SYS WORKLOAD CLIENTS ROUND
point() {
  local cfg=$1 sys=$2 wl=$3 c=$4 round=$5 h=10.10.1.10 p=5433 extra=-S
  local cores=1-7
  [ "$cfg" = ht ] && cores=1-7,17-23
  if [ "$sys" = linux ]; then
    h=10.10.1.1 p=5432 cores=0-7
    if [ "$cfg" = ht ]; then cores=0-7,16-23; fi
  fi
  if [ "$wl" = tpcb ]; then extra=; fi
  local j=$((c < THREADS ? c : THREADS))
  local pgb="/data/pg/vanilla/bin/pgbench -h $h -p $p -U postgres -M prepared $extra -c $c -j $j"
  n1 "ulimit -n 4096; $pgb -T 8 bench100 > /dev/null 2>&1" || true
  # Log to /data, not /tmp: a 400k TPS run logs ~20k samples a second.
  n1 "ulimit -n 4096; rm -rf /data/lat; mkdir -p /data/lat; cd /data/lat; $pgb -T $DURATION -l --sampling-rate $SAMPLING --log-prefix log bench100 2>&1; echo PCT \$(python3 -I $D/latency_pct.py log*)" > "$TMP" &
  local bench=$! st busy
  sleep 6
  n1 "s() { awk '/^cpu /{t=0; for(i=2;i<=9;i++) t+=\$i; print t, \$5+\$6}' /proc/stat; }; a=\$(s); sleep 9; b=\$(s); echo \$a \$b" > "$TMP.busy" &
  local bp=$!
  st=$(n0 "sudo perf stat -a -C $cores -e cycles:u,ex_ret_brn_misp:u -x, -o /tmp/lat.stat -- sleep 10; grep -v '^#' /tmp/lat.stat")
  wait $bp || true
  wait $bench || true
  busy=$(awk '{printf "%.0f", 100*(1-($4-$2)/($3-$1))}' "$TMP.busy")
  rm -f "$TMP.busy"
  python3 - "$cfg" "$sys" "$wl" "$c" "$j" "$round" "$busy" "$TMP" "$st" <<'PY' | tee -a "$OUT"
import re, sys
cfg, sys_, wl, c, j, r, busy, path, st = sys.argv[1:]
out = open(path).read()
tps = re.search(r"^tps = ([\d.]+)", out, re.M)
pct = re.search(r"^PCT (\S+)", out, re.M)
if not tps or not pct or re.search(r"error|fatal|aborted", out, re.I):
    print(f"{cfg},{sys_},{wl},{c},{j},{r},,,,,,,,")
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
print(f"{cfg},{sys_},{wl},{c},{j},{r},{tps:.0f},{lat},{pct.group(1)},"
      f"{n['ex_ret_brn_misp:u']/t:.0f},{n['cycles:u']/t/1e3:.1f},{busy}")
PY
}

block() {
  local cfg=$1 sys=$2 round=$3 c env srv=jdp cores=0-7 kt=7
  echo "######## round $round $cfg $sys $(date)" >&2
  if [ "$cfg" = ht ]; then cores=0-7,16-23 kt=14; fi
  case $sys in
    linux)
      srv=lfork
      n0 "CORES=$cores ./tune_linux.sh on > /dev/null"
      env="CORES=$cores HUGE_PAGES=on" ;;
    jdp) env="" ;;
    jshared) env="PG_PREFIX=/data/pg/shtext JUNCTION_ENV='SHTEXT=tree'" ;;
    *) echo "unknown system $sys" >&2; exit 1 ;;
  esac
  if [ $srv = jdp ]; then env="CORES=$cores IOK_SIBLING=16 KTHREADS=$kt $env"; fi
  n0 "$env ./server.sh $srv ssd start > /dev/null"
  for c in $SELECT_CLIENTS; do point "$cfg" "$sys" select "$c" "$round"; done
  for c in $TPCB_CLIENTS; do point "$cfg" "$sys" tpcb "$c" "$round"; done
  n0 "$env ./server.sh $srv stop > /dev/null"
  if [ $srv = lfork ]; then n0 "./tune_linux.sh off > /dev/null"; fi
  n0 "./server.sh nic linux"
}

blocks=()
for cfg in $CONFIGS; do for sys in $SYSTEMS; do blocks+=("$cfg $sys"); done; done
for round in $(seq "$ROUNDS"); do
  for ((i = 0; i < ${#blocks[@]}; i++)); do
    k=$i
    if [ $((round % 2)) = 0 ]; then k=$((${#blocks[@]} - 1 - i)); fi
    # shellcheck disable=SC2086
    block ${blocks[$k]} "$round"
  done
done
echo "LATENCY-DONE $(date)" >&2
