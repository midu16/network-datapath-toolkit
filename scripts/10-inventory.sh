#!/usr/bin/env bash
# Gap context: which dataplanes / NICs / VF / DPDK actually exist on this node.
set -uo pipefail
# shellcheck source=/dev/null
source "${TOOLKIT_HOME}/lib/common.sh"
ensure_layout
ND="$(node_dir)/inventory"
log "inventory: collecting node/dataplane inventory -> ${ND}"

capture "${ND}/uname.txt" uname -a
capture "${ND}/os-release.txt" bash -lc "cat ${HOST_ROOT}/etc/os-release 2>/dev/null || cat /etc/os-release"
capture "${ND}/cpuinfo-model.txt" bash -lc "grep -E '^(processor|model name|flags)' ${HOST_ROOT}/proc/cpuinfo | head -80"
capture "${ND}/ip-link.txt" host_cmd ip -d link
capture "${ND}/ip-addr.txt" host_cmd ip -d addr
capture "${ND}/ip-route.txt" host_cmd ip route
capture "${ND}/ip-rule.txt" host_cmd ip rule
capture "${ND}/lspci-net.txt" bash -lc "lspci -nn | grep -iE 'net|ethernet|infiniband|mellanox|intel.*x710|virtio' || true"
capture "${ND}/netdevs.txt" bash -lc "ls -l ${HOST_ROOT}/sys/class/net 2>/dev/null || ls -l /sys/class/net"

# VF / SR-IOV sysfs probe (addresses Kernel-VF gap presence)
{
  echo "# utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  for n in "${HOST_ROOT}"/sys/class/net/* /sys/class/net/*; do
    [[ -e "$n" ]] || continue
    dev=$(basename "$n")
    [[ "$dev" == "*" ]] && continue
    device_link="${n}/device"
    [[ -e "$device_link" ]] || continue
    sriov_numvfs="${device_link}/sriov_numvfs"
    sriov_totalvfs="${device_link}/sriov_totalvfs"
    if [[ -f "$sriov_numvfs" || -f "$sriov_totalvfs" ]]; then
      echo "device=${dev}"
      [[ -f "$sriov_totalvfs" ]] && echo "  sriov_totalvfs=$(cat "$sriov_totalvfs")"
      [[ -f "$sriov_numvfs" ]] && echo "  sriov_numvfs=$(cat "$sriov_numvfs")"
      echo "  physfn=$(basename "$(readlink -f "${device_link}/physfn" 2>/dev/null || true)")"
    fi
    # Detect VF by physfn presence
    if [[ -e "${device_link}/physfn" ]]; then
      echo "vf_device=${dev} physfn=$(basename "$(readlink -f "${device_link}/physfn")")"
    fi
  done
} >"${ND}/sriov-sysfs.txt" 2>&1 || true

# DPDK / OVS datapath type hints from host
capture "${ND}/ovs-vsctl-show.txt" bash -lc '
  if [[ -S /var/run/openvswitch/db.sock || -S '"${HOST_ROOT}"'/var/run/openvswitch/db.sock ]]; then
    export OVS_RUNDIR=/var/run/openvswitch
    [[ -S /var/run/openvswitch/db.sock ]] || export OVS_RUNDIR='"${HOST_ROOT}"'/var/run/openvswitch
    ovs-vsctl --no-wait show 2>/dev/null || chroot '"${HOST_ROOT}"' ovs-vsctl --no-wait show 2>/dev/null || true
  else
    echo "ovs db.sock not found"
  fi
'
capture "${ND}/dpdk-devbind.txt" bash -lc '
  for c in dpdk-devbind.py dpdk-devbind; do
    if command -v $c >/dev/null; then $c --status; exit 0; fi
    if [[ -x '"${HOST_ROOT}"'/usr/bin/$c ]]; then chroot '"${HOST_ROOT}"' /usr/bin/$c --status; exit 0; fi
  done
  echo "dpdk-devbind not present"
'
capture "${ND}/cmdline.txt" bash -lc "cat ${HOST_ROOT}/proc/cmdline 2>/dev/null || cat /proc/cmdline"
capture "${ND}/isolcpus-effective.txt" bash -lc "
  echo cmdline_isolcpus=\$(tr ' ' '\n' < ${HOST_ROOT}/proc/cmdline 2>/dev/null | grep ^isolcpus= || true)
  echo cmdline_nohz_full=\$(tr ' ' '\n' < ${HOST_ROOT}/proc/cmdline 2>/dev/null | grep ^nohz_full= || true)
  echo cmdline_rcu_nocbs=\$(tr ' ' '\n' < ${HOST_ROOT}/proc/cmdline 2>/dev/null | grep ^rcu_nocbs= || true)
  echo cpuset_effective=\$(cat ${HOST_ROOT}/sys/devices/system/cpu/isolated 2>/dev/null || cat /sys/devices/system/cpu/isolated 2>/dev/null || true)
"

python3 - <<PY >"${ND}/inventory-summary.json"
import json, os, glob, re
host="${HOST_ROOT}"
nets=sorted(os.path.basename(p) for p in glob.glob(host+"/sys/class/net/*")+glob.glob("/sys/class/net/*") if os.path.isdir(p))
vfs=[]; pf=[]
seen=set()
for n in nets:
  if n in seen: continue
  seen.add(n)
  for root in (host, ""):
    base=f"{root}/sys/class/net/{n}/device"
    if os.path.exists(base+"/physfn"):
      vfs.append(n)
    if os.path.exists(base+"/sriov_totalvfs"):
      try:
        pf.append({"device": n, "totalvfs": open(base+"/sriov_totalvfs").read().strip(),
                   "numvfs": open(base+"/sriov_numvfs").read().strip() if os.path.exists(base+"/sriov_numvfs") else None})
      except Exception:
        pass
print(json.dumps({
  "node": "${NODE_NAME}",
  "utc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "netdevs": sorted(set(nets)),
  "vf_netdevs": sorted(set(vfs)),
  "sriov_pfs": pf,
  "gap_hints": {
    "kernel_vf_present": bool(vfs or pf),
    "dpdk_bind_tool_present": False
  }
}, indent=2))
PY

log "inventory: done"
