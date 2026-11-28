#!/usr/bin/env bash
set -euo pipefail

# Verified teardown script for llm-d CPU-only GKE lab.
# NOTE: By default, pass --confirm to execute destructive teardown, or --dry-run to preview.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="${NAMESPACE:-llm-d-cpu-lab}"
TF_DIR="${ROOT_DIR}/infra/terraform"
MODE="${1:---dry-run}"

if [[ "${MODE}" == "--dry-run" ]]; then
  echo "=== [DRY-RUN] Teardown Plan for llm-d-gke-cpu-lab ==="
  echo "1. Uninstall Helm release: helm uninstall llm-d-router -n ${NAMESPACE}"
  echo "2. Delete model-server overlay: kubectl delete -k ${ROOT_DIR}/deploy/model-server/overlays/experimental-small --ignore-not-found"
  echo "3. Delete namespace: kubectl delete namespace ${NAMESPACE} --ignore-not-found"
  echo "4. Destroy Terraform infrastructure: terraform -chdir=${TF_DIR} destroy -auto-approve"
  echo ""
  echo "Validating Terraform destroy plan (non-destructive preview):"
  terraform -chdir="${TF_DIR}" plan -destroy -lock=false
  echo ""
  echo "To execute actual teardown later, run: ./scripts/teardown.sh --confirm"
  exit 0
fi

if [[ "${MODE}" != "--confirm" ]]; then
  echo "Usage: $0 [--dry-run | --confirm]"
  exit 1
fi

echo "=== [CONFIRM] Tearing down Kubernetes workloads in ${NAMESPACE} ==="
helm uninstall llm-d-router -n "${NAMESPACE}" || true
kubectl delete -k "${ROOT_DIR}/deploy/model-server/overlays/experimental-small" --ignore-not-found || true
kubectl delete namespace "${NAMESPACE}" --ignore-not-found || true

echo "=== [CONFIRM] Destroying Terraform infrastructure in ${TF_DIR} ==="
terraform -chdir="${TF_DIR}" destroy -auto-approve

echo "=== Teardown Complete ==="
