# Chapter 13 — Security, Sizing Profiles, and Lifecycle Operations

This chapter explains the security model, IAM configuration, VPC networking, Intel Xeon CPU machine family selection, deployment sizing profiles, and operator lifecycle workflows of the `llm-d-gke-cpu-lab` project.

---

## 1. Security Model, IAM, and Workload Identity

Our security posture in [`infra/terraform/`](../../infra/terraform/iam.tf) and [`deploy/`](../../deploy/model-server/base/decode-deployment.yaml) implements the following controls (and explicitly documents lab-specific trade-offs):

### 1.1 Dedicated Least-Privilege GKE Node Service Account
Rather than attaching Google Compute Engine's default Compute Engine service account (`<project-number>-compute@developer.gserviceaccount.com` with broad `Editor` permissions) to GKE worker nodes, [`infra/terraform/iam.tf`](../../infra/terraform/iam.tf) creates a dedicated service account:
- **Email**: `llm-d-cpu-lab-node-sa@<project_id>.iam.gserviceaccount.com`
- **Granted Roles (`6` total in [`infra/terraform/locals.tf`](../../infra/terraform/locals.tf#L13-L20))**:
  1. `roles/logging.logWriter`
  2. `roles/monitoring.metricWriter`
  3. `roles/monitoring.viewer`
  4. `roles/stackdriver.resourceMetadata.writer`
  5. `roles/artifactregistry.reader`
  6. `roles/container.defaultNodeServiceAccount`

### 1.2 Workload Identity (`GKE_METADATA`) & Shielded Nodes
- [`infra/terraform/gke.tf`](../../infra/terraform/gke.tf#L24-L26) enables GKE **Workload Identity** (`workload_pool = "<project_id>.svc.id.goog"`), and [`infra/terraform/node-pools.tf`](../../infra/terraform/node-pools.tf#L29-L36) configures `workload_metadata_config { mode = "GKE_METADATA" }` on both node pools so Pods cannot query the underlying GCE VM instance metadata server directly.
- Both node pools enable **Shielded VM Secure Boot** (`enable_secure_boot = true`) and **Integrity Monitoring** (`enable_integrity_monitoring = true`).

### 1.3 Network Exposure & Internal-Only Services
- As verified in [`T09`](../tests/T09-infrastructure-consistency.md), **zero Kubernetes Services use `type: LoadBalancer` or `type: NodePort`**. All three services (`llm-d-router-epp`, `llm-d-router-epp-model-servers`, and `experimental-small-vllm-vllm-basic-service`) are strictly cluster-internal (`ClusterIP` / Headless), reachable only from inside the VPC or via authenticated `kubectl port-forward`.
- Outbound internet connectivity from nodes and Pods (to pull `docker.io/vllm/vllm-openai-cpu:v0.31.0`, `ghcr.io/llm-d/*`, and Hugging Face model weights) flows through **Cloud NAT (`llm-d-cpu-lab-nat`)** on **Cloud Router (`llm-d-cpu-lab-router`)** ([`infra/terraform/network.tf`](../../infra/terraform/network.tf#L41-L60)).

### 1.4 Lab-Specific Container Security Trade-offs (`patch-vllm.yaml`)
- In [`deploy/model-server/overlays/experimental-small/patch-vllm.yaml`](../../deploy/model-server/overlays/experimental-small/patch-vllm.yaml#L52-L57), the `modelserver` container sets `seccompProfile: { type: Unconfined }` and `capabilities: { add: ["SYS_NICE"] }` so `vllm-openai-cpu`'s OpenMP runtime can invoke `sched_setaffinity` and `set_mempolicy`.
- Additionally, both Pods mount a node-local `hostPath` directory (`/var/cache/huggingface`) to cache downloaded Hugging Face weights across Pod restarts. In a hardened multi-tenant production cluster, replace `hostPath` with a read-only `PersistentVolumeClaim` (or pre-baked model image) and scope `seccompProfile` to a custom JSON profile allowing only `set_mempolicy`/`sched_setaffinity`.

---

## 2. GKE CPU Machine Families & Deployment Sizing Profiles

### 2.1 Why Intel Sapphire Rapids (`C3`) Is Used for CPU Inference
Upstream `llm-d` CPU documentation requires **4th Gen Intel Xeon Scalable processors (Sapphire Rapids) or newer** with **Intel AMX (`amx_bf16`, `amx_tile`, `amx_int8`)** instruction extensions for `vllm-openai-cpu`:

| GCP Machine Family | CPU Microarchitecture | Intel AMX (`amx_bf16`) Support | Suitability for `vllm-openai-cpu` | Role in This Lab |
|---|---|---|---|---|
| **`C3` (`c3-standard-*`, `c3-highcpu-*`)** | Intel Xeon 4th Gen (Sapphire Rapids) | **Yes (Hardware AMX)** | **Recommended / Primary** | Used for `cpu-inference-pool` (`c3-standard-22` / `c3-highcpu-88`). Delivers hardware-accelerated BF16 matrix multiplication via OneDNN/AMX. |
| **`C4` (`c4-standard-*`, `c4-highcpu-*`)** | Intel Xeon 5th Gen (Emerald Rapids) | **Yes (Hardware AMX)** | **Excellent Alternative** | Higher L3 cache and memory bandwidth than C3. |
| **`N2` (`n2-standard-*`)** | Intel Cascade Lake / Ice Lake | **No** (AVX-512 only) | Fallback only (Slow) | Lacks Intel AMX (`amx_bf16`), causing 3–5x slower BF16 prefill latency in vLLM CPU. |
| **`E2` (`e2-standard-*`)** | Heterogeneous x86_64 | **No** | **System Pool Only** | Cost-effective for control-plane/router pods (`system-pool`), not used for `vllm-openai-cpu`. |

### 2.2 Declarative Sizing Profiles (`experimental-small` vs. `official-cpu`)
Both profiles are defined in [`infra/terraform/locals.tf`](../../infra/terraform/locals.tf) and [`deploy/model-server/overlays/`](../../deploy/model-server/overlays/):

| Profile | System Node Pool | CPU Inference Node Pool | Total vCPUs | Model & Per-Replica Sizing |
|---|---|---|---|---|
| **`experimental-small`** (Default) | `1x e2-standard-4` (`4` vCPU, `16` GB) | `1x c3-standard-22` (`22` vCPU, `88` GB) | **`26` vCPUs** | `Qwen/Qwen2.5-0.5B-Instruct` (`1`–`3` replicas @ `6` vCPU request / `8` vCPU limit, `12–16` GiB RAM) |
| **`official-cpu`** (Upstream Scale) | `1x e2-standard-4` (`4` vCPU, `16` GB) | `2-3x c3-highcpu-88` (`176`–`264` vCPU) | **`180`–`268` vCPUs** | `meta-llama/Llama-3.2-3B-Instruct` (`2` replicas @ `64` vCPU, `64` GiB RAM each) |

---

## 3. Safe Operator Workflows and Teardown Lifecycle

### 3.1 Operator Scripts in [`scripts/`](../../scripts/)
- [`scripts/preflight.sh`](../../scripts/preflight.sh): Runs `T00` preflight checks and static/live CPU-only verification (`ARTIFACTS_DIR=...`).
- [`scripts/deploy-infra.sh`](../../scripts/deploy-infra.sh) & [`scripts/configure-kubectl.sh`](../../scripts/configure-kubectl.sh): Provisions Terraform infrastructure (`terraform fmt/init/validate/plan/apply`) and configures `kubectl`.
- [`scripts/deploy-llm-d.sh`](../../scripts/deploy-llm-d.sh): Deploys GAIE & `llm-d` CRDs, `llm-d-router-standalone` (`ROUTER_MODE=optimized-baseline | precise-prefix-cache | flow-control`), and the vLLM CPU Kustomize overlay.
- [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py), [`scripts/run-smoke-tests.sh`](../../scripts/run-smoke-tests.sh), [`scripts/run-all-tests.sh`](../../scripts/run-all-tests.sh): Executes `T00`–`T15` into timestamped artifact directories.
- [`scripts/collect-diagnostics.sh`](../../scripts/collect-diagnostics.sh) & [`scripts/report-status.sh`](../../scripts/report-status.sh): Collects sanitized cluster state and prints the two-dimensional test status matrix (`status`, `execution_status`, `capability_status`).
- [`scripts/teardown.sh`](../../scripts/teardown.sh): Supports `--dry-run` (previews destroy plan without mutating resources) and `--confirm` (cleanly uninstalls Kubernetes releases and destroys all 24 Terraform-managed GCP resources).

### 3.2 Clean Teardown Procedure
```bash
# 1. Preview what will be destroyed (non-destructive dry run):
./scripts/teardown.sh --dry-run

# 2. Execute full teardown (Helm + Kubernetes + Terraform destroy):
./scripts/teardown.sh --confirm
```

---

**Previous Chapter**: [**Chapter 12 — Prefill/Decode (P/D) Disaggregation on CPU: Feasibility & Limits**](./12-cpu-prefill-decode-disaggregation.md)  
**Back to Learning Guide Index**: [**`docs/learning/README.md`**](./README.md)  
**Continue to Individual Test Catalog**: [**`docs/tests/README.md`**](../tests/README.md)
