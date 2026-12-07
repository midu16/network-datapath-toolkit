#!/usr/bin/env bash
# Duration window helpers for network-datapath-toolkit.
# Primary knob: GATHER_DURATION_MINUTES (default 10), also via --duration-minutes.

duration_usage() {
  cat <<'EOF'
Usage: gather [options]

  -d, --duration-minutes N   Observation/export window in minutes (default: 10)
      --duration-min N       Alias for --duration-minutes
  -h, --help                 Show this help

Environment (overrides derived budgets when set explicitly before launch):
  GATHER_DURATION_MINUTES    Same as --duration-minutes (default 10)
  PERF_DURATION_SEC          Perf sample length (default: derived from window)
  FTRACE_DURATION_SEC        Ftrace sample length (default: derived)
  RETIS_DURATION_SEC         Retis collect length (default: derived, capped)
  NIC_RATE_GAP_SEC           Gap between NIC counter snapshots (default: derived)
  RETIS_EXPORT_PCAP          Set to 1 to emit retis-sample.pcap (default: 0)
  KEEP_ALIVE                 Sleep after gather for oc export (DaemonSet)
EOF
}

# Parse argv into globals; leaves remaining args in DURATION_PARSE_REMAINING.
parse_duration_args() {
  DURATION_PARSE_REMAINING=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d|--duration-minutes|--duration-min)
        [[ $# -ge 2 ]] || { echo "missing value for $1" >&2; return 2; }
        GATHER_DURATION_MINUTES="$2"
        shift 2
        ;;
      --duration-minutes=*|--duration-min=*)
        GATHER_DURATION_MINUTES="${1#*=}"
        shift
        ;;
      -h|--help)
        duration_usage
        exit 0
        ;;
      --)
        shift
        DURATION_PARSE_REMAINING+=("$@")
        break
        ;;
      -*)
        echo "unknown flag: $1" >&2
        duration_usage >&2
        return 2
        ;;
      *)
        DURATION_PARSE_REMAINING+=("$1")
        shift
        ;;
    esac
  done
}

# Validate minutes and derive per-module budgets unless already set by the user.
apply_duration_budget() {
  local minutes="${GATHER_DURATION_MINUTES:-10}"
  if ! [[ "$minutes" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    echo "GATHER_DURATION_MINUTES must be a positive number, got: ${minutes}" >&2
    return 2
  fi
  # shellcheck disable=SC2086
  if awk "BEGIN {exit !(${minutes} > 0)}"; then
    :
  else
    echo "GATHER_DURATION_MINUTES must be > 0, got: ${minutes}" >&2
    return 2
  fi

  export GATHER_DURATION_MINUTES="$minutes"
  # integer seconds for sleep/timeout (ceil)
  local sec
  sec=$(awk -v m="$minutes" 'BEGIN { printf "%d", (m*60 == int(m*60)) ? m*60 : int(m*60)+1 }')
  export GATHER_DURATION_SEC="$sec"

  # Derived budgets: keep captures a fraction of the window; allow env overrides.
  if [[ -z "${PERF_DURATION_SEC:-}" ]]; then
    PERF_DURATION_SEC=$(awk -v s="$sec" 'BEGIN { v=int(s/20); if (v<10) v=10; if (v>30) v=30; print v }')
  fi
  if [[ -z "${FTRACE_DURATION_SEC:-}" ]]; then
    FTRACE_DURATION_SEC=$(awk -v s="$sec" 'BEGIN { v=int(s/30); if (v<5) v=5; if (v>20) v=20; print v }')
  fi
  if [[ -z "${RETIS_DURATION_SEC:-}" ]]; then
    # Cap retis hard — unfiltered collect grows to hundreds of MB in seconds.
    RETIS_DURATION_SEC=$(awk -v s="$sec" 'BEGIN { v=int(s/10); if (v<5) v=5; if (v>60) v=60; print v }')
  fi
  if [[ -z "${NIC_RATE_GAP_SEC:-}" ]]; then
    # Prefer end-of-window delta; interim gap used only for early approx.
    NIC_RATE_GAP_SEC=$(awk -v s="$sec" 'BEGIN { v=int(s/12); if (v<5) v=5; if (v>60) v=60; print v }')
  fi

  export PERF_DURATION_SEC FTRACE_DURATION_SEC RETIS_DURATION_SEC NIC_RATE_GAP_SEC
  export RETIS_EXPORT_PCAP="${RETIS_EXPORT_PCAP:-0}"
}

# Sleep until GATHER_WINDOW_END_EPOCH if still in the future.
wait_remaining_window() {
  local end_epoch="${GATHER_WINDOW_END_EPOCH:-}"
  [[ -n "$end_epoch" ]] || return 0
  local now
  now=$(date -u +%s)
  local rem=$(( end_epoch - now ))
  if (( rem > 0 )); then
    log "duration: waiting ${rem}s to complete ${GATHER_DURATION_MINUTES}m observation window"
    sleep "$rem"
  else
    log "duration: observation window already elapsed (${rem}s)"
  fi
}
