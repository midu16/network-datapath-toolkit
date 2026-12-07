#!/usr/bin/env bash
# Addresses R5: TCP/UDP/SCTP mix from kernel counters (incl. SCTP missing from Prometheus).
set -uo pipefail
source "${TOOLKIT_HOME}/lib/common.sh"
ensure_layout
ND="$(node_dir)/l4"
log "l4: collecting protocol counters -> ${ND}"

PROC="${HOST_ROOT}/proc"
[[ -d "$PROC/net" ]] || PROC="/proc"

capture "${ND}/netstat.txt" bash -lc "cat ${PROC}/net/netstat"
capture "${ND}/snmp.txt" bash -lc "cat ${PROC}/net/snmp"
capture "${ND}/snmp6.txt" bash -lc "cat ${PROC}/net/snmp6 2>/dev/null || true"
capture "${ND}/sockstat.txt" bash -lc "cat ${PROC}/net/sockstat; echo; cat ${PROC}/net/sockstat6 2>/dev/null || true"
capture "${ND}/sctp.txt" bash -lc '
  for f in '"${PROC}"'/net/sctp/snmp '"${PROC}"'/net/sctp/eps '"${PROC}"'/net/sctp/assocs; do
    echo "=== $f ==="
    cat "$f" 2>/dev/null || echo "absent"
  done
'
capture "${ND}/udp-tcp-summary.txt" bash -lc '
  ss -s 2>/dev/null || chroot '"${HOST_ROOT}"' ss -s 2>/dev/null || true
  echo
  echo "TCP established: $(ss -Htan state established 2>/dev/null | wc -l)"
  echo "UDP sockets: $(ss -Huan 2>/dev/null | wc -l)"
  echo "SCTP sockets: $(ss -Hans sctp 2>/dev/null | wc -l || echo 0)"
'

# Parse IpExt/Tcp/Udp from /proc/net/snmp into JSON
python3 - "$PROC" <<'PY' >"${ND}/l4-counters.json"
import json,sys
from pathlib import Path
proc=Path(sys.argv[1])
out={"protocols":{}}

def parse_snmp(path):
    if not path.exists():
        return {}
    lines=path.read_text(errors="ignore").splitlines()
    data={}
    i=0
    while i < len(lines)-1:
        keys=lines[i].split()
        vals=lines[i+1].split()
        if len(keys)>1 and keys[0]==vals[0]:
            proto=keys[0]
            data[proto]={k:int(v) for k,v in zip(keys[1:], vals[1:]) if v.lstrip("-").isdigit()}
            i+=2
        else:
            i+=1
    return data

out["protocols"].update(parse_snmp(proc/"net/snmp"))
# sctp snmp is key value lines sometimes
sctp=proc/"net/sctp/snmp"
sctp_map={}
if sctp.exists():
    for line in sctp.read_text(errors="ignore").splitlines():
        parts=line.split()
        if len(parts)>=2 and parts[1].isdigit():
            sctp_map[parts[0]]=int(parts[1])
out["sctp"]=sctp_map
out["sctp_present"]=bool(sctp_map)
tcp=out["protocols"].get("Tcp",{})
udp=out["protocols"].get("Udp",{})
out["derived"]={
  "tcp_in_segs": tcp.get("InSegs"),
  "tcp_out_segs": tcp.get("OutSegs"),
  "udp_in_datagrams": udp.get("InDatagrams"),
  "udp_out_datagrams": udp.get("OutDatagrams"),
}
print(json.dumps(out, indent=2))
PY

log "l4: done"
