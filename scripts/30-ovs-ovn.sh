#!/usr/bin/env bash
# Addresses R3 OVN bucket gap: OVS port/interface stats not exposed as Prom bytes/pps.
set -uo pipefail
source "${TOOLKIT_HOME}/lib/common.sh"
ensure_layout
ND="$(node_dir)/ovs"
log "ovs: collecting OVS/OVN datapath stats -> ${ND}"

OVS_RUNDIR_CANDIDATES=(
  /var/run/openvswitch
  "${HOST_ROOT}/var/run/openvswitch"
  /host/var/run/openvswitch
)
OVS_RUNDIR=""
for d in "${OVS_RUNDIR_CANDIDATES[@]}"; do
  if [[ -S "${d}/db.sock" || -e "${d}/ovs-vswitchd.pid" ]]; then
    OVS_RUNDIR="$d"
    break
  fi
done
echo "OVS_RUNDIR=${OVS_RUNDIR:-not-found}" >"${ND}/ovs-rundir.txt"
export OVS_RUNDIR="${OVS_RUNDIR:-/var/run/openvswitch}"

ovs() {
  if have ovs-vsctl; then ovs-vsctl "$@"; return; fi
  if [[ -x "${HOST_ROOT}/usr/bin/ovs-vsctl" ]]; then chroot "${HOST_ROOT}" ovs-vsctl "$@"; return; fi
  return 127
}
ovsapp() {
  if have ovs-appctl; then ovs-appctl "$@"; return; fi
  if [[ -x "${HOST_ROOT}/usr/bin/ovs-appctl" ]]; then chroot "${HOST_ROOT}" ovs-appctl "$@"; return; fi
  return 127
}
ovsof() {
  if have ovs-ofctl; then ovs-ofctl "$@"; return; fi
  if [[ -x "${HOST_ROOT}/usr/bin/ovs-ofctl" ]]; then chroot "${HOST_ROOT}" ovs-ofctl "$@"; return; fi
  return 127
}
ovsdp() {
  if have ovs-dpctl; then ovs-dpctl "$@"; return; fi
  if [[ -x "${HOST_ROOT}/usr/bin/ovs-dpctl" ]]; then chroot "${HOST_ROOT}" ovs-dpctl "$@"; return; fi
  return 127
}

capture "${ND}/ovs-vsctl-show.txt" ovs --no-wait show
capture "${ND}/ovs-vsctl-list-br.txt" ovs --no-wait list-br
capture "${ND}/ovs-vsctl-get-Open_vSwitch.txt" ovs --no-wait get Open_vSwitch . other_config datapath_types dpdk_initialized 2>/dev/null || \
  capture "${ND}/ovs-vsctl-get-Open_vSwitch.txt" ovs --no-wait list Open_vSwitch

capture "${ND}/dpctl-show.txt" ovsdp show
capture "${ND}/dpctl-dump-flows-count.txt" bash -lc 'ovs-dpctl dump-flows 2>/dev/null | wc -l || chroot '"${HOST_ROOT}"' ovs-dpctl dump-flows 2>/dev/null | wc -l || echo 0'

# Per-interface stats (bytes/packets) — key OVN gap closer
capture "${ND}/appctl-dpif-show.txt" ovsapp dpif/show
capture "${ND}/appctl-coverage.txt" ovsapp coverage/show
capture "${ND}/appctl-memory.txt" ovsapp memory/show
capture "${ND}/appctl-bond-list.txt" ovsapp bond/list
capture "${ND}/appctl-lacp-show.txt" ovsapp lacp/show

# Interface stats via ovs-vsctl list interface
capture "${ND}/vsctl-list-interface.txt" ovs --no-wait --columns=name,type,ofport,mac_in_use,link_state,statistics,status list Interface
capture "${ND}/vsctl-list-port.txt" ovs --no-wait list Port
capture "${ND}/vsctl-list-bridge.txt" ovs --no-wait list Bridge

# Bridge port dumps
if bridges=$(ovs --no-wait list-br 2>/dev/null); then
  for br in $bridges; do
    capture "${ND}/ofctl-show-${br}.txt" ovsof -O OpenFlow13 show "$br"
    capture "${ND}/ofctl-dump-ports-${br}.txt" ovsof -O OpenFlow13 dump-ports "$br"
    capture "${ND}/ofctl-dump-ports-desc-${br}.txt" ovsof -O OpenFlow13 dump-ports-desc "$br"
  done
fi

# PMD / DPDK threads if present (R6)
capture "${ND}/appctl-dpdk-pmd-stats.txt" ovsapp dpdk/pmd-stats-show
capture "${ND}/appctl-dpdk-get-malloc.txt" ovsapp dpdk/get-malloc-stats
capture "${ND}/appctl-pmd-rxq-show.txt" ovsapp dpif-netdev/pmd-rxq-show
capture "${ND}/appctl-pmd-stats-clear-note.txt" bash -lc 'echo "pmd stats probed; not cleared"'

# Parse interface statistics into JSON for correlation
python3 - "$ND" <<'PY' >"${ND}/ovs-interface-statistics.json"
import json, re, sys
from pathlib import Path
text = Path(sys.argv[1], "vsctl-list-interface.txt").read_text(errors="ignore")
ifaces = []
cur = {}
for line in text.splitlines():
    if line.startswith("name"):
        if cur.get("name"):
            ifaces.append(cur)
        cur = {"name": line.split(":",1)[-1].strip().strip('"')}
    elif line.strip().startswith("type"):
        cur["type"] = line.split(":",1)[-1].strip().strip('"')
    elif "statistics" in line and ":" in line:
        raw = line.split(":",1)[-1].strip()
        stats = {}
        for k,v in re.findall(r'"?([A-Za-z0-9_]+)"?=(\d+)', raw):
            stats[k]=int(v)
        cur["statistics"]=stats
if cur.get("name"):
    ifaces.append(cur)
# derive avg packet sizes where possible
for i in ifaces:
    s=i.get("statistics") or {}
    rx_b, rx_p = s.get("rx_bytes"), s.get("rx_packets")
    tx_b, tx_p = s.get("tx_bytes"), s.get("tx_packets")
    derived={}
    if rx_b is not None and rx_p:
        derived["rx_avg_packet_bytes"]=rx_b/max(rx_p,1)
    if tx_b is not None and tx_p:
        derived["tx_avg_packet_bytes"]=tx_b/max(tx_p,1)
    i["derived"]=derived
print(json.dumps({"interfaces": ifaces, "count": len(ifaces)}, indent=2))
PY

log "ovs: done"
