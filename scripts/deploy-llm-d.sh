#!/usr/bin/env bash
# Deploy GAIE CRDs, llm-d Router/EPP (Standalone Mode), and vLLM CPU Model Server.
# Supports ROUTER_MODE=optimized-baseline (default) | precise-prefix-cache | flow-control
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "${REPO_ROOT}/deploy/llm-d/versions.env"

ROUTER_MODE="${ROUTER_MODE:-optimized-baseline}"
REPLICAS="${REPLICAS:-2}"

echo "[deploy] Deploying llm-d CPU stack (profile=${DEPLOYMENT_PROFILE}, router_mode=${ROUTER_MODE}, model=${MODEL})..."

# 1. Create namespace
kubectl apply -f "${REPO_ROOT}/deploy/namespaces/namespace.yaml"

# 2. Install Gateway API Inference Extension (GAIE) CRDs & llm-d Router CRDs (InferenceObjective)
echo "[deploy] Applying GAIE CRDs (${GAIE_VERSION}) and llm-d Router CRDs (${ROUTER_RELEASE_VERSION})..."
kubectl apply -f "${GAIE_CRD_URL}"
kubectl apply -f "${ROUTER_CRD_URL}"

# 3. Create or update llm-d-hf-token Secret safely (never logs secret value)
if [ -n "${HF_TOKEN:-}" ]; then
  echo "[deploy] Creating llm-d-hf-token Secret from environment (value redacted)..."
  kubectl create secret generic llm-d-hf-token \
    --from-literal="HF_TOKEN=${HF_TOKEN}" \
    --namespace "${NAMESPACE}" \
    --dry-run=client -o yaml | kubectl apply -f -
else
  echo "[deploy] No HF_TOKEN set; creating empty placeholder llm-d-hf-token Secret for ungated model (${MODEL})..."
  kubectl create secret generic llm-d-hf-token \
    --from-literal="HF_TOKEN=" \
    --namespace "${NAMESPACE}" \
    --dry-run=client -o yaml | kubectl apply -f -
fi

# 4. Apply metrics reader RBAC and InferenceObjectives
kubectl apply -f "${REPO_ROOT}/deploy/llm-d/rbac-metrics-reader.yaml"
kubectl apply -f "${REPO_ROOT}/deploy/llm-d/objectives.yaml"

# 5. Select Router Helm values file
case "${ROUTER_MODE}" in
  optimized-baseline)
    MODE_VALUES="${REPO_ROOT}/deploy/llm-d/router-values.yaml"
    ;;
  precise-prefix-cache)
    MODE_VALUES="${REPO_ROOT}/deploy/llm-d/precise-prefix-cache-values.yaml"
    ;;
  flow-control)
    MODE_VALUES="${REPO_ROOT}/deploy/llm-d/flow-control-values.yaml"
    ;;
  *)
    echo "[deploy] ERROR: Unsupported ROUTER_MODE=${ROUTER_MODE}" >&2
    exit 1
    ;;
esac

PROFILE_ROUTER_ARGS=()
if [ "${DEPLOYMENT_PROFILE}" = "experimental-small" ]; then
  PROFILE_ROUTER_ARGS=(-f "${REPO_ROOT}/deploy/llm-d/cpu-overlays/experimental-small-router.values.yaml")
fi

# 6. Install / upgrade llm-d Standalone Router via Helm
echo "[deploy] Installing/upgrading Helm release ${RELEASE_NAME} (${ROUTER_STANDALONE_CHART}:${ROUTER_CHART_VERSION})..."
helm upgrade --install "${RELEASE_NAME}" \
  "${ROUTER_STANDALONE_CHART}" \
  --version "${ROUTER_CHART_VERSION}" \
  --namespace "${NAMESPACE}" \
  -f "${REPO_ROOT}/deploy/llm-d/base.values.yaml" \
  -f "${REPO_ROOT}/deploy/llm-d/monitoring-gke.values.yaml" \
  -f "${MODE_VALUES}" \
  "${PROFILE_ROUTER_ARGS[@]}" \
  --wait --timeout 300s

# 7. Deploy vLLM CPU Model Server overlay via Kustomize
OVERLAY_DIR="${REPO_ROOT}/deploy/model-server/overlays/${DEPLOYMENT_PROFILE}"
echo "[deploy] Applying Kustomize model-server overlay: ${OVERLAY_DIR}..."
kubectl apply -n "${NAMESPACE}" -k "${OVERLAY_DIR}"

# 8. Adjust replica count if specified
DEPLOY_NAME="${DEPLOYMENT_PROFILE}-vllm-decode"
kubectl scale deployment "${DEPLOY_NAME}" -n "${NAMESPACE}" --replicas="${REPLICAS}"

# 9. Apply GMP PodMonitoring for vLLM model servers
kubectl apply -f "${REPO_ROOT}/deploy/monitoring/podmonitoring-vllm.yaml"

echo "[deploy] Waiting for Router (${RELEASE_NAME}-epp) and Model Server (${DEPLOY_NAME}) to become Ready..."
kubectl rollout status deployment/"${RELEASE_NAME}-epp" -n "${NAMESPACE}" --timeout=300s
kubectl rollout status deployment/"${DEPLOY_NAME}" -n "${NAMESPACE}" --timeout=900s

echo "[deploy] Deployment complete:"
kubectl get pods,svc,inferencepool,inferenceobjective,podmonitoring -n "${NAMESPACE}" -o wide
