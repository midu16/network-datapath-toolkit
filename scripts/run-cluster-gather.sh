#!/usr/bin/env bash
# Orchestrate build-context ConfigMap, DaemonSet deploy, wait, and export.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAMESPACE="${NAMESPACE:-network-datapath-toolkit}"
IMAGE="${IMAGE:-quay.io/midu/network-datapath-toolkit:latest}"
OUT="${OUT:-${ROOT}/out/cluster-export}"
# Observation window passed into the gather pods (minutes, default 10)
DURATION_MINUTES="${DURATION_MINUTES:-${GATHER_DURATION_MINUTES:-10}}"
# Export filters: skip huge retis blobs by default (override with EXPORT_FULL=1)
EXPORT_FULL="${EXPORT_FULL:-0}"
# Optional traffic-window / Prometheus snapshot context (see write_context_cm)
DEMO_RUN_DIR="${DEMO_RUN_DIR:-${HOME:-}/demo-run}"
# Client binary: oc on OpenShift, kubectl on vanilla Kubernetes (override with OC_BIN=)
OC_BIN="${OC_BIN:-}"

die() { echo "ERROR: $*" >&2; exit 1; }

# Best-effort canonical path so printed/used values contain no ".." segments.
canon_path() { readlink -f "$1" 2>/dev/null || printf '%s' "$1"; }

# --- kubeconfig ------------------------------------------------------------
# Precedence:
#   1. explicit KUBECONFIG (env var or `make KUBECONFIG=/path ...`) -> honoured
#      or fatal; never silently ignored.
#   2. auto-detect, first readable file wins:
#        $HOME/.kube/config
#        <repo>/workdir/auth/kubeconfig      (toolkit checked out in a cluster repo)
#        <repo>/../workdir/auth/kubeconfig   (toolkit nested one level deeper)
#        $HOME/kubeconfig
# A colon-separated value is passed through untouched (kubectl multi-file list).
resolve_kubeconfig() {
  local explicit="${KUBECONFIG:-}" c
  if [[ -n "${explicit}" ]]; then
    if [[ "${explicit}" == *:* ]]; then
      KUBECONFIG="${explicit}"
      return 0
    fi
    [[ -r "${explicit}" ]] || die "KUBECONFIG=${explicit} is not a readable file"
    KUBECONFIG="$(canon_path "${explicit}")"
    return 0
  fi
  local candidates=(
    "${HOME:-}/.kube/config"
    "${ROOT}/workdir/auth/kubeconfig"
    "${ROOT}/../workdir/auth/kubeconfig"
    "${HOME:-}/kubeconfig"
  )
  for c in "${candidates[@]}"; do
    [[ -n "${c}" && -r "${c}" ]] || continue
    KUBECONFIG="$(canon_path "${c}")"
    return 0
  done
  die "no kubeconfig found (tried: ${candidates[*]}); set KUBECONFIG=/path/to/kubeconfig"
}

resolve_oc_bin() {
  if [[ -n "${OC_BIN}" ]]; then
    command -v "${OC_BIN}" >/dev/null 2>&1 || die "OC_BIN=${OC_BIN} not found in PATH"
    return 0
  fi
  if command -v oc >/dev/null 2>&1; then
    OC_BIN=oc
  elif command -v kubectl >/dev/null 2>&1; then
    OC_BIN=kubectl
  else
    die "neither 'oc' nor 'kubectl' found in PATH"
  fi
}

resolve_kubeconfig
resolve_oc_bin
export KUBECONFIG

usage() {
  cat <<EOF
Usage: $0 [deploy|wait|export|undeploy|doctor|all] [options]

Options:
  -d, --duration-minutes N   Gather observation window in minutes (default: 10)
  --export-full              Include retis-events.json / *.pcap in export
  -h, --help                 Show help

Env:
  DURATION_MINUTES / GATHER_DURATION_MINUTES   Same as -d
  EXPORT_FULL=1                                Same as --export-full
  KUBECONFIG      Explicit kubeconfig (or kubeconfig list). When unset it is
                  auto-detected: \$HOME/.kube/config, <repo>/workdir/auth/kubeconfig,
                  <repo>/../workdir/auth/kubeconfig, \$HOME/kubeconfig
  OC_BIN          Client binary to use (default: oc, falling back to kubectl)
  IMAGE, OUT, NAMESPACE, IMAGE_PULL_POLICY, DEMO_RUN_DIR
EOF
}

ACTION="all"
CLI_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    deploy|wait|export|undeploy|doctor|all)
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

# KUBECONFIG is exported above. It is passed through the environment (not via
# --kubeconfig) because the flag rejects colon-separated lists while the env var
# is merged by oc/kubectl, so one code path serves both single files and lists.
oc_cmd() { "${OC_BIN}" "$@"; }

# Fail fast (before touching the cluster) when the kubeconfig cannot be used.
cluster_check() {
  local server=""
  server=$(oc_cmd config view -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
  if ! oc_cmd get ns kube-system -o name --request-timeout=15s >/dev/null 2>&1; then
    die "cannot reach cluster (server=${server:-unknown}) with ${OC_BIN}; check KUBECONFIG=${KUBECONFIG}"
  fi
  echo "cluster: server=${server:-unknown} client=${OC_BIN} kubeconfig=${KUBECONFIG}"
}

ensure_ns() {
  oc_cmd apply -f "${ROOT}/deploy/namespace.yaml"
  # SCC grant is OpenShift-only; vanilla Kubernetes relies on the PodSecurity
  # labels already present in deploy/namespace.yaml.
  if [[ "$(basename "${OC_BIN}")" == "oc" ]]; then
    oc_cmd adm policy add-scc-to-user privileged -z network-datapath-toolkit -n "${NAMESPACE}" >/dev/null 2>&1 || true
  fi
}

write_context_cm() {
  local traffic_start="" traffic_end="" prom=""
  if [[ -f "${DEMO_RUN_DIR}/traffic-start-utc.txt" ]]; then
    traffic_start=$(cat "${DEMO_RUN_DIR}/traffic-start-utc.txt")
  fi
  if [[ -f "${DEMO_RUN_DIR}/traffic-end-utc.txt" ]]; then
    traffic_end=$(cat "${DEMO_RUN_DIR}/traffic-end-utc.txt")
  fi
  if [[ -d "${DEMO_RUN_DIR}" ]]; then
    prom=$(find "${DEMO_RUN_DIR}" -type d -path '*/prometheus-snapshot/*' -name '20*' 2>/dev/null | sort | tail -1 || true)
  fi
  oc_cmd -n "${NAMESPACE}" create configmap gather-context \
    --from-literal=traffic_start_utc="${traffic_start}" \
    --from-literal=traffic_end_utc="${traffic_end}" \
    --from-literal=prom_snapshot_dir="${prom}" \
    --from-literal=duration_minutes="${DURATION_MINUTES}" \
    --dry-run=client -o yaml | oc_cmd apply -f -
}

deploy() {
  cluster_check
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
  cluster_check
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
  cluster_check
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
  cluster_check
  oc_cmd delete ds network-datapath-gather -n "${NAMESPACE}" --ignore-not-found
  oc_cmd delete ns "${NAMESPACE}" --ignore-not-found --wait=false
}

# Print the resolved target and prove the cluster is reachable. Used by `make doctor`.
doctor() {
  local nodes=""
  echo "kubeconfig : ${KUBECONFIG}"
  echo "client     : ${OC_BIN} ($(command -v "${OC_BIN}" || echo 'not in PATH'))"
  echo "namespace  : ${NAMESPACE}"
  echo "image      : ${IMAGE}"
  echo "duration   : ${DURATION_MINUTES}m"
  echo "demo-run   : ${DEMO_RUN_DIR}"
  echo "out        : ${OUT}"
  cluster_check
  nodes=$(oc_cmd get nodes -o name --request-timeout=15s 2>/dev/null | wc -l | tr -d ' ')
  echo "nodes      : ${nodes}"
}

case "${ACTION}" in
  deploy) deploy ;;
  wait) wait_done ;;
  export) export_artifacts ;;
  undeploy) undeploy ;;
  doctor) doctor ;;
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
