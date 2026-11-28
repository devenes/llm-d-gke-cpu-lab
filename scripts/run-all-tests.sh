#!/usr/bin/env bash
set -euo pipefail

# Run full T00-T15 audited verification and benchmark suite
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="${NAMESPACE:-llm-d-cpu-lab}"
MODEL_NAME="${MODEL_NAME:-Qwen/Qwen2.5-0.5B-Instruct}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-${ROOT_DIR}/artifacts/test-results/audit-2026-10-22}"

echo "=== Step 1: Running T00-T15 Audited Verification & Benchmark Suite ==="
python3 "${ROOT_DIR}/scripts/benchmark_runner.py" \
  --namespace "${NAMESPACE}" \
  --model "${MODEL_NAME}" \
  --output-dir "${ARTIFACTS_DIR}" \
  --tests T00 T01 T02 T03 T04 T05 T06 T07 T08 T09 T10 T11 T12 T13 T14 T15

echo "=== Step 2: Collecting Cluster & Observability Diagnostics ==="
ARTIFACTS_DIR="${ARTIFACTS_DIR}" "${ROOT_DIR}/scripts/collect-diagnostics.sh"

echo "=== Full Audited Test Suite Completed (${ARTIFACTS_DIR}) ==="
