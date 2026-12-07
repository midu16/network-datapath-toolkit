#!/usr/bin/env bash
# End-of-window counter snapshots so rates span the full --duration-minutes interval.
set -uo pipefail
source "${TOOLKIT_HOME}/lib/common.sh"
ensure_layout
log "window-end: capturing end-of-interval NIC/L4/OVS snapshots"

ND_NIC="$(node_dir)/nic"
ND_L4="$(node_dir)/l4"
ND_OVS="$(node_dir)/ovs"
mkdir -p "$ND_NIC" "$ND_L4" "$ND_OVS"

list_netdevs() {
  if [[ -d "${HOST_ROOT}/sys/class/net" ]]; then
    ls -1 "${HOST_ROOT}/sys/class/net"
  else
    ls -1 /sys/class/net
  fi
}

while read -r dev; do
  [[ -z "$dev" || "$dev" == "lo" ]] && continue
  ddir="${ND_NIC}/${dev}"
  mkdir -p "$ddir"
  capture "${ddir}/sysfs-statistics-window-end.txt" bash -lc '
    st="'"${HOST_ROOT}"'/sys/class/net/'"$dev"'/statistics"
    [[ -d "$st" ]] || st="/sys/class/net/'"$dev"'/statistics"
    [[ -d "$st" ]] || exit 0
    date -u +%Y-%m-%dT%H:%M:%SZ
    for f in "$st"/*; do echo "$(basename "$f")=$(cat "$f")"; done
  '
  capture "${ddir}/ethtool-S-window-end.txt" host_cmd ethtool -S "$dev"
done < <(list_netdevs)

PROC="${HOST_ROOT}/proc"
[[ -d "$PROC/net" ]] || PROC="/proc"
capture "${ND_L4}/snmp-window-end.txt" bash -lc "date -u +%Y-%m-%dT%H:%M:%SZ; cat ${PROC}/net/snmp"
capture "${ND_L4}/sockstat-window-end.txt" bash -lc "date -u +%Y-%m-%dT%H:%M:%SZ; cat ${PROC}/net/sockstat"

# Recompute NIC rates over the full window when start+end snapshots exist
python3 - "$ND_NIC" "${GATHER_DURATION_SEC:-600}" <<'PY' >"${ND_NIC}/nic-rates-window.json"
import json, re, sys
from pathlib import Path
nd = Path(sys.argv[1])
default_dt = float(sys.argv[2])

def parse(p):
    d = {}
    ts = None
    if not p.exists():
        return d, ts
    for line in p.read_text(errors="ignore").splitlines():
        if re.match(r"\d{4}-\d{2}-\d{2}T", line):
            ts = line.strip()
            continue
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            if re.fullmatch(r"\d+", v.strip()):
                d[k.strip()] = int(v.strip())
    return d, ts

def parse_ts(ts):
    if not ts:
        return None
    # 2026-12-07T18:00:00Z
    import datetime
    try:
        return datetime.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").timestamp()
    except Exception:
        return None

out = {"duration_sec_fallback": default_dt, "devices": {}}
for devdir in sorted(nd.iterdir()):
    if not devdir.is_dir():
        continue
    a, tsa = parse(devdir / "sysfs-statistics.txt")
    b, tsb = parse(devdir / "sysfs-statistics-window-end.txt")
    if not a or not b:
        continue
    ea, eb = parse_ts(tsa), parse_ts(tsb)
    dt = (eb - ea) if (ea and eb and eb > ea) else default_dt
    if dt <= 0:
        dt = default_dt
    rates = {"dt_sec": dt, "start_utc": tsa, "end_utc": tsb}
    for k in ("rx_bytes", "tx_bytes", "rx_packets", "tx_packets"):
        if k in a and k in b and b[k] >= a[k]:
            rates[k + "_per_s"] = (b[k] - a[k]) / dt
    if "rx_bytes_per_s" in rates:
        rates["rx_bps"] = rates["rx_bytes_per_s"] * 8
    if "tx_bytes_per_s" in rates:
        rates["tx_bps"] = rates["tx_bytes_per_s"] * 8
    if rates.get("rx_packets_per_s"):
        rates["rx_avg_packet_bytes"] = rates.get("rx_bytes_per_s", 0) / max(rates["rx_packets_per_s"], 1e-9)
    if rates.get("tx_packets_per_s"):
        rates["tx_avg_packet_bytes"] = rates.get("tx_bytes_per_s", 0) / max(rates["tx_packets_per_s"], 1e-9)
    out["devices"][devdir.name] = rates
print(json.dumps(out, indent=2))
PY

log "window-end: done"
