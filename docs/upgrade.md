# Upgrade playbook

Minor-version bumps (2.15.x → 2.15.y):
1. Bump `mimir.image.tag` in `charts/mimir-platform/values.yaml`.
2. Update `Chart.yaml` `appVersion` to match.
3. Open PR — CI runs `helm template` + `kubeconform` + smoke tests against AKS dev.
4. On merge, rollout-operator coordinates the StatefulSet roll:
   - ingester: 25% maxUnavailable per zone
   - store-gateway: 25% maxUnavailable per zone
   - compactor: one pod at a time (singleton)

Major upgrades (2.x → 3.x):
- Schedule a maintenance window.
- Snapshot the blocks container before starting.
- Validate the migration guide for any schema changes.
- Consider running 3.x alongside 2.x read-only for a soak period.
