#!/usr/bin/env bash
# Short ftrace / trace-cmd sample for softirq/netif/ovs path visibility.
set -uo pipefail
source "${TOOLKIT_HOME}/lib/common.sh"
ensure_layout
ND="$(node_dir)/ftrace"
DURATION="${FTRACE_DURATION_SEC:-8}"
log "ftrace: sampling for ${DURATION}s -> ${ND}"

TRACEFS=""
for d in /sys/kernel/tracing /sys/kernel/debug/tracing "${HOST_ROOT}/sys/kernel/tracing"; do
  if [[ -d "$d" ]]; then TRACEFS="$d"; break; fi
done
echo "TRACEFS=${TRACEFS:-missing}" >"${ND}/tracefs.txt"
if [[ -z "$TRACEFS" ]]; then
  warn "tracefs not mounted; skipping ftrace"
  echo "skipped=tracefs-missing" >"${ND}/status.txt"
  exit 0
fi

capture "${ND}/available-tracers.txt" bash -lc "cat ${TRACEFS}/available_tracers"
capture "${ND}/available-events-net.txt" bash -lc "grep -E 'netif|napi|skb|net_|softirq|ovs' ${TRACEFS}/available_events 2>/dev/null | head -200 || ls ${TRACEFS}/events/net 2>/dev/null | head"

if have trace-cmd; then
  capture "${ND}/trace-cmd-list.txt" trace-cmd list -e 2>&1 | head -200
  # Best-effort record of networking softirqs / net events
  capture "${ND}/trace-cmd-record.txt" bash -lc "
    cd '${ND}'
    timeout $((DURATION+10)) trace-cmd record -e net:netif_rx -e net:netif_receive_skb -e net:net_dev_xmit -e irq:softirq_entry -e irq:softirq_exit \
      sleep ${DURATION} 2>&1 || \
    timeout $((DURATION+10)) trace-cmd record -e net sleep ${DURATION} 2>&1 || true
    if [[ -f trace.dat ]]; then
      trace-cmd report trace.dat 2>/dev/null | head -400 > trace-report.txt || true
      ls -la trace.dat >> trace-cmd-record.txt
    fi
  "
else
  warn "trace-cmd missing; using raw ftrace snapshot"
  capture "${ND}/raw-ftrace.txt" bash -lc "
    echo 0 > '${TRACEFS}/tracing_on' || true
    echo nop > '${TRACEFS}/current_tracer' || true
    echo > '${TRACEFS}/trace' || true
    echo 1 > '${TRACEFS}/events/net/enable' 2>/dev/null || true
    echo 1 > '${TRACEFS}/tracing_on'
    sleep ${DURATION}
    echo 0 > '${TRACEFS}/tracing_on'
    head -c 2M '${TRACEFS}/trace' || true
    echo 0 > '${TRACEFS}/events/net/enable' 2>/dev/null || true
  "
fi

echo "status=ok duration_sec=${DURATION}" >"${ND}/status.txt"
log "ftrace: done"
