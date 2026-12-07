#!/usr/bin/env bash
# Addresses R2 enrichment + R3 Kernel-VF / per-queue gaps via ethtool (not in default node-exporter).
set -uo pipefail
source "${TOOLKIT_HOME}/lib/common.sh"
ensure_layout
ND="$(node_dir)/nic"
log "nic: collecting ethtool / sysfs counters -> ${ND}"

list_netdevs() {
  if [[ -d "${HOST_ROOT}/sys/class/net" ]]; then
    ls -1 "${HOST_ROOT}/sys/class/net"
  else
    ls -1 /sys/class/net
  fi
}

while read -r dev; do
  [[ -z "$dev" || "$dev" == "lo" ]] && continue
  ddir="${ND}/${dev}"
  mkdir -p "$ddir"
  capture "${ddir}/ethtool-i.txt" host_cmd ethtool -i "$dev"
  capture "${ddir}/ethtool-k.txt" host_cmd ethtool -k "$dev"
  capture "${ddir}/ethtool-l.txt" host_cmd ethtool -l "$dev"
  capture "${ddir}/ethtool-g.txt" host_cmd ethtool -g "$dev"
  capture "${ddir}/ethtool-S.txt" host_cmd ethtool -S "$dev"
  capture "${ddir}/ethtool-n.txt" host_cmd ethtool -n "$dev"
  capture "${ddir}/ethtool-a.txt" host_cmd ethtool -a "$dev"
  capture "${ddir}/ethtool.txt" host_cmd ethtool "$dev"
  # IRQ / queue affinity (R6-related NIC queue/core mapping)
  capture "${ddir}/irq-affinity.txt" bash -lc '
    for f in /proc/irq/*/friendly_name /proc/irq/*/affinity_hint /proc/irq/*/smp_affinity_list; do
      [[ -e "$f" ]] || continue
    done
    grep -l "'"$dev"'" /proc/interrupts >/dev/null 2>&1 || true
    echo "=== /proc/interrupts (filtered) ==="
    grep -E "('"$dev"'|CPU)" /proc/interrupts || true
    echo "=== rps/xps ==="
    for q in '"${HOST_ROOT}"'/sys/class/net/'"$dev"'/queues/* /sys/class/net/'"$dev"'/queues/*; do
      [[ -e "$q" ]] || continue
      echo "-- $q"
      for f in rps_cpus xps_cpus rps_flow_cnt; do
        [[ -f "$q/$f" ]] && echo "$f=$(cat "$q/$f")"
      done
    done
  '
  # Snapshot of basic sysfs counters for later bps/pps derivation between samples
  capture "${ddir}/sysfs-statistics.txt" bash -lc '
    st="'"${HOST_ROOT}"'/sys/class/net/'"$dev"'/statistics"
    [[ -d "$st" ]] || st="/sys/class/net/'"$dev"'/statistics"
    [[ -d "$st" ]] || { echo "no statistics"; exit 0; }
    date -u +%Y-%m-%dT%H:%M:%SZ
    for f in "$st"/*; do echo "$(basename "$f")=$(cat "$f")"; done
  '
done < <(list_netdevs)

# Interim dual sample for early approx rates (full-window rates come from 95-window-end).
GAP="${NIC_RATE_GAP_SEC:-5}"
log "nic: interim rate gap ${GAP}s"
sleep "${GAP}"
while read -r dev; do
  [[ -z "$dev" || "$dev" == "lo" ]] && continue
  capture "${ND}/${dev}/sysfs-statistics-interim.txt" bash -lc '
    st="'"${HOST_ROOT}"'/sys/class/net/'"$dev"'/statistics"
    [[ -d "$st" ]] || st="/sys/class/net/'"$dev"'/statistics"
    [[ -d "$st" ]] || exit 0
    date -u +%Y-%m-%dT%H:%M:%SZ
    for f in "$st"/*; do echo "$(basename "$f")=$(cat "$f")"; done
  '
done < <(list_netdevs)

# Compute approx rates from the interim sysfs snapshots.
python3 - "$ND" "$GAP" <<'PY' >"${ND}/nic-rates-approx.json"
import json, sys, re
from pathlib import Path
nd = Path(sys.argv[1])
dt = float(sys.argv[2])
out = {"utc_note": f"approx rates from two sysfs snapshots ~{dt}s apart", "gap_sec": dt, "devices": {}}

def parse(p):
    d = {}
    if not p.exists():
        return d
    for line in p.read_text(errors="ignore").splitlines():
        if "=" in line and not line.startswith("#"):
            k,v = line.split("=",1)
            if re.fullmatch(r"\d+", v.strip()):
                d[k.strip()] = int(v.strip())
    return d

for devdir in sorted(nd.iterdir()):
    if not devdir.is_dir():
        continue
    a = parse(devdir/"sysfs-statistics.txt")
    b = parse(devdir/"sysfs-statistics-interim.txt")
    if not a or not b:
        # backward-compat with older filename
        b = parse(devdir/"sysfs-statistics-5s.txt")
    if not a or not b:
        continue
    rates = {}
    for k in ("rx_bytes","tx_bytes","rx_packets","tx_packets"):
        if k in a and k in b and b[k] >= a[k]:
            rates[k+"_per_s"] = (b[k]-a[k])/dt
    if "rx_bytes_per_s" in rates:
        rates["rx_bps"] = rates["rx_bytes_per_s"]*8
    if "tx_bytes_per_s" in rates:
        rates["tx_bps"] = rates["tx_bytes_per_s"]*8
    if rates.get("rx_packets_per_s"):
        rates["rx_avg_packet_bytes"] = rates.get("rx_bytes_per_s",0)/max(rates["rx_packets_per_s"],1e-9)
    if rates.get("tx_packets_per_s"):
        rates["tx_avg_packet_bytes"] = rates.get("tx_bytes_per_s",0)/max(rates["tx_packets_per_s"],1e-9)
    out["devices"][devdir.name] = rates
print(json.dumps(out, indent=2))
PY

log "nic: done"
