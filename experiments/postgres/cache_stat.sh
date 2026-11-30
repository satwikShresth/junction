#!/bin/bash
# Step 0 of docs/junction-perf-plan.md: cache and TLB behaviour of the server
# cores while pgbench drives the server. Run on node0 in the middle of a run.
#
#   cache_stat.sh NAME [SECONDS]      writes /data/profiles/cache/NAME.stat
#
# Zen 2 core counters (no L3 uncore PMU on this kernel): L2 hits/misses for
# loads, stores and instruction fetches, and where L1D refills came from:
# this core's L2, another cache in the same CCX (L3 hit or a sibling's L2),
# DRAM, or a cache in another CCX ("rmt"; on this single-socket part it
# means another core complex: the data was in some other core's L3).
# Env: CORES (default 0-7).
set -e
NAME=$1 SECS=${2:-10}
[ -n "$NAME" ] || { sed -n 2,13p "$0"; exit 1; }
CORES=${CORES:-0-7}
OUT=/data/profiles/cache
mkdir -p $OUT
EVENTS=cycles,instructions
EVENTS+=,l2_cache_req_stat.ic_dc_hit_in_l2,l2_cache_req_stat.ic_dc_miss_in_l2
EVENTS+=,ls_refills_from_sys.ls_mabresp_lcl_l2,ls_refills_from_sys.ls_mabresp_lcl_cache
EVENTS+=,ls_refills_from_sys.ls_mabresp_lcl_dram,ls_refills_from_sys.ls_mabresp_rmt_cache
EVENTS+=,ls_l1_d_tlb_miss.all
sudo perf stat -a -C "$CORES" -e "$EVENTS" -x, -o $OUT/$NAME.stat -- sleep "$SECS"
echo "wrote $OUT/$NAME.stat"
