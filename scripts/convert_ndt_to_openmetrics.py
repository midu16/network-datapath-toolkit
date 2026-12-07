#!/usr/bin/env python3
"""Convert a network-datapath-toolkit export tree into OpenMetrics text.

Output naming is derived from the export directory basename unless --out is set.

Examples:
  ./scripts/convert_ndt_to_openmetrics.py --in ../demo-run/toolkit-export-2m
  # -> ./out/openmetrics/toolkit-export-2m.om

  ./scripts/convert_ndt_to_openmetrics.py -i /path/to/toolkit-export-10m -o /tmp/x.om
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Iterator


HELP = """\
Convert toolkit export JSON into OpenMetrics for promtool backfill / scrape replay.

The export path is required. Output file/dir names are taken from that path's
basename (e.g. toolkit-export-2m -> toolkit-export-2m.om) unless overridden.
"""


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(
        description=HELP,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument(
        "-i",
        "--in",
        dest="export_dir",
        required=True,
        metavar="EXPORT_DIR",
        help="Path to a toolkit export root (e.g. ../demo-run/toolkit-export-2m)",
    )
    p.add_argument(
        "-o",
        "--out",
        dest="out_file",
        default=None,
        metavar="FILE",
        help="OpenMetrics output file (default: out/openmetrics/<export-basename>.om)",
    )
    p.add_argument(
        "--out-dir",
        dest="out_dir",
        default=None,
        metavar="DIR",
        help="Directory for default-named output (default: <repo>/out/openmetrics)",
    )
    p.add_argument(
        "--export-name",
        dest="export_name",
        default=None,
        help="Override dynamic name derived from EXPORT_DIR basename",
    )
    p.add_argument(
        "--also-approx",
        action="store_true",
        help="Also emit nic-rates-approx.json samples (label rate_window=approx10s)",
    )
    p.add_argument(
        "--timestamps",
        choices=("s", "ms"),
        default="s",
        help=(
            "Timestamp unit in the OpenMetrics file. Default 's' (unix seconds) "
            "matches promtool tsdb create-blocks-from on current toolchains; "
            "use 'ms' for strict OpenMetrics exposition."
        ),
    )
    p.add_argument(
        "--dry-run",
        action="store_true",
        help="Print summary only; do not write the .om file",
    )
    return p.parse_args()


def utc_to_ms(value: str | None) -> int | None:
    if not value:
        return None
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.timestamp() * 1000)


def stamp_for_om(ts_ms: int | None, unit: str) -> int | None:
    """Convert internal ms → OpenMetrics timestamp unit."""
    if ts_ms is None:
        return None
    if unit == "ms":
        return int(ts_ms)
    return int(ts_ms // 1000)


def esc_label(value: str) -> str:
    return (
        str(value)
        .replace("\\", "\\\\")
        .replace("\n", "\\n")
        .replace('"', '\\"')
    )


def labels_str(labels: dict[str, Any]) -> str:
    parts = []
    for k in sorted(labels):
        v = labels[k]
        if v is None:
            continue
        parts.append(f'{k}="{esc_label(v)}"')
    return ",".join(parts)


def classify_bucket(device: str) -> str:
    name = device.lower()
    if name.startswith(("enp", "ens", "eno", "eth")):
        return "physical_nic"
    if name.startswith(("genev", "vxlan")) or name in {
        "ovn-k8s-mp0",
        "br-int",
        "br-ex",
        "ovs-system",
    }:
        return "ovn_overlay_or_bridge"
    if re.search(r"(^|[-_])vf($|[-_\d])|representor|sriov", name):
        return "kernel_vf"
    if re.fullmatch(r"[0-9a-f]{15}", name):
        return "pod_veth"
    return "other"


def load_json(path: Path) -> Any | None:
    if not path.is_file() or path.stat().st_size == 0:
        return None
    try:
        return json.loads(path.read_text(encoding="utf-8", errors="replace"))
    except json.JSONDecodeError:
        return None


def find_node_roots(export_dir: Path) -> list[tuple[str, Path, Path]]:
    """Return (node_name, data_dir, meta_dir) for each exported node.

    Supports both nested export layout:
      nodes/<fqdn>/nodes/<fqdn>/...
      nodes/<fqdn>/meta/run-header.json
    and flat:
      nodes/<fqdn>/{nic,ovs,meta,...}
    """
    nodes_root = export_dir / "nodes"
    if not nodes_root.is_dir():
        # allow passing a single node directory
        if (export_dir / "nic").is_dir() or (export_dir / "nodes").is_dir():
            name = export_dir.name
            nested = export_dir / "nodes" / name
            data = nested if nested.is_dir() else export_dir
            meta = export_dir / "meta" if (export_dir / "meta").is_dir() else data / "meta"
            return [(name, data, meta)]
        return []

    found: list[tuple[str, Path, Path]] = []
    for node_dir in sorted(p for p in nodes_root.iterdir() if p.is_dir()):
        name = node_dir.name
        nested = node_dir / "nodes" / name
        data = nested if nested.is_dir() else node_dir
        meta = node_dir / "meta" if (node_dir / "meta").is_dir() else data / "meta"
        found.append((name, data, meta))
    return found


def emit(
    samples: list[tuple[str, dict[str, Any], float, int]],
    name: str,
    labels: dict[str, Any],
    value: Any,
    ts_ms: int | None,
    ts_unit: str = "s",
) -> None:
    if value is None or ts_ms is None:
        return
    try:
        num = float(value)
    except (TypeError, ValueError):
        return
    if num != num:  # NaN
        return
    ts = stamp_for_om(ts_ms, ts_unit)
    if ts is None:
        return
    samples.append((name, labels, num, ts))


def bool_num(value: Any) -> float:
    if isinstance(value, bool):
        return 1.0 if value else 0.0
    if value in (1, "1", "true", "True"):
        return 1.0
    return 0.0


def convert_node(
    node: str,
    data: Path,
    meta: Path,
    export_name: str,
    also_approx: bool,
    ts_unit: str = "s",
) -> list[tuple[str, dict[str, Any], float, int]]:
    samples: list[tuple[str, dict[str, Any], float, int]] = []
    base = {
        "job": "network-datapath-toolkit",
        "export": export_name,
        "node": node,
        "instance": node,
    }

    def put(name: str, labels: dict[str, Any], value: Any, ts_ms: int | None) -> None:
        emit(samples, name, labels, value, ts_ms, ts_unit)

    header = load_json(meta / "run-header.json") or {}
    gather_end = utc_to_ms(
        header.get("gather_window_end_utc_planned")
        or header.get("gather_end_utc")
    )
    gather_start = utc_to_ms(header.get("gather_start_utc"))
    duration_min = header.get("gather_duration_minutes")
    if duration_min is None:
        dur_file = data / "meta" / "gather-duration-minutes.txt"
        if dur_file.is_file():
            try:
                duration_min = float(dur_file.read_text().strip())
            except ValueError:
                duration_min = None

    if gather_end is not None:
        put(
            "ndt_gather_info",
            {**base, "run_id": str(header.get("run_id") or "")},
            1,
            gather_end,
        )
        if duration_min is not None:
            put("ndt_gather_duration_minutes", base, duration_min, gather_end)
        if gather_start is not None:
            put("ndt_gather_start_timestamp_seconds", base, gather_start / 1000.0, gather_end)
            put("ndt_gather_end_timestamp_seconds", base, gather_end / 1000.0, gather_end)

    # --- NIC window / approx rates ---
    rate_files: list[tuple[Path, str]] = [(data / "nic" / "nic-rates-window.json", "window")]
    if also_approx:
        rate_files.append((data / "nic" / "nic-rates-approx.json", "approx10s"))

    for path, window_kind in rate_files:
        payload = load_json(path)
        if not isinstance(payload, dict):
            continue
        devices = payload.get("devices") or {}
        if not isinstance(devices, dict):
            continue
        for device, stats in devices.items():
            if not isinstance(stats, dict):
                continue
            ts = utc_to_ms(stats.get("end_utc")) or gather_end
            if ts is None:
                continue
            labels = {
                **base,
                "device": device,
                "bucket": classify_bucket(device),
                "rate_window": window_kind,
            }
            for metric, key in [
                ("ndt_nic_rx_bps", "rx_bps"),
                ("ndt_nic_tx_bps", "tx_bps"),
                ("ndt_nic_rx_bytes_per_second", "rx_bytes_per_s"),
                ("ndt_nic_tx_bytes_per_second", "tx_bytes_per_s"),
                ("ndt_nic_rx_packets_per_second", "rx_packets_per_s"),
                ("ndt_nic_tx_packets_per_second", "tx_packets_per_s"),
                ("ndt_nic_rx_avg_packet_bytes", "rx_avg_packet_bytes"),
                ("ndt_nic_tx_avg_packet_bytes", "tx_avg_packet_bytes"),
                ("ndt_nic_window_dt_seconds", "dt_sec"),
            ]:
                put(metric, labels, stats.get(key), ts)
            # dual sample at start for range visuals (same gauge value)
            start_ts = utc_to_ms(stats.get("start_utc"))
            if start_ts and start_ts != ts:
                for metric, key in [
                    ("ndt_nic_rx_bps", "rx_bps"),
                    ("ndt_nic_tx_bps", "tx_bps"),
                    ("ndt_nic_rx_avg_packet_bytes", "rx_avg_packet_bytes"),
                    ("ndt_nic_tx_avg_packet_bytes", "tx_avg_packet_bytes"),
                ]:
                    put(metric, labels, stats.get(key), start_ts)

    # --- OVS interface stats (counters + derived avg size) ---
    ovs = load_json(data / "ovs" / "ovs-interface-statistics.json")
    if isinstance(ovs, dict):
        ts = gather_end
        for iface in ovs.get("interfaces") or []:
            if not isinstance(iface, dict):
                continue
            name = iface.get("name") or ""
            if not name or ts is None:
                continue
            labels = {
                **base,
                "interface": name,
                "device": name,
                "ovs_type": iface.get("type") or "",
                "bucket": classify_bucket(name),
            }
            stats = iface.get("statistics") or {}
            derived = iface.get("derived") or {}
            for key, metric in [
                ("rx_bytes", "ndt_ovs_rx_bytes"),
                ("tx_bytes", "ndt_ovs_tx_bytes"),
                ("rx_packets", "ndt_ovs_rx_packets"),
                ("tx_packets", "ndt_ovs_tx_packets"),
                ("rx_dropped", "ndt_ovs_rx_dropped"),
                ("tx_dropped", "ndt_ovs_tx_dropped"),
                ("rx_errors", "ndt_ovs_rx_errors"),
                ("tx_errors", "ndt_ovs_tx_errors"),
            ]:
                put(metric, labels, stats.get(key), ts)
            put("ndt_ovs_rx_avg_packet_bytes", labels, derived.get("rx_avg_packet_bytes"), ts)
            put("ndt_ovs_tx_avg_packet_bytes", labels, derived.get("tx_avg_packet_bytes"), ts)

    # --- L4 ---
    l4 = load_json(data / "l4" / "l4-counters.json")
    if isinstance(l4, dict) and gather_end is not None:
        protocols = l4.get("protocols") or {}
        tcp = protocols.get("Tcp:") or protocols.get("Tcp") or {}
        udp = protocols.get("Udp:") or protocols.get("Udp") or {}
        put("ndt_l4_tcp_in_segs", base, tcp.get("InSegs"), gather_end)
        put("ndt_l4_tcp_out_segs", base, tcp.get("OutSegs"), gather_end)
        put("ndt_l4_udp_in_datagrams", base, udp.get("InDatagrams"), gather_end)
        put("ndt_l4_udp_out_datagrams", base, udp.get("OutDatagrams"), gather_end)
        put("ndt_l4_sctp_present", base, bool_num(l4.get("sctp_present")), gather_end)
        sctp = l4.get("sctp") or {}
        if isinstance(sctp, dict):
            for k, v in sctp.items():
                if isinstance(v, (int, float)):
                    put("ndt_l4_sctp_snmp", {**base, "snmp_key": str(k)}, v, gather_end)

    # --- CPU / forwarding cores ---
    cpu = load_json(data / "cpu" / "cpu-isolation-summary.json")
    if isinstance(cpu, dict) and gather_end is not None:
        put(
            "ndt_forwarding_core_limit_configured",
            base,
            bool_num(cpu.get("forwarding_core_limit_configured")),
            gather_end,
        )
        put(
            "ndt_isolcpus_configured",
            base,
            0.0 if cpu.get("isolcpus") in (None, "", []) else 1.0,
            gather_end,
        )

    # --- Inventory gap hints ---
    inv = load_json(data / "inventory" / "inventory-summary.json")
    if isinstance(inv, dict) and gather_end is not None:
        vfs = inv.get("vf_netdevs") or []
        sriov = inv.get("sriov_pfs") or []
        hints = inv.get("gap_hints") or {}
        put("ndt_sriov_vf_count", base, len(vfs) if isinstance(vfs, list) else 0, gather_end)
        put("ndt_sriov_pf_count", base, len(sriov) if isinstance(sriov, list) else 0, gather_end)
        put("ndt_kernel_vf_present", base, bool_num(hints.get("kernel_vf_present")), gather_end)
        put(
            "ndt_dpdk_bind_tool_present",
            base,
            bool_num(hints.get("dpdk_bind_tool_present")),
            gather_end,
        )

    # --- Retis summary ---
    retis = load_json(data / "retis" / "retis-summary.json")
    if isinstance(retis, dict) and gather_end is not None:
        put("ndt_retis_events", base, retis.get("events"), gather_end)
        put("ndt_retis_bytes", base, retis.get("bytes"), gather_end)
        put("ndt_retis_sampled_cap", base, retis.get("sampled_cap"), gather_end)

    return samples


def render_openmetrics(samples: Iterable[tuple[str, dict[str, Any], float, int]]) -> str:
    by_name: dict[str, list[tuple[dict[str, Any], float, int]]] = {}
    for name, labels, value, ts_ms in samples:
        by_name.setdefault(name, []).append((labels, value, ts_ms))

    help_text = {
        "ndt_gather_info": "Toolkit gather run present (1) for this export/node",
        "ndt_gather_duration_minutes": "Configured gather observation window in minutes",
        "ndt_gather_start_timestamp_seconds": "Gather window start (unix seconds)",
        "ndt_gather_end_timestamp_seconds": "Gather window end (unix seconds)",
        "ndt_nic_rx_bps": "Approx NIC receive bits/sec over toolkit rate window",
        "ndt_nic_tx_bps": "Approx NIC transmit bits/sec over toolkit rate window",
        "ndt_nic_rx_bytes_per_second": "Approx NIC receive bytes/sec",
        "ndt_nic_tx_bytes_per_second": "Approx NIC transmit bytes/sec",
        "ndt_nic_rx_packets_per_second": "Approx NIC receive packets/sec",
        "ndt_nic_tx_packets_per_second": "Approx NIC transmit packets/sec",
        "ndt_nic_rx_avg_packet_bytes": "Average RX packet size (bytes) over rate window",
        "ndt_nic_tx_avg_packet_bytes": "Average TX packet size (bytes) over rate window",
        "ndt_nic_window_dt_seconds": "Duration used for NIC rate derivation",
        "ndt_ovs_rx_bytes": "OVS interface RX bytes counter snapshot",
        "ndt_ovs_tx_bytes": "OVS interface TX bytes counter snapshot",
        "ndt_ovs_rx_packets": "OVS interface RX packets counter snapshot",
        "ndt_ovs_tx_packets": "OVS interface TX packets counter snapshot",
        "ndt_ovs_rx_dropped": "OVS interface RX drops",
        "ndt_ovs_tx_dropped": "OVS interface TX drops",
        "ndt_ovs_rx_errors": "OVS interface RX errors",
        "ndt_ovs_tx_errors": "OVS interface TX errors",
        "ndt_ovs_rx_avg_packet_bytes": "OVS derived average RX packet bytes",
        "ndt_ovs_tx_avg_packet_bytes": "OVS derived average TX packet bytes",
        "ndt_l4_tcp_in_segs": "Host /proc/net/snmp Tcp InSegs snapshot",
        "ndt_l4_tcp_out_segs": "Host /proc/net/snmp Tcp OutSegs snapshot",
        "ndt_l4_udp_in_datagrams": "Host /proc/net/snmp Udp InDatagrams snapshot",
        "ndt_l4_udp_out_datagrams": "Host /proc/net/snmp Udp OutDatagrams snapshot",
        "ndt_l4_sctp_present": "1 if /proc/net/sctp was present on the node",
        "ndt_l4_sctp_snmp": "SCTP snmp counter when present",
        "ndt_forwarding_core_limit_configured": "1 if forwarding-core isolation appears configured",
        "ndt_isolcpus_configured": "1 if isolcpus was set in cmdline summary",
        "ndt_sriov_vf_count": "Count of VF netdevs discovered in inventory",
        "ndt_sriov_pf_count": "Count of SR-IOV PFs discovered in inventory",
        "ndt_kernel_vf_present": "Inventory gap hint: kernel VF present",
        "ndt_dpdk_bind_tool_present": "Inventory gap hint: dpdk-devbind present",
        "ndt_retis_events": "Retis events captured in sample",
        "ndt_retis_bytes": "Retis bytes captured in sample",
        "ndt_retis_sampled_cap": "Retis summary sample cap",
    }

    lines: list[str] = []
    for name in sorted(by_name):
        lines.append(f"# HELP {name} {help_text.get(name, name)}")
        lines.append(f"# TYPE {name} gauge")
        # stable order
        rows = sorted(
            by_name[name],
            key=lambda r: (r[2], labels_str(r[0]), r[1]),
        )
        for labels, value, ts_ms in rows:
            lab = labels_str(labels)
            if lab:
                lines.append(f"{name}{{{lab}}} {format_value(value)} {ts_ms}")
            else:
                lines.append(f"{name} {format_value(value)} {ts_ms}")
    lines.append("# EOF")
    return "\n".join(lines) + "\n"


def format_value(value: float) -> str:
    if float(value).is_integer() and abs(value) < 1e15:
        return str(int(value))
    return repr(float(value))


def default_out_path(repo_root: Path, export_name: str, out_dir: Path | None) -> Path:
    base = out_dir if out_dir is not None else (repo_root / "out" / "openmetrics")
    return base / f"{export_name}.om"


def main() -> int:
    args = parse_args()
    export_dir = Path(args.export_dir).expanduser().resolve()
    if not export_dir.exists():
        print(f"error: export dir not found: {export_dir}", file=sys.stderr)
        return 2

    export_name = args.export_name or export_dir.name
    # sanitize for filenames / Prom label
    export_name = re.sub(r"[^A-Za-z0-9._-]+", "-", export_name).strip("-") or "toolkit-export"

    repo_root = Path(__file__).resolve().parents[1]
    out_dir = Path(args.out_dir).expanduser().resolve() if args.out_dir else None
    out_file = (
        Path(args.out_file).expanduser().resolve()
        if args.out_file
        else default_out_path(repo_root, export_name, out_dir)
    )

    nodes = find_node_roots(export_dir)
    if not nodes:
        print(f"error: no node data under {export_dir}", file=sys.stderr)
        return 2

    all_samples: list[tuple[str, dict[str, Any], float, int]] = []
    for node, data, meta in nodes:
        all_samples.extend(
            convert_node(node, data, meta, export_name, args.also_approx, args.timestamps)
        )

    text = render_openmetrics(all_samples)
    metric_names = sorted({s[0] for s in all_samples})

    print(f"export_dir={export_dir}")
    print(f"export_name={export_name}")
    print(f"nodes={len(nodes)} samples={len(all_samples)} metrics={len(metric_names)} timestamps={args.timestamps}")
    print(f"out={out_file}")

    if args.dry_run:
        return 0

    out_file.parent.mkdir(parents=True, exist_ok=True)
    out_file.write_text(text, encoding="utf-8")

    # sidecar meta for make / operators
    meta_path = out_file.with_suffix(".meta.json")
    meta_path.write_text(
        json.dumps(
            {
                "export_dir": str(export_dir),
                "export_name": export_name,
                "openmetrics": str(out_file),
                "nodes": [n for n, _, _ in nodes],
                "sample_count": len(all_samples),
                "metrics": metric_names,
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    print(f"meta={meta_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
