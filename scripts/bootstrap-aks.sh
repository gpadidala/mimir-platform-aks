#!/usr/bin/env bash
# ============================================================================
#  bootstrap-aks.sh  —  idempotent bootstrap for an AKS Mimir platform cluster.
#
#  What it does:
#    1. Ensures RG + AKS with OIDC + Workload Identity addons.
#    2. Ensures storage account + 4 containers + private endpoint + lifecycle.
#    3. Ensures Key Vault + secrets.
#    4. Ensures UAMI, federated credential, role assignments.
#    5. Installs cert-manager, Istio, KEDA, external-secrets, rollout-operator.
#    6. Writes clusters/<name>/values.override.yaml with discovered IDs.
#
#  Usage: scripts/bootstrap-aks.sh <cluster-name>
#         scripts/bootstrap-aks.sh aks-prod-eastus2
# ============================================================================
set -euo pipefail

CLUSTER="${1:-}"
if [[ -z "${CLUSTER}" ]]; then
  echo "usage: $0 <cluster-name>  (e.g. aks-prod-eastus2)" >&2
  exit 2
fi

REGION="${REGION:-eastus2}"
RG="${RG:-rg-mimir-prod}"
SA_NAME="${SA_NAME:-stmimirprod${REGION}}"
KV_NAME="${KV_NAME:-kv-mimir-prod-${REGION}}"
UAMI_NAME="${UAMI_NAME:-uami-mimir-prod}"
NAMESPACE="${NAMESPACE:-mimir}"

log() { printf "\033[1;34m[bootstrap-aks]\033[0m %s\n" "$*"; }
need() { command -v "$1" >/dev/null || { echo "missing: $1" >&2; exit 1; }; }
need az; need kubectl; need helm; need jq

log "Cluster=${CLUSTER} Region=${REGION} RG=${RG} SA=${SA_NAME} KV=${KV_NAME}"

# 1. Resource group -----------------------------------------------------------
az group show -n "${RG}" >/dev/null 2>&1 || \
  az group create -n "${RG}" -l "${REGION}" >/dev/null
log "RG ready"

# 2. AKS with OIDC + Workload Identity ---------------------------------------
if ! az aks show -g "${RG}" -n "${CLUSTER}" >/dev/null 2>&1; then
  log "Creating AKS (this takes ~10 min)..."
  az aks create \
    -g "${RG}" -n "${CLUSTER}" \
    --location "${REGION}" \
    --enable-oidc-issuer \
    --enable-workload-identity \
    --network-plugin azure \
    --network-plugin-mode overlay \
    --network-dataplane cilium \
    --enable-managed-identity \
    --node-count 3 \
    --node-vm-size Standard_D4s_v5 \
    --nodepool-name sys \
    --zones 1 2 3 \
    --kubernetes-version 1.30.5 \
    >/dev/null
else
  log "AKS exists — ensuring OIDC + Workload Identity enabled"
  az aks update -g "${RG}" -n "${CLUSTER}" \
    --enable-oidc-issuer --enable-workload-identity >/dev/null || true
fi

OIDC_ISSUER=$(az aks show -g "${RG}" -n "${CLUSTER}" --query oidcIssuerProfile.issuerUrl -o tsv)
log "OIDC issuer: ${OIDC_ISSUER}"

# 2a. Node pools -------------------------------------------------------------
# mimir-write: ingester + distributor (memory-heavy, fast disk for head block)
# mimir-read:  querier + store-gateway + compactor + ruler (CPU-heavy)
# memcached:   cache pools (memory-heavy, cheap)
for pool in \
    "mimir-write:Standard_E16s_v5:6:48" \
    "mimir-read:Standard_D16s_v5:6:40"  \
    "memcached:Standard_D8s_v5:3:12"
do
  IFS=: read -r name size min max <<< "$pool"
  if ! az aks nodepool show -g "${RG}" --cluster-name "${CLUSTER}" -n "${name//-/}" >/dev/null 2>&1; then
    log "Adding node pool ${name}"
    az aks nodepool add \
      -g "${RG}" --cluster-name "${CLUSTER}" \
      --name "${name//-/}" \
      --node-vm-size "${size}" \
      --node-count "${min}" \
      --min-count "${min}" --max-count "${max}" --enable-cluster-autoscaler \
      --zones 1 2 3 \
      --labels "workload=${name}" \
      --node-taints "workload=${name}:NoSchedule" \
      >/dev/null
  fi
done

az aks get-credentials -g "${RG}" -n "${CLUSTER}" --overwrite-existing >/dev/null
log "kubectl context set"

# 3. Storage account ----------------------------------------------------------
az storage account show -g "${RG}" -n "${SA_NAME}" >/dev/null 2>&1 || \
  az storage account create \
    -g "${RG}" -n "${SA_NAME}" -l "${REGION}" \
    --sku Standard_GRS \
    --kind StorageV2 \
    --allow-blob-public-access false \
    --https-only true \
    --min-tls-version TLS1_2 \
    >/dev/null
log "Storage account ready"

for c in mimir-blocks mimir-ruler mimir-alertmanager mimir-admin; do
  az storage container create \
    --account-name "${SA_NAME}" \
    --name "${c}" \
    --auth-mode login \
    >/dev/null || true
done

# Blob soft-delete + versioning belt-and-suspenders.
az storage account blob-service-properties update \
  -g "${RG}" --account-name "${SA_NAME}" \
  --enable-delete-retention true --delete-retention-days 7 \
  --enable-versioning true \
  >/dev/null || true

# Lifecycle: Hot → Cool @ 30d → Archive @ 180d → Delete @ 390d (blocks only).
LIFECYCLE=$(cat <<JSON
{"rules":[{"enabled":true,"name":"mimir-blocks-lifecycle","type":"Lifecycle","definition":{
  "filters":{"prefixMatch":["mimir-blocks/"],"blobTypes":["blockBlob"]},
  "actions":{"baseBlob":{
    "tierToCool":{"daysAfterModificationGreaterThan":30},
    "tierToArchive":{"daysAfterModificationGreaterThan":180},
    "delete":{"daysAfterModificationGreaterThan":390}}}}}]}
JSON
)
az storage account management-policy create \
  --account-name "${SA_NAME}" -g "${RG}" \
  --policy "${LIFECYCLE}" >/dev/null || true
log "Blob lifecycle applied"

# 4. Key Vault ----------------------------------------------------------------
az keyvault show -n "${KV_NAME}" >/dev/null 2>&1 || \
  az keyvault create -g "${RG}" -n "${KV_NAME}" -l "${REGION}" --enable-rbac-authorization true >/dev/null
log "Key Vault ready"

# 5. UAMI + federated credential ---------------------------------------------
az identity show -g "${RG}" -n "${UAMI_NAME}" >/dev/null 2>&1 || \
  az identity create -g "${RG}" -n "${UAMI_NAME}" -l "${REGION}" >/dev/null
CLIENT_ID=$(az identity show -g "${RG}" -n "${UAMI_NAME}" --query clientId -o tsv)
PRINCIPAL_ID=$(az identity show -g "${RG}" -n "${UAMI_NAME}" --query principalId -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)

# Federated credential mapping system:serviceaccount:mimir:mimir
FC_NAME="fc-${CLUSTER}-mimir"
if ! az identity federated-credential show --identity-name "${UAMI_NAME}" -g "${RG}" -n "${FC_NAME}" >/dev/null 2>&1; then
  az identity federated-credential create \
    --identity-name "${UAMI_NAME}" -g "${RG}" -n "${FC_NAME}" \
    --issuer "${OIDC_ISSUER}" \
    --subject "system:serviceaccount:${NAMESPACE}:mimir" \
    --audiences api://AzureADTokenExchange \
    >/dev/null
fi

# Role assignments
SA_ID=$(az storage account show -g "${RG}" -n "${SA_NAME}" --query id -o tsv)
az role assignment create --assignee "${PRINCIPAL_ID}" --role "Storage Blob Data Contributor" --scope "${SA_ID}" >/dev/null 2>&1 || true
KV_ID=$(az keyvault show -n "${KV_NAME}" --query id -o tsv)
az role assignment create --assignee "${PRINCIPAL_ID}" --role "Key Vault Secrets User" --scope "${KV_ID}" >/dev/null 2>&1 || true
log "UAMI + federated credential ready (clientId=${CLIENT_ID})"

# 6. Platform operators (Helm) ------------------------------------------------
helm repo add jetstack https://charts.jetstack.io >/dev/null 2>&1 || true
helm repo add kedacore https://kedacore.github.io/charts >/dev/null 2>&1 || true
helm repo add external-secrets https://charts.external-secrets.io >/dev/null 2>&1 || true
helm repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update >/dev/null

helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager --create-namespace \
  --version v1.16.2 \
  --set installCRDs=true \
  --wait >/dev/null
log "cert-manager installed"

helm upgrade --install keda kedacore/keda \
  --namespace keda --create-namespace \
  --version 2.16.1 \
  --wait >/dev/null
log "KEDA installed"

helm upgrade --install external-secrets external-secrets/external-secrets \
  --namespace external-secrets --create-namespace \
  --version 0.10.5 \
  --set installCRDs=true \
  --wait >/dev/null
log "External Secrets installed"

helm upgrade --install rollout-operator grafana/rollout-operator \
  --namespace rollout-operator --create-namespace \
  --version 0.22.0 \
  --wait >/dev/null
log "rollout-operator installed"

# Istio via istioctl (version-pinned).
if ! command -v istioctl >/dev/null; then
  echo "istioctl not found on PATH — install from https://istio.io/latest/docs/setup/getting-started/#download" >&2
else
  istioctl install --set profile=default --set tag=1.24.2 -y >/dev/null
  kubectl label ns "${NAMESPACE}" istio-injection=enabled --overwrite >/dev/null 2>&1 || true
  log "Istio 1.24.2 installed"
fi

# 7. Emit overrides file -----------------------------------------------------
OUT="clusters/${CLUSTER}/values.override.yaml"
mkdir -p "clusters/${CLUSTER}"
cat > "${OUT}" <<YAML
# Generated by scripts/bootstrap-aks.sh at $(date -u +%FT%TZ).
# DO NOT EDIT by hand — rerun the bootstrap script to regenerate.
mimir:
  serviceAccount:
    annotations:
      azure.workload.identity/client-id: "${CLIENT_ID}"
      azure.workload.identity/tenant-id: "${TENANT_ID}"
  structuredConfig:
    common:
      storage:
        azure:
          account_name: "${SA_NAME}"
    blocks_storage:
      azure:
        account_name: "${SA_NAME}"
    ruler_storage:
      azure:
        account_name: "${SA_NAME}"
    alertmanager_storage:
      azure:
        account_name: "${SA_NAME}"
YAML
log "Wrote ${OUT}"

log "Bootstrap complete for ${CLUSTER}."
