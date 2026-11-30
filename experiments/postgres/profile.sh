#!/bin/bash
# RQ2 (docs/research-plan.md): where a native server's CPU time goes. Run on
# node0 while pgbench drives the server from node1.
#
#   profile.sh NAME [SECONDS]      writes /data/profiles/NAME.{stat,syscalls.csv,report,dso,cpu}
#
# NAME.stat          perf stat: user vs. kernel cycles on the server's cores
# NAME.syscalls.csv  inclusive CPU share (% of all samples on those cores) of
#                    each syscall entry point and of softirq/irq work, from
#                    perf record -g (children view)
# Env: CORES (default 0-7, same as server.sh).
set -e
NAME=$1 SECS=${2:-10}
[ -n "$NAME" ] || { sed -n 2,12p "$0"; exit 1; }
CORES=${CORES:-0-7}
OUT=/data/profiles
mkdir -p $OUT
P=$OUT/$NAME

sudo perf stat -a -C "$CORES" -e cycles:u,cycles:k,instructions:u,instructions:k \
  -x, -o $P.stat -- sleep "$SECS"
sudo perf record -q -a -C "$CORES" -g -F 999 -o $P.data -- sleep "$SECS" 2> /dev/null
sudo perf report -i $P.data --children --sort sym --stdio -g none 2> /dev/null \
  > $P.report
# Self time per binary (postgres, junction_run, iokerneld, kernel) and per core,
# to split Junction's own costs from the server's.
sudo perf report -i $P.data --no-children --sort dso --stdio 2> /dev/null \
  | grep -E '^ +[0-9]' > $P.dso
sudo perf report -i $P.data --no-children --sort cpu,dso --stdio 2> /dev/null \
  | grep -E '^ +[0-9]' > $P.cpu
sudo rm -f $P.data
# Rows look like: "  12.34%  0.10%  [k] __x64_sys_sendto". Keep syscall entry
# points and interrupt/softirq roots.
echo "symbol,children_pct,self_pct" > $P.syscalls.csv
awk '$3 == "[k]" && ($4 ~ /^__x64_sys_/ || $4 ~ /^(net_rx_action|__do_softirq|handle_softirqs|asm_common_interrupt|asm_sysvec_apic_timer_interrupt|do_idle|entry_SYSCALL_64)$/) {
       gsub("%", "", $1); gsub("%", "", $2); print $4 "," $1 "," $2 }' \
  $P.report >> $P.syscalls.csv
echo "wrote $P.{stat,syscalls.csv,report,dso,cpu}"
