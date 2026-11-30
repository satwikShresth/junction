#!/bin/bash
# Runs the shtext.py test program on Junction with one kthread and measures
# user-mode branch mispredictions and cycles per call. Run on node0.
#   run_junction.sh OUT.csv
#
#   plain    ordinary GCC build, each uProc runs its own image
#   private  rewritten build, each uProc runs its own image
#   shared   rewritten build, all uProcs run one copy; every uProc's own
#            copy is poisoned, so straying out of the shared one crashes
# Every run must print the same digests as the plain build on Linux.
# Env: RUNS (2), PROCS ("1 2 4 8 16"), SIZES (branches, "1024 4096").
set -e
OUT=${1:?usage: run_junction.sh OUT.csv}
RUNS=${RUNS:-2}
PROCS=${PROCS:-1 2 4 8 16}
SIZES=${SIZES:-1024 4096}
cd "$(dirname "$0")"
JR=/local/junction/build/junction/junction_run
PG=../postgres
CFG=/tmp/shtext.config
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
for n in $SIZES; do ./build.sh /tmp/shtext-$n "$n"; done
CORES=0-7 IOK_SIBLING=16 $PG/server.sh nic dp
trap '$PG/server.sh nic linux' EXIT
echo "branches,mode,procs,run,misp_per_call,cycles_per_call,instr_per_call,ns_per_call" > "$OUT"
for n in $SIZES; do
  T=/tmp/shtext-$n
  for p in $PROCS; do
    per=$((200000000 / n / p))
    want=$("$T/plain" "$p" "$per" 2> /dev/null | sort)
    for mode in plain private shared; do
      case $mode in
        plain) bin=$T/plain; env=() ;;
        private) bin=$T/shtext; env=(-E SHTEXT=off) ;;
        shared) bin=$T/shtext; env=(-E SHTEXT=tree -E SHTEXT_POISON=1) ;;
      esac
      for r in $(seq "$RUNS"); do
        sudo perf stat -a -C 1-7 -e cycles:u,instructions:u,ex_ret_brn_misp:u \
          -x, -o /tmp/shtext.stat -- \
          "$JR" $CFG "${env[@]}" -- "$bin" "$p" "$per" > /tmp/shtext.out 2>&1 || true
        got=$(grep -ao 'digest [0-9]* [0-9a-f]*' /tmp/shtext.out | sort || true)
        codes=$(grep -ao 'where [0-9]* code=[0-9a-fx]*' /tmp/shtext.out | sed 's/.*code=//' | sort -u | wc -l)
        expect=$p; [ $mode = shared ] && expect=1
        if [ "$got" != "$want" ] || ! grep -aq 'RESULT.*bad=0' /tmp/shtext.out || [ "$codes" != "$expect" ]; then
          echo "FAILED n=$n $mode procs=$p (code addresses: $codes, expected $expect)" >&2
          tail -15 /tmp/shtext.out >&2
          exit 1
        fi
        python3 - "$n" $mode "$p" "$r" $((per * p)) <<'PY' | tee -a "$OUT"
import re, sys
n, mode, p, r, total = sys.argv[1:]
total = int(total)
c = {}
for l in open("/tmp/shtext.stat"):
    f = l.strip().split(",")
    if len(f) > 2:
        c[f[2]] = float(f[0])
ns = re.search(r"ns_per_call=(\d+)", open("/tmp/shtext.out", errors="replace").read()).group(1)
get = lambda k: next(v for e, v in c.items() if k in e) / total
print(f"{n},{mode},{p},{r},{get('misp'):.1f},{get('cycles'):.0f},{get('instructions'):.0f},{ns}")
PY
      done
    done
  done
done
