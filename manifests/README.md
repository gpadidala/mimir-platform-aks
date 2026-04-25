# Pre-rendered Kubernetes manifests

Plain `kubectl apply -f` ready output for everything our umbrella chart
adds **on top of** the upstream `grafana/mimir-distributed` Helm chart.

The intended audience is anyone who:

- Already runs Mimir via the upstream chart and just wants to **drop in
  KEDA autoscaling** without switching chart.
- Wants to **cherry-pick** a single concern (NetworkPolicy, Istio mTLS,
  PrometheusRules, dashboards) into an existing GitOps repo.
- Doesn't want a Helm dependency in their CD pipeline at all.

## Layout

```
manifests/
└── aks-prod-eastus2/                # one tree per cluster overlay
    ├── 00-namespace.yaml
    ├── 01-priorityclass.yaml
    ├── 02-runtime-overrides.yaml    # Mimir per-tenant ConfigMap (hot-reload)
    ├── alloy/
    │   └── alloy-configmap.yaml
    ├── dashboards/                  # 5 ConfigMaps, label grafana_dashboard=1
    ├── externalsecrets/             # ClusterSecretStore + 2 ExternalSecrets
    ├── istio/                       # PeerAuthentication, AuthZ, Gateway,
    │                                #   VirtualService, DestinationRule
    ├── keda/
    │   ├── ingester-scaledobject.yaml          # custom — scale-up only
    │   ├── store-gateway-scaledobject.yaml     # custom — scale-up only
    │   └── chart-native-autoscaling-values.yaml # values overlay for
    │                                           # mimir-distributed
    ├── networkpolicy/               # default-deny + scoped allowlists
    └── rules/                       # 4 PrometheusRule CRs + ruler ConfigMap
```

## Two ways to use the KEDA pieces

### Option A — keep your existing `mimir-distributed` install, add KEDA

```bash
# 1. Apply the chart-native autoscaling block (distributor / querier /
#    query-frontend / ruler) on top of YOUR existing values:
helm upgrade mimir grafana/mimir-distributed \
  -f your-existing-values.yaml \
  -f manifests/aks-prod-eastus2/keda/chart-native-autoscaling-values.yaml

# 2. Apply the standalone ScaledObjects for the stateful components
#    (ingester + store-gateway are NOT chart-supported):
kubectl apply -f manifests/aks-prod-eastus2/keda/ingester-scaledobject.yaml
kubectl apply -f manifests/aks-prod-eastus2/keda/store-gateway-scaledobject.yaml
```

### Option B — apply the whole tree

```bash
kubectl apply -f manifests/aks-prod-eastus2/
```

Apply order is intentional — file numbering ensures `Namespace` and
`PriorityClass` land before anything that references them.

## Prerequisites (per cluster)

- KEDA v2.16+ installed in `keda/` namespace (e.g. `kedacore/keda` chart).
- An **external** Prometheus reachable at the URL baked into the
  ScaledObjects (default: `http://kube-prometheus-stack-prometheus.monitoring.svc.cluster.local:9090`).
  The triggers query container metrics from cAdvisor + kube-state-metrics —
  any kube-prometheus-stack instance works.
- For the Istio + NetworkPolicy + ESO bundles: cert-manager, External
  Secrets Operator, and an Istio sidecar control plane (1.24+).

> **Don't query Mimir for your own autoscaling metrics** — feedback loop.
> See [ARCHITECTURE-AUTOSCALING.md](../ARCHITECTURE-AUTOSCALING.md) for the
> full rationale.

## Re-rendering for a new cluster

The committed tree is for `aks-prod-eastus2`. To produce one for another
cluster overlay (e.g. `aks-prod-westeurope`):

```bash
scripts/render-manifests.sh aks-prod-westeurope
# writes manifests/aks-prod-westeurope/
```

Requires `helm` and `yq` (mikefarah/yq v4+) on PATH. The script:

1. Runs `helm dependency update`.
2. Runs `helm template` with the cluster overlay.
3. Filters to resources labelled `app.kubernetes.io/part-of: mimir-platform`
   (drops the upstream mimir-distributed sub-chart's output, which you
   already get from the chart itself).
4. Splits per resource and routes by Kind into the subdirectory layout
   above.

## Differences from `helm template` output

The committed tree is **manually rendered** for the AKS prod cluster — no
Helm runtime needed. It's deterministic byte-for-byte across versions, with
inline comments explaining each block. The render script is provided for
new overlays / chart bumps, but you should never need to run it just to
consume what's here.

## Validation

```bash
# Verify YAML is well-formed:
kubectl apply --dry-run=client --validate=true \
  -R -f manifests/aks-prod-eastus2/

# Or with kubeconform:
find manifests/aks-prod-eastus2 -name '*.yaml' \
  | xargs -I{} kubeconform -strict -summary -skip CustomResourceDefinition {}
```
