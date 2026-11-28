# Operations & Troubleshooting Runbook

This runbook covers day-2 Kubernetes operations for the CPU-only `llm-d` deployment on GKE (`llm-d-cpu-lab`), including scaling model replicas, rolling configuration updates (at steady-state `replicas: 2` vs. `maxReplicas: 3`), bounded HPA verification, failure recovery drills, observability queries, and production-readiness recommendations.

---

## 1. Quick Health & Status Check

Run the automated status script at any time to inspect Terraform outputs, GKE node health, `llm-d` pods, and two-dimensional test matrix results (`status`, `execution_status`, `capability_status`):

```bash
./scripts/report-status.sh artifacts/test-results/audit-2026-10-22
```

Or inspect live resources manually using the actual deployed resource names in `llm-d-cpu-lab`:

```bash
kubectl get nodes -o wide
kubectl get pods,svc,deploy,hpa,inferencepool,inferenceobjective,podmonitoring -n llm-d-cpu-lab -o wide
```

---

## 2. Scaling Model Server Replicas & CPU Scheduling Math (`T07` & `T14`)

The `experimental-small-vllm-decode` Deployment (generated via Kustomize `namePrefix: experimental-small-vllm-` in [`deploy/model-server/overlays/experimental-small/`](deploy/model-server/overlays/experimental-small/kustomization.yaml)) runs CPU-only vLLM replicas scheduled onto `cpu-inference-pool` (`role=cpu-inference`).

### 2.1 Single-Node CPU Capacity & Scheduling Math (`c3-standard-22`)

Verified live in [`T14-placement-capacity-validation.json`](artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json):

| Resource Dimension | Value (`m` = millicores) | Notes |
|---|---|---|
| **Node CPU Capacity (`c3-standard-22`)** | `22,000m` (`22` vCPUs) | `gke-llm-d-cpu-lab-cpu-inference-pool-b8d9470b-ghm4` |
| **Node Allocatable CPU** | **`21,875m`** | After GKE kubelet reservation |
| **System DaemonSet CPU Requests on Node** | `740m` | `fluentbit-gke`, `gke-metrics-agent`, `gmp-collector`, `kube-proxy`, `netd`, `pdcsi-node` |
| **Available Allocatable CPU for vLLM Pods** | **`21,135m`** | `21,875m - 740m` |
| **Per-Replica vLLM CPU Request / Limit** | **`6,000m` request** / `8,000m` limit | Defined in [`patch-vllm.yaml`](deploy/model-server/overlays/experimental-small/patch-vllm.yaml) |
| **Total Node Requests at `replicas: 2` (Steady State)** | **`12,740m` / `21,875m`** | Leaves **`9,135m` free** (fits `1` additional `6,000m` surge or scale-out Pod) |
| **Total Node Requests at `replicas: 3` (`maxReplicas: 3`)** | **`18,740m` / `21,875m`** | Leaves **`3,135m` free** (`< 6,000m`; **cannot** schedule a 4th `6,000m` Pod on the single node) |
| **Total Node Requests Needed for `replicas: 3` + `maxSurge: 1`** | **`24,740m` > `21,875m`** | **Shortfall of `2,865m` CPU** on a single `c3-standard-22` node |

### 2.2 Manual Scale (`1 -> 2 -> 3` Replicas)

```bash
kubectl scale deployment/experimental-small-vllm-decode -n llm-d-cpu-lab --replicas=2
kubectl rollout status deployment/experimental-small-vllm-decode -n llm-d-cpu-lab --timeout=300s
```

### 2.3 Optional CPU HorizontalPodAutoscaler (`2..3` Replicas)

- **Default Installation State**: [`deploy/model-server/overlays/experimental-small/hpa-optional.yaml`](deploy/model-server/overlays/experimental-small/hpa-optional.yaml) is **optional and not installed by default** so that fixed-replica benchmarks (`T02`–`T06`, `T11`, `T12`) run against a deterministic 2-replica pool.
- **Verified Live Behavior (`T14`)**: In `T14`, the optional HPA (`minReplicas: 2`, `maxReplicas: 3`, target CPU utilization `75%`) was applied live, observed scaling up from **`2 -> 3` replicas** when concurrent inference load drove CPU utilization to **`94%`** (`SuccessfulRescale: New size: 3; reason: cpu resource utilization (percentage of request) above target`), and observed scaling back down from **`3 -> 2` replicas** once load subsided to `9%` (`SuccessfulRescale: New size: 2; reason: cpu resource utilization (percentage of request) below target`), before being removed to restore fixed 2-replica operation.

```bash
# Apply optional HPA when testing dynamic pod autoscaling:
kubectl apply -f deploy/model-server/overlays/experimental-small/hpa-optional.yaml
kubectl get hpa -n llm-d-cpu-lab -w
```

---

## 3. Switching Router Modes & Rolling Update Constraints (`T03`, `T04`, `T06`, `T07`, `T14`)

### 3.1 Live Router Mode Switching via Helm
```bash
# 1. Optimized Baseline (Default: Approximate Prefix Cache + Token Load Scorer):
ROUTER_MODE=optimized-baseline REPLICAS=2 ./scripts/deploy-llm-d.sh

# 2. Precise Prefix-Cache Routing (ZMQ KV Events + /v1/*/render Tokenizer):
ROUTER_MODE=precise-prefix-cache REPLICAS=2 ./scripts/deploy-llm-d.sh

# 3. Traffic Flow Control & Priority Bands (InferenceObjective v1):
ROUTER_MODE=flow-control REPLICAS=2 ./scripts/deploy-llm-d.sh
```

### 3.2 Rolling Update Behavior: Steady-State (`replicas: 2`) vs. Maximum (`replicas: 3`)

[`deploy/model-server/base/decode-deployment.yaml`](deploy/model-server/base/decode-deployment.yaml) configures `strategy: { type: RollingUpdate, rollingUpdate: { maxSurge: 1, maxUnavailable: 0 } }` to guarantee zero capacity reduction during rollouts:

1. **At Default Steady State (`replicas: 2`) — Proceeds Cleanly (`PASS` in `T07`)**:
   - The Deployment creates 1 surge Pod (`3rd` pod on `c3-standard-22`, total CPU requests `18,740m <= 21,875m` allocatable), waits for it to become `Ready`, and only then terminates an old Pod (`100%` continuous-traffic availability verified in `T07`).
2. **At Maximum Single-Node Scale (`replicas: 3`) — Stalls on `Insufficient cpu` (`Verified in T14`)**:
   - When the Deployment is already at `replicas: 3` (`18,740m / 21,875m` requested, `3,135m` free), `maxUnavailable: 0` forbids terminating any of the 3 running Pods first, while `maxSurge: 1` creates a **4th surge Pod** requesting `6,000m` CPU.
   - As verified empirically in `T14`, the 4th surge Pod remains `Pending` with `FailedScheduling: 0/2 nodes are available: 1 Insufficient cpu, 1 node(s) didn't match Pod's node affinity/selector`, stalling the rollout until either capacity is added or the rollout strategy is adjusted.
   - **Recommended Operator Options (Without Silently Weakening `maxUnavailable: 0`)**:
     - **Option A (Preserve `maxUnavailable: 0` at 3 Replicas)**: Allow `cpu-inference-pool` to scale to `2x c3-standard-22` nodes (`inference_max_nodes = 2` in [`infra/terraform/locals.tf`](infra/terraform/locals.tf)).
     - **Option B (Single-Node Operation)**: Perform rolling updates at steady-state `replicas: 2` (or scale `3 -> 2` prior to rollout), **or**, if permanently running `3` replicas on a single node, explicitly change the Deployment strategy to `maxSurge: 0, maxUnavailable: 1` to accept temporary 2-of-3 (`67%`) available capacity during rollouts.

---

## 4. Open Production-Readiness Item: Startup Warmup vs. vLLM CPU Decode JIT Delay

- **Verified Behavior**:
  - In [`deploy/model-server/base/decode-deployment.yaml`](deploy/model-server/base/decode-deployment.yaml), `startupProbe` and `readinessProbe` currently perform `httpGet` on `GET /v1/models:8000`.
  - In `docker.io/vllm/vllm-openai-cpu:v0.31.0`, `/v1/models` and `/health` return HTTP `200 OK` as soon as the FastAPI server binds port `8000`—**before** the first `/v1/chat/completions` request triggers Torch/OneDNN dynamic decode graph compilation (`~85–95s` latency on the very first token generation).
  - Consequently, **in-cluster Kubernetes probes do not currently prevent a newly started Pod from becoming `Ready: True` and receiving live router traffic before decode JIT compilation has completed**. In our benchmark suite, [`scripts/benchmark_runner.py`](scripts/benchmark_runner.py) (`warmup_ready_pods()`) performs an external client-side warmup against any new Pod (`request_success_total < 1`).
- **Recommended Production Fix**:
  - Replace the `httpGet` `startupProbe` with an `exec` `startupProbe` (or sidecar warmup hook) that executes a 2-token local `/v1/chat/completions` request before succeeding, ensuring `readinessProbe` and `InferencePool` registration only activate after the OneDNN/Torch decode graph is compiled:
    ```yaml
    startupProbe:
      exec:
        command:
          - /bin/sh
          - -c
          - |
            curl -sf http://127.0.0.1:8000/v1/chat/completions \
              -H "Content-Type: application/json" \
              -d '{"model":"Qwen/Qwen2.5-0.5B-Instruct","messages":[{"role":"user","content":"warmup"}],"max_tokens":2}' >/dev/null
      initialDelaySeconds: 30
      periodSeconds: 15
      timeoutSeconds: 120
      failureThreshold: 20
    ```

---

## 5. Observability & `PodMonitoring` Guidance (`T05` & `T10`)

### 5.1 Why Two vLLM `PodMonitoring` Resources Exist in `llm-d-cpu-lab`
1. `gke-ac-5fc7d6c55e435c9003a323e6629635e266383d4a2dd6ea79d8dd99bfd1cf114a`: Automatically created and owned by GKE because `monitoring_config.auto_monitoring_config.scope = "ALL"` is enabled on the cluster; scrapes `/metrics` on port `8000` every `15s`.
2. `vllm-cpu-modelserver` ([`deploy/monitoring/podmonitoring-vllm.yaml`](deploy/monitoring/podmonitoring-vllm.yaml)): Explicit repository-managed `PodMonitoring` manifest; scrapes `/metrics` on port `modelserver` (`8000`) every `15s` with identical `targetLabels.metadata`.
3. `llm-d-router`: Created by the `llm-d-router-standalone` Helm chart (`monitoring-gke.values.yaml`); scrapes authenticated EPP `:9090/metrics` every `10s`.

**Operational Decision**:
- Both vLLM `PodMonitoring` resources are healthy (`ConfigurationCreateSuccess: True`) and all 12 Cloud Monitoring dashboard time series are verified active (`T10`). Neither resource should be deleted ad-hoc from the running cluster: deleting `gke-ac-...` triggers immediate re-creation by the GKE auto-monitoring controller, while `vllm-cpu-modelserver` provides portable GitOps configuration for clusters without GKE Auto-Monitoring. If consolidating in the future, either omit `deploy/monitoring/podmonitoring-vllm.yaml` on GKE clusters with `auto_monitoring_config.scope = "ALL"` or annotate the vLLM Deployment to opt out of auto-monitoring.

---

## 6. Troubleshooting Runbook

| Symptom | Root Cause | Resolution |
|---|---|---|
| Rolling update stalls with 4th Pod `Pending (0/2 nodes are available: 1 Insufficient cpu)` when `replicas: 3` | At `replicas: 3`, `18,740m / 21,875m` CPU is already requested (`3,135m` free); `maxSurge: 1, maxUnavailable: 0` requires scheduling a 4th `6,000m` Pod before terminating any old Pod. | Run `kubectl rollout undo deployment/experimental-small-vllm-decode -n llm-d-cpu-lab`, then either roll out at `replicas: 2`, enable a 2nd `c3-standard-22` node, or explicitly set `maxSurge: 0, maxUnavailable: 1`. |
| First inference request to a newly started `vllm-openai-cpu` pod takes `~85–95s` | `startupProbe` checks `GET /v1/models` rather than executing a decode completion, so the first real request triggers Torch/OneDNN decode JIT compilation. | Use `warmup_ready_pods()` in [`scripts/benchmark_runner.py`](scripts/benchmark_runner.py) or adopt the `exec` `startupProbe` in Section 4 above. |
| `InferenceObjective` shows blank `INFERENCE POOLS` column | Using deprecated `llm-d.ai/v1alpha2` `spec.poolRef` instead of `llm-d.ai/v1` `spec.poolRefs`. | Use `apiVersion: llm-d.ai/v1` with `spec.poolRefs: [{name: llm-d-router}]` in [`deploy/llm-d/objectives.yaml`](deploy/llm-d/objectives.yaml). |
| `NixlConnector` fails on CPU (`T08`) | `docker.io/vllm/vllm-openai-cpu:v0.31.0` does not bundle `nixl`, `ucx`, `mooncake`, or `lmcache` and `CpuPlatform` lacks NIXL RDMA buffer registration. | Documented upstream platform limitation (`status: NOT_SUPPORTED` in `T08`); use co-located prefill+decode replicas with prefix-cache routing on CPU. |

---

## 7. Related Reference & Learning Guides

- **[`docs/reference/troubleshooting.md`](docs/reference/troubleshooting.md)**: Comprehensive troubleshooting guide.
- **[`docs/learning/11-scaling-scheduling-and-rollouts.md`](docs/learning/11-scaling-scheduling-and-rollouts.md)**: Deep dive into CPU scheduling math, `maxSurge` constraints, and HPA behavior.
- **[`docs/learning/13-security-cost-and-operations.md`](docs/learning/13-security-cost-and-operations.md)**: Security, sizing profiles, and teardown operations.
