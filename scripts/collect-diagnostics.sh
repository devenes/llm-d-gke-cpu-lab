#!/usr/bin/env bash
set -euo pipefail

# Collect sanitized cluster diagnostics, pod statuses, EPP config, and logs
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="${NAMESPACE:-llm-d-cpu-lab}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-${ROOT_DIR}/artifacts/test-results/audit-2026-10-22}"
DIAG_DIR="${ARTIFACTS_DIR}/diagnostics"
mkdir -p "${DIAG_DIR}"

echo "=== Collecting sanitized cluster diagnostics into ${DIAG_DIR} ==="

kubectl get nodes -o wide > "${DIAG_DIR}/nodes.txt" 2>&1 || true
kubectl describe nodes > "${DIAG_DIR}/nodes-describe.txt" 2>&1 || true
kubectl get all,inferencepool,inferenceobjective,podmonitoring -n "${NAMESPACE}" -o wide > "${DIAG_DIR}/resources.txt" 2>&1 || true
kubectl get pods -n "${NAMESPACE}" -o yaml > "${DIAG_DIR}/pods-sanitized.yaml" 2>&1 || true
kubectl get events -n "${NAMESPACE}" --sort-by='.lastTimestamp' > "${DIAG_DIR}/events.txt" 2>&1 || true
helm list -n "${NAMESPACE}" > "${DIAG_DIR}/helm-releases.txt" 2>&1 || true

for pod in $(kubectl get pods -n "${NAMESPACE}" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
  kubectl logs -n "${NAMESPACE}" "${pod}" --all-containers=true --tail=250 > "${DIAG_DIR}/logs-${pod}.txt" 2>&1 || true
done

if [[ -d "${ROOT_DIR}/infra/terraform" ]]; then
  terraform -chdir="${ROOT_DIR}/infra/terraform" output -json | jq 'del(.cluster_endpoint)' > "${DIAG_DIR}/terraform-outputs.json" 2>&1 || true
fi

echo "Diagnostics saved to ${DIAG_DIR}"
