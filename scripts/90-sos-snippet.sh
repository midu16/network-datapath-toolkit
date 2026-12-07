#!/usr/bin/env bash
# Lightweight sos-style host networking plugins (support-tools base).
set -uo pipefail
source "${TOOLKIT_HOME}/lib/common.sh"
ensure_layout
ND="$(node_dir)/sos"
log "sos: collecting networking plugins -> ${ND}"

if ! have sos && ! have sosreport; then
  warn "sos not found; skipping"
  echo "skipped=sos-missing" >"${ND}/status.txt"
  exit 0
fi

SOS_BIN=$(command -v sos || command -v sosreport)
# Only networking-focused plugins to keep artifacts small/fast.
capture "${ND}/sos-networking.txt" bash -lc "
  ${SOS_BIN} report --batch --tmp-dir '${ND}' --only-plugins networking,networkmanager,openvswitch,process,processor,memory \
    --name netdatapath --build 2>&1 || \
  ${SOS_BIN} report --batch --tmp-dir '${ND}' -o networking,process,processor --name netdatapath 2>&1 || true
  ls -la '${ND}'
"

echo "status=ok" >"${ND}/status.txt"
log "sos: done"
