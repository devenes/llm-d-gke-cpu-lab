# Chapter 11 — Scaling, CPU Scheduling Math, HPA, and Rolling Updates

This chapter explains how Kubernetes schedules, scales, heals, and rolls out CPU model-server Pods in `llm-d-gke-cpu-lab`. Using the exact millicore accounting and empirical findings from [`T07`](../tests/T07-scaling-and-recovery.md) and [`T14`](../tests/T14-placement-capacity-and-hpa.md), it demonstrates why scaling from `1 -> 2 -> 3` Pods and rolling updates at `replicas: 2` succeed with zero downtime, why a rolling update at `replicas: 3` with `maxSurge: 1, maxUnavailable: 0` stalls on a single `c3-standard-22` node, how the live HorizontalPodAutoscaler (`2 -> 3 -> 2`) behaves, and why Pod scaling on one node differs from multi-node high availability.

---

## 1. Exact CPU Scheduling Math on `c3-standard-22` (`T14`)

In Kubernetes, the scheduler (`kube-scheduler`) places Pods onto nodes based on **resource requests** (`resources.requests.cpu`), **node allocatable capacity** (`status.allocatable.cpu`), and **node selectors** (`nodeSelector: { role: cpu-inference }`)—not instantaneous CPU usage.

Let's examine the exact millicore (`1 vCPU = 1,000m`) accounting on our inference node (`gke-llm-d-cpu-lab-cpu-inference-pool-b8d9470b-ghm4`, machine type `c3-standard-22`), verified live in [`gap-closure-2026-10-23/T14-placement-capacity-validation.json`](../../artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json#L35-L68):

| Resource Component | Millicores (`m`) | Calculation / Source |
|---|---|---|
| **1. Raw Hardware vCPU Capacity (`c3-standard-22`)** | `22,000m` | `22` vCPUs (`status.capacity.cpu: "22"`) |
| **2. GKE Kubelet & OS Reserved Overhead** | `-125m` | Reserved by GKE for `kubelet` and container runtime |
| **3. Node Allocatable CPU (`status.allocatable.cpu`)** | **`21,875m`** | `22,000m - 125m` |
| **4. System DaemonSet Pods on Inference Node** | `-740m` | `fluentbit-gke`, `gke-metrics-agent`, `gmp-collector`, `kube-proxy`, `netd`, `pdcsi-node` |
| **5. Net Allocatable CPU Available for vLLM Pods** | **`21,135m`** | `21,875m - 740m` |
| **6. Per-Replica vLLM CPU Request (`patch-vllm.yaml`)** | **`6,000m`** | `resources.requests.cpu: "6"` (`limits.cpu: "8"`) |

Now let's calculate the node's CPU allocation at `1`, `2`, `3`, and `4` (surge) vLLM Pods:

$$\begin{aligned}
\text{At } N = 1 \text{ replica:} \quad & 740\text{m} + 1 \times 6,000\text{m} = \mathbf{6,740\text{m}} \le 21,875\text{m} \quad (\text{Free: } 15,135\text{m}) \\
\text{At } N = 2 \text{ replicas:} \quad & 740\text{m} + 2 \times 6,000\text{m} = \mathbf{12,740\text{m}} \le 21,875\text{m} \quad (\text{Free: } \mathbf{9,135\text{m}}) \\
\text{At } N = 3 \text{ replicas:} \quad & 740\text{m} + 3 \times 6,000\text{m} = \mathbf{18,740\text{m}} \le 21,875\text{m} \quad (\text{Free: } \mathbf{3,135\text{m}}) \\
\text{At } N = 4 \text{ (3 + 1 surge):} \quad & 740\text{m} + 4 \times 6,000\text{m} = \mathbf{24,740\text{m}} > 21,875\text{m} \quad (\textbf{Shortfall: } \mathbf{-2,865\text{m!}})
\end{aligned}$$

```mermaid
flowchart TB
  subgraph Node["Single c3-standard-22 Node: 21,875m Allocatable CPU"]
    DS["System DaemonSets: 740m"]
    P1["vLLM Replica 1: 6,000m (Total: 6,740m)"]
    P2["vLLM Replica 2: 6,000m (Total: 12,740m | Free: 9,135m)"]
    P3["vLLM Replica 3 / Surge at N=2: 6,000m (Total: 18,740m | Free: 3,135m)"]
    Rem["Remaining Free CPU at N=3: 3,135m (< 6,000m needed for a 4th Pod!)"]
  end

  P4["4th Surge Pod at N=3 (maxSurge: 1, maxUnavailable: 0)<br/>Requests: 6,000m -> Total Needed: 24,740m<br/>STALLS IN PENDING (Shortfall: 2,865m)"] -.->|"Unschedulable: 1 Insufficient cpu"| Rem
```

---

## 2. Rolling Updates (`maxSurge: 1, maxUnavailable: 0`) at `replicas: 2` vs. `replicas: 3`

In [`deploy/model-server/base/decode-deployment.yaml`](../../deploy/model-server/base/decode-deployment.yaml#L10-L14), the Deployment specifies a zero-degradation rolling update strategy:
```yaml
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 1
      maxUnavailable: 0
```
- **`maxUnavailable: 0`** means Kubernetes is **forbidden** from terminating an existing Ready Pod until a replacement Pod in the new ReplicaSet is Running and `Ready: True`.
- **`maxSurge: 1`** means Kubernetes may create at most `1` extra Pod above `spec.replicas` during the transition.

### 2.1 Why Rolling Update Succeeds Cleanly at `replicas: 2` (Verified in `T07`)
- At steady-state `replicas: 2`, `12,740m` CPU is requested and **`9,135m` is free**.
- When a rollout starts (`T07` Step 5), Kubernetes creates 1 surge Pod (`3rd` pod on the node, requesting `6,000m`). Since $12,740\text{m} + 6,000\text{m} = 18,740\text{m} \le 21,875\text{m}$, the 3rd Pod schedules immediately, warms up, becomes Ready, and Kubernetes then terminates an old Pod.
- Throughout the rollout in [`T07-scaling-recovery.json`](../../artifacts/test-results/audit-2026-10-22/T07-scaling-recovery.json#L110-L133), **`5 / 5` continuous background requests succeeded (`100%` availability, `0.6056s` `p50` TTFT)**.

### 2.2 Why Rolling Update Stalls at `replicas: 3` on a Single Node (Empirically Proven in `T14`)
- Suppose the Deployment is scaled to `replicas: 3` (`maxReplicas: 3`), consuming `18,740m` and leaving only **`3,135m` free**.
- In [`T14`](../tests/T14-placement-capacity-and-hpa.md) ([`gap-closure-2026-10-23/T14-placement-capacity-validation.json`](../../artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json#L69-L84)), we triggered a template update while at `replicas: 3`.
- Because `maxUnavailable: 0` forbids terminating any of the 3 running Pods first, Kubernetes created a **4th surge Pod** (`experimental-small-vllm-decode-858bbbf864-hcpzm`).
- That 4th Pod immediately stalled in **`Pending` (`Unschedulable`)** with the exact scheduler message:
  > `0/2 nodes are available: 1 Insufficient cpu, 1 node(s) didn't match Pod's node affinity/selector.`
- We then ran `kubectl rollout undo` to restore the clean state without silently weakening `maxUnavailable: 0`.

### 2.3 Engineering Options for Rolling Updates at `replicas: 3`
To perform rolling updates at `replicas: 3`, an operator must choose one of two explicit architectural trade-offs:
1. **Preserve Zero-Degradation Availability (`maxUnavailable: 0`)**: Allow `cpu-inference-pool` to scale to **`2x c3-standard-22` nodes** (`inference_max_nodes = 2` in Terraform) so the 4th surge Pod schedules onto a second node.
2. **Operate on a Single Node**: Perform rollouts while at steady-state `replicas: 2`, **or** explicitly change the strategy to `maxSurge: 0, maxUnavailable: 1` (accepting temporary 2-of-3 = `67%` serving capacity during rollouts).

---

## 3. Pod Deletion & Self-Healing Under Continuous Traffic (`T07`)

In [`T07`](../tests/T07-scaling-and-recovery.md) Step 4, while sending continuous inference requests every `0.6s`, we deleted one of the two active vLLM Pods:
- Because [`decode-deployment.yaml`](../../deploy/model-server/base/decode-deployment.yaml#L44-L47) configures a `preStop` lifecycle hook (`["/bin/sleep", "15"]`) and `terminationGracePeriodSeconds: 75`, Kubernetes immediately marked the terminating Pod as non-Ready (causing EPP to drop it from `InferencePool` within milliseconds) while giving any in-flight HTTP request 15 seconds to finish streaming before `SIGTERM` was sent to `vllm serve`.
- All **`5 / 5` continuous requests succeeded (`100%` availability, `0.6249s` `p50` TTFT)** while the ReplicaSet controller created and warmed up a replacement Pod.

---

## 4. HorizontalPodAutoscaler (`HPA`): Manifest Validation vs. Live Observed Rescaling (`T14`)

### 4.1 Why `hpa-optional.yaml` Is Not Installed by Default
[`deploy/model-server/overlays/experimental-small/hpa-optional.yaml`](../../deploy/model-server/overlays/experimental-small/hpa-optional.yaml) defines `HorizontalPodAutoscaler/experimental-small-vllm-decode-hpa` (`minReplicas: 2`, `maxReplicas: 3`, target CPU utilization `75%`).
- It is intentionally kept **optional** and not applied by `deploy-llm-d.sh` so that fixed-replica benchmarks (`T02`–`T06`, `T11`, `T12`) run against a deterministic 2-replica pool without background autoscaling mid-benchmark.

### 4.2 Live Bounded HPA Test (`2 -> 3 -> 2` in `T14`)
In the gap-closure audit ([`gap-closure-2026-10-23/T14-placement-capacity-validation.json`](../../artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json#L143-L303)), we distinguished **manifest validation** from **live observed autoscaling** by applying `hpa-optional.yaml` and driving an 8-worker concurrent CPU inference burst:
1. **Scale-Up (`2 -> 3` Replicas)**:
   - Within `50s` of CPU inference load, `metrics-server` reported **`94%` CPU utilization** across the 2 pods (`> 75%` target).
   - The HPA controller emitted `SuccessfulRescale: New size: 3; reason: cpu resource utilization (percentage of request) above target` and scaled the Deployment to **`3` replicas** on the `c3-standard-22` node.
2. **Scale-Down (`3 -> 2` Replicas)**:
   - After stopping the load generator and waiting for the `30s` `stabilizationWindowSeconds`, CPU utilization dropped to **`9%` (`< 75%`)**.
   - The HPA controller emitted `SuccessfulRescale: New size: 2; reason: cpu resource utilization (percentage of request) below target`, returning the Deployment to `2` replicas, after which the optional HPA was deleted.

---

## 5. Pod Autoscaling vs. Node Autoscaling & Single-Node Availability Limits

| Dimension | Pod-Level Scaling (`1..3` Replicas / HPA) | Cluster Node Autoscaling (`cpu-inference-pool`) |
|---|---|---|
| **Status in `experimental-small`** | **Empirically Tested (`PASS` in `T07` & `T14`)** | **`NOT_APPLICABLE` (Disabled by Terraform config `inference_max_nodes = 1`)** |
| **Capacity & Sizing (`T14`)** | Fits up to `3` Pods (`18,740m / 21,875m`) on the single `c3-standard-22` node. | Enabling a 2nd `c3-standard-22` node (`inference_max_nodes = 2` in Terraform) provides `44` C3 vCPUs across 2 nodes (`6` replicas capacity), whereas the `official-cpu` profile provisions `2-3x c3-highcpu-88` nodes (`176–264` C3 vCPUs). |
| **Fault Tolerance Scope** | Protects against **Pod/container crashes** and `replicas: 2` rolling updates (`T07`). | Because all 2–3 Pods co-locate on a single `c3-standard-22` VM in `experimental-small`, **it does NOT provide node-level high availability** if that GCE VM is preempted or rebooted. |

---

**Previous Chapter**: [**Chapter 10 — Observability, Prometheus Scraping, and Cloud Monitoring**](./10-observability-and-cloud-monitoring.md)  
**Next Chapter**: [**Chapter 12 — Prefill/Decode (P/D) Disaggregation on CPU: Feasibility & Limits**](./12-cpu-prefill-decode-disaggregation.md)
