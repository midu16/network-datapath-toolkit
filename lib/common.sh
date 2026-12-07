#!/usr/bin/env bash
# Shared helpers for network-datapath-toolkit gather modules.
set -uo pipefail

TOOLKIT_HOME="${TOOLKIT_HOME:-/usr/local/lib/network-datapath-toolkit}"
OUTPUT_DIR="${OUTPUT_DIR:-/export}"
NODE_NAME="${NODE_NAME:-$(hostname -f 2>/dev/null || hostname || echo unknown-node)}"
HOST_ROOT="${HOST_ROOT:-/host}"
RUN_ID="${RUN_ID:-}"
UTC_NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

log()  { printf '[%s] [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${NODE_NAME}" "$*" | tee -a "${OUTPUT_DIR}/gather.log" >&2; }
warn() { log "WARN: $*"; }
die()  { log "ERROR: $*"; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# Prefer host chroot when a binary is missing in the container but present on RHCOS/RHEL node.
host_cmd() {
  local bin="$1"; shift
  if have "$bin"; then
    "$bin" "$@"
  elif [[ -x "${HOST_ROOT}/usr/sbin/${bin}" ]]; then
    chroot "${HOST_ROOT}" "/usr/sbin/${bin}" "$@"
  elif [[ -x "${HOST_ROOT}/usr/bin/${bin}" ]]; then
    chroot "${HOST_ROOT}" "/usr/bin/${bin}" "$@"
  elif [[ -x "${HOST_ROOT}/bin/${bin}" ]]; then
    chroot "${HOST_ROOT}" "/bin/${bin}" "$@"
  else
    return 127
  fi
}

# Safe run: capture stdout/stderr to file, never abort the whole gather.
capture() {
  local out="$1"; shift
  mkdir -p "$(dirname "$out")"
  {
    echo "# cmd: $*"
    echo "# utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo
    "$@" 2>&1 || echo "# exit=$?"
  } >"$out"
}

node_dir() {
  echo "${OUTPUT_DIR}/nodes/${NODE_NAME}"
}

ensure_layout() {
  mkdir -p \
    "$(node_dir)"/{inventory,nic,ovs,cpu,l4,perf,ftrace,retis,sos,meta} \
    "${OUTPUT_DIR}/meta"
}

write_json() {
  local path="$1"
  shift
  python3 - "$@" <<'PY' >"$path"
import json,sys
print(json.dumps(json.loads(sys.argv[1]), indent=2, sort_keys=True))
PY
}
