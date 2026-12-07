#!/usr/bin/env bash
# Orchestrate build-context ConfigMap, DaemonSet deploy, wait, and export.
set -euo pipefail

KUBECONFIG="${KUBECONFIG:-/home/midu/kubeconfig}"
export KUBECONFIG
NAMESPACE="${NAMESPACE:-network-datapath-toolkit}"
IMAGE="${IMAGE:-quay.io/midu/network-datapath-toolkit:latest}"
OUT="${OUT:-$(cd "$(dirname "$0")/.." && pwd)/out/cluster-export}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Observation window passed into the gather pods (minutes, default 10)
DURATION_MINUTES="${DURATION_MINUTES:-${GATHER_DURATION_MINUTES:-10}}"
# Export filters: skip huge retis blobs by default (override with EXPORT_FULL=1)
EXPORT_FULL="${EXPORT_FULL:-0}"

usage() {
  cat <<EOF
Usage: $0 [deploy|wait|export|undeploy|all] [options]

Options:
  -d, --duration-minutes N   Gather observation window in minutes (default: 10)
  --export-full              Include retis-events.json / *.pcap in export
  -h, --help                 Show help

Env:
  DURATION_MINUTES / GATHER_DURATION_MINUTES   Same as -d
  EXPORT_FULL=1                                Same as --export-full
  IMAGE, OUT, KUBECONFIG, NAMESPACE, IMAGE_PULL_POLICY
EOF
}

ACTION="all"
CLI_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    deploy|wait|export|undeploy|all)
      ACTION="$1"; shift ;;
    -d|--duration-minutes|--duration-min)
      DURATION_MINUTES="$2"; shift 2 ;;
    --duration-minutes=*|--duration-min=*)
      DURATION_MINUTES="${1#*=}"; shift ;;
    --export-full)
      EXPORT_FULL=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      CLI_ARGS+=("$1"); shift ;;
  esac
done

oc_cmd() { oc --kubeconfig="${KUBECONFIG}" "$@"; }

ensure_ns() {
  oc_cmd apply -f "${ROOT}/deploy/namespace.yaml"
  oc_cmd adm policy add-scc-to-user privileged -z network-datapath-toolkit -n "${NAMESPACE}" >/dev/null 2>&1 || true
}

write_context_cm() {
  local traffic_start="" traffic_end="" prom=""
  [[ -f /home/midu/demo-run/traffic-start-utc.txt ]] && traffic_start=$(cat /home/midu/demo-run/traffic-start-utc.txt)
  [[ -f /home/midu/demo-run/traffic-end-utc.txt ]] && traffic_end=$(cat /home/midu/demo-run/traffic-end-utc.txt)
  if [[ -d /home/midu/demo-run ]]; then
    prom=$(find /home/midu/demo-run -type d -path '*/prometheus-snapshot/*' -name '20*' 2>/dev/null | sort | tail -1 || true)
  fi
  oc_cmd -n "${NAMESPACE}" create configmap gather-context \
    --from-literal=traffic_start_utc="${traffic_start}" \
    --from-literal=traffic_end_utc="${traffic_end}" \
    --from-literal=prom_snapshot_dir="${prom}" \
    --from-literal=duration_minutes="${DURATION_MINUTES}" \
    --dry-run=client -o yaml | oc_cmd apply -f -
}

deploy() {
  ensure_ns
  write_context_cm
  local ds
  ds=$(sed "s|image: .*|image: ${IMAGE}|" "${ROOT}/deploy/daemonset.yaml")
  if [[ "${IMAGE_PULL_POLICY:-}" ]]; then
    ds=$(printf '%s\n' "$ds" | sed "s|imagePullPolicy: .*|imagePullPolicy: ${IMAGE_PULL_POLICY}|")
  fi
  ds=$(printf '%s\n' "$ds" | awk -v m="${DURATION_MINUTES}" '
    /name: GATHER_DURATION_MINUTES/ { print; getline; sub(/value: .*/, "value: \"" m "\""); print; next }
    { print }
  ')
  printf '%s\n' "$ds" | oc_cmd apply -f -
  oc_cmd -n "${NAMESPACE}" set env ds/network-datapath-gather \
    GATHER_DURATION_MINUTES="${DURATION_MINUTES}" \
    RETIS_EXPORT_PCAP="${RETIS_EXPORT_PCAP:-0}"
  # Clear fixed per-module durations so gather derives budgets from the window
  oc_cmd -n "${NAMESPACE}" set env ds/network-datapath-gather \
    PERF_DURATION_SEC- FTRACE_DURATION_SEC- RETIS_DURATION_SEC- NIC_RATE_GAP_SEC- || true
  oc_cmd -n "${NAMESPACE}" rollout status ds/network-datapath-gather --timeout=180s || true
}

wait_done() {
  echo "Waiting for DONE-* markers (duration=${DURATION_MINUTES}m)..."
  # Allow window + module overhead
  local max_tries=$(( DURATION_MINUTES * 6 + 30 ))
  local tries=0
  while (( tries < max_tries )); do
    local pods ready=0 total=0
    pods=$(oc_cmd -n "${NAMESPACE}" get pods -l app=network-datapath-gather -o name 2>/dev/null || true)
    total=$(printf '%s\n' "$pods" | grep -c pod || true)
    ready=0
    for p in $pods; do
      if oc_cmd -n "${NAMESPACE}" exec "${p#pod/}" -- sh -c 'test -n "$(ls /export/DONE-* 2>/dev/null)"' >/dev/null 2>&1; then
        ready=$((ready+1))
      fi
    done
    echo "  $(date -u +%H:%M:%S) done_markers=${ready}/${total}"
    if [[ "$total" -gt 0 && "$ready" -eq "$total" ]]; then
      echo "All nodes finished gather."
      return 0
    fi
    tries=$((tries+1))
    sleep 10
  done
  echo "WARN: timed out waiting for all DONE markers" >&2
  return 1
}

export_artifacts() {
  mkdir -p "${OUT}"
  local meta="${OUT}/export-meta.json"
  cat >"${meta}" <<EOF
{
  "exported_at_utc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "namespace": "${NAMESPACE}",
  "image": "${IMAGE}",
  "duration_minutes": ${DURATION_MINUTES},
  "export_full": $([[ "${EXPORT_FULL}" == "1" ]] && echo true || echo false),
  "kubeconfig": "${KUBECONFIG}"
}
EOF
  if [[ "${EXPORT_FULL}" != "1" ]]; then
    echo "Exporting compact artifacts (excluding *.pcap, retis-events.json, retis-collect.log). Use --export-full for everything."
  fi
  local pods
  pods=$(oc_cmd -n "${NAMESPACE}" get pods -l app=network-datapath-gather -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.nodeName}{"\n"}{end}')
  while IFS=$'\t' read -r pod node; do
    [[ -z "$pod" ]] && continue
    local dest="${OUT}/nodes/${node}"
    mkdir -p "${dest}"
    echo "Exporting ${pod} (${node}) -> ${dest}"
    # Compact mode: stream a filtered tar (never fall back to full oc cp — that pulls multi-GB retis dumps).
    local remote_tar
    if [[ "${EXPORT_FULL}" == "1" ]]; then
      remote_tar='tar -C /export -cf - .'
    else
      remote_tar='tar -C /export --exclude=*.pcap --exclude=retis-events.json --exclude=retis-collect.log -cf - .'
    fi
    if ! oc_cmd -n "${NAMESPACE}" exec "$pod" -- sh -c "${remote_tar}" | tar -C "${dest}" -xf -; then
      echo "WARN: filtered tar failed for ${pod}; attempting selective file list" >&2
      oc_cmd -n "${NAMESPACE}" exec "$pod" -- sh -c '
        cd /export && find . -type f \
          ! -name "*.pcap" ! -name "retis-events.json" ! -name "retis-collect.log" -print \
          | tar -cf - -T -
      ' | tar -C "${dest}" -xf - || echo "WARN: selective export also failed for ${pod}" >&2
    fi
  done <<< "$pods"

  python3 - "${OUT}" <<'PY'
import json,sys,pathlib
out=pathlib.Path(sys.argv[1])
manifests=list(out.glob("**/correlation-manifest.json"))
rollup={"schema":"network-datapath-toolkit.cluster-rollup.v1","nodes":[]}
for m in sorted(set(manifests)):
    try:
        rollup["nodes"].append(json.loads(m.read_text()))
    except Exception as e:
        rollup["nodes"].append({"path":str(m),"error":str(e)})
(out/"cluster-correlation-rollup.json").write_text(json.dumps(rollup, indent=2))
print(f"Wrote {out/'cluster-correlation-rollup.json'} with {len(rollup['nodes'])} node manifests")
PY
  echo "Artifacts at ${OUT}"
  find "${OUT}" -maxdepth 5 -type f | head -80
}

undeploy() {
  oc_cmd delete ds network-datapath-gather -n "${NAMESPACE}" --ignore-not-found
  oc_cmd delete ns "${NAMESPACE}" --ignore-not-found --wait=false
}

case "${ACTION}" in
  deploy) deploy ;;
  wait) wait_done ;;
  export) export_artifacts ;;
  undeploy) undeploy ;;
  all)
    deploy
    wait_done || true
    export_artifacts
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
