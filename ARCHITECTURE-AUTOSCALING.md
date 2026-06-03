# Mimir Platform — Autoscaling Architecture

How autoscaling works in this repo, what we adopted from upstream, and what
we deliberately did differently.

> **Sources we follow:**
> - [Helm chart autoscaling guide](https://grafana.com/docs/helm-charts/mimir-distributed/latest/configure/configure-autoscaling/)
> - [Jsonnet autoscaling guide](https://grafana.com/docs/mimir/latest/set-up/jsonnet/configure-autoscaling/)
> - [grafana/mimir#11449](https://github.com/grafana/mimir/issues/11449) —
>   Helm KEDA target%/CPU/mem maths
> - [grafana/mimir#10265](https://github.com/grafana/mimir/issues/10265) —
>   `authModes`, `authenticationRef`, `ignoreNullValues`, `unsafeSsl`

---

## TL;DR

| Component        | Autoscaler source                    | Trigger metrics                                | Min → Max  | Scale-down policy           |
|------------------|--------------------------------------|------------------------------------------------|------------|------------------------------|
| **distributor**  | chart-native `kedaAutoscaling`       | container CPU + working_set_bytes (per pod)    | 12 → 60    | 5m stabilize, −10%/min       |
| **querier**      | chart-native `kedaAutoscaling`       | container CPU + working_set_bytes              | 12 → 80    | 10m stabilize, −10%/2m       |
| **query-frontend** | chart-native `kedaAutoscaling`     | container CPU + working_set_bytes              | 4 → 16     | 10m stabilize, −25%/2m       |
| **ruler**        | chart-native `kedaAutoscaling`       | container CPU + working_set_bytes              | 3 → 12     | 15m stabilize, −25%/5m       |
| **ingester**     | custom ScaledObject in this repo     | container CPU + working_set_bytes              | 30 → 72    | **REFUSED**: 24h window, 0 pods |
| **store-gateway** | custom ScaledObject in this repo    | container CPU + working_set_bytes              | 9 → 30     | **REFUSED**: 24h window, 0 pods |
| **alertmanager** | none                                  | n/a                                            | 3 (fixed)  | n/a                          |
| **compactor**    | none (singleton per shard)            | n/a                                            | 1 (fixed)  | n/a                          |

---

## Why two autoscaler types in one repo

Upstream draws a clear line:

> The Helm chart's `kedaAutoscaling` field supports **distributor, querier,
> query-frontend, and ruler**. Stateful components (ingester, store-gateway,
> alertmanager) are deliberately not exposed.
>
> — [helm chart autoscaling guide](https://grafana.com/docs/helm-charts/mimir-distributed/latest/configure/configure-autoscaling/) and
>   [grafana/mimir#11449](https://github.com/grafana/mimir/issues/11449)

For the four supported components we use the chart's built-in
`kedaAutoscaling` block — that gives us upstream-tested triggers, target
calculations, and HPA behavior fields without us having to maintain them.

For ingester + store-gateway we ship our own `ScaledObject` templates with a
hard scale-down lock, because:

- **Ingesters** hold un-shipped TSDB head samples in memory. Untracked
  scale-down loses data unless preceded by `/ingester/shutdown?flush=true`.
- **Store-gateways** own a shard of the tenant block index; dropping a
  replica triggers a re-shard storm on the survivors and tens of GiB of
  block re-download.

Both are drained manually via rollout-operator (see [RUNBOOK §B2 / §B3](RUNBOOK.md)).

---

## Why we query an EXTERNAL Prometheus, not Mimir

Direct quote from the upstream Helm doc:

> "Don't use the same Mimir cluster for storing and querying autoscaling
> metrics. Using the same cluster can create a dangerous feedback loop."

The failure mode: Mimir gets slow → KEDA queries also get slow → KEDA can't
read load metrics → autoscaling stalls → Mimir falls further behind →
ingesters OOM → cascade.

So `kedaQuerySource.prometheusAddress` (and the chart's
`kedaAutoscaling.prometheusAddress`) point at a **kube-prometheus-stack**
Prometheus in the `monitoring` namespace. That Prometheus only needs to
scrape:

- `cAdvisor` (pod CPU + memory) — already covered by kubelet scrape
- `kube-state-metrics` (pod restarts + resource_requests + last_terminated_reason)

It does **not** need to know anything about Mimir's own metrics — the
triggers are container-level, mirroring upstream's choice.

```
                 ┌──────────────────────────────────────┐
                 │ kube-prometheus-stack (monitoring/)  │
                 │   scrape: cAdvisor + kube-state      │
                 └──────────────────────────────────────┘
                                ▲                ▲
            queries trigger     │                │  scrape (no auth)
                                │                │
       ┌────────────────────────┼────────────────┴─────────────┐
       │  KEDA operator (keda/)                                │
       │  ─────────────────────                                │
       │  Per ScaledObject, every pollingInterval (10s):       │
       │   ① execute trigger PromQL                            │
       │   ② compare to threshold derived from pod requests    │
       │   ③ patch HPA → patch Deployment/StatefulSet replicas │
       └───────────────────────────────────────────────────────┘
                                │                ▲
                                ▼                │
       ┌───────────────────────────────────────────────────────┐
       │  Mimir microservices (mimir/)                          │
       │  distributor, querier, QFE, ruler:   chart kedaAutoscaling │
       │  ingester, store-gateway:            custom ScaledObject (this repo) │
       └───────────────────────────────────────────────────────┘
```

---

## How chart-native triggers compute their threshold

Per [grafana/mimir#11449](https://github.com/grafana/mimir/issues/11449):

```
CPU threshold (milli-CPU) = cpu_request_milli * targetCPUUtilizationPercentage / 100
Memory threshold (bytes)  = memory_request_bytes * targetMemoryUtilizationPercentage / 100
```

So if `distributor.resources.requests.cpu = "2"` and
`distributor.kedaAutoscaling.targetCPUUtilizationPercentage = 70`, the chart
emits a trigger whose threshold is `2000 * 0.70 = 1400` (milli-CPU per pod).

The trigger query itself (chart-rendered, simplified):

```promql
# CPU
max_over_time(
  sum(
    sum by (pod) (
      rate(container_cpu_usage_seconds_total{container="distributor",namespace="mimir"}[5m])
    )
    and
    max by (pod) (up{container="distributor",namespace="mimir"}) > 0
  )[15m:]
) * 1000
```

The `up > 0` join filters out pods that are scheduled but not yet ready —
without it a brand-new pod with no CPU usage would deflate the average and
delay scale-up.

```promql
# Memory (with OOMKill correction)
max_over_time(
  sum(
    (sum by (pod) (container_memory_working_set_bytes{container="distributor",namespace="mimir"})
     and max by (pod) (up{...}) > 0)
    or vector(0)
  )[15m:]
)
+
sum(
  sum by (pod) (
    max_over_time(kube_pod_container_resource_requests{container="distributor",namespace="mimir",resource="memory"}[15m])
  )
  and max by (pod) (changes(kube_pod_container_status_restarts_total{...}[15m]) > 0)
  and max by (pod) (kube_pod_container_status_last_terminated_reason{...,reason="OOMKilled"})
  or vector(0)
)
```

**Why the OOMKill correction term?** A pod that just OOM'd reports near-zero
working_set right after restart; without the correction term the autoscaler
would conclude "memory pressure relieved" and refuse to add capacity. The
term adds the pod's own memory_request as a synthetic working_set when the
pod has restarted *and* the last termination reason was `OOMKilled` —
forcing the scaler to count it as full.

---

## Scale-up vs scale-down behavior

Behavior windows are tuned per component based on warm-up cost:

| Component        | Why these windows                                                            |
|------------------|-------------------------------------------------------------------------------|
| distributor      | Stateless; warm-up is sub-second. 60s scale-up, 5m scale-down.                |
| querier          | Cache miss on cold pod is expensive — 10m scale-down keeps the chunk cache warm. |
| query-frontend   | Same as querier.                                                              |
| ruler            | Rule re-sharding is cheap. Standard windows.                                  |
| ingester         | **Never scale down** (24h stab, 0 pods); manual drain.                        |
| store-gateway    | **Never scale down** (24h stab, 0 pods); manual drain.                        |

The HPA `behavior:` block is set per component in
`charts/mimir-platform/values.yaml` for chart-native components, and in the
`spec.advanced.horizontalPodAutoscalerConfig.behavior` field of our custom
`ScaledObject`s for ingester / store-gateway.

---

## Manual scale-down — ingester drain ritual

KEDA actively refuses to scale ingesters down. Operators do it by hand:

```bash
# 1. pick a victim — the highest-numbered pod in the StatefulSet
POD=mimir-ingester-29

# 2. tell the ingester to flush its head and stop accepting writes
kubectl -n mimir exec ${POD} -- \
  curl -sS -XPOST "http://127.0.0.1:8080/ingester/shutdown?flush=true&terminate=false"

# 3. wait until cortex_ingester_memory_series == 0 on that pod
kubectl -n mimir exec ${POD} -- \
  curl -sS localhost:8080/metrics | grep '^cortex_ingester_memory_series '

# 4. shrink the StatefulSet (rollout-operator coordinates the actual delete)
kubectl -n mimir scale statefulset mimir-ingester --replicas=29
```

Same pattern for store-gateway, except the flush call is unnecessary (no
in-memory series); just wait for `cortex_bucket_store_blocks_loaded` on
that pod to fall to 0 before shrinking.

---

## Auth to the upstream Prometheus

If the autoscaler-source Prometheus is in front of an OAuth proxy or needs
basic auth, fill in `kedaQuerySource.authMode` and `authenticationRef` in
the cluster overlay. Per [grafana/mimir#10265](https://github.com/grafana/mimir/issues/10265),
all four KEDA-supported chart components (and our two custom ScaledObjects)
honour these fields:

```yaml
kedaQuerySource:
  prometheusAddress: "https://prom.internal/prometheus"
  authMode: "bearer"
  authenticationRef: keda-prom-auth         # TriggerAuthentication CR
  ignoreNullValues: "true"
  unsafeSsl: "false"
```

The `TriggerAuthentication` CR itself is provisioned out-of-band (e.g. by
the platform team's existing kube-prometheus-stack chart).

---

## What we deliberately did NOT do

- **No application-metric triggers** (e.g. `cortex_query_scheduler_queue_length`
  to scale querier). The earlier version of this repo did this; the official
  guidance is explicit about the feedback-loop risk and the chart's own
  triggers don't do it either.
- **No alertmanager autoscaler.** Alertmanager is a 3-replica HA cluster
  with internal gossip; scaling triggers re-shard storms on tenants without
  capacity benefit. Fixed at 3.
- **No compactor autoscaler.** Compactor is a singleton per tenant shard.
  Horizontal scale comes from `compactor_split_and_merge_shards` in the
  Mimir config, not from Kubernetes replicas.
- **No queue-length signal for querier.** Tempting, but it would require
  KEDA to reach Mimir — see "feedback loop" above.

---

## Dashboards

Five KEDA dashboards ship with the chart (provisioned via
`observability.dashboards.files`, sidecar-loaded into Grafana). They all read
from the `${DS_MIMIR}` datasource and filter by `cluster` / `namespace`:

| UID | Title | What it answers |
|-----|-------|-----------------|
| `keda-overview` | KEDA — Autoscaling Overview | Fleet snapshot: ScaledObjects, active scalers, current/desired replicas, headroom to max, error rate. |
| `keda-scaling-activity` | KEDA — Scaling Activity (Up/Down) | The replica band (current vs desired vs min/max), scale-up/down rates, rollout health, scale-event annotations. |
| `keda-scaler-triggers` | KEDA — Scaler Triggers & Metrics | Per-trigger `keda_scaler_metrics_value`, active state, metric-fetch latency, per-scaler errors, scaler inventory. |
| `keda-events` | KEDA — Scaling Events & Transitions | Activation/deactivation timeline, scale-up/down event counts, transition table, KEDA-event reference. |
| `keda-operator-health` | KEDA — Operator Health | Operator + metrics-apiserver up, scale-loop latency, error rate by source, HPA condition matrix. |

KEDA-managed HPAs are matched by `horizontalpodautoscaler=~"keda-hpa-.*"`.
The events dashboard reconstructs KEDA's Kubernetes events from metrics — for
the raw `Event` objects use
`kubectl -n mimir get events --field-selector involvedObject.kind=ScaledObject`.
Because ingester and store-gateway are scale-up-only, expect ~zero automatic
scale-down events for them (see [§ Scale-up vs scale-down behavior](#scale-up-vs-scale-down-behavior)).

---

## Validation

See [TESTING.md §7 / §8](TESTING.md) for how to verify chart-native KEDA
scaling under load and that ingester scale-down is refused.
