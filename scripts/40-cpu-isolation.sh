#!/usr/bin/env bash
# Addresses R6 forwarding-core limits: isolated CPUs, IRQ affinity, RPS/XPS, Tuned state.
set -uo pipefail
source "${TOOLKIT_HOME}/lib/common.sh"
ensure_layout
ND="$(node_dir)/cpu"
log "cpu: collecting isolation / IRQ / cpuset -> ${ND}"

capture "${ND}/lscpu.txt" host_cmd lscpu
capture "${ND}/nproc.txt" bash -lc 'nproc; echo online=$(cat /sys/devices/system/cpu/online); echo possible=$(cat /sys/devices/system/cpu/possible); echo isolated=$(cat /sys/devices/system/cpu/isolated 2>/dev/null || true)'
capture "${ND}/cmdline.txt" bash -lc "cat ${HOST_ROOT}/proc/cmdline 2>/dev/null || cat /proc/cmdline"
capture "${ND}/interrupts.txt" bash -lc "cat ${HOST_ROOT}/proc/interrupts 2>/dev/null || cat /proc/interrupts"
capture "${ND}/softirqs.txt" bash -lc "cat ${HOST_ROOT}/proc/softirqs 2>/dev/null || cat /proc/softirqs"
capture "${ND}/irq-smp-affinity.txt" bash -lc '
  for d in /proc/irq/[0-9]*; do
    [[ -d "$d" ]] || continue
    n=$(basename "$d")
    list=$(cat "$d/smp_affinity_list" 2>/dev/null || true)
    echo "irq=$n smp_affinity_list=$list"
  done | head -500
'

# cgroup cpuset for kubelet / ovs / critical slices
capture "${ND}/cgroup-cpuset.txt" bash -lc '
  roots=("'"${HOST_ROOT}"'/sys/fs/cgroup" /sys/fs/cgroup)
  for root in "${roots[@]}"; do
    [[ -d "$root" ]] || continue
    echo "ROOT $root"
    find "$root" -name cpuset.cpus 2>/dev/null | head -200 | while read -r f; do
      val=$(cat "$f" 2>/dev/null || true)
      [[ -n "$val" ]] || continue
      echo "$f=$val"
    done
    break
  done
'

# Tuned / PerformanceProfile artifacts on host if present
capture "${ND}/tuned-active.txt" bash -lc '
  if [[ -f '"${HOST_ROOT}"'/etc/tuned/active_profile ]]; then cat '"${HOST_ROOT}"'/etc/tuned/active_profile; fi
  if [[ -x '"${HOST_ROOT}"'/usr/sbin/tuned-adm ]]; then chroot '"${HOST_ROOT}"' tuned-adm active; chroot '"${HOST_ROOT}"' tuned-adm recommend; fi
'
capture "${ND}/kernel-cpu-isolation.txt" bash -lc '
  for f in isolated nohz_full; do
    p="'"${HOST_ROOT}"'/sys/devices/system/cpu/$f"
    [[ -f "$p" ]] && echo "$f=$(cat "$p")"
  done
  for f in '"${HOST_ROOT}"'/sys/devices/system/cpu/cpu*/topology/thread_siblings_list; do
    [[ -e "$f" ]] || continue
  done
  echo "numa_nodes=$(ls -d '"${HOST_ROOT}"'/sys/devices/system/node/node* 2>/dev/null | wc -l)"
'

python3 - "$ND" <<'PY' >"${ND}/cpu-isolation-summary.json"
import json, re, sys
from pathlib import Path
nd = Path(sys.argv[1])
cmdline = (nd/"cmdline.txt").read_text(errors="ignore")
def kv(prefix):
    m=re.search(rf"{prefix}=([^\s]+)", cmdline)
    return m.group(1) if m else None
summary={
  "isolcpus": kv("isolcpus"),
  "nohz_full": kv("nohz_full"),
  "rcu_nocbs": kv("rcu_nocbs"),
  "tuned_active": (nd/"tuned-active.txt").read_text(errors="ignore").strip()[:200],
  "forwarding_core_limit_configured": bool(kv("isolcpus") or kv("nohz_full")),
}
print(json.dumps(summary, indent=2))
PY

log "cpu: done"
