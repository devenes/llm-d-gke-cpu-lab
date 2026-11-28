#!/usr/bin/env bash
# T00 — Infrastructure and local environment preflight verification.
# Verifies tools, GCP authentication, project access, enabled GCP APIs,
# CPU-only constraints, cluster/node-pool topology, and Kubernetes credentials.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "${REPO_ROOT}/deploy/llm-d/versions.env"

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || echo "your-gcp-project-id")}"
REGION="${REGION:-us-west4}"
ZONE="${ZONE:-us-west4-a}"
CLUSTER_NAME="${CLUSTER_NAME:-llm-d-cpu-lab}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-${REPO_ROOT}/artifacts/test-results/audit-2026-10-22}"
mkdir -p "${ARTIFACTS_DIR}"

echo "[T00] Starting preflight checks for project=${PROJECT_ID}, cluster=${CLUSTER_NAME} (${ZONE}), output=${ARTIFACTS_DIR}..."

MISSING_TOOLS=0
for tool in gcloud terraform kubectl helm git python3 jq curl; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "[T00] ERROR: Required tool '${tool}' not found in PATH" >&2
    MISSING_TOOLS=1
  fi
done
if [ "${MISSING_TOOLS}" -ne 0 ]; then
  exit 1
fi

ACTIVE_ACCOUNT="$(gcloud auth list --filter="status:ACTIVE" --format="value(account)" --project="${PROJECT_ID}" | head -n 1)"
if [ -z "${ACTIVE_ACCOUNT}" ]; then
  echo "[T00] ERROR: No active gcloud account authenticated." >&2
  exit 1
fi

PROJECT_STATE="$(gcloud projects describe "${PROJECT_ID}" --format="value(lifecycleState)")"
if [ "${PROJECT_STATE}" != "ACTIVE" ]; then
  echo "[T00] ERROR: Project ${PROJECT_ID} is not ACTIVE (state=${PROJECT_STATE})." >&2
  exit 1
fi

# Verify required GCP APIs are enabled
ENABLED_APIS_JSON="$(gcloud services list --enabled --project="${PROJECT_ID}" --format="json(config.name)")"
REQUIRED_APIS=("compute.googleapis.com" "container.googleapis.com" "monitoring.googleapis.com" "logging.googleapis.com" "iam.googleapis.com" "cloudquotas.googleapis.com")
MISSING_APIS=()
for api in "${REQUIRED_APIS[@]}"; do
  if ! echo "${ENABLED_APIS_JSON}" | jq -e --arg a "${api}" '.[] | select(.config.name == $a)' >/dev/null 2>&1; then
    MISSING_APIS+=("${api}")
  fi
done

# Verify no GPU/TPU references in Terraform or Kubernetes manifests
ACCEL_HITS="$(grep -rnE --exclude-dir=.terraform --exclude="*.tfstate*" --exclude="README.md" \
  "nvidia\.com/gpu|cloud\.google\.com/gke-accelerator|google\.com/tpu|guest_accelerator" \
  "${REPO_ROOT}/infra/terraform" "${REPO_ROOT}/deploy" 2>/dev/null || true)"
if [ -n "${ACCEL_HITS}" ]; then
  echo "[T00] ERROR: Found prohibited accelerator references in infra/deploy:" >&2
  echo "${ACCEL_HITS}" >&2
  exit 1
fi

CLUSTER_STATUS="NOT_CREATED"
CLUSTER_VERSION="unknown"
ACCELERATOR_COUNT=0
NODE_COUNT=0
NODE_SUMMARY="[]"
NODE_POOLS_SUMMARY="[]"

if gcloud container clusters describe "${CLUSTER_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  CLUSTER_JSON="$(gcloud container clusters describe "${CLUSTER_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" --format=json)"
  CLUSTER_STATUS="$(echo "${CLUSTER_JSON}" | jq -r '.status')"
  CLUSTER_VERSION="$(echo "${CLUSTER_JSON}" | jq -r '.currentMasterVersion')"
  ACCELERATOR_COUNT="$(echo "${CLUSTER_JSON}" | jq '[.nodePools[].config.accelerators // [] | length] | add // 0')"
  NODE_POOLS_SUMMARY="$(echo "${CLUSTER_JSON}" | jq '[.nodePools[] | {
    name: .name,
    status: .status,
    machine_type: .config.machineType,
    disk_type: .config.diskType,
    disk_size_gb: .config.diskSizeGb,
    initial_node_count: .initialNodeCount,
    autoscaling_enabled: (.autoscaling.enabled // false),
    service_account: .config.serviceAccount,
    accelerators: (.config.accelerators // [])
  }]')"

  if [ "${ACCELERATOR_COUNT}" -ne 0 ]; then
    echo "[T00] ERROR: Cluster has ${ACCELERATOR_COUNT} accelerator configurations attached!" >&2
    exit 1
  fi

  if kubectl get nodes >/dev/null 2>&1; then
    NODES_JSON="$(kubectl get nodes -o json)"
    NODE_COUNT="$(echo "${NODES_JSON}" | jq '.items | length')"
    NODE_SUMMARY="$(echo "${NODES_JSON}" | jq '[.items[] | {
      name: .metadata.name,
      instance_type: .metadata.labels["node.kubernetes.io/instance-type"],
      role: .metadata.labels["role"],
      cpu_capacity: .status.capacity.cpu,
      cpu_allocatable: .status.allocatable.cpu,
      memory_allocatable: .status.allocatable.memory,
      gpu_capacity: (.status.capacity["nvidia.com/gpu"] // "0"),
      tpu_capacity: (.status.capacity["google.com/tpu"] // "0")
    }]')"
  fi
fi

PASS_STATUS="PASS"
if [ "${CLUSTER_STATUS}" != "RUNNING" ] || [ "${NODE_COUNT}" -lt 2 ] || [ "${#MISSING_APIS[@]}" -ne 0 ]; then
  PASS_STATUS="FAIL"
fi

jq -n \
  --arg ts "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" \
  --arg test_id "T00" \
  --arg status "${PASS_STATUS}" \
  --arg exec_status "PASS" \
  --arg cap_status "${PASS_STATUS}" \
  --arg project "${PROJECT_ID}" \
  --arg region "${REGION}" \
  --arg zone "${ZONE}" \
  --arg cluster "${CLUSTER_NAME}" \
  --arg cluster_status "${CLUSTER_STATUS}" \
  --arg cluster_version "${CLUSTER_VERSION}" \
  --arg profile "${DEPLOYMENT_PROFILE}" \
  --arg model "${MODEL}" \
  --arg llmd_version "${LLM_D_GIT_TAG}" \
  --arg llmd_commit "${LLM_D_GIT_COMMIT}" \
  --arg router_chart "${ROUTER_CHART_VERSION}" \
  --arg gaie_version "${GAIE_VERSION}" \
  --arg vllm_image "${VLLM_CPU_IMAGE}" \
  --argjson accel_count "${ACCELERATOR_COUNT}" \
  --argjson node_count "${NODE_COUNT}" \
  --argjson node_pools "${NODE_POOLS_SUMMARY}" \
  --argjson nodes "${NODE_SUMMARY}" \
  --argjson missing_apis "$(printf '%s\n' "${MISSING_APIS[@]:-}" | jq -R . | jq -s 'map(select(length > 0))')" \
  '{
    test_id: $test_id,
    test_name: "Infrastructure Preflight & CPU-Only Verification",
    timestamp: $ts,
    status: $status,
    execution_status: $exec_status,
    capability_status: $cap_status,
    profile: $profile,
    project_id: $project,
    region: $region,
    zone: $zone,
    cluster_name: $cluster,
    cluster_status: $cluster_status,
    cluster_version: $cluster_version,
    missing_required_apis: $missing_apis,
    software_versions: {
      llm_d_tag: $llmd_version,
      llm_d_commit: $llmd_commit,
      router_chart_version: $router_chart,
      gaie_version: $gaie_version,
      vllm_cpu_image: $vllm_image,
      model: $model
    },
    accelerator_count: $accel_count,
    node_pools: $node_pools,
    node_count: $node_count,
    nodes: $nodes
  }' > "${ARTIFACTS_DIR}/T00-preflight.json"

echo "[T00] Preflight completed with status=${PASS_STATUS}. Saved to ${ARTIFACTS_DIR}/T00-preflight.json"
