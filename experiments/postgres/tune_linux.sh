#!/bin/bash
# Network tuning for the "tuned Linux" baseline on node0 (docs/results.md).
#
#   tune_linux.sh on      8 NIC queues (one per server core), each queue's
#                         interrupt pinned to one core in CORES; socket busy
#                         polling only if BUSY_US is set
#   tune_linux.sh off     back to the defaults found on node0: 32 queues,
#                         queue i's interrupt on CPU i, no busy polling
#   tune_linux.sh status
#
# Pinning the interrupts to CORES also makes the comparison fair: with the
# defaults, much of Linux's packet processing runs on CPUs outside the
# server's cores. Run "off" before Junction runs, so their conditions match
# the earlier matrix. Env: CORES (default 0-7, same as server.sh), NIC,
# BUSY_US.
set -e
CORES=${CORES:-0-7}
NIC=${NIC:-enp65s0f0np0}
PCI=$(basename "$(readlink -f /sys/class/net/$NIC/device)")
# Off by default: with more backends than cores (64 on 8), each backend
# spinning in recv takes CPU from the ones with work. Measured on node0,
# select at 64 clients: 189k TPS without busy polling, 137k with 50 us.
BUSY_US=${BUSY_US:-0}

# "0-3,8" -> "0 1 2 3 8"
expand() {
  local out=() part
  IFS=, read -ra parts <<< "$1"
  for part in "${parts[@]}"; do
    if [[ $part == *-* ]]; then out+=($(seq "${part%-*}" "${part#*-}")); else out+=("$part"); fi
  done
  echo "${out[@]}"
}

comp_irqs() {
  grep "mlx5_comp[0-9]*@pci:$PCI" /proc/interrupts | cut -d: -f1 | tr -d ' '
}

case "$1" in
  on)
    cpus=($(expand "$CORES"))
    sudo ethtool -L "$NIC" combined "${#cpus[@]}"
    sleep 1
    i=0
    for irq in $(comp_irqs); do
      echo "${cpus[$((i % ${#cpus[@]}))]}" | sudo tee /proc/irq/$irq/smp_affinity_list > /dev/null
      i=$((i + 1))
    done
    sudo sysctl -q -w net.core.busy_poll=$BUSY_US net.core.busy_read=$BUSY_US
    ;;
  off)
    sudo ethtool -L "$NIC" combined 32
    sleep 1
    # The default layout: queue i's interrupt on CPU i.
    ncpu=$(nproc --all)
    i=0
    for irq in $(comp_irqs); do
      echo $((i % ncpu)) | sudo tee /proc/irq/$irq/smp_affinity_list > /dev/null 2>&1 || true
      i=$((i + 1))
    done
    sudo sysctl -q -w net.core.busy_poll=0 net.core.busy_read=0
    ;;
  status) ;;
  *) sed -n 2,15p "$0"; exit 1 ;;
esac
echo "queues: $(ethtool -l "$NIC" | awk '/Current/{c=1} c && /Combined/{print $2}')" \
  "busy_poll: $(sysctl -n net.core.busy_poll)" \
  "irq cpus: $(for irq in $(comp_irqs); do cat /proc/irq/$irq/effective_affinity_list; done | sort -n | uniq | tr '\n' ' ')"
