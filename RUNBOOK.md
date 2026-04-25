# Mimir Platform — Day-2 Runbook

> Primary on-call entry point. Every alert annotation carries a `runbook_url`
> that anchors to a section here.

## A. Hot-paths

### A1. A write path is returning 5xx
1. `kubectl -n mimir get pods -l app.kubernetes.io/component=distributor`
2. Check `MimirDistributorPushFailures`, `MimirRequestErrors` annotations for
   the failing `route`.
3. Tail distributor logs: `kubectl -n mimir logs -l component=distributor --tail=200`.
4. If ingester ring reports >3 unhealthy pods, escalate to §B1.
5. If distributor CPU saturated, KEDA should already be scaling — confirm with
   `kubectl -n mimir get scaledobject mimir-distributor`.

### A2. Query latency spiked
1. Inspect `mimir-operational` dashboard p50/p95/p99 panels.
2. Check `cortex_query_scheduler_queue_length`; if >500 for >10m, querier is
   under-provisioned or store-gateway is slow.
3. Look for the "Top slow queries" panel — a tenant running a wide-range
   `avg_over_time` can hog the scheduler. Throttle via runtime overrides:
   `max_fetched_series_per_query`, `max_fetched_chunk_bytes_per_query`.

## B. Stateful components

### B1. Ingester is unhealthy
- Ring shows `UNHEALTHY`: do NOT delete the pod. Forgetting an ingester drops
  its in-memory series that haven't shipped yet.
- If the pod is actually gone (not coming back), from a healthy ingester:
  `curl -XPOST :8080/ingester/ring -d 'forget=<id>'`.
- If WAL corruption (alert `MimirWALCorruption`): stop the pod, pull the PVC
  snapshot, restore from last-known-good, restart. The replay rebuilds head.

### B2. Ingester scale-down (planned)
1. KEDA does NOT scale down ingesters. All downscales are manual.
2. Set rollout-operator annotation `grafana.com/no-downscale=false` on the
   target StatefulSet.
3. `curl -XPOST http://<pod>:8080/ingester/shutdown?flush=true&terminate=false`
   on the pod you want to remove.
4. Wait for `cortex_ingester_memory_series == 0` on that pod.
5. `kubectl scale statefulset mimir-ingester --replicas=<N-1>`.
6. Re-enable the annotation.

### B3. Store-gateway block storm
- Symptom: `cortex_bucket_store_blocks_loaded` spikes, queriers time out.
- Cause: store-gateway replicas dropped (or scaled up) → shard rebalance.
- Action: pause KEDA for store-gateway (`kubectl patch scaledobject
  mimir-store-gateway -p '{"spec":{"minReplicaCount": ... }}'`) until
  `cortex_bucket_store_block_load_duration_seconds` stabilizes.

## C. Compactor

### C1. Compactor is stuck (alert `MimirCompactorStuck`)
1. Check `cortex_compactor_runs_failed_total`.
2. Most common cause: blob endpoint auth expired. Verify Workload Identity
   token refresh: `kubectl -n mimir exec compactor-0 -- cat /var/run/secrets/azure/tokens/azure-identity-token | head -c 30`.
3. If the compactor is blocked on a stale lock: delete the lock object in the
   `mimir-admin` container, restart the compactor.

## D. Cardinality incident

### D1. A tenant exploded past their series limit
1. Dashboard `mimir-high-cardinality` → "Top series by metric name".
2. Apply emergency cap via runtime overrides (ConfigMap hot-reload):
   ```yaml
   overrides:
     <tenant>:
       max_global_series_per_user: 2000000
   ```
3. Reach out to the tenant with a label allowlist + aggregation guidance.

## E. SLO burn

### E1. Fast burn alert (`MimirErrorBudgetBurnFast`)
- Treat as P1. Engage on-call. Follow A1/A2 as needed.
- If the burn is due to a single tenant, throttle them per D1 and document.

## F. Blob / storage

### F1. Storage quota headed for exhaustion (forecast alert)
1. Dashboard `mimir-forecasting-7d` → "Predicted 13-month block footprint".
2. Options: raise the storage account quota, drop retention for low-value
   tenants, or enable archive tier earlier in the lifecycle policy.

## G. Certificate / ingress

### G1. Gateway cert expiring (cert-manager alert)
- cert-manager renews automatically at 15d to go. If renewal failed, check
  the `Certificate` resource in `istio-system` — likely an ACME HTTP-01
  challenge DNS issue.

## H. Memberlist

### H1. Gossip disagreement
- Alert `MimirMemberlistDisagreement` fires when `memberlist_client_cluster_members_count`
  `max - min > 2` for 10m.
- Action: inspect `memberlist_client_messages_received_total` by pod to find
  the isolated members. Usually a network policy misconfiguration.

## I. Upgrades

### I1. Minor-version bump (2.15.x → 2.15.y)
- Bump `loki.loki.image.tag` in `values.yaml`. Wait.  Err, bump
  `mimir.mimir.image.tag` — you're reading the Mimir runbook.
- CI renders + applies. rollout-operator coordinates StatefulSet rolls.

### I2. Breaking upgrade (2.x → 3.x)
- Scheduled window. Run the Mimir migration guide. Snapshot blocks before.
- NEVER flip schema without writing a new block storage schema step.
