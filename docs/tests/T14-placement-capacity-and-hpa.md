# T14 — Node Placement, CPU Capacity Math, Max-Replica Surge Constraint, and Live HPA Verification

## 1. Overview

**T14 (`Node Placement, CPU Capacity Math, Max-Replica Surge Constraint, and Live HPA Verification`)** is the infrastructure capacity, scheduling, and autoscaling audit of the `llm-d-gke-cpu-lab` environment. It verifies four critical operational areas:

1. **Exact CPU Scheduling Math on `c3-standard-22`** (`21,875m` allocatable vs `6,000m` per vLLM pod + `740m` system DaemonSets).
2. **Empirical Rolling-Update Surge Constraint at `replicas: 3`**: Proving live that when `experimental-small-vllm-decode` is scaled to `replicas: 3` (`18,740m` requested), a rolling update with `maxSurge: 1` creates a 4th pod (`+6,000m -> 24,740m > 21,875m`) that stalls in `Pending (Unschedulable: 1 Insufficient cpu, 1 node(s) didn't match Pod's node affinity/selector)`.
3. **Live Bounded HorizontalPodAutoscaler (`HPA`) Verification**: Applying [`hpa-optional.yaml`](../../deploy/model-server/overlays/experimental-small/hpa-optional.yaml) live, driving CPU utilization to **`94%` (`> 75%` target)** (`83%` in `audit-2026-10-22`) to trigger an automatic scale-up from **`2 -> 3` replicas**, and removing load (`9%` CPU) to observe automatic scale-down from **`3 -> 2` replicas**.
4. **Startup Readiness vs Decode JIT Compilation Gap**: Documenting that `httpGet /v1/models:8000` returns `200 OK` before vLLM CPU completes its ~90-second first-decode Torch/OneDNN JIT compilation.

| Metadata | Value |
| :--- | :--- |
| **Test ID** | `T14` |
| **Category** | Capacity Planning, Scheduling & Autoscaling Audit |
| **Primary Script** | [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) (`run_t14`) |
| **Supporting Manifests** | [`deploy/model-server/base/decode-deployment.yaml`](../../deploy/model-server/base/decode-deployment.yaml), [`deploy/model-server/overlays/experimental-small/patch-vllm.yaml`](../../deploy/model-server/overlays/experimental-small/patch-vllm.yaml), [`deploy/model-server/overlays/experimental-small/hpa-optional.yaml`](../../deploy/model-server/overlays/experimental-small/hpa-optional.yaml), [`infra/terraform/variables.tf`](../../infra/terraform/variables.tf) |
| **Measured Status** | **PASS** |

---

## 2. Why This Test Exists

Earlier reports made several broad claims that required rigorous empirical verification during the engineering and gap-closure audits:
- **Can a 3-replica Deployment perform a zero-downtime rolling update (`maxSurge: 1, maxUnavailable: 0`) on a single `c3-standard-22` node?**
- **Was the HorizontalPodAutoscaler (`hpa-optional.yaml`) actually tested live, or only validated statically on disk?**
- **Why does the very first inference request after a cold pod start take `~90s` even though Kubernetes marks the pod `Ready`?**

`T14` answers every one of these questions with direct live measurements.

---

## 3. Relevant Architecture and Components

```mermaid
flowchart TD
    subgraph Node["Single c3-standard-22 Node (Allocatable: 21,875m CPU)"]
        DS["System DaemonSets: 740m CPU"]
        P1["vLLM Pod 1: 6,000m CPU"]
        P2["vLLM Pod 2: 6,000m CPU"]
        P3["vLLM Pod 3 (HPA / Max Scale): 6,000m CPU\nTotal Used: 18,740m / 21,875m (3,135m Free)"]
    end

    Surge["4th vLLM Surge Pod (maxSurge: 1 at replicas=3)\nRequests: 6,000m CPU > 3,135m Free!"] -.->|"BLOCKED: 0/2 nodes available:\n1 Insufficient cpu,\n1 node didn't match nodeSelector"| Node
```

---

## 4. Files, Manifests, and Code Involved

| File Path | Role in T14 |
| :--- | :--- |
| [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) | Implements `run_t14()`. |
| [`deploy/model-server/base/decode-deployment.yaml`](../../deploy/model-server/base/decode-deployment.yaml) | Defines `nodeSelector: {llm-d.ai/node-role: cpu-inference}`, `podAntiAffinity` (`preferredDuringSchedulingIgnoredDuringExecution`), and `/v1/models` startup/readiness probes. |
| [`deploy/model-server/overlays/experimental-small/patch-vllm.yaml`](../../deploy/model-server/overlays/experimental-small/patch-vllm.yaml) | Sets `requests.cpu: "6"`, `limits.cpu: "6"`, `requests.memory: "16Gi"`. |
| [`deploy/model-server/overlays/experimental-small/hpa-optional.yaml`](../../deploy/model-server/overlays/experimental-small/hpa-optional.yaml) | Defines `HorizontalPodAutoscaler/experimental-small-vllm-hpa` (`minReplicas: 2`, `maxReplicas: 3`, target CPU `75%`, `scaleDown.stabilizationWindowSeconds: 30`). |
| [`artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json`](../../artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json) | Gap-closure empirical output. |
| [`artifacts/test-results/audit-2026-10-22/T14-placement-capacity-validation.json`](../../artifacts/test-results/audit-2026-10-22/T14-placement-capacity-validation.json) | Engineering audit output. |

---

## 5. Prerequisites and Initial State

- Cluster running in `experimental-small` profile (`2` Ready vLLM decode pods on `gke-llm-d-cpu-lab-cpu-inference-pool-b0fa4ebd-s2s6`, `1` Ready EPP pod on `gke-llm-d-cpu-lab-system-pool-34c5d7fb-4f7c`).
- Metrics Server active in `kube-system` for `kubectl top` and `autoscaling/v2` HPA evaluation.

---

## 6. Test Procedure (Step-by-Step)

1. **Check 1 — Node Placement & CPU Capacity Math**:
   - Inspect node labels, capacity (`22,000m`), allocatable CPU (`21,875m`), and non-vLLM DaemonSet CPU requests (`740m`) on the `c3-standard-22` inference node.
   - Calculate exact CPU utilization at `2`, `3`, and `4` (`3 + maxSurge: 1`) vLLM replicas.
2. **Check 2 — Empirical Rolling-Update Surge Test at `replicas: 3`**:
   - Scale `experimental-small-vllm-decode` to `replicas: 3` and wait for all `3` pods to become `Ready` (`18,740m / 21,875m` requested, `3,135m` free).
   - Trigger a rolling update by patching a harmless pod template annotation (`kubectl patch deployment ... -p '{"spec":{"template":{"metadata":{"annotations":{"audit-surge-test":"..."}}}}}'`).
   - Observe the newly created 4th surge pod (`maxSurge: 1`) and capture its exact `PodScheduled` condition reason and message from the Kubernetes scheduler.
   - Cleanly revert the rollout via `kubectl rollout undo` and scale back to `replicas: 2`.
3. **Check 3 — Live Bounded HPA Scale-Up (`2 -> 3`) and Scale-Down (`3 -> 2`)**:
   - Verify whether `hpa-optional.yaml` is installed by default (`installed_by_default: false`).
   - Apply `deploy/model-server/overlays/experimental-small/hpa-optional.yaml` live.
   - Drive sustained CPU load across `8` concurrent workers (`max_tokens: 96`) until the HPA observes CPU utilization `> 75%` (`94%` in `gap-closure`, `83%` in `audit`) and triggers `SuccessfulRescale` from `2 -> 3` replicas.
   - Stop the load generator, wait for the `30s` `scaleDown.stabilizationWindowSeconds` window to elapse as CPU drops (`9%` in `gap-closure`, `1%` in `audit`), and verify `SuccessfulRescale` from `3 -> 2` replicas.
   - Delete `hpa-optional.yaml` to restore the default static 2-replica baseline.
4. **Check 4 — Startup Readiness vs Decode JIT Compilation Analysis**:
   - Inspect the `startupProbe` and `readinessProbe` in `decode-deployment.yaml` and document the gap between `/v1/models` HTTP readiness and first-decode Torch/OneDNN JIT compilation.

---

## 7. Commands Executed

```bash
python3 scripts/benchmark_runner.py \
  --namespace llm-d-cpu-lab \
  --tests T14 \
  --output-dir artifacts/test-results/gap-closure-2026-10-23
```

---

## 8. Expected Behavior

- At `replicas: 3`, `3` pods fit (`18,740m <= 21,875m`), leaving `3,135m` free.
- Triggering a rolling update at `replicas: 3` with `maxSurge: 1, maxUnavailable: 0` stalls because the 4th surge pod requests `6,000m > 3,135m`.
- Applying `hpa-optional.yaml` scales `2 -> 3` under CPU load (`> 75%`) and `3 -> 2` when idle.

---

## 9. Actual Measured Results

From [`artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json`](../../artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json) and [`artifacts/test-results/audit-2026-10-22/T14-placement-capacity-validation.json`](../../artifacts/test-results/audit-2026-10-22/T14-placement-capacity-validation.json):

### 9.1 Check 1: CPU Scheduling Math on `c3-standard-22` (`gke-llm-d-cpu-lab-cpu-inference-pool-b0fa4ebd-s2s6`)

| Resource Component | Millicores (`m`) | Notes |
| :--- | :---: | :--- |
| **Physical Node Capacity (`22` vCPUs)** | `22,000m` | Intel Sapphire Rapids (`c3-standard-22`, `88 GiB` RAM) |
| **GKE Kubelet / OS Reservation** | `-125m` | Reserved for kubelet and container runtime |
| **Node Allocatable CPU** | **`21,875m`** | Total CPU schedulable by Kubernetes |
| **Non-vLLM DaemonSet CPU Requests** | `-740m` | `fluentbit-gke`, `gke-metrics-agent`, `calico-node`, `kube-proxy`, `gmp-collector` |
| **Available CPU for vLLM Decode Pods** | **`21,135m`** | `21,875m - 740m` |
| **2 Replicas (`2 × 6,000m` + `740m`)** | `12,740m` (`58.2%`) | **`9,135m` free** (Baseline steady state) |
| **3 Replicas (`3 × 6,000m` + `740m`)** | `18,740m` (`85.7%`) | **`3,135m` free** (Max static or HPA scale on 1 node) |
| **3 Replicas + `maxSurge: 1` (`4 × 6,000m` + `740m`)** | **`24,740m` (`113.1%`)** | **`-2,865m` SHORTFALL (`Unschedulable`)** |

### 9.2 Check 2: Empirical Rolling-Update Surge Test at `replicas: 3`

| Field | Measured Value (`gap-closure-2026-10-23` / `audit-2026-10-22`) |
| :--- | :--- |
| **Rollout Can Progress at `maxReplicas: 3` on 1 Node?** | **`false`** (`rollout_can_progress_at_max_replicas_on_single_node: false`) |
| **Stalled Surge Pod Name** | `experimental-small-vllm-decode-858bbbf864-hcpzm` (`gap-closure`) / `...-66df549db8-z5d6d` (`audit`) |
| **Surge Pod Phase & Reason** | `Pending` / **`Unschedulable`** |
| **Exact Scheduler Message** | **`0/2 nodes are available: 1 Insufficient cpu, 1 node(s) didn't match Pod's node affinity/selector.`** |
| **Rollback & Recovery** | Cleanly reverted via `kubectl rollout undo` and scaled back to `2` Ready replicas |

### 9.3 Check 3: Live Bounded HPA Verification (`hpa-optional.yaml`)

| Metric | `audit-2026-10-22` | `gap-closure-2026-10-23` |
| :--- | :---: | :---: |
| **Installed by Default in Active Kustomization?** | `false` (opt-in overlay) | `false` (opt-in overlay) |
| **Target CPU Utilization (`averageUtilization`)** | `75%` (`minReplicas: 2`, `maxReplicas: 3`) | `75%` (`minReplicas: 2`, `maxReplicas: 3`) |
| **Peak Observed CPU % Under 8-Worker Load** | **`83%`** | **`94%`** |
| **Observed Scale-Up (`2 -> 3` Replicas)** | **`true`** (`current_replicas: 3`, `desired_replicas: 3`) | **`true`** (`current_replicas: 3`, `desired_replicas: 3`) |
| **Idle Observed CPU % After Load Stopped** | **`1%`** | **`9%`** |
| **Observed Scale-Down (`3 -> 2` Replicas)** | **`true`** (`current_replicas: 2`, `desired_replicas: 2`) | **`true`** (`current_replicas: 2`, `desired_replicas: 2`) |
| **HPA Controller Event Log** | `SuccessfulRescale: New size: 3; reason: cpu resource utilization (percentage of request) above target` -> `New size: 2; reason: All metrics below target` | `SuccessfulRescale: New size: 3; reason: cpu resource utilization (percentage of request) above target` -> `New size: 2; reason: All metrics below target` |

### 9.4 Check 4: Startup Readiness vs Decode JIT Compilation Gap

| Field | Value |
| :--- | :--- |
| **Current `startupProbe` & `readinessProbe`** | `httpGet /v1/models:8000` |
| **Gap Analysis** | `/v1/models` returns `HTTP 200` as soon as the FastAPI server loads model weights (`~30s`), **before** vLLM CPU compiles its Torch/OneDNN C++ decode kernels (`~90s` on first token generation). |
| **In-Cluster Decode Warmup Implemented?** | `false` (remediated in client test harnesses via a `180s`-timeout warmup request; production deployments should use a startup wrapper or `postStart` hook that sends a `max_tokens: 2` warmup completion before marking the pod Ready). |

---

## 10. Evidence Artifacts

- [`artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json`](../../artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json)
- [`artifacts/test-results/audit-2026-10-22/T14-placement-capacity-validation.json`](../../artifacts/test-results/audit-2026-10-22/T14-placement-capacity-validation.json)

---

## 11. Technical Analysis and Interpretation

### How to Resolve the `replicas: 3` Rolling-Update Deadlock Without Weakening Availability Silently
When running at `replicas: 3` on a single `c3-standard-22` node, `maxSurge: 1, maxUnavailable: 0` deadlocks because a 4th pod (`6,000m`) cannot fit in the remaining `3,135m` of allocatable CPU. Operators have two explicit architectural options:
1. **Option A (Zero Unavailability — Enable 2nd Node)**: Increase `inference_max_nodes = 2` in `infra/terraform/variables.tf` so GKE Cluster Autoscaler provisions a 2nd `c3-standard-22` node when the 4th surge pod enters `Pending`.
2. **Option B (Single-Node Cap — Accept Temporary Capacity Reduction During Rollout)**: Keep 1 node (`inference_max_nodes = 1`) and explicitly change the rollout strategy to `maxSurge: 0, maxUnavailable: 1` when operating at `replicas: 3`, accepting that capacity drops from `3 -> 2` pods during a rolling update.

---

## 12. Pass/Fail Criteria

| Criterion | Requirement | Measured Value | Result |
| :--- | :--- | :--- | :---: |
| **Node Placement & Anti-Affinity Verified** | Decode pods on `cpu-inference-pool`, EPP on `system-pool` | Verified | **PASS** |
| **Max-Replica Surge Constraint Empirically Tested** | Verify whether `replicas: 3` + `maxSurge: 1` schedules or stalls | Empirically verified (`Pending: 1 Insufficient cpu`) | **PASS** |
| **Live Bounded HPA Scale-Up & Scale-Down Verified** | Observe `2 -> 3` under load and `3 -> 2` when idle | Verified (`94%` -> `3` pods; `9%` -> `2` pods) | **PASS** |

---

## 13. Limitations and Caveats

- Because scaling from `2 -> 3` replicas starts a cold vLLM pod whose first decode request triggers ~90s of JIT compilation, reactive HPA without an in-cluster `postStart` warmup probe will route traffic to the 3rd pod before its JIT kernel is warm.

---

## 14. Related Learning Modules and Tests

- **Learning Modules**:
  - [`11-scaling-scheduling-and-rollouts.md`](../learning/11-scaling-scheduling-and-rollouts.md)
  - [`13-security-cost-and-operations.md`](../learning/13-security-cost-and-operations.md)
- **Related Tests**:
  - [`T07-scaling-and-recovery.md`](T07-scaling-and-recovery.md)
  - [`T09-infrastructure-consistency.md`](T09-infrastructure-consistency.md)
