# Mimir Platform — Validation Checklist

Run these before a new cluster is declared production-ready, and again after
any major-version upgrade.

## 1. Chart renders cleanly
```bash
helm dependency update charts/mimir-platform
helm template mimir charts/mimir-platform \
  -f charts/mimir-platform/values.yaml \
  -f clusters/aks-prod-eastus2/values.yaml \
  | kubeconform -strict -summary -
```

## 2. Smoke test (end-to-end remote_write + query)
```bash
./scripts/smoke-test.sh aks-prod-eastus2
```
Expect: 1000 samples pushed, 1000 samples returned.

## 3. Identity check
```bash
kubectl -n mimir exec mimir-distributor-0 -- ls /var/run/secrets/azure/tokens
# expect: azure-identity-token
kubectl -n mimir exec mimir-distributor-0 -- env | grep AZURE_
# AZURE_CLIENT_ID, AZURE_TENANT_ID, AZURE_FEDERATED_TOKEN_FILE set
```

## 4. Ring health
```bash
kubectl -n mimir port-forward svc/mimir-distributor 8080:8080 &
curl -s localhost:8080/distributor/ring | grep -c ACTIVE
# expect: >= ingester replica count
```

## 5. Blob lifecycle applied
```bash
az storage account management-policy show \
  --account-name <sa-name> -g <rg> \
  --query 'policy.rules[].definition.actions.baseBlob' -o json
# expect: tierToCool @ 30d, tierToArchive @ 180d, delete @ 390d
```

## 6. NetworkPolicy coverage
```bash
kubectl -n mimir get networkpolicy
# expect: mimir-default-deny, mimir-allow-dns, mimir-allow-intra-namespace,
#         mimir-allow-object-store, mimir-ingester-ring,
#         mimir-store-gateway-ring, mimir-allow-ingressgateway
```

## 7. PodSecurityStandard enforced
```bash
kubectl get ns mimir -o jsonpath='{.metadata.labels}' | jq
# expect: pod-security.kubernetes.io/enforce: restricted
```

## 8. KEDA ScaledObjects healthy
```bash
kubectl -n mimir get scaledobject
# expect: all READY=True, ACTIVE=True where min > 0
```

## 9. Dashboards loaded in Grafana
```bash
kubectl -n mimir get cm -l grafana_dashboard=1
# expect: dashboard-mimir-operational, -tenant-usage, -high-cardinality,
#         -forecasting-7d, -slo
```

## 10. Rules loaded by Mimir ruler
```bash
kubectl -n mimir exec mimir-ruler-0 -- curl -s localhost:8080/prometheus/api/v1/rules \
  -H "X-Scope-OrgID: __system__" | jq '.data.groups | length'
# expect: >= 4 (operational, cardinality, forecast, recording)
```

## 11. SLO burn at steady state
- 24h after go-live, confirm `slo:mimir_write_availability:ratio_rate5m > 0.999`
  on the `mimir-slo` dashboard.

## 12. rollout-operator reachable
```bash
kubectl -n rollout-operator get deploy rollout-operator -o jsonpath='{.status.availableReplicas}'
# expect: 1
```
