# Chapter 06 — vLLM CPU Inference on Intel Sapphire Rapids (AMX)

This chapter explains how vLLM runs CPU-only LLM inference in our GKE environment, why 4th Gen Intel Xeon (Sapphire Rapids) processors with **Intel Advanced Matrix Extensions (AMX)** were selected, how the `experimental-small` and `official-cpu` Kustomize overlays are configured, what our steady-state benchmarks (`T01`, `T05`) proved, and why the observed **~90-second first-request Torch/OneDNN JIT compilation delay** is a critical operational consideration.

---

## 1. The Role of vLLM and Its OpenAI-Compatible Server

**vLLM** (`vllm serve`) is the model-serving engine running inside each `experimental-small-vllm-decode` Pod. It provides:
1. **An OpenAI-Compatible HTTP Server (`port 8000`)**:
   - `GET /health`: Basic process health check (`livenessProbe`).
   - `GET /v1/models`: Returns the active model list (`Qwen/Qwen2.5-0.5B-Instruct`, `max_model_len: 4096`).
   - `POST /v1/completions` and `POST /v1/chat/completions`: Supports both blocking JSON responses (`stream: false`) and chunked Server-Sent Events (`stream: true`).
   - `POST /v1/completions/render` and `POST /v1/chat/completions/render`: Enabled via `--enable-scale-out`; applies the model's chat template and tokenizer and returns the exact `token_ids` array without running model inference (used by `llm-d` Precise Prefix-Cache Routing in [`T04`](../tests/T04-precise-prefix-cache-routing.md)).
   - `GET /metrics`: Prometheus metrics endpoint exposing request counters, TTFT/ITL histograms, running/waiting queue gauges, and prefix-cache query/hit counters.
2. **PagedAttention & Automatic Prefix Caching (`--enable-prefix-caching --block-size=64`)**:
   - Manages the CPU KV cache in non-contiguous 64-token memory blocks (`VLLM_CPU_KVCACHE_SPACE=4` GiB) and reuses cached prefix blocks across requests.
3. **ZeroMQ KV-Cache Event Publisher (`--kv-events-config`)**:
   - Publishes real-time `BlockStored` and `BlockRemoved` events on `tcp://*:5556` (with replay buffer on `tcp://*:5559`) so EPP can maintain an exact index of cached blocks per Pod.

---

## 2. Container Image, Model Profiles, and Kustomize Overlays

### 2.1 Pinned Upstream Container Image
Both overlays use the official `llm-d` `v1.0.0` CPU model-server image pinned in [`deploy/llm-d/versions.env`](../../deploy/llm-d/versions.env#L28) and [`deploy/model-server/base/decode-deployment.yaml`](../../deploy/model-server/base/decode-deployment.yaml#L30):
- **Image**: `docker.io/vllm/vllm-openai-cpu:v0.31.0`
- **Verified Runtime Digest**: `sha256:495c84fe30f3572b83a78100a1e8ba423dbb77fc532ecefebe114e6b77327bd9` (multi-arch manifest `sha256:66fa39081b7de4323f5d6b7d42c79d6fc45d4a6a69d51c0df94f552eeff3ef5c`)
- **Bundled PyTorch Runtime**: `torch 2.13.0+cpu` with Intel OneDNN / AMX backend and `pyzmq 27.2.0` (verified via container probe in [`T08-pd-feasibility.json`](../../artifacts/test-results/audit-2026-10-22/T08-pd-feasibility.json#L78-L85)).

### 2.2 Comparing the Two Kustomize Overlays

| Parameter | `experimental-small` (Active & Empirically Tested) | `official-cpu` (Repository Overlay, Quota-Blocked in Live Run) |
|---|---|---|
| **Kustomize Path** | [`deploy/model-server/overlays/experimental-small/`](../../deploy/model-server/overlays/experimental-small/patch-vllm.yaml) | [`deploy/model-server/overlays/official-cpu/`](../../deploy/model-server/overlays/official-cpu/patch-vllm.yaml) |
| **Model** | `Qwen/Qwen2.5-0.5B-Instruct` (`0.5B` dense `Qwen2ForCausalLM`, ungated) | `meta-llama/Llama-3.2-3B-Instruct` (`3B` dense `LlamaForCausalLM`, gated via `HF_TOKEN`) |
| **Precision (`dtype`)** | `bfloat16` (native Intel AMX `amx_bf16`) | `bfloat16` (native Intel AMX `amx_bf16`) |
| **Max Context Length (`--max_model_len`)** | `4096` tokens | `8192` tokens |
| **KV Cache Block Size (`--block-size`)** | `64` tokens | `64` tokens |
| **CPU KV Cache Allocation (`VLLM_CPU_KVCACHE_SPACE`)** | `4` GiB per Pod | `32` GiB per Pod |
| **Reserved Non-Worker CPUs (`VLLM_CPU_NUM_OF_RESERVED_CPU`)** | `1` vCPU | `1` vCPU |
| **Pod CPU Request / Limit** | `6` vCPU (`6,000m`) request / `8` vCPU (`8,000m`) limit | `64` vCPU request / `64` vCPU limit |
| **Pod Memory Request / Limit** | `12Gi` request / `16Gi` limit (`~8.5 GiB` steady-state RSS) | `64Gi` request / `64Gi` limit |
| **Target GKE Node Shape** | `1x c3-standard-22` (`22` vCPU, `88` GB RAM) | `2-3x c3-highcpu-88` (`88` vCPU, `176` GB RAM per node) |
| **Verification Status** | **Empirically Tested (`T00`–`T15`)** | **Unverified in Live Run** (Blocked by regional `us-west4` `C3_CPUS = 50.0` limit) |

### 2.3 Exact `vllm serve` Arguments (`experimental-small`)
From [`deploy/model-server/overlays/experimental-small/patch-vllm.yaml`](../../deploy/model-server/overlays/experimental-small/patch-vllm.yaml#L11-L23):

```yaml
          command: ["vllm", "serve"]
          args:
            - "Qwen/Qwen2.5-0.5B-Instruct"
            - "--enable-scale-out"
            - "--enable-prefix-caching"
            - "--disable-access-log-for-endpoints=/health,/metrics,/v1/models,/v1/completions/render,/v1/chat/completions/render"
            - "--disable-hybrid-kv-cache-manager"
            - "--max_model_len=4096"
            - "--block-size=64"
            - "--kv-events-config"
            - '{"enable_kv_cache_events":true,"publisher":"zmq","endpoint":"$(KV_EVENTS_ENDPOINT)","replay_endpoint":"$(KV_EVENTS_REPLAY_ENDPOINT)","topic":"kv@$(POD_IP):$(POD_PORT)@Qwen/Qwen2.5-0.5B-Instruct"}'
            - "--shutdown-timeout=45"
```

Note also the container `securityContext` in `patch-vllm.yaml`:
- `seccompProfile: { type: Unconfined }` and `capabilities: { add: ["SYS_NICE"] }`: Required by `vllm-openai-cpu` so OpenMP worker threads can set NUMA/CPU thread affinity (`sched_setaffinity` / `set_mempolicy`) and thread scheduling priorities without `EPERM` syscall failures.

---

## 3. Why Intel Sapphire Rapids (`c3-standard-22`) Matters for CPU Inference

In Google Compute Engine, machine series use different generations of x86_64 processors:
- **`E2`** (`e2-standard-4`): Cost-effective heterogeneous CPUs (Broadwell/Skylake/EPYC) lacking `amx_bf16`.
- **`N2`**: Intel Ice Lake / Cascade Lake with AVX-512, but no hardware AMX tile registers.
- **`C3`** (`c3-standard-22` used in `cpu-inference-pool`): **4th Gen Intel Xeon Scalable (Sapphire Rapids)** featuring **Intel Advanced Matrix Extensions (`amx_tile`, `amx_bf16`, `amx_int8`)**.

Whereas AVX-512 processes 512-bit 1D vector registers, Intel AMX introduces dedicated 2D **TMUL (Tile Matrix Multiply)** hardware units capable of executing `16x32` `bfloat16` matrix multiplications in a single instruction—delivering up to **8x higher BF16 operations per clock cycle** than AVX-512. In `vllm-openai-cpu:v0.31.0`, PyTorch (`2.13.0+cpu`) and Intel OneDNN compile the Transformer linear projections and attention kernels directly to AMX `bfloat16` instructions.

> [!IMPORTANT]
> **What Our Evidence Proves vs. Does Not Prove About CPU Optimization**:
> Our benchmarks verify that `vllm-openai-cpu:v0.31.0` runs reliably on `c3-standard-22` with `SYS_NICE` and `VLLM_CPU_KVCACHE_SPACE=4`. However, we did **not** benchmark `C3` against `N2` or `C4`, nor did we tune custom `VLLM_CPU_OMP_THREADS_BIND` core masks beyond vLLM's automatic reservation (`VLLM_CPU_NUM_OF_RESERVED_CPU=1`). Furthermore, when 2 or 3 pods co-locate on the single 22-vCPU node without Kubernetes static CPU Manager (`cpuset` pinning), their OpenMP threads share the node's OS scheduler pool.

---

## 4. Measured CPU Inference Performance (`T01` & `T05`)

### 4.1 Single-Stream Steady-State Latency & Throughput (`T01`)
Measured against `experimental-small-vllm-decode` in [`audit-2026-10-22/T01-smoke-test.json`](../../artifacts/test-results/audit-2026-10-22/T01-smoke-test.json) (and reproduced in [`repro-2026-10-22/T01-smoke-test.json`](../../artifacts/test-results/repro-2026-10-22/T01-smoke-test.json)):
- **`GET /v1/models`**: HTTP `200 OK` in `0.5645s`.
- **Non-Streaming Completions (`n=3`, `38–41` prompt tokens, `8–24` completion tokens)**:
  - Median (`p50`) latency: **`1.0813s`** (`1.1479s` `p95`).
- **Streaming Completions (`n=5`, `38–42` prompt tokens, `8–24` completion tokens)**:
  - **TTFT**: **`0.5818s` `p50`** (`0.7108s` `p95` in `audit-2026-10-22`; `0.6196s` `p50` / `0.6305s` `p95` in `gap-closure-2026-10-23`).
  - **Mean Inter-Token Latency (ITL)**: **`24.1 ms` – `26.4 ms` per token**.
  - **Mean Decode Throughput**: **`38.32 tok/s`** in `audit-2026-10-22` (**`40.48 tok/s`** in `gap-closure-2026-10-23`).

### 4.2 Continuous Batching Scaling Under Concurrency (`T05`)
In [`T05`](../tests/T05-load-and-concurrency.md) ([`audit-2026-10-22/T05-load-benchmark.json`](../../artifacts/test-results/audit-2026-10-22/T05-load-benchmark.json)), increasing concurrency from `1` to `16` (`3` repetitions per level, `max_tokens=20`, warm shared prefix) demonstrated how vLLM's continuous batching amortizes memory-bandwidth reads during decode:
- `concurrency = 1`: **`17.93 ± 0.13 tok/s`** (`0.6321s` TTFT p50)
- `concurrency = 2`: **`33.68 ± 1.31 tok/s`** (`0.6590s` TTFT p50)
- `concurrency = 4`: **`67.35 ± 0.92 tok/s`** (`0.6808s` TTFT p50)
- `concurrency = 8`: **`122.53 ± 9.89 tok/s`** (`0.7768s` TTFT p50)
- `concurrency = 16`: **`224.65 ± 11.14 tok/s`** (`0.8442s` TTFT p50, `0%` errors)

---

## 5. The First-Request Torch/OneDNN Decode JIT Delay and Readiness Implications

During our engineering audit of `T01`, `T07`, and `T14` ([`T14-placement-capacity-validation.json`](../../artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json#L304-L331)), we identified a critical distinction between **API server readiness** and **inference readiness** on `vllm-openai-cpu:v0.31.0`:

```mermaid
sequenceDiagram
  autonumber
  participant Kubelet as GKE Kubelet
  participant VLLM as vLLM CPU Container (:8000)
  participant EPP as llm-d-router-epp
  participant Client as First Inference Client

  Note over VLLM: Container starts:<br/>1. Loads Qwen2.5-0.5B weights<br/>2. Allocates 4 GiB KV cache<br/>3. Starts Uvicorn HTTP server (:8000)
  Kubelet->>VLLM: startupProbe & readinessProbe: GET /v1/models
  VLLM-->>Kubelet: HTTP 200 OK (FastAPI is listening!)
  Note over Kubelet,EPP: Pod marked Ready=True;<br/>Added to InferencePool BEFORE decode JIT compilation!
  Client->>VLLM: 1st POST /v1/chat/completions
  Note over VLLM: Triggers lazy Torch/OneDNN dynamic<br/>decode graph JIT compilation (~85-95s!)
  VLLM-->>Client: HTTP 200 OK after ~90s
  Client->>VLLM: 2nd+ POST /v1/chat/completions (Steady State)
  VLLM-->>Client: HTTP 200 OK in ~0.6s TTFT!
```

### 5.1 What Happens
1. In [`deploy/model-server/base/decode-deployment.yaml`](../../deploy/model-server/base/decode-deployment.yaml#L55-L69), both `startupProbe` and `readinessProbe` issue `HTTP GET /v1/models` on port `8000`.
2. `vllm-openai-cpu:v0.31.0` returns `HTTP 200 OK` on `/v1/models` and `/health` as soon as the Python Uvicorn server binds port `8000`—**before** executing a single decode forward pass.
3. On the **very first** `/v1/completions` or `/v1/chat/completions` request sent to a newly started container, PyTorch (`torch.compile` / OneDNN dynamic shape lowers) compiles the CPU decode execution graph, taking **`~85–95 seconds`**. Every subsequent request executes in **`~0.6s` TTFT**.

### 5.2 How This Lab Handles It vs. Production Recommendation
- **In This Lab (Verified Implementation)**: [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) includes `warmup_ready_pods()`, which checks each Ready Pod's `vllm:request_success_total` counter and sends a 2-token warmup completion directly to any cold Pod (`request_success_total < 1`) before starting latency measurements or rolling updates (`T07`).
- **Future Production Recommendation (Not Implemented in Manifests)**: In a production Kubernetes deployment without an external test harness, a newly scaled or rolled Pod would enter the `InferencePool` and subject the first live user request to a ~90s stall. To prevent this in-cluster, replace the `httpGet /v1/models` `startupProbe` with an `exec` `startupProbe` that runs a local 2-token `curl` completion against `127.0.0.1:8000/v1/chat/completions` so Kubernetes only marks the Pod `Ready` **after** Torch/OneDNN JIT compilation completes (see [Chapter 11](./11-scaling-scheduling-and-rollouts.md) and [`OPERATIONS.md`](../../OPERATIONS.md#L102-L125)).

---

**Previous Chapter**: [**Chapter 05 — `InferencePool`, `InferenceObjective`, and CPU Routing Calibration**](./05-inference-pools-objectives-and-routing.md)  
**Next Chapter**: [**Chapter 07 — KV Cache Mechanics & Prefix-Cache-Aware Routing**](./07-kv-cache-and-prefix-caching.md)
