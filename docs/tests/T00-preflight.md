# `T00` — Infrastructure Preflight & CPU-Only Verification

## 1. Purpose and Learning Objectives
`T00` is the foundational preflight gate for the entire `llm-d-gke-cpu-lab` suite. Its purpose is to verify that:
1. All required Google Cloud APIs are enabled in the target GCP project.
2. The GKE Standard cluster (`llm-d-cpu-lab` in `us-west4-a`) and its two CPU node pools (`cpu-inference-pool` and `system-pool`) are in `RUNNING` state.
3. **Zero GPU or TPU accelerators** are configured in repository Terraform/Kubernetes manifests, attached to GKE node pools, or exposed on Kubernetes `Node` status objects.
4. The live GCP infrastructure has **zero drift** against the local Terraform configuration (`terraform plan -detailed-exitcode` returns `0`).

## 2. Hypothesis / Question Investigated
- **Question**: Is the deployed GKE environment healthy, 100% CPU-only across both static source definitions and live runtime resources, and strictly synchronized with Terraform state?

## 3. Relevant Infrastructure and Components
- **Google Cloud Region / Zone**: `region: us-west4`, `zone: us-west4-a`
- **GKE Cluster**: `llm-d-cpu-lab` (`v1.36.4-gke.1495002`)
- **GKE Node Pools**:
  - `cpu-inference-pool`: `1x c3-standard-22` (`gke-llm-d-cpu-lab-cpu-inference-pool-b8d9470b-ghm4`)
  - `system-pool`: `1x e2-standard-4` (`gke-llm-d-cpu-lab-system-pool-474f1281-ghxf`)
- **Terraform Root**: [`infra/terraform/`](../../infra/terraform/main.tf)
- **Preflight Script**: [`scripts/preflight.sh`](../../scripts/preflight.sh)

## 4. Test Setup and Important Configuration
- `T00` requires authenticated `gcloud`, `kubectl`, `terraform`, and `jq` CLI tools on the operator workstation.
- Version pins are sourced from [`deploy/llm-d/versions.env`](../../deploy/llm-d/versions.env) (`LLM_D_GIT_TAG=v1.0.0`, `GAIE_VERSION=v1.6.2`, `VLLM_CPU_IMAGE=docker.io/vllm/vllm-openai-cpu:v0.31.0`).
- During the engineering audit, [`scripts/preflight.sh`](../../scripts/preflight.sh) was refined so its static accelerator scan inspects `infra/terraform/*.tf` and `deploy/` YAML manifests rather than false-positiving on historical documentation text, and supports `--output-dir` / `ARTIFACTS_DIR` to preserve historical artifacts.

## 5. Step-by-Step Explanation of What the Test Runner Does
When [`scripts/preflight.sh`](../../scripts/preflight.sh) (or `run_t00()` in [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py)) executes:
1. **CLI & Authentication Check**: Verifies `gcloud`, `terraform`, `kubectl`, `helm`, `python3`, and `jq` are installed and an active `gcloud` account is authenticated.
2. **Required GCP APIs Check**: Queries `gcloud services list --enabled` and verifies all 8 required APIs (`compute`, `container`, `iam`, `logging`, `monitoring`, `cloudresourcemanager`, `cloudquotas`, `networkservices`) are enabled (`missing_required_apis: []`).
3. **Static Manifest CPU-Only Scan**: Scans `infra/terraform/*.tf` and `deploy/**/*.yaml` for prohibited GPU/TPU resource keys (`nvidia.com/gpu`, `google.com/tpu`, `cloud.google.com/gke-accelerator`, `guest_accelerator`).
4. **Live GKE Cluster & Node Pool Inspection**: Queries `gcloud container clusters describe llm-d-cpu-lab --zone us-west4-a` to extract `status`, `currentMasterVersion`, and each node pool's `machineType`, `diskType`, `diskSizeGb`, and `accelerators` array.
5. **Live Kubernetes Node Capacity Inspection**: Queries `kubectl get nodes -o json` and inspects `status.capacity` and `status.allocatable` on every node for CPU, memory, `nvidia.com/gpu` (`"0"`), and `google.com/tpu` (`"0"`).
6. **Terraform Zero-Drift Check**: Runs `terraform -chdir=infra/terraform plan -detailed-exitcode -lock=false` and verifies exit code `0` (`terraform_zero_drift: true`).
7. **Artifact Generation**: Writes `T00-preflight.json` to the target output directory.

## 6. Observed Results (From Stored Evidence Artifacts)
From [`artifacts/test-results/audit-2026-10-22/T00-preflight.json`](../../artifacts/test-results/audit-2026-10-22/T00-preflight.json) and [`artifacts/test-results/gap-closure-2026-10-23/T00-preflight.json`](../../artifacts/test-results/gap-closure-2026-10-23/T00-preflight.json):

| Metric / Field | Observed Value | Status |
|---|---|---|
| `status` / `execution_status` / `capability_status` | **`PASS` / `PASS` / `PASS`** | Verified |
| `cluster_name` / `cluster_status` | `llm-d-cpu-lab` / **`RUNNING`** | Verified |
| `cluster_version` | **`1.36.4-gke.1495002`** | Verified |
| `missing_required_apis` | **`[]` (`0` missing)** | Verified |
| `accelerator_count` | **`0`** | Verified |
| `node_count` | **`2`** | Verified |
| Node 1 (`cpu-inference-pool`) | `gke-llm-d-cpu-lab-cpu-inference-pool-b8d9470b-ghm4` (`c3-standard-22`, `22` CPU capacity, **`21875m` allocatable**, `83301712Ki` memory, `0` GPU/TPU) | Verified |
| Node 2 (`system-pool`) | `gke-llm-d-cpu-lab-system-pool-474f1281-ghxf` (`e2-standard-4`, `4` CPU capacity, **`3920m` allocatable**, `13591628Ki` memory, `0` GPU/TPU) | Verified |
| `terraform_zero_drift` | **`true`** (exit code `0`) | Verified |

## 7. Metric Definitions & How to Interpret Results
- **`cpu_capacity` vs. `cpu_allocatable`**: `cpu_capacity` (`22` on `c3-standard-22`, `4` on `e2-standard-4`) is the raw vCPU count of the GCE VM. `cpu_allocatable` (`21875m` and `3920m`) is the millicore budget available to Kubernetes Pods after subtracting GKE system/kubelet reservations (`125m` on `c3-standard-22`, `80m` on `e2-standard-4`).
- **`accelerator_count: 0`**: Sums all `accelerators` blocks across all GKE node pools plus any non-zero `nvidia.com/gpu` or `google.com/tpu` node capacities.
- **`terraform_zero_drift: true`**: Confirms `terraform plan -detailed-exitcode` exited with `0` (meaning `0` resources to add, `0` to change, `0` to destroy).

## 8. What the Evidence Proves
- The GKE cluster `llm-d-cpu-lab` is running on 100% CPU-only infrastructure (`1x c3-standard-22` + `1x e2-standard-4`) with zero GPU or TPU hardware or configurations.
- All 24 Terraform-managed GCP resources match the repository's `.tf` source files with zero configuration drift.

## 9. What the Evidence Does Not Prove
- `T00` only inspects infrastructure and node readiness; it does not test whether vLLM or `llm-d-router-epp` Pods are running or serving HTTP requests (which are tested in `T01` and `T02`).

## 10. Known Limitations, Caveats, and Sources of Measurement Bias
- Static regex scanning of YAML files checks for known GPU/TPU resource keys; combining static scanning with live GKE API (`nodePools[].config.accelerators`) and Kubernetes `Node.status.capacity` checks eliminates any blind spot.

## 11. Exact Historical Evidence Paths
- Primary Audited Run: [`artifacts/test-results/audit-2026-10-22/T00-preflight.json`](../../artifacts/test-results/audit-2026-10-22/T00-preflight.json)
- Clean Subset Reproducibility Run 1: [`artifacts/test-results/repro-2026-10-22/T00-preflight.json`](../../artifacts/test-results/repro-2026-10-22/T00-preflight.json)
- Gap-Closure Audit Run: [`artifacts/test-results/gap-closure-2026-10-23/T00-preflight.json`](../../artifacts/test-results/gap-closure-2026-10-23/T00-preflight.json)
- Gap-Closure Subset Repro Run: [`artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T00-preflight.json`](../../artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T00-preflight.json)
- Initial Baseline Run: [`artifacts/test-results/T00-preflight.json`](../../artifacts/test-results/T00-preflight.json)

## 12. How a Future Operator Could Repeat the Test
*(Documentation only — do not execute during teardown phase)*:
```bash
./scripts/preflight.sh --output-dir artifacts/test-results/manual-recheck
```

## 13. Dependencies, Safety Considerations, and Cluster Impact
- **Dependencies**: Requires an active GKE cluster and local Terraform state (`infra/terraform/terraform.tfstate`).
- **Safety & Cluster Impact**: **100% read-only**. Does not mutate any GCP or Kubernetes resource.

## 14. Concise Conclusion
`T00` passed across all four independent runs (`audit-2026-10-22`, `repro-2026-10-22`, `gap-closure-2026-10-23`, and `repro-subset-T00-T04`), proving that the `llm-d-cpu-lab` GKE environment is 100% CPU-only and drift-free.

---

**Back to Test Catalog**: [**`docs/tests/README.md`**](./README.md) | **Next Test**: [**`T01 — CPU Model Serving Smoke Test`**](./T01-model-serving.md)
