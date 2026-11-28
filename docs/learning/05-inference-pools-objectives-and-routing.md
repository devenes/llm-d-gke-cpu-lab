# Chapter 05 — `InferencePool`, `InferenceObjective`, and CPU Routing Calibration

This chapter explains the Kubernetes Custom Resource Definitions (CRDs) that power `llm-d` (`InferencePool` and `InferenceObjective`), the critical schema upgrade from `v1alpha2` to `llm-d.ai/v1` (`spec.poolRefs`) uncovered during our engineering audit, and why calibrating `peakPrefillThroughput` for CPU hardware is essential to prevent replica hot-spotting.

---

## 1. The Purpose of `InferencePool` (`inference.networking.k8s.io/v1`)

An **`InferencePool`** (from the upstream Kubernetes **Gateway API Inference Extension (GAIE)** `v1.6.2`) is the Kubernetes resource that groups a fleet of model-serving Pods into a logical inference backend and binds them to an Endpoint Picker (`epp`) extension service.

Unlike a standard Kubernetes `Service`, which only defines Layer-4 port mappings and a pod selector for `kube-proxy`, an `InferencePool` declares:
1. **`spec.selector`**: Which model-server Pods belong to the pool (`llm-d.ai/guide: optimized-baseline`).
2. **`spec.targetPorts`**: Which container port serves inference requests (`number: 8000`).
3. **`spec.endpointPickerRef`**: Which Endpoint Picker service (`llm-d-router-epp`, port `9002`, `failureMode: FailOpen`) Envoy should consult via gRPC `ext_proc` before forwarding each request.

In our deployment, the `llm-d-router-standalone:v1.0.0` Helm chart renders and manages `InferencePool/llm-d-router` in namespace `llm-d-cpu-lab` using the values in [`deploy/llm-d/base.values.yaml`](../../deploy/llm-d/base.values.yaml) and [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml):

```yaml
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata:
  name: llm-d-router
  namespace: llm-d-cpu-lab
spec:
  selector:
    matchLabels:
      llm-d.ai/guide: optimized-baseline
  targetPorts:
    - number: 8000
  endpointPickerRef:
    name: llm-d-router-epp
    port:
      number: 9002
    failureMode: FailOpen
```

---

## 2. The Role of `InferenceObjective` (`llm-d.ai/v1`) and `spec.poolRefs`

While `InferencePool` defines **where** requests can be executed (the candidate vLLM Pods), **`InferenceObjective`** defines **how different classes of traffic should be prioritized and admitted** when those Pods are busy.

### 2.1 API Version & Schema Audit Fix (`v1alpha2` -> `v1`)
In `llm-d` `v1.0.0` (CRD bundle `https://github.com/llm-d/llm-d-router/releases/download/v1.0.0/manifests.yaml`), the `InferenceObjective` CRD graduated to **`apiVersion: llm-d.ai/v1`**:
- In older `v1alpha2` examples, an objective referenced a single pool via `spec.poolRef` (`singular`).
- In **`llm-d.ai/v1`**, the schema requires **`spec.poolRefs`** (`plural`, an array of `{name: <InferencePool>}` objects). When `spec.poolRef` was used against the `v1` CRD, Kubernetes dropped the unknown field during validation, leaving the `INFERENCE POOLS` column blank in `kubectl get inferenceobjective`.

Our audited manifest in [`deploy/llm-d/objectives.yaml`](../../deploy/llm-d/objectives.yaml) uses the verified `llm-d.ai/v1` schema:

```yaml
apiVersion: llm-d.ai/v1
kind: InferenceObjective
metadata:
  name: premium-traffic
  namespace: llm-d-cpu-lab
  labels:
    llm-d.ai/guide: "optimized-baseline"
    llm-d.ai/inference-serving: "true"
spec:
  priority: 100
  poolRefs:
    - name: llm-d-router
---
apiVersion: llm-d.ai/v1
kind: InferenceObjective
metadata:
  name: standard-traffic
  namespace: llm-d-cpu-lab
spec:
  priority: 0
  poolRefs:
    - name: llm-d-router
---
apiVersion: llm-d.ai/v1
kind: InferenceObjective
metadata:
  name: best-effort-traffic
  namespace: llm-d-cpu-lab
spec:
  priority: -10
  poolRefs:
    - name: llm-d-router
```

### 2.2 How `InferenceObjective`, `InferencePool`, and the Router Connect

```mermaid
flowchart LR
  Client["HTTP Client<br/>Header: x-llm-d-inference-objective:<br/>premium-traffic | standard-traffic | best-effort-traffic"]
  Obj["InferenceObjective (llm-d.ai/v1)<br/>premium-traffic (priority: 100)<br/>standard-traffic (priority: 0)<br/>best-effort-traffic (priority: -10)"]
  Pool["InferencePool (inference.networking.k8s.io/v1)<br/>Name: llm-d-router<br/>Selector: llm-d.ai/guide=optimized-baseline"]
  EPP["Endpoint Picker (epp)<br/>Flow Control Priority Bands +<br/>Prefix Affinity & Load Scoring"]
  Pods["vLLM CPU Pods (:8000)<br/>experimental-small-vllm-decode"]

  Client -->|"1. Header matched"| EPP
  Obj -.->|"spec.poolRefs: [{name: llm-d-router}]"| Pool
  Obj -.->|"2. Maps objective -> priority band"| EPP
  Pool -.->|"3. Supplies Ready Pod endpoints"| EPP
  EPP -->|"4. Selects optimal Pod IP"| Pods
```

---

## 3. CPU-Specific Routing Calibration: Why GPU Defaults Fail on CPU

One of the most important engineering findings in this repository is documented in [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml#L18-L28):

```yaml
        plugins:
          - type: approx-prefix-cache-producer
          - type: inflight-load-producer
          - type: prefix-cache-affinity-filter
            parameters:
              peakPrefillThroughput: 350
          - type: token-load-scorer
```

### 3.1 How `prefix-cache-affinity-filter` Uses `peakPrefillThroughput`
When a burst of requests sharing a common system prompt arrives at the router:
1. Request 1 warms the prefix cache on `Replica A`.
2. Requests 2..16 arrive concurrently with that same prefix.
3. `prefix-cache-affinity-filter` wants to route Requests 2..16 to `Replica A` to reuse its cached KV blocks (**cache stickiness**).
4. However, if `Replica A` has too many in-flight prefill tokens queued up, waiting for `Replica A`'s queue to drain would take **longer** than computing a cold prefill on idle `Replica B`.
5. To decide when `Replica A` is "too busy," EPP estimates `Replica A`'s prefill queue wait time using:

$$\text{Estimated Wait Time (s)} \approx \frac{\text{In-Flight Uncached Prefill Tokens on Replica A}}{\text{peakPrefillThroughput (tokens/sec)}}$$

### 3.2 The Problem with the Upstream GPU Default (`15,928 tok/s`)
- In upstream `llm-d` `v1.0.0`, the default `peakPrefillThroughput` parameter in `prefix-cache-affinity-filter` is **`15,928` tokens/second**, calibrated for `Qwen3-32B` running on **2x NVIDIA H100 GPUs**.
- If you leave `peakPrefillThroughput: 15928` on a 6-vCPU Intel Sapphire Rapids replica (whose actual CPU prefill throughput for `Qwen/Qwen2.5-0.5B-Instruct` is **`~250–500` tokens/second**), EPP underestimates the CPU queue wait time by a factor of **`~45x`**!
- For example, if `Replica A` has `3,500` tokens queued in prefill:
  - Under the **H100 default (`15,928 tok/s`)**, EPP thinks `Replica A` will drain that queue in $\frac{3500}{15928} = 0.22\text{ seconds}$, so it keeps piling every single request onto `Replica A` while `Replica B` sits idle.
  - Under our **CPU-calibrated setting (`peakPrefillThroughput: 350`)**, EPP accurately estimates a $\frac{3500}{350} = 10.0\text{ second}$ prefill backlog and allows `token-load-scorer` to spill concurrent bursts across `Replica B` when uncached prefill load accumulates.

### 3.3 When Sticky Routing Still Occurs (And Why That Is Expected)
Notice the difference between two workloads in [`T05`](../tests/T05-load-and-concurrency.md):
- In the **audited `T05` shared-prefix sweep** ([`audit-2026-10-22/T05-load-benchmark.json`](../../artifacts/test-results/audit-2026-10-22/T05-load-benchmark.json)), the shared prefix (`~150` tokens) was already 86.2% cached on `vc7ns`, leaving only `~24` uncached suffix tokens per request (`16 * 24 = 384` uncached tokens total at `conc=16`). Because `384` uncached tokens at `350 tok/s` represents only `~1.1s` of prefill work—and vLLM batches up to `8` sequences simultaneously with fast decode (`224.65 tok/s` output throughput)—EPP rightly kept those short-suffix cached requests on `vc7ns` (`86.2%` cache hit rate, `0.84s` TTFT p50).
- Conversely, when uncached prompt tokens per request are large (as in Phase 3 of [`T03`](../tests/T03-approximate-prefix-cache-routing.md) with 4 distinct `~1,212`-token prompts, or the original `T05` uncalibrated/long-suffix run in [`artifacts/test-results/T05-load-benchmark.json`](../../artifacts/test-results/T05-load-benchmark.json)), `token-load-scorer` distributes requests across both pods (`2 / 2` in `T03` Phase 3; `7 / 9` at `conc=16` in the initial `T05` run).

---

## 4. Inspecting Pools, Objectives, and Active Router Config

When the cluster is running, operators can inspect these resources with read-only `kubectl` commands:

```bash
# Inspect the InferencePool and its selector/target port:
kubectl get inferencepool llm-d-router -n llm-d-cpu-lab -o yaml

# Inspect InferenceObjectives and verify the INFERENCE POOLS and PRIORITY columns:
kubectl get inferenceobjective -n llm-d-cpu-lab

# Inspect the active EndpointPickerConfig mounted inside llm-d-router-epp:
kubectl get configmap -n llm-d-cpu-lab -l app.kubernetes.io/instance=llm-d-router -o yaml
```

---

**Previous Chapter**: [**Chapter 04 — Standalone Router: Envoy Proxy & Endpoint Picker (EPP)**](./04-router-envoy-epp.md)  
**Next Chapter**: [**Chapter 06 — vLLM CPU Inference on Intel Sapphire Rapids (AMX)**](./06-vllm-cpu-inference.md)
