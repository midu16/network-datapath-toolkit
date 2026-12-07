# Network Datapath Toolkit

Privileged OpenShift gather image that exports **node-level datapath evidence** for the telemetry gaps that stock Prometheus does not cover, and writes a **correlation manifest** so results can be joined later to Prometheus TSDB playback.

## Gaps addressed

| Gap | Export modules | Tools |
|-----|----------------|-------|
| R3 DPDK bucket | `10-inventory`, `30-ovs` (pmd/dpdk appctl) | ovs-appctl, inventory |
| R3 Kernel VF | `10-inventory` (sysfs VF), `20-nic` (ethtool -S) | ethtool, sysfs |
| R3 OVN throughput | `30-ovs` interface statistics / ofctl port dumps | ovs-vsctl/ofctl/appctl |
| R4 avg packet size | derived in `nic-rates-approx.json`, `ovs-interface-statistics.json` | ethtool/sysfs + OVS stats |
| R5 L4 / SCTP | `50-l4` `/proc/net/snmp`, SCTP snmp, retis summary | procfs, retis |
| R6 forwarding cores | `40-cpu` isolcpus/Tuned/IRQ/RPS; OVS PMD rxq | sysfs, tuned, ovs-appctl |
| Packet journey | `80-retis` | **retis** |
| CPU / softirq path | `60-perf`, `70-ftrace` | **perf**, **trace-cmd**/ftrace |
| Support bundle | `90-sos` | **sos** (support-tools base) |

## Image

- **Containerfile** base: `registry.redhat.io/rhel9/support-tools` (sosreport image)
- Adds: `ethtool`, `jq`, `perf`, `trace-cmd`, `bpftool` (base), **retis** (copied from `quay.io/retis/retis`)

```bash
cd /home/midu/network-datapath-toolkit
podman build -t quay.io/midu/network-datapath-toolkit:latest .
podman push quay.io/midu/network-datapath-toolkit:latest   # if registry reachable
```

## Duration window (default: 10 minutes)

The gather observes a wall-clock interval and stamps correlation metadata for
Prometheus joins over that same window.

```bash
# CLI (in-image / local)
gather --duration-minutes 10
gather -d 15

# Env
GATHER_DURATION_MINUTES=10 gather

# Cluster orchestrator / Make
./scripts/run-cluster-gather.sh deploy -d 10
make deploy DURATION_MINUTES=10
make all DURATION_MINUTES=15
```

Within the window the toolkit:

1. Collects inventory / NIC / OVS / L4 / CPU snapshots
2. Runs bounded **perf** / **ftrace** / **retis** samples (budgets derived from `-d`, overridable via `PERF_DURATION_SEC`, `FTRACE_DURATION_SEC`, `RETIS_DURATION_SEC`)
3. Waits until the window ends
4. Takes end-of-window NIC/L4 snapshots → `nic/nic-rates-window.json`

**Retis PCAP is off by default** (`RETIS_EXPORT_PCAP=0`) because unfiltered
captures grow to hundreds of MB per node. Enable with `RETIS_EXPORT_PCAP=1`.

Compact export (default) skips `*.pcap` and `retis-events.json`:

```bash
./scripts/run-cluster-gather.sh export
./scripts/run-cluster-gather.sh export --export-full   # include heavy retis blobs
```

## Cluster gather + export

```bash
export KUBECONFIG=/home/midu/kubeconfig
make all DURATION_MINUTES=10 IMAGE=quay.io/midu/network-datapath-toolkit:latest OUT=/home/midu/network-datapath-toolkit/out/cluster-export
```

Or step by step:

```bash
make build
make deploy DURATION_MINUTES=10
make gather DURATION_MINUTES=10
make export OUT=./out/cluster-export
```

Artifacts land in `OUT/nodes/<node>/...` plus `OUT/cluster-correlation-rollup.json`.

## Correlation with Prometheus playback

Each node writes `meta/correlation-manifest.json` with:

- `gather_start_utc` / `gather_end_utc`
- `gather_duration_minutes` / `gather_duration_sec`
- optional `traffic_window_utc` (from `/home/midu/demo-run/traffic-*.txt` via ConfigMap)
- optional `prometheus_snapshot_dir`
- `gap_coverage` pointing at concrete files
- PromQL join hints

Query Prometheus at explicit times overlapping the gather window (never rely on `now` for must-gather playback).

## Security note

The DaemonSet is **privileged** (hostPath `/`, tracefs, debugfs, BPF/PERFMON). Use only on lab/break-glass clusters. Tear down with `make undeploy`.
