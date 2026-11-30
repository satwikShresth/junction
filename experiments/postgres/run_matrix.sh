#!/bin/bash
# Runs the whole matrix from node1: for each system and storage, starts the
# server on node0 over ssh (control network), runs bench.sh, stops it.
#
#   run_matrix.sh OUT.csv SYSTEM...        e.g. run_matrix.sh results.csv lfork lexec
#
# Env: NODE0 (node0's control-network hostname), STORAGES ("ssd tmpfs"), PLAN
#      (bench.sh workload set; default: the storage name), and
#      everything bench.sh and server.sh read (passed through for server.sh:
#      CORES, KTHREADS, SHARED_BUFFERS, IOK_SIBLING, HUGE_PAGES). LABEL
#      replaces the system name in the CSV (for variants of one system).
set -e
OUT=$1; shift
[ -n "$OUT" ] && [ $# -gt 0 ] || { sed -n 2,9p "$0"; exit 1; }
NODE0=${NODE0:?set NODE0 to node0\'s control hostname}
STORAGES=${STORAGES:-"ssd tmpfs"}
HERE=$(dirname "$(readlink -f "$0")")
S=/local/junction/experiments/postgres/server.sh
ENVS="CORES=${CORES:-0-7} KTHREADS=${KTHREADS:-7} SHARED_BUFFERS=${SHARED_BUFFERS:-8GB} IOK_SIBLING=${IOK_SIBLING:-} HUGE_PAGES=${HUGE_PAGES:-off}"

endpoint() {
  case $1 in
    lfork|lexec) echo "10.10.1.1 5432" ;;
    jdp) echo "10.10.1.10 5433" ;;
    jtap) echo "192.168.127.7 5433" ;;
  esac
}

for sys in "$@"; do
  for st in $STORAGES; do
    echo "######## $sys / $st  $(date)"
    ssh -o BatchMode=yes "$NODE0" "$ENVS $S $sys $st start"
    # shellcheck disable=SC2046
    "$HERE/bench.sh" "${LABEL:-$sys}" "$st" $(endpoint "$sys") "$OUT" || echo "bench.sh failed for $sys/$st"
    ssh -o BatchMode=yes "$NODE0" "$S $sys stop"
  done
done
echo "######## done $(date)"
