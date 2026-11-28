# Feasibility Analysis: `llm-d` Distributed Inference on CPU-Only GKE

This document compares the upstream `llm-d` `v1.0.0` CPU requirements against our Google Cloud implementation, evaluates single-node vs. multi-node scaling and rolling updates, and analyzes Prefix-Cache Routing and Prefill/Decode (P/D) disaggregation on Intel Xeon (Sapphire Rapids AMX) nodes.

---

## 1. Upstream Official CPU Profile vs. Deployed Implementation

| Dimension | Upstream `official-cpu` Profile | Deployed `experimental-small` Profile | Audited Capability Status |
|---|---|---|---|
| **Target CPU Architecture** | 4th Gen Intel Xeon (Sapphire Rapids) with Intel AMX (`amx_bf16`, `amx_tile`) | `c3-standard-22` (Intel Sapphire Rapids with hardware AMX) | **`PASS`** (Exact microarchitecture match) |
| **Per-Replica Resources** | `64 vCPU` / `64 GiB RAM` (`VLLM_CPU_KVCACHE_SPACE=40`) | `6–8 vCPU` / `12–16 GiB RAM` (`VLLM_CPU_KVCACHE_SPACE=4`) | **`PASS`** (Fits up to `3` replicas on `1x c3-standard-22`: `18,740m / 21,875m` allocatable CPU) |
| **Model** | `meta-llama/Llama-3.2-3B-Instruct` (Gated; requires `HF_TOKEN`) | `Qwen/Qwen2.5-0.5B-Instruct` (Ungated; full-attention `Qwen2ForCausalLM`, BF16) | **`PASS`** (Both overlays included in [`deploy/model-server/overlays/`](deploy/model-server/overlays/experimental-small/patch-vllm.yaml)) |
| **Container Image** | `docker.io/vllm/vllm-openai-cpu:v0.31.0` | `docker.io/vllm/vllm-openai-cpu:v0.31.0` (`sha256:66fa3908...`) | **`PASS`** (Exact upstream image) |
| **Router & EPP** | `llm-d-router-standalone:v1.0.0` + `llm-d-router-endpoint-picker:v1.0.0` | `llm-d-router-standalone:v1.0.0` + `llm-d-router-endpoint-picker:v1.0.0` (`sha256:dc27869a...`) | **`PASS`** (Exact upstream chart & binary) |
| **Approximate Prefix Cache (`T03`, `T11`)** | Supported (`approx-prefix-cache-producer`) | Verified (`97.62%` warm-only hit rate in `T03`; `72.62%` vs `48.41%` baseline in `T11`) | **`PASS`** |
| **Precise Prefix Cache (`T04`, `T11`)** | Supported via ZMQ `kvEventsConfig` + `/v1/*/render` | Verified (`1,088` predicted == `1,088` actual vLLM hits per warm request in `T04`; `72.51%` in `T11`) | **`PASS`** |
| **Flow Control & Priority (`T06`, `T12`)** | Supported via `InferenceObjective` `v1` + `flowControl` | Verified via controlled A/B comparison (`T06`) & overload test (`T12`) | **`PASS`** |
| **Pod Replica Scaling & HPA (`T07`, `T14`)** | `1 -> 2 -> 3` Pods + HPA | Verified manual `1 -> 2 -> 3` (`T07`) and live HPA scale-up `2 -> 3` & scale-down `3 -> 2` (`T14`) | **`PASS`** |
| **Rolling Update at `replicas: 2` vs `3` (`T07`, `T14`)** | `maxSurge: 1, maxUnavailable: 0` | Succeeds at `replicas: 2` (`18,740m / 21,875m`); **stalls at `replicas: 3`** (`24,740m > 21,875m` on 1 node) | **`PASS` at `replicas: 2`** / **Requires 2nd node or `maxUnavailable: 1` at `replicas: 3`** |
| **P/D Disaggregation (`T08`)** | Requires NIXL (`NixlConnector`) + GPU/RDMA/XPU/TPU | Control plane (`epp`) works (`PASS`); data plane (`vllm-openai-cpu`) lacks `nixl`/`ucx`/`mooncake` | **`NOT_SUPPORTED`** (`execution_status: PASS`, `capability_status: NOT_SUPPORTED`) |

---

## 2. Prefix-Cache Routing & Ablation Interpretation (`T03`, `T04`, `T11`)

### 2.1 Why Prefix Caching Matters on CPU
On CPU-only infrastructure (even with Intel AMX BF16 hardware acceleration), the **Prefill phase** (computing K/V tensors across all prompt tokens) is compute-bound (`~250–400` tokens/sec per 6-vCPU replica). Re-computing an 800–1,100 token system prompt on CPU adds `200–300ms` to Time-To-First-Token (TTFT).

### 2.2 Scope of the `T11` 3-Way Ablation Findings
In `T11` (`3` distinct prefixes x `4` rounds = `12` requests across `2` replicas):
1. **Cache-Aware vs. Cache-Unaware Baseline**: Both `llm-d` Approximate (`72.62%` hit rate, `0.6947s` warm p95 TTFT) and `llm-d` Precise (`72.51%` hit rate, `0.6831s` warm p95 TTFT) significantly outperform the cache-unaware L4 round-robin baseline (`48.41%` hit rate, `1.0100s` warm p95 TTFT), delivering **`+50%` more cache hits** and **`31–32%` lower warm p95 TTFT**.
2. **Approximate vs. Precise Routing Trade-Off**: In this 12-request workload (where all 3 prefixes fit comfortably inside each replica's `4 GiB` CPU KV cache without any block evictions), Approximate and Precise routing achieve identical prefix-cache token hits (`5,760` tokens), and Approximate routing completes in slightly lower wall time (`15.73s` vs. `16.45s`) because it avoids per-request HTTP `/v1/completions/render` tokenization calls. Therefore, **`T11` demonstrates that both cache-aware strategies beat the cache-unaware baseline; it does not establish general superiority of Precise over Approximate routing under non-evicting workloads**. Precise routing's specific architectural advantage applies when high concurrency or large contexts trigger **KV-cache block evictions** on a replica (which ZMQ `BlockRemoved` events track immediately, whereas approximate time-window hashing can route to a replica whose blocks were already evicted).

---

## 3. Single-Node Scheduling Math & Rolling Updates at `maxReplicas: 3` (`T07` & `T14`)

On the single `c3-standard-22` node (`21,875m` allocatable CPU):
- System DaemonSets request `740m` CPU, leaving **`21,135m`** for vLLM pods (`6,000m` request per pod).
- At steady-state `replicas: 2` (`12,740m` requested, `9,135m` free), a rolling update with `maxSurge: 1, maxUnavailable: 0` schedules the 3rd surge Pod cleanly (`18,740m / 21,875m`) with zero downtime (`PASS` in `T07`).
- At `maxReplicas: 3` (`18,740m` requested, **`3,135m` free**), a rolling update with `maxSurge: 1, maxUnavailable: 0` attempts to schedule a **4th surge Pod** (`24,740m` total needed, **`2,865m` CPU shortfall**) before terminating any running Pod. As empirically verified in `T14`, the 4th surge Pod remains `Pending` (`0/2 nodes are available: 1 Insufficient cpu, 1 node(s) didn't match Pod's node affinity/selector`).
- To roll out while at `replicas: 3` without stalling, operators must **either** enable a 2nd `c3-standard-22` node (`inference_max_nodes = 2` in Terraform) **or** explicitly configure `maxSurge: 0, maxUnavailable: 1` to accept temporary 2-of-3 (`67%`) available capacity during the rollout.

---

## 4. Prefill/Decode (P/D) Disaggregation Feasibility on CPU (`T08`)

- **`execution_status`**: **`PASS`** (both the EPP control-plane deployment test and the vLLM CPU container probe executed cleanly).
- **`control_plane_pd_scheduling_status`**: **`PASS`** (deploying [`deploy/llm-d/pd-disaggregation-values.yaml`](deploy/llm-d/pd-disaggregation-values.yaml) verified that `always-disagg-pd-decider`, `disagg-profile-handler`, `prefill-filter`, and `decode-filter` load and run in `llm-d-router-epp` on CPU).
- **`data_plane_kv_transfer_status` / Overall `status`**: **`NOT_SUPPORTED`** (`docker.io/vllm/vllm-openai-cpu:v0.31.0` omits `nixl`, `ucx`, `mooncake`, and `lmcache`, and `CpuPlatform` lacks NIXL RDMA buffer registration).

---

## 5. Related Deep-Dive Documentation

- **[`docs/learning/12-cpu-prefill-decode-disaggregation.md`](docs/learning/12-cpu-prefill-decode-disaggregation.md)**: Architectural deep dive into P/D disaggregation and CPU data-plane limitations.
- **[`docs/tests/T08-pd-disaggregation-feasibility.md`](docs/tests/T08-pd-disaggregation-feasibility.md)**: Full 14-section test documentation for `T08`.
- **[`docs/tests/T14-placement-capacity-and-hpa.md`](docs/tests/T14-placement-capacity-and-hpa.md)**: Full 14-section test documentation for `T14` (`maxSurge` rollout constraint and live HPA).
