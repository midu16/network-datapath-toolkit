#!/usr/bin/env bash
# Build a correlation manifest for future Prometheus / playback joins.
set -uo pipefail
source "${TOOLKIT_HOME}/lib/common.sh"
ensure_layout
ND="$(node_dir)/meta"
log "correlate: writing manifests -> ${ND}"

START_UTC="${GATHER_START_UTC:-}"
END_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
PROM_SNAPSHOT_DIR="${PROM_SNAPSHOT_DIR:-}"
TRAFFIC_START_UTC="${TRAFFIC_START_UTC:-}"
TRAFFIC_END_UTC="${TRAFFIC_END_UTC:-}"

python3 - <<PY >"${ND}/correlation-manifest.json"
import json, os, glob, pathlib
node=os.environ.get("NODE_NAME","unknown")
base=pathlib.Path(os.environ.get("OUTPUT_DIR","/export")) / "nodes" / node
def exists(rel):
    return (base/rel).exists()
def read_json(rel):
    p=base/rel
    if not p.exists():
        return None
    try:
        return json.loads(p.read_text())
    except Exception as e:
        return {"error": str(e)}

gaps={
  "R3_dpdk": {
    "addressed_by": ["inventory/dpdk-devbind.txt","ovs/appctl-dpdk-pmd-stats.txt","ovs/appctl-pmd-rxq-show.txt","retis/"],
    "present_on_node": None,
  },
  "R3_kernel_vf": {
    "addressed_by": ["inventory/sriov-sysfs.txt","nic/*/ethtool-S.txt"],
    "summary": read_json("inventory/inventory-summary.json"),
  },
  "R3_ovn": {
    "addressed_by": ["ovs/ovs-interface-statistics.json","ovs/ofctl-dump-ports-*.txt","retis/","nic/genev_sys_*/"],
    "ovs_interfaces": (read_json("ovs/ovs-interface-statistics.json") or {}).get("count"),
  },
  "R4_avg_packet_size": {
    "addressed_by": ["nic/nic-rates-approx.json","ovs/ovs-interface-statistics.json"],
  },
  "R5_l4_mix": {
    "addressed_by": ["l4/l4-counters.json","retis/retis-summary.json"],
    "l4": read_json("l4/l4-counters.json"),
  },
  "R6_forwarding_cores": {
    "addressed_by": ["cpu/cpu-isolation-summary.json","cpu/irq-smp-affinity.txt","nic/*/irq-affinity.txt","ovs/appctl-pmd-rxq-show.txt"],
    "cpu": read_json("cpu/cpu-isolation-summary.json"),
  },
}

manifest={
  "schema": "network-datapath-toolkit.correlation.v1",
  "node": node,
  "gather_start_utc": os.environ.get("GATHER_START_UTC"),
  "gather_end_utc": "${END_UTC}",
  "gather_duration_minutes": float(os.environ.get("GATHER_DURATION_MINUTES") or "10"),
  "gather_duration_sec": int(float(os.environ.get("GATHER_DURATION_SEC") or "600")),
  "gather_window_end_utc_planned": os.environ.get("GATHER_END_UTC_PLANNED"),
  "traffic_window_utc": {
    "start": os.environ.get("TRAFFIC_START_UTC") or None,
    "end": os.environ.get("TRAFFIC_END_UTC") or None,
  },
  "prometheus_snapshot_dir": os.environ.get("PROM_SNAPSHOT_DIR") or None,
  "query_hint": "Join node artifacts to PromQL over gather_start_utc..gather_end_utc (duration_minutes window). Prefer explicit time=/start/end within the TSDB block or WAL window.",
  "artifact_status": {
    "inventory": exists("inventory/inventory-summary.json"),
    "nic_rates": exists("nic/nic-rates-approx.json"),
    "nic_rates_window": exists("nic/nic-rates-window.json"),
    "ovs_ifaces": exists("ovs/ovs-interface-statistics.json"),
    "cpu": exists("cpu/cpu-isolation-summary.json"),
    "l4": exists("l4/l4-counters.json"),
    "perf": exists("perf/status.txt"),
    "ftrace": exists("ftrace/status.txt"),
    "retis": exists("retis/status.txt"),
    "sos": exists("sos/status.txt"),
  },
  "gap_coverage": gaps,
  "promql_join_examples": [
    "sum by (instance) (rate(node_network_receive_bytes_total{instance\\\"=~\\\""+node+".*\\\",device=\\\"enp3s0\\\"}[2m])*8)",
    "sum by (instance) (rate(ovs_vswitchd_dp_packets_total[2m]))",
  ],
}
print(json.dumps(manifest, indent=2))
PY

# Cluster-level rollup file (appended by each node via shared volume; also local copy)
cp -f "${ND}/correlation-manifest.json" "${OUTPUT_DIR}/meta/correlation-${NODE_NAME}.json" 2>/dev/null || true

# Human-readable summary
{
  echo "node=${NODE_NAME}"
  echo "gather_end_utc=${END_UTC}"
  echo "artifacts:"
  find "$(node_dir)" -type f | sort | sed 's|^|  |'
} >"${ND}/artifact-index.txt"

log "correlate: done"
