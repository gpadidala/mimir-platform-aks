# On-call quick reference

- Dashboards: Grafana → **Mimir — Operational**, **— SLO**, **— Tenant Usage**.
- First line: the `runbook_url` annotation on the firing alert.
- Escalation path (sev 1): page primary → page platform lead → page storage SRE.
- Merge freeze is triggered automatically when `MimirErrorBudgetBurnFast`
  fires for >30m (CI blocks non-critical PRs via the `slo-burn` check).
