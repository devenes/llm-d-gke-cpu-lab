#!/usr/bin/env bash
# Format, validate, plan, verify CPU-only constraints, and apply Terraform infrastructure.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TF_DIR="${REPO_ROOT}/infra/terraform"

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || echo "your-gcp-project-id")}"
REGION="${REGION:-us-west4}"
ZONE="${ZONE:-us-west4-a}"
DEPLOYMENT_PROFILE="${DEPLOYMENT_PROFILE:-experimental-small}"

echo "[infra] Provisioning GCP infrastructure via Terraform (profile=${DEPLOYMENT_PROFILE})..."
cd "${TF_DIR}"

terraform fmt -check
terraform init -upgrade=false
terraform validate

terraform plan \
  -var="project_id=${PROJECT_ID}" \
  -var="region=${REGION}" \
  -var="zone=${ZONE}" \
  -var="deployment_profile=${DEPLOYMENT_PROFILE}" \
  -out=tfplan

# Verify plan JSON contains zero GPU or TPU accelerator resources
PLAN_JSON="$(terraform show -json tfplan)"
ACCEL_IN_PLAN="$(echo "${PLAN_JSON}" | jq '[.planned_values.root_module.resources[]? | select(.type == "google_container_node_pool") | .values.node_config[]?.guest_accelerator // [] | length] | add // 0')"
if [ "${ACCEL_IN_PLAN}" -ne 0 ]; then
  echo "[infra] ERROR: Terraform plan contains ${ACCEL_IN_PLAN} guest_accelerator entries! Aborting." >&2
  exit 1
fi

terraform apply -auto-approve tfplan
rm -f tfplan

echo "[infra] Terraform apply completed successfully."
