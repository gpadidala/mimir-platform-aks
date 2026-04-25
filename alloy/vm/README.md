# Alloy on VMs

For non-Kubernetes workloads (Windows + Linux VMs) that remote_write to Mimir.

Install Alloy as a system service and point `prometheus.remote_write` at the
cluster's Mimir gateway hostname (e.g. `https://mimir-write.eastus2.mimir.internal/api/v1/push`).

Each VM sets its own `cluster` external label, and the service account Alloy
uses at the edge is whitelisted by the `istio.authorizationPolicy.writeAllowedSAs`
list (see `charts/mimir-platform/values.yaml`).

A canonical example config lives in the parent Alloy DaemonSet at
[../k8s/config.alloy](../k8s/config.alloy). Adapt it for host-level
discovery: swap `discovery.kubernetes` for `discovery.file` + node-exporter
targets, `discovery.consul`, or direct static_configs.
