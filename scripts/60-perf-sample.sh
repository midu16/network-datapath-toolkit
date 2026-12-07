#!/usr/bin/env bash
# Short perf sampling for forwarding/CPU correlation (R6 + datapath CPU cost).
set -uo pipefail
source "${TOOLKIT_HOME}/lib/common.sh"
ensure_layout
ND="$(node_dir)/perf"
DURATION="${PERF_DURATION_SEC:-10}"
log "perf: sampling for ${DURATION}s -> ${ND}"

if ! have perf; then
  warn "perf not found; skipping"
  echo "skipped=perf-missing" >"${ND}/status.txt"
  exit 0
fi

capture "${ND}/perf-version.txt" perf version
capture "${ND}/perf-list-hw.txt" perf list hw
capture "${ND}/perf-stat.txt" bash -lc "
  timeout ${DURATION} perf stat -a -e cycles,instructions,cache-misses,context-switches,cpu-migrations,net_packets_in,net_packets_out sleep ${DURATION} 2>&1 \
  || timeout ${DURATION} perf stat -a -- sleep ${DURATION} 2>&1
"

# Lightweight record+script for top networking-related symbols (best-effort)
capture "${ND}/perf-top-netdev.txt" bash -lc "
  timeout $((DURATION+5)) perf top -a -n --stdio -e cycles:u,cycles:k 2>&1 | head -80 || true
"

# If ovs-vswitchd pid known, stat that process
pid=""
for p in /var/run/openvswitch/ovs-vswitchd.pid "${HOST_ROOT}/var/run/openvswitch/ovs-vswitchd.pid"; do
  [[ -f "$p" ]] && pid=$(cat "$p" | tr -d '[:space:]') && break
done
if [[ -n "$pid" ]]; then
  capture "${ND}/perf-stat-ovs-vswitchd.txt" bash -lc "timeout ${DURATION} perf stat -p ${pid} -- sleep ${DURATION} 2>&1 || true"
  echo "$pid" >"${ND}/ovs-vswitchd.pid"
fi

echo "status=ok duration_sec=${DURATION}" >"${ND}/status.txt"
log "perf: done"
