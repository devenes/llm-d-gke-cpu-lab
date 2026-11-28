#!/usr/bin/env bash
set -euo pipefail

# Run T01 Single-Replica/Steady-State CPU Inference Smoke Test
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="${NAMESPACE:-llm-d-cpu-lab}"
MODEL_NAME="${MODEL_NAME:-Qwen/Qwen2.5-0.5B-Instruct}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-${ROOT_DIR}/artifacts/test-results/audit-2026-10-22}"

echo "=== Running T01 CPU Model Serving Smoke Test (Output: ${ARTIFACTS_DIR}) ==="
python3 "${ROOT_DIR}/scripts/benchmark_runner.py" \
  --namespace "${NAMESPACE}" \
  --model "${MODEL_NAME}" \
  --output-dir "${ARTIFACTS_DIR}" \
  --tests T01
cat "${ARTIFACTS_DIR}/T01-smoke-test.json"
