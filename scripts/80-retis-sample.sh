#!/usr/bin/env bash
# Retis packet journey capture — correlates OVN/OVS/kernel path (R3/R4/R5 enrichment).
set -uo pipefail
source "${TOOLKIT_HOME}/lib/common.sh"
ensure_layout
ND="$(node_dir)/retis"
DURATION="${RETIS_DURATION_SEC:-12}"
EXPORT_PCAP="${RETIS_EXPORT_PCAP:-0}"
log "retis: collecting for ${DURATION}s (pcap=${EXPORT_PCAP}) -> ${ND}"

if ! have retis; then
  warn "retis not found; skipping"
  echo "skipped=retis-missing" >"${ND}/status.txt"
  exit 0
fi

capture "${ND}/retis-version.txt" bash -lc 'retis --version 2>&1 || retis --help 2>&1 | head -20'
capture "${ND}/retis-profiles.txt" bash -lc 'ls -la /usr/share/retis/profiles 2>/dev/null; retis profile list 2>&1 || true'

# Ensure OVS rundir visible for OVS collectors
for d in /var/run/openvswitch "${HOST_ROOT}/var/run/openvswitch"; do
  if [[ -e "${d}/ovs-vswitchd.pid" ]]; then
    export OVS_RUNDIR="$d"
    break
  fi
done
echo "OVS_RUNDIR=${OVS_RUNDIR:-unset}" >"${ND}/ovs-rundir.txt"

# Prefer an OVS-aware profile when available; fall back to collect defaults.
PROFILE_ARGS=()
if [[ -f /usr/share/retis/profiles/ovs.toml ]]; then
  PROFILE_ARGS+=(--profile ovs)
elif retis profile list 2>/dev/null | grep -qi ovs; then
  PROFILE_ARGS+=(--profile ovs)
fi

# Collect filtered events for a short window. Allow-system-changes may be required
# for probes on some kernels; try without first.
EVENTS_OUT="${ND}/retis-events.json"
PCAP_OUT="${ND}/retis-sample.pcap"

collect_cmd=(retis collect -o "${EVENTS_OUT}")
# Add common useful collectors if flags exist
if retis collect --help 2>&1 | grep -q -- '--allow-system-changes'; then
  collect_cmd+=(--allow-system-changes)
fi

{
  echo "# utc_start=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "# cmd: timeout ${DURATION} ${collect_cmd[*]} ${PROFILE_ARGS[*]}"
  timeout "${DURATION}" "${collect_cmd[@]}" "${PROFILE_ARGS[@]}" 2>&1 \
    || timeout "${DURATION}" retis collect -o "${EVENTS_OUT}" --allow-system-changes 2>&1 \
    || timeout "${DURATION}" retis collect -o "${EVENTS_OUT}" 2>&1 \
    || echo "retis collect failed"
  echo "# utc_end=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  ls -la "${ND}" || true
} | tee "${ND}/retis-collect.log"

# Post-process if events exist
if [[ -s "${EVENTS_OUT}" ]]; then
  capture "${ND}/retis-print.txt" bash -lc "retis print '${EVENTS_OUT}' 2>&1 | head -300"
  capture "${ND}/retis-sort.txt" bash -lc "retis sort '${EVENTS_OUT}' 2>&1 | head -200 || true"
  # PCAP is opt-in: unfiltered collect often yields hundreds of MB per node.
  if [[ "${EXPORT_PCAP}" == "1" ]] && retis pcap --help >/dev/null 2>&1; then
    capture "${ND}/retis-pcap.log" bash -lc "retis pcap '${EVENTS_OUT}' -o '${PCAP_OUT}' 2>&1 || true"
  else
    echo "pcap_skipped=RETIS_EXPORT_PCAP=${EXPORT_PCAP}" >"${ND}/retis-pcap.log"
  fi
  python3 - "$EVENTS_OUT" <<'PY' >"${ND}/retis-summary.json"
import json,sys
from pathlib import Path
from collections import Counter
p=Path(sys.argv[1])
protos=Counter(); collectors=Counter(); n=0; max_events=50000
head=p.read_bytes()[:1]
if head == b"[":
    print(json.dumps({
      "events": None,
      "note": "events file is a JSON array; skipped full parse to avoid OOM",
      "bytes": p.stat().st_size,
    }, indent=2))
    raise SystemExit
with p.open(errors="ignore") as fh:
    for line in fh:
        line=line.strip()
        if not line:
            continue
        try:
            e=json.loads(line)
        except Exception:
            continue
        if not isinstance(e, dict):
            continue
        n += 1
        if n > max_events:
            continue
        collectors[e.get("collector") or e.get("section_type") or "unknown"] += 1
        for path in (("packet","protocol"), ("l4","protocol"), ("meta","protocol")):
            cur=e; ok=True
            for k in path:
                if isinstance(cur, dict) and k in cur:
                    cur=cur[k]
                else:
                    ok=False
                    break
            if ok:
                protos[str(cur)] += 1
                break
print(json.dumps({
  "events": n,
  "collectors_sampled": dict(collectors),
  "protocols_guess_sampled": dict(protos),
  "bytes": p.stat().st_size,
  "sampled_cap": max_events,
}, indent=2))
PY
  echo "status=ok events_file=${EVENTS_OUT}" >"${ND}/status.txt"
else
  echo "status=no-events" >"${ND}/status.txt"
  warn "retis produced no events file (capabilities/tracefs/BTF may be restricted)"
fi

log "retis: done"
