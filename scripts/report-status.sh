#!/usr/bin/env bash
set -euo pipefail

# Print a live status report of the GKE cluster, llm-d workloads, and test suite results
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="${NAMESPACE:-llm-d-cpu-lab}"
RESULTS_DIR="${1:-${ARTIFACTS_DIR:-${ROOT_DIR}/artifacts/test-results/audit-2026-10-22}}"

echo "=================================================================="
echo "  llm-d CPU-Only GKE Lab Status Report"
echo "=================================================================="

if [[ -d "${ROOT_DIR}/infra/terraform" ]]; then
  echo "--- Terraform Outputs ---"
  terraform -chdir="${ROOT_DIR}/infra/terraform" output || true
  echo ""
fi

echo "--- GKE Nodes ---"
kubectl get nodes -o wide || true
echo ""

echo "--- Namespace (${NAMESPACE}) Resources ---"
kubectl get pods,svc,deploy,inferencepool,inferenceobjective,podmonitoring -n "${NAMESPACE}" -o wide || true
echo ""

echo "--- Test Matrix Status (${RESULTS_DIR}) ---"
python3 - <<'PY' "${RESULTS_DIR}"
import glob
import json
import os
import sys

results_dir = sys.argv[1]
files = sorted(glob.glob(os.path.join(results_dir, "T*.json")))
print(f"{'Test ID':<8} {'Status':<15} {'Exec':<8} {'Capability':<15} {'File':<40}")
print("-" * 90)
for f in files:
    try:
        with open(f) as fp:
            data = json.load(fp)
        tid = data.get("test_id", os.path.basename(f).split("-")[0])
        status = data.get("status", "UNKNOWN")
        exec_st = data.get("execution_status", "PASS")
        cap_st = data.get("capability_status", status)
        print(f"{tid:<8} {status:<15} {exec_st:<8} {cap_st:<15} {os.path.basename(f):<40}")
    except Exception as exc:
        print(f"{os.path.basename(f):<8} {'ERROR':<15} {exc}")
PY
echo "=================================================================="
