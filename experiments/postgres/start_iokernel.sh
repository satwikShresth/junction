#!/bin/bash
# Starts Caladan's iokerneld in TAP mode (no DPDK NIC needed) and gives the
# TAP device the gateway address from caladan_test.config. Safe to re-run.
set -e
J=/local/junction
if pgrep -x iokerneld > /dev/null; then echo "iokerneld already running"; exit 0; fi
sudo $J/lib/caladan/scripts/setup_machine.sh > /dev/null
sudo nohup $J/lib/caladan/iokerneld ias no_hw_qdel -- --allow 00:00.0 \
  --vdev=net_tap0 > /data/iokerneld.log 2>&1 < /dev/null &
for _ in $(seq 30); do ip link show dtap0 > /dev/null 2>&1 && break; sleep 1; done
sudo ip addr replace 192.168.127.1/24 dev dtap0
sudo ip link set dtap0 up
echo "iokerneld up; dtap0 = $(ip -br addr show dtap0 | awk '{print $3}')"
