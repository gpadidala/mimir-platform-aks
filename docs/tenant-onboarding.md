# Tenant onboarding

1. Pick a tenant ID (lowercase, `[a-z0-9-]{3,40}`).
2. Add defaults to `charts/mimir-platform/templates/runtime-overrides.yaml` or
   to the per-cluster overlay under `overrides.<tenant-id>:`. Hot-reload —
   no pod restart.
3. Issue the tenant a scoped credential (Key Vault secret + mapped SA) via
   the External Secrets overlay.
4. Annotate workload pods with
   `mimir.grafana.com/tenant: "<tenant-id>"` so Alloy stamps `__tenant_id__`.
5. Run `scripts/smoke-test.sh TENANT=<tenant-id> <cluster>` to confirm push/query.

Limits you should set explicitly per tenant:
- `ingestion_rate` / `ingestion_burst_size`
- `max_global_series_per_user`
- `max_global_series_per_metric`
- `compactor_blocks_retention_period`
- `max_fetched_chunk_bytes_per_query` for tenants with big query patterns
