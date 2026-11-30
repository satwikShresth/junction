#!/bin/bash
# Runs shared_code.c on Junction (one kthread) and prints user-mode branch
# mispredictions and cycles per call. Run on node0.
#   shared_code_run.sh OUT.csv
# Env: RUNS (2), PROCS ("1 2 4 8 16"), SIZES (branches: "1024 4096").
set -e
OUT=${1:?usage: shared_code_run.sh OUT.csv}
RUNS=${RUNS:-2}
PROCS=${PROCS:-1 2 4 8 16}
SIZES=${SIZES:-1024 4096}
cd "$(dirname "$0")"
JR=/local/junction/build/junction/junction_run
CFG=/tmp/shared_code.config
cat > $CFG <<CONF
host_addr 10.10.1.10
host_netmask 255.255.255.0
host_gateway 10.10.1.1
enable_directpath fs
runtime_kthreads 1
runtime_spinning_kthreads 0
runtime_guaranteed_kthreads 0
runtime_priority lc
runtime_quantum_us 0
CONF
CORES=0-7 IOK_SIBLING=16 ./server.sh nic dp
trap './server.sh nic linux' EXIT
echo "branches,mode,procs,run,bad,misp_per_call,cycles_per_call,instr_per_call,ns_per_call" > "$OUT"
for n in $SIZES; do
  python3 gen_shared_body.py "$n" > /tmp/shared_body.c
  gcc -O1 -fno-if-conversion -fno-if-conversion2 -ftls-model=local-exec \
    -o /tmp/shared_code_"$n" shared_code.c /tmp/shared_body.c
  calls=$((200000000 / n))
  for p in $PROCS; do
    per=$((calls / p))
    for mode in private shared; do
      for r in $(seq "$RUNS"); do
        # Cores 1-7 are the only ones iokerneld can give the kthread.
        sudo perf stat -a -C 1-7 -e cycles:u,instructions:u,ex_ret_brn_misp:u \
          -x, -o /tmp/shared_code.stat -- \
          "$JR" $CFG -- /tmp/shared_code_"$n" $mode "$p" "$per" > /tmp/shared_code.out 2>&1 || true
        if ! grep -q "^RESULT.*bad=0" /tmp/shared_code.out; then
          echo "FAILED n=$n $mode procs=$p:" >&2
          tail -5 /tmp/shared_code.out >&2
          exit 1
        fi
        sudo python3 - "$n" "$mode" "$p" "$r" $((per * p)) <<'PY' | tee -a "$OUT"
import re, sys
n, mode, p, r, total = sys.argv[1:]
total = int(total)
c = {}
for l in open("/tmp/shared_code.stat"):
    f = l.strip().split(",")
    if len(f) > 2:
        c[f[2]] = float(f[0])
res = next(l for l in open("/tmp/shared_code.out") if l.startswith("RESULT"))
bad = re.search(r"bad=(\d+)", res).group(1)
ns = re.search(r"ns_per_call=(\d+)", res).group(1)
get = lambda k: next(v for e, v in c.items() if k in e) / total
print(f"{n},{mode},{p},{r},{bad},{get('misp'):.1f},{get('cycles'):.0f},{get('instructions'):.0f},{ns}")
PY
      done
    done
  done
done
