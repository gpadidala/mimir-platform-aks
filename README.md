# Mimir Platform — AKS

> **The watchman of your metrics.** Grafana Mimir deployed in Microservices mode
> on AKS, autoscaled by KEDA, coordinated by rollout-operator, guarded by
> Istio mTLS, zero-trust by default.

<p align="center">
  <b>Multi-tenant</b> • <b>Zone-aware</b> • <b>Shuffle-sharded</b> •
  <b>Workload-Identity</b> • <b>KEDA-autoscaled</b> • <b>SLO-driven</b>
</p>

<p align="center">
  <a href="#quick-start">Quick Start</a> •
  <a href="#architecture">Architecture</a> •
  <a href="#capacity">Capacity</a> •
  <a href="#autoscaling-keda">Autoscaling</a> •
  <a href="#repo-layout">Repo Layout</a> •
  <a href="RUNBOOK.md">Runbook</a> •
  <a href="TESTING.md">Testing</a>
</p>

---

## What this gives you

A production-ready **Grafana Mimir 2.15.x** stack on **AKS** — with parity
overlays for GKE / EKS — that delivers:

| Capability                             | Default                                              |
|----------------------------------------|------------------------------------------------------|
| ✅ Microservices mode                   | Distributor, ingester, querier, QFE, QS, store-gateway, compactor, ruler, alertmanager, overrides-exporter |
| ✅ Multi-tenant                         | `X-Scope-OrgID` enforced at gateway nginx           |
| ✅ HA replication factor                | RF = 3, zone-aware                                   |
| ✅ Object store                         | **Azure Blob** via AAD Workload Identity (federated) |
| ✅ Block retention                      | **13 months** (9408h), compactor + blob lifecycle    |
| ✅ Autoscaling                          | **KEDA** on distributor / querier / QFE / SG / ruler |
| ✅ Scale-up-only on stateful            | Ingester + store-gateway (rollout-operator coordinated drain) |
| ✅ Service mesh                         | **Istio 1.24** sidecar, STRICT mTLS                  |
| ✅ Secrets                              | External Secrets Operator → Azure Key Vault          |
| ✅ TLS                                  | cert-manager + Let's Encrypt                         |
| ✅ Network isolation                    | Default-deny + ring/egress NetworkPolicies           |
| ✅ Pod security                         | `restricted` PodSecurityStandard, seccomp RuntimeDefault |
| ✅ SLO / error budget                   | Recording rules + multi-burn-rate alerts             |
| ✅ Forecasting                          | 7d linear predictions for series, storage, rejections |
| ✅ Cardinality guards                   | Per-metric + per-tenant limits with 85% early alerts |
| ✅ Native histograms                    | Enabled by default                                   |
| ✅ OTLP ingest                          | `/otlp` path on distributor                          |
| ✅ Query acceleration                   | 4 memcached pools (chunks / index / metadata / results) + sharding |

---

## Quick Start

> **Prereqs**: Azure CLI, kubectl, Helm 3.14+, istioctl 1.24, jq.

### 1 · Bootstrap

```bash
./scripts/bootstrap-aks.sh aks-prod-eastus2
```

Creates: Resource Group, AKS (OIDC + Workload Identity), 3 node pools
(`mimir-write`, `mimir-read`, `memcached`), storage account with 4 containers
and lifecycle policy, Key Vault, UAMI with federated credential, cert-manager,
KEDA, External Secrets, rollout-operator, Istio.

### 2 · Install

Two paths — pick the one that fits your existing setup:

**A · Helm umbrella chart** (greenfield):
```bash
helm dependency update charts/mimir-platform

helm template mimir charts/mimir-platform \
  -f charts/mimir-platform/values.yaml \
  -f clusters/aks-prod-eastus2/values.yaml \
  -f clusters/aks-prod-eastus2/values.override.yaml \
  > /tmp/mimir.yaml

kubectl apply -f /tmp/mimir.yaml
```

**B · Pre-rendered manifests** (already running mimir-distributed, want to drop in KEDA + Istio + rules):
```bash
# add chart-native KEDA on top of your existing values
helm upgrade mimir grafana/mimir-distributed \
  -f your-values.yaml \
  -f manifests/aks-prod-eastus2/keda/chart-native-autoscaling-values.yaml

# apply the standalone ScaledObjects + supporting manifests
kubectl apply -f manifests/aks-prod-eastus2/
```

See [manifests/README.md](manifests/README.md) for cherry-picking individual concerns.

### 3 · Verify

```bash
./scripts/smoke-test.sh aks-prod-eastus2     # write + read round-trip
kubectl -n mimir get scaledobject            # KEDA healthy
```

Walk through [VALIDATION.md](VALIDATION.md) before declaring production-ready
and [TESTING.md](TESTING.md) for the full 20-step end-to-end drill
(static lint, live install, KEDA scale, mTLS enforcement, runtime-override
hot-reload, cardinality API, rolling upgrade).

---

## Architecture

```
                    ┌────────────────────────────────┐
  Alloy DaemonSet → │  Istio Ingress Gateway (mTLS)  │ ← Grafana UI
                    └───────────────┬────────────────┘
                                    │
                    ┌───────────────┼──────────────────────┐
             /api/v1/push       /prometheus/*         /alertmanager
                    ▼               ▼                      ▼
             mimir-gateway    mimir-query-frontend    mimir-alertmanager
             (nginx, tenant       │                         │
              enforcement)   mimir-query-scheduler          │
                    │               │                       │
                    ▼         mimir-querier ─────┐          │
             mimir-distributor     │             │          │
                    │              ▼             ▼          │
                    │        mimir-store-    mimir-ingester │
                    │        gateway (x9)    (x30, RF=3,    │
                    │             │           StatefulSet,  │
                    │             │           zone-aware)   │
                    │             │             │           │
                    ▼             ▼             ▼           ▼
           ┌─────────────────────────────────────────────────────┐
           │  Azure Blob  (mimir-blocks / -ruler / -alertmanager) │
           │  Workload Identity auth, lifecycle Hot→Cool→Archive  │
           └─────────────────────────────────────────────────────┘
                    ▲
                    │ compactor (singleton) dedupes + retention
                    └── mimir-compactor
```

See [ARCHITECTURE.md](ARCHITECTURE.md) for the full contract — sidecar
exceptions, failure domains, identity model, data flow, retention.

---

## Component Matrix

| Component          | Image                                   | Why pinned                                  |
|--------------------|-----------------------------------------|---------------------------------------------|
| Mimir              | `grafana/mimir:2.15.3`                  | Latest 2.15.x stable; bucket-index v2 GA    |
| Alloy              | `grafana/alloy:v1.12.1`                 | Metrics scrape + remote_write               |
| Grafana            | `grafana/grafana:11.6.0`                | HA x3, Postgres backing                     |
| Memcached          | `memcached:1.6.29-alpine`               | 4 pools: chunks / index / metadata / results |
| KEDA               | `kedacore/keda:2.16.1`                  | Prometheus-triggered autoscaling            |
| Istio              | `1.24.2`                                | STRICT mTLS, sidecar mode                   |
| rollout-operator   | `grafana/rollout-operator:v0.22.0`      | Coordinated StatefulSet rollouts            |
| External Secrets   | `v0.10.5`                               | Azure Key Vault via Workload Identity       |
| cert-manager       | `v1.16.2`                               | Istio gateway TLS                           |

---

## Capacity

```
Active series (global)    : 5,000,000
Samples/s ingest          : 500,000
RF                        : 3
Blocks/day                : ~1.4 TiB  (zstd, post-compaction)
Retention                 : 9408h     (13 months)

Floor replicas:
  distributor              : 12  × 2 CPU / 4 GiB
  ingester                 : 30  × 4 CPU / 28 GiB / 60 GiB PV
  querier                  : 12  × 4 CPU / 16 GiB
  query-frontend           :  4  × 2 CPU / 4 GiB
  store-gateway            :  9  × 4 CPU / 16 GiB / 200 GiB PV
  compactor                :  1  × 4 CPU / 16 GiB / 300 GiB PV (singleton)
  ruler                    :  3  × 2 CPU / 4 GiB
  alertmanager             :  3  × 1 CPU / 2 GiB  / 20 GiB PV
```

Recompute for a different load profile:

```bash
scripts/capacity-calc.py --series 10_000_000 --samples-s 1_000_000
```

---

## Autoscaling (KEDA)

Aligned with upstream Grafana guidance — chart-native autoscaling for the
four supported components, hand-rolled `ScaledObject`s for ingester +
store-gateway (which the chart deliberately doesn't autoscale). All
triggers query an **external** kube-prometheus-stack — never Mimir itself —
to avoid the [feedback loop Grafana documents](https://grafana.com/docs/helm-charts/mimir-distributed/latest/configure/configure-autoscaling/).

| Target           | Source                              | Min → Max | Triggers                          | Scale-down                     |
|------------------|--------------------------------------|-----------|-----------------------------------|---------------------------------|
| distributor      | chart `kedaAutoscaling`             | 12 → 60   | container CPU + working_set_bytes | 5m stab, −10%/min               |
| querier          | chart `kedaAutoscaling`             | 12 → 80   | container CPU + working_set_bytes | 10m stab, −10%/2m               |
| query-frontend   | chart `kedaAutoscaling`             | 4 → 16    | container CPU + working_set_bytes | 10m stab, −25%/2m               |
| ruler            | chart `kedaAutoscaling`             | 3 → 12    | container CPU + working_set_bytes | 15m stab, −25%/5m               |
| ingester         | custom `ScaledObject` (this repo)   | 30 → 72   | container CPU + working_set_bytes | **REFUSED** (24h, manual drain) |
| store-gateway    | custom `ScaledObject` (this repo)   | 9 → 30    | container CPU + working_set_bytes | **REFUSED** (24h, manual drain) |
| alertmanager     | none — fixed                        | 3         | n/a                               | n/a                             |
| compactor        | none — singleton per tenant shard   | 1         | n/a                               | n/a                             |

> **Why no auto-downscale on stateful?** Ingester downscales risk losing
> un-shipped head-block samples; store-gateway downscales trigger block
> re-download storms. Both are manual, rollout-operator coordinated drains.
> See [RUNBOOK §B2 / §B3](RUNBOOK.md).

Full design: [ARCHITECTURE-AUTOSCALING.md](ARCHITECTURE-AUTOSCALING.md).

---

## Multi-tenancy & Limits

- **Global defaults** live in [`charts/mimir-platform/values.yaml` → `mimir.structuredConfig.limits`](charts/mimir-platform/values.yaml).
- **Per-tenant overrides** live in [`charts/mimir-platform/templates/runtime-overrides.yaml`](charts/mimir-platform/templates/runtime-overrides.yaml) — hot-reloaded, no restart.
- **Onboard a tenant**: see [docs/tenant-onboarding.md](docs/tenant-onboarding.md).

Key guardrails out of the box:

```yaml
max_global_series_per_user: 2_000_000
max_global_series_per_metric: 200_000
max_label_names_per_series: 30
ingestion_rate: 100_000                # samples/s
compactor_blocks_retention_period: 9408h
```

---

## Observability of the observability

Ships 5 dashboards + 4 PrometheusRule files, auto-discovered by Grafana's
sidecar (`grafana_dashboard=1`).

| Dashboard                                                                           | Tag      | Purpose                              |
|-------------------------------------------------------------------------------------|----------|--------------------------------------|
| [mimir-operational.json](charts/mimir-platform/dashboards/mimir-operational.json)   | ops      | Rates, latencies, ring, queue depth  |
| [mimir-tenant-usage.json](charts/mimir-platform/dashboards/mimir-tenant-usage.json) | tenant   | Per-tenant series, samples, rejects  |
| [mimir-high-cardinality.json](charts/mimir-platform/dashboards/mimir-high-cardinality.json) | cardinality | Top metrics by series, label explosion |
| [mimir-forecasting-7d.json](charts/mimir-platform/dashboards/mimir-forecasting-7d.json) | forecast | 7d `predict_linear`, ±2σ anomaly band |
| [mimir-slo.json](charts/mimir-platform/dashboards/mimir-slo.json)                   | slo      | Availability, latency SLO, burn rate |

Alerts cover: 5xx routes, WAL corruption, compactor stuck, scheduler queue,
memberlist split, cardinality breaches, 7d storage exhaustion, SLO fast/slow
burn. Each alert carries a `runbook_url` anchored to [RUNBOOK.md](RUNBOOK.md).

---

## Repo Layout

```
.
├── README.md                         # this file
├── ARCHITECTURE.md                   # design contract
├── RUNBOOK.md                        # day-2 operations, anchored alerts
├── VALIDATION.md                     # production-readiness checklist
├── charts/mimir-platform/            # Helm umbrella chart
│   ├── Chart.yaml                    # deps: mimir-distributed, keda, rollout-operator, grafana, alloy
│   ├── values.yaml                   # full structuredConfig + component sizing + KEDA source
│   ├── templates/                    # namespace, priorityclass, KEDA x6, istio, netpol,
│   │                                 # runtime-overrides, externalsecrets, dashboards + rules CM
│   ├── alerts/                       # recording + operational + cardinality + forecast
│   ├── dashboards/                   # 5 Grafana JSONs
│   └── alloy/k8s/config.alloy        # canonical Alloy River (scrape + remote_write)
├── clusters/
│   ├── aks-prod-eastus2/             # PRIMARY overlay (Workload Identity, premium2-zrs, Istio cert)
│   ├── aks-prod-westeurope/          # DR overlay (stub)
│   ├── gke-prod-us-central1/         # parity (stub)
│   └── eks-prod-us-east-1/           # parity (stub)
├── alloy/
│   ├── k8s/config.alloy              # mirror of canonical
│   └── vm/README.md                  # non-K8s host guidance
├── dashboards/ · alerts/             # top-level artifacts (mirror of chart-embedded)
├── manifests/                        # pre-rendered kubectl-apply tree per cluster
│   ├── README.md
│   └── aks-prod-eastus2/             # KEDA, Istio, NetPol, ESO, rules, dashboards, alloy
├── scripts/
│   ├── bootstrap-aks.sh              # idempotent bootstrap
│   ├── smoke-test.sh                 # remote_write + query round-trip
│   ├── capacity-calc.py              # sizing calculator
│   └── render-manifests.sh           # re-render manifests/ for any overlay
└── docs/
    ├── on-call.md
    ├── tenant-onboarding.md
    └── upgrade.md
```

---

## Safety · Non-negotiables

- 🔒 No `latest` tags. All images pinned to exact versions.
- 🔒 No hardcoded secrets. All sensitive material via External Secrets.
- 🔒 No root containers. `seccompProfile: RuntimeDefault`, read-only root FS.
- 🔒 Default-deny NetworkPolicies with explicit allowlists for DNS, intra-NS, object store, ingress-gateway.
- 🔒 PodSecurityStandard `restricted` at namespace level.
- 🔒 Ingester: `terminationGracePeriodSeconds: 1200` + `/ingester/shutdown?flush=true` preStop hook.
- 🔒 Store-gateway: `terminationGracePeriodSeconds: 600` (block cache checkpoint).
- 🔒 Compactor is a singleton per tenant shard; KEDA never scales ingesters or store-gateway down.
- 🔒 Azure Blob soft-delete 7d + versioning 30d as insurance against compactor bugs.

---

## CI / Deployment model

- `helm template | kubeconform` lints every PR.
- On merge to `main`, GitHub Actions matrix-templates + applies per cluster
  via OIDC (no static cloud credentials in CI).
- rollout-operator observes the StatefulSets and drives zone-aware rollouts
  with 25% maxUnavailable per zone.

---

## Further reading

- [ARCHITECTURE.md](ARCHITECTURE.md) — design rationale, trade-offs, failure domains
- [ARCHITECTURE-AUTOSCALING.md](ARCHITECTURE-AUTOSCALING.md) — KEDA design aligned with upstream docs + issues
- [RUNBOOK.md](RUNBOOK.md) — day-2, alert anchors, scale-down discipline
- [VALIDATION.md](VALIDATION.md) — 12-step pre-prod checklist
- [TESTING.md](TESTING.md) — 20-step end-to-end test matrix (static + live + soak)
- [docs/on-call.md](docs/on-call.md) · [docs/tenant-onboarding.md](docs/tenant-onboarding.md) · [docs/upgrade.md](docs/upgrade.md)

---

<p align="center"><i>Maintained by platform-observability · built for 5M series and beyond.</i></p>
