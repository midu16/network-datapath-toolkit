# =============================================================================
# Containerfile -- network datapath forensic toolkit
#
# Base: registry.redhat.io/rhel9/support-tools (sosreport / support-tools image)
# Adds: ethtool, jq, perf, trace-cmd (ftrace), bpftool (from base), retis
#
# Purpose: export node-level datapath evidence that stock OpenShift Prometheus
# does not cover (NIC/ethtool, OVS/OVN port stats, CPU isolation / IRQ affinity,
# L4/SCTP proc counters, short perf / ftrace / retis captures) so results can be
# correlated later with Prometheus TSDB playback windows.
#
# Build:
#   podman build -t quay.io/midu/network-datapath-toolkit:latest .
#
# Run on-cluster via privileged DaemonSet (see deploy/) or:
#   oc debug node/<node> --image=quay.io/midu/network-datapath-toolkit:latest
# =============================================================================

ARG RETIS_IMAGE=quay.io/retis/retis
ARG RETIS_TAG=latest
ARG SUPPORT_TOOLS_IMAGE=registry.redhat.io/rhel9/support-tools
ARG SUPPORT_TOOLS_TAG=latest

# --- stage: official Retis binary + profiles ---------------------------------
FROM ${RETIS_IMAGE}:${RETIS_TAG} AS retis

# --- stage: toolkit payload --------------------------------------------------
FROM ${SUPPORT_TOOLS_IMAGE}:${SUPPORT_TOOLS_TAG}

LABEL name="network-datapath-toolkit" \
      summary="Export OpenShift node datapath telemetry gaps (perf/ftrace/retis/sos)" \
      description="Privileged gather image based on RHEL support-tools/sos with perf, trace-cmd, ethtool and Retis for correlating missing network telemetry." \
      maintainer="midu" \
      version="0.1.0"

# UBI AppStream/BaseOS packages available without entitlement.
RUN dnf -y install --setopt=install_weak_deps=False \
        ethtool \
        jq \
        python3 \
        pciutils \
        procps-ng \
        lsof \
        numactl \
        iputils \
        elfutils-libs \
        elfutils-libelf \
        elfutils-debuginfod-client \
    && dnf -y clean all \
    && rm -rf /var/cache/dnf /var/cache/yum

# perf + trace-cmd are not on UBI repos; pull matching el9 RPMs from CentOS Stream.
# Support-tools already ships bpftool.
ARG CS9_BASE=https://mirror.stream.centos.org/9-stream
RUN set -eux; \
    mkdir -p /tmp/rpms; \
    cd /tmp/rpms; \
    curl -fsSL -O "${CS9_BASE}/AppStream/x86_64/os/Packages/perf-5.14.0-769.el9.x86_64.rpm"; \
    curl -fsSL -O "${CS9_BASE}/BaseOS/x86_64/os/Packages/slang-2.3.2-11.el9.x86_64.rpm"; \
    curl -fsSL -O "${CS9_BASE}/BaseOS/x86_64/os/Packages/trace-cmd-3.3.1-3.el9.x86_64.rpm"; \
    curl -fsSL -O "${CS9_BASE}/BaseOS/x86_64/os/Packages/libtracecmd-1.5.2-3.el9.x86_64.rpm"; \
    curl -fsSL -O "${CS9_BASE}/BaseOS/x86_64/os/Packages/libtracefs-1.8.1-2.el9.x86_64.rpm"; \
    curl -fsSL -O "${CS9_BASE}/BaseOS/x86_64/os/Packages/libtraceevent-1.8.4-2.el9.x86_64.rpm"; \
    dnf -y install --setopt=install_weak_deps=False /tmp/rpms/*.rpm; \
    dnf -y clean all; \
    rm -rf /tmp/rpms /var/cache/dnf /var/cache/yum; \
    command -v perf; \
    command -v trace-cmd; \
    command -v bpftool; \
    command -v ethtool; \
    command -v sos

# Retis binary + profiles from the official image (COPR not available on UBI).
COPY --from=retis /usr/bin/retis /usr/bin/retis
COPY --from=retis /usr/share/retis /usr/share/retis

# Gather payload
COPY --chmod=0755 gather /usr/local/bin/gather
COPY --chmod=0755 scripts/ /usr/local/lib/network-datapath-toolkit/scripts/
COPY --chmod=0644 lib/ /usr/local/lib/network-datapath-toolkit/lib/

RUN chmod +x /usr/bin/retis /usr/local/bin/gather \
      /usr/local/lib/network-datapath-toolkit/scripts/*.sh \
      /usr/local/lib/network-datapath-toolkit/lib/*.sh \
 && command -v retis \
 && command -v perf \
 && command -v trace-cmd \
 && (retis --help >/dev/null 2>&1 || true) \
 && (perf version >/dev/null 2>&1 || true) \
 && (trace-cmd list >/dev/null 2>&1 || true)

ENV TOOLKIT_HOME=/usr/local/lib/network-datapath-toolkit \
    OUTPUT_DIR=/export \
    PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

WORKDIR /export
ENTRYPOINT ["/usr/local/bin/gather"]
CMD []
