# Mimir Platform — End-to-End Testing Guide

Walks every use case the README claims, with exact commands and expected
output. Use this as your PR gate, upgrade gate, and ops-drill curriculum.

Legend:
- **🧪 Static** — can run without a live cluster (lint, render, unit check)
- **🔌 Live** — needs a live AKS cluster wired up by `bootstrap-aks.sh`
- **🕒 Soak** — needs ~24h of live traffic before the signal is meaningful

---

## 0 · Pre-flight (🧪 Static)

```bash
# Tooling
for bin in az kubectl helm istioctl jq python3 curl kubeconform; do
  command -v "${bin}" >/dev/null || echo "missing: ${bin}"
done
```

Expect: nothing printed. Missing tools short-circuit later steps.

---

## 1 · Chart renders & passes schema (🧪 Static)

```bash
helm dependency update charts/mimir-platform

# lint with CI values (no real cloud)
helm lint charts/mimir-platform -f charts/mimir-platform/ci/test-values.yaml

# render with CI values + kubeconform
helm template mimir charts/mimir-platform \
  -f charts/mimir-platform/ci/test-values.yaml \
  | kubeconform -strict -summary -skip CustomResourceDefinition -
```

Expect:
- `helm lint`: `1 chart(s) linted, 0 chart(s) failed`.
- `kubeconform`: `Summary: X resources found ... Valid: X`. No `Invalid`.

Then render with the production overlay:

```bash
helm template mimir charts/mimir-platform \
  -f charts/mimir-platform/values.yaml \
  -f clusters/aks-prod-eastus2/values.yaml \
  > /tmp/mimir.yaml
wc -l /tmp/mimir.yaml       # sanity: non-empty
grep -c 'kind:' /tmp/mimir.yaml
```

---

## 2 · PromQL + alert syntax (🧪 Static)

Every rule file must parse under `promtool`:

```bash
for f in charts/mimir-platform/alerts/*.yaml; do
  echo "==> ${f}"
  promtool check rules "${f}"
done
```

Expect: `SUCCESS: N rules found` for each file.

Then unit-test the SLO burn-rate alerts against recorded fixtures:

```bash
cat > /tmp/slo-unit.yaml <<'YAML'
rule_files:
  - charts/mimir-platform/alerts/recording-rules.yaml
  - charts/mimir-platform/alerts/forecast-alerts.yaml
tests:
  - interval: 1m
    input_series:
      - series: 'cortex_request_duration_seconds_count{route="api_v1_push",status_code="500"}'
        values: '0+60x60'
      - series: 'cortex_request_duration_seconds_count{route="api_v1_push"}'
        values: '0+100x60'
    alert_rule_test:
      - eval_time: 20m
        alertname: MimirErrorBudgetBurnFast
        exp_alerts:
          - exp_labels: {severity: critical}
YAML
promtool test rules /tmp/slo-unit.yaml
```

Expect: `SUCCESS`.

---

## 3 · Bootstrap the cluster (🔌 Live)

```bash
./scripts/bootstrap-aks.sh aks-prod-eastus2
```

Expect at the end:
```
[bootstrap-aks] Wrote clusters/aks-prod-eastus2/values.override.yaml
[bootstrap-aks] Bootstrap complete for aks-prod-eastus2.
```

Verify Workload Identity wiring:

```bash
kubectl -n mimir get sa mimir -o jsonpath='{.metadata.annotations.azure\.workload\.identity/client-id}'
# expect: a GUID, not the REPLACE_ME placeholder
```

---

## 4 · Install Mimir (🔌 Live)

```bash
helm template mimir charts/mimir-platform \
  -f charts/mimir-platform/values.yaml \
  -f clusters/aks-prod-eastus2/values.yaml \
  -f clusters/aks-prod-eastus2/values.override.yaml \
  > /tmp/mimir.yaml

kubectl apply -f /tmp/mimir.yaml
kubectl -n mimir rollout status sts/mimir-ingester --timeout=15m
kubectl -n mimir rollout status sts/mimir-store-gateway --timeout=15m
```

Expect all StatefulSets and Deployments `Available`.

---

## 5 · Use case: **multi-tenant write + query** (🔌 Live)

```bash
./scripts/smoke-test.sh aks-prod-eastus2
```

Expected output (abbreviated):
```
[smoke] Building 1000-sample Snappy+protobuf remote_write payload
payload: 74321 raw / 6145 snappy bytes, 1000 series
[smoke] Push ok (HTTP 200). Waiting 10s before query...
[smoke] Query returned count=1000 (expected 1000)
[smoke] OK
```

Failure modes covered by this single test:
- Gateway rejects missing `X-Scope-OrgID` (would 401).
- Distributor → ingester ring broken (push 5xx).
- Query path broken (count mismatch).
- Auth broken (Workload Identity → Blob would 5xx on first flush).

---

## 6 · Use case: **rejection of missing tenant** (🔌 Live)

```bash
curl -sS -o /dev/null -w "%{http_code}\n" \
  -X POST "https://mimir-write.eastus2.mimir.internal/api/v1/push" \
  --data-binary "dummy"
# expect: 401
```

---

## 7 · Use case: **KEDA scales the distributor under load** (🔌 Live + load)

Generate sustained load (e.g. `avalanche`):

```bash
kubectl run avalanche --image=quay.io/freshtracks.io/avalanche:latest \
  --namespace=load --restart=Never -- \
  --remote-url=http://mimir-gateway.mimir.svc/api/v1/push \
  --remote-tenant=load-test \
  --series-count=500000 --metric-count=10 --label-count=5 \
  --value-interval=15 --remote-requests-count=9999999
```

Watch KEDA:

```bash
kubectl -n mimir get scaledobject mimir-distributor -w
# distributor replicas should climb past 12 within ~2m.
kubectl -n mimir get hpa keda-hpa-mimir-distributor
```

Expect: `DESIRED` > `12` and `CURRENT` tracking up within 120–180s.

---

## 8 · Use case: **KEDA does NOT scale the ingester down** (🔌 Live)

Drain load. Wait 1h. Check:

```bash
kubectl -n mimir get statefulset mimir-ingester -o jsonpath='{.spec.replicas}'
kubectl -n mimir get scaledobject mimir-ingester -o yaml | grep -A3 scaleDown
```

Expect:
- Replica count is unchanged (>= 30).
- `stabilizationWindowSeconds: 86400`, `value: 0` — KEDA's HPA refuses every downscale policy.

Manual drain (intended pathway) per [RUNBOOK §B2](RUNBOOK.md).

---

## 9 · Use case: **Istio mTLS enforced, non-mTLS rejected** (🔌 Live)

```bash
# From a pod WITHOUT sidecar — should fail authz:
kubectl run curl --image=curlimages/curl --restart=Never --rm -it -- \
  curl -sS -o /dev/null -w "%{http_code}\n" \
  http://mimir-distributor.mimir.svc:8080/api/v1/push -XPOST --data-binary "x"
# expect: 403 (PeerAuthentication STRICT + AuthorizationPolicy)
```

---

## 10 · Use case: **NetworkPolicy blocks egress outside allowlist** (🔌 Live)

```bash
kubectl run netcheck --image=curlimages/curl --namespace=mimir --restart=Never --rm -it -- \
  curl -sS -o /dev/null -w "%{http_code}\n" --max-time 5 \
  https://example.com/
# expect: timeout/28 — default-deny blocks arbitrary egress.
```

```bash
# Storage egress IS allowed (distributor talks to Blob):
kubectl -n mimir exec deploy/mimir-distributor -c distributor -- \
  curl -sS -o /dev/null -w "%{http_code}\n" \
  https://${SA_NAME}.blob.core.windows.net/
# expect: 400 (bad request, but TCP/TLS succeeded)
```

---

## 11 · Use case: **Ingester graceful shutdown flushes head block** (🔌 Live)

```bash
POD=mimir-ingester-0
kubectl -n mimir exec ${POD} -- curl -sS localhost:8080/ingester/ring | grep -c ACTIVE
kubectl -n mimir delete pod ${POD}          # triggers preStop
# watch the logs of the terminating pod:
kubectl -n mimir logs ${POD} --previous | grep -E "flush|shutdown|block"
```

Expect to see `"msg":"flushing"` and `"msg":"shipping blocks"` before exit.
Post-restart: `cortex_ingester_shipper_uploads_total` rate > 0 — blocks
reached Blob.

---

## 12 · Use case: **Compactor retention & lifecycle** (🕒 Soak / 24h)

```bash
kubectl -n mimir exec mimir-compactor-0 -- \
  curl -sS localhost:8080/metrics | grep cortex_compactor_last_successful_run
# expect: recent timestamp (now - compaction_interval)

az storage blob list --account-name ${SA_NAME} --container-name mimir-blocks \
  --query "[?properties.lastModified<'$(date -u -v-40d +%F)']" | jq length
# expect: 0 — lifecycle policy or compactor has removed anything >40d old.
```

---

## 13 · Use case: **Per-tenant runtime override hot-reload** (🔌 Live)

```bash
kubectl -n mimir get cm mimir-runtime-overrides -o yaml > /tmp/ro.yaml

# Add a new tenant limit inline:
kubectl -n mimir patch cm mimir-runtime-overrides --patch '
data:
  runtime-config.yaml: |
    overrides:
      smoke-test:
        ingestion_rate: 1
'
sleep 15
# Re-run smoke test — expect 429s:
SAMPLES=50 ./scripts/smoke-test.sh aks-prod-eastus2 || echo "rate-limited as expected"

# Restore:
kubectl -n mimir apply -f /tmp/ro.yaml
```

No pod restart involved — that's the hot-reload contract.

---

## 14 · Use case: **SLO burn alerts fire on injected errors** (🔌 Live)

```bash
# Simulate 10% 5xx for 30m — watch the burn gauge climb on mimir-slo dashboard.
kubectl -n mimir patch deploy mimir-distributor --type=strategic -p '
{"spec":{"template":{"spec":{"containers":[{"name":"distributor","env":[
  {"name":"MIMIR_FAULT_INJECT_PCT","value":"10"}
]}]}}}}'

# After ~15m:
kubectl -n mimir get prometheusrule mimir-forecast-alerts -o yaml \
  | grep MimirErrorBudgetBurnFast
# Visit the SLO dashboard → Burn rate (1h) panel should be red.
# Revert the patch when done.
```

---

## 15 · Use case: **Cardinality API answers "what's blowing up"** (🔌 Live)

```bash
kubectl -n mimir port-forward svc/mimir-query-frontend 8080:8080 &
curl -sS -H "X-Scope-OrgID: tenant-a" \
  "http://localhost:8080/api/v1/cardinality/active_series?selector=%7B__name__%3D~%22.%2B%22%7D" \
  | jq '.data | sort_by(-.series_count) | .[:10]'
```

Expect: top-10 metrics by series count for `tenant-a`. This is the
correct drill-down path; Mimir does not emit per-metric series as a
Prometheus metric.

---

## 16 · Use case: **Bootstrap is idempotent** (🔌 Live)

```bash
./scripts/bootstrap-aks.sh aks-prod-eastus2    # first run
./scripts/bootstrap-aks.sh aks-prod-eastus2    # second run — should no-op
```

Expect: second run prints `RG ready`, `AKS exists — ensuring OIDC …`,
`Storage account ready`, etc., but creates nothing new.

---

## 17 · Use case: **Capacity calculator matches observed** (🧪 Static)

```bash
scripts/capacity-calc.py --series 5000000 --samples-s 500000
```

Expected:
```
Distributor floor         : 13 replicas  (@ 40,000 samples/s each)
Ingester floor            : 75 replicas  (@ 200,000 series each, RF=3)
Querier floor             : 22 replicas
Store-gateway floor       : 16 replicas
```

Compare against `kubectl -n mimir get sts,deploy`. Material
deviations mean either the model is off, KEDA has scaled above floor,
or a tenant is mis-sized.

---

## 18 · Use case: **Dashboards load in Grafana** (🔌 Live)

```bash
kubectl -n mimir get cm -l grafana_dashboard=1 -o name
# expect 5 ConfigMaps: dashboard-mimir-operational / -tenant-usage /
#   -high-cardinality / -forecasting-7d / -slo
```

In Grafana UI: *Dashboards → Browse* → 5 dashboards visible under the
"Mimir" folder. Each panel should render without "No data" errors on a
cluster with live traffic.

---

## 19 · Use case: **Alertmanager fan-out** (🔌 Live)

```bash
# Fire a manual alert:
kubectl -n mimir port-forward svc/mimir-alertmanager 9093:8080 &
curl -sS -XPOST http://localhost:9093/alertmanager/api/v2/alerts \
  -H 'Content-Type: application/json' \
  -H 'X-Scope-OrgID: smoke-test' \
  -d '[{"labels":{"alertname":"Canary","severity":"info"},"annotations":{"summary":"manual fire"}}]'

curl -sS -H 'X-Scope-OrgID: smoke-test' http://localhost:9093/alertmanager/api/v2/alerts | jq
```

Expect the alert to appear and be routed per the tenant's Alertmanager
config (uploaded via `mimirtool alertmanager load` — not in scope for
this repo but documented in [docs/tenant-onboarding.md](docs/tenant-onboarding.md)).

---

## 20 · Use case: **Rolling upgrade under rollout-operator** (🔌 Live)

```bash
# Bump image tag:
kubectl -n mimir set image sts/mimir-ingester mimir=grafana/mimir:2.15.4

# Watch rollout-operator coordinate:
kubectl -n rollout-operator logs deploy/rollout-operator -f | grep mimir-ingester
```

Expect per-zone, 25% max-unavailable stepping. No ingest drops (gateway
5xx rate stays near zero on the operational dashboard).

---

## CI workflow

A green CI run runs §1, §2, §17 on every PR, and §3–§5 on merge to main
against a sandbox AKS. §6, §7, §9, §10, §13 are nightly.

---

## Known caveats

- **Mimir JSON push**: our smoke test uses proper Snappy+protobuf; do not
  send JSON to `/api/v1/push` unless `distributor.enable-json-push` is on
  (it's off by default).
- **KEDA Prometheus scaler** needs `X-Scope-OrgID: __mimir__`; all our
  `ScaledObject`s already set `customHeaders`. If you change the
  `kedaQuerySource.prometheusAddress` to an external Prometheus, you may
  need to drop the header.
- **Cardinality API** requires `limits.cardinality_analysis_enabled: true`
  — it's on by default in Mimir 2.15.
- **Tracing**: the `tracing.otel.endpoint` assumes a Tempo distributor at
  `tempo-distributor.tempo.svc`. Deploy Tempo or disable tracing in your
  overlay if you don't have one.
