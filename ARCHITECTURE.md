# Mimir Platform — Architecture Contract

## 1. Deployment topology (per cluster)

```
                        ┌─────────────────────────┐
                        │  Istio Ingress Gateway  │
                        │  mTLS (ClusterIssuer)   │
                        └──────────┬──────────────┘
                                   │
         ┌─────────────────────────┼───────────────────────────┐
         │                         │                           │
  /api/v1/push              /prometheus/api/*         /api/v1/alerts,rules
         ▼                         ▼                           ▼
  mimir-gateway            mimir-query-frontend         mimir-ruler (API)
  (nginx)                       │                              │
       │                   mimir-query-scheduler               │
  mimir-distributor (x12+)      │                        mimir-alertmanager
       │                   mimir-querier (x12+)                │
       ▼                        │                              │
  mimir-ingester (x30, RF=3, StatefulSet, zone-aware)          │
       │      │  │               │                             │
       │      ▼  ▼               ▼                             ▼
       │   WAL PVC            mimir-store-gateway (x9)   Azure Blob
       │   (premium v2)             │                    (loki-chunks,
       ▼                            │                     -ruler, -admin)
  Azure Blob                        │
  (tsdb blocks)           ◄─────────┘
  (chunks container)         local block cache
                             (PVC, 200 GiB)
```

## 2. Istio sidecar exceptions

- **Ingester**: `sidecar.istio.io/inject: "false"`.
  **Why**: sidecar termination races ingester WAL flush → data loss on rollouts.
  **Mitigation**: NetworkPolicy `mimir-ingester-ring` locks 7946/9095/8080 to
  in-namespace peers; PeerAuthentication STRICT still applies to everyone else.
- **Store-gateway**: same reasoning — block checkpoint on shutdown must not
  be cut short by sidecar draining.

## 3. Retention contract

| Layer              | Policy                                 | Who enforces                |
|--------------------|----------------------------------------|-----------------------------|
| TSDB block expiry  | 9408h (13 months) per-tenant limit     | Mimir compactor             |
| Blob tier          | Hot → Cool@30d → Archive@180d          | Azure lifecycle policy      |
| Blob delete        | @ 390d                                 | Azure lifecycle policy      |
| Soft delete        | 7d                                     | Azure storage account       |
| Versioning         | 30d                                    | Azure storage account       |

Belt-and-suspenders: compactor deletes block metadata; lifecycle policy
cleans up orphans if the compactor is down.

## 4. Autoscaling (KEDA)

Two autoscaler sources in one repo, mirroring upstream's split:

| Component        | Kind        | Source                            | Min | Max | Triggers                              |
|------------------|-------------|-----------------------------------|-----|-----|---------------------------------------|
| distributor      | Deployment  | chart `kedaAutoscaling`           | 12  | 60  | container CPU + working_set_bytes     |
| querier          | Deployment  | chart `kedaAutoscaling`           | 12  | 80  | container CPU + working_set_bytes     |
| query-frontend   | Deployment  | chart `kedaAutoscaling`           | 4   | 16  | container CPU + working_set_bytes     |
| ruler            | Deployment  | chart `kedaAutoscaling`           | 3   | 12  | container CPU + working_set_bytes     |
| ingester         | StatefulSet | custom `ScaledObject` (this repo) | 30  | 72  | container CPU + working_set_bytes — **scale-up only** |
| store-gateway    | StatefulSet | custom `ScaledObject` (this repo) | 9   | 30  | container CPU + working_set_bytes — **scale-up only** |

All triggers query an **external** kube-prometheus-stack instance — never
Mimir itself — to avoid the feedback loop documented at
[grafana.com/docs/helm-charts/mimir-distributed/.../configure-autoscaling](https://grafana.com/docs/helm-charts/mimir-distributed/latest/configure/configure-autoscaling/).

**Ingester downscale discipline** — KEDA `scaleDown` policy refuses any
decrement (`stabilizationWindowSeconds: 86400`, `Pods value: 0`).
Downscales are a manual, rollout-operator coordinated drain (see RUNBOOK §B2).

**Store-gateway downscale discipline** — same as ingester: decreases cause
block re-download storms on surviving pods. Manual drain only (RUNBOOK §B3).

Full design + threshold maths: [ARCHITECTURE-AUTOSCALING.md](ARCHITECTURE-AUTOSCALING.md).

## 5. Identity

- AKS: AAD **Workload Identity** with federated credential
  `system:serviceaccount:mimir:mimir` → UAMI `uami-mimir-prod`.
- Role assignments: `Storage Blob Data Contributor` on storage account,
  `Key Vault Secrets User` on key vault.
- EKS: IRSA annotation via overlay. GKE: Workload Identity binding via overlay.

## 6. Multi-tenancy

- `X-Scope-OrgID` required at gateway (nginx `serverSnippet` returns 401 if absent).
- Default tenant limits in `values.yaml → mimir.structuredConfig.limits`.
- Per-tenant overrides via `mimir-runtime-overrides` ConfigMap
  (`runtime_config.file`, hot-reloaded — no restart).
- Shuffle sharding enabled on ingesters and store-gateway to isolate noisy
  tenants.

## 7. Cardinality guardrails

- Hard limits: `max_global_series_per_user`, `max_global_series_per_metric`,
  `max_label_names_per_series`, `max_label_name_length`, `max_label_value_length`.
- Structured alerts fire on 85% of any per-tenant cap.
- Weekly recording rules compute `topk(20)` metrics by series count (dashboard
  `mimir-high-cardinality`).
- Active-series forecast 7d out (dashboard `mimir-forecasting-7d`).

## 8. Data flow for a single write

1. Alloy DaemonSet → `remote_write` → Istio Gateway → `mimir-gateway` (auth + tenant enforcement)
2. `mimir-gateway` → `mimir-distributor` (HA dedup + validation + hashing)
3. Distributor → RF=3 `mimir-ingester` pods via hash ring
4. Ingester WAL + TSDB head → ship to Azure Blob every 2h (block ship)
5. Compactor dedupes/merges blocks → updates bucket index
6. Store-gateway shards bucket-index → serves historical queries

## 9. Query path

1. Grafana → `mimir-query-frontend` (splits queries by time; cache check)
2. Frontend → `mimir-query-scheduler` (fair scheduling, per-tenant queue)
3. Scheduler → `mimir-querier` (pulls work, fans out to ingesters + store-gateway)
4. Ingester returns head-block samples; store-gateway returns historical blocks
5. Querier merges, frontend aggregates, results cached

## 10. Failure domains

| Failure                        | Blast radius                     | Recovery path                                   |
|--------------------------------|----------------------------------|-------------------------------------------------|
| Single ingester pod            | None (RF=3 covers it)            | Ring auto-heals; rollout-operator replaces pod  |
| Single ingester zone           | Write degraded, not lost         | Writes failover to surviving zones              |
| Compactor stuck                | Blocks pile up; retention slips  | Alert `MimirCompactorStuck`; restart singleton  |
| Store-gateway down             | Historical queries 5xx           | Ring rebalances; queries retry                  |
| Blob endpoint unreachable      | Ship stalls; ingesters buffer    | WAL covers ~2h; alert before exhaustion         |
| Memberlist split-brain         | Ring disagreement; dup writes    | Alert `MimirMemberlistDisagreement`             |

## 11. Versioning and upgrade

- Mimir image pin: `2.15.3` (latest 2.15.x as of 2026-04).
- Helm chart `mimir-distributed` pinned to `5.7.0`.
- Upgrade cadence: minor-version bumps monthly via PR; patch-version bumps
  can go on green CI without review.
- Breaking upgrades (2.x → 3.x) use a scheduled maintenance window and a
  dedicated runbook.
