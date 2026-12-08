IMAGE ?= quay.io/midu/network-datapath-toolkit:latest
# Kubeconfig for the cluster targets (deploy/gather/export/undeploy/doctor).
# Override per run:   make deploy KUBECONFIG=/path/to/kubeconfig
# or via environment: KUBECONFIG=/path/to/kubeconfig make deploy
# Leave it empty to let run-cluster-gather.sh auto-detect the kubeconfig
# ($HOME/.kube/config, <repo>/workdir/auth/kubeconfig, ...).
KUBECONFIG ?=
OUT ?= $(abspath ./out/cluster-export)
NAMESPACE ?= network-datapath-toolkit
# Observation window for gather/export correlation (minutes)
DURATION_MINUTES ?= 10
# Path to a toolkit export tree for OpenMetrics / Prom backfill (required for those targets)
EXPORT_DIR ?=
# Optional overrides; when empty, derived from basename of EXPORT_DIR
EXPORT_NAME ?=
OUT_OM ?=
TSDB_DIR ?=
PROM_PORT ?= 9092
PROM_IMAGE ?= registry.redhat.io/openshift4/ose-prometheus:latest

.PHONY: build push deploy gather export undeploy doctor all help convert-om backfill-prom

help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*?##' $(MAKEFILE_LIST) | awk 'BEGIN {FS=":.*?## "}; {printf "  %-14s %s\n", $$1, $$2}'

build: ## Build the OCI toolkit image
	podman build -t $(IMAGE) -f Containerfile .

push: ## Push image to registry
	podman push $(IMAGE)

deploy: ## Deploy privileged gather DaemonSet (DURATION_MINUTES=$(DURATION_MINUTES))
	KUBECONFIG="$(KUBECONFIG)" DURATION_MINUTES="$(DURATION_MINUTES)" ./scripts/run-cluster-gather.sh deploy

gather: ## Wait for gather completion on all nodes
	KUBECONFIG="$(KUBECONFIG)" DURATION_MINUTES="$(DURATION_MINUTES)" ./scripts/run-cluster-gather.sh wait

export: ## Export artifacts (compact by default; EXPORT_FULL=1 for pcap/events)
	KUBECONFIG="$(KUBECONFIG)" OUT="$(OUT)" DURATION_MINUTES="$(DURATION_MINUTES)" ./scripts/run-cluster-gather.sh export

undeploy: ## Remove toolkit namespace
	KUBECONFIG="$(KUBECONFIG)" ./scripts/run-cluster-gather.sh undeploy

doctor: ## Resolve kubeconfig + verify cluster connectivity
	KUBECONFIG="$(KUBECONFIG)" ./scripts/run-cluster-gather.sh doctor

convert-om: ## Convert EXPORT_DIR -> out/openmetrics/<basename>.om
	@if [ -z "$(EXPORT_DIR)" ]; then echo 'Set EXPORT_DIR=../demo-run/toolkit-export-2m'; exit 2; fi
	python3 ./scripts/convert_ndt_to_openmetrics.py --in "$(EXPORT_DIR)" \
		$(if $(EXPORT_NAME),--export-name "$(EXPORT_NAME)") \
		$(if $(OUT_OM),--out "$(OUT_OM)")

backfill-prom: ## Convert EXPORT_DIR + promtool TSDB + optional Prom on PROM_PORT
	@if [ -z "$(EXPORT_DIR)" ]; then echo 'Set EXPORT_DIR=../demo-run/toolkit-export-2m'; exit 2; fi
	EXPORT_DIR="$(EXPORT_DIR)" EXPORT_NAME="$(EXPORT_NAME)" OUT_OM="$(OUT_OM)" \
	TSDB_DIR="$(TSDB_DIR)" PROM_PORT="$(PROM_PORT)" PROM_IMAGE="$(PROM_IMAGE)" \
	./scripts/backfill-prom.sh --in "$(EXPORT_DIR)" \
		$(if $(EXPORT_NAME),--export-name "$(EXPORT_NAME)") \
		$(if $(OUT_OM),--out-om "$(OUT_OM)") \
		$(if $(TSDB_DIR),--tsdb-dir "$(TSDB_DIR)") \
		--port "$(PROM_PORT)"

all: build deploy gather export ## Build, run on cluster for DURATION_MINUTES, export
