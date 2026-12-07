#!/usr/bin/env bash
# Convert a toolkit export to OpenMetrics and build a Prometheus TSDB via promtool.
# Naming is derived from the export directory basename unless overridden.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXPORT_DIR="${EXPORT_DIR:-}"
EXPORT_NAME="${EXPORT_NAME:-}"
OUT_OM="${OUT_OM:-}"
TSDB_DIR="${TSDB_DIR:-}"
PROM_PORT="${PROM_PORT:-9092}"
# Stable container name (not tied to export dirname like toolkit-export-2m)
PROM_NAME="${PROM_NAME:-ndt-prom-toolkit-export}"
# Match the local playback stack (fg-prometheus) OpenShift Prometheus OCI
PROM_IMAGE="${PROM_IMAGE:-registry.redhat.io/openshift4/ose-prometheus:latest}"
START_PROM="${START_PROM:-1}"
ALSO_APPROX="${ALSO_APPROX:-0}"

usage() {
  cat <<EOF
Usage: $0 --in EXPORT_DIR [options]

Required:
  -i, --in EXPORT_DIR   Toolkit export path (e.g. ../demo-run/toolkit-export-2m)

Options:
  --export-name NAME    Override dynamic name (default: basename of EXPORT_DIR)
  --out-om FILE         OpenMetrics path (default: out/openmetrics/<name>.om)
  --tsdb-dir DIR        TSDB output (default: out/tsdb/<name>)
  --port N              Host port for optional Prom container (default: 9092)
  --name NAME           Podman container name (default: ndt-prom-toolkit-export)
  --no-start            Only convert + create blocks; do not run Prometheus
  --also-approx         Include nic-rates-approx.json samples
  -h, --help            Show help

Env equivalents: EXPORT_DIR, EXPORT_NAME, OUT_OM, TSDB_DIR, PROM_PORT, PROM_NAME,
                 PROM_IMAGE, START_PROM=0, ALSO_APPROX=1

Examples:
  $0 -i ../demo-run/toolkit-export-2m
  make backfill-prom EXPORT_DIR=../demo-run/toolkit-export-2m
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -i|--in)
      EXPORT_DIR="$2"; shift 2 ;;
    --in=*)
      EXPORT_DIR="${1#*=}"; shift ;;
    --export-name)
      EXPORT_NAME="$2"; shift 2 ;;
    --out-om)
      OUT_OM="$2"; shift 2 ;;
    --tsdb-dir)
      TSDB_DIR="$2"; shift 2 ;;
    --port)
      PROM_PORT="$2"; shift 2 ;;
    --name)
      PROM_NAME="$2"; shift 2 ;;
    --no-start)
      START_PROM=0; shift ;;
    --also-approx)
      ALSO_APPROX=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "unknown arg: $1" >&2
      usage >&2
      exit 2 ;;
  esac
done

if [[ -z "${EXPORT_DIR}" ]]; then
  echo "error: --in EXPORT_DIR is required" >&2
  usage >&2
  exit 2
fi

if [[ ! -d "${EXPORT_DIR}" ]]; then
  echo "error: export dir not found: ${EXPORT_DIR}" >&2
  exit 2
fi

# Dynamic name from path basename
if [[ -z "${EXPORT_NAME}" ]]; then
  EXPORT_NAME="$(basename "$(cd "${EXPORT_DIR}" && pwd)")"
fi
# sanitize
EXPORT_NAME="$(printf '%s' "${EXPORT_NAME}" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/^-+//; s/-+$//')"
[[ -n "${EXPORT_NAME}" ]] || EXPORT_NAME="toolkit-export"

OUT_OM="${OUT_OM:-${ROOT}/out/openmetrics/${EXPORT_NAME}.om}"
TSDB_DIR="${TSDB_DIR:-${ROOT}/out/tsdb/${EXPORT_NAME}}"
PROM_NAME="${PROM_NAME:-ndt-prom-toolkit-export}"

# Stop prior container so TSDB files are not busy / root-owned mid-run
if podman ps -a --format '{{.Names}}' | grep -qx "${PROM_NAME}"; then
  echo "Removing existing container ${PROM_NAME}"
  podman rm -f "${PROM_NAME}" >/dev/null
fi

CONVERT=(python3 "${ROOT}/scripts/convert_ndt_to_openmetrics.py" --in "${EXPORT_DIR}" --export-name "${EXPORT_NAME}" --out "${OUT_OM}")
if [[ "${ALSO_APPROX}" == "1" ]]; then
  CONVERT+=(--also-approx)
fi
"${CONVERT[@]}"

# Clear previous TSDB (container may have left root-owned WAL)
if [[ -d "${TSDB_DIR}" ]]; then
  if ! rm -rf "${TSDB_DIR}" 2>/dev/null; then
    podman run --rm --user 0:0 --security-opt label=disable \
      --entrypoint rm \
      -v "$(dirname "${TSDB_DIR}"):/parent" \
      "${PROM_IMAGE}" \
      -rf "/parent/$(basename "${TSDB_DIR}")"
  fi
fi
mkdir -p "${TSDB_DIR}"
chmod 0777 "${TSDB_DIR}"

find_promtool() {
  if command -v promtool >/dev/null 2>&1; then
    command -v promtool
    return 0
  fi
  local cand
  for cand in \
      "${ROOT}/bin/promtool" \
      "${HOME}/cluster-monitoring-operator/tmp/bin/promtool" \
      /usr/local/bin/promtool \
      /usr/bin/promtool; do
    if [[ -x "${cand}" ]]; then
      printf '%s\n' "${cand}"
      return 0
    fi
  done
  return 1
}

echo "Creating TSDB blocks with promtool -> ${TSDB_DIR}"
if PROMTOOL_BIN="$(find_promtool)"; then
  echo "Using host promtool: ${PROMTOOL_BIN}"
  "${PROMTOOL_BIN}" tsdb create-blocks-from openmetrics "${OUT_OM}" "${TSDB_DIR}"
else
  # Image promtool: disable SELinux relabel issues on $HOME mounts; run as root for writes
  echo "Using promtool from ${PROM_IMAGE}"
  podman run --rm --user 0:0 \
    --security-opt label=disable \
    -v "${OUT_OM}:/om.om:ro" \
    -v "${TSDB_DIR}:/tsdb" \
    --entrypoint promtool \
    "${PROM_IMAGE}" \
    tsdb create-blocks-from openmetrics /om.om /tsdb
fi

# promtool writes block dirs into TSDB_DIR; ensure a minimal prometheus.yml
cat >"${TSDB_DIR}/prometheus.yml" <<EOF
global:
  scrape_interval: 1h
scrape_configs: []
EOF

echo "TSDB ready: ${TSDB_DIR}"
echo "OpenMetrics: ${OUT_OM}"

if [[ "${START_PROM}" != "1" ]]; then
  echo "Skipping Prometheus start (--no-start)."
  echo "Manual: podman run -d --name ${PROM_NAME} -p ${PROM_PORT}:9090 -v ${TSDB_DIR}:/prometheus:Z ${PROM_IMAGE} --config.file=/prometheus/prometheus.yml --storage.tsdb.path=/prometheus --storage.tsdb.retention.time=9999d --web.enable-admin-api"
  exit 0
fi

podman run -d --name "${PROM_NAME}" \
  --security-opt label=disable \
  -p "127.0.0.1:${PROM_PORT}:9090" \
  -v "${TSDB_DIR}:/prometheus" \
  "${PROM_IMAGE}" \
  --config.file=/prometheus/prometheus.yml \
  --storage.tsdb.path=/prometheus \
  --storage.tsdb.retention.time=9999d \
  --web.enable-admin-api >/dev/null

echo "Prometheus: http://127.0.0.1:${PROM_PORT}  (container ${PROM_NAME})"
echo "Try: curl -g 'http://127.0.0.1:${PROM_PORT}/api/v1/query?query=ndt_nic_rx_bps'"
