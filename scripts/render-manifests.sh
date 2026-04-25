#!/usr/bin/env bash
# ============================================================================
#  render-manifests.sh — re-render the per-cluster manifests/ tree from the
#  Helm chart for any overlay. Useful when:
#    - bumping chart version
#    - tweaking values
#    - adding a new cluster
#
#  Usage:
#    scripts/render-manifests.sh aks-prod-eastus2
#    scripts/render-manifests.sh aks-prod-westeurope
#
#  Output: manifests/<cluster>/<resource>.yaml — split per template.
#  Re-renders the chart-OWNED manifests only (KEDA, Istio, NetworkPolicy,
#  ConfigMaps, ESO, dashboards, rules). The mimir-distributed dependency's
#  rendered output is omitted intentionally — it's already shipped by the
#  upstream chart.
# ============================================================================
set -euo pipefail

CLUSTER="${1:-}"
if [[ -z "${CLUSTER}" ]]; then
  echo "usage: $0 <cluster-name>" >&2
  exit 2
fi

OVERLAY="clusters/${CLUSTER}/values.yaml"
[[ -f "${OVERLAY}" ]] || { echo "overlay not found: ${OVERLAY}" >&2; exit 1; }

OUT="manifests/${CLUSTER}"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

log() { printf "\033[1;34m[render]\033[0m %s\n" "$*"; }

command -v helm >/dev/null || { echo "helm not on PATH" >&2; exit 1; }
command -v yq   >/dev/null || { echo "yq (mikefarah/yq v4+) not on PATH" >&2; exit 1; }

log "helm dependency update charts/mimir-platform"
helm dependency update charts/mimir-platform >/dev/null

log "rendering chart with overlay ${OVERLAY}"
helm template mimir charts/mimir-platform \
  -f charts/mimir-platform/values.yaml \
  -f "${OVERLAY}" \
  --include-crds \
  > "${TMP}/all.yaml"

log "splitting per resource into ${OUT}"
mkdir -p "${OUT}"/{keda,istio,networkpolicy,rules,dashboards,externalsecrets,alloy}

# Filter out mimir-distributed sub-chart resources (we only want our own).
# The upstream chart prefixes every resource with the release `mimir-` and
# uses the `app.kubernetes.io/name: mimir` label; ours uses
# `mimir-platform`. We split on document boundaries and route by name/kind.
yq eval-all '. as $doc ireduce ([]; . + [$doc]) | .[]' "${TMP}/all.yaml" \
  | yq eval-all 'select(.metadata.labels."app.kubernetes.io/part-of" == "mimir-platform")' - \
  > "${TMP}/ours.yaml"

# Per-document split.
csplit -f "${TMP}/doc-" -b "%04d.yaml" "${TMP}/ours.yaml" '/^---$/' '{*}' >/dev/null 2>&1 || true

for f in "${TMP}"/doc-*.yaml; do
  [[ -s "${f}" ]] || continue
  KIND=$(yq '.kind' "${f}" 2>/dev/null || true)
  NAME=$(yq '.metadata.name' "${f}" 2>/dev/null || true)
  [[ -z "${KIND}" || "${KIND}" == "null" ]] && continue

  case "${KIND}" in
    Namespace|PriorityClass)
      cp "${f}" "${OUT}/$(printf '%02d-%s.yaml' 0 "${NAME}")"
      ;;
    ScaledObject)             cp "${f}" "${OUT}/keda/${NAME}.yaml" ;;
    Gateway|VirtualService|DestinationRule|PeerAuthentication|AuthorizationPolicy)
                              cp "${f}" "${OUT}/istio/${NAME}.yaml" ;;
    NetworkPolicy)            cp "${f}" "${OUT}/networkpolicy/${NAME}.yaml" ;;
    PrometheusRule)           cp "${f}" "${OUT}/rules/${NAME}.yaml" ;;
    ExternalSecret|ClusterSecretStore)
                              cp "${f}" "${OUT}/externalsecrets/${NAME}.yaml" ;;
    ConfigMap)
      LABELS=$(yq '.metadata.labels' "${f}")
      if echo "${LABELS}" | grep -q 'grafana_dashboard'; then
        cp "${f}" "${OUT}/dashboards/${NAME}.yaml"
      elif [[ "${NAME}" == "alloy-k8s-config" ]]; then
        cp "${f}" "${OUT}/alloy/${NAME}.yaml"
      else
        cp "${f}" "${OUT}/${NAME}.yaml"
      fi
      ;;
    *)
      cp "${f}" "${OUT}/${KIND}-${NAME}.yaml"
      ;;
  esac
done

log "wrote $(find ${OUT} -name '*.yaml' | wc -l | tr -d ' ') files"
ls -1 "${OUT}"
